#!/usr/bin/env bash
#
# 步骤 7（可选）：把新实例已创建资源的可见性与旧实例对齐
#
# 背景：
# - 步骤 2/3 只负责“创建”资源；已存在的资源会被跳过
# - 若在启用可见性对齐之前已经创建过 Group/Project，它们会保持新实例默认值（通常 private）
# - 本步骤按 repos.txt 第 5 列（项目可见性）与旧实例 Group API（Group 可见性）批量回填
#
# 输入文件（位于 WORKDIR，默认 `./gitlab-migration`）：
# - repos.txt（须包含第 5 列 visibility；请先重跑 `./gitlab-migrate.sh 1`）
#
# 行为：
# - 只修改可见性，不动其它任何设置
# - Phase 1：放宽 Group 可见性（private -> internal/public），必须先于项目
#   - 旧 API 返回的显式可见性：放宽/收紧都执行（收紧延后到 Phase 3）
#   - 从项目推断的可见性：只用于放宽，不用于收紧（避免把 public 组误降为 private）
# - Phase 2：逐个项目设置可见性（受父 Group 目标可见性约束，超出时按 Group 收紧并告警）
# - Phase 3：收紧 Group 可见性（public/internal -> private），放在项目之后
# - 已是目标值则跳过（幂等）；找不到资源则告警并继续
#
# 安全：
# - 默认交互确认；设置 `FORCE=true` 或直接传 `--force` 可跳过确认
# - 新实例若在 Admin 设置中禁用了 public/internal，API 会返回 400/403，本步骤只告警不中断
#
# 用法：
#   ./gitlab-migrate.sh 7                 # 交互确认
#   FORCE=true ./gitlab-migrate.sh 7      # 跳过确认
#   ./scripts/step-07-sync-visibility.sh --force
#

set -euo pipefail

source "$(dirname "${BASH_SOURCE[0]}")/common.sh"
load_config
init_workdir
begin_step "步骤 7"
fix_repos_txt

NEW_API=$(resolve_api_version new)
MIGRATE_VISIBILITY=${MIGRATE_VISIBILITY:-true}

if [[ "$MIGRATE_VISIBILITY" != "true" ]]; then
  echo "[INFO] MIGRATE_VISIBILITY=false，跳过可见性回填"
  set_step_note "已跳过（MIGRATE_VISIBILITY=false）"
  exit 0
fi

if [[ ! -s repos.txt ]]; then
  echo "[ERROR] repos.txt 不存在或为空，请先执行: ./gitlab-migrate.sh 1"
  exit 1
fi

if ! awk -F'|' 'NF >= 5 && $5 != "" { found = 1 } END { exit(found ? 0 : 1) }' repos.txt; then
  echo "[ERROR] repos.txt 中没有可见性字段，无法回填"
  echo "[HINT] 请先执行: ./gitlab-migrate.sh 1（会重新生成含 visibility 的 repos.txt）"
  exit 1
fi

force=${FORCE:-false}
[[ "${1:-}" == "--force" ]] && force=true

require_force_or_confirm \
  "即将按旧实例可见性修改新实例上已创建的 Group / Project（可能变为 public/internal）。是否继续？" \
  "$force" || { set_step_note "已取消，未修改可见性"; exit 0; }

# 更新单个资源的可见性；失败只告警，不中断整体回填
update_visibility() {
  local kind=$1       # groups / projects
  local id=$2
  local vis=$3
  local label=$4
  local resp msg

  resp=$(curl -s --request PUT \
    --header "PRIVATE-TOKEN: $NEW_TOKEN" \
    --data "visibility=$vis" \
    "$NEW_GITLAB/api/${NEW_API}/${kind}/${id}")

  if echo "$resp" | jq -e '.id? != null' >/dev/null 2>&1; then
    echo "[UPDATED] $label -> $vis"
    return 0
  fi

  # 用 -c 输出单行 JSON：.message 可能是对象（例如 visibility 校验错误）
  msg=$(echo "$resp" | jq -c 'if .message then .message elif .error then .error else . end' 2>/dev/null | head -n 1 || true)
  echo "[WARN] 更新失败: $label -> $vis (${msg:-$resp})"
  VIS_FAIL_COUNT=$(( ${VIS_FAIL_COUNT:-0} + 1 ))
  if [[ "$kind" == "projects" ]]; then
    echo "[HINT] 项目可见性不能高于父 Group；若报错与 group visibility 有关，请先放宽对应 Group"
  fi
  echo "[HINT] 若为 400/403，请检查新实例是否禁用了 public/internal 可见性"
  return 1
}

echo "[INFO] STEP 7: syncing visibility from old GitLab..."

declare -A seen_groups=() group_id=() group_target=() group_deferred=()

# ---------------------------------------------------------------------------
# Phase 1：Group（只放宽；收紧放到项目之后，避免父 Group 先变私有导致项目无法放宽）
# ---------------------------------------------------------------------------
echo "[INFO] Phase 1/3: groups (widen first)"

while IFS= read -r line || [[ -n "${line:-}" ]]; do
  [[ -z "${line:-}" ]] && continue
  read_repo_fields "$line"

  [[ "$REPO_KIND" == "group" ]] || continue

  ns=$REPO_NAMESPACE
  [[ -n "${seen_groups[$ns]:-}" ]] && continue
  seen_groups["$ns"]=1

  resolve_old_group_visibility "$ns"
  if [[ -z "$OLD_GROUP_VIS" ]]; then
    echo "[WARN] 无法确定旧实例 group 可见性，跳过: $ns"
    continue
  fi
  if [[ "$OLD_GROUP_VIS_SOURCE" == "inferred" ]]; then
    echo "[WARN] 旧实例未返回 group 可见性，推断为 $OLD_GROUP_VIS（仅用于放宽，不用于收紧）: $ns"
  fi

  gjson=$(gitlab_curl_json "$NEW_GITLAB" "$NEW_TOKEN" "$NEW_API" \
    "/groups/$(urlencode "$ns")" 2>/dev/null) || gjson=""
  gid=$(echo "$gjson" | jq -r 'if type == "object" then (.id // empty) else empty end' 2>/dev/null || true)
  if [[ -z "${gid:-}" ]]; then
    echo "[WARN] 新实例未找到 group（可能尚未创建）: $ns"
    continue
  fi

  current=$(json_visibility "$gjson")
  if [[ -z "$current" ]]; then
    echo "[WARN] 无法读取新实例 group 当前可见性，跳过: $ns"
    continue
  fi

  group_id["$ns"]=$gid
  group_target["$ns"]=$OLD_GROUP_VIS

  rank_target=$(visibility_rank "$OLD_GROUP_VIS")
  rank_current=$(visibility_rank "$current")

  if [[ "$rank_target" -eq "$rank_current" ]]; then
    echo "[SKIP] group visibility already $current: $ns"
  elif [[ "$rank_target" -gt "$rank_current" ]]; then
    # 放宽：显式值或推断值都执行（推断值是下限，放宽后不会超过旧 Group）
    if [[ "$OLD_GROUP_VIS_SOURCE" == "inferred" ]]; then
      echo "[INFO] 按推断值放宽 group 可见性: $ns $current -> $OLD_GROUP_VIS"
    fi
    update_visibility groups "$gid" "$OLD_GROUP_VIS" "group $ns" || true
  elif [[ "$OLD_GROUP_VIS_SOURCE" == "explicit" ]]; then
    echo "[INFO] 延后收紧 group 可见性（先改项目）: $ns $current -> $OLD_GROUP_VIS"
    group_deferred["$ns"]=1
  else
    # 推断值低于当前 Group 可见性：可能旧 Group 比项目更开放，保持不动
    echo "[INFO] 推断值低于当前 group 可见性，保持不动（避免误降级）: $ns"
  fi
done < repos.txt

# ---------------------------------------------------------------------------
# Phase 2：Project（受父 Group 目标可见性约束）
# ---------------------------------------------------------------------------
echo "[INFO] Phase 2/3: projects"

while IFS= read -r line || [[ -n "${line:-}" ]]; do
  [[ -z "${line:-}" ]] && continue
  read_repo_fields "$line"

  if [[ -z "$REPO_VISIBILITY" ]]; then
    echo "[WARN] 缺少可见性字段，跳过: $REPO_NAMESPACE/$REPO_PROJECT"
    continue
  fi

  path="$REPO_NAMESPACE/$REPO_PROJECT"
  target=$REPO_VISIBILITY

  if [[ "$REPO_KIND" == "group" ]]; then
    gv=${group_target[$REPO_NAMESPACE]:-}
    if [[ -n "$gv" ]] && [[ "$(visibility_rank "$target")" -gt "$(visibility_rank "$gv")" ]]; then
      echo "[WARN] 项目可见性 $target 高于 Group 目标 $gv，按 Group 收紧: $path"
      target=$gv
    fi
  fi

  pjson=$(gitlab_curl_json "$NEW_GITLAB" "$NEW_TOKEN" "$NEW_API" \
    "/projects/$(urlencode "$path")" 2>/dev/null) || pjson=""
  pid=$(echo "$pjson" | jq -r 'if type == "object" then (.id // empty) else empty end' 2>/dev/null || true)
  if [[ -z "${pid:-}" ]]; then
    echo "[WARN] 新实例未找到项目（可能尚未创建）: $path"
    continue
  fi

  current=$(json_visibility "$pjson")
  if [[ -z "$current" ]]; then
    echo "[WARN] 无法读取项目当前可见性，跳过: $path"
    continue
  fi

  if [[ "$current" == "$target" ]]; then
    echo "[SKIP] project visibility already $target: $path"
  else
    update_visibility projects "$pid" "$target" "project $path" || true
  fi
done < repos.txt

# ---------------------------------------------------------------------------
# Phase 3：Group 收紧（public/internal -> private），必须在项目之后
# ---------------------------------------------------------------------------
echo "[INFO] Phase 3/3: groups (narrow after projects)"

if [[ ${#group_deferred[@]} -gt 0 ]]; then
  for ns in "${!group_deferred[@]}"; do
    update_visibility groups "${group_id[$ns]}" "${group_target[$ns]}" "group $ns" || true
  done
fi

if [[ "${VIS_FAIL_COUNT:-0}" -gt 0 ]]; then
  mark_step_failed "可见性更新失败 ${VIS_FAIL_COUNT} 个"
fi
