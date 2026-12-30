#!/bin/sh
# SolunarDesk v2 Interactive Server Installer (Signal v2 / BYOR Relay v2 / All-in-One)
#
# POSIX sh compatible: works on Debian/Ubuntu/CentOS (systemd) and Alpine Linux (OpenRC)
# without requiring bash.
#
# Features:
#   - Bilingual interactive wizard (starts in English: English / 简体中文).
#   - Role selector: Signal only / Relay only / Signal + Relay + STUN (All-in-One).
#   - Relay HMAC secret wizard: auto-detect existing secret, generate strong random secret, or paste custom.
#   - Busy-port avoidance (`ss` / `netstat`) with sensible defaults (Signal 21126, Relay 21127, STUN 3478).
#   - Auto-detects systemd vs OpenRC, enables & starts services, prints ready-to-use v2 client settings.

set -eu

INSTALL_DIR="${SOLUNAR_INSTALL_DIR:-/opt/solunar}"
BIN_DIR="${SOLUNAR_BIN_DIR:-/usr/local/bin}"
SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ENV_FILE="${INSTALL_DIR}/solunar-server.env"

# ---------------------------------------------------------------------------
# Language Selection (starts in English)
# ---------------------------------------------------------------------------
echo "================================================================"
echo "  SolunarDesk v2 Server Installer (Signal v2 / Relay v2)"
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

# Detect init system: systemd vs openrc
INIT_SYS="none"
if command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then
  INIT_SYS="systemd"
elif command -v rc-service >/dev/null 2>&1 && command -v rc-update >/dev/null 2>&1; then
  INIT_SYS="openrc"
elif command -v systemctl >/dev/null 2>&1; then
  INIT_SYS="systemd"
fi

echo ""
msg "Detected init system: ${INIT_SYS}" "检测到系统服务管理器: ${INIT_SYS}"
echo ""

# ---------------------------------------------------------------------------
# Role Selection
# ---------------------------------------------------------------------------
msg "Select deployment role:" "请选择部署角色:"
msg "  1) Signal v2 only          (P2P E2E blind-forwarding signaling)" "  1) 仅部署 Signal v2       (P2P 端到端盲转发信令节点)"
msg "  2) Relay v2 only           (Dedicated private BYOR relay node)"  "  2) 仅部署 Relay v2        (独立私有中继转发节点)"
msg "  3) Signal + Relay + STUN   (All-in-One on this VPS, default)"    "  3) Signal + Relay + STUN  (同机合体部署，默认)"
echo ""
prompt "Enter choice [1/2/3] (default: 3): " "请输入选项 [1/2/3] (默认: 3): "
read -r ROLE_CHOICE || ROLE_CHOICE="3"
[ -z "${ROLE_CHOICE}" ] && ROLE_CHOICE="3"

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

# ---------------------------------------------------------------------------
# Install `solunar-server` Binary
# ---------------------------------------------------------------------------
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

# ---------------------------------------------------------------------------
# Port Helpers
# ---------------------------------------------------------------------------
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
    if ! is_port_busy "$p"; then
      printf '%s' "$p"
      return 0
    fi
  done
  printf '%s' "$1"
}

SIGNAL_PORT="$(pick_free_port 21126 31126 443 8443)"
RELAY_PORT="$(pick_free_port 21127 31127 8444 9443)"
STUN_PORT="$(pick_free_port 3478 3479 13478)"

echo ""
msg "Port configuration:" "端口配置:"
if [ "${DEPLOY_SIGNAL}" -eq 1 ]; then
  prompt "  Signal v2 TCP port [default: ${SIGNAL_PORT}]: " "  Signal v2 TCP 端口 [默认: ${SIGNAL_PORT}]: "
  read -r INPUT_SIGNAL_PORT || INPUT_SIGNAL_PORT=""
  [ -n "${INPUT_SIGNAL_PORT}" ] && SIGNAL_PORT="${INPUT_SIGNAL_PORT}"
fi
if [ "${DEPLOY_RELAY}" -eq 1 ]; then
  prompt "  Relay v2 TCP port  [default: ${RELAY_PORT}]: " "  Relay v2 TCP 端口  [默认: ${RELAY_PORT}]: "
  read -r INPUT_RELAY_PORT || INPUT_RELAY_PORT=""
  [ -n "${INPUT_RELAY_PORT}" ] && RELAY_PORT="${INPUT_RELAY_PORT}"
fi
if [ "${DEPLOY_STUN}" -eq 1 ]; then
  prompt "  STUN UDP port      [default: ${STUN_PORT}]: " "  STUN UDP 端口      [默认: ${STUN_PORT}]: "
  read -r INPUT_STUN_PORT || INPUT_STUN_PORT=""
  [ -n "${INPUT_STUN_PORT}" ] && STUN_PORT="${INPUT_STUN_PORT}"
fi

# ---------------------------------------------------------------------------
# Relay Secret Wizard (when Relay is enabled)
# ---------------------------------------------------------------------------
gen_secret() {
  if command -v openssl >/dev/null 2>&1; then
    openssl rand -hex 32
  elif [ -r /dev/urandom ]; then
    od -An -tx1 -N32 /dev/urandom | tr -d ' \n'
  else
    date +%s%N | sha256sum | awk '{print $1}'
  fi
}

RELAY_SECRET=""
if [ "${DEPLOY_RELAY}" -eq 1 ]; then
  EXISTING_SECRET=""
  if [ -f "${ENV_FILE}" ]; then
    EXISTING_SECRET="$(grep -E '^SOLUNAR_RELAY_SECRET=' "${ENV_FILE}" | head -n1 | cut -d= -f2- || true)"
  fi
  echo ""
  msg "Relay v2 authentication secret (SOLUNAR_RELAY_SECRET):" "Relay v2 鉴权密钥 (SOLUNAR_RELAY_SECRET):"
  if [ -n "${EXISTING_SECRET}" ]; then
    msg "  1) Reuse existing secret from ${ENV_FILE} (default)" "  1) 沿用 ${ENV_FILE} 中已有的密钥 (默认)"
    msg "  2) Generate a brand-new random 64-char secret"       "  2) 重新生成 64 位随机密钥"
    msg "  3) Paste custom secret"                              "  3) 手动粘贴自定义密钥"
    prompt "Enter choice [1/2/3] (default: 1): " "请输入选项 [1/2/3] (默认: 1): "
    read -r SEC_CHOICE || SEC_CHOICE="1"
    [ -z "${SEC_CHOICE}" ] && SEC_CHOICE="1"
    case "${SEC_CHOICE}" in
      1) RELAY_SECRET="${EXISTING_SECRET}" ;;
      2) RELAY_SECRET="$(gen_secret)" ;;
      3)
        prompt "Paste secret: " "请粘贴密钥: "
        read -r RELAY_SECRET
        ;;
      *) RELAY_SECRET="${EXISTING_SECRET}" ;;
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

# ---------------------------------------------------------------------------
# Public IP / Domain Detection
# ---------------------------------------------------------------------------
DETECTED_IP=""
if command -v curl >/dev/null 2>&1; then
  DETECTED_IP="$(curl -4 -fsS --max-time 4 https://api.ipify.org 2>/dev/null || curl -4 -fsS --max-time 4 https://ifconfig.me 2>/dev/null || true)"
fi
echo ""
prompt "Public domain or IP for clients [default: ${DETECTED_IP:-your-vps-ip}]: " "供客户端填写的公网域名或 IP [默认: ${DETECTED_IP:-your-vps-ip}]: "
read -r PUBLIC_HOST || PUBLIC_HOST=""
if [ -z "${PUBLIC_HOST}" ]; then
  PUBLIC_HOST="${DETECTED_IP:-your-vps-ip}"
fi

# ---------------------------------------------------------------------------
# Write Environment File & Register Service
# ---------------------------------------------------------------------------
umask 077
cat > "${ENV_FILE}" <<EOF
SOLUNAR_MODE=${MODE}
SOLUNAR_SIGNAL_BIND=0.0.0.0:${SIGNAL_PORT}
SOLUNAR_RELAY_BIND=0.0.0.0:${RELAY_PORT}
SOLUNAR_STUN_BIND=0.0.0.0:${STUN_PORT}
SOLUNAR_RELAY_SECRET=${RELAY_SECRET}
EOF
chmod 600 "${ENV_FILE}"

EXEC_ARGS="--mode ${MODE}"
[ "${DEPLOY_SIGNAL}" -eq 1 ] && EXEC_ARGS="${EXEC_ARGS} --signal-bind 0.0.0.0:${SIGNAL_PORT}"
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

# ---------------------------------------------------------------------------
# Summary & Client Configuration
# ---------------------------------------------------------------------------
echo ""
echo "================================================================"
msg "  SolunarDesk v2 Deployment Complete!" "  SolunarDesk v2 部署完成！"
echo "================================================================"
msg "Open these ports in your firewall / cloud security group:" "请在服务器防火墙与云安全组中放行以下端口："
[ "${DEPLOY_SIGNAL}" -eq 1 ] && echo "  - Signal v2 : ${SIGNAL_PORT}/TCP"
[ "${DEPLOY_RELAY}" -eq 1 ]  && echo "  - Relay v2  : ${RELAY_PORT}/TCP"
[ "${DEPLOY_STUN}" -eq 1 ]   && echo "  - STUN      : ${STUN_PORT}/UDP"
echo ""
msg "Client settings (SolunarDesk 1.0+ -> Settings -> Network):" "客户端配置（SolunarDesk 1.0+ → 设置 → 网络）："
JSON_SIGNAL=""
JSON_RELAY=""
JSON_RELAY_KEY=""
if [ "${DEPLOY_SIGNAL}" -eq 1 ]; then
  JSON_SIGNAL="${PUBLIC_HOST}:${SIGNAL_PORT}"
  echo "  Signal Server : ${JSON_SIGNAL}"
fi
if [ "${DEPLOY_RELAY}" -eq 1 ]; then
  JSON_RELAY="${PUBLIC_HOST}:${RELAY_PORT}"
  JSON_RELAY_KEY="${RELAY_SECRET}"
  echo "  Relay Server  : ${JSON_RELAY}"
  echo "  Relay Key     : ${JSON_RELAY_KEY}"
fi
echo ""
msg "One-click import JSON (copy & click Import in Settings -> Network):" "一键导入 JSON（复制后在「设置 → 网络」点导入即可）："
printf '{"signal_server":"%s","signal_key":"","relay_server":"%s","relay_key":"%s"}\n' \
  "${JSON_SIGNAL}" "${JSON_RELAY}" "${JSON_RELAY_KEY}"
echo ""
msg "Service logs:" "查看运行日志："
if [ "${INIT_SYS}" = "systemd" ]; then
  echo "  journalctl -u ${SERVICE_NAME} -f"
elif [ "${INIT_SYS}" = "openrc" ]; then
  echo "  rc-service ${SERVICE_NAME} status"
fi
echo "================================================================"
