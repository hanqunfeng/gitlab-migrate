# GitLab 迁移工具

本仓库脚本面向 **GitLab 跨多个大版本升级** 场景：当旧实例版本过旧（如 8.x / 9.x），无法直接原地升级到目标版本时，通过「导出仓库 + 用户/成员同步 + 推送到新实例」完成迁移。支持 **Group 项目**与**个人项目**区分迁移、分步执行、断点续传和并行推送。

若你的实例只是 **相近版本的原地升级**（例如 18.x → 19.x），通常无需使用本工具，可直接参考 GitLab 官方升级文档：[Upgrade GitLab](https://docs.gitlab.com/19.1/update/)。

### 为什么跨多个大版本时建议用本工具？

GitLab [官方升级路径](https://docs.gitlab.com/19.1/update/)要求按版本逐级升级，**不能从很旧的版本一步跳到最新版**。例如从 9.x 升到 19.x，往往需要在中间多个大/小版本上反复执行 `gitlab-ctl upgrade`，每一步都伴随数据库迁移、服务重启与回滚风险，整体耗时长、对旧服务器环境（操作系统、PostgreSQL 等）要求也更高。此外，备份恢复通常也受版本约束，难以直接把旧版备份导入全新实例。

相比之下，**「新装 GitLab + 迁移数据」** 是更可控的路径：在新机器上安装目标版本，再把代码仓库与用户权限迁过去，旧实例可继续运行直至切换完成。本工具即针对这一路径做了自动化封装，相比手工逐个 clone/push，主要优势在于：

| 痛点 | 本工具的应对 |
|------|-------------|
| 旧实例 API 已淘汰（v3 在 11.0 移除） | 内置 **v3 → v4** 双 API 适配，可对接 8.x～9.x 等旧实例 |
| 仓库数量多、手工操作易出错 | 批量拉取项目列表，**并行 mirror clone / push** |
| Group 与个人项目结构不同 | 区分 `namespace_kind`，Group 建组、个人项目挂用户命名空间 |
| 迁移后需恢复访问权限 | 独立用户迁移流程：收集用户 → 创建账号 → 同步成员（可选：恢复 blocked 状态） |
| 新实例默认把项目建成 private | 步骤 1 采集旧项目 `visibility`，步骤 2/3 创建时对齐；已建资源用步骤 7 回填 |
| 中途失败难以续跑 | **分步执行**，已完成的 Group / Project / 本地 mirror 自动跳过 |
| 切换窗口需可控 | 旧实例保持可用，可按项目分批迁移后再统一切流量 |

**迁移范围说明**：本工具聚焦 **Git 仓库数据**（分支、标签、提交历史）及 **用户 / 成员权限**。Issue、Merge Request、Wiki、CI/CD 流水线历史、Package Registry 等 GitLab 元数据**不在迁移范围内**。若你的核心诉求是「把代码从跑不动的旧版本迁到现代实例」，而非完整保留所有协作记录，这种方式通常比逐级原地升级更简单、风险更低。

> **API 版本支持范围**：本工具仅支持以下两种迁移组合，请在 `scripts/config.sh` 中按实例实际 API 配置：
>
> | 场景 | `OLD_GITLAB_API_VERSION` | `NEW_GITLAB_API_VERSION` |
> |------|--------------------------|--------------------------|
> | 旧版 → 新版（常见） | `v3` | `v4` |
> | 现代实例互迁 | `v4` | `v4` |
>
> 目标实例须为 **v4**（`NEW_GITLAB_API_VERSION="v4"`）。不支持 `NEW=v3` 等其它组合。

| GitLab 版本           | API v3 状态                                                                       |
| ------------------- | ------------------------------------------------------------------------------- |
| 8.x                 | v3 为默认 API                                                                      |
| **9.0**             | 引入并推荐使用 **API v4**，v3 仍可使用。([GitLab][1])                                        |
| **9.5**（2017-08-22） | **API v3 停止支持（Unsupported）**，官方建议全部迁移到 v4，但接口仍存在。([GitLab][1])                  |
| **11.0**            | **API v3 被完全删除（Removed）**，访问 `/api/v3/...` 会失败，只能使用 `/api/v4/...`。([GitLab][1]) |

[1]: https://gitlab.com/gitlab-org/gitlab/-/blob/5b0bcf2717b6d47ab87a96d3e7a889ef2225efd1/doc/api/v3_to_v4.md?utm_source=chatgpt.com "doc/api/v3_to_v4.md · 5b0bcf2717b6d47ab87a96d3e7a889ef2225efd1 · GitLab.org / GitLab · GitLab"


## 快速开始

```bash
# 1. 克隆仓库
git clone https://github.com/hanqunfeng/gitlab-migrate.git
cd gitlab-migrate

# 2. 创建本地配置
cp scripts/config.example.sh scripts/config.sh
# 编辑 scripts/config.sh，填入 OLD_GITLAB / NEW_GITLAB / Token

# 3. 添加执行权限
chmod +x gitlab-migrate.sh gitlab-migrate-users.sh scripts/*.sh

# 4. 仓库迁移（推荐分步执行）
./gitlab-migrate.sh 1    # 拉取项目列表
./gitlab-migrate.sh 2    # 创建 Group（跳过个人 namespace）
./gitlab-migrate.sh 3    # 创建 Project
./gitlab-migrate.sh 4    # Mirror clone（仓库多/体积大时较耗时，建议 nohup）
./gitlab-migrate.sh 5    # Push（同上）
./gitlab-migrate.sh 6    # 查看汇总

# 5. 可选：把已创建 Group/Project 的可见性回填为旧实例的值
#    （若此前用旧版脚本创建过项目、当前全是 private，先重跑步骤 1 获取可见性）
./gitlab-migrate.sh 1
./gitlab-migrate.sh 7

# 6. 用户迁移（独立入口，按需执行）
./gitlab-migrate-users.sh 1    # 收集有项目访问权的用户
./gitlab-migrate-users.sh 2    # 在新实例创建本地用户
./gitlab-migrate-users.sh 3    # 同步 Group / Project 成员
./gitlab-migrate-users.sh 4    # 可选：项目迁移完成后，恢复旧实例的 blocked 状态
```

> 若源实例含**个人项目**（如 `hanqunfeng/wifitest`），推荐顺序见下文 [含个人项目的推荐流程](#含个人项目的推荐流程)。
>
> 若有 **blocked 用户仍拥有个人项目**，需在 `scripts/config.sh` 设置 `INCLUDE_BLOCKED_USERS="personal"`（只收集这类用户，推荐）后再执行用户步骤 1/2，否则这些个人项目无法创建；迁移完成后用用户步骤 4 重新 block，详见 [用户迁移流程](#用户迁移流程独立入口)。

## 文档

- [GitLab 安装指南（CE / EE / 极狐，RPM 系）](docs/gitlab-install-rpm.md)
- [GitLab 安装指南（Debian / Ubuntu，DEB 系）](docs/gitlab-install-deb.md)
- [GitLab 配置 HTTPS 证书指南](docs/gitlab-https-cert.md)
- [GitLab 邮件功能配置指南](docs/gitlab-email-config.md)
- [GitLab API 指南（v3 与 v4 对比）](docs/gitlab-api.md)
- [GitLab `gitlab-rake` 常用命令速查](docs/commands/gitlab-rake-commands.md)
- [GitLab `gitlab-ctl` 常用命令速查](docs/commands/gitlab-ctl-commands.md)
- [GitLab `gitlab-rails` 常用命令速查](docs/commands/gitlab-rails-commands.md)
- [GitLab `gitlab-psql` 常用命令速查](docs/commands/gitlab-psql-commands.md)
- [GitLab `gitlab-redis-cli` 常用命令速查](docs/commands/gitlab-redis-cli-commands.md)

## 目录结构

```
.
├── gitlab-migrate.sh          # 仓库迁移入口（步骤 1-6，可选 7）
├── gitlab-migrate-users.sh    # 用户迁移入口（步骤 1-4，独立）
├── LICENSE
├── .gitignore
├── README.md
├── scripts/
│   ├── common.sh              # 共享工具函数
│   ├── config.example.sh      # 配置模板（提交到仓库）
│   ├── config.sh              # 本地配置（不提交，含 Token）
│   ├── step-01-fetch-projects.sh
│   ├── step-02-create-groups.sh
│   ├── step-03-create-projects.sh
│   ├── step-04-mirror-clone.sh
│   ├── step-05-push.sh
│   ├── step-06-summary.sh
│   ├── step-07-sync-visibility.sh  # 可选：回填已创建资源的可见性
│   ├── user-step-01-fetch-users.sh
│   ├── user-step-02-create-users.sh
│   ├── user-step-03-sync-members.sh
│   └── user-step-04-block-users.sh
└── gitlab-migration/          # 运行时工作目录（自动创建，不提交）
    ├── repos.txt              # 项目列表（步骤 1 生成）
    ├── groups_created.txt     # 新创建的 Group 记录
    ├── projects_created.txt   # 新创建的 Project 记录
    ├── projects_skipped_user.txt  # 因用户未创建而跳过的个人项目
    ├── users.txt              # 待迁移用户（用户步骤 1）
    ├── users_mapped.txt       # 用户 ID 映射（用户步骤 2）
    ├── users_created.txt      # 本次新创建的用户名
    ├── users_to_block.txt     # 旧实例为 blocked 的用户（用户步骤 2 生成，步骤 4 处理）
    ├── members_fail.log       # 成员同步失败记录
    ├── success.log            # 本次 push 成功记录（步骤 5 开始前会轮转）
    ├── fail.log               # 本次 push 失败记录（步骤 5 开始前会轮转）
    ├── history/               # 上一次及更早的 success-时间戳.log / fail-时间戳.log
    └── {namespace}/{project}.git/  # mirror 裸仓库
```

## 环境要求

- bash 4+
- `curl`
- `jq`
- `git`

## 配置

首次使用从模板创建本地配置：

```bash
cp scripts/config.example.sh scripts/config.sh
```

编辑 `scripts/config.sh`：

| 变量 | 说明 |
|------|------|
| `OLD_GITLAB` | 源 GitLab 地址 |
| `NEW_GITLAB` | 目标 GitLab 地址 |
| `OLD_TOKEN` | 源实例 PAT，需 `read_repository` 或 `api` 权限 |
| `NEW_TOKEN` | 目标实例 PAT，需 `api` + `write_repository` 权限 |
| `CONCURRENCY` | 步骤 5 并行 push 数量，默认 `6` |
| `GIT_PROTOCOL` | 步骤 4/5 的 git 传输：`https`（默认）或 `ssh`。API 仍用 Token；`ssh` 时脚本把 HTTPS 地址换成 `git@主机:路径.git` |
| `GIT_RETRY_TIMES` | 步骤 4/5 网络中断后的重试次数，默认 `3`；设为 `0` 关闭。远端 `Out of memory` 不重试 |
| `GIT_RETRY_INTERVAL` | 上述重试的间隔秒数，默认 `15` |
| `MIGRATE_VISIBILITY` | 是否对齐旧实例可见性，默认 `true`；设为 `false` 则沿用目标实例默认值 |
| `OLD_GITLAB_API_VERSION` | 源实例 API 版本，见下表，默认 `v3` |
| `NEW_GITLAB_API_VERSION` | 目标实例 API 版本，**固定填 `v4`**，默认 `v4` |
| `INCLUDE_BLOCKED_USERS` | blocked 用户的收集范围：`false`（默认）/ `personal`（仅拥有个人项目的 blocked 用户，推荐）/ `true`（全部），见 [用户迁移流程](#用户迁移流程独立入口) |

### API 版本配置（重要）

脚本**仅支持**以下两种组合，须与各实例实际开放的 API 版本一致：

| 迁移场景 | `OLD_GITLAB_API_VERSION` | `NEW_GITLAB_API_VERSION` | 说明 |
|----------|--------------------------|--------------------------|------|
| 旧版 GitLab → 新版 GitLab | `v3` | `v4` | 最常见；源为 GitLab 8.x～9.x 等仅开放 v3 API 的实例 |
| 两个现代实例互迁 | `v4` | `v4` | 源、目标均为 GitLab 9.0+ 且仅使用 v4 API |

配置示例：

```bash
# 旧版 → 新版（默认推荐）
OLD_GITLAB_API_VERSION="v3"
NEW_GITLAB_API_VERSION="v4"

# 两个现代实例
OLD_GITLAB_API_VERSION="v4"
NEW_GITLAB_API_VERSION="v4"
```

**不支持**的配置（请勿使用）：

- `NEW_GITLAB_API_VERSION="v3"` — 目标实例写入逻辑依赖 v4 API（如 `/namespaces`、用户创建参数等）
- 版本号与实例实际 API 不符 — 会导致 HTML 重定向、非 JSON 响应等错误

如何判断源实例用 v3 还是 v4：在浏览器或 `curl` 访问 `https://<源地址>/api/v3/version` 与 `/api/v4/version`，能返回 JSON 的版本即为该实例应填写的值。

> **安全提示**: `scripts/config.sh` 已加入 `.gitignore`，不会被 git 跟踪。请勿手动将其提交到公开仓库。

## 仓库迁移流程（步骤 1-6，可选步骤 7）

```
步骤 1          步骤 2              步骤 3              步骤 4          步骤 5          步骤 6
拉取项目列表 → 创建 Group      → 创建 Project     → Mirror Clone → Push 到新实例 → 输出汇总
   API         (仅 group)          (group/user)        git            git
```

| 步骤 | 脚本 | 说明 |
|------|------|------|
| 1 | `step-01-fetch-projects.sh` | 分页调用 API，生成 `repos.txt`（含 namespace 类型） |
| 2 | `step-02-create-groups.sh` | 仅为 `group` 命名空间创建 Group；`user` 跳过 |
| 3 | `step-03-create-projects.sh` | Group 项目建在 Group 下；个人项目建在用户命名空间下；创建时对齐旧实例可见性 |
| 4 | `step-04-mirror-clone.sh` | 从旧 GitLab mirror clone 到本地 |
| 5 | `step-05-push.sh` | 并行 mirror push 到新 GitLab |
| 6 | `step-06-summary.sh` | 统计成功/失败数量 |
| 7 | `step-07-sync-visibility.sh` | 可选：把已创建 Group/Project 的可见性回填为旧实例的值（`all` 不包含） |

### repos.txt 格式

每行一条记录，字段以 `|` 分隔：

```
namespace_kind|namespace|project|http_url_to_repo|visibility
```

| 字段 | 说明 |
|------|------|
| `namespace_kind` | `group`（Group 下项目）或 `user`（个人项目） |
| `namespace` | Group 路径或用户名 |
| `project` | 项目名 |
| `http_url_to_repo` | HTTP 克隆地址 |
| `visibility` | 旧实例项目可见性：`private` / `internal` / `public`；旧版 v3 的 `visibility_level` 会自动映射，缺省为空 |

示例：

```
group|android|tool|https://gitlab.example.com/android/tool.git|public
group|ios|tool-ios|https://gitlab.example.com/ios/tool-ios.git|private
user|hanqunfeng|wifitest|https://gitlab.example.com/hanqunfeng/wifitest.git|internal
```

> 旧版 `repos.txt`（只有 4 列）仍可读取；此时创建的资源按 `private` 处理，且步骤 7 会提示先重跑步骤 1。
> `MIGRATE_VISIBILITY=false` 时忽略该列，沿用目标实例默认可见性。

### Group 项目 vs 个人项目

GitLab 中 **username 与 Group 的顶级 path 不能重名**。个人项目（如 `hanqunfeng/wifitest`）的 namespace 是用户，**不应**为其创建 Group。

| 类型 | 步骤 2 | 步骤 3 创建位置 |
|------|--------|----------------|
| `group\|ios\|vault-ios` | 创建 Group `ios` | Group `ios` 下 |
| `user\|hanqunfeng\|wifitest` | 跳过 | 用户 `hanqunfeng` 的个人命名空间下 |

个人项目要求目标实例上**已存在对应用户**。若用户尚未创建，步骤 3 会跳过并写入 `projects_skipped_user.txt`；创建用户后重新执行 `./gitlab-migrate.sh 3` 即可。

若该用户**在旧实例中已处于 `blocked` 状态**但仍拥有个人项目，默认不会被用户步骤 1 收集，步骤 3 因而只能跳过。此时需设置：

```bash
# scripts/config.sh
INCLUDE_BLOCKED_USERS="personal"   # 只收集拥有个人项目的 blocked 用户
# INCLUDE_BLOCKED_USERS="true"     # 或：收集全部 blocked 用户（会为离职账号创建账号并发送重置邮件）
```

再按「用户步骤 1 → 2 → 仓库步骤 3/4/5 → 用户步骤 4」的顺序执行（步骤 4 会把这些账号重新 block）。

### 含个人项目的推荐流程

```bash
./gitlab-migrate.sh 1              # 拉列表（识别 group/user）
./gitlab-migrate.sh 2              # 建 Group（自动跳过个人 namespace）

./gitlab-migrate-users.sh 1        # 收集用户
./gitlab-migrate-users.sh 2        # 在新实例创建用户（须在步骤 3 之前）

./gitlab-migrate.sh 3              # 建 Project（个人项目此时可正确创建）
./gitlab-migrate.sh 4 5 6          # clone / push / 汇总（仓库多时建议 nohup，见「步骤 4/5 耗时与后台运行」）

./gitlab-migrate-users.sh 3        # 同步成员关系
./gitlab-migrate-users.sh 4        # 可选：把旧实例 blocked 的账号重新 block
```

若仅迁移 Group 项目、不涉及个人项目，可省略用户迁移，或按 `1 → 2 → 3 → 4 → 5 → 6` 顺序执行。

## 用户迁移流程（独立入口）

用户迁移与仓库迁移**分离**，通过 `gitlab-migrate-users.sh` 调度，不修改 `gitlab-migrate.sh` 步骤编号。

```
用户步骤 1           用户步骤 2              用户步骤 3                  用户步骤 4（可选）
收集项目访问用户  →  在新实例创建本地用户  →  同步 Group/Project 成员  →  恢复 blocked 状态
```

| 步骤 | 脚本 | 说明 |
|------|------|------|
| 1 | `user-step-01-fetch-users.sh` | 从旧实例收集有项目访问权的用户（依赖 `repos.txt`） |
| 2 | `user-step-02-create-users.sh` | 批量创建本地用户；已存在则建立 ID 映射 |
| 3 | `user-step-03-sync-members.sh` | 同步 Group 与 Project 成员到目标实例 |
| 4 | `user-step-04-block-users.sh` | 把旧实例为 `blocked` 的用户在新实例重新 block（读 `users_to_block.txt`） |

```bash
./gitlab-migrate-users.sh all      # 执行用户步骤 1-3（不含 4）
./gitlab-migrate-users.sh 1 2 3     # 分步执行
./gitlab-migrate-users.sh 4         # 项目迁移完成后，恢复 blocked 状态
```

**收集范围**：仅迁移在 `repos.txt` 所列项目上有访问权的用户（含 Group 继承成员与个人项目 owner）。自动跳过 bot 与非 `active` 用户；如需保留 `blocked` 用户的账号（常见于其名下还有个人项目），通过 `INCLUDE_BLOCKED_USERS` 控制：

| 取值 | 行为 |
|------|------|
| `false`（默认） | 跳过所有 blocked 用户 |
| `personal` | 只收集在 `repos.txt` 中拥有个人项目（`user\|<username>\|...`）的 blocked 用户，推荐 |
| `true` | 收集全部 blocked 用户（会为无个人项目的离职账号也创建账号并发送密码重置邮件） |

**blocked 用户处理**：

| 阶段 | 行为 |
|------|------|
| 步骤 1 | 按上表规则收集 `blocked` / `ldap_blocked` 用户，`users.txt` 保留原 `state` |
| 步骤 2 | 正常创建（GitLab 新建用户默认 active），并写入 `users_to_block.txt` |
| 仓库步骤 3/4/5 | 此时账号为 active，个人项目可正常创建、push |
| 步骤 4 | 按 `users_to_block.txt` 逐个 `POST /users/:id/block`；已是 blocked 则跳过（幂等） |

> 不要在步骤 2 之后立即 block：blocked 用户的 namespace 下可能无法创建项目或推送代码，因此步骤 4 必须在仓库迁移（`./gitlab-migrate.sh 3 4 5`）完成后再执行。若检测不到 `projects_skipped_user.txt`，步骤 4 会打印提醒。

**个人项目与 username 一致性**：拥有个人项目的用户，如果新实例上 username 冲突（例如顶级路径已被同名 Group 占用），步骤 2 **不会**再降级为 `${username}-user`，而是直接 `[FAIL]` 并提示先释放该路径。原因是仓库步骤 3 按 `repos.txt` 中的旧 username 解析个人 namespace，username 一旦改变，其个人项目会被永久跳过。

**权限要求**：`OLD_TOKEN` / `NEW_TOKEN` 均需管理员 `api` 权限（读取用户邮箱、创建用户、管理成员）。

**输出文件**：

| 文件 | 格式 / 说明 |
|------|-------------|
| `users.txt` | `old_id\|username\|email\|name\|state` |
| `users_mapped.txt` | `old_id\|new_id\|username\|email` |
| `users_created.txt` | 本次新创建的用户名 |
| `users_to_block.txt` | `old_id\|new_id\|username\|state`，旧实例为 blocked 的用户（步骤 4 使用） |
| `members_fail.log` | 成员同步失败记录 |

新用户创建时设 `reset_password=true`，由 GitLab 发送密码重置邮件。用户需自行在新实例重新添加 SSH Key 和 PAT。

## 使用方法

### 仓库迁移

```bash
./gitlab-migrate.sh              # 查看帮助
./gitlab-migrate.sh all          # 执行全部步骤 1-6
./gitlab-migrate.sh 1 2 3        # 组合执行
```

### 可见性回填（可选）

```bash
./gitlab-migrate.sh 1            # 旧 repos.txt 没有 visibility 字段时先重跑步骤 1
./gitlab-migrate.sh 7            # 交互确认后按旧实例可见性修改已建资源
FORCE=true ./gitlab-migrate.sh 7 # 跳过确认（脚本化场景）
```

> 步骤 7 只修改可见性，不会创建/删除资源，也不会改动其他设置。`all` 不包含步骤 7。

### 用户迁移

```bash
./gitlab-migrate-users.sh        # 查看帮助
./gitlab-migrate-users.sh all    # 执行用户步骤 1-3
./gitlab-migrate-users.sh 4      # 恢复 blocked 状态（放最后）
```

### 直接运行单步脚本

```bash
./scripts/step-04-mirror-clone.sh
./scripts/user-step-01-fetch-users.sh
```

### 步骤 4/5 耗时与后台运行

步骤 4（串行 `git clone --mirror`）和步骤 5（并行 `git push --mirror`）会搬运全部仓库数据。仓库数量多或单仓体积大时，往往需要数小时甚至更久，不适合长时间挂着交互终端。

建议用 `nohup` 后台执行，并提前在 `scripts/config.sh` 配好 git 凭据（尤其是 `OLD_GIT_PASSWORD`）：`nohup` 为非交互环境，无法弹出密码提示。

```bash
# 分别后台跑步骤 4、5（日志写入当前目录）
nohup ./gitlab-migrate.sh 4 > step4-clone.log 2>&1 &
nohup ./gitlab-migrate.sh 5 > step5-push.log 2>&1 &

# 或一次跑完 clone / push / 汇总
nohup ./gitlab-migrate.sh 4 5 6 > migrate-456.log 2>&1 &

# 查看进度
tail -f step4-clone.log
# 或
tail -f migrate-456.log
```

走 HTTPS 时，单个仓库很大，clone 或 push 可能中途断开，日志里常见 `RPC failed; curl 56`、`unexpected eof while reading` 或 `the remote end hung up unexpectedly`。先把 git 的 HTTP 缓冲调到 500MB 再重跑：

```bash
git config --global http.postBuffer 524288000
./gitlab-migrate.sh 4
```

这是本机 git 的全局设置，只影响之后的 HTTPS clone/push。两种传输方式的差异和各自要注意的地方见「HTTPS 与 SSH」。

步骤 4 已 clone 的本地裸仓库会自动跳过，中断后可继续用同一命令续跑。步骤 5 不会自动跳过已成功项；每次开始前把已有的 `success.log` / `fail.log` 移到 `history/`，再从空文件记录这一次。步骤 6 只统计当前这两个文件。

## 认证说明

### API 与 git 是两套凭据

- **`OLD_TOKEN` / `NEW_TOKEN`** 用于 **API** 调用（`PRIVATE-TOKEN` 头）。
- **git clone / push** 走 HTTP Basic 认证，用户名/密码的合法组合取决于实例版本。

> **关键区别**：旧版 GitLab 的 `private_token`（`GET /user` 里返回的那个）只能用于 API，**不能用于 git**。它和 Personal Access Token 不是一回事，git 认证只认后者。

脚本会通过 `GET /user` 判断 `OLD_TOKEN` 是否就是 `private_token`。若是，交互运行时会提示输入登录密码；非交互环境则要求配置 `OLD_GIT_PASSWORD`。

git HTTP 可接受的凭据：

| 方式 | 用户名 | 密码 | 适用版本 |
|------|--------|------|----------|
| 账号密码 | GitLab 用户名 | 登录密码 | 所有版本（旧实例推荐） |
| OAuth access token | `oauth2` | OAuth token | 支持 OAuth 的版本 |
| Personal Access Token | Token 所属用户 | PAT | GitLab >= 8.11 |
| SSH | — | — | 所有版本。在 `config.sh` 设 `GIT_PROTOCOL="ssh"`，见下方 |

推荐做法（旧实例走 HTTPS）：在 `scripts/config.sh` 里设置

```bash
OLD_GIT_USER="hanqunfeng"
OLD_GIT_PASSWORD="your-login-password"
```

或者直接交互运行 `./gitlab-migrate.sh 4`，脚本检测到 `private_token` 后会提示输入密码（密码不落盘）。

### HTTPS 与 SSH

步骤 4/5 用 `GIT_PROTOCOL` 选择传输方式，默认 `https`。`repos.txt` 和 `OLD_GITLAB` / `NEW_GITLAB` 保持 HTTPS；设为 `ssh` 时，脚本把地址换成 `git@主机:路径.git`：

```text
https://gitlab.example.com/group/project.git
git@gitlab.example.com:group/project.git
```

API（步骤 1–3、7 和用户迁移）两种方式都仍然使用 `OLD_TOKEN` / `NEW_TOKEN`。

两边网络都正常时，峰值带宽差不多。大仓库走 HTTPS 时，pack 要经过 Git smart HTTP 和 TLS，中途容易被断开，看起来就像变慢或失败。SSH 在一条通道里直接传 pack，不经过这层 HTTP，大仓库通常更稳，也不用配置 `http.postBuffer`。

**两种方式都要注意：**

- 仓库多或体积大时耗时长，用 `nohup` 后台跑。
- 步骤 4 已存在的本地裸仓库会 `[SKIP]`。中途从 HTTPS 改成 SSH（或反过来）再跑，已完成的不会重克隆；失败时删掉的残缺目录会按当前协议重新 clone。
- 步骤 5 不会跳过已成功项。换协议后会把所有本地裸仓库再 `push --mirror` 一次；远端没有被人改过时，只是再对齐 refs。
- 步骤 5 并发过高时，新实例可能拒绝连接或返回 502/503，把 `CONCURRENCY` 调低。
- 网络中断（`curl 56`、连接重置、超时，以及**没有**伴随 `Out of memory` 的 `early EOF`）会自动重试，默认再试 3 次、间隔 15 秒，用 `GIT_RETRY_TIMES` / `GIT_RETRY_INTERVAL` 调整。
- 日志里出现 `Out of memory` 或 `malloc failed` 时不重试。这是对应 GitLab 打包时内存不足；后面的 `early EOF`、`possible repository corruption` 是连带报错。到那台机器上用 git 用户设置 `pack.windowMemory 100m`、`pack.threads 1`，或给机器加 swap，然后再重跑。

**HTTPS 额外注意：**

- git 认证是账号密码、OAuth token 或真正的 PAT（GitLab ≥ 8.11）。旧版 `private_token` 只能调 API，不能用于 clone。`nohup` 下无法输入密码，须事先写好 `OLD_GIT_PASSWORD`。
- 大仓库中断时，日志常见 `RPC failed; curl 56`、`unexpected eof while reading`、`the remote end hung up unexpectedly`。先把 HTTP 缓冲调到 500MB 再重跑：`git config --global http.postBuffer 524288000`。这项配置只影响 HTTPS。

**SSH 额外注意：**

- 跑迁移的机器要能连上旧、新实例的 SSH 端口（默认 22）。端口不同时，在 `~/.ssh/config` 里为该主机指定 `Port`。
- 旧实例建议用 RSA。生成后把公钥加到两边有读/写权限的账号，并先确认能登录，避免 `nohup` 卡在主机指纹或口令上：

```bash
ssh-keygen -t rsa -b 4096 -C "gitlab-migrate"
cat ~/.ssh/id_rsa.pub
ssh -T git@旧GitLab主机
ssh -T git@新GitLab主机
```

账号公钥和主机指纹是两回事。`id_rsa.pub` 贴到旧、新 GitLab 的 SSH Keys，只表示这个账号被允许登录。每台 GitLab 还有自己的主机密钥，本机第一次连接时才会把指纹写入 `~/.ssh/known_hosts`。

步骤 4/5 使用 `BatchMode=yes`。指纹不在 `known_hosts` 里时，SSH 不会询问 yes/no，直接报 `Host key verification failed`。旧实例能 clone、新实例一 push 就失败，通常是因为这台机器以前 SSH 登录过旧主机，旧指纹已经在 `known_hosts` 里，新主机名还没有。两边贴同一把账号公钥不能代替 `ssh -T`。

两边的 `ssh -T` 都要在跑迁移的这台机器上执行，看到询问时输入 `yes`，出现欢迎语后再开始步骤 4/5。若提示 `REMOTE HOST IDENTIFICATION HAS CHANGED`，说明该主机重装过，先删掉 `known_hosts` 里对应的旧行，再执行一次 `ssh -T`。

- 密钥口令留空，或先 `ssh-add`。设了口令又没放进 agent 时，后台任务会停在输入口令。
- 确认能登录后，在 `scripts/config.sh` 设置 `GIT_PROTOCOL="ssh"`。未设置时默认 `https`。
- 并发过高时，新实例的 sshd 可能直接拒绝新连接，同样把 `CONCURRENCY` 调低。

手动测试 clone 示例：

```bash
GIT_USER="hanqunfeng"
GIT_PASS="your-login-password"    # 账号密码；或 OLD_GIT_USER=oauth2 + OAuth token
repo="https://gitlab.example.com/group/project.git"

GIT_TERMINAL_PROMPT=0 \
git -c "credential.helper=!f() { echo \"username=${GIT_USER}\"; echo \"password=${GIT_PASS}\"; }; f" \
  clone --mirror "$repo" /tmp/project-test.git
```

API 调用项目路径时，`group/project` 中的斜杠须 URL 编码为 `%2F`：

```bash
project="ios/vault-ios"
encoded=$(jq -nr --arg v "$project" '$v|@uri')
curl -s --header "PRIVATE-TOKEN: $OLD_TOKEN" \
  "$OLD_GITLAB/api/v3/projects/${encoded}"
```

> **含点号的项目名**：Rails 会把路径最后一段的 `.xxx` 当作响应格式（`format`），例如 `Launcher-client/LiveSDK_1.1_ZTE_MF3.5` 会被解析成 id=`...MF3` + format=`5`，请求落到非 API 路由并 302 到登录页。脚本的 `urlencode()` 因此会把 `.` 一并编码为 `%2E`；手工调试时建议保持一致：`jq -nr --arg v "$project" '$v|@uri|gsub("\\."; "%2E")'`。

## 断点续传

各步骤均支持重复执行：

| 步骤 | 跳过条件 |
|------|----------|
| 2 | Group 已存在；`user` namespace 始终跳过；已存在 Group 的可见性不会被本步骤修改 |
| 3 | Project 已存在（按 `namespace/project` 路径判断）；已存在项目的可见性不会被本步骤修改 |
| 4 | 本地 `{namespace}/{project}.git/` 目录已存在 |
| 5 | 无自动跳过已成功项；空仓库（无分支/标签）直接跳过。失败项记录在 `fail.log` |
| 7 | 已是目标可见性则跳过；找不到资源则告警并继续（幂等） |
| 用户 2 | 用户已存在（按 username / email 匹配） |
| 用户 3 | 成员已存在且权限足够则跳过，否则尝试提升 |
| 用户 4 | 新实例上已是 `blocked` 则跳过（幂等） |

步骤 1 每次执行会**清空并重新生成** `repos.txt`。

## 纠错与清理

本工具**不提供**远程删除脚本。新版 GitLab 普遍启用**延迟删除**（保留期至少 1 天，且通常不可关闭），通过 API 删除 Group / Project 只会进入计划删除状态，难以即时回滚，自动化清理价值有限。

**建议做法**：

| 场景 | 处理方式 |
|------|----------|
| 误创建 Group / Project | 在新 GitLab **Web 界面**或 **Admin** 中删除，等待保留期结束 |
| 查看本次新建了哪些资源 | 查看 `gitlab-migration/groups_created.txt`、`projects_created.txt` |
| 清理本地 mirror | 手动删除 `gitlab-migration/{namespace}/{project}.git/` |
| 误将个人 namespace 建成 Group | 在 Admin 删除该 Group，确认步骤 2 已跳过 `user` namespace 后重新迁移 |

迁移前建议在测试环境验证步骤 1–3，确认 `repos.txt` 中 `namespace_kind` 正确后再批量创建资源。

## 日志说明

| 前缀 | 含义 |
|------|------|
| `[INFO]` | 流程信息 |
| `[GROUP]` / `[PROJECT]` / `[USER]` | 正在处理的资源 |
| `[CREATED]` | 新创建成功 |
| `[SKIP]` | 已存在或不需要处理，跳过 |
| `[WARN]` | 警告（如个人项目 members 为空、用户未创建等） |
| `[CLONE]` / `[PUSH]` | Git 操作 |
| `[OK]` / `[FAIL]` | Push 结果（写入 log 文件） |
| `[BLOCKED]` | 用户步骤 4 重新 block 成功 |
| `[ERROR]` | 错误 |

## 常见问题

### 新实例上创建的项目全是 private

**原因**：旧版脚本创建 Group/Project 时没有传 `visibility`，GitLab 会使用实例默认值（新版默认 **private**）；旧版 `repos.txt` 也没有采集可见性。

**处理**：

```bash
./gitlab-migrate.sh 1    # 重新采集旧实例 visibility（v3 的 visibility_level 会自动映射）
./gitlab-migrate.sh 7    # 回填已创建 Group/Project 的可见性（交互确认）
```

注意：

- Group 可见性会限制其下项目，项目不能比父 Group 更开放。步骤 7 的顺序是「先放宽 Group → 再改项目 → 最后收紧 Group」。
- 若新实例在 **Admin → Settings → Visibility and access controls** 禁用了 `public` / `internal`，API 会返回 400/403，需先放开或保持 private。
- 旧实例 Group API 未返回可见性时，脚本会按组内项目的最大可见性推断：推断值可用于创建 Group 和**放宽**已有 Group，但不会用于**收紧**已有 Group，避免把原本更开放的组误降为 private。
- **Group 项目更新失败、个人项目成功**：通常是父 Group 仍是 private。重新执行步骤 7 会先按推断值放宽 Group，再更新项目。
- 已存在的资源不会被步骤 2/3 自动修改，必须显式执行步骤 7。

### clone / push 提示输入密码

检查 `OLD_TOKEN` / `NEW_TOKEN` 是否有效，以及是否具备 `read_repository` / `write_repository` 权限。

### 提示未找到 scripts/config.sh

执行 `cp scripts/config.example.sh scripts/config.sh` 并填入你的配置。

### API 返回 HTML 重定向（`You are being redirected`）

常见原因：

1. 项目路径未 URL 编码（`group/project` 须编码为 `group%2Fproject`）
2. API 版本与实例不匹配 — 仅支持 **v3→v4** 或 **v4→v4**，见上文 [API 版本配置](#api-版本配置重要)
3. 将 `OLD_GITLAB_API_VERSION` 配成 `v4`，但源实例实际只有 v3（或反之）

### 旧版 GitLab（v3）拉取成员为空

- `/projects/:id/members` 仅返回**直接成员**，Group 继承成员须通过 `/groups/:id/members` 获取
- 个人项目 `members` 常为 `[]`，权限在 **owner** 上，脚本会自动收集 owner
- v3 的 `namespace` 无 `kind` 字段，步骤 1 通过 `owner_id` 推断类型

### 创建用户报 username 已被使用，但用户列表中找不到

GitLab 的 username 与 Group 顶级 path 共享命名空间。若之前误将个人 namespace 建成了 Group（如 Group `hanqunfeng`），则无法创建同名用户。在 Admin 中删除误建的 Group（等待延迟删除保留期），并确保步骤 2 已正确跳过 `user` namespace 后重试。

若该用户在 `repos.txt` 中拥有个人项目（`user|<username>|...`），步骤 2 会直接 `[FAIL]` 而不会自动降级为 `${username}-user` —— 因为仓库步骤 3 按旧 username 解析个人 namespace，换名会导致其个人项目永久被跳过。必须释放原路径后重跑。

### 个人项目步骤 3 被跳过

常见原因有两种，见 `projects_skipped_user.txt` 与对应日志：

1. **目标实例上尚无对应用户**：先执行 `./gitlab-migrate-users.sh 2` 创建用户，再重新执行 `./gitlab-migrate.sh 3`。
2. **该用户在旧实例为 `blocked`**：默认不会被用户步骤 1 收集。设置 `INCLUDE_BLOCKED_USERS="personal"`（只收集拥有个人项目的 blocked 用户）或 `"true"`（全部）后重跑用户步骤 1/2；待仓库步骤 3/4/5 完成后再执行用户步骤 4 重新 block。

## License

[MIT](LICENSE)
