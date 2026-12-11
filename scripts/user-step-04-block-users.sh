#!/usr/bin/env bash
#
# 用户迁移步骤 4：把「旧实例为 blocked」的用户在新实例重新 block
#
# 背景：
# - 为了让 blocked 用户拥有的个人项目也能迁移，步骤 1 支持 INCLUDE_BLOCKED_USERS=personal/true
# - 这些用户在新实例创建后默认是 active（GitLab 新建用户默认状态）
# - 不建议在创建后立刻 block：blocked 用户的 namespace 下可能无法创建项目/推送代码，
#   因此本步骤应在项目迁移（./gitlab-migrate.sh 3 4 5）完成之后再执行
#
# 输入文件（位于 WORKDIR，默认 `./gitlab-migration`）：
# - users_to_block.txt：old_id|new_id|username|state（由用户迁移步骤 2 生成）
#
# 行为与重跑语义：
# - 逐个 GET 新实例用户状态：已是 blocked 则跳过（幂等）
# - 否则 POST /users/:id/block，失败会打印 API message
# - 只处理 users_to_block.txt 中的用户，不会影响其他账号
#
# 依赖：
# - curl、jq
#
# 注意：
# - 本脚本会通过 API 修改新实例用户状态（写入操作），执行前请确认 users_to_block.txt
# - 如需恢复，调用 POST /users/:id/unblock（本脚本不提供自动回滚）
#

set -euo pipefail

source "$(dirname "${BASH_SOURCE[0]}")/common.sh"
load_config
init_workdir
begin_step "用户步骤 4"

NEW_API=$(resolve_api_version new)

if [[ ! -s users_to_block.txt ]]; then
  echo "[INFO] USER STEP 4: users_to_block.txt 不存在或为空，无需处理"
  set_step_note "无需处理"
  exit 0
fi

echo "[INFO] USER STEP 4: 重新 block 旧实例中为 blocked 的用户 (api/${NEW_API})..."

# 顺序提醒：projects_skipped_user.txt 由 ./gitlab-migrate.sh 3 生成。
# 若不存在，说明项目创建步骤可能还没跑过，此时 block 会导致其个人项目无法创建。
if [[ ! -f projects_skipped_user.txt ]]; then
  echo "[WARN] 未发现 projects_skipped_user.txt，可能还没执行 ./gitlab-migrate.sh 3 4 5"
  echo "[WARN] 建议等项目迁移完成后再执行本步骤，否则 blocked 用户 namespace 下可能无法创建项目"
fi

blocked_count=0
skipped_count=0
failed=0

while IFS='|' read -r old_id new_id username state || [[ -n "${old_id:-}" ]]; do
  [[ -z "${old_id:-}" ]] && continue
  [[ -n "${new_id:-}" ]] || continue

  echo "[USER] $username (old_id=$old_id, new_id=$new_id, old_state=$state)"

  current=$(curl -s --header "PRIVATE-TOKEN: $NEW_TOKEN" \
    "$NEW_GITLAB/api/${NEW_API}/users/${new_id}")
  current_state=$(echo "$current" | jq -r '.state // empty' 2>/dev/null || true)

  if [[ "$current_state" == "blocked" ]]; then
    echo "[SKIP] already blocked: $username"
    skipped_count=$((skipped_count + 1))
    continue
  fi

  code=$(curl -s -o /tmp/gitlab_block_resp.json -w "%{http_code}" \
    --request POST \
    --header "PRIVATE-TOKEN: $NEW_TOKEN" \
    "$NEW_GITLAB/api/${NEW_API}/users/${new_id}/block")

  if [[ "$code" == "200" || "$code" == "201" || "$code" == "204" ]]; then
    echo "[BLOCKED] $username"
    blocked_count=$((blocked_count + 1))
    continue
  fi

  err_msg=$(jq -r '.message // .error // "unknown error"' /tmp/gitlab_block_resp.json 2>/dev/null || echo "unknown error")
  echo "[FAIL] block user $username (HTTP $code): $err_msg"
  failed=$((failed + 1))
done < users_to_block.txt

echo "[INFO] Blocked: $blocked_count, already blocked: $skipped_count, failed: $failed"
if [[ "$failed" -gt 0 ]]; then
  mark_step_failed "重新 block ${blocked_count}，已是 blocked ${skipped_count}，失败 ${failed}"
else
  set_step_note "重新 block ${blocked_count}，已是 blocked ${skipped_count}，失败 ${failed}"
fi
