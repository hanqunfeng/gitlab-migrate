#!/usr/bin/env bash
#
# 步骤 5：并行 push（mirror）到新 GitLab
#
# 目标：
# - 遍历步骤 4 生成的本地裸仓库目录 `{namespace}/{project}.git/`
# - 对每个裸仓库执行 `git push --mirror` 推送到新实例同路径项目
#
# 输入目录（位于 WORKDIR，默认 `./gitlab-migration`）：
# - {namespace}/{project}.git/
#
# 输出文件（位于 WORKDIR）：
# - success.log：本次 push 成功的项目列表（每行：`[OK] namespace/project`）
# - fail.log：本次 push 失败的项目列表（每行：`[FAIL] namespace/project`）
# - history/success-时间戳.log、history/fail-时间戳.log：开始前挪走的上一次结果
#
# 每次执行前若这两个文件非空，会先移入 history/，再从空文件开始写。
# 步骤 6 只统计当前的 success.log / fail.log。
#
# 依赖：
# - git、find、xargs
#
# 并发控制：
# - 使用 `xargs -P $CONCURRENCY` 并行 push
# - 并发数由 `scripts/config.sh` 的 `CONCURRENCY` 控制（默认 6）
#
# 认证方式（由 config.sh 的 GIT_PROTOCOL 决定，默认 https）：
# - https：使用 `NEW_TOKEN` 通过 GitLab 的 HTTP Basic 方式鉴权
#   用户名优先使用 Token 所属用户的真实 username；解析失败时回退 `oauth2`
# - ssh：把 `NEW_GITLAB/namespace/project.git` 换成 git@主机:路径.git，使用本机 SSH 密钥
# - 脚本不会在日志中输出 token
#
# 行为与重跑语义：
# - 本步骤不会自动跳过已成功项目；重复执行会再次对所有裸仓库尝试 push
# - 没有任何分支/标签的空仓库直接跳过，记入 success.log，不发起 push、不重试
# - 网络中断会按 GIT_RETRY_TIMES 重试；远端 Out of memory 不重试，记入 fail.log 后继续其他仓库
# - 建议用本次的 fail.log 决定要不要只重试失败项；上一次的结果在 history/
#
# 注意：
# - push --mirror 会覆盖目标仓库 refs（分支/标签等）；目标项目应为空或确认允许覆盖
# - 并发过高可能导致新实例限流、HTTP 502/503、或网络/IO 饱和；可适当降低 CONCURRENCY
#

set -euo pipefail

source "$(dirname "${BASH_SOURCE[0]}")/common.sh"
load_config
init_workdir
begin_step "步骤 5"

echo "[INFO] STEP 5: push to new GitLab (${GIT_PROTOCOL:-https})"

# 上次结果挪到 history/，本次从空文件开始。步骤 6 只统计这一次。
rotate_push_logs() {
  local ts f dest
  ts=$(date +%Y%m%d-%H%M%S)
  mkdir -p history
  for f in success.log fail.log; do
    if [[ -s "$f" ]]; then
      dest="history/${f%.log}-${ts}.log"
      mv "$f" "$dest"
      echo "[INFO] 上次的 $f 已保留为 $dest"
    fi
    : > "$f"
  done
}
rotate_push_logs

if [[ "${GIT_PROTOCOL:-https}" == "ssh" ]]; then
  echo "[INFO] git transport: ssh（本机 SSH 密钥；按 NEW_GITLAB 主机名替换为 git@主机:路径）"
  NEW_GIT_USER=""
elif [[ "${GIT_PROTOCOL:-https}" != "https" ]]; then
  echo "[ERROR] GIT_PROTOCOL 只能是 https 或 ssh，当前为: ${GIT_PROTOCOL}" >&2
  exit 1
else
  # Basic 认证用户名优先用 Token 所属用户；解析失败时回退 oauth2（现代 v4 忽略用户名）
  NEW_GIT_USER=$(resolve_token_username new 2>/dev/null) || true
  if [[ -z "${NEW_GIT_USER:-}" ]]; then
    NEW_GIT_USER="oauth2"
    echo "[WARN] 无法解析 NEW_TOKEN 所属用户名，回退使用 oauth2（仅现代 v4 可用）"
  else
    echo "[INFO] git HTTP auth user: ${NEW_GIT_USER}"
  fi
fi

push_repo() {
  local dir=${1#./}  # 去掉 find 输出的 ./ 前缀

  # 从路径解析 group 和 project，如 android/tool.git -> group=android, project=tool
  group=$(dirname "$dir")
  project=$(basename "$dir" .git)

  if [[ "$group" == "." ]]; then
    echo "[FAIL] invalid repo path: $1" >> fail.log
    echo "[ERROR] invalid repo path: $1 (missing group)"
    return 1
  fi

  url=$(git_transport_url "${NEW_GITLAB%/}/$group/$project.git") || {
    echo "[FAIL] $group/$project" >> fail.log
    echo "[ERROR] 无法生成 push 地址: $group/$project"
    return 1
  }

  cd "$dir"

  # 空仓库没有任何分支/标签。git push --mirror 会失败并打印
  # “the remote end hung up unexpectedly”，被误判成网络中断后空转重试。
  # 步骤 3 已经在新实例建好空项目，这里没有可推的提交。
  local show_rc=0
  git show-ref --quiet || show_rc=$?
  if [[ "$show_rc" -eq 1 ]]; then
    echo "[SKIP] empty $group/$project"
    echo "[OK] $group/$project" >> ../../success.log
    cd - > /dev/null
    return 0
  fi

  echo "[PUSH] $url"

  # GIT_TERMINAL_PROMPT=0：凭据缺失/被拒时直接失败，避免等待交互输入而挂起
  # HTTPS 使用 NEW_TOKEN，日志中不暴露 token；SSH 使用本机密钥
  # 网络中断由 git_retry_loop 重试；Out of memory 返回 10，不重试
  local push_rc=0
  if [[ "${GIT_PROTOCOL:-https}" == "ssh" ]]; then
    GIT_SSH_COMMAND="${GIT_SSH_COMMAND:-ssh -o BatchMode=yes}" \
      GIT_TERMINAL_PROMPT=0 \
      git_retry_loop new : -- \
      git push --mirror "$url" || push_rc=$?
  else
    GIT_TERMINAL_PROMPT=0 \
      git_retry_loop new : -- \
      git -c "credential.helper=!f() { echo \"username=${NEW_GIT_USER}\"; echo \"password=${NEW_TOKEN}\"; }; f" \
      push --mirror "$url" || push_rc=$?
  fi

  if [[ "$push_rc" -eq 0 ]]; then
    echo "[OK] $group/$project" >> ../../success.log
  else
    echo "[FAIL] $group/$project" >> ../../fail.log
    if [[ "$push_rc" -ne 10 && "$push_rc" -ne 11 && "$push_rc" -ne 12 ]]; then
      if [[ "${GIT_PROTOCOL:-https}" == "ssh" ]]; then
        echo "[HINT] 请确认公钥已加到新 GitLab，且该账号有权限推送 $group/$project。" >&2
      else
        echo "[HINT] 请确认 NEW_TOKEN 具备 write_repository，且有权限推送 $group/$project。" >&2
      fi
    fi
  fi

  cd - > /dev/null
}

# export 供 xargs 启动的子 bash 进程调用 push_repo 函数
# 这是 Bash 的一个“非直观点”：xargs 启动新 shell 时不会继承当前 shell 的函数定义，
# 必须 export -f 才能在子进程里调用 push_repo。
export -f push_repo
export -f git_transport_url
export -f git_failure_kind
export -f git_print_oom_hint
export -f git_print_hostkey_hint
export -f git_retry_loop
export NEW_GITLAB
export NEW_TOKEN
export NEW_GIT_USER
export GIT_PROTOCOL
export GIT_RETRY_TIMES
export GIT_RETRY_INTERVAL

xargs_rc=0
find . -type d -name "*.git" | xargs -n 1 -P "$CONCURRENCY" bash -c '
  push_repo "$0"
' || xargs_rc=$?

ok_count=$(grep -c '^\[OK\]' success.log 2>/dev/null || true)
fail_count=$(grep -c '^\[FAIL\]' fail.log 2>/dev/null || true)
note="成功 ${ok_count}，失败 ${fail_count}"
if [[ "$fail_count" -gt 0 || "$xargs_rc" -ne 0 ]]; then
  mark_step_failed "${note}。详见 fail.log"
  [[ "$xargs_rc" -ne 0 ]] && exit "$xargs_rc"
else
  set_step_note "$note"
fi
