<div align="center">

<img src="res/128x128@2x.png" width="92" height="92" alt="SolunarDesk" />

<h1>SolunarDesk</h1>

<p>
  <strong>Low-latency remote desktop rebuilt for modern 64-bit operating systems.</strong>
</p>

<p>
  <img src="https://img.shields.io/badge/release-v0.4.0%20Early%20Access-6B7CFF?style=flat-square" alt="Release v0.4.0 Early Access" />&nbsp;
  <img src="https://img.shields.io/badge/base-RustDesk%201.5.4-4B5563?style=flat-square" alt="Based on RustDesk 1.5.4" />&nbsp;
  <img src="https://img.shields.io/badge/UI-Flutter%203.44.9-02569B?style=flat-square" alt="Flutter 3.44.9" />&nbsp;
  <img src="https://img.shields.io/badge/platforms-Windows%20x64%20%7C%20macOS%20arm64%20%7C%20Linux%20Signal-10B981?style=flat-square" alt="Platforms" />&nbsp;
  <img src="https://img.shields.io/badge/license-AGPL--3.0-F59E0B?style=flat-square" alt="License AGPL-3.0" />
</p>

<p>
  <a href="#why-solunardesk">Why SolunarDesk</a> &nbsp;·&nbsp;
  <a href="#interface">Interface</a> &nbsp;·&nbsp;
  <a href="#whats-improved">What's Improved</a> &nbsp;·&nbsp;
  <a href="#codec--hardware-matrix">Codec Matrix</a> &nbsp;·&nbsp;
  <a href="#architecture--modules">Architecture</a> &nbsp;·&nbsp;
  <a href="#roadmap">Roadmap</a>
</p>

</div>

> [!NOTE]
> **v0.4.0 Early Access** — SolunarDesk is actively developed and already usable for daily **Windows x64 (Host / Viewer)** and **macOS Apple Silicon (Viewer)** sessions with a standalone **`solunar-signal`** P2P server. Legacy 32-bit Windows and Intel x86 macOS targets are intentionally dropped to focus on modern hardware pipelines.

<div align="center">
  <img src="docs/screenshots/home-lunar.png" alt="SolunarDesk — Lunar Dark" width="100%" />
</div>

---

<h2 id="why-solunardesk">🧭 Why SolunarDesk</h2>

First, huge thanks to the **RustDesk** team and open-source community. SolunarDesk originated from **RustDesk 1.5.4** and `rustdesk-server`, and their foundation made this project possible.

**SolunarDesk is not a UI reskin.** To maintain decade-old operating systems and enterprise portals, traditional remote desktop clients accept compromises in networking, capture latency, and codec flexibility. SolunarDesk combines **aggressive P2P NAT traversal** with **Moonlight-inspired GPU zero-copy high-framerate streaming** in a clean, personal-first desktop workspace:

| Layer | 🏛️ Upstream / Legacy-First Clients | ⚡ SolunarDesk (`v0.4.0`) |
| :--- | :--- | :--- |
| **🌐 Network &amp; Signal** | Monolithic transport, quick fallback to relays, coupled `hbbs/hbbr` naming | **Decoupled P2P core + `solunar-signal`**, delay-gradient congestion control, token-bucket pacing &amp; **hot-loadable Plugin ABI v3** (`libsoluna_net`) |
| **🖥️ Capture &amp; Encode** | 30fps VRAM cap, global GDI veto on virtual displays, H.264/H.265 only | **Per-display D3D11 VRAM zero-copy** (NVENC / AMF / QSV) up to **120/144Hz**, **cross-vendor hardware AV1**, and automatic CPU fallback |
| **🎞️ Frame Pacing &amp; Bitrate** | VFR-only office pacing; coarse quality tiers | **VFR (bandwidth-saving)** + **CFR (constant frame pacing)**, scene presets, live **Mbps bitrate ceiling slider**, and **YUV 4:4:4** true color |
| **🍏 Apple Silicon Decode** | Software AV1 only | **VideoToolbox hardware decode** for H.265, H.264, and **AV1 (M3/M4)** with seamless fallback to `AomDecoder` on M1/M2 |
| **🎨 Desktop Client** | Enterprise clutter &amp; coupled branding | Modern **Flutter 3.44.9** workspace (**Lunar Dark / Solar Light / System**), 6 languages, zero-overlap session HUD, and completely isolated configs/services |

---

<h2 id="whats-improved">⚡ What's Improved</h2>

### 1. Cross-Vendor GPU Zero-Copy Streaming (`soluna-hwcodec v0.9.0`)
- **Vendor-Agnostic D3D11 VRAM Pipeline**: Works across **NVIDIA NVENC**, **AMD AMF**, and **Intel QSV** without locking to a single GPU vendor, with automatic multi-tier fallback (`VRAM → HWRAM → CPU`).
- **Per-Display VRAM Isolation**: Virtual displays (e.g., emulator or dummy display adapters) no longer trigger a global GDI fallback that disables VRAM zero-copy on physical monitors.
- **Hardware AV1 Zero-Copy Encoding**: Native probe &amp; encode support for `av1_nvenc` (RTX 40+), `av1_amf` (RX 7000+), and `av1_qsv` (Intel Arc / Core Ultra), automatically falling back to multi-threaded `libaom` on older GPUs or when hardware encoding is disabled.
- **True 120 / 144Hz VFR &amp; CFR Modes**: Removed the legacy 30fps VRAM hardcoding. Added Moonlight-style **CFR** (zero-timeout poll + absolute-deadline frame pacing with 1.5ms tail spin) alongside **VFR** idle frame dropping.
- **Live Bitrate Control &amp; YUV 4:4:4**: Real-time Mbps ceiling slider (`Auto` / `5–100 Mbps`) synced directly with encoder rate control; toggling **YUV 4:4:4** automatically negotiates VP9/AV1 4:4:4 instead of being silently ignored on H.264/H.265.
- **Settings Linkage**: Global **Hardware Codec** toggle (`enable-hwcodec`) hot-switches active sessions between GPU zero-copy and software fallback without restarting; global FPS mode, FPS cap, and bitrate defaults automatically populate new sessions.

### 2. Modular Network Kernel &amp; Aggressive P2P (`libsoluna_net v0.2.0`)
- **Stateful Congestion Control &amp; Pacing**: Delay-gradient + packet-loss bandwidth estimator (`SolunaCongestionController`) paired with a `TokenBucketPacer` so interactive keyboard/mouse packets bypass video bursts, feeding real-time target bitrate into `VideoQoS`.
- **Runtime Kernel Switching**: Switch live between **Solunar P2P**, **RustDesk Native**, or an **External Plugin** (`.dylib` / `.dll` / `.so`) loaded via C-ABI v3, synced with sidebar **Auto Mode**.
- **Independent Signaling Server (`solunar-signal`)**: Fixed rendezvous port selection (`udp && tcp` preference) and TCP state tracking for reliable direct LAN &amp; WAN hole punching.

### 3. Modern Desktop Workspace &amp; Zero-Overlap Session HUD
- **Brand &amp; Runtime Decoupling**: Independent config directories, logs, IPC pipes, Windows installer, and incoming connection manager — can coexist safely alongside upstream RustDesk with zero conflicts.
- **Redesigned Floating Session HUD**:
  - **Remote Displays Panel**: Multi-monitor grid switching, view scaling (`Adaptive / Original 1:1 / Scroll`), quick remote resolution chips, cursor/audio/clipboard toggles.
  - **Stream Quality Panel**: One-click scene presets (`Office Eco`, `Balanced`, `Editing 4:4:4`, `Gaming Low-Latency`), VFR/CFR switch, `30/60/120/144 fps` cap, `Mbps` bitrate slider, codec selector, and YUV 4:4:4 toggle.
  - **Live Telemetry Dropdown**: Click the compact top-left status pill to inspect live FPS, latency, speed, target bitrate, active codec/chroma (`H.265 · 4:2:0`, `AV1 · 4:2:0`, `VP9 · 4:4:4`), transport path (`Direct UDP/TCP` or `Relay`), and persistent HUD toggle.
- **6-Language i18n &amp; Native Typography**: Auto-detects system locale (`zh-CN`, `zh-TW`, `en`, `ja`, `ko`, `es`) with full multi-window isolate sync; native `Segoe UI Variable` + `Cascadia Mono` on Windows and SF Pro / Menlo on macOS.
- **Honest WIP Labeling**: Unimplemented features (HDR10, virtual display creation, standalone file/terminal tabs) are explicitly labeled as inactive rather than acting as fake switches.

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

### 🎮 Remote Session, Stream Quality &amp; Live Telemetry HUD

<div align="center">
  <img src="docs/screenshots/remote-session.png" alt="Remote Session &amp; Telemetry HUD" width="100%" />
  <br />
  <sub>📊 Floating session HUD with scene presets, VFR/CFR &amp; bitrate controls, multi-monitor switching, and live telemetry dropdown.</sub>
</div>

### 🔌 Hot-Swappable Network Kernel (`libsoluna_net v0.2.0`)

<div align="center">
  <img src="docs/screenshots/settings-network.png" alt="Hot-Swappable Network Modules &amp; Auto Mode" width="100%" />
  <br />
  <sub>⚡ Live transport module switching (Solunar P2P / RustDesk Native / External Plugin) synced with sidebar <strong>Auto Mode</strong>.</sub>
</div>

### 📁 File Transfer &amp; 💻 Remote Terminal *(Standalone Views Planned for v0.7+)*

<table>
  <tr>
    <td width="50%" align="center">
      <img src="docs/screenshots/file-transfer.png" alt="Dual-Pane File Transfer Preview" width="100%" />
      <br />
      <sub>📁 <strong>Dual-Pane File Transfer</strong> — Design preview (currently available inside active sessions)</sub>
    </td>
    <td width="50%" align="center">
      <img src="docs/screenshots/remote-terminal.png" alt="Multi-Tab Remote Terminal Preview" width="100%" />
      <br />
      <sub>💻 <strong>Remote Terminal</strong> — Design preview (currently available inside active sessions)</sub>
    </td>
  </tr>
</table>

---

<h2 id="codec--hardware-matrix">🎬 Codec &amp; Hardware Matrix</h2>

| Codec | Chroma | Windows Host (Encode) | macOS Viewer (Decode) | Fallback |
| :--- | :--- | :--- | :--- | :--- |
| **H.265 (HEVC)** *(Default)* | `4:2:0` | D3D11 VRAM Zero-Copy (`NVENC / AMF / QSV`) | VideoToolbox Hardware (M1–M4) | HWRAM → VP9 |
| **AV1** | `4:2:0` / `4:4:4` | D3D11 VRAM Zero-Copy (`av1_nvenc / av1_amf / av1_qsv`) | VideoToolbox Hardware (**M3/M4**); `AomDecoder` (**M1/M2**) | Multi-threaded `libaom` CPU |
| **H.264 (AVC)** | `4:2:0` | D3D11 VRAM Zero-Copy (`NVENC / AMF / QSV`) | VideoToolbox Hardware (M1–M4) | HWRAM → VP9 |
| **VP9** | `4:2:0` / `4:4:4` | Multi-threaded `libvpx` (no frame drop, speed 8) | Software (`libvpx`) | Universal fallback |

---

<h2 id="architecture--modules">🧱 Architecture &amp; Module Versions</h2>

SolunarDesk uses per-module semantic versioning so independent transport and codec layers can evolve and be verified cleanly:

| Module | Path | Version | Role |
| :--- | :--- | :---: | :--- |
| **SolunarDesk Client** | `Cargo.toml` / `flutter/` | `0.4.0` | Desktop Host &amp; Viewer (Windows x64, macOS arm64) |
| **soluna-hwcodec** | `crates/soluna-hwcodec` | `0.9.0` | Cross-vendor GPU zero-copy encode &amp; VideoToolbox decode layer |
| **soluna-protocol** | `crates/soluna-protocol` | `0.2.0` | Shared wire constants (`OptionMessage` fields 40/41, C-ABI v3) |
| **soluna-transport** | `crates/soluna-transport` | `0.2.0` | P2P NAT traversal, port probing, KCP, congestion control &amp; pacer |
| **soluna-net-plugin** | `crates/soluna-net-plugin` | `0.2.0` | Hot-swappable dynamic library (`libsoluna_net.{dll,dylib,so}`) |
| **solunar-signal** | `server/rustdesk-server` | `0.2.0` | Standalone Linux P2P rendezvous &amp; signaling server |

---

<h2 id="roadmap">🗺️ Roadmap</h2>

| Milestone | Scope | Status |
| :--- | :--- | :---: |
| **v0.1 – v0.2** | Brand &amp; runtime decoupling, modern Flutter 3.44.9 shell (Lunar/Solar/System, 6 languages), standalone `solunar-signal` | 🟢 Done |
| **v0.3** | Modular network kernel (`libsoluna_net v0.2.0`, ABI v3), delay-gradient congestion control, token-bucket pacing, runtime plugin hot-load | 🟢 Done |
| **v0.4** *(Current)* | Windows cross-vendor VRAM zero-copy 120/144Hz (VFR/CFR + Mbps cap), `soluna-hwcodec v0.9.0` hardware AV1 encode, macOS VideoToolbox AV1 decode + fallback, redesigned Display / Stream Quality / Telemetry HUD panels | 🟢 Done |
| **v0.5** *(Next)* | **GPU Hardware HEVC 4:4:4** zero-copy pipeline (D3D11 YUV444 shader + macOS 4:4:4 decode routing) for smooth 120fps true-color editing; **Full Hot-Swappable Network Stack** (move full session setup &amp; data plane into external kernel plugin) | 🟡 Planned |
| **v0.6** | **HDR10 (10-bit P010)** end-to-end streaming, virtual display driver integration, adaptive remote resolution, and weak-network transport tuning | 🔵 Planned |
| **v0.7+** | Standalone dual-pane File Transfer &amp; multi-tab Remote Terminal workspace views, Linux PipeWire/DMA-BUF desktop support, and mobile viewer | 🟣 Planned |

---

<h2 id="license">📄 License</h2>

SolunarDesk is licensed under the **GNU Affero General Public License v3.0 (AGPL-3.0)**, inherited from upstream RustDesk.

<div align="center">
  <sub>🌙 Built from RustDesk 1.5.4 — engineered for modern desktops.</sub>
</div>
