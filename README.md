<div align="center">

<img src="res/128x128@2x.png" width="92" height="92" alt="SolunarDesk" />

<h1>SolunarDesk</h1>

<p>
  <strong>Ultra-low-latency remote desktop engineered for modern 64-bit operating systems.</strong>
</p>

<p>
  <img src="https://img.shields.io/badge/release-v0.6.0-6B7CFF?style=flat-square" alt="Release v0.6.0" />&nbsp;
  <img src="https://img.shields.io/badge/kernel-Solunar%20Pulse%20v1.4.1%20(SLNP)-10B981?style=flat-square" alt="Solunar Pulse v1.4.1" />&nbsp;
  <img src="https://img.shields.io/badge/base-RustDesk%201.5.4-4B5563?style=flat-square" alt="Based on RustDesk 1.5.4" />&nbsp;
  <img src="https://img.shields.io/badge/UI-Flutter%203.44.9-02569B?style=flat-square" alt="Flutter 3.44.9" />&nbsp;
  <img src="https://img.shields.io/badge/platforms-Windows%20x64%20%7C%20macOS%20arm64%20%7C%20Linux%20Server-10B981?style=flat-square" alt="Platforms" />&nbsp;
  <img src="https://img.shields.io/badge/license-AGPL--3.0-F59E0B?style=flat-square" alt="License AGPL-3.0" />
</p>

<p>
  <a href="#why-solunardesk">Why SolunarDesk</a> &nbsp;·&nbsp;
  <a href="#key-highlights">Key Highlights</a> &nbsp;·&nbsp;
  <a href="#benchmarks">Benchmarks</a> &nbsp;·&nbsp;
  <a href="#interface">Interface</a> &nbsp;·&nbsp;
  <a href="#codec--hardware-matrix">Codec Matrix</a> &nbsp;·&nbsp;
  <a href="#architecture--modules">Architecture</a> &nbsp;·&nbsp;
  <a href="#roadmap">Roadmap</a>
</p>

</div>

> [!NOTE]
> **v0.6.0 Official Desktop Release** — Full daily-driver Host & Viewer support for **Windows 10/11 (x64)** and **macOS Apple Silicon (arm64)**, paired with decoupled **`solunar-signal`** & **`solunar-relay`** Linux servers. Legacy 32-bit Windows and Intel x86 macOS targets are intentionally dropped to focus 100% on modern GPU zero-copy and high-refresh pipelines.

<div align="center">
  <img src="docs/screenshots/home-lunar.png" alt="SolunarDesk — Lunar Dark" width="100%" />
</div>

---

<h2 id="why-solunardesk">🧭 Why SolunarDesk</h2>

First, huge thanks to the **RustDesk** team and open-source community. SolunarDesk originated from **RustDesk 1.5.4** and `rustdesk-server`, and their foundation made this project possible.

**SolunarDesk is not a UI reskin.** Traditional remote desktop tools accept compromises in transport latency, capture pipelines, and codec flexibility to maintain decade-old OSes and enterprise portals. SolunarDesk fuses **aggressive P2P NAT traversal**, a **purpose-built pure-Rust streaming transport**, and **Moonlight-class GPU zero-copy rendering** into a single, distraction-free desktop workspace:

| Layer | 🏛️ Upstream / Legacy-First Clients | ⚡ SolunarDesk (`v0.6.0`) |
| :--- | :--- | :--- |
| **🌐 Network Transport** | Monolithic KCP/TCP, HoL-blocked input, coupled `hbbs/hbbr` | **Built-in `Solunar Pulse v1.4.1` (`SLNP`)**: pure-Rust BBRv3 + `3×BDP` Safe Cruise + RFC 8985 TLP RTO + GF(256) RLNC 0-RTT FEC + **Priority-0 `AES-256-GCM` Input**, plus **zero-disconnect C-ABI v4 hot-swap kernels** |
| **🕳️ NAT &amp; Proxy Immunity** | Breaks under Clash/Mihomo TUN or symmetric NAT | **Kernel-level Proxy TUN Bypass** (`IP_BOUND_IF` / `IP_UNICAST_IF`, toggleable for Tailscale/VPN users), Birthday-Paradox 32-socket UDP + 64-port spray, parallel dual-leg TCP punch, 443-first auto port probing, Direct IP |
| **🖥️ Capture &amp; Encode** | 30fps VRAM cap, global GDI veto on virtual monitors, 4:2:0 only | **Windows Cross-Vendor D3D11 VRAM zero-copy** (NVENC / AMF / QSV) up to **480 Hz**, **Hardware AV1**, **NVENC Hardware YUV 4:4:4**, **macOS 120Hz `IOSurface` zero-copy capture**, **HDR10 Filmic Roll-Off**, **Virtual Display &amp; Adaptive 1:1 Resolution** |
| **🍏 Decode &amp; Render** | CPU frame copies, software AV1 only | **macOS VideoToolbox → Metal zero-copy `CVPixelBuffer` `FlutterTexture`** + EDR headroom, **Hardware AV1 (M3/M4)**, seamless Win→Win 4:4:4 fallback, `FilterQuality.high` + physical-pixel snapping |
| **🎛️ Scene-Aware QoS** | Single static bitrate staircase (3s reaction) | **End-to-end Scene Policies** (`Office Eco`, `Balanced`, `Editing 4:4:4`, `Gaming Low-Latency`) with **500 ms Pulse closed-loop**, **Hardware `encode_ms` overload protection**, and **VFR idle text sharpening** |
| **🔊 Audio &amp; Privacy** | Muting host speakers silences remote audio | **Windows Process Loopback** &amp; **macOS 14.2+ CoreAudio Process Tap** (mute host speakers while streaming full audio), **Privacy Screen** (pure blackout or custom wallpaper), **Lock on Disconnect**, **Unattended Auto-Start** |
| **🎨 Desktop Workspace** | Multi-window clutter, manual macOS quarantine fixes | **Single-window unified top-tab workspace** (Remote Desktop, Dual-Pane File Transfer, Multi-Shell Terminal, Camera), dark-glass floating toolbar, **Smart Auto Mode**, automatic Win ↔ macOS `Ctrl ↔ Command` keymaps, **in-app one-click updater** (auto `ditto` + `xattr -cr` on macOS), and 6 languages |

---

<h2 id="key-highlights">⚡ Key Highlights (`v0.6.0`)</h2>

### 1. Purpose-Built Pure-Rust Transport (`Solunar Pulse v1.4.1` / `SLNP`)
- **Zero-KCP, Zero-TCP, Zero-C-Dependency Data Plane**: Built from scratch in pure Rust with **BBRv3 ProbeBW**, **`3×BDP` Safe Cruise** pacing, and **BBR link-saturation detection** — saturating gigabit LAN up to **500 Mbps** while cruising smoothly at the true physical sweet spot on constrained Wi-Fi without bufferbloat.
- **Zero-HoL Priority-0 Input Lane**: Mouse and keyboard events bypass video bursts over an independent **`AES-256-GCM`** lane with automatic 2× packet duplication on lossy WAN links.
- **Wi-Fi &amp; WAN Intelligence**:
  - **On LAN / Wi-Fi (`< 25 ms` RTT)**: **RFC 8985 TLP-paced RTO** absorbs macOS AWDL channel-scan pauses with zero retransmit storms, while 1-RTT surgical NACK recovers drops in 3–6 ms with **0% wasted FEC airtime**.
  - **On WAN (`>= 25 ms` RTT)**: **Loss-adaptive GF(256) RLNC 0-RTT FEC** recovers single and double packet drops in zero round-trips.
- **Extreme NAT Traversal &amp; TUN Proxy Bypass**:
  - Binds P2P UDP sockets directly to the physical NIC (`IP_BOUND_IF` on macOS, `IP_UNICAST_IF` on Windows) when Clash/Mihomo/FlClash TUN is active — preventing user-space TUN NAT from degrading P2P punching — with a **Settings toggle (default ON)** for users who prefer routing over Tailscale or WireGuard virtual networks.
  - **Birthday-Paradox 32-socket UDP + 64-port spray**, parallel dual-leg TCP hole punching with `MSG_PEEK` anti-fake-SYN-ACK verification, and automatic **443-first port probing** for both `solunar-signal` and `solunar-relay`.
- **Zero-Disconnect Hot-Swappable Kernels (C-ABI v4)**: Switch live between built-in **Solunar Pulse**, **RustDesk Native**, or external `.dylib`/`.dll`/`.so` transport plugins without dropping your Signal connection.

### 2. End-to-End Scene-Aware Streaming &amp; Hardware Zero-Copy Pipeline
```mermaid
flowchart LR
    A["Capture<br/>DXGI VRAM / macOS IOSurface"] --> B["HW Encode<br/>NVENC · AMF · QSV · VT<br/>4:2:0 · 4:4:4 · AV1 · HDR10"]
    B -->|encode_ms feedback| Q["Scene-Aware QoS<br/>500ms Pulse Loop<br/>Office · Balanced · Editing · Gaming"]
    Q --> B
    B --> C["Solunar Pulse (SLNP)<br/>BBRv3 · TLP RTO · RLNC FEC<br/>Priority-0 AES-256-GCM Input"]
    C --> D["Zero-Copy Decode & Render<br/>macOS CVPixelBuffer -> Metal<br/>Win D3D11 / Seamless 4:4:4"]
```
- **4 End-to-End Scene Policies** (synced live from viewer to host):
  - **Office Eco (`VFR · 60fps · 15 Mbps · Balanced`)**: Razor-sharp static text via `StaticRefresh`, smooth 60 Hz scrolling, near-zero idle bandwidth and heat.
  - **Balanced (`VFR · 60fps · 30 Mbps · Balanced`)**: Everyday hybrid browsing, coding, and video.
  - **Editing 4:4:4 (`VFR · 60fps · 60 Mbps · Best · YUV 4:4:4`)**: Zero chroma subsampling color bleed, generous `150–260 ms` AoI deadline to protect large 4:4:4 keyframes, protected quality floor.
  - **Gaming Low-Latency (`CFR · 120fps · 60 Mbps · 4:2:0 HW`)**: Tight `50–90 ms` AoI deadline, bitrate yields first under congestion to hold locked 120 fps, strictly hardware-accelerated.
- **Hardware Encode-Time Closed Loop**: Continuously tracks host `encode_ms` (EWMA) and caps FPS smoothly if the remote GPU is saturated (e.g., running a heavy 3A game), preventing silent encoder queue lag.
- **True Zero-Copy on Both Ends**:
  - **Windows Host**: Per-display D3D11 VRAM zero-copy (`NVENC / AMF / QSV`) up to **480 Hz / 500 Mbps**, hardware **AV1**, and **NVENC H.265/H.264 YUV 4:4:4** with seamless Win→Win VRAM-to-RAM fallback.
  - **macOS Viewer &amp; Host**: VideoToolbox hardware decode straight into **Metal `CVPixelBuffer` `FlutterTexture`** (zero CPU copy) + EDR headroom; event-driven `IOSurface` 120 Hz ProMotion host capture.
- **Virtual Display, Adaptive 1:1 Resolution &amp; HDR10 Filmic Roll-Off**:
  - Built-in Windows `IddCx` and native macOS **`CGVirtualDisplay`** with curated **16:10 (4K / 2.5K / MacBook Pro)** and **16:9** modes; **Adaptive Remote Resolution** (enabled by default in Smart Auto Mode) matches remote output 1:1 to your viewer window's physical pixels.
  - **HDR10 Filmic Highlight Roll-Off** prevents blown-out highlights when streaming Windows HDR desktops.

### 3. Audio Isolation, Privacy &amp; Unattended Reliability
- **True Speaker-Mute Audio Isolation**: Uses **Windows Process Loopback** (`VIRTUAL_AUDIO_DEVICE_PROCESS_LOOPBACK`) and **macOS 14.2+ CoreAudio Process Tap** to capture system audio *before* endpoint mute — mute physical speakers on the remote machine while still hearing full-volume audio locally.
- **Host Privacy Screen &amp; Custom Wallpaper**: Black out the remote physical monitor with a clean Solunar obsidian curtain or your own **custom privacy wallpaper** (Windows &amp; macOS), plus optional **Lock on Disconnect**.
- **Unattended Auto-Start**: Built-in Launch-at-Boot daemon toggle (`Windows Service` + `macOS LaunchDaemon`) for reliable headless access.
- **Smart Auto Mode**: One switch enables Solunar Pulse, hardware zero-copy, 120 Hz auto-pacing, adaptive 1:1 HiDPI scaling, TUN bypass, and automatic **Win ↔ macOS `Ctrl ↔ Command`** keymap linkage.

### 4. Unified Single-Window Desktop Workspace
- **Top-Tab Multi-Session Workspace**: Remote Desktop, **Dual-Pane File Transfer** (with center arrows &amp; live bottom Transfer Queue), **Multi-Shell Remote Terminal** (with `+` sub-tabs &amp; quick command pills), and Remote Camera live in one clean window with zero-disconnect tab switching and native fullscreen.
- **Responsive Dark-Glass Floating Toolbar**: Compact auto-fitting toolbar with right-pinned Disconnect / Fullscreen / Collapse, Display &amp; Virtual Monitor panel, Stream Quality panel, 2×4 Remote Actions, Keyboard/Mouse, inline Chat + Voice Call, Camera / Remote Mute / Local Mute / Screenshot / Record quick buttons, and live Telemetry HUD (`SLNP` / `TCP` badge).
- **One-Click In-App Updater &amp; 6 Languages**: Downloads and installs updates with live progress (automatically running `ditto` extract + `xattr -cr` on macOS — zero manual quarantine commands), localized across **English, 简体中文, 繁體中文, 日本語, 한국어, and Español**.

---

<h2 id="benchmarks">📊 Benchmarks (`2560×1600 @ 120Hz`)</h2>

All three C-ABI v4 transport kernels (**RustDesk Native KCP**, **Hybrid KCP**, and **Solunar Pulse v1.4.1**) were compiled with `--release` and tested through the identical `solunar-net-cli bench-compare` harness under `2560×1600 @ 120Hz` video + concurrent `100Hz` input probes. See [docs/TRANSPORT_BENCHMARK.md](docs/TRANSPORT_BENCHMARK.md) for full methodology and reproduction commands.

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
| Pre-TLP Adaptive (`c4750ca`) | `120.8 fps` | `13.8 Mbps` *(collapsed)* | `8.08 / 11.68 ms` | `1.99%` (`rto=126`) | `16.5%` |
| **Solunar Pulse `v0.6.0` (Normal Dual-Wi-Fi)** | **`120.4 fps`** (`960/960`) | **`39.3–41.3 Mbps`** | **`7.04 / 16.95 ms`** | **`0.02%` (`rto=0`)** | **`0.00%`** |
| **Solunar Pulse `v0.6.0` (During 306ms AWDL Scan)** | **`120.4 fps`** (`960/960`) | **`27.4 Mbps`** *(recovers to `46M`)* | **`7.71 / 12.47 ms`** | **`0.09%` (`rto=10`)** | **`0.00%`** |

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
| **v0.1 – v0.5** | Brand &amp; runtime decoupling, modern Flutter 3.44.9 shell (Lunar/Solar/System, 6 languages), standalone `solunar-signal` / `solunar-relay`, cross-vendor GPU zero-copy, built-in **`Solunar Pulse v1.4.1`** (`SLNP`), C-ABI v4 hot-swap kernels, 480 Hz / 500 Mbps unlock, extreme NAT traversal, and `2560×1600 @ 120Hz` benchmark suite | 🟢 Done |
| **v0.6.0** *(Current Official Release)* | **Single-window unified top-tab workspace** (Remote Desktop, Dual-Pane File Transfer, Multi-Shell Terminal, Camera), **macOS VideoToolbox → Metal `CVPixelBuffer` zero-copy decode** + EDR, **macOS 120Hz `IOSurface` capture** &amp; `CGVirtualDisplay` (16:10 4K/2.5K), **NVENC HW YUV 4:4:4** negotiation + Win→Win fallback, **HDR10 Filmic Roll-Off**, **Windows Process Loopback** &amp; **macOS 14.2+ CoreAudio Process Tap** audio isolation, **Privacy Screen + custom wallpaper**, **End-to-end Scene Policies + 500ms Pulse loop + HW `encode_ms` protection**, **Dual-Wi-Fi TLP RTO &amp; BBR saturation optimization**, **Proxy TUN Bypass toggle**, **Unattended Auto-Start**, and **one-click in-app updater** (auto `xattr -cr` on macOS) | 🟢 Done |
| **v0.6.x** *(Next)* | Windows ↔ Windows CUDA–D3D11 zero-copy 4:4:4 pipeline, true 10-bit PQ wire HDR10 encoding, low-latency Gamepad (`XInput` / `DualSense`) passthrough, and reverse local microphone redirection | 🔵 Planned |
| **v0.7** | Modern **Linux** desktop client (PipeWire / Wayland / DMA-BUF) &amp; modern **Android** viewer-only client | 🟣 Planned |
| **v0.8+** | Open network kernel plugin platform &amp; public C-ABI v4 benchmark sandbox | ⚪ Future |

---

<h2 id="license">📄 License</h2>

SolunarDesk is licensed under the **GNU Affero General Public License v3.0 (AGPL-3.0)**, inherited from upstream RustDesk.

<div align="center">
  <sub>🌙 Built from RustDesk 1.5.4 — engineered for modern desktops.</sub>
</div>
