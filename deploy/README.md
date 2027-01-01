# Self-Hosting SolunarDesk v2 Server (Linux VPS)

SolunarDesk 1.0+ ships with a built-in default signaling service so you can start immediately, or you can self-host your own **`solunar-server`** (Signal v2 WSS/WS + optional BYOR Relay v2 + optional RFC 5389 STUN) on any Linux VPS (`x86_64` or `arm64`) using the interactive installer [`install-solunar-server.sh`](./install-solunar-server.sh).

> [!CAUTION]
> # ⚠️ BREAKING CHANGE: SolunarDesk 1.0.0 / Server v2 IS NOT COMPATIBLE WITH v0.7.0 AND EARLIER
>
> `solunar-server v2` serves **SolunarDesk 1.0.0+ (Protocol v2)** only. Clients on `v0.7.0` or earlier **cannot** connect to `solunar-server v2`, and `v1.0.0` clients **cannot** connect to legacy `rustdesk-server` (`hbbs`/`hbbr`) or `v0.7.0` servers. Upgrade both server and all clients together.

## Highlights

- **Single static pure-Rust binary (`solunar-server v2.0.1`)** — zero OpenSSL, SQLite, or runtime dependencies; runs on any Linux distro (`x86_64` and `aarch64` / ARM64).
- **Native RFC 6455 WebSocket + Raw TCP auto-detection** — `solunar-server` natively speaks WebSocket (`wss://` / `ws://`) on the same listening port while automatically accepting legacy raw TCP (`ip:port`) clients for backward compatibility.
- **Universal 3-mode installer**:
  - **Domain + port 443 free (clean VPS)**: one-click **443 WSS** with automatic Let's Encrypt TLS & 90-day renewal via an isolated `solunar-caddy` proxy (`wss://<domain>/v2` → `127.0.0.1:21126`).
  - **Domain + port 443 busy (shared VPS)**: coexists with existing Nginx / Caddy / Apache / 1Panel without touching port 443; binds Signal to `127.0.0.1:21126` and prints ready-to-paste reverse-proxy snippets (`wss://<domain>/v2`).
  - **Bare IP / LAN / intranet**: zero-TLS direct WebSocket (`ws://<ip>:21126/v2`) with automatic raw-TCP compatibility.
- **Decoupled topologies** — run **Signal v2 only**, **Relay v2 only**, or **Signal + Relay + STUN (All-in-One)** on one VPS.
- **Zero-knowledge, authenticated signaling** — `solunar-server` verifies **Ed25519** device identities (persisted to `/opt/solunar/signal-owners.tsv`), pairs with client-side **fail-closed TOFU server key pinning**, and blind-forwards E2E-encrypted `SSV2` envelopes without ever decrypting session keys or payloads.
- **POSIX `sh` installer** — works out of the box on Debian, Ubuntu, CentOS/RHEL (`systemd`), and Alpine Linux (`OpenRC`).

## Prerequisites

- A 64-bit Linux VPS (`x86_64` or `aarch64`) with `root` / `sudo` access and a public IP or domain.
- The `solunar-server-v2-linux-<arch>-musl` package from [**GitHub Releases**](https://github.com/ChuaKhunngan/SolunarDesk/releases) (or GitHub Actions workflow `Build Server v2 (solunar-server)`), containing `solunar-server` and `install-solunar-server.sh`.

## Step-by-Step Deployment

### 1. Prepare the Binary and Script

```sh
mkdir -p ~/solunar-deploy && cd ~/solunar-deploy
# Place solunar-server and install-solunar-server.sh in this directory
chmod +x solunar-server install-solunar-server.sh
```

### 2. Run the Interactive Installer

```sh
sudo sh ./install-solunar-server.sh
```

The wizard walks you through:

1. **Language**: `1) English` (default) or `2) Simplified Chinese`.
2. **Deployment Role**:
   - `1) Signal v2 only` — runs `solunar-server --mode signal` (pure P2P signaling & online status).
   - `2) Relay v2 only` — runs `solunar-server --mode relay` (dedicated private relay node with HMAC authentication).
   - `3) Signal + Relay + STUN` *(default)* — runs `solunar-server --mode all` on a single host.
3. **Public Domain or IP**: auto-detects your VPS IPv4 address or accepts a domain name pointing to the VPS.
4. **Signal v2 Transport Mode** *(when Signal is enabled)*:
   - **Domain + 443 free**: offers automatic **443 WSS** via isolated `solunar-caddy` (recommended), existing reverse proxy, or direct `ws://`.
   - **Domain + 443 busy**: binds Signal to `127.0.0.1` and prints ready-to-paste Nginx & Caddy snippets for `/v2`.
   - **Bare IP / LAN**: binds Signal to `0.0.0.0:21126` for direct `ws://` (and legacy raw TCP).
5. **Ports**: auto-detects free ports (defaults: Signal `21126/TCP`, Relay `21127/TCP`, STUN `3478/UDP`) or lets you pick custom ports.
6. **Relay Secret** *(when Relay is enabled)*: auto-generates a 64-char random `SOLUNAR_RELAY_SECRET`, reuses an existing one in `/opt/solunar/solunar-server.env`, or accepts a custom secret.

### 3. Open Firewall & Cloud Security Group Ports

| Component | Default Port | Protocol | Purpose |
| :--- | :---: | :---: | :--- |
| **Signal v2 (WSS mode)** | `443` *(+ `80` for ACME)* | **TCP** | Standard HTTPS/WSS 443 signaling (`wss://<domain>/v2`) |
| **Signal v2 (Direct WS mode)** | `21126` | **TCP** | Direct WS / raw-TCP signaling (`ws://<ip>:21126/v2`) |
| **Relay v2** *(optional)* | `21127` | **TCP** | Private authenticated fallback relay (BYOR) |
| **STUN** *(optional)* | `3478` | **UDP** | RFC 5389 NAT reflexive address discovery |

### 4. Reconfigure, Export JSON, or Uninstall Anytime

The installer automatically saves a copy of itself to `/opt/solunar/install-solunar-server.sh`. Re-running it on an installed host opens an interactive management menu (works on both `systemd` and `OpenRC` Linux distros):

```sh
sudo sh /opt/solunar/install-solunar-server.sh
```

- **Reconfigure / Redeploy / Switch Role**: stops and removes the old role service (and `solunar-caddy` if present) before probing ports so ports don't shift and duplicate services aren't left behind, while preserving your previous ports, host, and Relay secret as defaults.
- **View Status & Export Client JSON**: checks `systemd` / `OpenRC` service status and reprints the one-click import JSON (and reverse-proxy snippets if in proxy mode).
- **Restart Service**: restarts the active service(s).
- **One-Click Uninstall**: stops, disables, and removes the service unit(s) and binary, with an option to remove or keep `/opt/solunar`.

Non-interactive flags are also supported: `--install`, `--status`, `--restart`, `--uninstall`, `--en` / `--zh`, and `-y`.

### 5. Configure SolunarDesk Clients

Import the one-click client JSON printed by the installer into **SolunarDesk → Settings → Network** (works directly with existing SolunarDesk 1.0+ clients — no client upgrade required), or enter the values manually:

- **Solunar Signal v2**: `wss://<your-domain>/v2` or `ws://<your-vps-ip>:21126/v2` (`SOLUNAR_SIGNAL_V2_ADDR`)
- **Solunar Relay v2** *(optional)*: `<your-vps-ip-or-domain>:21127` (`SOLUNAR_RELAY_V2_ADDR`)
- **Relay Secret** *(if using Relay)*: `SOLUNAR_RELAY_V2_SECRET`

## Building from Source (Optional)

If you prefer to compile `solunar-server` yourself on Linux:

```sh
cargo build --release -p solunar-server --bin solunar-server
# Output: target/release/solunar-server
```
