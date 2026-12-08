# fnpostgresql — 飞牛 fnOS 原生 PostgreSQL 18 应用

在飞牛 fnOS 上以**原生进程**（非 Docker）方式运行 PostgreSQL 18 的完整应用包工程。

- 应用包名：`asia.xiaoxaio.postgresql`
- 应用版本：`18.7.0-1`（fnOS 要求 `x.y.z[-r]` 格式，对应 PostgreSQL 的 `18.7.0`）
- 数据库引擎：PostgreSQL `18.7`（由 `scripts/fetch-postgresql.ps1 -Version` 决定）
- 目标系统：fnOS `1.2.1200` 及以上（本工程按 `1.2.1202` 验证口径编写）
- 运行方式：Native（`cmd/` 生命周期脚本 + `target/` 内二进制）

---

## 1. 先看结论

飞牛 fnOS 官方**没有**提供 PostgreSQL 运行时，也没有 PostgreSQL 中间件：

- 「运行时环境」只提供 Python / Node.js / Java；
- 「中间件服务」只有 Redis / MinIO / RabbitMQ。

因此本应用采用官方 `examples/native` 的模式：**把 PostgreSQL 二进制打包进应用的 `app/` 目录**，由 `cmd/main` 以包用户身份直接启动 `postgres`，数据目录放在应用数据卷 `var/` 中。

应用**不是** Docker 容器，不依赖 `docker-project` 资源，也不需要 `install_dep_apps`。

### 二进制来源

PostgreSQL 官方不发布 Linux 通用二进制（EDB 公开下载页仅剩 9.x 时代的旧版），本工程选用
[theseus-rs/postgresql-binaries](https://github.com/theseus-rs/postgresql-binaries) 的 **gnu 变体**：

- 在公开 CI（GitHub Actions）中自 PostgreSQL **官方源码**构建，附 SBOM 与 provenance 证明；
- gnu 变体自带全部运行库（ICU、OpenSSL、libxml2、readline、zstd、lz4、libpq 等，经
  `$ORIGIN/../lib` RUNPATH 自包含），目标系统只需具备 glibc（fnOS 为 Debian 12 基底，满足）；
- **包含完整客户端工具**：psql、pg_dump、pg_dumpall、pg_basebackup、pg_upgrade、pg_isready 等；
- 归档以 tar.xz 分发（约 25 MB，解压后约 130 MB），fpk 总体积约 26 MB。

如需完全自行构建，可用 `-Tarball` 参数换入自备的归档（目录结构需含顶层 `bin/postgres`、`bin/psql`）。

---

## 2. 依据的官方文档条款

| 设计点 | 依据 |
| --- | --- |
| 应用目录、生命周期脚本、退出码 0/1/3 | [应用框架](https://developer.fnnas.com/docs/core-concepts/framework) |
| `manifest` 字段、`platform`、`service_port`、`ctl_stop` | [Manifest](https://developer.fnnas.com/docs/core-concepts/manifest) |
| `TRIM_APPDEST` / `TRIM_PKGETC` / `TRIM_PKGVAR` / `TRIM_TEMP_LOGFILE` | [环境变量](https://developer.fnnas.com/docs/core-concepts/environment-variables) |
| 包用户运行、禁止长期 root | [应用权限](https://developer.fnnas.com/docs/core-concepts/privilege)、[FAQ](https://developer.fnnas.com/docs/faq) |
| `data-share`、`usr-local-linker` | [应用资源](https://developer.fnnas.com/docs/core-concepts/resource) |
| 安装/配置/卸载向导收集参数 | [用户向导](https://developer.fnnas.com/docs/core-concepts/wizard) |
| 64/256 包图标规格 | [图标](https://developer.fnnas.com/docs/core-concepts/icon) |
| `fnpack create/build --nosign`、打包检查表 | [fnpack](https://developer.fnnas.com/docs/cli/fnpack) |
| `appcenter-cli install-fpk` | [appcenter-cli](https://developer.fnnas.com/docs/cli/appcentercli) |
| Native 应用完整示例 | [Native 应用案例](https://developer.fnnas.com/docs/examples/native) |

---

## 3. 运行架构

安装后由 fnOS 生成的标准目录（见「应用框架」）：

```
/var/apps/asia.xiaoxaio.postgresql
├── cmd/                     # 生命周期脚本（本工程 fnpostgresql/cmd）
├── config/privilege         # run-as=package
├── config/resource          # data-share + usr-local-linker
├── manifest
├── target -> /vol{n}/@appcenter/fnpostgresql   # 本工程 app/ 的内容
│   ├── pgsql/               # 安装时从 postgresql.tar.xz 解压的完整二进制（bin/lib/share/COPYRIGHT）
│   ├── postgresql.tar.xz    # theseus-rs 构建包 xz 重压缩（约 25MB），安装/升级时解压
│   ├── bin/                 # fnpsql / fnpg_dump / fnpg_ctl 包装脚本
│   └── scripts/common.sh    # 脚本公共库
├── etc   -> /vol{n}/@appconf/fnpostgresql   # 托管配置留档（postgresql.conf / pg_hba.conf）
├── var   -> /vol{n}/@appdata/fnpostgresql   # data/ run/ log/ files/
├── tmp   -> /vol{n}/@apptemp/fnpostgresql
├── home  -> /vol{n}/@apphome/fnpostgresql
└── shares/                                  # 声明的共享目录 fnpostgresql/backup
```

关键约定：

- **数据目录**：`$TRIM_PKGVAR/data`（即 PGDATA），`chmod 700`，卸载时默认保留。
- **socket**：`$TRIM_PKGVAR/run/.s.PGSQL.<端口>`；pid 为 PGDATA 内的 `postmaster.pid`。
- **日志**：`$TRIM_PKGVAR/log/postgresql.log`（postgres 自身日志，经 `pg_ctl -l` 收集）、`app.log`（生命周期脚本日志）。
- **托管配置**：`postgresql.conf` 与 `pg_hba.conf` 由应用整份生成（先写 etc 留档再复制进 PGDATA），
  配置变更时重写。用户手工追加的自定义参数请在「应用设置」外自行维护，重写会覆盖同名项。

---

## 4. 权限与安全模型

`config/privilege`：

```json
{ "defaults": { "run-as": "package" }, "username": "fnpostgres", "groupname": "fnpostgres" }
```

- `postgres` 以专用包用户运行，**不以 root 运行**——initdb/postgres 自身也拒绝 root，
  这同样是上架硬性要求（FAQ：长期以 root 运行的服务不能上架）。
- 若框架以 root 执行生命周期脚本，`common.sh` 的 `run_as_app` 会自动 `runuser -u "$TRIM_USERNAME"` 降权；
  同时仅在这种情况才 `chown` 数据目录，包用户执行时不会误报权限错误。
- 数据库账号体系独立于 NAS 账号：postgres 密码在安装向导中设置，**不落盘**
  （启停通过 postmaster.pid + SIGTERM，不需要数据库凭据）。
- 认证一律 **SCRAM-SHA-256**（initdb `-A scram-sha-256` + `password_encryption`），无 trust、无 `.pgpass`。
- `listen_addresses` 由账号来源推导：两个账号都是 `localhost` 时监听 `127.0.0.1`，
  任一来源不是 `localhost` 时监听 `*`（同时覆盖 IPv4 与 IPv6；`0.0.0.0` 只覆盖 IPv4，不能用它）。
- 应用不使用用户文件授权，因此 `disable_authorization_path=true`。

### 访问来源与 pg_hba.conf

PostgreSQL 的角色不绑定来源地址（区别于 MySQL 的 `user@host`），来源控制全部落在 `pg_hba.conf`：

| 向导选项 | 生成的 host 规则 | 含义 |
| --- | --- | --- |
| `localhost` | `127.0.0.1/32` + `::1/128` | 仅本机（含本机 TCP） |
| `ipv4` | `0.0.0.0/0` | 任意 IPv4 地址 |
| `ipv6` | `::/0` | 任意 IPv6 地址（通常是公网可路由） |
| `all` | `0.0.0.0/0` + `::/0` | 对全网开放 |

- 业务账号规则**只作用于它自己的数据库**（`host "<db>" "<user>" ...`），不会拿到其他库；
  超级用户的规则独立控制（默认仅本机），角色名按 `var/.superuser` 记录的实际超级用户生成。
- 规则按顺序首条命中生效，最后兜底 `local all all scram-sha-256`——本机 socket 连接同样需要密码。
- 业务账号一经创建会记录在 `var/.biz-account`；之后在「应用设置」里把库名/账号留空
  （表示不改动）时，规则按记录保留，不会被误删。

### 应用设置里能改什么

安装后可在「应用设置」中调整：服务端口、shared_buffers、最大连接数、
postgres 新密码（留空不改）、postgres 来源、是否创建/同步业务库与账号、库名/账号/密码（留空不改）、业务账号来源。

保存后 `config_callback` 会：停库 → 按需用**仅本机 socket、免密认证的临时实例**同步账号
（此时会探测/记录真实超级用户名）→ 重写 `postgresql.conf` 与 `pg_hba.conf` → 启动。账号类改动**不需要旧密码**；库名/账号/密码三者齐全才会动业务账号，全留空则完全不碰。

业务库相关的 5 个字段带 `showWhen` 条件显示（`wizard_create_db` 为 true 时显示）。
注意：**`showWhen` 不在公开文档的字段清单里**，fnpack 会原样接受不报错，但系统界面是否按它隐藏
字段尚未验证——若不生效，字段照常显示，功能不受影响。

向导里的「现在创建数据库与业务账号」开关可以关闭：关闭时只初始化 postgres，业务库与账号稍后手工创建。
卸载保留数据后重装，会按本次向导**重新同步账号**，并把 postgres 密码重置为本次填写的值（数据不受影响）。

> 注意：PostgreSQL 端口一旦开放到局域网，其安全性完全由数据库账号密码决定。请勿使用弱密码，
> 也不要在路由器上把 5432 直接映射到公网。

---

## 5. 初始化与账号同步细节

- **initdb**：`-E UTF8 -U <超级用户名>`（向导可自定义超级用户名，默认 `postgres`，记录到
  `var/.superuser`；后续密码重置、hba 规则、账号同步都按它工作），locale 依次尝试
  `C.UTF-8 → C → en_US.utf8 → zh_CN.utf8`（记录到 `var/.initdb-locale`，建库保持同一排序规则），
  密码经 `--pwfile` 传入（临时文件，即用即删）。超级用户名仅安装时设定，装好后不可更改。
- **业务账号同步**：在临时实例（`listen_addresses=''`、socket-only、独立 trust hba_file、端口 5433）上
  执行 SQL：角色用 `format('%I', ...)` + `\gexec` 做存在性判断，数据库不存在时按记录的 locale 创建
  （`ENCODING 'UTF8' TEMPLATE template0`），已存在则 `ALTER DATABASE ... OWNER TO`。SQL 文件
  `umask 077` 且即用即删，密码不出现在进程参数与日志中。
- **版本记录**：`var/.pg-version`（如 18.7）与 `var/.pg-major`（如 18）。

---

## 6. 升级与降级

- **小版本升级（18.6 → 18.7）**：直接替换二进制，`upgrade_callback` 校验大版本一致后启动。
- **大版本升级（17 → 18 等"上一大版本 → 当前版本"）**：**自动 pg_upgrade 迁移**，流程为：
  1. `upgrade_init`（替换文件前）停库并把旧版二进制留底到 `var/old-pgsql`，配置备份到 `var/conf.preserved`
  2. `upgrade_callback` 检测到大版本跳跃后：磁盘预检（剩余空间 ≥ 数据体积 ×1.1）→ 按旧集群 locale initdb 新集群 →
     `pg_upgrade --check` 预检 → 正式迁移（复制模式，新旧数据并存）→ 恢复托管配置 → 启动 → `vacuumdb --all --analyze-in-vacuum`
  3. **任一步失败自动完整回滚**（旧数据 + 旧二进制归位并恢复旧版本服务），错误详情在 `var/log/pg_upgrade.log`
  4. 升级成功后旧数据暂存 `var/data.old`，确认业务正常后可手动删除；`var/old-pgsql` 自动清理
- **更老的版本（跨多个大版本）与降级**：拒绝执行，提示手动 pg_dump 迁移（降级因数据文件格式原因物理不可能）

## 7. 构建与打包（Windows 开发机）

```powershell
# 1. 下载 PostgreSQL 二进制并放入 fnpostgresql/app/postgresql.tar.xz（同时更新 manifest 版本/架构）
powershell -ExecutionPolicy Bypass -File scripts/fetch-postgresql.ps1 -Version 18.7.0 -Arch x86

# 2. 生成图标（已提交，可跳过；改了 manifest 版本号后建议重跑以更新角标）
powershell -ExecutionPolicy Bypass -File scripts/make-icons.ps1

# 3. 规范化行尾并打包（默认 --nosign 本地调试包）
powershell -ExecutionPolicy Bypass -File scripts/build.ps1

# 正式上架改用签名：先按官方文档申请证书并 fnpack cert import，再
powershell -ExecutionPolicy Bypass -File scripts/build.ps1 -Signed
```

与 MySQL 工程相同的两个 Windows 坑已处理：文本文件 CRLF/BOM 由 `build.ps1` 统一转 LF；
NTFS 不保存权限位，由 `fix-fpk-modes.py`（未签名包）/ `patch-signed-modes.py`（签名包）补齐
`cmd/*` 与 `pgsql/bin/*` 的可执行位，前者同步 manifest 的 app.tgz MD5，后者只改 tar 头部 mode
字段，不破坏签名。

---

## 8. 命令行使用

安装后 `usr-local-linker` 会把包装脚本链接到 `/usr/local/bin/`：

```bash
# psql（已预置 socket 目录与端口，需输入密码）
fnpsql -U postgres
fnpsql -U app -d appdb

# 备份到共享目录（文件管理器可见）
fnpg_dump -U app -d appdb -F c -f /var/apps/asia.xiaoxaio.postgresql/share/backup/appdb.sql

# pg_ctl（已预置 -D 数据目录）
fnpg_ctl status
```

> socket 目录 `var/run` 属包用户 `fnpostgres`（0750），其他 NAS 用户经 `/usr/local/bin` 执行
> 包装脚本时可能无法进入 socket 目录；此时用 TCP 方式连接（`fnpsql -h 127.0.0.1`），或直接
> 使用任意 PostgreSQL 客户端远程连接。

---

## 9. 工程结构

```
.
├── README.md
├── LICENSE                    # 封装部分 MIT；PostgreSQL 许可证见包内 COPYRIGHT
├── .gitattributes             # 强制脚本 LF
├── .gitignore                 # 归档、fpk、密钥不入库
├── docs/审核说明.md
├── scripts/
│   ├── fetch-postgresql.ps1   # 下载二进制 + SHA-256 校验 + 更新 manifest
│   ├── make-icons.ps1         # 生成 64/256 图标（PostgreSQL 大象标志）
│   ├── build.ps1              # 行尾规范化 + fnpack 打包 + 权限位修正
│   ├── fix-fpk-modes.py       # 未签名包权限位修正（重写 app.tgz 并同步 MD5）
│   └── patch-signed-modes.py  # 签名包权限位修正（仅 tar 头部，签名仍有效）
├── _vendor/                   # fnpack.exe 与下载缓存（不入库）
└── fnpostgresql/              # 应用打包目录
    ├── manifest
    ├── ICON.PNG / ICON_256.PNG
    ├── LICENSE
    ├── config/privilege、config/resource
    ├── cmd/（9 个生命周期脚本）
    ├── wizard/install、config、uninstall
    └── app/
        ├── postgresql.tar.xz  # fetch 脚本产物（不入库）
        ├── scripts/common.sh
        └── bin/fnpsql、fnpg_dump、fnpg_ctl
```
