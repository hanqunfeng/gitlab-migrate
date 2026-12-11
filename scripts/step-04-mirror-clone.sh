#!/usr/bin/env bash
#
# 步骤 4：Mirror clone 源仓库到本地（生成裸仓库目录）
#
# 目标：
# - 读取 repos.txt 中的 http_url_to_repo，对每个项目执行 `git clone --mirror`
# - mirror 裸仓库会包含所有 refs（branches/tags）与远端配置，适合后续 `git push --mirror`
#
# 输入文件（位于 WORKDIR，默认 `./gitlab-migration`）：
# - repos.txt
#
# 输出目录（位于 WORKDIR）：
# - {namespace}/{project}.git/（裸仓库目录，namespace 可能是 group path 或 username）
#
# 依赖：
# - git
# - curl/jq 不直接使用，但依赖 `scripts/config.sh` 里的 token 等配置
#
# 认证方式（由 config.sh 的 GIT_PROTOCOL 决定，默认 https）：
# - https：使用 `OLD_TOKEN` 通过 GitLab 的 HTTP Basic 方式鉴权
#   用户名默认取 Token 所属用户的真实 username（脚本通过 `GET /user` 自动解析）
#   也可用 config.sh 的 OLD_GIT_USER / OLD_GIT_PASSWORD 覆盖
#   PAT 走 HTTP git 需要 GitLab >= 8.11；更老的实例须用 OLD_GIT_PASSWORD
# - ssh：把 repos.txt 里的 HTTPS 地址换成 git@主机:路径.git，使用本机 SSH 密钥
#   不需要 HTTP 密码；API 仍使用 OLD_TOKEN
# - 脚本不会在日志中输出 token/密码
#
# 行为与重跑语义：
# - 若本地目标目录已存在则 [SKIP] 并跳过；可安全重跑（断点续传）
# - 网络中断会按 GIT_RETRY_TIMES 重试；远端 Out of memory 不重试，并打印处理说明
# - clone 失败会删除不完整目录，避免下次被 [SKIP] 误判
#
# 注意：
# - 该步骤对旧实例只有读操作，但会产生大量网络与磁盘 IO（仓库大/数量多时耗时明显）
# - 若旧实例启用了自签证书，可能需要在 git/curl 层面额外处理证书信任
#

set -euo pipefail

source "$(dirname "${BASH_SOURCE[0]}")/common.sh"
load_config
init_workdir
fix_repos_txt
begin_step "步骤 4"

echo "[INFO] STEP 4: mirror clone (${GIT_PROTOCOL:-https})"

if [[ "${GIT_PROTOCOL:-https}" == "ssh" ]]; then
  echo "[INFO] git transport: ssh（本机 SSH 密钥；repos.txt 仍是 HTTPS，clone 时替换前缀）"
elif [[ "${GIT_PROTOCOL:-https}" != "https" ]]; then
  echo "[ERROR] GIT_PROTOCOL 只能是 https 或 ssh，当前为: ${GIT_PROTOCOL}" >&2
  exit 1
else
# git HTTP 认证凭据：
# - 用户名：优先 OLD_GIT_USER，否则用 OLD_TOKEN 所属用户的真实 username
#   （Basic 认证不接受 oauth2 作为 PAT 用户名；oauth2 仅适用于 OAuth access token）
# - 密码：优先 OLD_GIT_PASSWORD（账号密码 / OAuth token）；否则用 OLD_TOKEN
#   若 OLD_TOKEN 其实是旧版 private_token（只能调 API，不能用于 git），会提示输入登录密码
if [[ -n "${OLD_GIT_USER:-}" ]]; then
  OLD_AUTH_USER="$OLD_GIT_USER"
else
  OLD_AUTH_USER=$(resolve_token_username old) || true
fi
if [[ -z "${OLD_AUTH_USER:-}" ]]; then
  echo "[ERROR] 无法通过 API 解析 OLD_TOKEN 所属用户名：${OLD_GITLAB}/api/$(resolve_api_version old)/user" >&2
  echo "[ERROR] 请确认 OLD_TOKEN 有效、API 版本正确（OLD_GITLAB_API_VERSION）且账号可访问 /user" >&2
  echo "[ERROR] 也可以在 config.sh 中直接设置 OLD_GIT_USER" >&2
  exit 1
fi

if [[ -n "${OLD_GIT_PASSWORD:-}" ]]; then
  OLD_AUTH_PASS="$OLD_GIT_PASSWORD"
  echo "[INFO] git HTTP auth user: ${OLD_AUTH_USER} (password from OLD_GIT_PASSWORD)"
elif token_is_legacy_private_token old; then
  # OLD_TOKEN 是旧版 private_token：API 能用，但 git clone 不接受它。
  # 旧实例的 git HTTP 只认「账号密码 / OAuth access token / 真正的 PAT(>=8.11)」。
  echo "[INFO] OLD_TOKEN 是旧版 private_token，仅能用于 API；git clone 需要账号密码。"
  if [[ -t 0 ]]; then
    if ! read -r -s -p "[INPUT] ${OLD_AUTH_USER} 的 GitLab 登录密码: " OLD_AUTH_PASS; then
      echo "" >&2
      echo "[ERROR] 未读取到密码，已取消。" >&2
      exit 1
    fi
    echo ""
    if [[ -z "$OLD_AUTH_PASS" ]]; then
      echo "[ERROR] 未输入密码，已取消。" >&2
      exit 1
    fi
    echo "[INFO] git HTTP auth user: ${OLD_AUTH_USER} (interactive password)"
  else
    echo "[ERROR] 非交互环境且未提供 OLD_GIT_PASSWORD，无法进行 git clone。" >&2
    echo "[ERROR] 请在 scripts/config.sh 设置 OLD_GIT_PASSWORD=<GitLab 登录密码> 后重试；" >&2
    echo "[ERROR] 或改用 SSH，详见 README「认证说明」。" >&2
    exit 1
  fi
else
  OLD_AUTH_PASS="$OLD_TOKEN"
  echo "[INFO] git HTTP auth user: ${OLD_AUTH_USER} (password = OLD_TOKEN)"
fi
fi

while IFS= read -r line || [[ -n "${line:-}" ]]; do
  [[ -z "${line:-}" ]] && continue
  read_repo_fields "$line"

  dir="$REPO_NAMESPACE/$REPO_PROJECT.git"

  # 已 clone 过的目录跳过，支持断点续传
  if [ -d "$dir" ]; then
    echo "[SKIP] exists $dir"
    continue
  fi

  if ! clone_url=$(git_transport_url "$REPO_URL"); then
    exit 1
  fi
  echo "[CLONE] $clone_url"

  # 每次尝试前删掉残缺目录，避免重试时被 [SKIP]，也避免 git 拒绝写入已存在的目录
  cleanup_clone_dir() { rm -rf -- "$dir"; }

  # GIT_TERMINAL_PROMPT=0 禁止交互式输入：凭据缺失/被拒时直接报错，避免卡在密码输入
  # HTTPS 凭据通过环境变量传给 helper，避免密码出现在 argv（ps 可见）
  # 网络中断由 git_retry_loop 重试；Out of memory 返回 10，不重试
  clone_rc=0
  if [[ "${GIT_PROTOCOL:-https}" == "ssh" ]]; then
    GIT_SSH_COMMAND="${GIT_SSH_COMMAND:-ssh -o BatchMode=yes}" \
      GIT_TERMINAL_PROMPT=0 \
      git_retry_loop old cleanup_clone_dir -- \
      git clone --mirror "$clone_url" "$dir" || clone_rc=$?
  else
    GIT_AUTH_USER="$OLD_AUTH_USER" GIT_AUTH_PASS="$OLD_AUTH_PASS" GIT_TERMINAL_PROMPT=0 \
      git_retry_loop old cleanup_clone_dir -- \
      git -c 'credential.helper=!f() { echo "username=$GIT_AUTH_USER"; echo "password=$GIT_AUTH_PASS"; }; f' \
      clone --mirror "$clone_url" "$dir" || clone_rc=$?
  fi

  if [[ "$clone_rc" -ne 0 ]]; then
    echo "[ERROR] clone 失败：$clone_url" >&2
    if [[ "$clone_rc" -eq 10 || "$clone_rc" -eq 11 || "$clone_rc" -eq 12 ]]; then
      exit 1
    fi
    if [[ "${GIT_PROTOCOL:-https}" == "ssh" ]]; then
      echo "[HINT] 请确认公钥已加到旧 GitLab，且该账号有权限读取此仓库。" >&2
      echo "[HINT] 先执行 ssh -T git@<主机> 写入 known_hosts。详见 README「HTTPS 与 SSH」。" >&2
    else
      echo "[HINT] 请确认密码/OAuth token 正确，且该账号有权限读取此仓库。" >&2
      echo "[HINT] 也可把 GIT_PROTOCOL 设为 ssh。详见 README「HTTPS 与 SSH」。" >&2
    fi
    exit 1
  fi

done < repos.txt
