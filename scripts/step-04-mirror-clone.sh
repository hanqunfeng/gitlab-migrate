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
# 认证方式：
# - 使用 `OLD_TOKEN` 通过 GitLab 的 HTTP Basic 方式鉴权
# - 用户名必须用 **Token 所属用户的真实 username**（脚本通过 `GET /user` 自动解析）
#   注意：`oauth2` 只适用于 OAuth access token，对 Private Token / PAT 会被旧版实例拒绝
# - 脚本不会在日志中输出 token
#
# 行为与重跑语义：
# - 若本地目标目录已存在则 [SKIP] 并跳过；可安全重跑（断点续传）
# - clone 过程中中断/失败可能留下不完整裸仓库目录，建议删除该目录后重试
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

echo "[INFO] STEP 4: mirror clone"

# HTTP git 的 Basic 认证用户名必须是 Token 所属用户的真实 username；
# 用 oauth2 占位符会被旧版 GitLab 拒绝（Authentication failed）。
OLD_GIT_USER=$(resolve_token_username old) || true
if [[ -z "${OLD_GIT_USER:-}" ]]; then
  echo "[ERROR] 无法通过 API 解析 OLD_TOKEN 所属用户名：${OLD_GITLAB}/api/$(resolve_api_version old)/user" >&2
  echo "[ERROR] 请确认 OLD_TOKEN 有效、API 版本正确（OLD_GITLAB_API_VERSION）且账号可访问 /user" >&2
  exit 1
fi
echo "[INFO] git HTTP auth user: ${OLD_GIT_USER}"

while IFS= read -r line || [[ -n "${line:-}" ]]; do
  [[ -z "${line:-}" ]] && continue
  read_repo_fields "$line"

  dir="$REPO_NAMESPACE/$REPO_PROJECT.git"

  # 已 clone 过的目录跳过，支持断点续传
  if [ -d "$dir" ]; then
    echo "[SKIP] exists $dir"
    continue
  fi

  echo "[CLONE] $REPO_URL"

  # 使用 OLD_TOKEN 认证；用户名取 Token 所属用户（见上方 OLD_GIT_USER）
  # GIT_TERMINAL_PROMPT=0 禁止交互式输入：凭据缺失/被拒时直接报错，避免卡在密码输入
  GIT_TERMINAL_PROMPT=0 \
    git -c "credential.helper=!f() { echo \"username=${OLD_GIT_USER}\"; echo \"password=${OLD_TOKEN}\"; }; f" \
    clone --mirror "$REPO_URL" "$dir"

done < repos.txt
