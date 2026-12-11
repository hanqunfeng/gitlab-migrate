#!/usr/bin/env bash
#
# GitLab 迁移 — 共享工具函数库（被所有 step 脚本 source）
#
# 本文件集中放置“跨脚本复用”的能力，目标是：
# - 统一配置加载（scripts/config.sh）
# - 统一工作目录初始化（WORKDIR）
# - 统一 repos.txt 解析（兼容历史格式）
# - 统一 API 版本解析（old/new）
# - 统一 GitLab API 请求与 JSON 校验（避免 HTML 重定向/非 JSON 响应导致脚本误判）
# - 统一 members 分页拉取逻辑（兼容 v3/v4 差异，并避免旧版忽略 page 参数导致死循环）
#
# 约定：
# - 运行时工作目录由 `config.sh` 的 WORKDIR 控制（默认 `./gitlab-migration`）
# - 所有 step 脚本都会 `init_workdir` 后在工作目录内读写 repos.txt/users.txt 等文件
# - 本文件不直接“执行步骤”，只提供函数
#
# 常用函数速览：
# - load_config                 加载 scripts/config.sh（不存在则提示复制模板）
# - init_workdir                创建并进入 WORKDIR
# - begin_step                   登记步骤名，退出时打印完成或失败
# - set_step_note                结束语中附加一行说明（成功时）
# - mark_step_failed             正常退出也标记为未全部成功，并可附加说明
# - fix_repos_txt               修复 repos.txt 末尾无换行导致 while read 漏行的问题
# - read_repo_fields            解析 repos.txt 行，输出到 REPO_* 变量（兼容旧格式）
# - resolve_api_version         读取 OLD_GITLAB_API_VERSION / NEW_GITLAB_API_VERSION
# - normalize_visibility        统一可见性取值（兼容 v3 数字 visibility_level）
# - visibility_rank             可见性排序（private < internal < public）
# - json_visibility             从项目/Group JSON 提取可见性
# - resolve_old_group_visibility 查询旧实例 Group 可见性（失败时按项目推断）
# - resolve_token_username      解析 Token 所属用户名（HTTP git 认证需真实用户名）
# - urlencode                   URL 编码（GitLab API 路径参数必须编码斜杠）
# - gitlab_curl_json            发起 API 请求并校验 JSON（检测登录页/重定向）
# - gitlab_fetch_members        拉取 members/members(all) 的分页列表（逐行输出 JSON 对象）
# - resolve_user_namespace_id   解析目标实例用户 namespace_id（用于创建个人项目）
# - git_transport_url           按 GIT_PROTOCOL 把 HTTP(S) 仓库地址换成 clone/push 用的地址
# - git_failure_kind            根据 git 输出区分内存不足 / 主机指纹 / 网络中断 / 其他失败
# - git_print_oom_hint          打印远端内存不足时的处理说明
# - git_print_hostkey_hint      打印 SSH 主机指纹未信任时的处理说明
# - git_retry_loop              执行 git 命令；仅网络中断按次数重试
#

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

# 加载 scripts/config.sh；若不存在则提示从 config.example.sh 复制
load_config() {
  local config_file="$SCRIPT_DIR/config.sh"

  if [[ ! -f "$config_file" ]]; then
    echo "[ERROR] 未找到 scripts/config.sh"
    echo ""
    echo "首次使用请执行:"
    echo "  cp scripts/config.example.sh scripts/config.sh"
    echo "  # 编辑 scripts/config.sh，填入 GitLab 地址和 Token"
    exit 1
  fi

  # shellcheck source=config.sh
  source "$config_file"
}

# 创建并进入工作目录；所有步骤的数据文件都写在此目录下
init_workdir() {
  mkdir -p "$PROJECT_ROOT/$WORKDIR"
  cd "$PROJECT_ROOT/$WORKDIR"
}

# 登记当前步骤。脚本任意退出（含 exit 1）时打印一次结束横幅。
# 硬失败（退出码非 0）或调用过 mark_step_failed 时，横幅为未全部成功。
# 退出码保持原值，避免打断 ./gitlab-migrate.sh 4 5 6 这类串联。
begin_step() {
  STEP_END_LABEL=$1
  STEP_END_NOTE=""
  STEP_END_FAILED=0
  trap 'print_step_end' EXIT
}

set_step_note() {
  STEP_END_NOTE=$1
}

mark_step_failed() {
  STEP_END_FAILED=1
  [[ -n "${1:-}" ]] && STEP_END_NOTE=$1
}

print_step_end() {
  local rc=$?
  trap - EXIT
  echo ""
  echo "========================================"
  if [[ "$rc" -ne 0 || "${STEP_END_FAILED:-0}" -eq 1 ]]; then
    echo "[FAIL] ${STEP_END_LABEL:-步骤} 结束，未全部成功"
  else
    echo "[DONE] ${STEP_END_LABEL:-步骤} 完成"
  fi
  if [[ -n "${STEP_END_NOTE:-}" ]]; then
    echo "$STEP_END_NOTE"
  fi
  echo "========================================"
  exit "$rc"
}

# repos.txt 最后一行若无换行符，bash 的 while read 会跳过该行。
# 在读取 repos.txt 之前调用，确保每一行都能被正确处理。
fix_repos_txt() {
  local f="repos.txt"
  [[ -s "$f" ]] || return 0
  [[ $(tail -c1 "$f") == $'\n' ]] || echo >> "$f"
}

# 按 GIT_PROTOCOL 得到实际 clone/push 地址。repos.txt 与 NEW_GITLAB 仍是 HTTP(S)。
# - https（默认）：原样返回
# - ssh：https://host[:port]/group/project.git -> git@host:group/project.git
#   HTTP 端口不会带进 SSH 地址；SSH 默认走 22，自定义端口请用 ~/.ssh/config
git_transport_url() {
  local url=$1
  local proto=${GIT_PROTOCOL:-https}
  local rest hostport host path

  case "$proto" in
    https)
      printf '%s\n' "$url"
      return 0
      ;;
    ssh)
      ;;
    *)
      echo "[ERROR] GIT_PROTOCOL 只能是 https 或 ssh，当前为: ${proto}" >&2
      return 1
      ;;
  esac

  if [[ "$url" == git@*:* ]]; then
    printf '%s\n' "$url"
    return 0
  fi

  rest=${url#http://}
  rest=${rest#https://}
  if [[ "$rest" == "$url" ]]; then
    echo "[ERROR] 无法把仓库地址转成 SSH: $url" >&2
    return 1
  fi

  hostport=${rest%%/*}
  path=${rest#*/}
  path=${path#/}
  host=${hostport%%:*}
  host=${host#*@}

  if [[ -z "$host" || -z "$path" || "$path" == "$rest" ]]; then
    echo "[ERROR] 无法把仓库地址转成 SSH: $url" >&2
    return 1
  fi

  printf 'git@%s:%s\n' "$host" "$path"
}

# 根据 git 的输出判断失败类型：oom / hostkey / network / other
# Out of memory 经常连带打出 early EOF，必须先识别内存不足，避免被当成网络中断重试。
git_failure_kind() {
  local log=$1
  if grep -qiE 'out of memory|malloc failed' "$log"; then
    printf 'oom\n'
  elif grep -qiE 'host key verification failed|remote host identification has changed' "$log"; then
    printf 'hostkey\n'
  elif grep -qiE 'curl \(56\)|curl 56|unexpected eof|early EOF|the remote end hung up|RPC failed|Connection reset by peer|Connection timed out|Connection closed by|Broken pipe|ssh_exchange_identification|kex_exchange_identification|transfer closed with outstanding|SSL routines|Could not resolve hostname|Temporary failure in name resolution|Operation timed out|Network is unreachable|No route to host|Connection refused' "$log"; then
    printf 'network\n'
  else
    printf 'other\n'
  fi
}

# side=old 表示源实例（clone），side=new 表示目标实例（push）
git_print_oom_hint() {
  local where="目标 GitLab（正在 push 的那一台）"
  if [[ "$1" == "old" ]]; then
    where="源 GitLab（正在 clone 的那一台）"
  fi
  echo "[HINT] ${where}在打包时内存不足（Out of memory / malloc failed）。" >&2
  echo "[HINT] 这不是网络中断，脚本不会重试。后面的 early EOF、possible repository corruption 是进程退出后的连带报错。" >&2
  echo "[HINT] 请登录对应的 GitLab 服务器（不是跑迁移脚本的机器）处理：" >&2
  echo "[HINT] - 步骤 4 clone 失败：改源 GitLab（旧实例）服务器" >&2
  echo "[HINT] - 步骤 5 push 失败：改目标 GitLab（新实例）服务器" >&2
  echo "[HINT] Omnibus 下打包由系统用户 git 执行；用 root 或个人账号改 git config --global 无效。" >&2
  echo "[HINT] 在该 GitLab 服务器上执行：" >&2
  echo "[HINT]   sudo -u git git config --global pack.windowMemory 100m" >&2
  echo "[HINT]   sudo -u git git config --global pack.threads 1" >&2
  echo "[HINT]   sudo -u git git config --global pack.deltaCacheSize 128m" >&2
  echo "[HINT] 内存长期紧张时给这台 GitLab 服务器加 swap，然后再重跑当前步骤。" >&2
}

# Host key verification failed：本机还没信任这台 GitLab 的主机指纹。
# 账号公钥已经加到网页里也解决不了这个问题。
git_print_hostkey_hint() {
  local where="目标 GitLab"
  if [[ "$1" == "old" ]]; then
    where="源 GitLab"
  fi
  echo "[HINT] 这是 SSH 主机指纹校验失败（Host key verification failed），不是账号公钥没配对。" >&2
  echo "[HINT] 脚本使用 BatchMode，主机指纹不在本机 ~/.ssh/known_hosts 里时不会询问 yes/no，直接断开。" >&2
  echo "[HINT] 在跑迁移的这台机器上对${where}执行 ssh -T git@主机名。" >&2
  echo "[HINT] 出现 Are you sure you want to continue connecting 时输入 yes，看到欢迎语后再重跑当前步骤。" >&2
  echo "[HINT] 若同时还出现 REMOTE HOST IDENTIFICATION HAS CHANGED，说明该主机重装过，先删掉 known_hosts 里对应的旧行，再执行 ssh -T。" >&2
}

# 执行一条 git 命令。GIT_RETRY_TIMES 为失败后的重试次数（默认 3），间隔 GIT_RETRY_INTERVAL 秒（默认 15）。
# 用法: git_retry_loop old|new prepare_fn -- cmd...
# prepare_fn 在每次尝试前调用，clone 用它删掉残缺目录；不需要时传 :
# 返回 0 成功；10 内存不足；11 网络重试用尽；12 主机指纹未信任；1 其他失败
git_retry_loop() {
  local side=$1
  local prepare=$2
  shift 2
  if [[ "${1:-}" == "--" ]]; then
    shift
  fi

  local times=${GIT_RETRY_TIMES:-3}
  local interval=${GIT_RETRY_INTERVAL:-15}
  if ! [[ "$times" =~ ^[0-9]+$ && "$interval" =~ ^[0-9]+$ ]]; then
    echo "[ERROR] GIT_RETRY_TIMES 和 GIT_RETRY_INTERVAL 必须是非负整数" >&2
    return 1
  fi

  local log attempt=0 kind rc=1
  local errexit=0
  log=$(mktemp "${TMPDIR:-/tmp}/gitlab-migrate.XXXXXX")
  case $- in
    *e*) errexit=1 ;;
  esac

  while true; do
    attempt=$((attempt + 1))
    "$prepare"
    set +e
    "$@" 2>&1 | tee "$log"
    rc=${PIPESTATUS[0]}
    if [[ "$errexit" -eq 1 ]]; then
      set -e
    fi
    if [[ "$rc" -eq 0 ]]; then
      rm -f "$log"
      return 0
    fi
    kind=$(git_failure_kind "$log")
    if [[ "$kind" == "oom" ]]; then
      "$prepare"
      git_print_oom_hint "$side"
      rm -f "$log"
      return 10
    fi
    if [[ "$kind" == "hostkey" ]]; then
      "$prepare"
      git_print_hostkey_hint "$side"
      rm -f "$log"
      return 12
    fi
    if [[ "$kind" == "network" && "$attempt" -le "$times" ]]; then
      echo "[WARN] 网络中断，${interval} 秒后进行第 ${attempt}/${times} 次重试" >&2
      sleep "$interval"
      continue
    fi
    "$prepare"
    rm -f "$log"
    if [[ "$kind" == "network" ]]; then
      echo "[ERROR] 网络中断，已重试 ${times} 次仍失败。" >&2
      return 11
    fi
    return 1
  done
}

# 解析 repos.txt 一行（兼容旧格式 namespace|project|url）
# 调用后设置: REPO_KIND REPO_NAMESPACE REPO_PROJECT REPO_URL REPO_VISIBILITY
# - 新格式：namespace_kind|namespace|project|http_url_to_repo|visibility
# - 旧格式缺第 5 列时 REPO_VISIBILITY 为空（调用方按 unknown 处理，不要强行覆盖）
read_repo_fields() {
  local line=$1
  local f1="" f2="" f3="" f4="" f5=""

  IFS='|' read -r f1 f2 f3 f4 f5 <<< "$line"

  if [[ "$f1" == "group" || "$f1" == "user" ]] && [[ -n "${f4:-}" ]]; then
    REPO_KIND=$f1
    REPO_NAMESPACE=$f2
    REPO_PROJECT=$f3
    REPO_URL=$f4
    REPO_VISIBILITY=$(normalize_visibility "${f5:-}")
  else
    REPO_KIND="group"
    REPO_NAMESPACE=$f1
    REPO_PROJECT=$f2
    REPO_URL=$f3
    REPO_VISIBILITY=""
  fi
}

# 统一可见性取值：private|internal|public
# - v4 直接返回字符串
# - v3 使用数字 visibility_level：0=private, 10=internal, 20=public
# - 无法识别（含空值）返回空字符串，表示 unknown
normalize_visibility() {
  case "${1:-}" in
    private|internal|public) printf '%s' "$1" ;;
    0) printf 'private' ;;
    10) printf 'internal' ;;
    20) printf 'public' ;;
    *) printf '' ;;
  esac
}

# 可见性排序：数值越大越开放；unknown 返回 -1
visibility_rank() {
  case "${1:-}" in
    private) echo 0 ;;
    internal) echo 10 ;;
    public) echo 20 ;;
    *) echo -1 ;;
  esac
}

# 从 GitLab 项目/Group JSON 提取可见性（兼容 v3 visibility_level）
json_visibility() {
  local json=$1 vis
  vis=$(echo "$json" | jq -r '.visibility // empty' 2>/dev/null)
  [[ -n "$vis" ]] || vis=$(echo "$json" | jq -r '.visibility_level // empty' 2>/dev/null)
  normalize_visibility "$vis"
}

# 查询旧实例 Group 的可见性；结果写入全局变量：
#   OLD_GROUP_VIS_SOURCE = explicit | inferred | none
#   OLD_GROUP_VIS        = private|internal|public（none 时为空）
#
# 说明：
# - 优先读取旧实例 Group API 返回的 visibility（v4）或 visibility_level（v3）
# - 旧版 API 不返回该字段时，按“项目可见性不能高于父 Group”推断下限
#   （组内最宽松的项目可见性即 Group 可见性的下限，可能低估，故标记 inferred）
# - 调用前需已 cd 到 WORKDIR（会读取 repos.txt）
resolve_old_group_visibility() {
  local namespace=$1
  local api resp vis

  OLD_GROUP_VIS_SOURCE="none"
  OLD_GROUP_VIS=""

  api=$(resolve_api_version old)

  # 先按 path 直接获取，再退回 search（兼容不同旧版/权限差异）
  resp=$(curl -s --connect-timeout 10 --max-time 60 \
    --header "PRIVATE-TOKEN: $OLD_TOKEN" \
    "$OLD_GITLAB/api/${api}/groups/$(urlencode "$namespace")")
  if ! echo "$resp" | jq -e . >/dev/null 2>&1; then
    resp=$(curl -s --connect-timeout 10 --max-time 60 \
      --header "PRIVATE-TOKEN: $OLD_TOKEN" \
      "$OLD_GITLAB/api/${api}/groups?search=$(urlencode "$namespace")")
  fi

  if echo "$resp" | jq -e . >/dev/null 2>&1; then
    vis=$(echo "$resp" | jq -r --arg p "$namespace" '
      if type == "array" then
        ([.[] | select(.path == $p or .full_path == $p)] | first) as $g
        | if $g == null then empty
          else ($g.visibility // $g.visibility_level // empty) end
      else
        (.visibility // .visibility_level // empty)
      end
    ' 2>/dev/null || true)
    vis=$(normalize_visibility "$vis")
    if [[ -n "$vis" ]]; then
      OLD_GROUP_VIS_SOURCE="explicit"
      OLD_GROUP_VIS=$vis
      return 0
    fi
  fi

  # 推断：取组内最宽松项目的可见性（没有可见性数据时保持 unknown）
  vis=$(awk -F'|' -v ns="$namespace" '
    $1 == "group" && $2 == ns && $5 != "" {
      r = ($5 == "public" ? 20 : ($5 == "internal" ? 10 : 0))
      if (r > m) m = r
      seen = 1
    }
    END {
      if (!seen) exit
      if (m == 20) print "public"
      else if (m == 10) print "internal"
      else print "private"
    }
  ' repos.txt 2>/dev/null || true)
  if [[ -n "$vis" ]]; then
    OLD_GROUP_VIS_SOURCE="inferred"
    OLD_GROUP_VIS=$vis
  fi
}

# 推断 v3 等无 namespace.kind 时的命名空间类型
infer_namespace_kind() {
  local namespace_json=$1
  local kind owner_id

  # v4: namespace.kind 会明确给出 group/user
  kind=$(echo "$namespace_json" | jq -r '.kind // empty')
  if [[ -n "$kind" ]]; then
    echo "$kind"
    return 0
  fi

  # v3（以及部分旧响应）可能没有 kind，需要通过 owner_id 推断：
  # - owner_id 为空：更像 group namespace
  # - owner_id 有值：更像 user namespace（个人项目）
  owner_id=$(echo "$namespace_json" | jq -r '.owner_id // "null"')
  if [[ "$owner_id" == "null" || -z "$owner_id" ]]; then
    echo "group"
  else
    echo "user"
  fi
}

# 从新 GitLab 获取用户个人 namespace_id（用户须已存在）
resolve_user_namespace_id() {
  local username=$1
  local api_ver user_id resp ns_id

  api_ver=$(resolve_api_version new)

  resp=$(curl -s --header "PRIVATE-TOKEN: $NEW_TOKEN" \
    "$NEW_GITLAB/api/${api_ver}/users?username=$(urlencode "$username")")
  user_id=$(echo "$resp" | jq -r 'if type == "array" then .[0].id // empty else .id // empty end')
  [[ -n "$user_id" ]] || return 1

  resp=$(curl -s --header "PRIVATE-TOKEN: $NEW_TOKEN" \
    "$NEW_GITLAB/api/${api_ver}/namespaces?search=$(urlencode "$username")")
  ns_id=$(echo "$resp" | jq -r --arg u "$username" '
    if type == "array" then
      ([.[] | select(.path == $u and .kind == "user") | .id] | first // empty)
    else empty end
  ')
  if [[ -n "$ns_id" ]]; then
    echo "$ns_id"
    return 0
  fi

  resp=$(curl -s --header "PRIVATE-TOKEN: $NEW_TOKEN" \
    "$NEW_GITLAB/api/${api_ver}/users/${user_id}")
  ns_id=$(echo "$resp" | jq -r '.namespace_id // empty')
  [[ -n "$ns_id" ]] && echo "$ns_id"
}

# URL 编码，用于 GitLab API 路径参数（如 group/project 中的斜杠）
# 额外把 "." 编码成 %2E：Rails 会把路径最后一段里的 ".xxx" 当成响应格式（format），
# 于是 `/projects/ns/foo_1.2_bar` 会被解析成 id=ns/foo_1 + format=2_bar，
# 请求落到非 API 路由并 302 到登录页 / 返回 {"error":"You need to sign in..."}。
# 编码后 id 仍能正确解析（%2E 只在 query/form 值里也等价于 "."，不影响其他调用）。
urlencode() {
  jq -nr --arg v "$1" '$v|@uri|gsub("\\."; "%2E")'
}

# 解析 GitLab API 版本（old 默认 v3，new 默认 v4）
resolve_api_version() {
  local which=$1
  if [[ "$which" == "old" ]]; then
    echo "${OLD_GITLAB_API_VERSION:-v3}"
  else
    echo "${NEW_GITLAB_API_VERSION:-v4}"
  fi
}

# 解析 Token 所属用户名（用于 HTTP git 认证）
# 注意：HTTP git 的 Basic 认证并不接受 "oauth2" 作为 Private Token / PAT 的用户名
# （"oauth2" 仅适用于 OAuth access token）。旧版 GitLab 会校验 token 属于该登录用户，
# 因此必须使用 Token 所属用户的真实 username。
# 用法: resolve_token_username old|new
resolve_token_username() {
  local which=${1:-old}
  local gitlab_url token api_ver resp

  if [[ "$which" == "old" ]]; then
    gitlab_url=$OLD_GITLAB
    token=$OLD_TOKEN
  else
    gitlab_url=$NEW_GITLAB
    token=$NEW_TOKEN
  fi
  api_ver=$(resolve_api_version "$which")

  resp=$(gitlab_curl_json "$gitlab_url" "$token" "$api_ver" "/user") || return 1
  echo "$resp" | jq -r '.username // empty'
}

# 判断 token 是否为“旧版 private_token”（不是 Personal Access Token）。
# - 旧版 GitLab 的 `GET /user` 会返回当前用户的 private_token 字段；
# - private_token 只能用于 API，**不能**用于 HTTP git 认证；
# - 新版 GitLab 不再暴露该字段，因此返回 false。
# 用法: token_is_legacy_private_token old|new   （是 private_token 时返回 0）
token_is_legacy_private_token() {
  local which=${1:-old}
  local gitlab_url token api_ver resp private_token

  if [[ "$which" == "old" ]]; then
    gitlab_url=$OLD_GITLAB
    token=$OLD_TOKEN
  else
    gitlab_url=$NEW_GITLAB
    token=$NEW_TOKEN
  fi
  api_ver=$(resolve_api_version "$which")

  resp=$(gitlab_curl_json "$gitlab_url" "$token" "$api_ver" "/user") || return 1
  private_token=$(echo "$resp" | jq -r '.private_token // empty')
  [[ -n "$private_token" && "$private_token" == "$token" ]]
}

# 带 Token 的 API 请求；若返回 HTML 登录页则报错（常见于路径未编码或 API 版本错误）
gitlab_curl_json() {
  local gitlab_url=$1
  local token=$2
  local api_version=$3
  local api_path=$4
  local resp

  resp=$(curl -s --connect-timeout 10 --max-time 60 \
    --header "PRIVATE-TOKEN: $token" \
    "${gitlab_url}/api/${api_version}${api_path}")

  # 迁移脚本依赖 JSON；但在以下场景 GitLab/反向代理常返回 HTML：
  # - Token 无效或权限不足，被重定向到登录页
  # - API 版本不匹配（例如对 11+ 访问 v3）
  # - 路径未 URL 编码（group/project 的斜杠导致路由错误/重定向）
  # 因此这里做“快速 HTML 识别”，避免把 HTML 当 JSON 继续 jq 解析。
  if [[ "$resp" == \<html* ]] || [[ "$resp" == *"You are being"* ]]; then
    echo "[ERROR] API 返回 HTML 重定向，而非 JSON: ${gitlab_url}/api/${api_version}${api_path}" >&2
    echo "[ERROR] 常见原因: group/project 路径未 URL 编码，或 API 版本与实例不匹配" >&2
    return 1
  fi

  # 严格校验 JSON：如果不是 JSON，直接报错并打印响应片段，方便定位权限/网关报错。
  if ! echo "$resp" | jq -e . >/dev/null 2>&1; then
    echo "[ERROR] API 返回非 JSON: ${gitlab_url}/api/${api_version}${api_path}" >&2
    echo "[ERROR] 响应片段: ${resp:0:200}" >&2
    return 1
  fi

  printf '%s' "$resp"
}

# 分页拉取 members 或 members/all，逐条输出成员 JSON（每行一个对象）
gitlab_fetch_members() {
  local gitlab_url=$1
  local token=$2
  local api_version=$3
  local members_path=$4
  local page=1

  while true; do
    local resp count
    resp=$(gitlab_curl_json "$gitlab_url" "$token" "$api_version" "${members_path}?per_page=100&page=${page}") || return 1

    if echo "$resp" | jq -e 'type == "object" and (.message? != null or .error? != null)' >/dev/null 2>&1; then
      echo "[WARN] API 错误: ${members_path} -> $(echo "$resp" | jq -r '.message // .error')" >&2
      return 1
    fi

    count=$(echo "$resp" | jq 'if type == "array" then length else 0 end')
    [[ "$count" -eq 0 ]] && break

    echo "$resp" | jq -c '.[]'

    # 不足一页视为最后一页：
    # - 大多数端点会在最后一页返回 < per_page 的数量
    # - 更关键的是：旧版 v3 有时会忽略 page 参数，导致每次都返回同一页（永远 length==100）
    #   这里用“<100 则停止”的策略避免死循环；代价是如果服务端真的总是 100/页但最后一页也 100，
    #   可能需要改用响应头分页信息（但旧版并不总提供），因此当前策略更偏“迁移稳定性优先”。
    [[ "$count" -lt 100 ]] && break
    page=$((page + 1))
  done
}

# 交互确认；传入 --force 时跳过（便于脚本化调用）
require_force_or_confirm() {
  local message=$1
  local force=${2:-false}

  if [[ "$force" == "true" ]]; then
    return 0
  fi

  echo "$message"
  read -r -p "确认继续? [y/N] " answer
  case "${answer,,}" in
    y|yes) return 0 ;;
    *) echo "[ABORT] 已取消"; return 1 ;;
  esac
}
