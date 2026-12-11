#!/usr/bin/env bash
#
# 步骤 2：在新 GitLab 创建 Group（仅处理 group namespace）
#
# 目标：
# - 读取步骤 1 生成的 `repos.txt`，对其中 `namespace_kind=group` 的 namespace 在新实例创建同名 Group
# - `namespace_kind=user`（个人项目）对应的是“用户 namespace”，**不应创建 Group**，否则会与 username 冲突
# - 创建时尽量对齐旧实例 Group 可见性（`MIGRATE_VISIBILITY=true` 时）：
#   - 优先读取旧实例 Group API 的 visibility / visibility_level
#   - 取不到时按组内最宽松项目可见性推断（项目可见性不能高于父 Group）
#   - 仍取不到则按 private（目标实例默认值）
#   - 已存在的 Group 不会被本步骤修改；需要回填请运行 `./gitlab-migrate.sh 7`
#
# 输入文件（位于 WORKDIR，默认 `./gitlab-migration`）：
# - repos.txt
#
# 输出文件（位于 WORKDIR）：
# - groups_created.txt：记录本次新创建的 Group path（便于审计/排错）
#
# 依赖：
# - curl、jq
#
# 行为与重跑语义：
# - 脚本会对每个 group namespace 去重处理（同一个 namespace 只处理一次）
# - 若 Group 已存在则输出 [SKIP] 并跳过；可安全重复执行（幂等）
#
# 风险与注意：
# - 该步骤会通过 API 在目标实例创建资源（写入操作）
# - 如果你误把个人 namespace 当成 Group 创建，会导致后续“创建同名用户失败”
#   （因为 GitLab 的 username 与顶级 group path 共享命名空间）
#

set -euo pipefail

source "$(dirname "${BASH_SOURCE[0]}")/common.sh"
load_config
init_workdir
begin_step "步骤 2"
fix_repos_txt

NEW_API=$(resolve_api_version new)
MIGRATE_VISIBILITY=${MIGRATE_VISIBILITY:-true}

echo "[INFO] STEP 2: Creating groups (skip user namespaces)..."
failed=0

declare -A processed_groups

while IFS= read -r line || [[ -n "${line:-}" ]]; do
  [[ -z "${line:-}" ]] && continue
  read_repo_fields "$line"

  if [[ "$REPO_KIND" == "user" ]]; then
    echo "[SKIP] user namespace, no group: $REPO_NAMESPACE/$REPO_PROJECT"
    continue
  fi

  [[ -n "${processed_groups[$REPO_NAMESPACE]:-}" ]] && continue
  processed_groups["$REPO_NAMESPACE"]=1

  echo "[GROUP] $REPO_NAMESPACE"

  # 按 path 精确判断是否已存在（优于 search：不会误匹配同名片段）
  group_json=$(gitlab_curl_json "$NEW_GITLAB" "$NEW_TOKEN" "$NEW_API" \
    "/groups/$(urlencode "$REPO_NAMESPACE")" 2>/dev/null) || group_json=""
  group_id=$(echo "$group_json" | jq -r 'if type == "object" then (.id // empty) else empty end' 2>/dev/null || true)

  if [[ -n "${group_id:-}" ]]; then
    echo "[SKIP] group exists: $REPO_NAMESPACE"
    continue
  fi

  # Group 可见性：优先取旧实例 Group API；取不到时按组内项目推断，再不行按 private
  target_vis=""
  if [[ "$MIGRATE_VISIBILITY" == "true" ]]; then
    resolve_old_group_visibility "$REPO_NAMESPACE"
    target_vis=$OLD_GROUP_VIS
    case "$OLD_GROUP_VIS_SOURCE" in
      explicit)
        echo "[INFO] old group visibility: $target_vis"
        ;;
      inferred)
        echo "[WARN] 旧实例未返回 group 可见性，按组内项目推断为 $target_vis: $REPO_NAMESPACE"
        ;;
      *)
        echo "[WARN] 无法确定旧实例 group 可见性，按 private 创建: $REPO_NAMESPACE"
        ;;
    esac
  else
    echo "[INFO] MIGRATE_VISIBILITY=false，使用目标实例默认可见性"
  fi

  data="name=$REPO_NAMESPACE&path=$REPO_NAMESPACE"
  [[ -n "$target_vis" ]] && data="$data&visibility=$target_vis"

  resp=$(curl -s --request POST \
    --header "PRIVATE-TOKEN: $NEW_TOKEN" \
    --data "$data" \
    "$NEW_GITLAB/api/${NEW_API}/groups")

  if echo "$resp" | jq -e '.id? != null' >/dev/null 2>&1; then
    echo "$REPO_NAMESPACE" >> groups_created.txt
    echo "[CREATED] group: $REPO_NAMESPACE (visibility=${target_vis:-default})"
  else
    msg=$(echo "$resp" | jq -c 'if .message then .message elif .error then .error else . end' 2>/dev/null | head -n 1 || true)
    echo "[ERROR] create group failed: $REPO_NAMESPACE -> ${msg:-$resp}"
    echo "[HINT] 若为 400/403，请检查新实例是否禁用了 public/internal 可见性"
    failed=$((failed + 1))
  fi

done < repos.txt

if [[ "$failed" -gt 0 ]]; then
  mark_step_failed "创建失败 ${failed} 个 Group"
fi
