
# 【开源工具】GitLab 跨大版本迁移实战：告别逐级升级，一键迁移仓库与用户权限

> **摘要**：当 GitLab 实例版本过旧（如 7.x / 8.x / 9.x），官方要求按版本逐级升级，路径长、风险高。本文介绍我开源的 Shell 工具 `gitlab-migrate`——通过「新装 GitLab + 数据迁移」的方式，自动化完成仓库 mirror 迁移、Group/个人项目区分处理、用户权限同步，并保留项目可见性，支持断点续传与并行推送。

---

## 一、背景：为什么需要这个工具？

公司或团队里跑着一个 **GitLab 7.x / 8.x / 9.x** 的老实例，操作系统老旧、PostgreSQL 版本跟不上，想升到 **GitLab 19.x** 却发现：

1. **官方不支持跨大版本直接升级**，必须按 [Upgrade GitLab](https://docs.gitlab.com/update/) 路径逐级 `gitlab-ctl upgrade`；
2. 每一步都伴随数据库迁移、服务重启，一旦失败回滚成本高；
3. 旧版备份往往也无法直接导入全新实例；
4. 更麻烦的是，**GitLab 11.0 起 API v3 被完全移除**，很多自动化脚本对接老实例时会踩坑。

如果你的核心诉求是 **「把代码仓库迁到一台新机器上的现代 GitLab」**，而不是完整保留 Issue、Merge Request、Wiki、CI 流水线历史等协作元数据，那么 **「新装 + 迁移」** 通常比原地逐级升级更简单、更可控。

基于这个场景，我编写并开源了 **`gitlab-migrate`**：

**项目地址**：https://github.com/hanqunfeng/gitlab-migrate

---

## 二、方案对比：原地升级 vs 新装迁移

| 对比项 | 官方逐级升级 | 本工具（新装 + 迁移） |
|:--------|:-------------|:----------------------|
| 适用场景 | 相近版本（如 18.x → 19.x） | 跨多个大版本（如 9.x → 19.x） |
| 对旧服务器要求 | 高（OS、PG 等须满足中间版本） | 低（旧实例只读，新实例独立部署） |
| 迁移内容 | 全量（含 Issue、MR 等） | Git 仓库 + 用户/成员权限 + 可见性 |
| 切换窗口 | 升级期间服务可能中断 | 旧实例可继续运行，分批迁移后统一切流量 |
| 失败恢复 | 回滚复杂 | 分步执行，已完成项自动跳过 |

> **说明**：若你只是 18.x → 19.x 这类相近版本升级，请直接用官方文档，无需本工具。

---


## 三、先选路线

两条路线都会跑仓库脚本和用户脚本。差别只有一处：**有没有个人项目**。

个人项目（`repos.txt` 里 `namespace_kind` 为 `user`，例如 `hanqunfeng/wifitest`）必须建在对应用户的命名空间下。新实例上还没有这个用户时，仓库步骤 3 会跳过它。所以用户要在步骤 3 之前建好。

只有 Group 项目时，没有这种依赖，仓库可以先迁完，用户和成员后补。

| | 路线一：只有 Group 项目 | 路线二：还有个人项目 |
|---|---|---|
| 仓库步骤 | 先跑完 `1` → `6` | `1`、`2` 之后插入用户，再跑 `3` → `6` |
| 用户步骤 1、2、3 | 仓库完成之后 | 用户 1、2 在仓库步骤 3 **之前**；用户 3 在步骤 6 **之后** |
| 用户步骤 4 | 可选，见下文。两条路线都放在最后 | 同左 |

路线一只处理 Group 项目。`repos.txt` 里若还有个人项目，步骤 2 不会为它们建 Group，步骤 3 会因用户不存在而跳过。确认要迁这些个人项目时，改走路线二：补跑用户步骤 1、2，再执行仓库步骤 3。

## 四、安装

```bash
git clone https://github.com/hanqunfeng/gitlab-migrate.git
cd gitlab-migrate
cp scripts/config.example.sh scripts/config.sh
chmod +x gitlab-migrate.sh gitlab-migrate-users.sh scripts/*.sh
```

`scripts/config.sh` 已在 `.gitignore` 中，不要提交到公开仓库。

环境：bash 4+、`curl`、`jq`、`git`。

## 五、配置

编辑 `scripts/config.sh`。下面三块分开填：大家共用的、走 HTTPS 才需要的、走 SSH 才需要的。API 和 git 传输是两套凭据，选 SSH 也不能删掉 Token。

### 两条路线都要填

| 变量 | 说明 |
|------|------|
| `OLD_GITLAB` | 源 GitLab 地址，如 `https://old-gitlab.example.com` |
| `NEW_GITLAB` | 目标 GitLab 地址 |
| `OLD_TOKEN` | 源实例 Token。拉列表、读成员需要 `api`（或 `read_api`）和 `read_repository` |
| `NEW_TOKEN` | 目标实例 Token。建 Group / Project / 用户、改成员需要 `api`，推代码需要 `write_repository`。用户迁移需要管理员 `api`（读邮箱、创建用户） |
| `OLD_GITLAB_API_VERSION` | 源实例 API，`v3` 或 `v4`，默认 `v3` |
| `NEW_GITLAB_API_VERSION` | 目标实例 API，**固定 `v4`** |
| `WORKDIR` | 工作目录，默认 `./gitlab-migration` |
| `CONCURRENCY` | 步骤 5 并行 push 数，默认 `6`。SSH 或大仓库建议降到 `2` 或 `3` |
| `GIT_RETRY_TIMES` | 步骤 4/5 在网络中断后的重试次数，默认 `3`。`0` 表示不重试。远端 `Out of memory` 不重试 |
| `GIT_RETRY_INTERVAL` | 重试间隔秒数，默认 `15` |

API 版本只支持下面两种组合。访问 `https://<地址>/api/v3/version` 和 `/api/v4/version`，能返回 JSON 的就是该填的版本。

| 场景 | `OLD_GITLAB_API_VERSION` | `NEW_GITLAB_API_VERSION` |
|------|--------------------------|--------------------------|
| 旧版 → 新版（8.x / 9.x 常见） | `v3` | `v4` |
| 两个现代实例 | `v4` | `v4` |

不要把 `NEW_GITLAB_API_VERSION` 设成 `v3`。目标实例的写入依赖 v4。

GitLab 8.x 默认是 v3。9.0 起推荐 v4，v3 仍在。11.0 起 v3 被删除，只能用 v4。

### 用户步骤 4 才用到的参数

`INCLUDE_BLOCKED_USERS` 决定用户步骤 1 收不收旧实例上已锁定（`blocked` / `ldap_blocked`）的用户。用户步骤 4 只处理这里收进来、并由用户步骤 2 写入 `users_to_block.txt` 的账号。

| 取值 | 行为 |
|------|------|
| `false`（默认） | 不收集。没有 `users_to_block.txt`，用户步骤 4 无事可做 |
| `personal` | 只收集在 `repos.txt` 里拥有个人项目的 locked 用户。路线二需要迁这些人的个人项目时用这个 |
| `true` | 收集全部 locked 用户。没有个人项目的离职账号也会被建号，并收到密码重置邮件 |

两条路线都是等仓库步骤 3、4、5 完成后再跑用户步骤 4。锁定用户的命名空间下可能无法建项目或推代码，所以不能在仓库步骤 3 之前就把他们重新锁定。

### 代码传输：HTTPS

步骤 4、5 默认走 HTTPS。在公共配置之外再加上：

```bash
GIT_PROTOCOL="https"
OLD_GIT_USER="你的用户名"
OLD_GIT_PASSWORD="登录密码"
```

`OLD_TOKEN` / `NEW_TOKEN` 只用于 API。旧版 GitLab 的 `private_token`（`GET /user` 返回的那个）不能用于 `git clone`。git 认的是账号密码、OAuth access token，或 GitLab ≥ 8.11 的 Personal Access Token。

| 方式 | 用户名 | 密码 | 适用 |
|------|--------|------|------|
| 账号密码 | GitLab 用户名 | 登录密码 | 所有版本，旧实例建议用这个 |
| OAuth access token | `oauth2` | OAuth token | 支持 OAuth 的版本 |
| Personal Access Token | Token 所属用户 | 该 PAT | GitLab ≥ 8.11 |

两项留空时，脚本会看 `OLD_TOKEN` 是不是旧版 `private_token`。交互运行会提示输入密码（不落盘）；`nohup` 下无法输入，必须事先写好 `OLD_GIT_PASSWORD`。

大仓库走 HTTPS 时，pack 经过 HTTP 和 TLS，中途可能断开，日志里常见 `RPC failed; curl 56`、`unexpected eof`、`the remote end hung up unexpectedly`。先把缓冲调到 500MB 再重跑。这项只影响 HTTPS。

这条配置改的是 **跑迁移脚本那台机器**上、**当前跑脚本的用户** 的 Git 客户端（本机 `~/.gitconfig`），不是 GitLab 服务器，也不是系统用户 `git`：

```bash
# 在跑 ./gitlab-migrate.sh 的那台机器上、用跑脚本的同一用户执行
git config --global http.postBuffer 524288000
```

### 代码传输：SSH

不需要 `OLD_GIT_PASSWORD`。把传输改成 SSH 即可，Token 仍然保留给 API：

```bash
GIT_PROTOCOL="ssh"
```

`repos.txt` 里仍是 HTTPS 地址。步骤 4、5 会换成 `git@主机:组/项目.git`。

1. 在跑迁移的机器上生成密钥。旧实例建议用 RSA：

```bash
ssh-keygen -t rsa -b 4096 -C "gitlab-migrate"
cat ~/.ssh/id_rsa.pub
```

2. 把同一把公钥加到旧、新 GitLab 上有读/写权限的账号。
3. 两边各登录一次，把主机指纹写入 `~/.ssh/known_hosts`。看到询问时输入 `yes`：

```bash
ssh -T git@旧GitLab主机
ssh -T git@新GitLab主机
```

账号公钥和主机指纹不是一回事。公钥只表示这个账号可以登录。每台 GitLab 还有自己的主机密钥。步骤 4/5 使用 `BatchMode`，指纹不在 `known_hosts` 里时不会询问，直接报 `Host key verification failed`。旧实例能 clone、新实例一 push 就失败，通常是因为这台机器以前连过旧主机，新主机名还没有指纹。若提示 `REMOTE HOST IDENTIFICATION HAS CHANGED`，先删掉 `known_hosts` 里那一行，再执行 `ssh -T`。

密钥口令留空，或先 `ssh-add`。设了口令又没放进 agent 时，`nohup` 会停在输入口令。SSH 默认端口 22，其他端口写在 `~/.ssh/config` 的 `Port` 里。

两边网络正常时，峰值带宽差不多。大仓库走 SSH 通常更稳，因为不经过 Git 的 smart HTTP，也不用 `http.postBuffer`。步骤 5 的每一路 push 都是一条独立 SSH 连接，并发太高时 sshd 会在握手阶段直接断开（`kex_exchange_identification: Connection closed`），把 `CONCURRENCY` 降到 `2` 或 `3`。

## 六、路线一：只有 Group 项目

先迁完仓库，再创建用户并同步成员。

```bash
./gitlab-migrate.sh 1    # 拉取项目列表，生成 repos.txt
./gitlab-migrate.sh 2    # 创建 Group（个人 namespace 会跳过）
./gitlab-migrate.sh 3    # 创建 Group 下的空项目
./gitlab-migrate.sh 4    # 从旧实例 mirror clone 到本地
./gitlab-migrate.sh 5    # mirror push 到新实例
./gitlab-migrate.sh 6    # 看本次成功/失败数量

./gitlab-migrate-users.sh 1    # 收集有项目访问权的用户
./gitlab-migrate-users.sh 2    # 在新实例创建用户
./gitlab-migrate-users.sh 3    # 同步 Group / Project 成员
```

仓库多或单仓很大时，步骤 4、5 往往要跑很久，用 `nohup`，见下文「十一、步骤 4 和 5」。

需要把旧实例上已锁定的账号在新实例重新锁定时，确认 `INCLUDE_BLOCKED_USERS` 不是 `false`，再在最后执行用户步骤 4。

## 七、路线二：还有个人项目

用户步骤 1、2 必须夹在仓库步骤 2 和 3 之间。步骤 3 用 `repos.txt` 里的旧用户名找个人命名空间，用户还没建好就会把这些项目记入 `projects_skipped_user.txt` 并跳过。

```bash
./gitlab-migrate.sh 1    # 拉取项目列表（含 group / user）
./gitlab-migrate.sh 2    # 只建 Group

./gitlab-migrate-users.sh 1    # 收集用户（依赖 repos.txt）
./gitlab-migrate-users.sh 2    # 创建用户。须在仓库步骤 3 之前

./gitlab-migrate.sh 3    # 创建项目。个人项目此时可以挂到对应用户下
./gitlab-migrate.sh 4    # mirror clone
./gitlab-migrate.sh 5    # mirror push
./gitlab-migrate.sh 6    # 汇总

./gitlab-migrate-users.sh 3    # 同步成员
```

若被锁定的用户名下还有个人项目，先把 `INCLUDE_BLOCKED_USERS` 设为 `personal`，否则用户步骤 1 不会收集他们，步骤 3 仍然会跳过其个人项目。仓库步骤 3、4、5 都完成后再执行用户步骤 4，把这些账号重新锁定。

拥有个人项目的用户，新实例上的 username 必须和旧的一致。若顶级路径已被同名 Group 占用，用户步骤 2 会直接失败，不会改成 `用户名-user`。先在新实例上释放该路径，再重跑用户步骤 2 和仓库步骤 3。

## 八、用户步骤 4：按 INCLUDE_BLOCKED_USERS 重新锁定

这是可选项，不在两条路线的主序列里，两条路线都放在最后。

| `INCLUDE_BLOCKED_USERS` | 用户步骤 4 |
|-------------------------|------------|
| `false` | 不收集 locked 用户，步骤 4 无事可做 |
| `personal` 或 `true` | 用户步骤 2 创建账号（新建用户默认是 active），并写入 `users_to_block.txt`。步骤 4 按这个文件重新 block，已经是 blocked 的会跳过 |

```bash
./gitlab-migrate-users.sh 4
```

`./gitlab-migrate-users.sh all` 只跑用户步骤 1 到 3，不包含 4。

新用户创建时会让 GitLab 发密码重置邮件。SSH Key 和 PAT 需要用户自己在新实例上重新添加。

## 九、仓库步骤 7：给以前的迁移补可见性

当前脚本在 `MIGRATE_VISIBILITY` 为默认的 `true` 时，步骤 2、3 创建 Group 和 Project 就会带上旧实例的可见性。这次按路线一或路线二跑完的，不用再跑步骤 7。

步骤 7 给已经用旧版脚本迁完的实例用。那些 Group / Project 当初没传 `visibility`，在新 GitLab 上全是 `private`。它只修改可见性，不创建、不删除、不推代码。`./gitlab-migrate.sh all` 不包含步骤 7。

```bash
./gitlab-migrate.sh 1            # 旧的 repos.txt 没有 visibility 列时，先重新拉列表
./gitlab-migrate.sh 7            # 交互确认后回填
FORCE=true ./gitlab-migrate.sh 7 # 跳过确认
```

顺序是先放宽 Group，再改项目，最后收紧 Group。项目的可见性不能高于父 Group。新实例若在 Admin 里禁用了 `public` / `internal`，API 会返回 400/403。`MIGRATE_VISIBILITY=false` 时，步骤 2、3 和步骤 7 都不改可见性，沿用目标实例的默认值。

## 十、各步骤做什么

仓库入口是 `./gitlab-migrate.sh`，用户入口是 `./gitlab-migrate-users.sh`。两边的步骤编号互不影响。

| 步骤 | 做什么 |
|------|--------|
| 仓库 1 | 从旧实例拉项目列表，写成 `repos.txt`（含 `group`/`user` 和可见性） |
| 仓库 2 | 只为 Group 命名空间建 Group。个人 namespace 跳过，避免和用户名抢顶级路径 |
| 仓库 3 | 建空项目。Group 项目建在 Group 下，个人项目建在用户命名空间下 |
| 仓库 4 | `git clone --mirror` 到本地 `{namespace}/{project}.git` |
| 仓库 5 | `git push --mirror` 到新实例。空仓库（没有分支和标签）直接跳过 |
| 仓库 6 | 统计本次 `success.log` / `fail.log` |
| 仓库 7 | 可选。给旧脚本创建的资源回填可见性，见上一节 |
| 用户 1 | 按 `repos.txt` 收集有访问权的用户（含 Group 继承成员和个人项目 owner） |
| 用户 2 | 在新实例创建用户；已存在则记下 ID 映射 |
| 用户 3 | 把 Group / Project 成员同步到新实例 |
| 用户 4 | 可选。按 `INCLUDE_BLOCKED_USERS` 的收集结果重新锁定 |

`repos.txt` 每行一条，`|` 分隔：

```text
namespace_kind|namespace|project|http_url_to_repo|visibility
```

```text
group|android|tool|https://gitlab.example.com/android/tool.git|public
user|hanqunfeng|wifitest|https://gitlab.example.com/hanqunfeng/wifitest.git|internal
```

只有 4 列的旧文件仍能读。这种情况下新建资源按 `private` 处理，步骤 7 会要求先重跑步骤 1。

可以只跑其中几步：

```bash
./gitlab-migrate.sh              # 帮助
./gitlab-migrate.sh all          # 仓库步骤 1–6，不含 7，也不含用户步骤
./gitlab-migrate.sh 4 5 6
./gitlab-migrate-users.sh all    # 用户步骤 1–3，不含 4
```

## 十一、步骤 4 和 5

这两步搬运全部仓库数据，数量多或单仓大时会跑很久。`nohup` 不会询问密码或主机指纹，HTTPS 要先写好 `OLD_GIT_PASSWORD`，SSH 要先做完 `ssh -T`。

```bash
nohup ./gitlab-migrate.sh 4 > step4-clone.log 2>&1 &
nohup ./gitlab-migrate.sh 5 > step5-push.log 2>&1 &
tail -f step4-clone.log
```

路线二若还要把汇总接在同一次后台任务里，用 `nohup ./gitlab-migrate.sh 4 5 6 > migrate-456.log 2>&1 &`。路线二的用户步骤 3 仍然要等这次结束再跑。

网络中断（`curl 56`、连接重置、超时，以及没有伴随 `Out of memory` 的 `early EOF`）会按 `GIT_RETRY_TIMES` 重试。日志里出现 `Out of memory` 或 `malloc failed` 时不重试：那是 **GitLab 服务器**在打包时内存不足，后面的 `early EOF`、`possible repository corruption` 是连带报错。

要改配置的是 **GitLab 所在那台服务器**，不是跑迁移脚本的机器：

| 报错发生在 | 登录哪台机器改配置 |
|------------|--------------------|
| 步骤 4 `clone` | **源 GitLab**（旧实例）服务器 |
| 步骤 5 `push` | **目标 GitLab**（新实例）服务器 |

Omnibus 安装下，打包由系统用户 `git` 执行，读的是该用户自己的 `~/.gitconfig`。用 `root` 或你自己的登录账号执行 `git config --global` **无效**。在对应 GitLab 服务器上执行：

```bash
sudo -u git git config --global pack.windowMemory 100m
sudo -u git git config --global pack.threads 1
sudo -u git git config --global pack.deltaCacheSize 128m
```

内存长期紧张时，给 **这台 GitLab 服务器**加 swap，然后再重跑对应步骤。跑迁移脚本那台机器上的 `git config`、以及当前跑脚本的用户，解决不了远端打包 OOM。

空仓库没有分支和标签。步骤 5 会直接 `[SKIP]`，记入 `success.log`，不会去 push，也不会被误判成网络中断。

步骤 4 已有本地目录会跳过。中途从 HTTPS 改成 SSH 再跑，已 clone 完的不会重拉。步骤 5 不跳过已成功项，换传输方式后会再 push 一次；远端没有被人改过时，只是再对齐 refs。

步骤 5 开始前，若已有 `success.log` / `fail.log`，会移到 `gitlab-migration/history/`（文件名带时间戳），再从空文件记录这一次。步骤 6 只统计当前这两个文件。

每一步结束都会打横幅：全部成功是 `[DONE] 步骤 N 完成`，有失败或中途退出是 `[FAIL] 步骤 N 结束，未全部成功`。

## 十二、断点续传

| 步骤 | 再跑时 |
|------|--------|
| 仓库 1 | 清空并重写 `repos.txt` |
| 仓库 2 | Group 已存在则跳过；个人 namespace 始终跳过。不修改已有 Group 的可见性 |
| 仓库 3 | 同路径项目已存在则跳过。不修改已有项目的可见性 |
| 仓库 4 | 本地 `{namespace}/{project}.git/` 已存在则跳过。失败会删掉残缺目录 |
| 仓库 5 | 不跳过已成功项。空仓库跳过。失败记在本次 `fail.log` |
| 仓库 7 | 已是目标可见性则跳过 |
| 用户 2 | 用户名或邮箱已存在则只记映射 |
| 用户 3 | 成员已在且权限够则跳过，否则尝试提升 |
| 用户 4 | 新实例上已是 blocked 则跳过 |

## 十三、目录与日志

```text
.
├── gitlab-migrate.sh              # 仓库步骤 1–6，另有可选的 7
├── gitlab-migrate-users.sh        # 用户步骤 1–4
├── scripts/
│   ├── config.example.sh
│   ├── config.sh                  # 本地配置，不提交
│   ├── step-01 … step-07
│   └── user-step-01 … user-step-04
└── gitlab-migration/              # 运行时目录，自动创建
    ├── repos.txt
    ├── groups_created.txt
    ├── projects_created.txt
    ├── projects_skipped_user.txt
    ├── users.txt                  # old_id|username|email|name|state
    ├── users_mapped.txt           # old_id|new_id|username|email
    ├── users_created.txt
    ├── users_to_block.txt         # 用户步骤 4 读取
    ├── members_fail.log
    ├── success.log                # 本次 push
    ├── fail.log
    ├── history/
    └── {namespace}/{project}.git/
```

日志前缀：`[INFO]` 流程，`[CREATED]` 新建，`[SKIP]` 跳过，`[CLONE]` / `[PUSH]` git 操作，`[OK]` / `[FAIL]` 步骤 5 的结果，`[BLOCKED]` 用户步骤 4 锁定成功，`[ERROR]` 错误。

本工具不提供远程删除。新版 GitLab 的删除多数是延迟删除，API 删掉后仍要等保留期。误建的 Group / Project 在 Web 或 Admin 里删。本地 mirror 直接删 `gitlab-migration/` 下对应目录。

## 十四、常见问题

### 个人项目在步骤 3 被跳过

看 `projects_skipped_user.txt`。

1. 新实例上还没有这个用户：这是路线二的顺序问题。先跑用户步骤 2，再重跑仓库步骤 3。
2. 该用户在旧实例是 `blocked`，而 `INCLUDE_BLOCKED_USERS` 仍是 `false`：改成 `personal` 后重跑用户步骤 1、2，再重跑仓库步骤 3。仓库步骤 3、4、5 完成后再跑用户步骤 4。

### 创建用户报 username 已被占用，用户列表里却没有

用户名和 Group 的顶级路径共用命名空间。以前若把个人 namespace 建成了 Group，就无法再创建同名用户。在 Admin 里删除那个 Group（等延迟删除结束），确认仓库步骤 2 会跳过 `user` namespace，然后重试。有个人项目的用户不能改用别的用户名。

### API 返回 `You are being redirected`

常见原因是 API 版本和实例不一致，或项目路径里的 `/` 没有编码成 `%2F`。路径里的 `.` 也要编成 `%2E`，否则 Rails 会把最后一段的 `.xxx` 当成响应格式。脚本已处理这两种编码。

### 旧版 v3 拉到的成员是空的

`/projects/:id/members` 只有直接成员，Group 继承的成员在 `/groups/:id/members`。个人项目的成员列表经常是空的，权限在 owner 上，脚本会收集 owner。v3 的 namespace 没有 `kind`，步骤 1 用 `owner_id` 判断是不是个人项目。

### clone / push 仍在问密码

HTTPS 下检查 `OLD_GIT_USER` / `OLD_GIT_PASSWORD`，或确认 `OLD_TOKEN` 是真正的 PAT 而不是旧版 `private_token`。SSH 下这不是密码问题，先看是不是 `Host key verification failed`。

### 提示没有 `scripts/config.sh`

```bash
cp scripts/config.example.sh scripts/config.sh
```

---

## 十五、配套文档

仓库内还附带 GitLab 新实例部署相关文档，方便「新装 + 迁移」一条龙：

- [GitLab 安装指南（RPM 系）](https://github.com/hanqunfeng/gitlab-migrate/blob/main/docs/gitlab-install-rpm.md)
- [GitLab 安装指南（DEB 系）](https://github.com/hanqunfeng/gitlab-migrate/blob/main/docs/gitlab-install-deb.md)
- [HTTPS 证书配置](https://github.com/hanqunfeng/gitlab-migrate/blob/main/docs/gitlab-https-cert.md)
- [邮件功能配置](https://github.com/hanqunfeng/gitlab-migrate/blob/main/docs/gitlab-email-config.md)

---

## 十六、总结

`gitlab-migrate` 面向 **GitLab 跨多个大版本迁移** 这一特定场景，用 Shell 脚本把「拉列表 → 建资源 → mirror 迁移 → 同步权限」串成可重复执行、可断点续跑的流水线，同时对齐旧实例的项目可见性，避免迁移后项目全变 `private`。相比手工逐个 `git clone --mirror` + `git push --mirror`，以及自己处理 v3 API、Group/个人项目差异，这套工具能显著降低出错率和人力成本。

如果你正面临旧 GitLab 无法升级、又需要把代码迁到现代实例的困境，欢迎试用。

- **GitHub**：https://github.com/hanqunfeng/gitlab-migrate
- **协议**：MIT
- 欢迎 Star、提 Issue、PR

