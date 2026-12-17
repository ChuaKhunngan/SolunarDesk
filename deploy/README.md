# Self-Hosting SolunarDesk Server (Linux)

SolunarDesk ships with a built-in default signaling server so you can start immediately, or you can self-host your own decoupled **`solunar-signal`** (P2P signaling & NAT traversal) and **`solunar-relay`** (dedicated relay forwarding) nodes on any 64-bit Linux server using the interactive one-click installer [`install-solunar-server.sh`](./install-solunar-server.sh).

## Highlights

- **POSIX `sh` compatible** — works out of the box on Debian, Ubuntu, CentOS/RHEL (`systemd`), and Alpine Linux (`OpenRC`) without requiring `bash`.
- **Flexible topologies** — deploy **Signal only**, **Relay only**, or **Signal + Relay (All-in-One)** on a single host.
- **Ed25519 key wizard** — automatically detects existing keypairs (including migrations from `rustdesk-server`) so you can reuse keys, generate a fresh pair, or paste custom keys.
- **Smart port allocation** — defaults to an anti-firewall **443-first** profile and automatically skips occupied host ports (`ss` / `netstat`).
- **One-click client import** — prints a ready-to-paste JSON snippet for **SolunarDesk → Settings → Network → Import**.

---

## Prerequisites

- A 64-bit Linux server (`x86_64`) with `root` / `sudo` access and a public IP address or domain name.
- The `solunar-server-linux-x86_64-musl` package from [**GitHub Releases**](https://github.com/ChuaKhunngan/SolunarDesk/releases) (or GitHub Actions artifacts), which contains the static `solunar-signal` and `solunar-relay` binaries.

---

## Step-by-Step Deployment

### 1. Prepare the Binaries and Script

Download and extract `solunar-server-linux-x86_64-musl` onto your Linux server, and place `install-solunar-server.sh` in the same directory as `solunar-signal` and `solunar-relay`:

```sh
mkdir -p ~/solunar-deploy && cd ~/solunar-deploy
# Place solunar-signal, solunar-relay, and install-solunar-server.sh in this directory
chmod +x install-solunar-server.sh
```

### 2. Run the Interactive Installer

Run the script as `root`:

```sh
sudo sh ./install-solunar-server.sh
```

> **Optional environment overrides**: By default, keys and working files are stored in `/opt/solunar` and binaries are installed to `/usr/local/bin`. You can override either before running:
> ```sh
> sudo SOLUNAR_INSTALL_DIR=/opt/solunar SOLUNAR_BIN_DIR=/usr/local/bin sh ./install-solunar-server.sh
> ```

### 3. Follow the Interactive Wizard

The script walks you through five quick prompts:

1. **Language**
   - Choose `1) English` (default) or `2) 简体中文`.
2. **Deployment Role**
   - `1) Signal only` — installs `solunar-signal` (P2P signaling & NAT punch coordination).
   - `2) Relay only` — installs `solunar-relay` (dedicated traffic relay node).
   - `3) Signal + Relay` *(default)* — installs both on the same machine and wires `solunar-signal` to advertise this host's relay automatically.
3. **Ed25519 Key Management**
   - The script scans `/opt/solunar`, `/var/lib/solunar-signal`, `/var/lib/rustdesk-server`, `/opt/rustdesk`, and `/root` for an existing `id_ed25519` / `id_ed25519.pub` pair.
   - Choose to **reuse** the detected keypair (recommended for upgrades/migrations so existing clients keep working), **generate** a brand-new keypair on first start, or **paste/import** a custom base64 keypair.
4. **Port Configuration**
   - `1) Anti-firewall 443-first` *(default)* — picks `443` for Signal and `8443` for Relay, automatically skipping any port already bound on the host.
   - `2) Standard + Smart Free Ports` — selects free ports from `21116 / 31116 / 3478 / 8443` (Signal) and `21117 / 31117 / 3479 / 8444` (Relay).
   - `3) Custom ports` — specify exact Signal and Relay ports manually.
5. **Public Domain or IP**
   - Automatically detects your server's public IPv4 address; press **Enter** to accept it or type your domain name / IP.

The installer then registers, enables, and starts the services under `systemd` (or `OpenRC` on Alpine).

### 4. Open Firewall & Cloud Security Group Ports

Make sure your host firewall (`ufw` / `firewalld` / `iptables`) and cloud provider security group allow the ports printed at the end of the installation:

| Component | Default Port (443-first) | Standard Profile | Protocol | Purpose |
| :--- | :---: | :---: | :---: | :--- |
| **Signal** | `443` | `21116` | **TCP & UDP** | P2P signaling, registration & UDP NAT hole punching |
| **Signal Online / NAT Test** | `442` *(Signal − 1)* | `21115` *(Signal − 1)* | **TCP** | Device online status & NAT type probe |
| **Relay** | `8443` | `21117` | **TCP** | Fallback encrypted traffic relay |

> Note: `solunar-signal` always uses `SIGNAL_PORT - 1` (TCP) alongside `SIGNAL_PORT` (TCP & UDP). If you chose a custom Signal port `P`, open both `P` (TCP + UDP) and `P - 1` (TCP).

### 5. Import Configuration into SolunarDesk

When deployment completes, the script prints a single-line JSON string, for example:

```json
{"signal_server":"your.domain.or.ip","signal_key":"<PUBLIC_KEY>","relay_server":"your.domain.or.ip:8443","relay_key":""}
```

On each SolunarDesk desktop client (Windows / macOS):
1. Open **Settings → Network**.
2. Click **Import**.
3. Paste the JSON string and confirm.

---

## Service Management & Logs

### systemd (Debian / Ubuntu / CentOS / RHEL)

```sh
# Check status
systemctl status solunar-signal solunar-relay

# Follow live logs
journalctl -u solunar-signal -f
journalctl -u solunar-relay -f

# Restart services
sudo systemctl restart solunar-signal solunar-relay
```

### OpenRC (Alpine Linux)

```sh
# Check status
rc-service solunar-signal status
rc-service solunar-relay status

# Follow live logs
tail -f /var/log/solunar-signal.log
tail -f /var/log/solunar-relay.log

# Restart services
sudo rc-service solunar-signal restart
sudo rc-service solunar-relay restart
```

---

## Upgrading & Backing Up Keys

- **Key location**: `/opt/solunar/id_ed25519` (private key, `chmod 600`) and `/opt/solunar/id_ed25519.pub` (public key). Back up both files before migrating servers.
- **In-place upgrade**: Place the new `solunar-signal` and `solunar-relay` binaries next to `install-solunar-server.sh`, re-run `sudo sh ./install-solunar-server.sh`, and select **Reuse existing keypair** when prompted. Existing clients will reconnect without changing their configured key.
