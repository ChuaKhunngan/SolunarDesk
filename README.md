<div align="center">

<img src="res/128x128@2x.png" width="92" height="92" alt="SolunarDesk" />

<h1>SolunarDesk</h1>

<p>
  <strong>Low-latency remote desktop rebuilt for modern 64-bit operating systems.</strong>
</p>

<p>
  <img src="https://img.shields.io/badge/release-v0.5.0-6B7CFF?style=flat-square" alt="Release v0.5.0" />&nbsp;
  <img src="https://img.shields.io/badge/kernel-Solunar%20Pulse%20v1.4.1-10B981?style=flat-square" alt="Solunar Pulse v1.4.1" />&nbsp;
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

| Layer | 🏛️ Upstream / Legacy-First Clients | ⚡ SolunarDesk (`v0.5.0`) |
| :--- | :--- | :--- |
| **🌐 Network &amp; Signal** | Monolithic KCP/TCP transport, HoL-blocked input, coupled `hbbs/hbbr` | **Built-in `Solunar Pulse v1.4.1`** (pure-Rust SLNP + BBRv3 ProbeBW + `3×BDP` Safe Cruise + GF(256) RLNC 0-RTT FEC + Priority-0 `AES-256-GCM` Input) &amp; **Mihomo-style C-ABI v4 hot-swap kernels** (`libsolunar_pulse` / `libsolunar_net`) |
| **🖥️ Capture &amp; Encode** | 30fps VRAM cap, global GDI veto on virtual displays, H.264/H.265 4:2:0 only | **Per-display D3D11 VRAM zero-copy** (NVENC / AMF / QSV) up to **480Hz**, **cross-vendor hardware AV1**, **hardware NVENC YUV 4:4:4**, and automatic CPU fallback |
| **🎞️ Frame Pacing &amp; Bitrate** | VFR-only office pacing; coarse quality tiers | **VFR** + **CFR** (`30–480 Hz`), **Safe Cruise** auto-optimal bitrate up to **500 Mbps**, and **YUV 4:4:4** true color |
| **🍏 Apple Silicon Decode** | Software AV1 only | **VideoToolbox hardware decode** for H.265, H.264, and **AV1 (M3/M4)** with seamless fallback to `AomDecoder` on M1/M2 |
| **🎨 Desktop Client** | Enterprise clutter &amp; coupled branding | Modern **Flutter 3.44.9** workspace (**Lunar Dark / Solar Light / System**), unified Solunar glass toolbar popovers, dual audio mute (remote speakers vs local playback), and 6 languages |

---

<h2 id="whats-improved">⚡ What's Improved</h2>

### 1. Cross-Vendor GPU Zero-Copy Streaming (`solunar-hwcodec v0.9.1`)
- **Vendor-Agnostic D3D11 VRAM Pipeline**: Works across **NVIDIA NVENC**, **AMD AMF**, and **Intel QSV** without locking to a single GPU vendor, with automatic multi-tier fallback (`VRAM → HWRAM → CPU`).
- **Per-Display VRAM Isolation**: Virtual displays (e.g., emulator or dummy display adapters) no longer trigger a global GDI fallback that disables VRAM zero-copy on physical monitors.
- **Hardware AV1 &amp; True-Color YUV 4:4:4**: Native probe &amp; encode support for `av1_nvenc` / `av1_amf` / `av1_qsv` plus **NVENC H.264 High 4:4:4 / HEVC RExt (`AV_PIX_FMT_YUV444P`)** with automatic NV12 / software fallback.
- **30–480 Hz VFR &amp; CFR Modes + 500 Mbps Cap**: Unlocked presets (`30 / 60 / 90 / 120 / 144 / 240 / 360 / 480 Hz`) and live bitrate ceiling up to `500 Mbps` paired with **Safe Cruise** autonomous bitrate control.
- **Dual Audio Mute**: Independent **Mute remote speakers** (auto-restored on disconnect) and **Mute local playback** toggles.
- **Settings Linkage**: Global **Hardware Codec** toggle (`enable-hwcodec`) hot-switches active sessions between GPU zero-copy and software fallback without restarting; global FPS mode, FPS cap, and bitrate defaults automatically populate new sessions.

### 2. Pure-Rust Transport Kernel (`solunar-pulse v1.4.1`, C-ABI v4) — [See Full 2560×1600 @ 120Hz Benchmark](docs/TRANSPORT_BENCHMARK.md)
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

| Module | Path | Version | ABI / Proto | Role |
| :--- | :--- | :---: | :---: | :--- |
| **SolunarDesk Client** | `Cargo.toml` / `flutter/` | `0.5.0` *(base `1.5.4`)* | — | Desktop Host &amp; Viewer (Windows x64, macOS arm64) |
| **solunar-pulse** *(Default Built-in Kernel)* | `crates/solunar-pulse` | `1.4.1` | `ABI v4 / SLNP v1` | Pure-Rust BBRv3 + `3×BDP` Safe Cruise + GF(256) RLNC FEC + `AES-256-GCM` Input |
| **solunar-protocol** | `crates/solunar-protocol` | `0.2.0` | `ABI v4 / Proto v1` | Shared wire constants (`OptionMessage` fields 40/41/42) &amp; C-ABI v4 vtable |
| **solunar-transport** *(Host P2P &amp; Plugin Runtime)* | `crates/solunar-transport` | `0.5.0` | `ABI v4` | Host-side NAT traversal, port probing, C-ABI v4 plugin loader &amp; `solunar-net-cli` |
| **solunar-hwcodec** (`hwcodec`) | `crates/solunar-hwcodec` | `0.9.1` | — | Cross-vendor GPU zero-copy encode, NVENC `YUV 4:4:4`, VideoToolbox decode |
| **solunar-net-plugin** *(Optional KCP Kernel)* | `crates/solunar-net-plugin` | `0.6.1` | `ABI v4` | Hot-swappable Hybrid KCP + dual-lane adaptive plugin (`libsolunar_net`) |
| **solunar-net-rustdesk** *(Optional Compat Kernel)* | `crates/solunar-net-rustdesk` | `0.5.1` | `ABI v4` | Hot-swappable upstream RustDesk-compatible KCP plugin (`libsolunar_net_rustdesk`) |
| **solunar-signal / solunar-relay** | `server/rustdesk-server` / `deploy/` | `0.3.0` *(base `1.1.14`)* | `Proto v1` | Standalone decoupled Linux P2P Signal &amp; Relay servers + one-click installer |

---

<h2 id="roadmap">🗺️ Roadmap</h2>

| Milestone | Scope | Status |
| :--- | :--- | :---: |
| **v0.1 – v0.2** | Brand &amp; runtime decoupling, modern Flutter 3.44.9 shell (Lunar/Solar/System, 6 languages), standalone `solunar-signal` | 🟢 Done |
| **v0.3** | Modular network kernel (ABI v3), delay-gradient congestion control, token-bucket pacing, runtime plugin hot-load | 🟢 Done |
| **v0.4** | Windows cross-vendor VRAM zero-copy 120/144Hz (VFR/CFR + Mbps cap), `solunar-hwcodec` hardware AV1 encode, macOS VideoToolbox AV1 decode + fallback, redesigned Display / Stream Quality / Telemetry HUD panels | 🟢 Done |
| **v0.5** *(Current)* | **Built-in `Solunar Pulse v1.4.1`** (zero-KCP/TCP SLNP + BBRv3 Safe Cruise + GF(256) RLNC FEC + Priority-0 Input), **Mihomo-style C-ABI v4 hot-swap kernels**, **480 Hz / 500 Mbps unlock**, **NVENC Hardware YUV 4:4:4** (codec pipeline), Birthday-Paradox UDP / dual-leg TCP punch + TUN fake-SYN-ACK immunity, dual audio mute, unified Solunar floating toolbar, &amp; `2560×1600 @ 120Hz` benchmark suite | 🟢 Done |
| **v0.5.x** *(Next)* | Complete **Hardware YUV 4:4:4** capability negotiation, fix **Direct IP** connections, enable **File Transfer &amp; Remote Terminal** modern views, clean up Home Connect actions (4 items, dropping TCP Tunnel &amp; View Only), complete all **Settings WIP** items, optional **Lock on Disconnect** (Win/macOS), and verify **Screen Recording &amp; Remote Camera** | 🟡 Planned |
| **v0.6** | **HDR10 (10-bit P010)** end-to-end streaming, **Virtual Display** &amp; adaptive remote resolution, **Privacy Screen** (blackout or custom wallpaper on host), Windows Process Loopback audio isolation, and **macOS Host Parity** (`ScreenCaptureKit` + `IOSurface` zero-copy to `VideoToolbox`, `CGVirtualDisplay`, &amp; smart Win ↔ macOS keymaps) | 🟠 Planned |
| **v0.7** | Modern **Linux** desktop client (PipeWire / DMA-BUF) &amp; modern **Android** viewer-only client | 🟣 Planned |
| **v0.8+** | Open network kernel plugin platform &amp; public C-ABI v4 benchmark sandbox | ⚪ Future |

---

<h2 id="license">📄 License</h2>

SolunarDesk is licensed under the **GNU Affero General Public License v3.0 (AGPL-3.0)**, inherited from upstream RustDesk.

<div align="center">
  <sub>🌙 Built from RustDesk 1.5.4 — engineered for modern desktops.</sub>
</div>
