#!/bin/sh
# SolunarDesk v2 Self-Hosted Server Installer & Manager
# Supports: Alpine Linux (OpenRC), Debian/Ubuntu, RHEL/CentOS/Rocky/Alma/Fedora, Arch, openSUSE (systemd)
# Strict POSIX sh (no bashisms) for BusyBox ash / dash / bash compatibility.

set -eu

INSTALL_DIR="/opt/solunar"
BIN_DEST="/usr/local/bin/solunar-server"
ENV_FILE="${INSTALL_DIR}/solunar-server.env"
STATE_FILE="${INSTALL_DIR}/deploy.conf"
OWNERS_FILE="${INSTALL_DIR}/signal-owners.tsv"
CADDY_FILE="${INSTALL_DIR}/Caddyfile"
CADDY_DATA_DIR="/var/lib/solunar-caddy"
CADDY_CONFIG_DIR="/etc/solunar-caddy"
LOG_DIR="/var/log/solunar"
SERVICE_NAME="solunar-server"
CADDY_SERVICE="solunar-caddy"
CADDY_FALLBACK_VER="2.11.9"
URI_SEP="://"

# Defaults
LANG_CODE="zh"
ACTION=""
NON_INTERACTIVE=0
ARG_MODE=""
ARG_HOST=""
ARG_TRANSPORT=""
ARG_SIGNAL_PORT=""
ARG_RELAY_PORT=""
ARG_STUN_PORT=""
ARG_SIGNAL_SECRET=""
ARG_SIGNAL_SECRET_SET=0
ARG_SECRET=""
ARG_BIN=""

# Runtime state
INIT_SYS="unknown"
DISTRO_ID="unknown"
ARCH_RAW=""
ARCH_NORM=""
ROLE="signal+relay"
PUBLIC_HOST=""
TRANSPORT="direct" # caddy | proxy | direct
SIGNAL_PORT="21126"
RELAY_PORT="21127"
STUN_PORT="3478"
SIGNAL_SECRET=""
RELAY_SECRET=""
CADDY_BIN=""

# ---------------------------------------------------------------------------
# Logging & i18n helpers
# ---------------------------------------------------------------------------
msg() {
    if [ "${LANG_CODE}" = "en" ]; then
        printf '%s\n' "$1"
    else
        printf '%s\n' "$2"
    fi
}

info() {
    printf '[INFO] '
    msg "$1" "$2"
}

warn() {
    printf '[WARN] ' >&2
    if [ "${LANG_CODE}" = "en" ]; then
        printf '%s\n' "$1" >&2
    else
        printf '%s\n' "$2" >&2
    fi
}

die() {
    printf '[ERROR] ' >&2
    if [ "${LANG_CODE}" = "en" ]; then
        printf '%s\n' "$1" >&2
    else
        printf '%s\n' "$2" >&2
    fi
    exit 1
}

prompt_read() {
    # $1: en prompt, $2: zh prompt, $3: default value
    _pr_en="$1"
    _pr_zh="$2"
    _pr_def="${3:-}"
    if [ "${NON_INTERACTIVE}" = "1" ]; then
        REPLY="${_pr_def}"
        return 0
    fi
    if [ "${LANG_CODE}" = "en" ]; then
        if [ -n "${_pr_def}" ]; then
            printf '%s [%s]: ' "${_pr_en}" "${_pr_def}"
        else
            printf '%s: ' "${_pr_en}"
        fi
    else
        if [ -n "${_pr_def}" ]; then
            printf '%s [%s]: ' "${_pr_zh}" "${_pr_def}"
        else
            printf '%s: ' "${_pr_zh}"
        fi
    fi
    if ! IFS= read -r REPLY; then
        REPLY="${_pr_def}"
    fi
    if [ -z "${REPLY}" ]; then
        REPLY="${_pr_def}"
    fi
}

# ---------------------------------------------------------------------------
# System detection
# ---------------------------------------------------------------------------
require_root() {
    if [ "$(id -u)" -ne 0 ]; then
        die "Please run as root (e.g. sudo sh $0)." "请使用 root 权限运行（例如 sudo sh $0）。"
    fi
}

detect_system() {
    ARCH_RAW="$(uname -m)"
    case "${ARCH_RAW}" in
        x86_64|amd64) ARCH_NORM="amd64" ;;
        aarch64|arm64) ARCH_NORM="arm64" ;;
        *) die "Unsupported architecture: ${ARCH_RAW}" "不支持的 CPU 架构：${ARCH_RAW}" ;;
    esac

    if [ -r /etc/os-release ]; then
        # shellcheck disable=SC1091
        . /etc/os-release || true
        DISTRO_ID="${ID:-unknown}"
    fi

    if [ -d /run/systemd/system ] && command -v systemctl >/dev/null 2>&1; then
        INIT_SYS="systemd"
    elif command -v rc-service >/dev/null 2>&1 && command -v rc-update >/dev/null 2>&1; then
        INIT_SYS="openrc"
    else
        die "Unsupported init system (requires systemd or OpenRC)." "不支持的系统服务管理器（需要 systemd 或 OpenRC）。"
    fi
}

is_ip_addr() {
    case "$1" in
        *:*) return 0 ;;
    esac
    echo "$1" | grep -Eq '^[0-9]{1,3}(\.[0-9]{1,3}){3}$'
}

is_valid_port() {
    case "$1" in
        ''|*[!0-9]*) return 1 ;;
    esac
    [ "$1" -ge 1 ] && [ "$1" -le 65535 ]
}

port_in_use_tcp() {
    _p="$1"
    if command -v ss >/dev/null 2>&1; then
        ss -ltn 2>/dev/null | awk '{print $4}' | grep -Eq "(^|:)${_p}$" && return 0
        return 1
    fi
    if command -v netstat >/dev/null 2>&1; then
        netstat -ltn 2>/dev/null | awk '{print $4}' | grep -Eq "(^|:)${_p}$" && return 0
        return 1
    fi
    return 1
}

port_in_use_udp() {
    _p="$1"
    if command -v ss >/dev/null 2>&1; then
        ss -lun 2>/dev/null | awk '{print $4}' | grep -Eq "(^|:)${_p}$" && return 0
        return 1
    fi
    if command -v netstat >/dev/null 2>&1; then
        netstat -lun 2>/dev/null | awk '{print $4}' | grep -Eq "(^|:)${_p}$" && return 0
        return 1
    fi
    return 1
}

pick_free_tcp_port() {
    _p="$1"
    while port_in_use_tcp "${_p}"; do
        _p=$((_p + 1))
        if [ "${_p}" -gt 65000 ]; then
            printf '%s' "$1"
            return 0
        fi
    done
    printf '%s' "${_p}"
}

pick_free_udp_port() {
    _p="$1"
    while port_in_use_udp "${_p}"; do
        _p=$((_p + 1))
        if [ "${_p}" -gt 65000 ]; then
            printf '%s' "$1"
            return 0
        fi
    done
    printf '%s' "${_p}"
}

detect_local_ip() {
    _ip=""
    if command -v ip >/dev/null 2>&1; then
        _ip="$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src") {print $(i+1); exit}}' || true)"
    fi
    if [ -z "${_ip}" ] && command -v hostname >/dev/null 2>&1; then
        _ip="$(hostname -i 2>/dev/null | awk '{print $1}' || true)"
    fi
    case "${_ip}" in
        ""|127.*) _ip="" ;;
    esac
    printf '%s' "${_ip}"
}

generate_secret() {
    if command -v openssl >/dev/null 2>&1; then
        openssl rand -hex 32
        return 0
    fi
    if [ -r /dev/urandom ]; then
        od -An -N32 -tx1 /dev/urandom | tr -d ' \n'
        printf '\n'
        return 0
    fi
    date +%s%N | sha256sum | awk '{print $1}'
}

has_signal() {
    case "${ROLE}" in
        signal|signal+relay|all) return 0 ;;
        *) return 1 ;;
    esac
}

has_relay() {
    case "${ROLE}" in
        relay|signal+relay|all) return 0 ;;
        *) return 1 ;;
    esac
}

has_stun() {
    [ "${ROLE}" = "all" ]
}

# ---------------------------------------------------------------------------
# Service lifecycle helpers (systemd + OpenRC)
# ---------------------------------------------------------------------------
stop_and_remove_service() {
    _svc="$1"
    if [ "${INIT_SYS}" = "systemd" ]; then
        systemctl stop "${_svc}" 2>/dev/null || true
        systemctl disable "${_svc}" 2>/dev/null || true
        rm -f "/etc/systemd/system/${_svc}.service"
        systemctl daemon-reload 2>/dev/null || true
    elif [ "${INIT_SYS}" = "openrc" ]; then
        rc-service "${_svc}" stop 2>/dev/null || true
        rc-update del "${_svc}" default 2>/dev/null || true
        rm -f "/etc/init.d/${_svc}"
    fi
}

cleanup_legacy_services() {
    for _old in solunar-signal-v2 solunar-relay-v2 solunar-stun solunar-server solunar-caddy; do
        stop_and_remove_service "${_old}"
    done
}

start_and_enable_service() {
    _svc="$1"
    if [ "${INIT_SYS}" = "systemd" ]; then
        systemctl daemon-reload
        systemctl enable "${_svc}" >/dev/null 2>&1 || true
        systemctl restart "${_svc}"
    elif [ "${INIT_SYS}" = "openrc" ]; then
        rc-update add "${_svc}" default >/dev/null 2>&1 || true
        rc-service "${_svc}" restart
    fi
}

service_is_active() {
    _svc="$1"
    if [ "${INIT_SYS}" = "systemd" ]; then
        systemctl is-active --quiet "${_svc}" 2>/dev/null
    elif [ "${INIT_SYS}" = "openrc" ]; then
        rc-service "${_svc}" status >/dev/null 2>&1
    else
        return 1
    fi
}

# ---------------------------------------------------------------------------
# Caddy locator & universal installer
# ---------------------------------------------------------------------------
find_caddy_bin() {
    if [ -x /usr/local/bin/caddy ]; then
        printf '/usr/local/bin/caddy'
        return 0
    fi
    if command -v caddy >/dev/null 2>&1; then
        command -v caddy
        return 0
    fi
    return 1
}

download_file() {
    _url="$1"
    _out="$2"
    if command -v curl >/dev/null 2>&1; then
        curl -fSL --connect-timeout 15 --max-time 180 -o "${_out}" "${_url}"
        return $?
    fi
    if command -v wget >/dev/null 2>&1; then
        wget -q -T 30 -O "${_out}" "${_url}"
        return $?
    fi
    return 1
}

install_caddy() {
    if CADDY_BIN="$(find_caddy_bin)"; then
        info "Found existing Caddy binary: ${CADDY_BIN}" "检测到已安装的 Caddy：${CADDY_BIN}"
        return 0
    fi

    info "Installing Caddy for automatic 443 WSS TLS..." "正在安装 Caddy 以启用 443 端口自动 HTTPS/WSS 证书..."

    _had_default_caddy=0
    if [ -f /etc/systemd/system/caddy.service ] || [ -f /lib/systemd/system/caddy.service ] || [ -f /usr/lib/systemd/system/caddy.service ] || [ -f /etc/init.d/caddy ]; then
        _had_default_caddy=1
    fi

    # 1. Try clean native distro package managers first (avoid fragile third-party GPG repos)
    case "${DISTRO_ID}" in
        alpine)
            if command -v apk >/dev/null 2>&1; then
                apk add --no-cache caddy >/dev/null 2>&1 || true
            fi
            ;;
        arch|manjaro)
            if command -v pacman >/dev/null 2>&1; then
                pacman -Sy --noconfirm caddy >/dev/null 2>&1 || true
            fi
            ;;
        fedora)
            if command -v dnf >/dev/null 2>&1; then
                dnf install -y caddy >/dev/null 2>&1 || true
            fi
            ;;
        debian|ubuntu)
            if command -v apt-get >/dev/null 2>&1; then
                apt-get update -qq >/dev/null 2>&1 && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq caddy >/dev/null 2>&1 || true
            fi
            ;;
    esac

    if CADDY_BIN="$(find_caddy_bin)"; then
        # Disable freshly installed distro default caddy unit so it doesn't compete for 80/443
        if [ "${_had_default_caddy}" -eq 0 ]; then
            if [ "${INIT_SYS}" = "systemd" ]; then
                systemctl stop caddy >/dev/null 2>&1 || true
                systemctl disable caddy >/dev/null 2>&1 || true
            elif [ "${INIT_SYS}" = "openrc" ]; then
                rc-service caddy stop >/dev/null 2>&1 || true
                rc-update del caddy default >/dev/null 2>&1 || true
            fi
        fi
        info "Installed Caddy via system package manager: ${CADDY_BIN}" "已通过系统包管理器安装 Caddy：${CADDY_BIN}"
        return 0
    fi

    # 2. Universal static release binary fallback (works on all Linux distros)
    _tmp_dir="$(mktemp -d)"
    _tgz="${_tmp_dir}/caddy.tar.gz"
    _url="https${URI_SEP}github.com/caddyserver/caddy/releases/download/v${CADDY_FALLBACK_VER}/caddy_${CADDY_FALLBACK_VER}_linux_${ARCH_NORM}.tar.gz"
    info "Downloading official static Caddy v${CADDY_FALLBACK_VER} (${ARCH_NORM})..." "正在下载官方静态版 Caddy v${CADDY_FALLBACK_VER}（${ARCH_NORM}）..."
    if download_file "${_url}" "${_tgz}" && tar -xzf "${_tgz}" -C "${_tmp_dir}" caddy 2>/dev/null; then
        install -m 0755 "${_tmp_dir}/caddy" /usr/local/bin/caddy 2>/dev/null || {
            cp "${_tmp_dir}/caddy" /usr/local/bin/caddy
            chmod 0755 /usr/local/bin/caddy
        }
        rm -rf "${_tmp_dir}"
        CADDY_BIN="/usr/local/bin/caddy"
        info "Installed static Caddy to ${CADDY_BIN}" "已安装静态版 Caddy 到 ${CADDY_BIN}"
        return 0
    fi
    rm -rf "${_tmp_dir}"

    die "Failed to install Caddy. Install Caddy manually or re-run with --transport proxy / --transport direct." \
        "Caddy 安装失败。请检查网络后重试，或改用 --transport proxy（接入现有反代）/ --transport direct（直连模式）。"
}

# ---------------------------------------------------------------------------
# Binary discovery
# ---------------------------------------------------------------------------
locate_and_install_binary() {
    _script_dir="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
    _src=""

    if [ -n "${ARG_BIN}" ] && [ -f "${ARG_BIN}" ]; then
        _src="${ARG_BIN}"
    elif [ -f "${_script_dir}/solunar-server" ]; then
        _src="${_script_dir}/solunar-server"
    elif [ -f "./solunar-server" ]; then
        _src="./solunar-server"
    elif [ -x "${BIN_DEST}" ]; then
        info "Reusing installed binary at ${BIN_DEST}" "复用已安装的程序：${BIN_DEST}"
        return 0
    fi

    if [ -z "${_src}" ]; then
        die "solunar-server binary not found next to this script or at ${BIN_DEST}." \
            "未在脚本同目录或 ${BIN_DEST} 找到 solunar-server 二进制文件，请先将其放到当前目录再运行。"
    fi

    cp "${_src}" "${BIN_DEST}.new"
    chmod 0755 "${BIN_DEST}.new"
    mv "${BIN_DEST}.new" "${BIN_DEST}"
    info "Installed solunar-server to ${BIN_DEST}" "已安装 solunar-server 到 ${BIN_DEST}"
}

# ---------------------------------------------------------------------------
# Load & Save state
# ---------------------------------------------------------------------------
load_state() {
    if [ -r "${STATE_FILE}" ]; then
        # shellcheck disable=SC1090
        . "${STATE_FILE}" || true
    fi
    if [ -z "${SIGNAL_SECRET}" ] && [ -r "${ENV_FILE}" ]; then
        _ssec="$(awk -F= '/^SOLUNAR_SIGNAL_SECRET=/{sub(/^[^=]*=/,""); print; exit}' "${ENV_FILE}" || true)"
        if [ -n "${_ssec}" ]; then
            SIGNAL_SECRET="${_ssec}"
        fi
    fi
    if [ -z "${RELAY_SECRET}" ] && [ -r "${ENV_FILE}" ]; then
        _sec="$(awk -F= '/^SOLUNAR_RELAY_SECRET=/{sub(/^[^=]*=/,""); print; exit}' "${ENV_FILE}" || true)"
        if [ -n "${_sec}" ]; then
            RELAY_SECRET="${_sec}"
        fi
    fi
}

save_state() {
    mkdir -p "${INSTALL_DIR}" "${LOG_DIR}"
    chmod 0700 "${INSTALL_DIR}"
    cat > "${STATE_FILE}" <<EOF
LANG_CODE='${LANG_CODE}'
ROLE='${ROLE}'
PUBLIC_HOST='${PUBLIC_HOST}'
TRANSPORT='${TRANSPORT}'
SIGNAL_PORT='${SIGNAL_PORT}'
RELAY_PORT='${RELAY_PORT}'
STUN_PORT='${STUN_PORT}'
EOF
    chmod 0600 "${STATE_FILE}"
}

# ---------------------------------------------------------------------------
# Generate env file, Caddyfile, and init services
# ---------------------------------------------------------------------------
write_env_and_service() {
    mkdir -p "${INSTALL_DIR}" "${LOG_DIR}"
    chmod 0700 "${INSTALL_DIR}"

    _bind_host="0.0.0.0"
    if [ "${TRANSPORT}" = "caddy" ] || [ "${TRANSPORT}" = "proxy" ]; then
        _bind_host="127.0.0.1"
    fi

    _sig_listen="${_bind_host}:${SIGNAL_PORT}"
    _rel_listen="${_bind_host}:${RELAY_PORT}"
    _stun_listen="0.0.0.0:${STUN_PORT}"

    cat > "${ENV_FILE}" <<EOF
SOLUNAR_MODE=${ROLE}
SOLUNAR_SIGNAL_BIND=${_sig_listen}
SOLUNAR_SIGNAL_SECRET=${SIGNAL_SECRET}
SOLUNAR_SIGNAL_OWNERS_PATH=${OWNERS_FILE}
SOLUNAR_RELAY_BIND=${_rel_listen}
SOLUNAR_RELAY_SECRET=${RELAY_SECRET}
SOLUNAR_RELAY_MAX_SESSIONS=256
SOLUNAR_STUN_BIND=${_stun_listen}
EOF
    chmod 0600 "${ENV_FILE}"

    _exec_args="--mode ${ROLE}"
    if has_signal; then
        _exec_args="${_exec_args} --signal-bind ${_sig_listen}"
    fi
    if has_relay; then
        _exec_args="${_exec_args} --relay-bind ${_rel_listen}"
    fi
    if has_stun; then
        _exec_args="${_exec_args} --stun-bind ${_stun_listen}"
    fi

    if [ "${INIT_SYS}" = "systemd" ]; then
        cat > "/etc/systemd/system/${SERVICE_NAME}.service" <<EOF
[Unit]
Description=SolunarDesk v2 Server (${ROLE})
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
EnvironmentFile=${ENV_FILE}
ExecStart=${BIN_DEST} ${_exec_args}
Restart=always
RestartSec=3
LimitNOFILE=65536
WorkingDirectory=${INSTALL_DIR}

[Install]
WantedBy=multi-user.target
EOF
    else
        cat > "/etc/init.d/${SERVICE_NAME}" <<EOF
#!/sbin/openrc-run

name="solunar-server"
description="SolunarDesk v2 Server (${ROLE})"
command="${BIN_DEST}"
command_args="${_exec_args}"
command_background="yes"
pidfile="/run/\${RC_SVCNAME}.pid"
directory="${INSTALL_DIR}"
output_log="${LOG_DIR}/solunar-server.log"
error_log="${LOG_DIR}/solunar-server.err.log"
rc_ulimit="-n 65536"

depend() {
    need net
    after firewall
}

start_pre() {
    mkdir -p "${INSTALL_DIR}" "${LOG_DIR}"
    if [ -r "${ENV_FILE}" ]; then
        set -a
        . "${ENV_FILE}"
        set +a
    fi
}
EOF
        chmod 0755 "/etc/init.d/${SERVICE_NAME}"
    fi

    start_and_enable_service "${SERVICE_NAME}"
}

write_caddy_and_service() {
    if [ "${TRANSPORT}" != "caddy" ]; then
        return 0
    fi

    install_caddy
    mkdir -p "${CADDY_DATA_DIR}" "${CADDY_CONFIG_DIR}" "${LOG_DIR}"

    if has_signal && has_relay; then
        cat > "${CADDY_FILE}" <<EOF
{
    admin off
}

${PUBLIC_HOST} {
    @relay path /relay /relay/*
    handle @relay {
        reverse_proxy 127.0.0.1:${RELAY_PORT}
    }
    handle {
        reverse_proxy 127.0.0.1:${SIGNAL_PORT}
    }
}
EOF
    elif has_signal; then
        cat > "${CADDY_FILE}" <<EOF
{
    admin off
}

${PUBLIC_HOST} {
    reverse_proxy 127.0.0.1:${SIGNAL_PORT}
}
EOF
    elif has_relay; then
        cat > "${CADDY_FILE}" <<EOF
{
    admin off
}

${PUBLIC_HOST} {
    reverse_proxy 127.0.0.1:${RELAY_PORT}
}
EOF
    fi
    chmod 0644 "${CADDY_FILE}"

    if [ "${INIT_SYS}" = "systemd" ]; then
        cat > "/etc/systemd/system/${CADDY_SERVICE}.service" <<EOF
[Unit]
Description=SolunarDesk Isolated Caddy TLS Proxy
After=network-online.target ${SERVICE_NAME}.service
Wants=network-online.target

[Service]
Type=simple
Environment=XDG_DATA_HOME=${CADDY_DATA_DIR}
Environment=XDG_CONFIG_HOME=${CADDY_CONFIG_DIR}
ExecStart=${CADDY_BIN} run --config ${CADDY_FILE} --adapter caddyfile
ExecReload=${CADDY_BIN} reload --config ${CADDY_FILE} --adapter caddyfile
Restart=always
RestartSec=3
LimitNOFILE=65536
AmbientCapabilities=CAP_NET_BIND_SERVICE

[Install]
WantedBy=multi-user.target
EOF
    else
        cat > "/etc/init.d/${CADDY_SERVICE}" <<EOF
#!/sbin/openrc-run

name="solunar-caddy"
description="SolunarDesk Isolated Caddy TLS Proxy"
command="${CADDY_BIN}"
command_args="run --config ${CADDY_FILE} --adapter caddyfile"
command_background="yes"
pidfile="/run/\${RC_SVCNAME}.pid"
output_log="${LOG_DIR}/solunar-caddy.log"
error_log="${LOG_DIR}/solunar-caddy.err.log"
rc_ulimit="-n 65536"

depend() {
    need net
    after ${SERVICE_NAME}
}

start_pre() {
    mkdir -p "${CADDY_DATA_DIR}" "${CADDY_CONFIG_DIR}" "${LOG_DIR}"
    export XDG_DATA_HOME="${CADDY_DATA_DIR}"
    export XDG_CONFIG_HOME="${CADDY_CONFIG_DIR}"
}
EOF
        chmod 0755 "/etc/init.d/${CADDY_SERVICE}"
    fi

    start_and_enable_service "${CADDY_SERVICE}"
}

# ---------------------------------------------------------------------------
# Summary & client configuration output
# ---------------------------------------------------------------------------
compute_client_endpoints() {
    CLIENT_SIGNAL=""
    CLIENT_SIGNAL_KEY=""
    CLIENT_RELAY=""
    CLIENT_KEY=""

    if has_signal; then
        if [ "${TRANSPORT}" = "caddy" ] || [ "${TRANSPORT}" = "proxy" ]; then
            CLIENT_SIGNAL="wss${URI_SEP}${PUBLIC_HOST}/v2"
        else
            CLIENT_SIGNAL="ws${URI_SEP}${PUBLIC_HOST}:${SIGNAL_PORT}/v2"
        fi
        CLIENT_SIGNAL_KEY="${SIGNAL_SECRET}"
    fi

    if has_relay; then
        if [ "${TRANSPORT}" = "caddy" ] || [ "${TRANSPORT}" = "proxy" ]; then
            CLIENT_RELAY="wss${URI_SEP}${PUBLIC_HOST}/relay"
        else
            CLIENT_RELAY="ws${URI_SEP}${PUBLIC_HOST}:${RELAY_PORT}/relay"
        fi
        CLIENT_KEY="${RELAY_SECRET}"
    fi
}

print_proxy_snippets() {
    if [ "${TRANSPORT}" != "proxy" ]; then
        return 0
    fi

    printf '\n'
    msg "=== Reverse Proxy Snippets (paste into your existing Nginx or Caddy) ===" \
        "=== 反向代理配置片段（粘贴到现有 Nginx 或 Caddy 中） ==="
    printf '\n# Nginx:\n'
    if has_signal; then
        cat <<EOF
location /v2 {
    proxy_pass http${URI_SEP}127.0.0.1:${SIGNAL_PORT};
    proxy_http_version 1.1;
    proxy_set_header Upgrade \$http_upgrade;
    proxy_set_header Connection "upgrade";
    proxy_set_header Host \$host;
    proxy_read_timeout 3600s;
    proxy_send_timeout 3600s;
}
EOF
    fi
    if has_relay; then
        cat <<EOF
location /relay {
    proxy_pass http${URI_SEP}127.0.0.1:${RELAY_PORT};
    proxy_http_version 1.1;
    proxy_set_header Upgrade \$http_upgrade;
    proxy_set_header Connection "upgrade";
    proxy_set_header Host \$host;
    proxy_read_timeout 3600s;
    proxy_send_timeout 3600s;
}
EOF
    fi

    printf '\n# Caddy:\n'
    if has_signal && has_relay; then
        cat <<EOF
${PUBLIC_HOST} {
    @relay path /relay /relay/*
    handle @relay {
        reverse_proxy 127.0.0.1:${RELAY_PORT}
    }
    handle /v2* {
        reverse_proxy 127.0.0.1:${SIGNAL_PORT}
    }
}
EOF
    elif has_signal; then
        cat <<EOF
${PUBLIC_HOST} {
    handle /v2* {
        reverse_proxy 127.0.0.1:${SIGNAL_PORT}
    }
}
EOF
    elif has_relay; then
        cat <<EOF
${PUBLIC_HOST} {
    handle /relay* {
        reverse_proxy 127.0.0.1:${RELAY_PORT}
    }
}
EOF
    fi
}

print_summary() {
    compute_client_endpoints

    printf '\n=================================================================\n'
    msg "SolunarDesk v2 Server Deployment Summary" "SolunarDesk v2 服务端部署信息"
    printf '=================================================================\n'
    printf 'Role / 模式        : %s\n' "${ROLE}"
    printf 'Init / 服务管理    : %s (%s / %s)\n' "${INIT_SYS}" "${DISTRO_ID}" "${ARCH_RAW}"
    printf 'Transport / 传输   : %s\n' "${TRANSPORT}"
    if service_is_active "${SERVICE_NAME}"; then
        printf 'solunar-server     : RUNNING\n'
    else
        printf 'solunar-server     : STOPPED (check %s)\n' "${LOG_DIR}/solunar-server.err.log"
    fi
    if [ "${TRANSPORT}" = "caddy" ]; then
        if service_is_active "${CADDY_SERVICE}"; then
            printf 'solunar-caddy      : RUNNING (HTTPS/WSS 443)\n'
        else
            printf 'solunar-caddy      : STOPPED (check %s)\n' "${LOG_DIR}/solunar-caddy.err.log"
        fi
    fi

    printf '\n'
    msg "--- SolunarDesk Client Settings (Settings -> Network, 4 fields) ---" \
        "--- 客户端填写方式（设置 -> 网络，对应界面 4 行输入框） ---"
    if [ -n "${CLIENT_SIGNAL}" ]; then
        printf '1. Signal Server (Signal 服务器) : %s\n' "${CLIENT_SIGNAL}"
    else
        printf '1. Signal Server (Signal 服务器) : (%s)\n' "$(msg 'keep default or your own Signal server' '保持默认或填你自己的信令服务器')"
    fi
    if [ -n "${CLIENT_SIGNAL_KEY}" ]; then
        printf '2. Signal Key                    : %s\n' "${CLIENT_SIGNAL_KEY}"
    else
        printf '2. Signal Key                    : (%s)\n' "$(msg 'leave empty' '留空')"
    fi
    if [ -n "${CLIENT_RELAY}" ]; then
        printf '3. Relay Server (Relay 服务器)   : %s\n' "${CLIENT_RELAY}"
    else
        printf '3. Relay Server (Relay 服务器)   : (%s)\n' "$(msg 'leave empty for direct P2P only' '留空（纯 P2P 直连）')"
    fi
    if [ -n "${CLIENT_KEY}" ]; then
        printf '4. Relay Key                     : %s\n' "${CLIENT_KEY}"
    else
        printf '4. Relay Key                     : (%s)\n' "$(msg 'leave empty' '留空')"
    fi

    printf '\n'
    msg "--- One-Click Client Import JSON ---" "--- 客户端一键导入 JSON ---"
    printf '{"signal_server":"%s","signal_key":"%s","relay_server":"%s","relay_key":"%s"}\n' \
        "${CLIENT_SIGNAL}" "${CLIENT_SIGNAL_KEY}" "${CLIENT_RELAY}" "${CLIENT_KEY}"

    printf '\n'
    msg "--- Firewall Ports to Open ---" "--- 防火墙 / 安全组需放行端口 ---"
    if [ "${TRANSPORT}" = "caddy" ]; then
        printf '  TCP 443 (WSS) + TCP 80 (Let'\''s Encrypt ACME)\n'
    elif [ "${TRANSPORT}" = "proxy" ]; then
        printf '  TCP 443 (handled by your existing reverse proxy)\n'
    else
        if has_signal; then
            printf '  TCP %s (Signal v2 WS/TCP)\n' "${SIGNAL_PORT}"
        fi
        if has_relay; then
            printf '  TCP %s (Relay v2 WS/TCP)\n' "${RELAY_PORT}"
        fi
    fi
    if has_stun; then
        printf '  UDP %s (RFC 5389 STUN)\n' "${STUN_PORT}"
    fi

    print_proxy_snippets
    printf '=================================================================\n'
}

# ---------------------------------------------------------------------------
# Interactive / Flag-driven Install Flow
# ---------------------------------------------------------------------------
run_install() {
    load_state

    # 1. Role selection
    if [ -n "${ARG_MODE}" ]; then
        ROLE="${ARG_MODE}"
    elif [ "${NON_INTERACTIVE}" != "1" ]; then
        printf '\n'
        msg "Select deployment role:" "请选择要部署的服务角色："
        msg "  1) Signal v2 only        (P2P signaling & online status only)" \
            "  1) 仅 Signal v2          （只做信令与在线状态，纯 P2P 直连）"
        msg "  2) Relay v2 only         (Private authenticated fallback relay only)" \
            "  2) 仅 Relay v2           （只做私有加密中继，配合官方或自建信令）"
        msg "  3) Signal + Relay        (Recommended: complete self-hosted stack)" \
            "  3) Signal + Relay        （推荐：完整自建信令 + 中继）"
        msg "  4) All-in-One            (Signal + Relay + RFC 5389 STUN)" \
            "  4) 全家桶 All-in-One     （Signal + Relay + STUN 节点）"
        _def_choice="3"
        case "${ROLE}" in
            signal) _def_choice="1" ;;
            relay) _def_choice="2" ;;
            signal+relay) _def_choice="3" ;;
            all) _def_choice="4" ;;
        esac
        prompt_read "Choose role [1-4]" "请输入序号 [1-4]" "${_def_choice}"
        case "${REPLY}" in
            1) ROLE="signal" ;;
            2) ROLE="relay" ;;
            3) ROLE="signal+relay" ;;
            4) ROLE="all" ;;
            *) die "Invalid role choice: ${REPLY}" "无效选项：${REPLY}" ;;
        esac
    fi

    case "${ROLE}" in
        signal|relay|signal+relay|all) ;;
        *) die "Invalid --mode: ${ROLE} (expected signal|relay|signal+relay|all)" "无效的 --mode：${ROLE}" ;;
    esac

    # 2. Stop old services before probing ports so previous ports are released cleanly
    cleanup_legacy_services

    # 3. Public domain or IP
    if [ -n "${ARG_HOST}" ]; then
        PUBLIC_HOST="${ARG_HOST}"
    else
        _def_host="${PUBLIC_HOST}"
        if [ -z "${_def_host}" ]; then
            _def_host="$(detect_local_ip)"
        fi
        prompt_read "Public domain (recommended for 443 WSS) or VPS IP" \
            "请输入绑定到本机的域名（推荐，可走 443 WSS）或公网 IP" "${_def_host}"
        PUBLIC_HOST="${REPLY}"
    fi
    if [ -z "${PUBLIC_HOST}" ]; then
        die "Public domain or IP cannot be empty." "域名或公网 IP 不能为空。"
    fi

    # 4. Transport mode (caddy 443 WSS / existing reverse proxy / direct ws+tcp)
    if [ -n "${ARG_TRANSPORT}" ]; then
        TRANSPORT="${ARG_TRANSPORT}"
    elif is_ip_addr "${PUBLIC_HOST}"; then
        TRANSPORT="direct"
        info "Detected IP address (${PUBLIC_HOST}); using direct WS/TCP mode (no TLS cert)." \
            "检测到输入为 IP 地址（${PUBLIC_HOST}），自动使用直连 WS/TCP 模式。"
    elif [ "${NON_INTERACTIVE}" = "1" ]; then
        if port_in_use_tcp 443; then
            TRANSPORT="proxy"
        else
            TRANSPORT="caddy"
        fi
    else
        printf '\n'
        if port_in_use_tcp 443; then
            warn "Port 443 is already in use by another web server." "检测到 443 端口已被其他服务占用。"
            msg "Select transport mode:" "请选择接入方式："
            msg "  1) Behind existing reverse proxy (Nginx/Caddy on 443, prints config)" \
                "  1) 接入现有反向代理（推荐：绑定 127.0.0.1 并输出 Nginx/Caddy 配置）"
            msg "  2) Direct WS/TCP without TLS" \
                "  2) 直连 WS/TCP（不走 443 TLS）"
            prompt_read "Choose transport [1-2]" "请输入序号 [1-2]" "1"
            case "${REPLY}" in
                1) TRANSPORT="proxy" ;;
                2) TRANSPORT="direct" ;;
                *) die "Invalid transport choice: ${REPLY}" "无效选项：${REPLY}" ;;
            esac
        else
            msg "Select transport mode:" "请选择传输方式："
            msg "  1) Automatic 443 WSS via isolated Caddy (Recommended)" \
                "  1) 自动 443 WSS（推荐：独立 Caddy 自动申请并续签 TLS 证书）"
            msg "  2) Behind existing reverse proxy (prints Nginx/Caddy snippet)" \
                "  2) 接入现有反向代理（绑定 127.0.0.1，手动配置反代）"
            msg "  3) Direct WS/TCP without TLS" \
                "  3) 直连 WS/TCP（不走 443 TLS）"
            prompt_read "Choose transport [1-3]" "请输入序号 [1-3]" "1"
            case "${REPLY}" in
                1) TRANSPORT="caddy" ;;
                2) TRANSPORT="proxy" ;;
                3) TRANSPORT="direct" ;;
                *) die "Invalid transport choice: ${REPLY}" "无效选项：${REPLY}" ;;
            esac
        fi
    fi

    case "${TRANSPORT}" in
        caddy|proxy|direct) ;;
        *) die "Invalid --transport: ${TRANSPORT} (expected caddy|proxy|direct)" "无效的 --transport：${TRANSPORT}" ;;
    esac

    # 5. Ports
    if has_signal; then
        if [ -n "${ARG_SIGNAL_PORT}" ]; then
            SIGNAL_PORT="${ARG_SIGNAL_PORT}"
        else
            _def_sig="$(pick_free_tcp_port "${SIGNAL_PORT:-21126}")"
            prompt_read "Signal v2 TCP listen port" "Signal v2 监听端口（TCP）" "${_def_sig}"
            SIGNAL_PORT="${REPLY}"
        fi
        is_valid_port "${SIGNAL_PORT}" || die "Invalid Signal port: ${SIGNAL_PORT}" "无效的 Signal 端口：${SIGNAL_PORT}"
    fi

    if has_relay; then
        if [ -n "${ARG_RELAY_PORT}" ]; then
            RELAY_PORT="${ARG_RELAY_PORT}"
        else
            _def_rel="$(pick_free_tcp_port "${RELAY_PORT:-21127}")"
            if has_signal && [ "${_def_rel}" = "${SIGNAL_PORT}" ]; then
                _def_rel="$(pick_free_tcp_port "$((SIGNAL_PORT + 1))")"
            fi
            prompt_read "Relay v2 TCP listen port" "Relay v2 监听端口（TCP）" "${_def_rel}"
            RELAY_PORT="${REPLY}"
        fi
        is_valid_port "${RELAY_PORT}" || die "Invalid Relay port: ${RELAY_PORT}" "无效的 Relay 端口：${RELAY_PORT}"
        if has_signal && [ "${RELAY_PORT}" = "${SIGNAL_PORT}" ]; then
            die "Relay port cannot be identical to Signal port." "Relay 端口不能与 Signal 端口相同。"
        fi
    fi

    if has_stun; then
        if [ -n "${ARG_STUN_PORT}" ]; then
            STUN_PORT="${ARG_STUN_PORT}"
        else
            _def_stun="$(pick_free_udp_port "${STUN_PORT:-3478}")"
            prompt_read "STUN UDP listen port" "STUN 监听端口（UDP）" "${_def_stun}"
            STUN_PORT="${REPLY}"
        fi
        is_valid_port "${STUN_PORT}" || die "Invalid STUN port: ${STUN_PORT}" "无效的 STUN 端口：${STUN_PORT}"
    fi

    # 6. Signal Key & Relay Key
    if has_signal; then
        if [ "${ARG_SIGNAL_SECRET_SET}" = "1" ]; then
            case "${ARG_SIGNAL_SECRET}" in
                none|NONE) SIGNAL_SECRET="" ;;
                *) SIGNAL_SECRET="${ARG_SIGNAL_SECRET}" ;;
            esac
        elif [ "${NON_INTERACTIVE}" = "1" ]; then
            if [ -z "${SIGNAL_SECRET}" ]; then
                SIGNAL_SECRET="$(generate_secret)"
            fi
        else
            if [ -n "${SIGNAL_SECRET}" ]; then
                prompt_read "Signal Key (Enter to keep current, 'new' to regenerate, 'none' to disable, or enter custom key)" \
                    "Signal Key（直接回车沿用当前密钥，输入 new 重新生成，输入 none 不设门禁，或直接输入自定义密钥）" ""
            else
                prompt_read "Signal Key (Enter to auto-generate, 'none' to disable, or enter custom key)" \
                    "Signal Key（直接回车自动生成，输入 none 不设门禁，或直接输入自定义密钥）" ""
            fi
            case "${REPLY}" in
                "")
                    if [ -z "${SIGNAL_SECRET}" ]; then
                        SIGNAL_SECRET="$(generate_secret)"
                    fi
                    ;;
                new|NEW)
                    SIGNAL_SECRET="$(generate_secret)"
                    ;;
                none|NONE)
                    SIGNAL_SECRET=""
                    ;;
                *)
                    SIGNAL_SECRET="${REPLY}"
                    ;;
            esac
        fi
    fi

    if has_relay; then
        if [ -n "${ARG_SECRET}" ]; then
            RELAY_SECRET="${ARG_SECRET}"
        elif [ "${NON_INTERACTIVE}" = "1" ]; then
            if [ -z "${RELAY_SECRET}" ]; then
                RELAY_SECRET="$(generate_secret)"
            fi
        else
            if [ -n "${RELAY_SECRET}" ]; then
                prompt_read "Relay Key (Enter to keep current, 'new' to regenerate, or enter custom key)" \
                    "Relay Key（直接回车沿用当前密钥，输入 new 重新生成，或直接输入自定义密钥）" ""
            else
                prompt_read "Relay Key (Enter to auto-generate, or enter custom key)" \
                    "Relay Key（直接回车自动生成，或直接输入自定义密钥）" ""
            fi
            case "${REPLY}" in
                "")
                    if [ -z "${RELAY_SECRET}" ]; then
                        RELAY_SECRET="$(generate_secret)"
                    fi
                    ;;
                new|NEW)
                    RELAY_SECRET="$(generate_secret)"
                    ;;
                *)
                    RELAY_SECRET="${REPLY}"
                    ;;
            esac
        fi
        if [ -z "${RELAY_SECRET}" ]; then
            die "Relay secret cannot be empty." "Relay 认证密钥不能为空。"
        fi
    fi

    # 7. Install binary, self-copy script, configure and start services
    locate_and_install_binary
    save_state

    _self_path="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)/$(basename -- "$0")"
    if [ "${_self_path}" != "${INSTALL_DIR}/install-solunar-server.sh" ] && [ -f "${_self_path}" ]; then
        cp "${_self_path}" "${INSTALL_DIR}/install-solunar-server.sh"
        chmod 0755 "${INSTALL_DIR}/install-solunar-server.sh"
    fi

    write_env_and_service
    write_caddy_and_service

    sleep 1
    print_summary
}

run_status() {
    if [ ! -r "${STATE_FILE}" ]; then
        die "No existing SolunarDesk server installation found in ${INSTALL_DIR}." \
            "未在 ${INSTALL_DIR} 找到已安装的 SolunarDesk 服务端。"
    fi
    load_state
    print_summary
}

run_restart() {
    if [ ! -r "${STATE_FILE}" ]; then
        die "No existing SolunarDesk server installation found in ${INSTALL_DIR}." \
            "未在 ${INSTALL_DIR} 找到已安装的 SolunarDesk 服务端。"
    fi
    load_state
    start_and_enable_service "${SERVICE_NAME}"
    if [ "${TRANSPORT}" = "caddy" ]; then
        start_and_enable_service "${CADDY_SERVICE}"
    fi
    sleep 1
    print_summary
}

run_uninstall() {
    cleanup_legacy_services
    rm -f "${BIN_DEST}"
    if [ "${NON_INTERACTIVE}" = "1" ]; then
        rm -rf "${INSTALL_DIR}" "${CADDY_DATA_DIR}" "${CADDY_CONFIG_DIR}"
    else
        prompt_read "Also delete ${INSTALL_DIR} (owners DB, secret, config)? [y/N]" \
            "是否同时删除 ${INSTALL_DIR}（包含设备绑定库、密钥与配置）？[y/N]" "N"
        case "${REPLY}" in
            y|Y|yes|YES)
                rm -rf "${INSTALL_DIR}" "${CADDY_DATA_DIR}" "${CADDY_CONFIG_DIR}"
                ;;
        esac
    fi
    info "SolunarDesk v2 server uninstalled." "SolunarDesk v2 服务端已卸载。"
}

# ---------------------------------------------------------------------------
# Argument parsing & entrypoint
# ---------------------------------------------------------------------------
parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --install) ACTION="install" ;;
            --status) ACTION="status" ;;
            --restart) ACTION="restart" ;;
            --uninstall) ACTION="uninstall" ;;
            --en) LANG_CODE="en" ;;
            --zh) LANG_CODE="zh" ;;
            -y|--yes) NON_INTERACTIVE=1 ;;
            --mode) shift; ARG_MODE="${1:-}" ;;
            --host) shift; ARG_HOST="${1:-}" ;;
            --transport) shift; ARG_TRANSPORT="${1:-}" ;;
            --signal-port) shift; ARG_SIGNAL_PORT="${1:-}" ;;
            --relay-port) shift; ARG_RELAY_PORT="${1:-}" ;;
            --stun-port) shift; ARG_STUN_PORT="${1:-}" ;;
            --signal-secret) shift; ARG_SIGNAL_SECRET="${1:-}"; ARG_SIGNAL_SECRET_SET=1 ;;
            --secret|--relay-secret) shift; ARG_SECRET="${1:-}" ;;
            --bin) shift; ARG_BIN="${1:-}" ;;
            -h|--help)
                cat <<EOF
Usage: sh $0 [OPTIONS]
  --install                      Install or reconfigure SolunarDesk v2 server
  --status                       Show service status and client configuration
  --restart                      Restart active services
  --uninstall                    Stop and remove services & binary
  --mode <signal|relay|signal+relay|all>
  --host <domain-or-ip>          Public domain (for 443 WSS) or IP
  --transport <caddy|proxy|direct>
  --signal-port <port>           Default: 21126
  --relay-port <port>            Default: 21127
  --stun-port <port>             Default: 3478
  --signal-secret <secret|none>  Optional Signal access key (default: auto-generated; 'none' disables)
  --secret, --relay-secret <key> Relay HMAC secret (Relay Key)
  --bin <path>                   Explicit path to solunar-server binary
  --en / --zh                    UI language
  -y, --yes                      Non-interactive mode
EOF
                exit 0
                ;;
            *)
                die "Unknown option: $1" "未知参数：$1"
                ;;
        esac
        shift
    done
}

main() {
    parse_args "$@"
    require_root
    detect_system

    if [ -n "${ACTION}" ]; then
        case "${ACTION}" in
            install) run_install ;;
            status) run_status ;;
            restart) run_restart ;;
            uninstall) run_uninstall ;;
        esac
        return 0
    fi

    # Interactive language selection only if no existing state and no explicit flag
    if [ "${NON_INTERACTIVE}" != "1" ] && [ ! -r "${STATE_FILE}" ]; then
        printf '1) 简体中文 (默认)\n2) English\n'
        prompt_read "Select language [1-2]" "请选择语言 [1-2]" "1"
        if [ "${REPLY}" = "2" ]; then
            LANG_CODE="en"
        else
            LANG_CODE="zh"
        fi
    elif [ -r "${STATE_FILE}" ]; then
        load_state
    fi

    if [ -r "${STATE_FILE}" ] && [ "${NON_INTERACTIVE}" != "1" ]; then
        printf '\n'
        msg "SolunarDesk v2 server is already installed." "检测到本机已安装 SolunarDesk v2 服务端。"
        msg "  1) Reconfigure / Redeploy / Switch role" "  1) 重新配置 / 切换角色 / 重装"
        msg "  2) View status & client config" "  2) 查看运行状态与客户端配置"
        msg "  3) Restart service" "  3) 重启服务"
        msg "  4) Uninstall" "  4) 卸载"
        prompt_read "Choose action [1-4]" "请选择操作 [1-4]" "2"
        case "${REPLY}" in
            1) run_install ;;
            2) run_status ;;
            3) run_restart ;;
            4) run_uninstall ;;
            *) die "Invalid choice: ${REPLY}" "无效选项：${REPLY}" ;;
        esac
    else
        run_install
    fi
}

main "$@"
