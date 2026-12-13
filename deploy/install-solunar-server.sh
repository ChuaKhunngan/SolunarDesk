#!/usr/bin/env bash
# SolunarDesk Interactive Server Installer (Signal / Relay / Signal + Relay)
#
# Supports:
#   1) Signal only  (solunar-signal)
#   2) Relay only   (solunar-relay)
#   3) Signal + Relay (All-in-One)
#
# Features:
#   - Automatic detection of existing keys (including legacy hbbs/hbbr keys) with
#     interactive choice to reuse, paste/import, or generate fresh Ed25519 keys.
#   - Host busy-port scanning (`ss -tuln`) to avoid occupied non-443 ports.
#   - Clean systemd service setup + firewall hints + ready-to-paste SolunarDesk
#     client JSON snippet for one-click Import.

set -euo pipefail

INSTALL_DIR="${SOLUNAR_INSTALL_DIR:-/opt/solunar}"
BIN_DIR="${SOLUNAR_BIN_DIR:-/usr/local/bin}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

if [[ "${EUID}" -ne 0 ]]; then
  echo "[ERROR] Please run as root (e.g. sudo bash $0)"
  exit 1
fi

echo "================================================================"
echo "  SolunarDesk Server One-Click Installer (Signal / Relay)"
echo "================================================================"
echo ""
echo "Select deployment role:"
echo "  1) Signal only     (solunar-signal · P2P signaling & NAT punch)"
echo "  2) Relay only      (solunar-relay  · dedicated relay node)"
echo "  3) Signal + Relay  (All-in-One on this server)"
echo ""
read -r -p "Enter choice [1/2/3] (default: 3): " ROLE_CHOICE
ROLE_CHOICE="${ROLE_CHOICE:-3}"

DEPLOY_SIGNAL=0
DEPLOY_RELAY=0
case "${ROLE_CHOICE}" in
  1) DEPLOY_SIGNAL=1 ;;
  2) DEPLOY_RELAY=1 ;;
  3) DEPLOY_SIGNAL=1; DEPLOY_RELAY=1 ;;
  *) echo "[ERROR] Invalid choice: ${ROLE_CHOICE}"; exit 1 ;;
esac

mkdir -p "${INSTALL_DIR}" "${BIN_DIR}"

install_binary() {
  local name="$1"
  if [[ -x "${SCRIPT_DIR}/${name}" ]]; then
    install -m 755 "${SCRIPT_DIR}/${name}" "${BIN_DIR}/${name}"
    echo "[OK] Installed ${name} from ${SCRIPT_DIR}/${name} -> ${BIN_DIR}/${name}"
  elif [[ -x "${BIN_DIR}/${name}" ]]; then
    echo "[OK] Using existing ${BIN_DIR}/${name}"
  else
    echo "[ERROR] Binary '${name}' not found in ${SCRIPT_DIR} or ${BIN_DIR}."
    echo "        Download 'solunar-server-linux-x86_64-musl' from GitHub Actions"
    echo "        and place '${name}' next to this script, then re-run."
    exit 1
  fi
}

[[ "${DEPLOY_SIGNAL}" -eq 1 ]] && install_binary "solunar-signal"
[[ "${DEPLOY_RELAY}" -eq 1 ]] && install_binary "solunar-relay"

# ---------------------------------------------------------------------------
# Key Management Wizard (Reuse / Import / Generate Fresh)
# ---------------------------------------------------------------------------
echo ""
echo "--- Key Management (Ed25519) ---"

EXISTING_KEY_DIR=""
for candidate in "${INSTALL_DIR}" "/var/lib/rustdesk-server" "/opt/rustdesk" "/root"; do
  if [[ -f "${candidate}/id_ed25519" && -f "${candidate}/id_ed25519.pub" ]]; then
    EXISTING_KEY_DIR="${candidate}"
    break
  fi
done

if [[ -n "${EXISTING_KEY_DIR}" ]]; then
  PUB_PREVIEW="$(cat "${EXISTING_KEY_DIR}/id_ed25519.pub")"
  echo "Detected existing Ed25519 keypair in: ${EXISTING_KEY_DIR}"
  echo "  Public Key: ${PUB_PREVIEW}"
  echo ""
  echo "  1) Reuse existing keypair (recommended if upgrading/migrating)"
  echo "  2) Generate brand-new keypair (existing clients must update key)"
  echo "  3) Paste/import a custom keypair manually"
  read -r -p "Select key option [1/2/3] (default: 1): " KEY_CHOICE
  KEY_CHOICE="${KEY_CHOICE:-1}"
else
  echo "No existing Ed25519 keypair found."
  echo "  1) Generate brand-new keypair automatically (default)"
  echo "  2) Paste/import an existing keypair manually"
  read -r -p "Select key option [1/2] (default: 1): " KEY_CHOICE_NEW
  KEY_CHOICE_NEW="${KEY_CHOICE_NEW:-1}"
  if [[ "${KEY_CHOICE_NEW}" == "1" ]]; then
    KEY_CHOICE="2"
  else
    KEY_CHOICE="3"
  fi
fi

case "${KEY_CHOICE}" in
  1)
    if [[ "${EXISTING_KEY_DIR}" != "${INSTALL_DIR}" ]]; then
      cp "${EXISTING_KEY_DIR}/id_ed25519" "${INSTALL_DIR}/id_ed25519"
      cp "${EXISTING_KEY_DIR}/id_ed25519.pub" "${INSTALL_DIR}/id_ed25519.pub"
      chmod 600 "${INSTALL_DIR}/id_ed25519"
      chmod 644 "${INSTALL_DIR}/id_ed25519.pub"
    fi
    echo "[OK] Reusing keypair in ${INSTALL_DIR}"
    ;;
  2)
    rm -f "${INSTALL_DIR}/id_ed25519" "${INSTALL_DIR}/id_ed25519.pub"
    echo "[OK] Will auto-generate a fresh Ed25519 keypair on first start."
    ;;
  3)
    read -r -p "Paste private key (base64, id_ed25519): " PRIV_IN
    read -r -p "Paste public key  (base64, id_ed25519.pub): " PUB_IN
    printf '%s' "${PRIV_IN}" > "${INSTALL_DIR}/id_ed25519"
    printf '%s' "${PUB_IN}" > "${INSTALL_DIR}/id_ed25519.pub"
    chmod 600 "${INSTALL_DIR}/id_ed25519"
    chmod 644 "${INSTALL_DIR}/id_ed25519.pub"
    echo "[OK] Imported custom keypair into ${INSTALL_DIR}"
    ;;
  *)
    echo "[ERROR] Invalid key option"; exit 1 ;;
esac

# ---------------------------------------------------------------------------
# Smart Port Allocation (Avoids occupied host ports for dedicated non-443 ports)
# ---------------------------------------------------------------------------
is_port_busy() {
  local port="$1"
  if command -v ss >/dev/null 2>&1; then
    ss -tuln 2>/dev/null | awk '{print $5}' | grep -Eq "(^|:)${port}$"
  elif command -v netstat >/dev/null 2>&1; then
    netstat -tuln 2>/dev/null | awk '{print $4}' | grep -Eq "(^|:)${port}$"
  else
    return 1
  fi
}

pick_free_port() {
  local preferred=("$@")
  for p in "${preferred[@]}"; do
    if ! is_port_busy "$p"; then
      echo "$p"
      return 0
    fi
  done
  # Dynamic fallback in high ephemeral-safe range 32000..48000
  local candidate
  for _ in $(seq 1 40); do
    candidate=$(( 32000 + RANDOM % 16000 ))
    if ! is_port_busy "${candidate}"; then
      echo "${candidate}"
      return 0
    fi
  done
  echo "${preferred[0]}"
}

echo ""
echo "--- Port Configuration ---"
echo "  1) Anti-firewall 443-first (Signal=443, Relay=8443 if 443 free; auto-skips busy ports)"
echo "  2) Standard + Smart Free Ports (auto-picks free ports from 21116/31116/8443/3478)"
echo "  3) Custom ports"
read -r -p "Select port profile [1/2/3] (default: 1): " PORT_PROFILE
PORT_PROFILE="${PORT_PROFILE:-1}"

SIGNAL_PORT=""
RELAY_PORT=""
case "${PORT_PROFILE}" in
  1)
    if [[ "${DEPLOY_SIGNAL}" -eq 1 ]]; then
      SIGNAL_PORT="$(pick_free_port 443 8443 3478 21116 31116)"
    fi
    if [[ "${DEPLOY_RELAY}" -eq 1 ]]; then
      if [[ "${DEPLOY_SIGNAL}" -eq 1 && "${SIGNAL_PORT}" == "443" ]]; then
        RELAY_PORT="$(pick_free_port 8443 3479 21117 31117)"
      else
        RELAY_PORT="$(pick_free_port 443 8443 21117 31117)"
      fi
    fi
    ;;
  2)
    [[ "${DEPLOY_SIGNAL}" -eq 1 ]] && SIGNAL_PORT="$(pick_free_port 21116 31116 3478 8443)"
    [[ "${DEPLOY_RELAY}" -eq 1 ]] && RELAY_PORT="$(pick_free_port 21117 31117 3479 8444)"
    ;;
  3)
    if [[ "${DEPLOY_SIGNAL}" -eq 1 ]]; then
      read -r -p "Signal port (default 443): " SIGNAL_PORT
      SIGNAL_PORT="${SIGNAL_PORT:-443}"
    fi
    if [[ "${DEPLOY_RELAY}" -eq 1 ]]; then
      read -r -p "Relay port (default 8443): " RELAY_PORT
      RELAY_PORT="${RELAY_PORT:-8443}"
    fi
    ;;
  *)
    echo "[ERROR] Invalid port profile"; exit 1 ;;
esac

PUBLIC_HOST="$(curl -4 -fsSL --max-time 3 https://api.ipify.org 2>/dev/null || hostname -I | awk '{print $1}')"
read -r -p "Public domain or IP for client config (default: ${PUBLIC_HOST}): " USER_HOST
PUBLIC_HOST="${USER_HOST:-${PUBLIC_HOST}}"

# ---------------------------------------------------------------------------
# Systemd Service Creation
# ---------------------------------------------------------------------------
if [[ "${DEPLOY_SIGNAL}" -eq 1 ]]; then
  RELAY_ARG=""
  if [[ "${DEPLOY_RELAY}" -eq 1 ]]; then
    RELAY_ARG="-r ${PUBLIC_HOST}:${RELAY_PORT}"
  fi
  cat > /etc/systemd/system/solunar-signal.service <<EOF
[Unit]
Description=SolunarDesk Signal Server (solunar-signal)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
WorkingDirectory=${INSTALL_DIR}
ExecStart=${BIN_DIR}/solunar-signal -p ${SIGNAL_PORT} -k _ ${RELAY_ARG}
Restart=always
RestartSec=3
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
  systemctl enable --now solunar-signal.service
  echo "[OK] Started solunar-signal.service on port ${SIGNAL_PORT} (TCP+UDP)"
fi

if [[ "${DEPLOY_RELAY}" -eq 1 ]]; then
  cat > /etc/systemd/system/solunar-relay.service <<EOF
[Unit]
Description=SolunarDesk Relay Server (solunar-relay)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
WorkingDirectory=${INSTALL_DIR}
ExecStart=${BIN_DIR}/solunar-relay -p ${RELAY_PORT} -k _
Restart=always
RestartSec=3
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
  systemctl enable --now solunar-relay.service
  echo "[OK] Started solunar-relay.service on port ${RELAY_PORT} (TCP)"
fi

# Wait briefly for key generation if fresh
for _ in $(seq 1 15); do
  [[ -f "${INSTALL_DIR}/id_ed25519.pub" ]] && break
  sleep 0.3
done

PUB_KEY=""
if [[ -f "${INSTALL_DIR}/id_ed25519.pub" ]]; then
  PUB_KEY="$(tr -d '\r\n' < "${INSTALL_DIR}/id_ed25519.pub")"
fi

echo ""
echo "================================================================"
echo "  Deployment Complete!"
echo "================================================================"
echo "  Working Dir : ${INSTALL_DIR}"
echo "  Public Key  : ${PUB_KEY}"
[[ "${DEPLOY_SIGNAL}" -eq 1 ]] && echo "  Signal Port : ${SIGNAL_PORT} (open TCP & UDP in firewall / cloud SG)"
[[ "${DEPLOY_RELAY}" -eq 1 ]] && echo "  Relay Port  : ${RELAY_PORT} (open TCP in firewall / cloud SG)"
echo ""
echo "  Copy & click [Import] in SolunarDesk -> Settings -> Network:"
echo ""
if [[ "${DEPLOY_SIGNAL}" -eq 1 && "${DEPLOY_RELAY}" -eq 1 ]]; then
  cat <<JSON
{"signal_server":"${PUBLIC_HOST}","signal_key":"${PUB_KEY}","relay_server":"${PUBLIC_HOST}:${RELAY_PORT}","relay_key":""}
JSON
elif [[ "${DEPLOY_SIGNAL}" -eq 1 ]]; then
  cat <<JSON
{"signal_server":"${PUBLIC_HOST}","signal_key":"${PUB_KEY}","relay_server":"","relay_key":""}
JSON
else
  cat <<JSON
{"relay_server":"${PUBLIC_HOST}:${RELAY_PORT}","relay_key":"${PUB_KEY}"}
JSON
fi
echo ""
echo "  Useful commands:"
[[ "${DEPLOY_SIGNAL}" -eq 1 ]] && echo "    journalctl -u solunar-signal -f"
[[ "${DEPLOY_RELAY}" -eq 1 ]] && echo "    journalctl -u solunar-relay -f"
echo "================================================================"
