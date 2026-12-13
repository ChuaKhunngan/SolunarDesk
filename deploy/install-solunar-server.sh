#!/bin/sh
# SolunarDesk Interactive Server Installer (Signal / Relay / Signal + Relay)
#
# POSIX sh compatible: works on Debian/Ubuntu/CentOS (systemd) and Alpine Linux (OpenRC)
# without requiring bash.
#
# Features:
#   - Bilingual interactive wizard (starts in English: English / 简体中文).
#   - Role selector: Signal only / Relay only / Signal + Relay (All-in-One).
#   - Ed25519 key wizard: auto-detect existing keys, reuse / generate fresh / paste custom.
#   - Busy-port avoidance (`ss` / `netstat`) for dedicated non-443 ports.
#   - Auto-detects systemd vs OpenRC, enables & starts services, prints ready-to-paste JSON.

set -eu

INSTALL_DIR="${SOLUNAR_INSTALL_DIR:-/opt/solunar}"
BIN_DIR="${SOLUNAR_BIN_DIR:-/usr/local/bin}"
SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"

# ---------------------------------------------------------------------------
# Language Selection (starts in English)
# ---------------------------------------------------------------------------
echo "================================================================"
echo "  SolunarDesk Server Installer (Signal / Relay)"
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

# Bilingual print helper: msg "English text" "中文文本"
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
msg "  1) Signal only     (solunar-signal · P2P signaling & NAT punch)" "  1) 仅部署 Signal   (solunar-signal · P2P 信令与打洞协调)"
msg "  2) Relay only      (solunar-relay  · dedicated relay node)"      "  2) 仅部署 Relay    (solunar-relay  · 独立中继转发节点)"
msg "  3) Signal + Relay  (All-in-One on this server)"                  "  3) Signal + Relay  (同机合体部署)"
echo ""
prompt "Enter choice [1/2/3] (default: 3): " "请输入选项 [1/2/3] (默认: 3): "
read -r ROLE_CHOICE || ROLE_CHOICE="3"
[ -z "${ROLE_CHOICE}" ] && ROLE_CHOICE="3"

DEPLOY_SIGNAL=0
DEPLOY_RELAY=0
case "${ROLE_CHOICE}" in
  1) DEPLOY_SIGNAL=1 ;;
  2) DEPLOY_RELAY=1 ;;
  3) DEPLOY_SIGNAL=1; DEPLOY_RELAY=1 ;;
  *)
    msg "[ERROR] Invalid choice: ${ROLE_CHOICE}" "[错误] 无效选项: ${ROLE_CHOICE}"
    exit 1
    ;;
esac

mkdir -p "${INSTALL_DIR}" "${BIN_DIR}"

install_binary() {
  bin_name="$1"
  if [ -f "${SCRIPT_DIR}/${bin_name}" ]; then
    chmod 755 "${SCRIPT_DIR}/${bin_name}"
    cp "${SCRIPT_DIR}/${bin_name}" "${BIN_DIR}/${bin_name}"
    chmod 755 "${BIN_DIR}/${bin_name}"
    msg "[OK] Installed ${bin_name} -> ${BIN_DIR}/${bin_name}" "[完成] 已安装 ${bin_name} -> ${BIN_DIR}/${bin_name}"
  elif [ -x "${BIN_DIR}/${bin_name}" ]; then
    msg "[OK] Using existing ${BIN_DIR}/${bin_name}" "[完成] 沿用已安装的 ${BIN_DIR}/${bin_name}"
  else
    msg "[ERROR] Binary '${bin_name}' not found in ${SCRIPT_DIR} or ${BIN_DIR}." "[错误] 在 ${SCRIPT_DIR} 或 ${BIN_DIR} 中未找到二进制文件 '${bin_name}'。"
    msg "        Download 'solunar-server-linux-x86_64-musl' from GitHub Actions and place '${bin_name}' next to this script." "        请从 GitHub Actions 下载 'solunar-server-linux-x86_64-musl' 并将 '${bin_name}' 放在本脚本同级目录后重试。"
    exit 1
  fi
}

[ "${DEPLOY_SIGNAL}" -eq 1 ] && install_binary "solunar-signal"
[ "${DEPLOY_RELAY}" -eq 1 ] && install_binary "solunar-relay"

# ---------------------------------------------------------------------------
# Key Management Wizard (Reuse / Generate Fresh / Paste Custom)
# ---------------------------------------------------------------------------
echo ""
msg "--- Key Management (Ed25519) ---" "--- 密钥管理 (Ed25519) ---"

EXISTING_KEY_DIR=""
for candidate in "${INSTALL_DIR}" "/var/lib/solunar-signal" "/var/lib/rustdesk-server" "/opt/rustdesk" "/root"; do
  if [ -f "${candidate}/id_ed25519" ] && [ -f "${candidate}/id_ed25519.pub" ]; then
    EXISTING_KEY_DIR="${candidate}"
    break
  fi
done

if [ -n "${EXISTING_KEY_DIR}" ]; then
  PUB_PREVIEW="$(tr -d '\r\n' < "${EXISTING_KEY_DIR}/id_ed25519.pub")"
  msg "Detected existing Ed25519 keypair in: ${EXISTING_KEY_DIR}" "检测到已有 Ed25519 密钥对: ${EXISTING_KEY_DIR}"
  msg "  Public Key: ${PUB_PREVIEW}" "  公钥: ${PUB_PREVIEW}"
  echo ""
  msg "  1) Reuse existing keypair (recommended if upgrading/migrating)" "  1) 沿用已有密钥（升级/迁移推荐，客户端无需换 Key）"
  msg "  2) Generate brand-new keypair (clients must update key)"        "  2) 重新生成全新密钥（客户端需同步更新公钥）"
  msg "  3) Paste/import a custom keypair manually"                      "  3) 手动粘贴导入已有密钥对"
  prompt "Select key option [1/2/3] (default: 1): " "请选择密钥方式 [1/2/3] (默认: 1): "
  read -r KEY_CHOICE || KEY_CHOICE="1"
  [ -z "${KEY_CHOICE}" ] && KEY_CHOICE="1"
else
  msg "No existing Ed25519 keypair found." "未检测到已有 Ed25519 密钥对。"
  msg "  1) Generate brand-new keypair automatically (default)" "  1) 自动生成全新密钥对（默认）"
  msg "  2) Paste/import an existing keypair manually"          "  2) 手动粘贴导入已有密钥对"
  prompt "Select key option [1/2] (default: 1): " "请选择密钥方式 [1/2] (默认: 1): "
  read -r KEY_CHOICE_NEW || KEY_CHOICE_NEW="1"
  [ -z "${KEY_CHOICE_NEW}" ] && KEY_CHOICE_NEW="1"
  if [ "${KEY_CHOICE_NEW}" = "1" ]; then
    KEY_CHOICE="2"
  else
    KEY_CHOICE="3"
  fi
fi

case "${KEY_CHOICE}" in
  1)
    if [ "${EXISTING_KEY_DIR}" != "${INSTALL_DIR}" ]; then
      cp "${EXISTING_KEY_DIR}/id_ed25519" "${INSTALL_DIR}/id_ed25519"
      cp "${EXISTING_KEY_DIR}/id_ed25519.pub" "${INSTALL_DIR}/id_ed25519.pub"
      chmod 600 "${INSTALL_DIR}/id_ed25519"
      chmod 644 "${INSTALL_DIR}/id_ed25519.pub"
    fi
    msg "[OK] Reusing keypair in ${INSTALL_DIR}" "[完成] 将沿用 ${INSTALL_DIR} 中的密钥对"
    ;;
  2)
    rm -f "${INSTALL_DIR}/id_ed25519" "${INSTALL_DIR}/id_ed25519.pub"
    msg "[OK] Will auto-generate a fresh Ed25519 keypair on first start." "[完成] 首次启动时将自动生成全新的 Ed25519 密钥对。"
    ;;
  3)
    prompt "Paste private key (base64, id_ed25519): " "请粘贴私钥 (base64, id_ed25519): "
    read -r PRIV_IN
    prompt "Paste public key  (base64, id_ed25519.pub): " "请粘贴公钥 (base64, id_ed25519.pub): "
    read -r PUB_IN
    printf '%s' "${PRIV_IN}" > "${INSTALL_DIR}/id_ed25519"
    printf '%s' "${PUB_IN}" > "${INSTALL_DIR}/id_ed25519.pub"
    chmod 600 "${INSTALL_DIR}/id_ed25519"
    chmod 644 "${INSTALL_DIR}/id_ed25519.pub"
    msg "[OK] Imported custom keypair into ${INSTALL_DIR}" "[完成] 已将自定义密钥对写入 ${INSTALL_DIR}"
    ;;
  *)
    msg "[ERROR] Invalid key option" "[错误] 无效的密钥选项"
    exit 1
    ;;
esac

# ---------------------------------------------------------------------------
# Smart Port Allocation (Avoids occupied host ports)
# ---------------------------------------------------------------------------
is_port_busy() {
  port="$1"
  if command -v ss >/dev/null 2>&1; then
    ss -tuln 2>/dev/null | awk '{print $5}' | grep -Eq "(^|:)${port}$"
  elif command -v netstat >/dev/null 2>&1; then
    netstat -tuln 2>/dev/null | awk '{print $4}' | grep -Eq "(^|:)${port}$"
  else
    return 1
  fi
}

rand_high_port() {
  if [ -r /dev/urandom ] && command -v od >/dev/null 2>&1; then
    num="$(od -An -N2 -tu2 /dev/urandom | tr -d ' \n')"
    echo $(( 32000 + (num % 16000) ))
  else
    echo $(( 32000 + ($$ % 16000) ))
  fi
}

pick_free_port() {
  for p in "$@"; do
    if ! is_port_busy "$p"; then
      echo "$p"
      return 0
    fi
  done
  i=0
  while [ "$i" -lt 40 ]; do
    candidate="$(rand_high_port)"
    if ! is_port_busy "${candidate}"; then
      echo "${candidate}"
      return 0
    fi
    i=$((i + 1))
  done
  echo "$1"
}

echo ""
msg "--- Port Configuration ---" "--- 端口配置 ---"
msg "  1) Anti-firewall 443-first (Signal=443, Relay=8443; auto-skips occupied host ports)" "  1) 抗封锁 443 优先（Signal=443，Relay=8443；自动避开本机已占用端口）"
msg "  2) Standard + Smart Free Ports (auto-picks free ports from 21116/31116/8443/3478)"   "  2) 标准与智能空闲端口（从 21116/31116/8443/3478 自动挑选空闲端口）"
msg "  3) Custom ports"                                                                     "  3) 手动指定端口"
prompt "Select port profile [1/2/3] (default: 1): " "请选择端口方案 [1/2/3] (默认: 1): "
read -r PORT_PROFILE || PORT_PROFILE="1"
[ -z "${PORT_PROFILE}" ] && PORT_PROFILE="1"

SIGNAL_PORT=""
RELAY_PORT=""
case "${PORT_PROFILE}" in
  1)
    if [ "${DEPLOY_SIGNAL}" -eq 1 ]; then
      SIGNAL_PORT="$(pick_free_port 443 8443 3478 21116 31116)"
    fi
    if [ "${DEPLOY_RELAY}" -eq 1 ]; then
      if [ "${DEPLOY_SIGNAL}" -eq 1 ] && [ "${SIGNAL_PORT}" = "443" ]; then
        RELAY_PORT="$(pick_free_port 8443 3479 21117 31117)"
      else
        RELAY_PORT="$(pick_free_port 443 8443 21117 31117)"
      fi
    fi
    ;;
  2)
    [ "${DEPLOY_SIGNAL}" -eq 1 ] && SIGNAL_PORT="$(pick_free_port 21116 31116 3478 8443)"
    [ "${DEPLOY_RELAY}" -eq 1 ] && RELAY_PORT="$(pick_free_port 21117 31117 3479 8444)"
    ;;
  3)
    if [ "${DEPLOY_SIGNAL}" -eq 1 ]; then
      prompt "Signal port (default 443): " "Signal 端口 (默认 443): "
      read -r SIGNAL_PORT || SIGNAL_PORT="443"
      [ -z "${SIGNAL_PORT}" ] && SIGNAL_PORT="443"
    fi
    if [ "${DEPLOY_RELAY}" -eq 1 ]; then
      prompt "Relay port (default 8443): " "Relay 端口 (默认 8443): "
      read -r RELAY_PORT || RELAY_PORT="8443"
      [ -z "${RELAY_PORT}" ] && RELAY_PORT="8443"
    fi
    ;;
  *)
    msg "[ERROR] Invalid port profile" "[错误] 无效的端口方案"
    exit 1
    ;;
esac

PUBLIC_HOST=""
if command -v curl >/dev/null 2>&1; then
  PUBLIC_HOST="$(curl -4 -fsSL --max-time 3 https://api.ipify.org 2>/dev/null || true)"
elif command -v wget >/dev/null 2>&1; then
  PUBLIC_HOST="$(wget -qO- --timeout=3 https://api.ipify.org 2>/dev/null || true)"
fi
if [ -z "${PUBLIC_HOST}" ]; then
  PUBLIC_HOST="$(hostname -i 2>/dev/null | awk '{print $1}' || echo "127.0.0.1")"
fi
prompt "Public domain or IP for client config (default: ${PUBLIC_HOST}): " "客户端连接的公网域名或 IP (默认: ${PUBLIC_HOST}): "
read -r USER_HOST || USER_HOST=""
[ -n "${USER_HOST}" ] && PUBLIC_HOST="${USER_HOST}"

# ---------------------------------------------------------------------------
# Service Installation (systemd / OpenRC)
# ---------------------------------------------------------------------------
install_service() {
  svc_name="$1"
  svc_desc="$2"
  svc_bin="$3"
  svc_args="$4"

  if [ "${INIT_SYS}" = "systemd" ]; then
    cat > "/etc/systemd/system/${svc_name}.service" <<EOF
[Unit]
Description=${svc_desc}
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
WorkingDirectory=${INSTALL_DIR}
ExecStart=${svc_bin} ${svc_args}
Restart=always
RestartSec=3
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    systemctl enable --now "${svc_name}.service"
    systemctl restart "${svc_name}.service"
  elif [ "${INIT_SYS}" = "openrc" ]; then
    cat > "/etc/init.d/${svc_name}" <<EOF
#!/sbin/openrc-run

name="${svc_name}"
description="${svc_desc}"
command="${svc_bin}"
command_args="${svc_args}"
command_background="yes"
directory="${INSTALL_DIR}"
pidfile="/run/${svc_name}.pid"
output_log="/var/log/${svc_name}.log"
error_log="/var/log/${svc_name}.err"

depend() {
    need net
    after firewall
}
EOF
    chmod 755 "/etc/init.d/${svc_name}"
    rc-update add "${svc_name}" default >/dev/null 2>&1 || true
    rc-service "${svc_name}" restart
  else
    msg "[WARN] Neither systemd nor OpenRC detected; starting ${svc_name} in background via nohup." "[警告] 未检测到 systemd 或 OpenRC，将通过 nohup 后台启动 ${svc_name}。"
    (cd "${INSTALL_DIR}" && nohup "${svc_bin}" ${svc_args} >/var/log/"${svc_name}".log 2>&1 &)
  fi
}

if [ "${DEPLOY_SIGNAL}" -eq 1 ]; then
  SIGNAL_ARGS="-p ${SIGNAL_PORT} -k _"
  if [ "${DEPLOY_RELAY}" -eq 1 ]; then
    SIGNAL_ARGS="${SIGNAL_ARGS} -r ${PUBLIC_HOST}:${RELAY_PORT}"
  fi
  install_service "solunar-signal" "SolunarDesk Signal Server" "${BIN_DIR}/solunar-signal" "${SIGNAL_ARGS}"
  msg "[OK] solunar-signal is running on port ${SIGNAL_PORT} (TCP+UDP)" "[完成] solunar-signal 已启动，监听端口 ${SIGNAL_PORT} (TCP+UDP)"
fi

if [ "${DEPLOY_RELAY}" -eq 1 ]; then
  RELAY_ARGS="-p ${RELAY_PORT} -k _"
  install_service "solunar-relay" "SolunarDesk Relay Server" "${BIN_DIR}/solunar-relay" "${RELAY_ARGS}"
  msg "[OK] solunar-relay is running on port ${RELAY_PORT} (TCP)" "[完成] solunar-relay 已启动，监听端口 ${RELAY_PORT} (TCP)"
fi

# Wait briefly for key generation if fresh
i=0
while [ "$i" -lt 15 ]; do
  [ -f "${INSTALL_DIR}/id_ed25519.pub" ] && break
  sleep 0.3
  i=$((i + 1))
done

PUB_KEY=""
if [ -f "${INSTALL_DIR}/id_ed25519.pub" ]; then
  PUB_KEY="$(tr -d '\r\n' < "${INSTALL_DIR}/id_ed25519.pub")"
fi

echo ""
echo "================================================================"
msg "  Deployment Complete!" "  部署完成！"
echo "================================================================"
msg "  Working Dir : ${INSTALL_DIR}" "  工作目录    : ${INSTALL_DIR}"
msg "  Public Key  : ${PUB_KEY}"     "  服务器公钥  : ${PUB_KEY}"
if [ "${DEPLOY_SIGNAL}" -eq 1 ]; then
  SIGNAL_ONLINE_PORT=$((SIGNAL_PORT - 1))
  msg "  Signal Port : ${SIGNAL_PORT} (TCP & UDP) + ${SIGNAL_ONLINE_PORT} (TCP, online status & NAT test)" \
      "  Signal 端口 : ${SIGNAL_PORT}（放行 TCP 与 UDP）+ ${SIGNAL_ONLINE_PORT}（放行 TCP，用于设备在线状态与 NAT 检测）"
fi
if [ "${DEPLOY_RELAY}" -eq 1 ]; then
  msg "  Relay Port  : ${RELAY_PORT} (open TCP in firewall / cloud SG)"        "  Relay 端口  : ${RELAY_PORT}（请在防火墙/云安全组放行 TCP）"
fi
echo ""
msg "  Copy & click [Import] in SolunarDesk -> Settings -> Network:" "  复制下面 JSON，在 SolunarDesk -> 设置 -> 网络 点击「导入」即可一键配置:"
echo ""
if [ "${DEPLOY_SIGNAL}" -eq 1 ] && [ "${DEPLOY_RELAY}" -eq 1 ]; then
  printf '{"signal_server":"%s","signal_key":"%s","relay_server":"%s:%s","relay_key":""}\n' "${PUBLIC_HOST}" "${PUB_KEY}" "${PUBLIC_HOST}" "${RELAY_PORT}"
elif [ "${DEPLOY_SIGNAL}" -eq 1 ]; then
  printf '{"signal_server":"%s","signal_key":"%s","relay_server":"","relay_key":""}\n' "${PUBLIC_HOST}" "${PUB_KEY}"
else
  printf '{"relay_server":"%s:%s","relay_key":"%s"}\n' "${PUBLIC_HOST}" "${RELAY_PORT}" "${PUB_KEY}"
fi
echo ""
msg "  Useful commands:" "  常用查看日志命令:"
if [ "${INIT_SYS}" = "systemd" ]; then
  [ "${DEPLOY_SIGNAL}" -eq 1 ] && echo "    journalctl -u solunar-signal -f"
  [ "${DEPLOY_RELAY}" -eq 1 ] && echo "    journalctl -u solunar-relay -f"
elif [ "${INIT_SYS}" = "openrc" ]; then
  [ "${DEPLOY_SIGNAL}" -eq 1 ] && echo "    rc-service solunar-signal status && tail -f /var/log/solunar-signal.log"
  [ "${DEPLOY_RELAY}" -eq 1 ] && echo "    rc-service solunar-relay status && tail -f /var/log/solunar-relay.log"
fi
echo "================================================================"
