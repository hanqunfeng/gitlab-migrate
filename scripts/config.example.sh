#!/usr/bin/env bash
#
# GitLab 迁移 — 配置模板（复制为 config.sh 后生效）
#
# 本文件是可提交的“示例模板”，实际运行时脚本会加载 `scripts/config.sh`。
# 为避免泄露 token：`scripts/config.sh` 已在 .gitignore 中忽略，请勿手动提交。
#
# 使用方法：
#   cp scripts/config.example.sh scripts/config.sh
#   $EDITOR scripts/config.sh
#
# 约定：
# - OLD_* 用于读取旧实例（API + git clone）
# - NEW_* 用于写入新实例（API 创建资源 + git push）
#
# 权限建议（PAT scopes）：
# - OLD_TOKEN：至少 `read_repository` + `api`（或 `read_api`），用于拉项目列表/成员并进行 clone
# - NEW_TOKEN：至少 `api` + `write_repository`，用于创建 group/project/user 并 push
#
# 注意事项：
# - 若旧实例为 v3 且出现“管理员 token 仍拉不到全量项目”，可考虑在步骤 1 使用 /projects/all
# - 若新实例启用了强制邮箱验证/外部身份源，创建用户可能需要额外配置（见 README/文档）
#

# ---------------------------------------------------------------------------
# GitLab 实例地址
# ---------------------------------------------------------------------------
OLD_GITLAB="https://old-gitlab.example.com"   # 源 GitLab（待迁移）
NEW_GITLAB="https://new-gitlab.example.com" # 目标 GitLab

# ---------------------------------------------------------------------------
# Personal Access Token
# OLD_TOKEN: 需 read_repository / api 权限，用于 API 拉取列表 + git clone
# NEW_TOKEN: 需 api + write_repository 权限，用于 API 创建资源 + git push
# ---------------------------------------------------------------------------
OLD_TOKEN="your_old_token"
NEW_TOKEN="your_new_token"

# ---------------------------------------------------------------------------
# 旧实例 git HTTP 认证（可选）
#
# 注意：GitLab 的 API token 与 git 认证是两套机制。
#       OLD_TOKEN 若是旧版 private_token（GET /user 返回的那个），只能用于 API，
#       不能用于 git clone；git 需要「账号密码 / OAuth token / 真正的 PAT(>=8.11)」。
#
# 可用组合：
#   1. 账号密码：OLD_GIT_USER=<username>, OLD_GIT_PASSWORD=<登录密码>
#   2. OAuth access token：OLD_GIT_USER="oauth2", OLD_GIT_PASSWORD=<oauth token>
#   3. 真正的 PAT（GitLab >= 8.11）：两项留空，脚本用「OLD_TOKEN 所属用户 + OLD_TOKEN」
#
# 两项留空时：脚本会检测 OLD_TOKEN 是否为 private_token；若是且当前为交互终端，
# 会提示输入登录密码（不落盘）；非交互环境则直接报错。
# 注意：OLD_GIT_PASSWORD 会以明文保存在本文件（已被 .gitignore 忽略，建议 chmod 600）。
# ---------------------------------------------------------------------------
OLD_GIT_USER=""       # 留空 = 自动解析 OLD_TOKEN 所属用户
OLD_GIT_PASSWORD=""   # 留空 = 用 OLD_TOKEN 作为密码（仅真正的 PAT 可用）

# ---------------------------------------------------------------------------
# 运行参数
# ---------------------------------------------------------------------------
WORKDIR="./gitlab-migration"  # 工作目录（存放 repos.txt、镜像仓库、日志等）
CONCURRENCY=6                 # 步骤 5 并行 push 的并发数

# 步骤 4/5 的 git 传输方式（API 仍使用 OLD_TOKEN / NEW_TOKEN）
# - https：使用 repos.txt / NEW_GITLAB 的 HTTP(S) 地址（默认）
# - ssh  ：脚本把地址换成 git@主机:命名空间/项目.git，走本机 SSH 密钥
#          公钥需加到旧、新 GitLab 上有读/写权限的账号；先 ssh -T git@主机 确认能登录
GIT_PROTOCOL="https"

# 步骤 4/5 仅在网络中断时重试（Out of memory / malloc failed 不重试）
# GIT_RETRY_TIMES：失败后再试几次，默认 3；设为 0 关闭
# GIT_RETRY_INTERVAL：两次尝试的间隔秒数，默认 15
GIT_RETRY_TIMES=3
GIT_RETRY_INTERVAL=15

# ---------------------------------------------------------------------------
# 可见性迁移
# ---------------------------------------------------------------------------
# 是否在新实例创建 Group/Project 时对齐旧实例可见性（默认 true）
# - true ：步骤 1 采集 visibility，步骤 2/3 创建时使用；
#           已创建的资源可用步骤 7 回填（./gitlab-migrate.sh 7）
# - false：不传 visibility，沿用目标实例默认值（新版 GitLab 默认 private）
# 注意：目标实例若在 Admin 设置中禁用了 public/internal，API 会返回 400/403
MIGRATE_VISIBILITY="true"

# ---------------------------------------------------------------------------
# 用户迁移选项
# ---------------------------------------------------------------------------
# 是否把旧实例中被 block 的用户也纳入迁移（默认 false）
# - false    ：只为 active 用户创建账号（推荐；避免为离职账号创建可用账号）
# - personal ：只收集在 repos.txt 中拥有个人项目的 blocked 用户（推荐）
#              既能让其个人项目正常创建，又不会为无个人项目的离职账号创建账号
# - true     ：收集全部 blocked 用户（注意：会给这些邮箱发密码重置邮件）
# 被收集的 blocked 用户会在项目迁移完成后由 ./gitlab-migrate-users.sh 4 重新 block
INCLUDE_BLOCKED_USERS="false"

# ---------------------------------------------------------------------------
# API 版本（按实例分别配置，须与实例实际开放的 API 一致）
#
# 本工具仅支持以下两种组合：
#   1. 旧版 → 新版（常见）: OLD=v3, NEW=v4
#   2. 现代实例互迁:        OLD=v4, NEW=v4
#
# NEW 必须为 v4（目标实例写入依赖 v4 API）。不支持 NEW=v3。
# 判断方法: curl https://<地址>/api/v4/version，能返回 JSON 即说明v4可用。
# 详见 README.md「API 版本配置」。
# ---------------------------------------------------------------------------
OLD_GITLAB_API_VERSION="v3"   # 源实例: v3（旧版）或 v4（现代）
NEW_GITLAB_API_VERSION="v4"   # 目标实例: 固定 v4
