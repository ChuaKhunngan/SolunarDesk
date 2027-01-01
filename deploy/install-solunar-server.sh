#!/bin/sh
# SolunarDesk v2 Interactive Server Installer & Manager (Signal v2 / BYOR Relay v2 / All-in-One)
#
# POSIX sh compatible: works on Debian/Ubuntu/CentOS/RHEL/Arch (systemd),
# Alpine Linux/Gentoo (OpenRC), and generic Linux without requiring bash.
#
# Features:
#   - Bilingual interactive wizard (starts in English: English / 简体中文).
#   - Role selector: Signal only / Relay only / Signal + Relay + STUN (All-in-One).
#   - Full lifecycle management: Install, Reconfigure/Switch Role, Status & JSON Export,
#     Restart, and One-Click Uninstall (also supports --install/--status/--uninstall/-y).
#   - Clean role switching: stops & removes previous role units before port probing so
#     redeployment never shifts ports or leaves duplicate services behind.
#   - Relay HMAC secret wizard: reuse existing secret, generate 64-char random secret, or paste custom.
#   - Self-copies to /opt/solunar/install-solunar-server.sh for future management.

set -eu

INSTALL_DIR="${SOLUNAR_INSTALL_DIR:-/opt/solunar}"
BIN_DIR="${SOLUNAR_BIN_DIR:-/usr/local/bin}"
SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
SCRIPT_SELF="${SCRIPT_DIR}/$(basename -- "$0")"
ENV_FILE="${INSTALL_DIR}/solunar-server.env"
SAVED_SCRIPT="${INSTALL_DIR}/install-solunar-server.sh"
CADDYFILE="${INSTALL_DIR}/Caddyfile"
OWNERS_FILE="${INSTALL_DIR}/signal-owners.tsv"
CADDY_SERVICE="solunar-caddy"
ALL_SERVICES="solunar-server solunar-signal-v2 solunar-relay-v2"
URI_SEP="://"

ACTION=""
AUTO_YES=0
UI_LANG=""

# ---------------------------------------------------------------------------
# Parse Optional CLI Arguments
# ---------------------------------------------------------------------------
while [ "$#" -gt 0 ]; do
  case "$1" in
    --install|--reconfigure|--redeploy) ACTION="install" ;;
    --status|--info)                    ACTION="status" ;;
    --restart)                          ACTION="restart" ;;
    --uninstall|--remove)               ACTION="uninstall" ;;
    --en)                               UI_LANG="en" ;;
    --zh)                               UI_LANG="zh" ;;
    -y|--yes)                           AUTO_YES=1 ;;
    -h|--help)
      cat <<'EOF'
Usage: sudo sh ./install-solunar-server.sh [OPTIONS]

Options:
  --install, --reconfigure   Install, reconfigure, or switch deployment role
  --status, --info           Show service status, ports, and client import JSON
  --restart                  Restart the active SolunarDesk v2 service
  --uninstall, --remove      Stop, disable, and uninstall SolunarDesk v2 server
  --en / --zh                Select English or Simplified Chinese non-interactively
  -y, --yes                  Skip confirmation prompts (useful with --uninstall)
  -h, --help                 Show this help message
EOF
      exit 0
      ;;
    *)
      printf 'Unknown option: %s (use --help for usage)\n' "$1" >&2
      exit 1
      ;;
  esac
  shift
done

# ---------------------------------------------------------------------------
# Language Selection (starts in English unless --en/--zh was passed)
# ---------------------------------------------------------------------------
if [ -z "${UI_LANG}" ]; then
  echo "================================================================"
  echo "  SolunarDesk v2 Server Installer & Manager (Signal v2 / Relay v2)"
  echo "================================================================"
  echo "Select language / 选择语言:"
  echo "  1) English (default)"
  echo "  2) 简体中文"
  printf "Enter choice [1/2]: "
  read -r LANG_CHOICE || LANG_CHOICE="1"
  case "${LANG_CHOICE}" in
    2|zh|ZH|cn|CN) UI_LANG="zh" ;;
    *) UI_LANG="en" ;;
  esac
fi

msg() {
  if [ "${UI_LANG}" = "zh" ]; then
    printf '%s\n' "$2"
  else
    printf '%s\n' "$1"
  fi
}

prompt() {
  if [ "${UI_LANG}" = "zh" ]; then
    printf '%s' "$2"
  else
    printf '%s' "$1"
  fi
}

if [ "$(id -u)" -ne 0 ]; then
  msg "[ERROR] Please run as root (e.g. sudo sh $0)" "[错误] 请使用 root 权限运行（例如 sudo sh $0）"
  exit 1
fi

# ---------------------------------------------------------------------------
# Detect Init System (systemd / OpenRC / generic fallback)
# ---------------------------------------------------------------------------
INIT_SYS="none"
if command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then
  INIT_SYS="systemd"
elif command -v rc-service >/dev/null 2>&1 && command -v rc-update >/dev/null 2>&1; then
  INIT_SYS="openrc"
elif command -v systemctl >/dev/null 2>&1; then
  INIT_SYS="systemd"
fi

# ---------------------------------------------------------------------------
# Helpers: Env Reading, Service Detection & Cleanup, Port Probing
# ---------------------------------------------------------------------------
read_env_val() {
  key="$1"
  if [ -f "${ENV_FILE}" ]; then
    grep -E "^${key}=" "${ENV_FILE}" 2>/dev/null | head -n1 | cut -d= -f2- || true
  fi
}

extract_port() {
  val="$1"
  case "${val}" in
    *:*) printf '%s' "${val##*:}" ;;
    *)   printf '%s' "${val}" ;;
  esac
}

is_valid_port() {
  p="$1"
  case "${p}" in
    ''|*[!0-9]*) return 1 ;;
  esac
  [ "${p}" -ge 1 ] && [ "${p}" -le 65535 ]
}

is_port_busy() {
  port="$1"
  if command -v ss >/dev/null 2>&1; then
    ss -H -tuln 2>/dev/null | awk '{print $5}' | grep -Eq "(:|])${port}$"
  elif command -v netstat >/dev/null 2>&1; then
    netstat -tuln 2>/dev/null | awk '{print $4}' | grep -Eq "(:|])${port}$"
  else
    return 1
  fi
}

pick_free_port() {
  for p in "$@"; do
    if is_valid_port "$p" && ! is_port_busy "$p"; then
      printf '%s' "$p"
      return 0
    fi
  done
  printf '%s' "$1"
}

sanitize_host() {
  h="$1"
  h="${h#*${URI_SEP}}"
  h="${h%%/*}"
  h="$(printf '%s' "${h}" | tr -d ' \t\r\n')"
  printf '%s' "${h}"
}

is_domain_name() {
  h="$1"
  case "${h}" in
    ''|'your-vps-ip'|'localhost'|*:*|*' '*)
      return 1
      ;;
    *.*)
      case "${h}" in
        *[a-zA-Z]*) return 0 ;;
        *) return 1 ;;
      esac
      ;;
    *)
      return 1
      ;;
  esac
}

print_reverse_proxy_guide() {
  rp_domain="$1"
  rp_port="$2"
  echo ""
  msg "--- Reverse Proxy Config (add to your existing Nginx or Caddy on port 443) ---" "--- 反向代理配置片段（添加到你现有的 Nginx 或 Caddy 443 站点中）---"
  echo ""
  msg "Option A: Nginx (inside your 443 server { ... } block for ${rp_domain}):" "方案 A：Nginx（粘贴到 ${rp_domain} 的 443 server { ... } 块内）："
  cat <<EOF
  location /v2 {
      proxy_pass http${URI_SEP}127.0.0.1:${rp_port};
      proxy_http_version 1.1;
      proxy_set_header Upgrade \$http_upgrade;
      proxy_set_header Connection "upgrade";
      proxy_set_header Host \$host;
      proxy_read_timeout 86400s;
      proxy_send_timeout 86400s;
  }
EOF
  echo ""
  msg "Option B: Caddy (inside your ${rp_domain} { ... } site block):" "方案 B：Caddy（粘贴到 ${rp_domain} { ... } 站点块内）："
  cat <<EOF
  handle /v2* {
      reverse_proxy 127.0.0.1:${rp_port}
  }
EOF
  echo ""
}

install_caddy_binary() {
  if command -v caddy >/dev/null 2>&1; then
    return 0
  fi
  msg "[INFO] Caddy not found; installing via system package manager..." "[信息] 未检测到 Caddy，正在通过系统包管理器安装..."
  had_default_caddy=0
  if [ -f /etc/systemd/system/caddy.service ] || [ -f /lib/systemd/system/caddy.service ] || [ -f /usr/lib/systemd/system/caddy.service ] || [ -f /etc/init.d/caddy ]; then
    had_default_caddy=1
  fi
  if command -v apt-get >/dev/null 2>&1; then
    apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq caddy || return 1
  elif command -v dnf >/dev/null 2>&1; then
    dnf install -y -q caddy || return 1
  elif command -v yum >/dev/null 2>&1; then
    yum install -y -q caddy || return 1
  elif command -v apk >/dev/null 2>&1; then
    apk add --no-cache caddy || return 1
  elif command -v pacman >/dev/null 2>&1; then
    pacman -Sy --noconfirm caddy || return 1
  else
    return 1
  fi
  # Stop & disable the distro default caddy service if it was freshly installed,
  # so it does not compete for port 80/443 with our isolated solunar-caddy unit.
  if [ "${had_default_caddy}" -eq 0 ]; then
    if command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then
      systemctl stop caddy >/dev/null 2>&1 || true
      systemctl disable caddy >/dev/null 2>&1 || true
    elif command -v rc-service >/dev/null 2>&1; then
      rc-service caddy stop >/dev/null 2>&1 || true
      rc-update del caddy default >/dev/null 2>&1 || true
    fi
  fi
  command -v caddy >/dev/null 2>&1
}

setup_solunar_caddy() {
  cd_domain="$1"
  cd_sig_port="$2"
  if ! install_caddy_binary; then
    msg "[WARN] Failed to auto-install Caddy. Falling back to reverse-proxy mode." "[提示] 自动安装 Caddy 失败，已回退为「现有反代共存」模式。"
    return 1
  fi
  CADDY_BIN="$(command -v caddy)"
  cat > "${CADDYFILE}" <<EOF
${cd_domain} {
    reverse_proxy 127.0.0.1:${cd_sig_port}
}
EOF
  chmod 644 "${CADDYFILE}"
  if [ "${INIT_SYS}" = "systemd" ]; then
    CADDY_UNIT="/etc/systemd/system/${CADDY_SERVICE}.service"
    cat > "${CADDY_UNIT}" <<EOF
[Unit]
Description=SolunarDesk v2 Caddy TLS/WSS Proxy (${cd_domain})
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
WorkingDirectory=${INSTALL_DIR}
ExecStart=${CADDY_BIN} run --config ${CADDYFILE} --adapter caddyfile
ExecReload=${CADDY_BIN} reload --config ${CADDYFILE} --adapter caddyfile --force
Restart=always
RestartSec=3
LimitNOFILE=65536

[Install]
WantedBy=multi-user.target
EOF
    chmod 644 "${CADDY_UNIT}"
    systemctl daemon-reload
    systemctl enable "${CADDY_SERVICE}" >/dev/null 2>&1 || true
    systemctl restart "${CADDY_SERVICE}"
    msg "[OK] systemd service '${CADDY_SERVICE}' started (443 WSS + auto-TLS for ${cd_domain})." "[完成] systemd 服务 '${CADDY_SERVICE}' 已启动（为 ${cd_domain} 自动签发 TLS 证书并代理 443 WSS）。"
  elif [ "${INIT_SYS}" = "openrc" ]; then
    CADDY_RC="/etc/init.d/${CADDY_SERVICE}"
    cat > "${CADDY_RC}" <<EOF
#!/sbin/openrc-run
name="${CADDY_SERVICE}"
description="SolunarDesk v2 Caddy TLS/WSS Proxy (${cd_domain})"
command="${CADDY_BIN}"
command_args="run --config ${CADDYFILE} --adapter caddyfile"
command_background="yes"
pidfile="/run/${CADDY_SERVICE}.pid"
directory="${INSTALL_DIR}"

depend() {
  need net
}
EOF
    chmod 755 "${CADDY_RC}"
    rc-update add "${CADDY_SERVICE}" default >/dev/null 2>&1 || true
    rc-service "${CADDY_SERVICE}" restart
    msg "[OK] OpenRC service '${CADDY_SERVICE}' started (443 WSS + auto-TLS for ${cd_domain})." "[完成] OpenRC 服务 '${CADDY_SERVICE}' 已启动（为 ${cd_domain} 自动签发 TLS 证书并代理 443 WSS）。"
  else
    msg "[WARN] No systemd/OpenRC detected. Run Caddy manually:" "[提示] 未检测到 systemd/OpenRC，可手动启动 Caddy："
    echo "  ${CADDY_BIN} run --config ${CADDYFILE} --adapter caddyfile"
  fi
  return 0
}

gen_secret() {
  if command -v openssl >/dev/null 2>&1; then
    openssl rand -hex 32
  elif [ -r /dev/urandom ]; then
    od -An -tx1 -N32 /dev/urandom | tr -d ' \n'
  else
    date +%s%N | sha256sum | awk '{print $1}'
  fi
}

service_exists() {
  svc="$1"
  [ -f "/etc/systemd/system/${svc}.service" ] || [ -f "/etc/init.d/${svc}" ]
}

detect_active_service() {
  for svc in ${ALL_SERVICES}; do
    if service_exists "${svc}"; then
      printf '%s' "${svc}"
      return 0
    fi
  done
  return 1
}

is_installed() {
  [ -f "${ENV_FILE}" ] || [ -x "${BIN_DIR}/solunar-server" ] || detect_active_service >/dev/null 2>&1
}

stop_and_remove_all_services() {
  removed_any=0
  for svc in ${ALL_SERVICES} ${CADDY_SERVICE}; do
    if [ "${INIT_SYS}" = "systemd" ] || [ -f "/etc/systemd/system/${svc}.service" ]; then
      if command -v systemctl >/dev/null 2>&1; then
        systemctl stop "${svc}" >/dev/null 2>&1 || true
        systemctl disable "${svc}" >/dev/null 2>&1 || true
      fi
      if [ -f "/etc/systemd/system/${svc}.service" ]; then
        rm -f "/etc/systemd/system/${svc}.service"
        removed_any=1
      fi
    fi
    if [ "${INIT_SYS}" = "openrc" ] || [ -f "/etc/init.d/${svc}" ]; then
      if [ -f "/etc/init.d/${svc}" ]; then
        if command -v rc-service >/dev/null 2>&1; then
          rc-service "${svc}" stop >/dev/null 2>&1 || true
        fi
        if command -v rc-update >/dev/null 2>&1; then
          rc-update del "${svc}" default >/dev/null 2>&1 || true
        fi
        rm -f "/etc/init.d/${svc}"
        removed_any=1
      fi
    fi
    rm -f "/run/${svc}.pid" 2>/dev/null || true
  done
  if [ "${removed_any}" -eq 1 ] && command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then
    systemctl daemon-reload >/dev/null 2>&1 || true
  fi
  # Clean up any leftover standalone solunar-server process (e.g. non-systemd/OpenRC hosts)
  if command -v pkill >/dev/null 2>&1; then
    pkill -x solunar-server >/dev/null 2>&1 || true
  elif command -v killall >/dev/null 2>&1; then
    killall solunar-server >/dev/null 2>&1 || true
  fi
}

print_client_summary() {
  sum_mode="$1"
  sum_host="$2"
  sum_sig_port="$3"
  sum_rel_port="$4"
  sum_stun_port="$5"
  sum_secret="$6"
  sum_svc="$7"
  sum_sig_mode="${8:-direct_ws}"
  sum_sig_url="${9:-}"

  sum_deploy_sig=0
  sum_deploy_rel=0
  sum_deploy_stun=0
  case "${sum_mode}" in
    signal) sum_deploy_sig=1 ;;
    relay)  sum_deploy_rel=1 ;;
    all)    sum_deploy_sig=1; sum_deploy_rel=1; sum_deploy_stun=1 ;;
  esac

  msg "Open these ports in your firewall / cloud security group:" "请在服务器防火墙与云安全组中放行以下端口："
  if [ "${sum_deploy_sig}" -eq 1 ]; then
    case "${sum_sig_mode}" in
      caddy_wss)
        echo "  - Signal v2 : 80/TCP + 443/TCP (WSS + Auto-TLS via ${CADDY_SERVICE} -> 127.0.0.1:${sum_sig_port})"
        ;;
      proxy_wss)
        echo "  - Signal v2 : 443/TCP (via your existing reverse proxy -> 127.0.0.1:${sum_sig_port})"
        ;;
      *)
        echo "  - Signal v2 : ${sum_sig_port}/TCP (WebSocket + Raw TCP auto-detect)"
        ;;
    esac
  fi
  [ "${sum_deploy_rel}" -eq 1 ]  && echo "  - Relay v2  : ${sum_rel_port}/TCP"
  [ "${sum_deploy_stun}" -eq 1 ] && echo "  - STUN      : ${sum_stun_port}/UDP"
  echo ""
  msg "Client settings (SolunarDesk 1.0+ -> Settings -> Network):" "客户端配置（SolunarDesk 1.0+ → 设置 → 网络）："
  json_signal=""
  json_relay=""
  json_relay_key=""
  if [ "${sum_deploy_sig}" -eq 1 ]; then
    if [ -n "${sum_sig_url}" ]; then
      json_signal="${sum_sig_url}"
    else
      case "${sum_sig_mode}" in
        caddy_wss|proxy_wss) json_signal="wss${URI_SEP}${sum_host}/v2" ;;
        direct_ws)           json_signal="ws${URI_SEP}${sum_host}:${sum_sig_port}/v2" ;;
        *)                   json_signal="${sum_host}:${sum_sig_port}" ;;
      esac
    fi
    echo "  Signal Server : ${json_signal}"
  fi
  if [ "${sum_deploy_rel}" -eq 1 ]; then
    json_relay="${sum_host}:${sum_rel_port}"
    json_relay_key="${sum_secret}"
    echo "  Relay Server  : ${json_relay}"
    echo "  Relay Key     : ${json_relay_key}"
  fi
  echo ""
  msg "One-click import JSON (copy & click Import in Settings -> Network):" "一键导入 JSON（复制后在「设置 → 网络」点导入即可）："
  printf '{"signal_server":"%s","signal_key":"","relay_server":"%s","relay_key":"%s"}\n' \
    "${json_signal}" "${json_relay}" "${json_relay_key}"
  echo ""
  msg "Service management & logs:" "服务管理与日志："
  if [ "${INIT_SYS}" = "systemd" ]; then
    echo "  systemctl status ${sum_svc}"
    echo "  journalctl -u ${sum_svc} -f"
    if [ "${sum_sig_mode}" = "caddy_wss" ]; then
      echo "  systemctl status ${CADDY_SERVICE}"
      echo "  journalctl -u ${CADDY_SERVICE} -f"
    fi
  elif [ "${INIT_SYS}" = "openrc" ]; then
    echo "  rc-service ${sum_svc} status"
    echo "  rc-service ${sum_svc} restart"
    if [ "${sum_sig_mode}" = "caddy_wss" ]; then
      echo "  rc-service ${CADDY_SERVICE} status"
    fi
  fi
  if [ -f "${SAVED_SCRIPT}" ]; then
    echo ""
    msg "Reconfigure or uninstall anytime with:" "随时重新配置或一键卸载："
    echo "  sudo sh ${SAVED_SCRIPT}"
  fi
}

# ---------------------------------------------------------------------------
# Action: Status & Export JSON
# ---------------------------------------------------------------------------
do_status() {
  echo ""
  echo "================================================================"
  msg "  SolunarDesk v2 Server Status" "  SolunarDesk v2 服务状态"
  echo "================================================================"
  svc="$(detect_active_service || true)"
  if [ -z "${svc}" ]; then
    msg "[WARN] No registered SolunarDesk v2 service found." "[提示] 未检测到已注册的 SolunarDesk v2 系统服务。"
  else
    msg "Service name : ${svc} (${INIT_SYS})" "服务名称     : ${svc} (${INIT_SYS})"
    if [ "${INIT_SYS}" = "systemd" ]; then
      systemctl status "${svc}" --no-pager -n 10 || true
    elif [ "${INIT_SYS}" = "openrc" ]; then
      rc-service "${svc}" status || true
    fi
  fi
  if service_exists "${CADDY_SERVICE}"; then
    echo ""
    msg "Proxy service: ${CADDY_SERVICE} (${INIT_SYS})" "代理服务     : ${CADDY_SERVICE} (${INIT_SYS})"
    if [ "${INIT_SYS}" = "systemd" ]; then
      systemctl status "${CADDY_SERVICE}" --no-pager -n 5 || true
    elif [ "${INIT_SYS}" = "openrc" ]; then
      rc-service "${CADDY_SERVICE}" status || true
    fi
  fi
  echo ""
  if [ -f "${ENV_FILE}" ]; then
    st_mode="$(read_env_val SOLUNAR_MODE)"
    st_host="$(read_env_val SOLUNAR_PUBLIC_HOST)"
    st_sig_port="$(extract_port "$(read_env_val SOLUNAR_SIGNAL_BIND)")"
    st_rel_port="$(extract_port "$(read_env_val SOLUNAR_RELAY_BIND)")"
    st_stun_port="$(extract_port "$(read_env_val SOLUNAR_STUN_BIND)")"
    st_secret="$(read_env_val SOLUNAR_RELAY_SECRET)"
    st_sig_mode="$(read_env_val SOLUNAR_SIGNAL_MODE)"
    st_sig_url="$(read_env_val SOLUNAR_SIGNAL_URL)"
    [ -z "${st_mode}" ] && st_mode="all"
    [ -z "${st_host}" ] && st_host="your-vps-ip"
    [ -z "${st_sig_port}" ] && st_sig_port="21126"
    [ -z "${st_rel_port}" ] && st_rel_port="21127"
    [ -z "${st_stun_port}" ] && st_stun_port="3478"
    [ -z "${st_sig_mode}" ] && st_sig_mode="raw_tcp"
    print_client_summary "${st_mode}" "${st_host}" "${st_sig_port}" "${st_rel_port}" "${st_stun_port}" "${st_secret}" "${svc:-solunar-server}" "${st_sig_mode}" "${st_sig_url}"
  else
    msg "[WARN] Config file not found: ${ENV_FILE}" "[提示] 未找到配置文件：${ENV_FILE}"
  fi
  echo "================================================================"
}

# ---------------------------------------------------------------------------
# Action: Restart Service
# ---------------------------------------------------------------------------
do_restart() {
  svc="$(detect_active_service || true)"
  if [ -z "${svc}" ]; then
    msg "[ERROR] No registered SolunarDesk v2 service found." "[错误] 未找到已注册的 SolunarDesk v2 服务。"
    exit 1
  fi
  if [ "${INIT_SYS}" = "systemd" ]; then
    systemctl restart "${svc}"
    msg "[OK] Restarted systemd service '${svc}'." "[完成] 已重启 systemd 服务 '${svc}'。"
    if service_exists "${CADDY_SERVICE}"; then
      systemctl restart "${CADDY_SERVICE}"
      msg "[OK] Restarted systemd service '${CADDY_SERVICE}'." "[完成] 已重启 systemd 服务 '${CADDY_SERVICE}'。"
    fi
  elif [ "${INIT_SYS}" = "openrc" ]; then
    rc-service "${svc}" restart
    msg "[OK] Restarted OpenRC service '${svc}'." "[完成] 已重启 OpenRC 服务 '${svc}'。"
    if service_exists "${CADDY_SERVICE}"; then
      rc-service "${CADDY_SERVICE}" restart
      msg "[OK] Restarted OpenRC service '${CADDY_SERVICE}'." "[完成] 已重启 OpenRC 服务 '${CADDY_SERVICE}'。"
    fi
  else
    msg "[WARN] No systemd/OpenRC detected; please restart ${BIN_DIR}/solunar-server manually." "[提示] 未检测到 systemd/OpenRC，请手动重启 ${BIN_DIR}/solunar-server。"
  fi
}

# ---------------------------------------------------------------------------
# Action: One-Click Uninstall
# ---------------------------------------------------------------------------
do_uninstall() {
  echo ""
  echo "================================================================"
  msg "  Uninstall SolunarDesk v2 Server" "  卸载 SolunarDesk v2 服务端"
  echo "================================================================"
  if [ "${AUTO_YES}" -ne 1 ]; then
    prompt "Stop and remove SolunarDesk v2 service & binary? [y/N]: " "确认停止并卸载 SolunarDesk v2 服务与二进制文件？[y/N]: "
    read -r CONF_UNINSTALL || CONF_UNINSTALL="N"
    case "${CONF_UNINSTALL}" in
      y|Y|yes|YES) ;;
      *)
        msg "Uninstall cancelled." "已取消卸载。"
        exit 0
        ;;
    esac
  fi

  stop_and_remove_all_services
  msg "[OK] Stopped, disabled, and removed SolunarDesk v2 service unit(s)." "[完成] 已停止、取消自启并移除 SolunarDesk v2 服务单元。"

  if [ -f "${BIN_DIR}/solunar-server" ]; then
    rm -f "${BIN_DIR}/solunar-server"
    msg "[OK] Removed binary ${BIN_DIR}/solunar-server." "[完成] 已删除二进制文件 ${BIN_DIR}/solunar-server。"
  fi

  if [ -d "${INSTALL_DIR}" ]; then
    REMOVE_CFG=1
    if [ "${AUTO_YES}" -ne 1 ]; then
      prompt "Also remove config directory ${INSTALL_DIR} (includes Relay secret)? [Y/n]: " "是否同时删除配置目录 ${INSTALL_DIR}（包含 Relay 密钥）？[Y/n]: "
      read -r CONF_CFG || CONF_CFG="Y"
      case "${CONF_CFG}" in
        n|N|no|NO) REMOVE_CFG=0 ;;
      esac
    fi
    if [ "${REMOVE_CFG}" -eq 1 ]; then
      rm -rf "${INSTALL_DIR}"
      msg "[OK] Removed config directory ${INSTALL_DIR}." "[完成] 已删除配置目录 ${INSTALL_DIR}。"
    else
      msg "[OK] Kept config directory ${INSTALL_DIR}." "[完成] 已保留配置目录 ${INSTALL_DIR}。"
    fi
  fi

  echo ""
  msg "SolunarDesk v2 Server has been uninstalled." "SolunarDesk v2 服务端已卸载完成。"
  echo "================================================================"
}

# ---------------------------------------------------------------------------
# Action: Install / Reconfigure / Switch Role
# ---------------------------------------------------------------------------
do_install() {
  # Snapshot previous settings before stopping old services
  PREV_MODE="$(read_env_val SOLUNAR_MODE)"
  PREV_SIG_PORT="$(extract_port "$(read_env_val SOLUNAR_SIGNAL_BIND)")"
  PREV_REL_PORT="$(extract_port "$(read_env_val SOLUNAR_RELAY_BIND)")"
  PREV_STUN_PORT="$(extract_port "$(read_env_val SOLUNAR_STUN_BIND)")"
  PREV_SECRET="$(read_env_val SOLUNAR_RELAY_SECRET)"
  PREV_HOST="$(read_env_val SOLUNAR_PUBLIC_HOST)"

  DEFAULT_ROLE="3"
  case "${PREV_MODE}" in
    signal) DEFAULT_ROLE="1" ;;
    relay)  DEFAULT_ROLE="2" ;;
    all)    DEFAULT_ROLE="3" ;;
  esac

  echo ""
  msg "Select deployment role:" "请选择部署角色:"
  msg "  1) Signal v2 only          (P2P E2E blind-forwarding signaling)" "  1) 仅部署 Signal v2       (P2P 端到端盲转发信令节点)"
  msg "  2) Relay v2 only           (Dedicated private BYOR relay node)"  "  2) 仅部署 Relay v2        (独立私有中继转发节点)"
  msg "  3) Signal + Relay + STUN   (All-in-One on this VPS)"             "  3) Signal + Relay + STUN  (同机合体部署)"
  echo ""
  prompt "Enter choice [1/2/3] (default: ${DEFAULT_ROLE}): " "请输入选项 [1/2/3] (默认: ${DEFAULT_ROLE}): "
  read -r ROLE_CHOICE || ROLE_CHOICE="${DEFAULT_ROLE}"
  [ -z "${ROLE_CHOICE}" ] && ROLE_CHOICE="${DEFAULT_ROLE}"

  MODE=""
  DEPLOY_SIGNAL=0
  DEPLOY_RELAY=0
  DEPLOY_STUN=0
  case "${ROLE_CHOICE}" in
    1) MODE="signal"; DEPLOY_SIGNAL=1 ;;
    2) MODE="relay";  DEPLOY_RELAY=1 ;;
    3) MODE="all";    DEPLOY_SIGNAL=1; DEPLOY_RELAY=1; DEPLOY_STUN=1 ;;
    *)
      msg "[ERROR] Invalid choice: ${ROLE_CHOICE}" "[错误] 无效选项: ${ROLE_CHOICE}"
      exit 1
      ;;
  esac

  mkdir -p "${INSTALL_DIR}" "${BIN_DIR}"
  chmod 750 "${INSTALL_DIR}"

  # Stop & remove any previously registered Solunar v2 service(s) BEFORE copying the
  # binary and probing ports, so binary replacement never hits ETXTBSY, switching
  # roles leaves no duplicate service, and current ports are freed for reuse.
  if detect_active_service >/dev/null 2>&1; then
    msg "[INFO] Stopping existing SolunarDesk v2 service(s) before redeploying..." "[信息] 正在停止已有 SolunarDesk v2 服务以便更新配置..."
    stop_and_remove_all_services
  fi

  # Install `solunar-server` Binary
  if [ -f "${SCRIPT_DIR}/solunar-server" ]; then
    chmod 755 "${SCRIPT_DIR}/solunar-server"
    cp "${SCRIPT_DIR}/solunar-server" "${BIN_DIR}/solunar-server"
    chmod 755 "${BIN_DIR}/solunar-server"
    msg "[OK] Installed solunar-server -> ${BIN_DIR}/solunar-server" "[完成] 已安装 solunar-server -> ${BIN_DIR}/solunar-server"
  elif [ -x "${BIN_DIR}/solunar-server" ]; then
    msg "[OK] Using existing ${BIN_DIR}/solunar-server" "[完成] 沿用已安装的 ${BIN_DIR}/solunar-server"
  else
    msg "[ERROR] Binary 'solunar-server' not found in ${SCRIPT_DIR} or ${BIN_DIR}." "[错误] 在 ${SCRIPT_DIR} 或 ${BIN_DIR} 中未找到二进制文件 'solunar-server'。"
    msg "        Download 'solunar-server-v2-linux-<arch>-musl' from GitHub Releases/Actions and place 'solunar-server' next to this script." "        请从 GitHub Releases/Actions 下载 'solunar-server-v2-linux-<arch>-musl' 并将 'solunar-server' 放在本脚本同级目录后重试。"
    exit 1
  fi

  # Save a copy of this installer into INSTALL_DIR for future management / uninstall
  if [ -f "${SCRIPT_SELF}" ] && [ "${SCRIPT_SELF}" != "${SAVED_SCRIPT}" ]; then
    cp "${SCRIPT_SELF}" "${SAVED_SCRIPT}"
    chmod 755 "${SAVED_SCRIPT}"
  fi

  # Port Configuration (prefer previous configured port if free, then standard defaults)
  SIGNAL_PORT="$(pick_free_port "${PREV_SIG_PORT:-21126}" 21126 31126 443 8443)"
  RELAY_PORT="$(pick_free_port "${PREV_REL_PORT:-21127}" 21127 31127 8444 9443)"
  STUN_PORT="$(pick_free_port "${PREV_STUN_PORT:-3478}" 3478 3479 13478)"

  echo ""
  msg "Port configuration:" "端口配置:"
  if [ "${DEPLOY_SIGNAL}" -eq 1 ]; then
    prompt "  Signal v2 TCP port [default: ${SIGNAL_PORT}]: " "  Signal v2 TCP 端口 [默认: ${SIGNAL_PORT}]: "
    read -r INPUT_SIGNAL_PORT || INPUT_SIGNAL_PORT=""
    [ -n "${INPUT_SIGNAL_PORT}" ] && SIGNAL_PORT="${INPUT_SIGNAL_PORT}"
    if ! is_valid_port "${SIGNAL_PORT}"; then
      msg "[ERROR] Invalid Signal port: ${SIGNAL_PORT}" "[错误] 无效的 Signal 端口: ${SIGNAL_PORT}"
      exit 1
    fi
  fi
  if [ "${DEPLOY_RELAY}" -eq 1 ]; then
    prompt "  Relay v2 TCP port  [default: ${RELAY_PORT}]: " "  Relay v2 TCP 端口  [默认: ${RELAY_PORT}]: "
    read -r INPUT_RELAY_PORT || INPUT_RELAY_PORT=""
    [ -n "${INPUT_RELAY_PORT}" ] && RELAY_PORT="${INPUT_RELAY_PORT}"
    if ! is_valid_port "${RELAY_PORT}"; then
      msg "[ERROR] Invalid Relay port: ${RELAY_PORT}" "[错误] 无效的 Relay 端口: ${RELAY_PORT}"
      exit 1
    fi
  fi
  if [ "${DEPLOY_STUN}" -eq 1 ]; then
    prompt "  STUN UDP port      [default: ${STUN_PORT}]: " "  STUN UDP 端口      [默认: ${STUN_PORT}]: "
    read -r INPUT_STUN_PORT || INPUT_STUN_PORT=""
    [ -n "${INPUT_STUN_PORT}" ] && STUN_PORT="${INPUT_STUN_PORT}"
    if ! is_valid_port "${STUN_PORT}"; then
      msg "[ERROR] Invalid STUN port: ${STUN_PORT}" "[错误] 无效的 STUN 端口: ${STUN_PORT}"
      exit 1
    fi
  fi

  # Relay Secret Wizard (when Relay is enabled)
  RELAY_SECRET=""
  if [ "${DEPLOY_RELAY}" -eq 1 ]; then
    echo ""
    msg "Relay v2 authentication secret (SOLUNAR_RELAY_SECRET):" "Relay v2 鉴权密钥 (SOLUNAR_RELAY_SECRET):"
    if [ -n "${PREV_SECRET}" ]; then
      msg "  1) Reuse existing secret from ${ENV_FILE} (default)" "  1) 沿用 ${ENV_FILE} 中已有的密钥 (默认)"
      msg "  2) Generate a brand-new random 64-char secret"       "  2) 重新生成 64 位随机密钥"
      msg "  3) Paste custom secret"                              "  3) 手动粘贴自定义密钥"
      prompt "Enter choice [1/2/3] (default: 1): " "请输入选项 [1/2/3] (默认: 1): "
      read -r SEC_CHOICE || SEC_CHOICE="1"
      [ -z "${SEC_CHOICE}" ] && SEC_CHOICE="1"
      case "${SEC_CHOICE}" in
        1) RELAY_SECRET="${PREV_SECRET}" ;;
        2) RELAY_SECRET="$(gen_secret)" ;;
        3)
          prompt "Paste secret: " "请粘贴密钥: "
          read -r RELAY_SECRET
          ;;
        *) RELAY_SECRET="${PREV_SECRET}" ;;
      esac
    else
      msg "  1) Auto-generate strong random 64-char secret (default)" "  1) 自动生成 64 位高强度随机密钥 (默认)"
      msg "  2) Paste custom secret"                                  "  2) 手动粘贴自定义密钥"
      prompt "Enter choice [1/2] (default: 1): " "请输入选项 [1/2] (默认: 1): "
      read -r SEC_CHOICE || SEC_CHOICE="1"
      [ -z "${SEC_CHOICE}" ] && SEC_CHOICE="1"
      case "${SEC_CHOICE}" in
        2)
          prompt "Paste secret: " "请粘贴密钥: "
          read -r RELAY_SECRET
          ;;
        *) RELAY_SECRET="$(gen_secret)" ;;
      esac
    fi
    if [ -z "${RELAY_SECRET}" ]; then
      msg "[ERROR] Relay secret cannot be empty." "[错误] Relay 密钥不能为空。"
      exit 1
    fi
  fi

  # Public IP / Domain Detection (prefer previous saved host if present)
  DETECTED_HOST="${PREV_HOST}"
  if [ -z "${DETECTED_HOST}" ] && command -v curl >/dev/null 2>&1; then
    DETECTED_HOST="$(curl -4 -fsS --max-time 4 https://api.ipify.org 2>/dev/null || curl -4 -fsS --max-time 4 https://ifconfig.me 2>/dev/null || true)"
  fi
  echo ""
  prompt "Public domain or IP for clients [default: ${DETECTED_HOST:-your-vps-ip}]: " "供客户端填写的公网域名或 IP [默认: ${DETECTED_HOST:-your-vps-ip}]: "
  read -r PUBLIC_HOST || PUBLIC_HOST=""
  if [ -z "${PUBLIC_HOST}" ]; then
    PUBLIC_HOST="${DETECTED_HOST:-your-vps-ip}"
  fi
  PUBLIC_HOST="$(sanitize_host "${PUBLIC_HOST}")"

  # Signal v2 Transport Mode Wizard (Universal 3-Mode: 443 WSS / Shared Reverse Proxy / Direct WS)
  SIGNAL_MODE="direct_ws"
  SIGNAL_BIND_IP="0.0.0.0"
  SIGNAL_URL=""
  if [ "${DEPLOY_SIGNAL}" -eq 1 ]; then
    echo ""
    if is_domain_name "${PUBLIC_HOST}"; then
      if ! is_port_busy 443; then
        msg "Signal v2 transport mode for domain '${PUBLIC_HOST}' (port 443 is free):" "检测到域名 '${PUBLIC_HOST}' 且 443 端口空闲，请选择 Signal v2 接入模式："
        msg "  1) Auto 443 WSS + TLS via Caddy (recommended: standard HTTPS/WSS, prevents drops)" "  1) 自动配置 443 端口 WSS + TLS 证书 (Caddy，推荐：标准 HTTPS 流量，避免被限流断连)"
        msg "  2) Behind existing reverse proxy (bind 127.0.0.1:${SIGNAL_PORT}, print Nginx/Caddy snippet)" "  2) 接入已有反向代理（仅监听 127.0.0.1:${SIGNAL_PORT}，输出 Nginx/Caddy 配置片段）"
        msg "  3) Direct WebSocket ws${URI_SEP}${PUBLIC_HOST}:${SIGNAL_PORT}/v2 (no TLS, also accepts raw TCP)" "  3) 直接暴露明文 WebSocket ws${URI_SEP}${PUBLIC_HOST}:${SIGNAL_PORT}/v2（无 TLS，同时兼容裸 TCP）"
        prompt "Enter choice [1/2/3] (default: 1): " "请输入选项 [1/2/3] (默认: 1): "
        read -r SIG_CHOICE || SIG_CHOICE="1"
        [ -z "${SIG_CHOICE}" ] && SIG_CHOICE="1"
        case "${SIG_CHOICE}" in
          1) SIGNAL_MODE="caddy_wss"; SIGNAL_BIND_IP="127.0.0.1"; SIGNAL_URL="wss${URI_SEP}${PUBLIC_HOST}/v2" ;;
          2) SIGNAL_MODE="proxy_wss"; SIGNAL_BIND_IP="127.0.0.1"; SIGNAL_URL="wss${URI_SEP}${PUBLIC_HOST}/v2" ;;
          3) SIGNAL_MODE="direct_ws"; SIGNAL_BIND_IP="0.0.0.0";   SIGNAL_URL="ws${URI_SEP}${PUBLIC_HOST}:${SIGNAL_PORT}/v2" ;;
          *) SIGNAL_MODE="caddy_wss"; SIGNAL_BIND_IP="127.0.0.1"; SIGNAL_URL="wss${URI_SEP}${PUBLIC_HOST}/v2" ;;
        esac
      else
        msg "Signal v2 transport mode for domain '${PUBLIC_HOST}' (port 443 is already in use):" "检测到域名 '${PUBLIC_HOST}'，且 443 端口已被其他服务占用，请选择接入模式："
        msg "  1) Coexist behind existing 443 reverse proxy (recommended: bind 127.0.0.1:${SIGNAL_PORT})" "  1) 复用现有 443 反向代理（推荐：仅监听 127.0.0.1:${SIGNAL_PORT}，自动打印 Nginx/Caddy 片段）"
        msg "  2) Direct WebSocket ws${URI_SEP}${PUBLIC_HOST}:${SIGNAL_PORT}/v2 (no TLS, also accepts raw TCP)" "  2) 直接暴露明文 WebSocket ws${URI_SEP}${PUBLIC_HOST}:${SIGNAL_PORT}/v2（无 TLS，同时兼容裸 TCP）"
        prompt "Enter choice [1/2] (default: 1): " "请输入选项 [1/2] (默认: 1): "
        read -r SIG_CHOICE || SIG_CHOICE="1"
        [ -z "${SIG_CHOICE}" ] && SIG_CHOICE="1"
        case "${SIG_CHOICE}" in
          2) SIGNAL_MODE="direct_ws"; SIGNAL_BIND_IP="0.0.0.0";   SIGNAL_URL="ws${URI_SEP}${PUBLIC_HOST}:${SIGNAL_PORT}/v2" ;;
          *) SIGNAL_MODE="proxy_wss"; SIGNAL_BIND_IP="127.0.0.1"; SIGNAL_URL="wss${URI_SEP}${PUBLIC_HOST}/v2" ;;
        esac
      fi
    else
      msg "No domain entered ('${PUBLIC_HOST}'); using direct WebSocket + raw TCP mode." "未填域名（当前为 '${PUBLIC_HOST}'），使用直连 WebSocket + 裸 TCP 兼容模式："
      msg "  1) Direct WebSocket ws${URI_SEP}${PUBLIC_HOST}:${SIGNAL_PORT}/v2 (default, recommended for IP/LAN)" "  1) 直连 WebSocket ws${URI_SEP}${PUBLIC_HOST}:${SIGNAL_PORT}/v2（默认，适合纯 IP 或内网）"
      msg "  2) Legacy raw TCP ${PUBLIC_HOST}:${SIGNAL_PORT}" "  2) 传统裸 TCP ${PUBLIC_HOST}:${SIGNAL_PORT}"
      prompt "Enter choice [1/2] (default: 1): " "请输入选项 [1/2] (默认: 1): "
      read -r SIG_CHOICE || SIG_CHOICE="1"
      [ -z "${SIG_CHOICE}" ] && SIG_CHOICE="1"
      case "${SIG_CHOICE}" in
        2) SIGNAL_MODE="raw_tcp";   SIGNAL_BIND_IP="0.0.0.0"; SIGNAL_URL="${PUBLIC_HOST}:${SIGNAL_PORT}" ;;
        *) SIGNAL_MODE="direct_ws"; SIGNAL_BIND_IP="0.0.0.0"; SIGNAL_URL="ws${URI_SEP}${PUBLIC_HOST}:${SIGNAL_PORT}/v2" ;;
      esac
    fi
  fi

  # If Caddy WSS was selected, configure & start isolated solunar-caddy before writing final summary
  if [ "${DEPLOY_SIGNAL}" -eq 1 ] && [ "${SIGNAL_MODE}" = "caddy_wss" ]; then
    if ! setup_solunar_caddy "${PUBLIC_HOST}" "${SIGNAL_PORT}"; then
      SIGNAL_MODE="proxy_wss"
    fi
  fi

  # Write Environment File & Register Service
  umask 077
  cat > "${ENV_FILE}" <<EOF
SOLUNAR_MODE=${MODE}
SOLUNAR_PUBLIC_HOST=${PUBLIC_HOST}
SOLUNAR_SIGNAL_MODE=${SIGNAL_MODE}
SOLUNAR_SIGNAL_URL=${SIGNAL_URL}
SOLUNAR_SIGNAL_OWNERS_PATH=${OWNERS_FILE}
SOLUNAR_SIGNAL_BIND=${SIGNAL_BIND_IP}:${SIGNAL_PORT}
SOLUNAR_RELAY_BIND=0.0.0.0:${RELAY_PORT}
SOLUNAR_STUN_BIND=0.0.0.0:${STUN_PORT}
SOLUNAR_RELAY_SECRET=${RELAY_SECRET}
EOF
  chmod 600 "${ENV_FILE}"

  EXEC_ARGS="--mode ${MODE}"
  [ "${DEPLOY_SIGNAL}" -eq 1 ] && EXEC_ARGS="${EXEC_ARGS} --signal-bind ${SIGNAL_BIND_IP}:${SIGNAL_PORT}"
  [ "${DEPLOY_RELAY}" -eq 1 ]  && EXEC_ARGS="${EXEC_ARGS} --relay-bind 0.0.0.0:${RELAY_PORT}"
  [ "${DEPLOY_STUN}" -eq 1 ]   && EXEC_ARGS="${EXEC_ARGS} --stun-bind 0.0.0.0:${STUN_PORT}"

  SERVICE_NAME="solunar-server"
  if [ "${DEPLOY_SIGNAL}" -eq 1 ] && [ "${DEPLOY_RELAY}" -eq 0 ]; then
    SERVICE_NAME="solunar-signal-v2"
  elif [ "${DEPLOY_RELAY}" -eq 1 ] && [ "${DEPLOY_SIGNAL}" -eq 0 ]; then
    SERVICE_NAME="solunar-relay-v2"
  fi

  if [ "${INIT_SYS}" = "systemd" ]; then
    UNIT_FILE="/etc/systemd/system/${SERVICE_NAME}.service"
    cat > "${UNIT_FILE}" <<EOF
[Unit]
Description=SolunarDesk v2 Server (${MODE})
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
WorkingDirectory=${INSTALL_DIR}
EnvironmentFile=${ENV_FILE}
ExecStart=${BIN_DIR}/solunar-server ${EXEC_ARGS}
Restart=always
RestartSec=3
LimitNOFILE=65536

[Install]
WantedBy=multi-user.target
EOF
    chmod 644 "${UNIT_FILE}"
    systemctl daemon-reload
    systemctl enable "${SERVICE_NAME}" >/dev/null 2>&1 || true
    systemctl restart "${SERVICE_NAME}"
    msg "[OK] systemd service '${SERVICE_NAME}' started." "[完成] systemd 服务 '${SERVICE_NAME}' 已启动。"
  elif [ "${INIT_SYS}" = "openrc" ]; then
    RC_FILE="/etc/init.d/${SERVICE_NAME}"
    cat > "${RC_FILE}" <<EOF
#!/sbin/openrc-run
name="${SERVICE_NAME}"
description="SolunarDesk v2 Server (${MODE})"
command="${BIN_DIR}/solunar-server"
command_args="${EXEC_ARGS}"
command_background="yes"
pidfile="/run/${SERVICE_NAME}.pid"
directory="${INSTALL_DIR}"

start_pre() {
  if [ -f "${ENV_FILE}" ]; then
    set -a
    . "${ENV_FILE}"
    set +a
  fi
}

depend() {
  need net
}
EOF
    chmod 755 "${RC_FILE}"
    rc-update add "${SERVICE_NAME}" default >/dev/null 2>&1 || true
    rc-service "${SERVICE_NAME}" restart
    msg "[OK] OpenRC service '${SERVICE_NAME}' started." "[完成] OpenRC 服务 '${SERVICE_NAME}' 已启动。"
  else
    msg "[WARN] No systemd/OpenRC detected. Start manually with:" "[提示] 未检测到 systemd/OpenRC，可手动运行："
    echo "  set -a && . ${ENV_FILE} && set +a && ${BIN_DIR}/solunar-server ${EXEC_ARGS}"
  fi

  if [ "${DEPLOY_SIGNAL}" -eq 1 ] && [ "${SIGNAL_MODE}" = "proxy_wss" ]; then
    print_reverse_proxy_guide "${PUBLIC_HOST}" "${SIGNAL_PORT}"
  fi

  echo ""
  echo "================================================================"
  msg "  SolunarDesk v2 Deployment Complete!" "  SolunarDesk v2 部署完成！"
  echo "================================================================"
  print_client_summary "${MODE}" "${PUBLIC_HOST}" "${SIGNAL_PORT}" "${RELAY_PORT}" "${STUN_PORT}" "${RELAY_SECRET}" "${SERVICE_NAME}" "${SIGNAL_MODE}" "${SIGNAL_URL}"
  echo "================================================================"
}

# ---------------------------------------------------------------------------
# Entrypoint: Direct CLI Action or Interactive Main Menu
# ---------------------------------------------------------------------------
echo ""
msg "Detected init system: ${INIT_SYS}" "检测到系统服务管理器: ${INIT_SYS}"

if [ -n "${ACTION}" ]; then
  case "${ACTION}" in
    install)   do_install ;;
    status)    do_status ;;
    restart)   do_restart ;;
    uninstall) do_uninstall ;;
  esac
  exit 0
fi

if is_installed; then
  ACTIVE_SVC="$(detect_active_service || true)"
  echo ""
  if [ -n "${ACTIVE_SVC}" ]; then
    msg "Existing installation detected (service: ${ACTIVE_SVC})." "检测到已安装 SolunarDesk v2 服务端（服务: ${ACTIVE_SVC}）。"
  else
    msg "Existing installation files detected in ${INSTALL_DIR}." "检测到 ${INSTALL_DIR} 中存在已有配置。"
  fi
  msg "What would you like to do?" "请选择操作:"
  msg "  1) Reconfigure / Redeploy / Switch role" "  1) 修改配置 / 重新部署 / 切换角色"
  msg "  2) View status & export client JSON"     "  2) 查看运行状态并导出客户端配置 JSON"
  msg "  3) Restart service"                       "  3) 重启服务"
  msg "  4) Uninstall SolunarDesk v2 server"       "  4) 一键卸载 SolunarDesk v2 服务端"
  msg "  5) Exit"                                  "  5) 退出"
  echo ""
  prompt "Enter choice [1-5] (default: 1): " "请输入选项 [1-5] (默认: 1): "
  read -r MENU_CHOICE || MENU_CHOICE="5"
  [ -z "${MENU_CHOICE}" ] && MENU_CHOICE="1"
  case "${MENU_CHOICE}" in
    1) do_install ;;
    2) do_status ;;
    3) do_restart ;;
    4) do_uninstall ;;
    5) exit 0 ;;
    *)
      msg "[ERROR] Invalid choice: ${MENU_CHOICE}" "[错误] 无效选项: ${MENU_CHOICE}"
      exit 1
      ;;
  esac
else
  do_install
fi
