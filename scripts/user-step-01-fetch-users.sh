#!/usr/bin/env bash
#
# 用户迁移步骤 1：收集“有项目访问权”的用户列表（生成 users.txt）
#
# 目标：
# - 基于 repos.txt 中的项目集合，尽可能完整地收集“需要在新实例创建/映射的用户”
# - 该用户集合用于：
#   - 在新实例创建本地用户（步骤 2）
#   - 在新实例同步成员关系（步骤 3）
#
# blocked 用户处理：
# - 默认跳过旧实例中非 active 的用户（避免为离职账号创建可用账号）
# - 部分 blocked 用户仍拥有个人项目（user namespace），若不创建会导致其项目无法迁移；
#   此时可通过 config.sh 的 INCLUDE_BLOCKED_USERS 控制收集范围：
#   - false（默认）：全部跳过
#   - personal（推荐）：只收集在 repos.txt 中拥有个人项目（user|<username>|...）的 blocked 用户
#   - true：收集全部 blocked 用户（会为无个人项目的离职账号也创建账号）
#   被收集的 blocked 用户由步骤 2 创建账号并写入 users_to_block.txt，迁移完成后用步骤 4 统一重新 block
#
# 收集策略（两阶段）：
# - Phase A：对 repos.txt 中出现的所有 group namespace 去重后拉取 group members
#   - 这是“继承权限”的主要来源（很多用户并不是项目直接成员，而是通过 group 成员继承）
#   - v4 优先尝试 `members/all`（含继承），再回退 `members`
#   - v3 只有 `members`，且不同旧版本分页行为可能不一致，脚本有防死循环处理
# - Phase B：逐项目补充 owner/creator 与项目直接成员
#   - 个人项目 members 常为空，但 owner 信息通常存在，需额外补齐
#   - v4 优先 `projects/:id/members/all`，回退 `members`
#   - v3 仅 `members`
#
# 输入文件（位于 WORKDIR，默认 `./gitlab-migration`）：
# - repos.txt（必须先执行 `./gitlab-migrate.sh 1` 生成）
#
# 输出文件（位于 WORKDIR）：
# - users.txt：old_id|username|email|name|state
#
# 依赖：
# - curl、jq
#
# 权限要求（常见坑）：
# - 旧实例上读取用户 email 在很多环境需要管理员权限（否则 /users/:id 返回不含 email 或被拒绝）
# - 若 users.txt 里大量 “no email / skipped”，通常是 token 权限不足或实例对非管理员隐藏敏感字段
#
# 重跑语义：
# - 每次执行会重新收集并覆盖 users.txt（以 repos.txt 指定的项目范围为准）
# - 会自动跳过 bot 与非 active 用户（避免在新实例创建无用账号）
#

set -euo pipefail

source "$(dirname "${BASH_SOURCE[0]}")/common.sh"
load_config
init_workdir
begin_step "用户步骤 1"
fix_repos_txt

OLD_API=$(resolve_api_version old)

# blocked 用户收集范围（默认 false）：
# - false    ：跳过所有 blocked 用户
# - personal ：只收集在 repos.txt 中拥有个人项目（user|<username>|...）的 blocked 用户（推荐）
# - true     ：收集全部 blocked 用户
# 被收集的 blocked 用户由步骤 2 创建账号并记录到 users_to_block.txt，步骤 4 负责重新 block。
INCLUDE_BLOCKED_USERS="${INCLUDE_BLOCKED_USERS:-false}"

# 该用户名是否是 repos.txt 中某些个人项目的 namespace
user_owns_personal_project() {
  local username=$1
  [[ -s repos.txt ]] || return 1
  grep -qF "user|${username}|" repos.txt
}

if [[ ! -s repos.txt ]]; then
  echo "[ERROR] repos.txt 不存在或为空"
  echo "请先执行: ./gitlab-migrate.sh 1"
  exit 1
fi

echo "[INFO] USER STEP 1: Fetch users with project access (api/${OLD_API})..."

# seen_user_ids / processed_groups 使用 bash 关联数组去重：
# - seen_user_ids：全局唯一的 user_id 集合（避免同一个用户被重复写入 users.txt）
# - processed_groups：避免对同一个 group 重复拉取成员（repos.txt 中一个 group 可能包含很多项目）
declare -A seen_user_ids
declare -A processed_groups

# 注意：本脚本是 set -euo pipefail，且本函数常被单独调用（不是在 if/while 条件里）。
# 若最后一条命令返回非 0，会导致整个脚本静默退出（曾经在个人项目 owner 补齐时踩到过），
# 所以这里用 if 而不是 `[[ ... ]] && ...`，并显式 return 0。
record_user_id() {
  local uid=${1:-}
  if [[ -n "$uid" && "$uid" != "null" ]]; then
    seen_user_ids["$uid"]=1
  fi
  return 0
}

# 从用户列表响应中按 username 精确取 id（空结果输出空字符串，不返回非 0）
_filter_user_id() {
  local resp="${1:-[]}"
  local username=$2

  echo "$resp" | jq -r --arg u "$username" '
    if type == "array" then
      ([.[] | select(.username == $u)] | .[0].id // empty)
    else
      (.id // empty)
    end
  ' 2>/dev/null || true
}

# 按 username 精确匹配用户 id
# v4 的 ?username= 正常；v3 会忽略该参数直接返回全量第一页，
# 因此依次尝试 username 过滤 → search → 分页扫描本地精确匹配。
lookup_user_id_by_username() {
  local username=$1
  local resp uid page=1 count max_pages=200

  resp=$(gitlab_curl_json "$OLD_GITLAB" "$OLD_TOKEN" "$OLD_API" \
    "/users?username=$(urlencode "$username")" 2>/dev/null) || resp=""
  uid=$(_filter_user_id "$resp" "$username")
  if [[ -n "$uid" ]]; then
    echo "$uid"
    return 0
  fi

  resp=$(gitlab_curl_json "$OLD_GITLAB" "$OLD_TOKEN" "$OLD_API" \
    "/users?search=$(urlencode "$username")" 2>/dev/null) || resp=""
  uid=$(_filter_user_id "$resp" "$username")
  if [[ -n "$uid" ]]; then
    echo "$uid"
    return 0
  fi

  while [[ "$page" -le "$max_pages" ]]; do
    resp=$(gitlab_curl_json "$OLD_GITLAB" "$OLD_TOKEN" "$OLD_API" \
      "/users?per_page=100&page=${page}" 2>/dev/null) || return 1
    uid=$(_filter_user_id "$resp" "$username")
    if [[ -n "$uid" ]]; then
      echo "$uid"
      return 0
    fi
    count=$(echo "$resp" | jq 'if type == "array" then length else 0 end' 2>/dev/null) || count=0
    if [[ "$count" -lt 100 ]]; then
      break
    fi
    page=$((page + 1))
  done

  return 1
}

count_seen_users() {
  local n=0
  for _k in "${!seen_user_ids[@]}"; do
    n=$((n + 1))
  done
  echo "$n"
}

# 从 members API 路径拉取成员；返回本次新增的用户数
ingest_members() {
  local members_path=$1
  local label=$2
  local before
  before=$(count_seen_users)
  local members fetch_status=0

  # 注意：必须用命令替换捕获输出，不能用 `done < <(...)`。
  # 进程替换在子 shell 中执行，里面的 `|| fetch_status=1` 赋值父 shell 读不到，
  # 会出现“拉取失败却打印 +0 user(s)”的假成功（例如含 "." 的 project 路径）。
  if ! members=$(gitlab_fetch_members "$OLD_GITLAB" "$OLD_TOKEN" "$OLD_API" "$members_path"); then
    fetch_status=1
  fi

  while IFS= read -r member; do
    if [[ -n "$member" ]]; then
      record_user_id "$(echo "$member" | jq -r '.id')"
    fi
  done <<< "$members"

  local added=$(($(count_seen_users) - before))
  if [[ "$fetch_status" -ne 0 ]]; then
    echo "[WARN] 拉取失败: ${label} (${members_path})"
    return 1
  fi

  echo "[INFO] ${label}: +${added} user(s)"
  return 0
}

# 拉取 Group 成员；依次尝试 path、numeric id；v4 额外尝试 members/all
ingest_group_members() {
  local group_path=$1
  local group_id=$2
  local group_encoded

  [[ -n "$group_path" ]] || return 0

  # 旧版 GitLab 上 group 可能既支持 path 又支持 numeric id，两者在不同版本/权限下可用性不同，
  # 这里会尽量解析出 group_id，并对 path/id 都尝试拉 members，提高兼容性。
  if [[ -z "$group_id" ]]; then
    group_id=$(gitlab_curl_json "$OLD_GITLAB" "$OLD_TOKEN" "$OLD_API" \
      "/groups/$(urlencode "$group_path")" 2>/dev/null | jq -r '.id // empty') || group_id=""
  fi

  group_encoded=$(urlencode "$group_path")

  if [[ "$OLD_API" == "v4" ]]; then
    # v4: members/all 能返回“继承成员”（例如来自父级 group / shared group），更接近真实可访问用户集合
    ingest_members "/groups/${group_encoded}/members/all" "group ${group_path} members/all" || true
    [[ -n "$group_id" ]] && ingest_members "/groups/${group_id}/members/all" "group ${group_id} members/all" || true
  fi

  # v3: 只有 members（直接成员）；v4 也保留 members，用作 members/all 失败时的兜底
  ingest_members "/groups/${group_encoded}/members" "group ${group_path} members" || true
  [[ -n "$group_id" ]] && ingest_members "/groups/${group_id}/members" "group id ${group_id} members" || true
}

# 项目 owner / creator（个人项目 members 常为 []）
ingest_project_owners() {
  local project_detail=$1
  local project_path=$2
  local before
  before=$(count_seen_users)
  local uid kind owner_id username

  # 个人项目常见现象：/projects/:id/members 返回空数组，但 owner/creator 信息仍然可靠。
  # 因此这里优先从项目详情补齐 owner/creator，以及 namespace.owner_id / namespace.path 对应的用户。
  while IFS= read -r uid; do
    record_user_id "$uid"
  done < <(echo "$project_detail" | jq -r '
    [.owner.id, .creator_id] | map(select(. != null)) | unique[] | tostring
  ')

  kind=$(echo "$project_detail" | jq -r '.namespace.kind // empty')
  [[ "$kind" == "user" || "$kind" == "" && $(echo "$project_detail" | jq -r '.namespace.owner_id // empty') != "" ]] || return 0

  owner_id=$(echo "$project_detail" | jq -r '.namespace.owner_id // empty')
  record_user_id "$owner_id"

  username=$(echo "$project_detail" | jq -r '.namespace.path // empty')
  [[ -n "$username" ]] || return 0

  record_user_id "$(lookup_user_id_by_username "$username" || true)"

  local added=$(($(count_seen_users) - before))
  if [[ "$added" -gt 0 ]]; then
    echo "[INFO] ${project_path} owners: +${added} user(s)"
  fi
}

# 阶段 A: 仅为 group 命名空间拉取成员（个人项目无 Group）
echo "[INFO] Phase A: group members from repos.txt"
while IFS= read -r line || [[ -n "${line:-}" ]]; do
  [[ -z "${line:-}" ]] && continue
  read_repo_fields "$line"

  [[ "$REPO_KIND" == "group" ]] || continue
  [[ -n "${processed_groups[$REPO_NAMESPACE]:-}" ]] && continue
  processed_groups["$REPO_NAMESPACE"]=1

  echo "[GROUP] $REPO_NAMESPACE"
  ingest_group_members "$REPO_NAMESPACE" ""
done < repos.txt

# 阶段 B: 逐项目补充 owner 与直接成员
echo "[INFO] Phase B: per-project owners and direct members"
while IFS= read -r line || [[ -n "${line:-}" ]]; do
  [[ -z "${line:-}" ]] && continue
  read_repo_fields "$line"

  project_path="$REPO_NAMESPACE/$REPO_PROJECT"
  encoded=$(urlencode "$project_path")
  echo "[PROJECT] $project_path"

  project_detail=$(gitlab_curl_json "$OLD_GITLAB" "$OLD_TOKEN" "$OLD_API" "/projects/${encoded}" 2>/dev/null) || project_detail="{}"
  ingest_project_owners "$project_detail" "$project_path"

  if [[ "$OLD_API" == "v4" ]]; then
    # v4: members/all 覆盖继承成员；失败时回退到 members（直接成员）
    ingest_members "/projects/${encoded}/members/all" "project ${project_path} members/all" \
      || ingest_members "/projects/${encoded}/members" "project ${project_path} members" || true
  else
    # v3: 仅支持 members（直接成员），因此 Phase A 的 group members 补齐尤为重要
    ingest_members "/projects/${encoded}/members" "project ${project_path} members" || true
  fi

  echo "[INFO] done: $project_path"
done < repos.txt

if [[ $(count_seen_users) -eq 0 ]]; then
  echo "[WARN] 未找到任何项目成员"
  > users.txt
  set_step_note "未找到任何项目成员"
  exit 0
fi

echo "[INFO] Unique user ids collected: $(count_seen_users)"

users_tmp=$(mktemp)
: > "$users_tmp"
skipped=0
fetched=0
blocked_included=0

for uid in "${!seen_user_ids[@]}"; do
  detail=""
  if ! detail=$(gitlab_curl_json "$OLD_GITLAB" "$OLD_TOKEN" "$OLD_API" "/users/$uid" 2>/dev/null); then
    echo "[WARN] 无法拉取用户详情 id=$uid，已跳过"
    skipped=$((skipped + 1))
    continue
  fi

  if [[ "$(echo "$detail" | jq -r '.bot // false')" == "true" ]]; then
    username=$(echo "$detail" | jq -r '.username // "unknown"')
    echo "[SKIP] bot user: $username (id=$uid)"
    skipped=$((skipped + 1))
    continue
  fi

  username=$(echo "$detail" | jq -r '.username')

  state=$(echo "$detail" | jq -r '.state // "active"')
  if [[ "$state" != "active" ]]; then
    case "$state" in
      blocked|ldap_blocked)
        # 按 INCLUDE_BLOCKED_USERS 决定是否收集：
        # false 全跳过；personal 只收集拥有个人项目的；true 全收集
        include_blocked=false
        if [[ "$INCLUDE_BLOCKED_USERS" == "true" ]]; then
          include_blocked=true
        elif [[ "$INCLUDE_BLOCKED_USERS" == "personal" ]] && user_owns_personal_project "$username"; then
          include_blocked=true
        fi

        if [[ "$include_blocked" == "true" ]]; then
          echo "[WARN] include blocked user: $username (state=$state)"
          blocked_included=$((blocked_included + 1))
        else
          if [[ "$INCLUDE_BLOCKED_USERS" == "personal" ]]; then
            echo "[SKIP] inactive user: $username (state=$state; 无个人项目，不需要创建账号)"
          else
            echo "[SKIP] inactive user: $username (state=$state; 需要时设置 INCLUDE_BLOCKED_USERS=true|personal)"
          fi
          skipped=$((skipped + 1))
          continue
        fi
        ;;
      *)
        echo "[SKIP] inactive user: $username (state=$state)"
        skipped=$((skipped + 1))
        continue
        ;;
    esac
  fi
  email=$(echo "$detail" | jq -r '.email // empty')
  name=$(echo "$detail" | jq -r '.name // empty')

  if [[ -z "$email" ]]; then
    echo "[WARN] no email for user: $username (id=$uid), skipped"
    skipped=$((skipped + 1))
    continue
  fi

  echo "$uid|$username|$email|$name|$state" >> "$users_tmp"
  fetched=$((fetched + 1))
done

mv "$users_tmp" users.txt

echo "[INFO] Users collected: $fetched (skipped: $skipped)"
if [[ "$blocked_included" -gt 0 ]]; then
  echo "[WARN] 其中 $blocked_included 个用户旧状态为 blocked（步骤 2 会创建并记录到 users_to_block.txt）"
fi
echo "[INFO] Output: users.txt ($(wc -l < users.txt | tr -d ' ') lines)"
set_step_note "收集 ${fetched} 个用户（跳过 ${skipped}）"
