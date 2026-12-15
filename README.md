<div align="center">

<img src="res/128x128@2x.png" width="92" height="92" alt="SolunarDesk" />

<h1>SolunarDesk</h1>

<p>
  <strong>Ultra-low-latency remote desktop built for modern 64-bit operating systems.</strong>
</p>

<p>
  <a href="https://github.com/ChuaKhunngan/SolunarDesk/releases/latest">
    <img src="https://img.shields.io/github/v/release/ChuaKhunngan/SolunarDesk?style=flat-square&color=6B7CFF&label=release" alt="Latest Release" />
  </a>&nbsp;
  <img src="https://img.shields.io/badge/transport-Solunar%20Pulse%20(SLNP)-10B981?style=flat-square" alt="Solunar Pulse SLNP" />&nbsp;
  <img src="https://img.shields.io/badge/base-RustDesk%201.5.4-4B5563?style=flat-square" alt="Based on RustDesk 1.5.4" />&nbsp;
  <img src="https://img.shields.io/badge/UI-Flutter%203.44.9-02569B?style=flat-square" alt="Flutter 3.44.9" />&nbsp;
  <img src="https://img.shields.io/badge/platforms-Windows%20x64%20%7C%20macOS%20arm64%20%7C%20Linux%20Server-10B981?style=flat-square" alt="Platforms" />&nbsp;
  <img src="https://img.shields.io/badge/license-AGPL--3.0-F59E0B?style=flat-square" alt="License AGPL-3.0" />
</p>

<p>
  <a href="#installation">Installation</a> &nbsp;·&nbsp;
  <a href="#why-solunardesk">Why SolunarDesk</a> &nbsp;·&nbsp;
  <a href="#features">Features</a> &nbsp;·&nbsp;
  <a href="#benchmarks">Benchmarks</a> &nbsp;·&nbsp;
  <a href="#interface">Interface</a> &nbsp;·&nbsp;
  <a href="#codec--hardware-matrix">Codec Matrix</a> &nbsp;·&nbsp;
  <a href="#architecture--modules">Architecture</a> &nbsp;·&nbsp;
  <a href="#roadmap">Roadmap</a>
</p>

</div>

SolunarDesk is an open-source remote desktop client and server stack forked from **RustDesk 1.5.4**, rebuilt for modern 64-bit hardware (**Windows 10/11 x64** and **macOS Apple Silicon**). It combines a custom pure-Rust streaming transport (**Solunar Pulse / SLNP**), cross-vendor GPU zero-copy capture and decode up to **480 Hz / 500 Mbps**, and a unified single-window desktop workspace.

<div align="center">
  <img src="docs/screenshots/home-lunar.png" alt="SolunarDesk — Lunar Dark" width="100%" />
</div>

---

<h2 id="installation">📦 Installation &amp; Quick Start</h2>

Download the latest desktop binaries from [**GitHub Releases**](https://github.com/ChuaKhunngan/SolunarDesk/releases/latest).

### Windows (10 / 11, x64)
1. Download and run the installer (`.exe` / `.msi`) or portable executable.
2. For UAC prompt interaction and unattended access after reboot, open **Settings → General** and install the Windows background service.
3. Optional: enable **Launch at Boot** in Settings for headless workstations.

### macOS (Apple Silicon, M1–M4)
1. Download the `.zip` archive and drag **`SolunarDesk.app`** into `/Applications`.
2. On first launch, grant **Screen Recording** and **Accessibility** permissions in **System Settings → Privacy &amp; Security**.
3. If macOS Gatekeeper flags the initial unsigned download, run once:
   ```bash
   xattr -cr /Applications/SolunarDesk.app
   ```
   *(Subsequent updates can be installed directly inside the app — SolunarDesk extracts and clears quarantine attributes automatically.)*

### Quick Setup Tips
- **Zero-config start**: SolunarDesk ships with a built-in default signaling server and **Smart Auto Mode** enabled out of the box.
- **Using Clash / Mihomo / Surge TUN**: P2P traffic automatically bypasses proxy TUN adapters to keep direct connections fast. If you prefer connecting over **Tailscale / WireGuard** virtual IPs, disable **Settings → Network → Bypass Proxy TUN for P2P**.
- **Self-Hosting Signal &amp; Relay (Linux)**: Deploy your own decoupled `solunar-signal` and `solunar-relay` servers with [`deploy/install-solunar-server.sh`](deploy/install-solunar-server.sh).

> [!NOTE]
> Legacy 32-bit Windows and Intel x86 macOS are intentionally unsupported so the entire pipeline can target modern GPU zero-copy and high-refresh APIs. Modern Linux and Android viewer clients are planned for **v0.7**.

---

<h2 id="why-solunardesk">🧭 Why SolunarDesk</h2>

First, huge thanks to the **RustDesk** team and open-source community — SolunarDesk started from RustDesk 1.5.4 and `rustdesk-server`, and their foundation made this project possible.

**SolunarDesk is not a UI reskin.** To keep supporting decade-old OSes and enterprise portals, legacy-first remote desktop clients accept compromises in transport latency, capture pipelines, and codec flexibility. SolunarDesk pairs **aggressive P2P NAT traversal** with **Moonlight-class GPU zero-copy streaming** in a clean, personal-first workspace:

| Layer | 🏛️ Upstream / Legacy-First Clients | ⚡ SolunarDesk |
| :--- | :--- | :--- |
| **🌐 Transport** | Monolithic KCP/TCP, HoL-blocked input, coupled `hbbs/hbbr` | **Built-in `Solunar Pulse` (`SLNP`)**: pure-Rust BBRv3 + `3×BDP` Safe Cruise + RFC 8985 TLP RTO + GF(256) RLNC 0-RTT FEC + **Priority-0 `AES-256-GCM` Input**, plus **zero-disconnect C-ABI v4 hot-swap kernels** |
| **🕳️ NAT &amp; Proxy** | Degrades under Clash/Mihomo TUN or symmetric NAT | **Kernel-level Proxy TUN Bypass** (`IP_BOUND_IF` / `IP_UNICAST_IF`, toggleable for Tailscale/VPN), Birthday-Paradox 32-socket UDP + 64-port spray, parallel dual-leg TCP punch, 443-first port probing, Direct IP |
| **🖥️ Capture &amp; Encode** | 30 fps VRAM cap, global GDI veto on virtual displays, 4:2:0 only | **Windows Cross-Vendor D3D11 VRAM zero-copy** (NVENC / AMF / QSV) up to **480 Hz**, **Hardware AV1**, **NVENC Hardware YUV 4:4:4**, **macOS 120 Hz `IOSurface` zero-copy capture**, **HDR10 Filmic Roll-Off**, **Virtual Display &amp; Adaptive 1:1 Resolution** |
| **🍏 Decode &amp; Render** | CPU frame copies, software AV1 only | **macOS VideoToolbox → Metal zero-copy `CVPixelBuffer` `FlutterTexture`** + EDR headroom, **Hardware AV1 (M3/M4)**, seamless Win→Win 4:4:4 fallback, `FilterQuality.high` + physical-pixel snapping |
| **🎛️ Scene-Aware QoS** | Single 3-second bitrate staircase | **End-to-end Scene Policies** (`Office Eco`, `Balanced`, `Editing 4:4:4`, `Gaming Low-Latency`), **500 ms Pulse closed-loop**, **Hardware `encode_ms` overload protection**, and **VFR idle text sharpening** |
| **🔊 Audio &amp; Privacy** | Muting host speakers silences remote audio | **Windows Process Loopback** &amp; **macOS 14.2+ CoreAudio Process Tap** (mute host speakers while streaming full audio), **Privacy Screen** (blackout or custom wallpaper), **Lock on Disconnect**, **Unattended Auto-Start** |
| **🎨 Workspace** | Multi-window clutter, manual macOS updates | **Single-window unified top-tab workspace** (Remote Desktop, Dual-Pane File Transfer, Multi-Shell Terminal, Camera), dark-glass floating toolbar, **Smart Auto Mode**, Win ↔ macOS `Ctrl ↔ Command` linkage, **in-app updater**, and 6 languages |

---

<h2 id="features">⚡ Features</h2>

### 1. Pure-Rust Transport Kernel (`Solunar Pulse` / `SLNP`)
- **Zero-KCP, Zero-TCP, Zero-C-Dependency Data Plane**: Built in pure Rust with **BBRv3 ProbeBW**, **`3×BDP` Safe Cruise** pacing, and **BBR link-saturation detection** — scaling cleanly up to **500 Mbps** on wired gigabit LAN while cruising smoothly at the true physical sweet spot on constrained Wi-Fi without bufferbloat.
- **Zero-HoL Priority-0 Input Lane**: Mouse and keyboard events bypass video bursts over an independent **`AES-256-GCM`** lane with automatic 2× packet duplication on lossy WAN links.
- **Wi-Fi &amp; WAN Intelligence**:
  - **LAN / Wi-Fi (`< 25 ms` RTT)**: **RFC 8985 TLP-paced RTO** absorbs macOS AWDL off-channel scan pauses without retransmit storms, while 1-RTT surgical NACK recovers drops in 3–6 ms with **0% wasted FEC airtime**.
  - **WAN (`>= 25 ms` RTT)**: **Loss-adaptive GF(256) RLNC 0-RTT FEC** recovers single and double packet drops in zero round-trips.
- **Extreme NAT Traversal &amp; TUN Proxy Bypass**:
  - Binds P2P UDP sockets directly to the physical NIC (`IP_BOUND_IF` on macOS, `IP_UNICAST_IF` on Windows) when a proxy TUN is active — preventing user-space TUN NAT from breaking P2P punching — with a **Settings toggle (default ON)** for Tailscale / WireGuard users.
  - **Birthday-Paradox 32-socket UDP + 64-port spray**, parallel dual-leg TCP hole punching with `MSG_PEEK` anti-fake-SYN-ACK verification, and **443-first automatic port probing** for both `solunar-signal` and `solunar-relay`.
- **Zero-Disconnect Hot-Swappable Kernels (C-ABI v4)**: Switch live between built-in **Solunar Pulse**, **RustDesk Native**, or external `.dylib`/`.dll`/`.so` transport plugins without dropping your online Signal connection.

### 2. GPU Zero-Copy Pipeline, High-Refresh &amp; End-to-End Scene Policies
```mermaid
flowchart LR
    A["Capture<br/>DXGI VRAM / macOS IOSurface"] --> B["HW Encode<br/>NVENC · AMF · QSV · VT<br/>4:2:0 · 4:4:4 · AV1 · HDR10"]
    B -->|encode_ms feedback| Q["Scene-Aware QoS<br/>500ms Pulse Loop<br/>Office · Balanced · Editing · Gaming"]
    Q --> B
    B --> C["Solunar Pulse (SLNP)<br/>BBRv3 · TLP RTO · RLNC FEC<br/>Priority-0 AES-256-GCM Input"]
    C --> D["Zero-Copy Decode & Render<br/>macOS CVPixelBuffer -> Metal<br/>Win D3D11 / Seamless 4:4:4"]
```
- **4 End-to-End Scene Policies** (synced live from viewer to host):
  - **Office Eco (`VFR · 60 fps · 15 Mbps · Balanced`)**: Sharp static text via `StaticRefresh`, smooth 60 Hz scrolling, near-zero idle bandwidth.
  - **Balanced (`VFR · 60 fps · 30 Mbps · Balanced`)**: Everyday mix of browsing, coding, and video.
  - **Editing 4:4:4 (`VFR · 60 fps · 60 Mbps · Best · YUV 4:4:4`)**: Zero chroma subsampling color bleed, generous `150–260 ms` AoI deadline to protect large 4:4:4 keyframes, protected quality floor.
  - **Gaming Low-Latency (`CFR · 120 fps · 60 Mbps · 4:2:0 HW`)**: Tight `50–90 ms` AoI deadline, bitrate yields first under congestion to hold 120 fps, strictly hardware-accelerated.
- **Hardware Encode-Time Closed Loop**: Tracks host `encode_ms` (EWMA) and smoothly caps FPS if the remote GPU is saturated (e.g., running a heavy 3A game), preventing silent encoder queue lag.
- **End-to-End Zero-Copy**:
  - **Windows Host**: Per-display D3D11 VRAM zero-copy (`NVENC / AMF / QSV`) up to **480 Hz / 500 Mbps**, hardware **AV1**, and **NVENC H.265/H.264 YUV 4:4:4** with seamless Win→Win VRAM-to-RAM fallback.
  - **macOS Viewer &amp; Host**: VideoToolbox hardware decode directly into **Metal `CVPixelBuffer` `FlutterTexture`** (zero CPU copy) + EDR headroom; event-driven `IOSurface` 120 Hz ProMotion host capture.
- **Virtual Display, Adaptive 1:1 Resolution &amp; HDR10 Filmic Roll-Off**:
  - Built-in Windows `IddCx` and native macOS **`CGVirtualDisplay`** with curated **16:10 (4K / 2.5K / MacBook Pro)** and **16:9** modes; **Adaptive Remote Resolution** matches remote output 1:1 to your viewer window's physical pixels.
  - **HDR10 Filmic Highlight Roll-Off** prevents blown-out highlights when streaming Windows HDR desktops.

### 3. Audio Isolation, Privacy &amp; Unattended Reliability
- **True Speaker-Mute Audio Isolation**: Uses **Windows Process Loopback** (`VIRTUAL_AUDIO_DEVICE_PROCESS_LOOPBACK`) and **macOS 14.2+ CoreAudio Process Tap** to capture system audio *before* endpoint mute — mute physical speakers on the remote machine while still hearing full-volume audio locally.
- **Host Privacy Screen &amp; Custom Wallpaper**: Black out the remote monitor with a clean obsidian curtain or your own **custom privacy wallpaper** (Windows &amp; macOS), plus optional **Lock on Disconnect**.
- **Unattended Auto-Start**: Built-in Launch-at-Boot service/daemon toggle (`Windows Service` + `macOS LaunchDaemon`).
- **Smart Auto Mode**: One switch enables Solunar Pulse, hardware acceleration, 120 Hz auto-pacing, adaptive 1:1 HiDPI scaling, TUN bypass, and automatic **Win ↔ macOS `Ctrl ↔ Command`** keymap linkage.

### 4. Unified Single-Window Desktop Workspace
- **Top-Tab Multi-Session Workspace**: Remote Desktop, **Dual-Pane File Transfer** (with center arrows &amp; live bottom Transfer Queue), **Multi-Shell Remote Terminal** (with `+` sub-tabs &amp; quick command pills), and Remote Camera live in one window with zero-disconnect tab switching and native fullscreen.
- **Responsive Dark-Glass Floating Toolbar**: Compact auto-fitting toolbar with right-pinned Disconnect / Fullscreen / Collapse, Display &amp; Virtual Monitor panel, Stream Quality panel, 2×4 Remote Actions, Keyboard/Mouse, inline Chat + Voice Call, Camera / Remote Mute / Local Mute / Screenshot / Record quick buttons, and live Telemetry HUD (`SLNP` / `TCP` badge).
- **In-App Updater &amp; 6 Languages**: Download and install updates directly inside Settings, localized across **English, 简体中文, 繁體中文, 日本語, 한국어, and Español**.

---

<h2 id="benchmarks">📊 Benchmarks (`2560×1600 @ 120Hz`)</h2>

All three C-ABI v4 transport kernels (**RustDesk Native KCP**, **Hybrid KCP**, and **Solunar Pulse v1.4.1**) were compiled with `--release` and benchmarked through the identical `solunar-net-cli bench-compare` harness under `2560×1600 @ 120Hz` video + concurrent `100Hz` input probes. See [docs/TRANSPORT_BENCHMARK.md](docs/TRANSPORT_BENCHMARK.md) for full methodology and reproduction steps.

### Input Control Latency (`100Hz` Mouse/Keyboard `p95`, lower is better)

```mermaid
xychart-beta
    title "Input Control Latency p95 (ms, lower is better) — 2560x1600 @ 120Hz"
    x-axis ["LAN 2ms", "WiFi+AWDL", "Metro 1%", "Weak 5%", "Extreme 10%"]
    y-axis "Input E2E p95 (ms)" 0 --> 360
    bar [5.2, 94.8, 70.0, 198.5, 351.5]
    bar [3.2, 81.1, 25.5, 128.0, 303.2]
    bar [2.4, 80.1, 24.2, 47.6, 103.2]
```
> *Bar order per group: RustDesk Native (left) · Hybrid KCP (middle) · **Solunar Pulse v1.4.1 (right)*** — **2.2×–4.2× faster input response** under load.

### Wire Retransmit &amp; FEC Overhead (%, lower is better)

```mermaid
xychart-beta
    title "Extra Wire Overhead (%, lower is better) — 2560x1600 @ 120Hz"
    x-axis ["LAN 0%", "WiFi+AWDL", "Metro 1%", "Weak 5%", "Extreme 10%"]
    y-axis "Extra Wire Overhead (%)" 0 --> 85
    bar [2.9, 39.7, 50.2, 62.4, 75.9]
    bar [2.9, 40.3, 49.0, 60.8, 79.9]
    bar [1.9, 6.9, 32.4, 52.5, 34.5]
```
> **5.8× less wasted Wi-Fi airtime** (`+6.9%` vs `+39.7%`) and **2.1×–5.6× fewer frame-gap stalls** across impaired networks.

### Real-Hardware Live Dual-Wi-Fi Verification (`MacBook Pro ↔ Windows RTX 4060`, `120Hz @ 200M Adaptive`)

| Live Dual-Wi-Fi Run | Delivered FPS | Sustained Throughput | Frame Gap (`p50 / p95`) | Retransmit Rate | FEC Waste |
| :--- | :---: | :---: | :---: | :---: | :---: |
| Early Unbounded Transport | `32.0 fps` | `10.8 Mbps` | `15.95 / 89.93 ms` | `7.65%` | — |
| Pre-TLP Adaptive | `120.8 fps` | `13.8 Mbps` *(collapsed)* | `8.08 / 11.68 ms` | `1.99%` (`rto=126`) | `16.5%` |
| **Solunar Pulse (Normal Dual-Wi-Fi)** | **`120.4 fps`** (`960/960`) | **`39.3–41.3 Mbps`** | **`7.04 / 16.95 ms`** | **`0.02%` (`rto=0`)** | **`0.00%`** |
| **Solunar Pulse (During 306ms AWDL Scan)** | **`120.4 fps`** (`960/960`) | **`27.4 Mbps`** *(recovers to `46M`)* | **`7.71 / 12.47 ms`** | **`0.09%` (`rto=10`)** | **`0.00%`** |

---

<h2 id="interface">📸 Interface</h2>

### 🌗 Lunar Dark &amp; Solar Light

<table>
  <tr>
    <td width="50%" align="center">
      <img src="docs/screenshots/home-lunar.png" alt="Lunar Dark Theme" width="100%" />
      <br />
      <sub>🌙 <strong>Lunar Dark</strong></sub>
    </td>
    <td width="50%" align="center">
      <img src="docs/screenshots/home-solar.png" alt="Solar Light Theme" width="100%" />
      <br />
      <sub>☀️ <strong>Solar Light</strong></sub>
    </td>
  </tr>
</table>

### 🎮 Remote Session, Scene Presets &amp; Live Telemetry HUD

<div align="center">
  <img src="docs/screenshots/remote-session.png" alt="Remote Session &amp; Telemetry HUD" width="100%" />
  <br />
  <sub>📊 Floating session HUD with end-to-end scene presets, VFR/CFR &amp; bitrate controls, multi-monitor &amp; virtual display switching, and live telemetry.</sub>
</div>

### 🔌 Zero-Disconnect Hot-Swappable Network Kernels &amp; TUN Bypass

<div align="center">
  <img src="docs/screenshots/settings-network.png" alt="Hot-Swappable Network Modules &amp; Auto Mode" width="100%" />
  <br />
  <sub>⚡ Live transport switching (Solunar Pulse / RustDesk Native / External C-ABI v4 Plugin), Proxy TUN Bypass toggle, and sidebar <strong>Smart Auto Mode</strong>.</sub>
</div>

### 📁 Dual-Pane File Transfer &amp; 💻 Multi-Shell Remote Terminal

<table>
  <tr>
    <td width="50%" align="center">
      <img src="docs/screenshots/file-transfer.png" alt="Dual-Pane File Transfer" width="100%" />
      <br />
      <sub>📁 <strong>Dual-Pane File Transfer</strong> — Unified tab with center arrows &amp; live bottom Transfer Queue</sub>
    </td>
    <td width="50%" align="center">
      <img src="docs/screenshots/remote-terminal.png" alt="Multi-Shell Remote Terminal" width="100%" />
      <br />
      <sub>💻 <strong>Multi-Shell Remote Terminal</strong> — Unified tab with multi-shell sub-tabs &amp; quick command pills</sub>
    </td>
  </tr>
</table>

---

<h2 id="codec--hardware-matrix">🎬 Codec &amp; Hardware Matrix</h2>

| Codec | Chroma | Windows Host (Encode) | macOS Host (Encode) | macOS Viewer (Decode) | Fallback |
| :--- | :---: | :--- | :--- | :--- | :--- |
| **H.265 (HEVC)** *(Default)* | `4:2:0` / `4:4:4` | D3D11 VRAM Zero-Copy (`NVENC / AMF / QSV`); **NVENC HW `4:4:4`** | VideoToolbox (`IOSurface` zero-copy capture) | **VideoToolbox → Metal `CVPixelBuffer` Zero-Copy** (M1–M4) | HWRAM → VP9 |
| **AV1** | `4:2:0` / `4:4:4` | D3D11 VRAM Zero-Copy (`av1_nvenc / av1_amf / av1_qsv`) | Software (`libaom`) | **VideoToolbox HW (M3/M4)**; `AomDecoder` (M1/M2) | Multi-threaded `libaom` |
| **H.264 (AVC)** | `4:2:0` / `4:4:4` | D3D11 VRAM Zero-Copy (`NVENC / AMF / QSV`); **NVENC HW `4:4:4`** | VideoToolbox (`IOSurface` zero-copy capture) | **VideoToolbox → Metal `CVPixelBuffer` Zero-Copy** (M1–M4) | HWRAM → VP9 |
| **VP9** | `4:2:0` / `4:4:4` | Multi-threaded `libvpx` (`StaticRefresh` crisp idle) | Multi-threaded `libvpx` | Software (`libvpx`) | Universal fallback |

---

<h2 id="architecture--modules">🧱 Architecture &amp; Module Versions</h2>

| Module | Path | Version | ABI / Proto | Role |
| :--- | :--- | :---: | :---: | :--- |
| **SolunarDesk Client** | `Cargo.toml` / `flutter/` | `0.6.0` *(base `1.5.4`)* | — | Desktop Host &amp; Viewer (Windows x64, macOS arm64) |
| **solunar-pulse** *(Default Built-in Kernel)* | `crates/solunar-pulse` | `1.4.1` | `ABI v4 / SLNP v1` | Pure-Rust BBRv3 + `3×BDP` Safe Cruise + TLP RTO + GF(256) RLNC FEC + `AES-256-GCM` Input |
| **solunar-protocol** | `crates/solunar-protocol` | `0.2.0` | `ABI v4 / Proto v1` | Shared wire constants (`OptionMessage` fields 40–44: FPS mode, bitrate cap, mute, HDR10, scene policy) &amp; C-ABI v4 vtable |
| **solunar-transport** *(Host P2P &amp; Plugin Runtime)* | `crates/solunar-transport` | `0.5.0` | `ABI v4` | NAT traversal, Proxy TUN bypass, 443-first port probing, C-ABI v4 plugin loader &amp; `solunar-net-cli` |
| **solunar-hwcodec** (`hwcodec`) | `crates/solunar-hwcodec` | `0.9.1` | — | Cross-vendor GPU zero-copy encode, NVENC `YUV 4:4:4`, macOS VideoToolbox `CVPixelBuffer` zero-copy decode |
| **solunar-net-plugin** *(Optional KCP Kernel)* | `crates/solunar-net-plugin` | `0.6.1` | `ABI v4` | Hot-swappable Hybrid KCP + dual-lane adaptive plugin (`libsolunar_net`) |
| **solunar-net-rustdesk** *(Optional Compat Kernel)* | `crates/solunar-net-rustdesk` | `0.5.1` | `ABI v4` | Hot-swappable upstream RustDesk-compatible KCP plugin (`libsolunar_net_rustdesk`) |
| **solunar-signal / solunar-relay** | `server/rustdesk-server` / `deploy/` | `0.3.0` *(base `1.1.14`)* | `Proto v1` | Standalone decoupled Linux P2P Signal &amp; Relay servers + one-click installer |

---

<h2 id="roadmap">🗺️ Roadmap</h2>

| Milestone | Scope | Status |
| :--- | :--- | :---: |
| **v0.1 – v0.6** | Modern Flutter 3.44.9 single-window workspace (Remote Desktop, Dual-Pane File Transfer, Multi-Shell Terminal, Camera, 6 languages), built-in **`Solunar Pulse v1.4.1`** (`SLNP`), C-ABI v4 hot-swap kernels, Proxy TUN Bypass toggle, extreme NAT traversal, cross-vendor Windows D3D11 VRAM zero-copy (up to 480 Hz / 500 Mbps / HW AV1 / NVENC 4:4:4), macOS VideoToolbox → Metal `CVPixelBuffer` zero-copy decode &amp; `IOSurface` 120 Hz host capture, Virtual Displays &amp; Adaptive 1:1 Resolution, HDR10 Filmic Roll-Off, Process Loopback / CoreAudio Process Tap audio isolation, Privacy Screen + custom wallpaper, end-to-end Scene Policies + 500 ms Pulse loop + HW `encode_ms` protection, Unattended Auto-Start, and in-app updater | 🟢 Done |
| **v0.6.x** *(Next)* | Windows ↔ Windows CUDA–D3D11 zero-copy 4:4:4 pipeline, true 10-bit PQ wire HDR10 encoding, low-latency Gamepad (`XInput` / `DualSense`) passthrough, and reverse local microphone redirection | 🔵 Planned |
| **v0.7** | Modern **Linux** desktop client (PipeWire / Wayland / DMA-BUF) &amp; modern **Android** viewer-only client | 🟣 Planned |
| **v0.8+** | Open network kernel plugin platform &amp; public C-ABI v4 benchmark sandbox | ⚪ Future |

---

<h2 id="license">📄 License</h2>

SolunarDesk is licensed under the **GNU Affero General Public License v3.0 (AGPL-3.0)**, inherited from upstream RustDesk.

<div align="center">
  <sub>🌙 Built from RustDesk 1.5.4 — engineered for modern desktops.</sub>
</div>
