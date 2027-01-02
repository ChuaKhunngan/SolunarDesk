# Self-Hosting SolunarDesk v2 Server (Linux VPS)

SolunarDesk 1.0+ ships with a built-in default signaling service so you can start immediately, or you can self-host your own **`solunar-server`** (Signal v2 + BYOR Relay v2 + optional RFC 5389 STUN) on any Linux VPS (`x86_64` or `arm64`) by downloading the pre-built server package attached to each [**GitHub Release**](https://github.com/ChuaKhunngan/SolunarDesk/releases).

> [!CAUTION]
> # BREAKING CHANGE: SolunarDesk 1.0.0 / Server v2 IS NOT COMPATIBLE WITH v0.7.0 AND EARLIER
>
> `solunar-server v2` serves **SolunarDesk 1.0.0+ (Protocol v2)** only. Clients on `v0.7.0` or earlier **cannot** connect to `solunar-server v2`, and `v1.0.0+` clients **cannot** connect to legacy `rustdesk-server` (`hbbs`/`hbbr`) or `v0.7.0` servers. Upgrade both server and all clients together.

## Highlights

- **Single static pure-Rust binary (`solunar-server`)** — zero OpenSSL, SQLite, or runtime dependencies; runs on any Linux distro (`x86_64` and `aarch64` / ARM64), including Alpine Linux (`musl`).
- **Unified WebSocket + Raw TCP auto-detection on both Signal & Relay** — both Signal v2 and Relay v2 natively accept RFC 6455 WebSocket (`wss://` / `ws://`), HTTP `200 OK` health checks, and legacy raw TCP (`ip:port`) on the same listening port.
- **Single-domain 443 WSS multiplexing** — behind Caddy or Nginx, Signal (`/v2`) and Relay (`/relay`) share a single HTTPS 443 port (`wss://<domain>/v2` and `wss://<domain>/relay`) with zero extra open ports needed.
- **4 flexible independent roles** — deploy only what you need:
  1. `signal` — Signal v2 only (pure P2P signaling & online status)
  2. `relay` — Relay v2 only (private authenticated fallback relay, pairs with default or another Signal server)
  3. `signal+relay` *(recommended default)* — Signal v2 + Relay v2 on one host
  4. `all` — Signal v2 + Relay v2 + RFC 5389 STUN
- **End-to-end security preserved** — Ed25519 challenge-response registration with persistent ID ownership (`/opt/solunar/signal-owners.tsv`), fail-closed TOFU host key pinning, hybrid `X25519 + ML-KEM-768` (FIPS 203) signaling envelopes, HMAC-SHA256 Relay auth, and E2E-encrypted Relay streams.
- **Universal POSIX `sh` installer** — works out of the box on Alpine Linux (`OpenRC`), Debian/Ubuntu, RHEL/CentOS/Rocky/Alma/Fedora, Arch, and openSUSE (`systemd`). Automatic Caddy fallback downloads the official static release binary if the system package manager cannot install Caddy.

## Prerequisites

- A 64-bit Linux VPS (`x86_64` or `aarch64`) with `root` / `sudo` access and a public domain (recommended for 443 WSS) or IP.
- The matching **`solunar-server-v2-linux-x86_64-musl`** or **`solunar-server-v2-linux-aarch64-musl`** server package from [**GitHub Releases**](https://github.com/ChuaKhunngan/SolunarDesk/releases). Every release ships with the compiled `solunar-server` binary, the matching `install-solunar-server.sh` installer, and `solunar-server.sha256.txt` already bundled together — **do not download `install-solunar-server.sh` separately**.

## Step-by-Step Deployment

### 1. Download & Extract the Server Package

Download `solunar-server-v2-linux-<arch>-musl.zip` (matching your VPS architecture: `x86_64` or `aarch64`) from [**GitHub Releases**](https://github.com/ChuaKhunngan/SolunarDesk/releases), upload it to your VPS, and extract it:

```sh
mkdir -p ~/solunar-deploy && cd ~/solunar-deploy
unzip /path/to/solunar-server-v2-linux-<arch>-musl.zip
# Optional: verify checksum
sha256sum -c solunar-server.sha256.txt
chmod +x solunar-server install-solunar-server.sh
```

### 2. Run the Interactive Installer

```sh
sudo sh ./install-solunar-server.sh
```

The wizard walks you through:

1. **Language**: Simplified Chinese or English.
2. **Deployment Role**:
   - `1) Signal v2 only` (`--mode signal`)
   - `2) Relay v2 only` (`--mode relay`)
   - `3) Signal + Relay` (`--mode signal+relay`, recommended default)
   - `4) All-in-One: Signal + Relay + STUN` (`--mode all`)
3. **Public Domain or IP**: enter a domain pointing to your VPS (enables automatic 443 WSS) or an IP address (uses direct `ws://` / TCP).
4. **Transport Mode** *(when using a domain)*:
   - **Automatic 443 WSS via isolated Caddy** *(recommended when port 443 is free)*: routes `/relay*` → Relay and `/v2*` → Signal with automatic Let's Encrypt TLS.
   - **Behind existing reverse proxy**: binds to `127.0.0.1` and prints ready-to-paste Nginx & Caddy snippets.
   - **Direct WS/TCP**: binds directly to `0.0.0.0` without TLS.
5. **Ports & Keys**: auto-picks free ports (`21126` Signal, `21127` Relay, `3478/UDP` STUN), lets you press Enter to auto-generate (or type a custom) `SOLUNAR_SIGNAL_SECRET` (or `none` to leave Signal open) and `SOLUNAR_RELAY_SECRET`.

Non-interactive deployment is also supported:

```sh
sudo sh ./install-solunar-server.sh --install -y \
  --mode signal+relay \
  --host your-domain.example \
  --transport caddy
```

### 3. Open Firewall / Security Group Ports

| Mode | Port | Protocol | Purpose |
| :--- | :---: | :---: | :--- |
| **443 WSS (Caddy / Proxy)** | `443` *(+ `80` for ACME)* | **TCP** | Unified HTTPS/WSS 443 for Signal (`/v2`) and Relay (`/relay`) |
| **Direct Mode (Signal)** | `21126` | **TCP** | Direct WS / raw-TCP Signal v2 |
| **Direct Mode (Relay)** | `21127` | **TCP** | Direct WS / raw-TCP Relay v2 |
| **STUN** *(only in `all` mode)* | `3478` | **UDP** | RFC 5389 NAT reflexive address discovery |

### 4. Configure SolunarDesk Clients (4-Field Network Settings)

Open **SolunarDesk → Settings → Network** and either import the one-click JSON printed by the installer or fill in the 4 fields:

1. **Signal Server**: `wss://<domain>/v2` (or leave default if deploying Relay only)
2. **Signal Key**: `<SOLUNAR_SIGNAL_SECRET>` (or leave empty if Signal access key is disabled)
3. **Relay Server**: `wss://<domain>/relay` (or leave empty if deploying Signal only)
4. **Relay Key**: `<SOLUNAR_RELAY_SECRET>` (or leave empty if deploying Signal only)

### 5. Manage, Reconfigure, or Uninstall Anytime

Re-run the saved installer on the server at any time:

```sh
sudo sh /opt/solunar/install-solunar-server.sh
```

Supports `--status`, `--restart`, `--install` (reconfigure / switch role), and `--uninstall`.

## Building from Source (Optional)

```sh
cargo build --release -p solunar-server --bin solunar-server
# Output: target/release/solunar-server
```
