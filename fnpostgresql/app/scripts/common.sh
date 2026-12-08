#!/usr/bin/env bash
# PostgreSQL 应用公共函数库
#
# 功能：为 cmd/ 下的安装、配置、升级、启停脚本提供统一的路径、日志与进程函数。
# 用法：由 cmd/* 脚本 source，不单独执行。uninstall_* 脚本不 source 本文件，
#       因为卸载后期 target 目录可能已被移除。
# 约定：所有路径优先取飞牛 fnOS 注入的 TRIM_* 环境变量，未注入时回退到
#       /var/apps/<appname> 约定路径，便于在没有框架环境下调试。
#
# 说明：本文件被 source 时设置严格模式，调用方同样受约束。

set -euo pipefail

APP_NAME="${TRIM_APPNAME:-asia.xiaoxaio.postgresql}"
APP_BASE="/var/apps/${APP_NAME}"

APPDEST="${TRIM_APPDEST:-${APP_BASE}/target}"
PKGETC="${TRIM_PKGETC:-${APP_BASE}/etc}"
PKGVAR="${TRIM_PKGVAR:-${APP_BASE}/var}"
PKGTMP="${TRIM_PKGTMP:-${APP_BASE}/tmp}"

PG_HOME="${APPDEST}/pgsql"
INITDB="${PG_HOME}/bin/initdb"
PG_CTL="${PG_HOME}/bin/pg_ctl"
POSTGRES="${PG_HOME}/bin/postgres"
PSQL="${PG_HOME}/bin/psql"
PG_DUMP="${PG_HOME}/bin/pg_dump"
PG_UPGRADE="${PG_HOME}/bin/pg_upgrade"
# PostgreSQL 二进制以官方源码构建的 postgresql.tar.xz 随包分发，
# 安装/升级后解压到 ${PG_HOME}（二进制自带 RUNPATH，无需注入 LD_LIBRARY_PATH）
PG_ARCHIVE="${APPDEST}/postgresql.tar.xz"

PGDATA="${PKGVAR}/data"
RUN_DIR="${PKGVAR}/run"
LOG_DIR="${PKGVAR}/log"
FILE_DIR="${PKGVAR}/files"
LOG_FILE="${LOG_DIR}/app.log"
ERR_LOG="${LOG_DIR}/postgresql.log"
SOCKET="${RUN_DIR}/.s.PGSQL"

# 账号同步用临时实例：只监听本机 socket，端口固定取 5433 避免与主实例冲突
SYNC_PORT=5433

# 大版本升级（pg_upgrade）相关路径与端口：
#   OLD_PGSQL_DIR  升级前由 upgrade_init 留底的旧版二进制
#   DATA_OLD       迁移期间旧数据目录的暂存名（升级成功后保留，确认无误可手动删除）
#   临时端口 5434/5435  pg_upgrade 短暂拉起的新旧实例端口
OLD_PGSQL_DIR="${PKGVAR}/old-pgsql"
DATA_OLD="${PKGVAR}/data.old"
UPG_OLD_PORT=5434
UPG_NEW_PORT=5435
UPG_LOG="${LOG_DIR}/pg_upgrade.log"

# 超级用户名记录文件：initdb 时写入，之后密码重置/hba 规则/账号同步都按它工作
# （历史版本未记录时，sync_accounts 会从实例中探测并补写）
SUPERUSER_FILE="${PKGVAR}/.superuser"

# 仅当包内自带依赖库（app/lib）时才注入，避免覆盖系统库
if [[ -d "${APPDEST}/lib" ]]; then
    LD_LIBRARY_PATH="${APPDEST}/lib${LD_LIBRARY_PATH:+:${LD_LIBRARY_PATH}}"
    export LD_LIBRARY_PATH
fi

umask 027

# 是否以 root 身份执行
is_root() {
    [[ "$(id -u 2>/dev/null)" == "0" ]]
}

# 推断包用户名：优先框架注入的 TRIM_USERNAME；手工 SSH（root，无框架环境）时
# 依次从数据目录、var 目录的属主推断，再回退 fnpostgres。
# 若推断结果仍是 root 或为空则返回 1（无可用降权目标）。
resolve_app_user() {
    local user="${TRIM_USERNAME:-}"
    if [[ -z "$user" ]] && [[ -d "$PGDATA" ]]; then
        user="$(stat -c '%U' "$PGDATA" 2>/dev/null || true)"
    fi
    if [[ -z "$user" || "$user" == "root" ]] && [[ -d "$PKGVAR" ]]; then
        user="$(stat -c '%U' "$PKGVAR" 2>/dev/null || true)"
    fi
    if [[ -z "$user" || "$user" == "root" ]]; then
        user="fnpostgres"
    fi
    [[ "$user" != "root" ]] || return 1
    printf '%s' "$user"
}

# 以应用用户执行命令。
# run-as=package 时脚本通常已以应用用户运行；若以 root 执行（手工运维、安装准备等），
# 通过 runuser 降权，避免 postgres 以 root 启动（initdb/postgres/pg_ctl 均拒绝 root）。
run_as_app() {
    if is_root; then
        local run_user
        if run_user="$(resolve_app_user)"; then
            runuser -u "$run_user" -- "$@"
            return
        fi
    fi
    "$@"
}

# 创建运行所需目录，并在以 root 执行时修正属主
ensure_dirs() {
    mkdir -p "$PKGETC" "$PKGVAR" "$PKGTMP" "$RUN_DIR" "$LOG_DIR" "$FILE_DIR" 2>/dev/null || true
    if is_root && [[ -n "${TRIM_USERNAME:-}" ]]; then
        chown -R "${TRIM_USERNAME}:${TRIM_GROUPNAME:-${TRIM_USERNAME}}" \
            "$PKGETC" "$PKGVAR" "$PKGTMP" 2>/dev/null || true
    fi
}

# 写应用日志（不写入敏感信息）
log_msg() {
    mkdir -p "$LOG_DIR" 2>/dev/null || true
    printf '%s - %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$1" >> "$LOG_FILE" 2>/dev/null || true
}

# 记录错误并写入用户可见日志，然后退出
fail() {
    log_msg "ERROR: $1"
    printf '%s\n' "$1" > "${TRIM_TEMP_LOGFILE:-/dev/null}" 2>/dev/null || true
    printf '%s\n' "$1" >&2
    exit 1
}

# 是否为非负整数
is_uint() {
    [[ "${1:-}" =~ ^[0-9]+$ ]]
}

# 是否为合法的 PostgreSQL 标识符（小写字母开头，小写字母/数字/下划线）
is_pg_ident() {
    [[ "${1:-}" =~ ^[a-z][a-z0-9_]{0,62}$ ]]
}

# 应用包内的 PostgreSQL 二进制以 postgresql.tar.xz 形式随包分发。
# 首次安装、升级后（传入 force）或 target 下二进制缺失时，解压到 ${PG_HOME}。
# 压缩包内顶层目录形如 postgresql-<版本>-<目标三元组>，解压后统一重命名为 pgsql。
ensure_pg_tree() {
    local force="${1:-}"
    if [[ "$force" != "force" ]] && [[ -x "$POSTGRES" ]] && [[ -x "$PSQL" ]]; then
        return 0
    fi
    [[ -f "$PG_ARCHIVE" ]] || fail "应用包内缺少 PostgreSQL 归档：${PG_ARCHIVE}"
    command -v xz >/dev/null 2>&1 || fail "系统缺少 xz 解压工具（xz-utils），无法释放 PostgreSQL 二进制"

    local tmp="${APPDEST}/.pgsql.extract.$$"
    rm -rf "$tmp"
    mkdir -p "$tmp" || fail "无法创建临时目录 ${tmp}"
    log_msg "解压 PostgreSQL 归档 ${PG_ARCHIVE}（约 130 MB，可能需要数十秒）"
    if ! tar -xJf "$PG_ARCHIVE" -C "$tmp"; then
        rm -rf "$tmp"
        fail "解压 PostgreSQL 归档失败：${PG_ARCHIVE}"
    fi
    local src
    src="$(find "$tmp" -maxdepth 1 -mindepth 1 -type d | head -n 1 || true)"
    if [[ -z "$src" ]] || [[ ! -x "${src}/bin/postgres" ]] || [[ ! -x "${src}/bin/psql" ]]; then
        rm -rf "$tmp"
        fail "PostgreSQL 归档内容不完整：缺少 bin/postgres 或 bin/psql"
    fi
    rm -rf "$PG_HOME"
    if ! mv "$src" "$PG_HOME"; then
        rm -rf "$tmp"
        fail "无法安装 PostgreSQL 二进制到 ${PG_HOME}"
    fi
    rm -rf "$tmp"
    chmod +x "${PG_HOME}"/bin/* 2>/dev/null || true
    log_msg "PostgreSQL 二进制已解压到 ${PG_HOME}"
}

# 检查解压后二进制的动态库依赖，缺失时给出可执行的修复提示
check_libraries() {
    local missing
    missing="$(
        ldd "$POSTGRES" 2>/dev/null \
            | awk '/not found/ {print $1}' \
            | sort -u \
            | tr '\n' ' ' \
            || true
    )"
    if [[ -n "$missing" ]]; then
        fail "postgres 缺少运行时依赖库：${missing}。请将这些库放入应用包 app/lib 目录后重新打包"
    fi
}

# 规范化向导布尔值（不同控件可能给出 true/false、1/0、on/off）
normalize_bool() {
    case "$(printf '%s' "${1:-}" | tr 'A-Z' 'a-z')" in
        true|1|yes|on) printf 'true' ;;
        *) printf 'false' ;;
    esac
}

# 读取向导数值并做范围校验，非法值回退到默认值。
# 参数：$1 原始值 $2 默认值 $3 最小值 $4 最大值
read_uint() {
    local value="$1" default="$2" min="$3" max="$4"
    if is_uint "$value" && (( value >= min && value <= max )); then
        printf '%s' "$value"
    else
        printf '%s' "$default"
    fi
}

# 读取 postmaster.pid 第一行的 pid；失败返回 1
pg_pid() {
    [[ -f "${PGDATA}/postmaster.pid" ]] || return 1
    local pid
    pid="$(head -n 1 "${PGDATA}/postmaster.pid" 2>/dev/null | tr -cd '0-9')"
    [[ -n "$pid" ]] || return 1
    printf '%s' "$pid"
}

# 校验 pid 对应的进程确实是 postgres（防止 pid 复用误判）
proc_is_postgres() {
    local pid="${1:-}"
    [[ -n "$pid" ]] || return 1
    [[ -r "/proc/${pid}/comm" ]] || return 1
    [[ "$(cat "/proc/${pid}/comm" 2>/dev/null)" == "postgres" ]]
}

# 应用是否正在运行
is_running() {
    local pid
    pid="$(pg_pid)" || return 1
    proc_is_postgres "$pid" || return 1
    kill -0 "$pid" 2>/dev/null
}

# 当前监听端口（从托管配置里读取；缺失时回退 5432）
current_port() {
    local value=""
    if [[ -f "${PGDATA}/postgresql.conf" ]]; then
        value="$(awk -F"'" '/^[[:space:]]*port[[:space:]]*=[[:space:]]*'"'"'/{print $2; exit}' "${PGDATA}/postgresql.conf" 2>/dev/null || true)"
    fi
    if [[ -z "$value" ]]; then
        value="$(awk '/^[[:space:]]*port[[:space:]]*=[[:space:]]*[0-9]/{gsub(/[[:space:]]/,"",$3); print $3; exit}' "${PGDATA}/postgresql.conf" 2>/dev/null || true)"
    fi
    if is_uint "$value"; then
        printf '%s' "$value"
    else
        printf '5432'
    fi
}

# 等待本实例的 Unix Socket 出现。参数：$1 端口 $2 超时秒数
wait_for_socket() {
    local port="$1" timeout="${2:-60}" i=0
    while (( i < timeout )); do
        if [[ -S "${SOCKET}.${port}" ]]; then
            return 0
        fi
        sleep 1
        i=$((i + 1))
    done
    return 1
}

# 等待进程退出。参数：$1 pid $2 超时秒数
wait_pid_exit() {
    local pid="$1" timeout="${2:-60}" i=0
    while (( i < timeout )); do
        if ! kill -0 "$pid" 2>/dev/null; then
            return 0
        fi
        sleep 1
        i=$((i + 1))
    done
    if kill -0 "$pid" 2>/dev/null; then
        return 1
    fi
    return 0
}

# 读取 postgres 版本号（不启动服务，只打印版本，如 18.7）
pg_version() {
    "$POSTGRES" --version 2>/dev/null | awk '{print $3}' | head -n 1
}

# 记录当前二进制版本与大版本号，供升级/降级判断与排查使用
record_pg_version() {
    local version major
    version="$(pg_version || true)"
    if [[ -n "$version" ]]; then
        printf '%s\n' "$version" > "${PKGVAR}/.pg-version" 2>/dev/null || true
        major="${version%%.*}"
        printf '%s\n' "$major" > "${PKGVAR}/.pg-major" 2>/dev/null || true
    fi
}

# 读取已记录的大版本号（PG_VERSION 文件优先，其次记录文件）
data_major_version() {
    if [[ -f "${PGDATA}/PG_VERSION" ]]; then
        head -n 1 "${PGDATA}/PG_VERSION" 2>/dev/null | tr -d '[:space:]'
        return 0
    fi
    if [[ -f "${PKGVAR}/.pg-major" ]]; then
        head -n 1 "${PKGVAR}/.pg-major" 2>/dev/null | tr -d '[:space:]'
        return 0
    fi
    printf ''
}

# SQL 字符串字面量转义。
# standard_conforming_strings 默认开启时反斜杠即普通字符，只需把单引号翻倍。
sql_escape() {
    local value="$1"
    printf '%s' "${value//\'/\'\'}"
}

# 由向导来源选项推导监听地址：
# 任一账号来源不是 localhost，就需要在所有网卡上监听，否则远程账号根本连不进来。
# 用 "*" 而不是 "0.0.0.0" —— 后者只监听 IPv4，IPv6 客户端会连接被拒。
bind_address_for_scopes() {
    local postgres_scope="${1:-localhost}" remote_scope="${2:-localhost}"
    if [[ "$postgres_scope" == "localhost" && "$remote_scope" == "localhost" ]]; then
        printf '127.0.0.1'
    else
        printf '*'
    fi
}

# 读取现有配置里的 listen_addresses，没有则输出空
current_bind_address() {
    local value=""
    if [[ -f "${PGDATA}/postgresql.conf" ]]; then
        value="$(awk -F"'" '/^[[:space:]]*listen_addresses[[:space:]]*=[[:space:]]*'"'"'/{print $2; exit}' "${PGDATA}/postgresql.conf" 2>/dev/null || true)"
    fi
    printf '%s' "$value"
}

# 生成托管 postgresql.conf 并写入 PGDATA。
# 该文件由应用完全托管，配置变更时整份重写。先写 ${PKGETC} 留档（卸载时会备份），
# 再复制到 PGDATA 供 postgres 读取。
# 参数：$1 端口 $2 listen_addresses $3 shared_buffers MB $4 最大连接数
write_conf() {
    local port="$1" bind_addr="$2" buffers_mb="$3" max_conn="$4"
    local tz="${TRIM_SYS_TIMEZONE:-}"
    local tmp_conf

    mkdir -p "$PKGETC" "$PGDATA" "$RUN_DIR" "$LOG_DIR" "$FILE_DIR" 2>/dev/null || true
    tmp_conf="$(mktemp "${PKGETC}/postgresql.conf.XXXXXX")" || fail "无法在 ${PKGETC} 创建临时配置文件"

    {
        printf '# 本文件由飞牛 fnOS 应用 %s 自动生成，配置变更时会被整份重写。\n' "$APP_NAME"
        printf "listen_addresses = '%s'\n" "$bind_addr"
        printf "port = '%s'\n" "$port"
        printf "max_connections = %s\n" "$max_conn"
        printf "shared_buffers = '%sMB'\n" "$buffers_mb"
        printf "unix_socket_directories = '%s'\n" "$RUN_DIR"
        printf "password_encryption = 'scram-sha-256'\n"
        # 时区仅在二进制自带时区库收录了该名称时才设置，避免无效值阻塞启动
        if [[ -n "$tz" ]] && [[ -e "${PG_HOME}/share/timezone/${tz}" ]]; then
            printf "timezone = '%s'\n" "$tz"
            printf "log_timezone = '%s'\n" "$tz"
        fi
        # WAL 与检查点：NAS 场景下适度放宽，减少机械盘抖动（不影响持久性）
        printf "wal_compression = 'on'\n"
        printf "log_min_duration_statement = 2000\n"
        printf "log_line_prefix = '%%m [%%p] '\n"
    } > "$tmp_conf"

    chmod 644 "$tmp_conf" 2>/dev/null || true
    mv -f "$tmp_conf" "${PKGETC}/postgresql.conf"
    cp -f "${PKGETC}/postgresql.conf" "${PGDATA}/postgresql.conf"
    chmod 600 "${PGDATA}/postgresql.conf" 2>/dev/null || true

    if is_root && [[ -n "${TRIM_USERNAME:-}" ]]; then
        chown "${TRIM_USERNAME}:${TRIM_GROUPNAME:-${TRIM_USERNAME}}" \
            "${PGDATA}/postgresql.conf" "${PKGETC}/postgresql.conf" 2>/dev/null || true
    fi
}

# 把地址来源选项映射为 pg_hba.conf 的 ADDRESS 行（每行一条 host 规则）。
# 只接受固定值，杜绝自由文本带来的歧义。参数：$1 数据库 $2 角色 $3 来源
# 注意：数据库为 all 时必须不带引号——pg_hba.conf 里带引号的 "all" 是名为
# all 的具体数据库而非关键字，会导致远程连接 postgres 库匹配不到规则。
hba_host_lines() {
    local db="$1" role="$2" scope="${3:-localhost}"
    local db_field="\"$db\""
    if [[ "$db" == "all" ]]; then
        db_field="all"
    fi
    case "$scope" in
        localhost)
            printf 'host    %-9s %-11s 127.0.0.1/32    scram-sha-256\n' "$db_field" "\"$role\""
            printf 'host    %-9s %-11s ::1/128         scram-sha-256\n' "$db_field" "\"$role\""
            ;;
        ipv4)
            printf 'host    %-9s %-11s 0.0.0.0/0       scram-sha-256\n' "$db_field" "\"$role\""
            ;;
        ipv6)
            printf 'host    %-9s %-11s ::/0            scram-sha-256\n' "$db_field" "\"$role\""
            ;;
        all)
            printf 'host    %-9s %-11s 0.0.0.0/0       scram-sha-256\n' "$db_field" "\"$role\""
            printf 'host    %-9s %-11s ::/0            scram-sha-256\n' "$db_field" "\"$role\""
            ;;
    esac
}

# 读取记录的超级用户名；无记录（历史数据目录）时回退 postgres
current_superuser() {
    local su=""
    if [[ -f "$SUPERUSER_FILE" ]]; then
        su="$(head -n 1 "$SUPERUSER_FILE" 2>/dev/null | tr -d '[:space:]')"
    fi
    printf '%s' "${su:-postgres}"
}

# 生成托管 pg_hba.conf 并写入 PGDATA。
# 参数：$1 postgres 来源 $2 remote_scope 业务账号来源
#       $3 db_name $4 db_user（两者都为空时沿用状态文件里记录的业务账号）
# 业务账号一经写入就记录到 ${PKGVAR}/.biz-account，后续配置表单留空时
# 依据该文件保留规则，避免"只改端口"把业务账号的远程访问悄悄关掉。
write_hba() {
    local postgres_scope="$1" remote_scope="$2" db_name="${3:-}" db_user="${4:-}"
    local tmp_hba biz_scope

    if [[ -z "$db_name" || -z "$db_user" ]]; then
        if [[ -f "${PKGVAR}/.biz-account" ]]; then
            # 状态文件格式：db_name db_user remote_scope（应用自己写入，格式可控）
            read -r db_name db_user biz_scope < "${PKGVAR}/.biz-account" 2>/dev/null || true
            remote_scope="${biz_scope:-$remote_scope}"
        fi
    fi

    mkdir -p "$PKGETC" "$PGDATA" 2>/dev/null || true
    local super_user
    super_user="$(current_superuser)"
    tmp_hba="$(mktemp "${PKGETC}/pg_hba.conf.XXXXXX")" || fail "无法在 ${PKGETC} 创建临时配置文件"

    {
        printf '# 本文件由飞牛 fnOS 应用 %s 自动生成，配置变更时会被整份重写。\n' "$APP_NAME"
        printf '# 规则从上到下首条命中生效。\n'
        if [[ -n "$db_name" && -n "$db_user" ]]; then
            printf '# 业务账号 %s 允许的连接来源\n' "$db_user"
            hba_host_lines "$db_name" "$db_user" "$remote_scope"
        fi
        printf '# 超级用户 %s 允许的连接来源\n' "$super_user"
        hba_host_lines all "$super_user" "$postgres_scope"
        printf '# 兜底：本机 socket 连接一律要求 SCRAM 密码\n'
        printf 'local   all       all                             scram-sha-256\n'
        printf 'local   replication   all                         scram-sha-256\n'
    } > "$tmp_hba"

    chmod 600 "$tmp_hba" 2>/dev/null || true
    mv -f "$tmp_hba" "${PKGETC}/pg_hba.conf"
    cp -f "${PKGETC}/pg_hba.conf" "${PGDATA}/pg_hba.conf"

    if [[ -n "$db_name" && -n "$db_user" ]]; then
        printf '%s %s %s\n' "$db_name" "$db_user" "$remote_scope" > "${PKGVAR}/.biz-account" 2>/dev/null || true
    fi

    if is_root && [[ -n "${TRIM_USERNAME:-}" ]]; then
        chown "${TRIM_USERNAME}:${TRIM_GROUPNAME:-${TRIM_USERNAME}}" \
            "${PGDATA}/pg_hba.conf" "${PKGETC}/pg_hba.conf" "${PKGVAR}/.biz-account" 2>/dev/null || true
    fi
}

# 修复历史版本 pg_hba.conf 的已知缺陷：postgres 规则的数据库字段写成了
# 带引号的 "all"（在 hba 语法里是名为 all 的具体数据库而非关键字），
# 导致来源放开后远程连接 postgres 库仍报 no pg_hba.conf entry。
# 只精确替换该模式，其余规则（含自定义修改）原样保留，幂等可重复执行。
heal_legacy_hba() {
    local hba="${PGDATA}/pg_hba.conf"
    [[ -f "$hba" ]] || return 0
    if grep -q '^host[[:space:]]*"all"[[:space:]]*"postgres"' "$hba"; then
        sed -i 's|^host\([[:space:]]*\)"all"\([[:space:]]*\)"postgres"|host\1all\2"postgres"|' "$hba"
        cp -f "$hba" "${PKGETC}/pg_hba.conf" 2>/dev/null || true
        log_msg "已修复 pg_hba.conf 中带引号的 all 关键字（历史版本缺陷）"
    fi
}

# 从向导值生成配置，非法值回退默认。
# 参数：$1 可选，显式指定 listen_addresses；不传则沿用现有配置，
#       现有配置也没有时才由账号来源推导（避免只改端口却把监听范围改掉）。
write_conf_from_wizard() {
    local bind_override="${1:-}"
    local port buffers maxconn bind_addr
    port="$(read_uint "${wizard_port:-}" 5432 1024 65535)"
    buffers="$(read_uint "${wizard_shared_buffers_mb:-}" 256 32 65536)"
    maxconn="$(read_uint "${wizard_max_connections:-}" 100 10 10000)"

    if [[ -n "$bind_override" ]]; then
        bind_addr="$bind_override"
    else
        bind_addr="$(current_bind_address)"
        if [[ -z "$bind_addr" ]]; then
            bind_addr="$(bind_address_for_scopes "${wizard_postgres_scope:-localhost}" "${wizard_remote_scope:-localhost}")"
        fi
    fi

    write_conf "$port" "$bind_addr" "$buffers" "$maxconn"
    write_hba "${wizard_postgres_scope:-localhost}" "${wizard_remote_scope:-localhost}" \
        "${wizard_db_name:-}" "${wizard_db_user:-}"
}

# 数据目录是否已完成初始化（存在 PG_VERSION 控制文件）
datadir_initialized() {
    [[ -f "${PGDATA}/PG_VERSION" ]]
}

# 初始化数据目录。
# 逐个尝试常见 UTF-8 locale（C.UTF-8 优先，确定性最好且目标系统几乎必有），
# 全部失败时回退 C。成功后记录所用 locale 与超级用户名，供后续保持一致。
# 参数：$1 超级用户初始密码 $2 超级用户名（向导收集，默认 postgres）
initialize_datadir() {
    local password="$1" super_user="${2:-postgres}"
    local pw_file locales loc aside

    if datadir_initialized; then
        log_msg "数据目录已初始化，跳过 initdb"
        chmod 700 "$PGDATA" 2>/dev/null || true
        return 0
    fi

    # 上次初始化中断会留下半成品，移到旁路目录保留现场后重新初始化
    if [[ -d "$PGDATA" ]] && [[ -n "$(ls -A "$PGDATA" 2>/dev/null || true)" ]]; then
        aside="${PGDATA}.failed.$(date '+%Y%m%d%H%M%S')"
        log_msg "数据目录存在但未初始化，移动到 ${aside}"
        mv "$PGDATA" "$aside" || fail "无法移动未初始化的数据目录 ${PGDATA}"
    fi

    mkdir -p "$PGDATA"
    chmod 700 "$PGDATA"

    # initdb 要求密码经文件传入，避免出现在进程参数里；trap 保证异常退出时也会删除
    pw_file="$(mktemp "${RUN_DIR}/initdb.pw.XXXXXX")"
    chmod 600 "$pw_file"
    printf '%s\n' "$password" > "$pw_file"
    # 此处在设置时就展开变量：函数返回后 local 变量不再可见
    trap "rm -f '$pw_file'" EXIT

    locales=("C.UTF-8" "C" "en_US.utf8" "zh_CN.utf8")
    local ok="false"
    for loc in "${locales[@]}"; do
        log_msg "初始化数据目录（locale=${loc}）"
        # -U 必须显式指定：initdb 默认用执行者（包用户 fnpostgres）作为超级用户名，
        # 会导致向导密码设在 fnpostgres 上、postgres 角色不存在
        if run_as_app "$INITDB" -D "$PGDATA" -E UTF8 --locale="$loc" \
                -U "$super_user" -A scram-sha-256 --pwfile="$pw_file" \
                >>"$ERR_LOG" 2>&1; then
            ok="true"
            printf '%s\n' "$loc" > "${PKGVAR}/.initdb-locale"
            printf '%s\n' "$super_user" > "$SUPERUSER_FILE"
            break
        fi
        rm -rf "${PGDATA:?}"/*
        rm -rf "${PGDATA:?}"/.[!.]* 2>/dev/null || true
    done
    rm -f "$pw_file"

    if [[ "$ok" != "true" ]]; then
        fail "数据目录初始化失败，请查看 ${ERR_LOG}"
    fi

    chmod 700 "$PGDATA"
    if is_root && [[ -n "${TRIM_USERNAME:-}" ]]; then
        chown "${TRIM_USERNAME}:${TRIM_GROUPNAME:-${TRIM_USERNAME}}" \
            "$SUPERUSER_FILE" "${PKGVAR}/.initdb-locale" 2>/dev/null || true
    fi
    log_msg "数据目录初始化完成（超级用户=$super_user, locale=$(cat "${PKGVAR}/.initdb-locale" 2>/dev/null || echo C)）"
}

# 在仅监听本机 socket、免密认证的临时实例上执行账号同步。
# 调用前必须保证主实例已停止：同步期间临时实例独占数据目录。
# 参数：$1 超级用户新密码（空=不改密码） $2 db_name $3 db_user $4 db_password
#       $5 create_db（true/false）
# 返回：0 成功；1 失败（调用方决定是否中断）
sync_accounts() {
    local postgres_password="$1" db_name="$2" db_user="$3" db_password="$4"
    local create_db="$5"
    local sync_hba="${RUN_DIR}/sync_hba.conf"
    local sql_file="${RUN_DIR}/sync.sql"
    local esc_db collate ctype sql_ok="true" pid
    local postgres_sql="" db_sql=""
    local super_user probe

    esc_db="$(sql_escape "$db_password")"

    if [[ -f "${PKGVAR}/.initdb-locale" ]]; then
        collate="$(cat "${PKGVAR}/.initdb-locale")"
        ctype="$collate"
    else
        collate="C"
        ctype="C"
    fi

    # 超级用户名：优先记录文件；历史数据目录没有记录时，在临时实例就绪后探测
    if [[ -f "$SUPERUSER_FILE" ]]; then
        super_user="$(head -n 1 "$SUPERUSER_FILE" 2>/dev/null | tr -d '[:space:]')"
    fi

    if [[ -n "$postgres_password" ]]; then
        local esc_postgres
        esc_postgres="$(sql_escape "$postgres_password")"
        # 密码设置在真实超级用户上；若其不是 postgres（历史版本遗留），同时补建
        # postgres 角色保持兼容（\gexec 仅在角色缺失时执行 CREATE）
        postgres_sql="ALTER ROLE \"$super_user\" WITH LOGIN PASSWORD '${esc_postgres}';"
        if [[ "$super_user" != "postgres" ]]; then
            postgres_sql="${postgres_sql}
SELECT format('CREATE ROLE %I WITH LOGIN SUPERUSER PASSWORD %L', 'postgres', '${esc_postgres}')
WHERE NOT EXISTS (SELECT 1 FROM pg_catalog.pg_roles WHERE rolname = 'postgres') \gexec"
        fi
    fi

    if [[ "$create_db" == "true" && -n "$db_name" && -n "$db_user" && -n "$db_password" ]]; then
        # is_pg_ident 已在 install_init/config_init 白名单校验过，
        # 这里仍用双引号包裹标识符，双保险防注入
        db_sql="SELECT format('CREATE ROLE %I LOGIN PASSWORD %L', '${db_user}', '${esc_db}')
WHERE NOT EXISTS (SELECT 1 FROM pg_catalog.pg_roles WHERE rolname = '${db_user}') \gexec
ALTER ROLE \"${db_user}\" WITH LOGIN PASSWORD '${esc_db}';
SELECT format('CREATE DATABASE %I OWNER %I ENCODING ''UTF8'' TEMPLATE template0 LC_COLLATE %L LC_CTYPE %L', '${db_name}', '${db_user}', '${collate}', '${ctype}')
WHERE NOT EXISTS (SELECT 1 FROM pg_catalog.pg_database WHERE datname = '${db_name}') \gexec
ALTER DATABASE \"${db_name}\" OWNER TO \"${db_user}\";"
    elif [[ "$create_db" == "true" ]]; then
        log_msg "未提供完整的库名/账号/密码，跳过业务账号同步"
    fi

    if [[ -z "$postgres_sql" && -z "$db_sql" ]]; then
        log_msg "没有需要同步的账号变更"
        return 0
    fi

    # 临时实例专属 hba：仅本机 socket、trust 认证，不落任何 host 规则
    printf 'local   all   all   trust\n' > "$sync_hba"
    chmod 600 "$sync_hba"

    log_msg "启动临时实例（仅本机 socket）同步账号"
    run_as_app "$POSTGRES" -D "$PGDATA" \
        -c listen_addresses='' \
        -c port="$SYNC_PORT" \
        -c unix_socket_directories="$RUN_DIR" \
        -c hba_file="$sync_hba" \
        -c logging_collector=off \
        2>>"$ERR_LOG" >/dev/null &

    local temp_pid="$!"
    if ! wait_for_socket "$SYNC_PORT" 90; then
        kill -TERM "$temp_pid" 2>/dev/null || true
        wait_pid_exit "$temp_pid" 10 || true
        rm -f "$sync_hba" "${SOCKET}.${SYNC_PORT}" "${SOCKET}.${SYNC_PORT}.lock" 2>/dev/null || true
        log_msg "ERROR: 临时实例启动超时，账号未同步"
        return 1
    fi

    # 历史数据目录没有超级用户名记录：在临时实例上用候选名逐个探测
    # （trust 认证下，连接用户名必须是已存在的角色，探测成功即真实超级用户）
    if [[ -z "$super_user" ]]; then
        for probe in postgres "$TRIM_USERNAME" fnpostgres admin; do
            [[ -n "$probe" ]] || continue
            super_user="$(run_as_app "$PSQL" -X -At -h "$RUN_DIR" -p "$SYNC_PORT" \
                -U "$probe" -d postgres \
                -c "SELECT rolname FROM pg_catalog.pg_roles WHERE rolsuper AND rolname NOT LIKE 'pg\\_%' ORDER BY CASE WHEN rolname='postgres' THEN 0 ELSE 1 END, rolname LIMIT 1" \
                2>>"$ERR_LOG" || true)"
            if [[ -n "$super_user" ]]; then
                break
            fi
        done
        [[ -n "$super_user" ]] || super_user="postgres"
        printf '%s\n' "$super_user" > "$SUPERUSER_FILE" 2>/dev/null || true
        if is_root && [[ -n "${TRIM_USERNAME:-}" ]]; then
            chown "${TRIM_USERNAME}:${TRIM_GROUPNAME:-${TRIM_USERNAME}}" "$SUPERUSER_FILE" 2>/dev/null || true
        fi
        log_msg "已探测超级用户名：$super_user"
    fi

    (
        umask 077
        cat > "$sql_file" <<SQL
\set ON_ERROR_STOP on
${postgres_sql}
${db_sql}
SQL
    )
    trap "rm -f '$sql_file' '$sync_hba'" EXIT

    if ! run_as_app "$PSQL" -X -h "$RUN_DIR" -p "$SYNC_PORT" -U "$super_user" -d postgres \
            -v ON_ERROR_STOP=1 -f "$sql_file" >>"$ERR_LOG" 2>&1; then
        sql_ok="false"
    fi
    rm -f "$sql_file"

    if ! run_as_app "$PG_CTL" -D "$PGDATA" -m fast -w -t 60 stop >>"$ERR_LOG" 2>&1; then
        kill -TERM "$temp_pid" 2>/dev/null || true
        if ! wait_pid_exit "$temp_pid" 60; then
            kill -KILL "$temp_pid" 2>/dev/null || true
        fi
    fi
    rm -f "$sync_hba" "${SOCKET}.${SYNC_PORT}" "${SOCKET}.${SYNC_PORT}.lock" 2>/dev/null || true

    if [[ "$sql_ok" != "true" ]]; then
        log_msg "ERROR: 同步账号的 SQL 执行失败"
        return 1
    fi

    # 日志不写密码内容，只记录是否变更
    if [[ -n "$postgres_password" ]]; then
        log_msg "账号已同步（超级用户 $super_user 密码已重置，业务库 ${db_name:-无}）"
    else
        log_msg "账号已同步（超级用户 $super_user 密码保持不变，业务库 ${db_name:-无}）"
    fi
    return 0
}

# ============ 大版本升级（pg_upgrade 自动迁移） ============
#
# 支持场景：数据目录大版本 < 新二进制大版本，且 upgrade_init 已把旧版二进制
# 留底到 ${OLD_PGSQL_DIR}（覆盖最常见的"上一大版本 → 当前版本"升级）。
# 采用复制模式（不用 --link）：迁移期间新旧数据并存，任何一步失败都能完整
# 回滚到旧版本继续服务；升级成功后旧数据暂存于 ${DATA_OLD}，确认无误可手动删除。

# 查询目录可用空间（KB）。参数：$1 目录
df_avail_kb() {
    df -Pk "$1" 2>/dev/null | awk 'NR==2 {print $4}'
}

# 查询目录占用（KB）。参数：$1 目录
du_kb() {
    du -sk "$1" 2>/dev/null | awk '{print $1}'
}

# 用指定版本二进制启动数据目录（回滚/验证用）。
# 参数：$1 二进制目录 $2 数据目录；返回 0 表示启动成功
start_with_bin() {
    local bindir="$1" datadir="$2"
    local port log
    port="$(current_port)"
    log="$(dirname "$ERR_LOG")/rollback-start.log"
    run_as_app "${bindir}/pg_ctl" -D "$datadir" -l "$log" -w -t 120 start >>"$LOG_FILE" 2>&1
}

# 大版本升级主流程。参数：$1 旧大版本 $2 新大版本
# 返回：0 成功（升级_callback 随后启动新版本服务）；1 失败（已回滚到旧版本并启动）
run_major_upgrade() {
    local old_major="$1" new_major="$2"
    local old_bin="${OLD_PGSQL_DIR}/bin"
    local new_data_tmp="${PKGVAR}/data.new"
    local super_user port loc

    log_msg "run_major_upgrade: 开始 ${old_major} -> ${new_major} 自动迁移"
    UPGRADED="0"

    # ---- 前置检查 ----
    if [[ ! -x "${old_bin}/postgres" ]]; then
        log_msg "ERROR: 旧版二进制缺失（${OLD_PGSQL_DIR}），无法自动迁移"
        printf '数据目录属于 PostgreSQL %s，但升级前未成功保留旧版二进制。\n请手动迁移：用旧版本 pg_dumpall 导出后全新安装新版本再导入。\n' "$old_major" \
            > "${TRIM_TEMP_LOGFILE:-/dev/null}" 2>/dev/null || true
        return 1
    fi
    local oldbin_major
    oldbin_major="$("${old_bin}/postgres" --version 2>/dev/null | awk '{print $3}' | awk -F. '{print $1}')"
    if [[ "$oldbin_major" != "$old_major" ]]; then
        log_msg "ERROR: 留底二进制大版本 ${oldbin_major} 与数据目录 ${old_major} 不一致"
        return 1
    fi

    # 磁盘空间：复制模式下迁移期间新旧数据并存，剩余空间须 ≥ 数据目录大小（留 10% 余量）
    local data_kb avail_kb
    data_kb="$(du_kb "$PGDATA")"
    avail_kb="$(df_avail_kb "$PKGVAR")"
    if ! is_uint "$data_kb" || ! is_uint "$avail_kb" || (( avail_kb < data_kb * 110 / 100 )); then
        log_msg "ERROR: 磁盘空间不足（数据 ${data_kb}KB，可用 ${avail_kb}KB）"
        printf '磁盘剩余空间不足，无法自动大版本升级（需要约为数据库体积 1.1 倍的临时空间）。\n请先清理存储空间，或用 pg_dumpall 手动迁移。\n' \
            > "${TRIM_TEMP_LOGFILE:-/dev/null}" 2>/dev/null || true
        return 1
    fi
    log_msg "run_major_upgrade: 空间检查通过（数据 ${data_kb}KB，可用 ${avail_kb}KB）"

    # ---- 1. 以旧集群参数初始化新集群（trust 认证供 pg_upgrade 连接，稍后重写托管 hba）----
    local loc
    loc="$(cat "${PKGVAR}/.initdb-locale" 2>/dev/null || true)"
    [[ -n "$loc" ]] || loc="C"
    rm -rf "$new_data_tmp"
    log_msg "run_major_upgrade: initdb 新集群（locale=${loc}）"
    if ! run_as_app "$INITDB" -D "$new_data_tmp" -E UTF8 --locale="$loc" \
            -U "$(current_superuser)" -A trust >>"$ERR_LOG" 2>&1; then
        log_msg "ERROR: 新集群初始化失败"
        return 1
    fi

    # ---- 2. 交接目录：旧数据挪到 data.old，新集群顶替 data ----
    mv "$PGDATA" "$DATA_OLD"
    mv "$new_data_tmp" "$PGDATA"
    chmod 700 "$DATA_OLD" "$PGDATA" 2>/dev/null || true
    # pg_upgrade 需要免密连接旧集群：托管 hba 由应用生成，临时改为 trust
    printf 'local   all   all   trust\nhost    all   all   127.0.0.1/32    trust\nhost    all   all   ::1/128         trust\n' \
        > "${DATA_OLD}/pg_hba.conf"

    # ---- 3. 预检 + 正式迁移；任一步失败都完整回滚 ----
    local upg_args=(
        --old-bindir "$old_bin"
        --new-bindir "${PG_HOME}/bin"
        --old-datadir "$DATA_OLD"
        --new-datadir "$PGDATA"
        --old-port "$UPG_OLD_PORT"
        --new-port "$UPG_NEW_PORT"
        --socketdir "$RUN_DIR"
        --user "$(current_superuser)"
        -o "-c listen_addresses=''"
        -O "-c listen_addresses=''"
        -l "$UPG_LOG"
    )
    local step
    # pg_upgrade 失败时的完整回滚：新数据弃用、旧数据归位、旧二进制归位、旧版本恢复服务
    upg_fail() {
        log_msg "ERROR: pg_upgrade ${1} 失败，开始回滚，详情见 ${UPG_LOG}"
        rm -rf "$PGDATA"
        if [[ -d "$DATA_OLD" ]]; then
            mv "$DATA_OLD" "$PGDATA"
        fi
        if [[ -d "$OLD_PGSQL_DIR" ]]; then
            rm -rf "$PG_HOME"
            mv "$OLD_PGSQL_DIR" "$PG_HOME"
            chmod +x "${PG_HOME}"/bin/* 2>/dev/null || true
        fi
        if [[ -f "${PKGVAR}/conf.preserved/postgresql.conf" ]]; then
            cp -f "${PKGVAR}/conf.preserved/postgresql.conf" "${PGDATA}/postgresql.conf"
            cp -f "${PKGVAR}/conf.preserved/pg_hba.conf" "${PGDATA}/pg_hba.conf"
        fi
        if ! start_with_bin "$PG_HOME/bin" "$PGDATA"; then
            log_msg "ERROR: 回滚后旧版本启动失败，请查看日志"
        fi
        printf '大版本升级失败（%s -> %s），已回滚到旧版本并恢复服务，详情见 %s。\n' \
            "$old_major" "$new_major" "$UPG_LOG" \
            > "${TRIM_TEMP_LOGFILE:-/dev/null}" 2>/dev/null || true
        return 0
    }
    for step in check upgrade; do
        log_msg "run_major_upgrade: pg_upgrade ${step}..."
        if [[ "$step" == "check" ]]; then
            if ! run_as_app "$PG_UPGRADE" "${upg_args[@]}" --check >>"$UPG_LOG" 2>&1; then
                upg_fail "$step"
                return 1
            fi
        else
            if ! run_as_app "$PG_UPGRADE" "${upg_args[@]}" >>"$UPG_LOG" 2>&1; then
                upg_fail "$step"
                return 1
            fi
        fi
    done
    log_msg "run_major_upgrade: pg_upgrade 迁移完成"

    # ---- 4. 恢复托管配置（角色名/来源与升级前一致）----
    if [[ -f "${PKGVAR}/conf.preserved/postgresql.conf" ]]; then
        cp -f "${PKGVAR}/conf.preserved/postgresql.conf" "${PGDATA}/postgresql.conf"
        cp -f "${PKGVAR}/conf.preserved/pg_hba.conf" "${PGDATA}/pg_hba.conf"
        log_msg "run_major_upgrade: 已恢复托管配置"
    else
        write_conf_from_wizard
    fi

    # ---- 5. 清理旧版二进制（数据备份 ${DATA_OLD} 保留，确认无误可手动删除）----
    rm -rf "$OLD_PGSQL_DIR"
    UPGRADED="1"
    log_msg "run_major_upgrade: 迁移成功。旧数据保留在 ${DATA_OLD}，确认业务正常后可手动删除"
    return 0
}
