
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

## 三、工具能做什么？

### 3.1 仓库迁移（6 步 + 可选第 7 步）

```
步骤 1          步骤 2              步骤 3              步骤 4          步骤 5          步骤 6
拉取项目列表 → 创建 Group      → 创建 Project     → Mirror Clone → Push 到新实例 → 输出汇总
   API         (仅 group)          (group/user)        git            git
                                                    步骤 7（可选）
                                                    回填可见性
```

| 步骤 | 说明 |
|------|:------|
| 1 | 分页调用 API，生成 `repos.txt`（含 namespace 类型与可见性） |
| 2 | 仅为 Group 命名空间创建 Group；个人 namespace 自动跳过，创建时对齐旧实例可见性 |
| 3 | Group 项目建在 Group 下；个人项目建在用户命名空间下，创建时对齐旧实例可见性 |
| 4 | 从旧 GitLab `git clone --mirror` 到本地 |
| 5 | 并行 `git push --mirror` 到新 GitLab |
| 6 | 统计成功/失败数量 |
| 7 | 可选：把已创建 Group/Project 的可见性回填为旧实例的值（`all` 不包含此步） |

> 新版 GitLab 默认把项目建成 `private`。步骤 1 会采集旧实例的 `visibility`，步骤 2/3 创建时直接对齐；若资源早已创建过，可用步骤 7 统一回填。

### 3.2 用户迁移（3 步 + 可选第 4 步，独立入口）

```
用户步骤 1           用户步骤 2              用户步骤 3                  用户步骤 4（可选）
收集项目访问用户  →  在新实例创建本地用户  →  同步 Group/Project 成员  →  恢复 blocked 状态
```

用户迁移与仓库迁移 **解耦**，可按需执行，不影响仓库步骤编号。

其中**第 4 步用于处理离职账号**：有些用户虽然已被 block，名下却还有个人项目。直接跳过会导致这些项目无法创建，因此工具支持在 `scripts/config.sh` 设置 `INCLUDE_BLOCKED_USERS`：

| 取值 | 行为 |
|:-----|:-----|
| `false`（默认） | 跳过所有 blocked 用户 |
| `personal`（推荐） | 只收集在 `repos.txt` 中拥有个人项目的 blocked 用户，避免为无关的离职账号建号、发邮件 |
| `true` | 收集全部 blocked 用户 |

选定范围后，流程是：

1. 用户步骤 1 按范围收集 `blocked` 用户（保留原 `state`）；
2. 用户步骤 2 正常创建账号（GitLab 新建用户默认 active），并记录到 `users_to_block.txt`；
3. 仓库步骤 3/4/5 以 active 状态完成项目创建与推送；
4. 最后执行用户步骤 4，把这些账号重新 block 回去。

> 顺序很重要：**先迁移项目，后恢复 blocked**。blocked 用户的 namespace 下可能无法创建项目或推送代码。

### 3.3 迁移范围

**包含**：
- Git 仓库数据（分支、标签、完整提交历史）
- 用户账号与 Group / Project 成员权限（含 blocked 账号状态的可选恢复）
- Group / Project 的可见性（private / internal / public）

**不包含**：
- Issue、Merge Request、Wiki
- CI/CD 流水线历史、Package Registry 等元数据

---

## 四、技术亮点

### 4.1 旧版 API v3 适配

GitLab API 版本演进：

| 版本 | API v3 状态 |
|------|:------------|
| 8.x | v3 为默认 API |
| 9.0 | 引入 v4，v3 仍可用 |
| 9.5 | v3 停止支持 |
| **11.0** | **v3 完全移除** |

本工具内置 **v3 → v4** 双 API 适配，支持以下两种迁移组合：

| 场景 | `OLD_GITLAB_API_VERSION` | `NEW_GITLAB_API_VERSION` |
|:------|--------------------------|--------------------------|
| 旧版 → 新版（常见） | `v3` | `v4` |
| 现代实例互迁 | `v4` | `v4` |

### 4.2 Group 与个人项目自动区分

GitLab 中 **username 与 Group 顶级 path 不能重名**。个人项目（如 `hanqunfeng/wifitest`）的 namespace 是用户，不应为其创建 Group。

工具在步骤 1 拉取项目列表时，会识别 `namespace_kind`，并顺带采集旧实例的项目可见性。`repos.txt` 每行 5 列：

```
group|android|tool|https://gitlab.example.com/android/tool.git|public
user|hanqunfeng|wifitest|https://gitlab.example.com/hanqunfeng/wifitest.git|internal
```

| 列 | 字段 | 说明 |
|:----|:------|:------|
| 1 | `namespace_kind` | `group`（Group 下项目）或 `user`（个人项目） |
| 2 | `namespace` | Group 路径或用户名 |
| 3 | `project` | 项目名（不含 namespace） |
| 4 | `http_url_to_repo` | HTTP 克隆地址 |
| 5 | `visibility` | `private` / `internal` / `public`；v3 的 `visibility_level` 会自动映射 |

步骤 2 只为 `group` 类型创建 Group；`user` 类型自动跳过，在步骤 3 挂到对应用户命名空间下。创建时（步骤 2/3）会按第 5 列对齐旧实例可见性，避免新实例默认 `private` 把原本公开的项目锁死。

### 4.3 断点续传

各步骤支持重复执行，已完成的资源自动跳过：

| 步骤 | 跳过条件 |
|------|:----------|
| 2 | Group 已存在（已存在资源的可见性不会被本步骤修改） |
| 3 | Project 已存在（按 `namespace/project` 路径判断） |
| 4 | 本地 `{namespace}/{project}.git/` 目录已存在 |
| 5 | 无自动跳过已成功项；空仓库（无分支/标签）直接跳过。失败项记录在 `fail.log` |
| 7 | 已是目标可见性则跳过；找不到资源则告警并继续（幂等） |
| 用户 2 | 用户已存在（按 username / email 匹配） |
| 用户 3 | 成员已存在且权限足够则跳过，否则尝试提升 |
| 用户 4 | 新实例上已是 `blocked` 则跳过（幂等） |

中途失败可单独重试，无需从头来过。

### 4.4 并行推送与耗时预期

步骤 4 是串行 `git clone --mirror`，步骤 5 支持配置 `CONCURRENCY`（默认 6）并行 mirror push。仓库数量多或单仓体积大时，这两步仍可能跑数小时；建议用 `nohup` 后台执行（见下文「5.6」）。

### 4.5 离职账号与个人项目的正确处理

真实迁移中经常遇到：某个用户早已被 block，但名下还有个人项目。直接跳过该用户，会造成这些项目无法创建；直接创建账号并保持可用，又违背安全要求。工具的处理方式是「先迁移、后恢复」：

| 阶段 | 行为 |
|------|------|
| 用户步骤 1 | 按 `INCLUDE_BLOCKED_USERS` 收集 `blocked` / `ldap_blocked` 用户，`users.txt` 保留原 `state` |
| 用户步骤 2 | 正常创建（新建用户默认 active），写入 `users_to_block.txt` |
| 仓库步骤 3/4/5 | 账号处于 active，个人项目正常创建、推送 |
| 用户步骤 4 | 按 `users_to_block.txt` 重新 block；已是 blocked 则跳过（幂等） |

### 4.6 三个容易踩的坑

- **username 必须与旧个人 namespace 一致**：仓库步骤 3 是用 `repos.txt` 里的旧 username 去解析个人 namespace 的。若脚本因为顶级路径冲突自动把 `zhangwen` 改成 `zhangwen-user`，其个人项目就会被永久跳过。因此对拥有个人项目的用户，工具不会降级用户名，而是直接报错并要求先释放路径。
- **含点号的项目路径**：Rails 会把路径末段的 `.xxx` 当成响应格式，`ns/foo_1.1_bar` 会被解析成 `id=ns/foo_1` + `format=1_bar`，请求直接 302 到登录页。工具统一把 `.` 编码为 `%2E` 来规避。
- **旧版 v3 会忽略 `?username=` 过滤**：`GET /users?username=xxx` 实际返回全量第一页，按用户名查 id 会落空。脚本按「username 过滤 → search → 分页扫描本地精确匹配」三级兜底，避免迁移个人项目 owner 时静默失败。

### 4.7 可见性对齐（避免新实例全变 private）

新版 GitLab 默认把新建项目设为 `private`，而旧实例上可能混有 `public` / `internal` 项目。工具的处理方式是：

- 步骤 1 采集旧实例每个项目的 `visibility`，写入 `repos.txt` 第 5 列；
- 步骤 2/3 创建资源时直接带上 `visibility`，一次到位；
- 对「迁移前已建过」的资源，用可选的步骤 7 批量回填（`./gitlab-migrate.sh 7`）。

步骤 7 的执行顺序是「**先放宽 Group → 再改项目 → 最后收紧 Group**」，避免父 Group 先变私有导致项目无法放宽。若新实例在 Admin 中禁用了 `public` / `internal`，API 会返回 400/403，脚本只告警不中断。

---

## 五、快速上手

### 5.1 环境要求

- bash 4+
- `curl`、`jq`、`git`

### 5.2 安装与配置

```bash
# 克隆仓库
git clone https://github.com/hanqunfeng/gitlab-migrate.git
cd gitlab-migrate

# 创建本地配置
cp scripts/config.example.sh scripts/config.sh
```

编辑 `scripts/config.sh`，填入源/目标 GitLab 地址与 Token：

| 变量 | 说明 |
|------|:------|
| `OLD_GITLAB` | 源 GitLab 地址 |
| `NEW_GITLAB` | 目标 GitLab 地址 |
| `OLD_TOKEN` | 源实例 PAT（`read_repository` 或 `api`） |
| `NEW_TOKEN` | 目标实例 PAT（`api` + `write_repository`） |
| `CONCURRENCY` | 并行 push 数量，默认 `6` |
| `GIT_PROTOCOL` | 步骤 4/5 的 git 传输：`https`（默认）或 `ssh`。`ssh` 时脚本把 HTTPS 地址换成 `git@主机:路径.git`，API 仍用 Token |
| `GIT_RETRY_TIMES` | 步骤 4/5 网络中断后的重试次数，默认 `3`；设为 `0` 关闭。远端 `Out of memory` 不重试 |
| `GIT_RETRY_INTERVAL` | 上述重试的间隔秒数，默认 `15` |
| `MIGRATE_VISIBILITY` | 是否对齐旧实例可见性，默认 `true`；设为 `false` 则沿用目标实例默认值 |
| `OLD_GITLAB_API_VERSION` | 源实例 API 版本，默认 `v3`（旧版）或 `v4`（现代） |
| `NEW_GITLAB_API_VERSION` | 目标实例 API 版本，**固定 `v4`** |
| `OLD_GIT_USER` / `OLD_GIT_PASSWORD` | 旧实例 git HTTP 认证（见下节说明，可选） |
| `INCLUDE_BLOCKED_USERS` | blocked 用户收集范围：`false`（默认）/ `personal`（仅拥有个人项目的，推荐）/ `true`（全部） |

```bash
# 添加执行权限
chmod +x gitlab-migrate.sh gitlab-migrate-users.sh scripts/*.sh
```

> **API 与 git 是两套凭据**：`OLD_TOKEN` / `NEW_TOKEN` 只用于 API。旧版 GitLab 的 `private_token` 不能用于 git clone，git 认证只认「账号密码 / OAuth token / 真正的 PAT（≥8.11）」。旧实例推荐直接指定登录账号密码：
>
> ```bash
> OLD_GIT_USER="hanqunfeng"
> OLD_GIT_PASSWORD="your-login-password"
> ```
>
> 留空时脚本会检测 `OLD_TOKEN` 是否为 `private_token`：交互运行时提示输入密码（不落盘），非交互环境则要求提供 `OLD_GIT_PASSWORD`。HTTPS 与 SSH 的差异见「5.7」。

### 5.3 仅迁移 Group 项目

```bash
./gitlab-migrate.sh 1    # 拉取项目列表
./gitlab-migrate.sh 2    # 创建 Group
./gitlab-migrate.sh 3    # 创建 Project
./gitlab-migrate.sh 4    # Mirror clone（仓库多时较耗时，建议 nohup，见 5.6）
./gitlab-migrate.sh 5    # Push（同上）
./gitlab-migrate.sh 6    # 查看汇总
```

### 5.4 含个人项目的完整流程

个人项目要求目标实例上 **已存在对应用户**，推荐顺序：

```bash
./gitlab-migrate.sh 1              # 拉列表
./gitlab-migrate.sh 2              # 建 Group（跳过个人 namespace）

./gitlab-migrate-users.sh 1        # 收集用户
./gitlab-migrate-users.sh 2        # 创建用户（须在步骤 3 之前）

./gitlab-migrate.sh 3              # 建 Project
./gitlab-migrate.sh 4 5 6          # clone / push / 汇总（仓库多时建议 nohup，见 5.6）

./gitlab-migrate-users.sh 3        # 同步成员关系
./gitlab-migrate-users.sh 4        # 可选：把旧实例 blocked 的账号重新 block
```

若个人项目 owner 在旧实例已是 `blocked`，先在 `scripts/config.sh` 设置 `INCLUDE_BLOCKED_USERS="personal"`，再按上面的顺序执行；用户步骤 4 放最后，确保项目创建与推送时账号仍是 active。

### 5.5 可见性回填（可选）

若资源是在旧版脚本（未采集可见性）中创建、在新实例上全是 `private`，先重跑步骤 1 生成含 `visibility` 的 `repos.txt`，再执行步骤 7：

```bash
./gitlab-migrate.sh 1            # 重新采集旧实例 visibility
./gitlab-migrate.sh 7            # 交互确认后按旧实例可见性回填
FORCE=true ./gitlab-migrate.sh 7 # 跳过确认（脚本化场景）
```

> 步骤 7 只改可见性，不创建/删除资源；`all` 不包含步骤 7，需要显式执行。

### 5.6 步骤 4/5 耗时与后台运行

步骤 4、5 要完整搬运仓库数据：仓库一多、体积一大，耗时往往很长，不适合一直挂着 SSH 交互会话。建议用 `nohup` 后台跑，并提前在 `scripts/config.sh` 写好 git 凭据（尤其是 `OLD_GIT_PASSWORD`）——`nohup` 下无法交互输入密码。

```bash
# 分别后台跑步骤 4、5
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

这是本机 git 的全局设置，只影响之后的 HTTPS clone/push。两种方式的差异见「5.7」。

步骤 4 已存在的本地裸仓库会自动跳过，可安全续跑。步骤 5 不会跳过已成功项；每次开始前把已有的 `success.log` / `fail.log` 移到 `history/`，再从空文件记录这一次。步骤 6 只统计当前这两个文件。

### 5.7 HTTPS 与 SSH

`GIT_PROTOCOL` 默认 `https`。`repos.txt` 和实例地址保持 HTTPS；设为 `ssh` 时，步骤 4/5 把地址换成 `git@主机:路径.git`。API 两种方式都仍然使用 Token。

两边网络都正常时，峰值带宽差不多。大仓库走 HTTPS 时，pack 要经过 Git smart HTTP 和 TLS，中途容易被断开，看起来就像变慢或失败。SSH 在一条通道里直接传 pack，不经过这层 HTTP，大仓库通常更稳，也不用配置 `http.postBuffer`。

**两种方式都要注意：**

- 仓库多或体积大时耗时长，用上一节的 `nohup` 后台跑。
- 步骤 4 已存在的本地裸仓库会跳过。中途从 HTTPS 改成 SSH（或反过来）再跑，已完成的不会重克隆；失败时删掉的残缺目录会按当前协议重新 clone。
- 步骤 5 不会跳过已成功项。换协议后会把所有本地裸仓库再 push 一次；远端没有被人改过时，只是再对齐 refs。
- 步骤 5 并发过高时，新实例可能拒绝连接或返回 502/503，把 `CONCURRENCY` 调低。
- 网络中断（`curl 56`、连接重置、超时，以及**没有**伴随 `Out of memory` 的 `early EOF`）会自动重试，默认再试 3 次、间隔 15 秒，用 `GIT_RETRY_TIMES` / `GIT_RETRY_INTERVAL` 调整。
- 日志里出现 `Out of memory` 或 `malloc failed` 时不重试。这是对应 GitLab 打包时内存不足；后面的 `early EOF`、`possible repository corruption` 是连带报错。到那台机器上用 git 用户设置 `pack.windowMemory 100m`、`pack.threads 1`，或给机器加 swap，然后再重跑。

**HTTPS 额外注意：**

- git 认证是账号密码、OAuth token 或真正的 PAT（GitLab ≥ 8.11）。旧版 `private_token` 只能调 API。`nohup` 下无法输入密码，须事先写好 `OLD_GIT_PASSWORD`。
- 大仓库中断时，日志常见 `RPC failed; curl 56`、`unexpected eof while reading`、`the remote end hung up unexpectedly`。先执行 `git config --global http.postBuffer 524288000`（500MB）。这项配置只影响 HTTPS。

**SSH 额外注意：**

- 跑迁移的机器要能连上旧、新实例的 SSH 端口（默认 22）。端口不同时，在 `~/.ssh/config` 里指定 `Port`。
- 旧实例建议用 RSA。公钥加到两边有读/写权限的账号，并先确认能登录：

```bash
ssh-keygen -t rsa -b 4096 -C "gitlab-migrate"
cat ~/.ssh/id_rsa.pub
ssh -T git@旧GitLab主机
ssh -T git@新GitLab主机
```

账号公钥和主机指纹是两回事。`id_rsa.pub` 贴到旧、新 GitLab 的 SSH Keys，只表示这个账号被允许登录。每台 GitLab 还有自己的主机密钥，本机第一次连接时才会把指纹写入 `~/.ssh/known_hosts`。

步骤 4/5 使用 `BatchMode=yes`。指纹不在 `known_hosts` 里时，SSH 不会询问 yes/no，直接报 `Host key verification failed`。旧实例能 clone、新实例一 push 就失败，通常是因为这台机器以前 SSH 登录过旧主机，旧指纹已经在 `known_hosts` 里，新主机名还没有。两边贴同一把账号公钥不能代替 `ssh -T`。

两边的 `ssh -T` 都要在跑迁移的这台机器上执行，看到询问时输入 `yes`，出现欢迎语后再开始步骤 4/5。若提示 `REMOTE HOST IDENTIFICATION HAS CHANGED`，说明该主机重装过，先删掉 `known_hosts` 里对应的旧行，再执行一次 `ssh -T`。

- 密钥口令留空，或先 `ssh-add`，否则后台任务会停在输入口令。
- 确认能登录后，在 `config.sh` 设置 `GIT_PROTOCOL="ssh"`。
- 并发过高时，新实例的 sshd 可能直接拒绝新连接，同样把 `CONCURRENCY` 调低。

---

## 六、配套文档

仓库内还附带 GitLab 新实例部署相关文档，方便「新装 + 迁移」一条龙：

- [GitLab 安装指南（RPM 系）](https://github.com/hanqunfeng/gitlab-migrate/blob/main/docs/gitlab-install-rpm.md)
- [GitLab 安装指南（DEB 系）](https://github.com/hanqunfeng/gitlab-migrate/blob/main/docs/gitlab-install-deb.md)
- [HTTPS 证书配置](https://github.com/hanqunfeng/gitlab-migrate/blob/main/docs/gitlab-https-cert.md)
- [邮件功能配置](https://github.com/hanqunfeng/gitlab-migrate/blob/main/docs/gitlab-email-config.md)

---

## 七、总结

`gitlab-migrate` 面向 **GitLab 跨多个大版本迁移** 这一特定场景，用 Shell 脚本把「拉列表 → 建资源 → mirror 迁移 → 同步权限」串成可重复执行、可断点续跑的流水线，同时对齐旧实例的项目可见性，避免迁移后项目全变 `private`。相比手工逐个 `git clone --mirror` + `git push --mirror`，以及自己处理 v3 API、Group/个人项目差异，这套工具能显著降低出错率和人力成本。

如果你正面临旧 GitLab 无法升级、又需要把代码迁到现代实例的困境，欢迎试用。

- **GitHub**：https://github.com/hanqunfeng/gitlab-migrate
- **协议**：MIT
- 欢迎 Star、提 Issue、PR

---

**标签**：`GitLab` `DevOps` `代码迁移` `Shell` `开源工具` `API v3` `镜像仓库`
