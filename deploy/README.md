# Self-Hosting SolunarDesk v2 Server (Linux VPS)

SolunarDesk 1.0+ ships with a built-in default signaling service so you can start immediately, or you can self-host your own **`solunar-server`** (Signal v2 + optional BYOR Relay v2 + optional RFC 5389 STUN) on any Linux VPS (`x86_64` or `arm64`) using the interactive installer [`install-solunar-server.sh`](./install-solunar-server.sh).

> [!CAUTION]
> # ⚠️ BREAKING CHANGE: SolunarDesk 1.0.0 / Server v2 IS NOT COMPATIBLE WITH v0.7.0 AND EARLIER
>
> `solunar-server v2` serves **SolunarDesk 1.0.0+ (Protocol v2)** only. Clients on `v0.7.0` or earlier **cannot** connect to `solunar-server v2`, and `v1.0.0` clients **cannot** connect to legacy `rustdesk-server` (`hbbs`/`hbbr`) or `v0.7.0` servers. Upgrade both server and all clients together.

## Highlights

- **Single static pure-Rust binary (`solunar-server v2.0.1`)** — zero OpenSSL, SQLite, or runtime dependencies; runs on any Linux distro (`x86_64` and `aarch64` / ARM64).
- **Decoupled topologies** — run **Signal v2 only**, **Relay v2 only**, or **Signal + Relay + STUN (All-in-One)** on one VPS.
- **Zero-knowledge, authenticated signaling** — `solunar-server` verifies **Ed25519** device identities, pairs with client-side **fail-closed TOFU server key pinning**, and blind-forwards E2E-encrypted `SSV2` envelopes without ever decrypting session keys or payloads.
- **Direct-first, zero-relay by default** — deploy Signal v2 alone for pure P2P hole-punching, and add a private multi-slot HMAC-authenticated BYOR Relay v2 only if you need fallback behind strict symmetric NATs.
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
3. **Ports**: auto-detects free ports (defaults: Signal `21126/TCP`, Relay `21127/TCP`, STUN `3478/UDP`) or lets you pick custom ports.
4. **Relay Secret** *(when Relay is enabled)*: auto-generates a 64-char random `SOLUNAR_RELAY_SECRET`, reuses an existing one in `/opt/solunar/solunar-server.env`, or accepts a custom secret.
5. **Public Host**: auto-detects your VPS IPv4 address or accepts a custom domain.

### 3. Open Firewall & Cloud Security Group Ports

| Component | Default Port | Protocol | Purpose |
| :--- | :---: | :---: | :--- |
| **Signal v2** | `21126` | **TCP** | Device registration, online queries & E2E envelope forwarding |
| **Relay v2** *(optional)* | `21127` | **TCP** | Private authenticated fallback relay (BYOR) |
| **STUN** *(optional)* | `3478` | **UDP** | RFC 5389 NAT reflexive address discovery |

### 4. Reconfigure, Export JSON, or Uninstall Anytime

The installer automatically saves a copy of itself to `/opt/solunar/install-solunar-server.sh`. Re-running it on an installed host opens an interactive management menu (works on both `systemd` and `OpenRC` Linux distros):

```sh
sudo sh /opt/solunar/install-solunar-server.sh
```

- **Reconfigure / Redeploy / Switch Role**: stops and removes the old role service first so ports don't shift and duplicate services aren't left behind, while preserving your previous ports, host, and Relay secret as defaults.
- **View Status & Export Client JSON**: checks `systemd` / `OpenRC` service status and reprints the one-click import JSON.
- **Restart Service**: restarts the active service.
- **One-Click Uninstall**: stops, disables, and removes the service unit and binary, with an option to remove or keep `/opt/solunar`.

Non-interactive flags are also supported: `--install`, `--status`, `--restart`, `--uninstall`, `--en` / `--zh`, and `-y`.

### 5. Configure SolunarDesk Clients

Import the one-click client JSON printed by the installer into **SolunarDesk → Settings → Network**, or enter the values manually (also configurable via environment variables):

- **Solunar Signal v2**: `<your-vps-ip-or-domain>:21126` (`SOLUNAR_SIGNAL_V2_ADDR`)
- **Solunar Relay v2** *(optional)*: `<your-vps-ip-or-domain>:21127` (`SOLUNAR_RELAY_V2_ADDR`)
- **Relay Secret** *(if using Relay)*: `SOLUNAR_RELAY_V2_SECRET`

## Building from Source (Optional)

If you prefer to compile `solunar-server` yourself on Linux:

```sh
cargo build --release -p solunar-server --bin solunar-server
# Output: target/release/solunar-server
```
