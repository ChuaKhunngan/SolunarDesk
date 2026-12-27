<div align="center">

<img src="res/128x128@2x.png" width="92" height="92" alt="SolunarDesk" />

<h1>SolunarDesk</h1>

<p>
  <strong>Ultra-low-latency remote desktop built for modern 64-bit operating systems.</strong>
</p>

<p>
  <a href="https://github.com/ChuaKhunngan/SolunarDesk/releases">
    <img src="https://img.shields.io/badge/release-v0.7.0-6B7CFF?style=flat-square" alt="Release v0.7.0" />
  </a>&nbsp;
  <img src="https://img.shields.io/badge/transport-Solunar%20Pulse%20v1.8.0%20(SLNP)-10B981?style=flat-square" alt="Solunar Pulse v1.8.0 SLNP" />&nbsp;
  <img src="https://img.shields.io/badge/base-RustDesk%201.5.4-4B5563?style=flat-square" alt="Based on RustDesk 1.5.4" />&nbsp;
  <img src="https://img.shields.io/badge/UI-Flutter%203.44.9-02569B?style=flat-square" alt="Flutter 3.44.9" />&nbsp;
  <img src="https://img.shields.io/badge/platforms-Windows%20x64%20%7C%20macOS%20arm64%20%7C%20Linux%20Server-10B981?style=flat-square" alt="Platforms" />&nbsp;
  <img src="https://img.shields.io/badge/license-AGPL--3.0-F59E0B?style=flat-square" alt="License AGPL-3.0" />
</p>

<p>
  <a href="https://apps.microsoft.com/detail/9pd71brt505f?ocid=webpdpshare"><strong>Microsoft Store</strong></a> &nbsp;·&nbsp;
  <a href="#installation">Installation</a> &nbsp;·&nbsp;
  <a href="#interface">Interface</a> &nbsp;·&nbsp;
  <a href="#why-solunardesk">Why SolunarDesk</a> &nbsp;·&nbsp;
  <a href="#solunar-canvas">SolunarCanvas</a> &nbsp;·&nbsp;
  <a href="#color-management">Color Management</a> &nbsp;·&nbsp;
  <a href="#features">Features</a> &nbsp;·&nbsp;
  <a href="#codec--hardware-matrix">Codec Matrix</a> &nbsp;·&nbsp;
  <a href="#architecture--modules">Architecture</a> &nbsp;·&nbsp;
  <a href="#benchmarks">Benchmarks</a> &nbsp;·&nbsp;
  <a href="#roadmap">Roadmap</a>
</p>

</div>

SolunarDesk is an open-source remote desktop client and server stack forked from **RustDesk 1.5.4**, rebuilt for modern 64-bit hardware (**Windows 10/11 x64** and **macOS Apple Silicon**). It combines a custom pure-Rust streaming transport (**Solunar Pulse v1.8.0 / SLNP**), **Solunar-Phase 2.0 end-to-end frame-to-eye convex optimization**, cross-vendor GPU zero-copy capture and decode up to **480 Hz / 1000 Mbps**, **SolunarCanvas physical-space multi-display orchestration with per-window native direct scanout**, **end-to-end zero-copy color management with automatic Display P3 negotiation**, and a unified desktop workspace.

<div align="center">
  <img src="docs/screenshots/01-hero-workspace.png" alt="SolunarDesk — Lunar Dark & Solar Light Workspace" width="100%" />
</div>

---

<h2 id="installation">📦 Installation &amp; Quick Start</h2>

Install from the [**Microsoft Store**](https://apps.microsoft.com/detail/9pd71brt505f?ocid=webpdpshare) (Windows) or download the latest desktop builds from [**GitHub Releases**](https://github.com/ChuaKhunngan/SolunarDesk/releases).

### Windows (10 / 11, x64)
- **Installer (`*-install.exe`) *(Recommended)***: Download from [**GitHub Releases**](https://github.com/ChuaKhunngan/SolunarDesk/releases) for one-click setup with background service and full HDR virtual display support.
- **Portable (`.zip`)**: Extract and run `SolunarDesk.exe` directly — no installation required.
- **Microsoft Store**: Install from the [**Microsoft Store**](https://apps.microsoft.com/detail/9pd71brt505f?ocid=webpdpshare) for automatic updates and Smart App Control compatibility *(uses standard SDR virtual display)*.

### macOS (Apple Silicon)
1. Download the `.dmg` disk image and drag **`SolunarDesk.app`** into `/Applications`.
2. On first launch, grant **Screen Recording** and **Accessibility** permissions in **System Settings → Privacy &amp; Security**.

### Ready Out of the Box
- **Zero setup required**: Just install, enter your partner's Device ID and password, and connect — SolunarDesk comes with a built-in server and **Smart Auto Mode** enabled by default (automatically tuning hardware encoding, frame pacing, and color accuracy).

<details>
<summary><strong>Advanced: Proxy TUN / VPN &amp; Self-Hosting (Optional)</strong></summary>

- **Using Clash / Mihomo / Surge TUN or Tailscale / WireGuard**: Proxy TUN bypass is enabled automatically to keep direct P2P fast. If you connect specifically over **Tailscale / WireGuard** virtual IPs, turn off **Settings → Network → Bypass Proxy TUN for P2P**.
- **Self-Hosting Your Own Server (Linux)**: Prefer full control over signaling and relay traffic? Follow the [**Self-Hosting Server Guide (`deploy/README.md`)**](deploy/README.md) to deploy `solunar-signal` and `solunar-relay` with the one-click script.

</details>

> [!NOTE]
> Legacy 32-bit Windows and Intel x86 macOS are intentionally unsupported so the entire pipeline can target modern GPU zero-copy and high-refresh APIs. Modern Linux desktop support is planned for **v0.7.x**.

---

<h2 id="interface">📸 Interface</h2>

### 🎮 Floating Session Cockpit — Telemetry, Quality &amp; Displays

<div align="center">
  <img src="docs/screenshots/02-streaming-cockpit.png" alt="Real-Time Telemetry, Quality &amp; Displays Cockpit" width="100%" />
  <br />
  <sub>📊 Dark-glass floating toolbar with 5-stage pipeline telemetry, 480 Hz scene presets, 10-bit HDR10 &amp; YUV 4:4:4 controls, and physical/virtual display management.</sub>
</div>

### 📁 Full-Speed File Transfer &amp; 💻 Multi-Shell Remote Terminal

<div align="center">
  <img src="docs/screenshots/03-files-and-terminal.png" alt="Dual-Pane File Transfer &amp; Multi-Shell Terminal" width="100%" />
  <br />
  <sub>⚡ Dual-pane LAN file transfer with 3-tier speed control (Limited / Normal / Max) and E2E encrypted multi-shell terminal inside the same window.</sub>
</div>

### 🛡️ Edge-Docked Host Guard &amp; 5-State Sunrise Aura

<div align="center">
  <img src="docs/screenshots/04-host-guard-aura.png" alt="Edge-Docked Host Guard &amp; 5-State Sunrise Aura" width="100%" />
  <br />
  <sub>🌅 Hidden when idle — wakes along the right screen edge with 5-state proximity lighting, instant permission toggles, and live Lunar/Solar theme sync.</sub>
</div>

### 🔌 Hot-Swappable Pure-Rust Network Kernel &amp; TUN Bypass

<div align="center">
  <img src="docs/screenshots/05-network-kernel.png" alt="Hot-Swappable Network Kernel &amp; SLNP Benchmarks" width="100%" />
  <br />
  <sub>⚡ Switch live between Solunar Pulse (SLNP), RustDesk Native, or external C-ABI v4 plugins with automatic Proxy TUN bypass and Smart Auto Mode.</sub>
</div>

### ✨ Gaming Peripherals, Privacy &amp; Cross-Platform

<div align="center">
  <img src="docs/screenshots/06-feature-bento.png" alt="125 Hz Gamepad, Privacy Screen + Virtual Displays &amp; Cross-Platform" width="100%" />
  <br />
  <sub>🎮 125 Hz gamepad + mute-safe 5 ms audio, Privacy Screen with zero-flash virtual displays, and Windows / macOS / Linux self-hosting.</sub>
</div>

---

<h2 id="why-solunardesk">🧭 Why SolunarDesk</h2>

First, huge thanks to the **RustDesk** team and open-source community — SolunarDesk started from RustDesk 1.5.4 and `rustdesk-server`, and their foundation made this project possible.

**SolunarDesk is not a UI reskin.** To maintain decade-old OSes and enterprise portals, legacy-first remote desktop clients accept compromises in transport latency, capture pipelines, and codec flexibility. SolunarDesk pairs **aggressive P2P NAT traversal** with **Moonlight-class GPU zero-copy streaming** in a clean, personal-first workspace:

| Layer | 🏛️ Upstream / Legacy-First Clients | ⚡ SolunarDesk |
| :--- | :--- | :--- |
| **🌐 Transport** | • Monolithic KCP/TCP<br/>• HoL-blocked input<br/>• Coupled `hbbs/hbbr` | • Built-in **`Solunar Pulse v1.8.0` (`SLNP`)** — *Flight-Control-Inspired 4Hz Congestion Engine*: pure-Rust BBRv3 + `dQ/dt` delay-gradient 3-zone continuous pacing + live `PhaseFeedback` telemetry for **Solunar-Phase 2.0**<br/>• `3×BDP` dynamic inflight + RFC 8985 TLP RTO + Loss-adaptive GF(256) RLNC 0-RTT FEC<br/>• Priority-0 `AES-256-GCM` input lane &amp; zero-disconnect C-ABI v4 hot-swap kernels |
| **🕳️ NAT &amp; Proxy** | • Degrades under Clash / Mihomo TUN<br/>• Fails on symmetric NAT | • Kernel-level **Proxy TUN Bypass** (`IP_BOUND_IF` / `IP_UNICAST_IF`, including `172.18/19` TUN subnets, toggleable for Tailscale / VPN) + delayed TCP `PunchHoleSent` fallback for reliable reconnects<br/>• Multi-egress **port-preserving NAT punch**, Birthday-Paradox 32-socket UDP + 64-port spray<br/>• Parallel dual-leg TCP punch &amp; 443-first auto port probing<br/>• Direct IP enabled by default |
| **🖥️ Capture &amp; Encode** | • 30 fps VRAM cap<br/>• Cross-display ICC color shift<br/>• 4:2:0 / 8-bit only | • **Native 3-Vendor D3D11 VRAM Zero-Copy (`solunar-hwcodec 1.1.0`)**: native NVIDIA **NVENC 12.1**, **AMD AMF v1.5.3**, and **Intel oneVPL v2.18.0** up to **480 Hz / 1000 Mbps** with same-GPU zero-copy on wired iGPUs, D3D12 UMA-aware cross-GPU DMA offload, D3DKMT IDD proxy adapter filtering, hot `force_idr` without encoder teardown, &amp; **macOS callback-driven async-push zero-copy VideoToolbox (`VT_ZC`)** with live Metal + VideoToolbox hardware probing<br/>• **Solunar-Phase 2.0 (`solunar-phase 2.0.0`)**: End-to-end frame-to-eye convex optimization with single bitrate authority, Smith-Predictor PLL capture phase nudge, and session-scoped online weak-Wi-Fi/AWDL link learner<br/>• **End-to-End Zero-Copy Color Management** with automatic **Display P3 / sRGB** negotiation &amp; explicit VUI/NCLC tagging<br/>• **10-bit / 8-bit SDR Color Depth Toggle** (auto-synced per scene preset across Windows &amp; macOS) &amp; **Bidirectional 10-bit PQ HDR10** (Windows direct HLSL `FP16 → P010` &amp; macOS 15+ `ScreenCaptureKit` `P010` Main10)<br/>• **CUDA–D3D11 Interop 4:4:4 zero-copy** (NVENC), hardware **AV1**, built-in **`SolunarVDD 0.6.11.0`** (HDR10 + hardware cursor separation + 90° rotation), &amp; macOS `ScreenCaptureKit` 120 Hz (dynamic `queueDepth`) + `CGVirtualDisplay` (ultrawide/portrait + exact `CGDisplayMode` restore) |
| **🍏 Decode &amp; Render** | • CPU frame copies<br/>• Software AV1 only<br/>• Washed-out / shifted remote colors | • **SolunarCanvas (`solunar-canvas 1.0.1`) Per-Window Native Direct Scanout**: macOS per-`NSWindow` `CAMetalLayer` with multi-layer `uvRect` cropping &amp; independent per-screen `CVDisplayLink` pacing (120 Hz + 60 Hz never throttle each other); Windows per-`HWND` multi-piece DirectComposition with isolated D3D11 devices &amp; shared `ID3D11Fence`<br/>• **Native 3-Vendor D3D11 Zero-Copy Decode (`solunar-hwcodec 1.1.0`)**: native **CUVID NVDEC**, **AMD AMF v1.5.3**, and **Intel oneVPL v2.18.0** with hardware **AV1 / H.265 / H.264 / `P010` 10-bit / `4:4:4`** decode<br/>• **Solunar-Phase 2.0 Display-Sync Frame Pacing** (macOS decoupled VSync + `CVPixelBufferPool` &amp; Windows VSync/VBlank with display-Hz-scaled queue trim &amp; input-intent telemetry) linked live to macOS `ScreenCaptureKit` `queueDepth`<br/>• **Windows DirectComposition True HDR10 &amp; DXGI Flip Model Bypass** (`R10G10B10A2` / `RGBA16F` scRGB, `ALLOW_TEARING`) &amp; **macOS `CAMetalLayer` Direct-Out** + `.rgba16Float` **EDR HDR10**, **Auto Display P3**, Metal **`YUV444P`**, &amp; hardware AV1 decode on M3+ |
| **🎛️ Scene-Aware QoS** | • Single 3-second bitrate staircase | • **Solunar-Phase 2.0** + 4 end-to-end **Scene Policies** (`Office`, `Editing 4:4:4`, `Cinema CFR`, `Gaming 120 fps`) with complete 10-bit SDR auto-mode parity<br/>• Single bitrate authority hard-clamped to SLNP congestion, session-scoped online weak-Wi-Fi trust-region learner, 200 ms+ AWDL impulse decoupling, &amp; hardware **`encode_ms`** protection<br/>• **5 ms Low-Delay Gaming Opus** audio framing (channel-aware) + VFR idle text sharpening (`StaticRefresh`) |
| **🔊 Audio, Peripherals &amp; Privacy** | • Muting host speakers silences remote audio<br/>• No surround audio / raw input / gamepad rumble | • **Lock-Free SPSC Audio Playback (`ringbuf 0.3`) &amp; 1.0x Unity Gain**: Zero-contention playback buffer, Windows WASAPI 1.0x unity session volume, &amp; **session-scoped host speaker mute** (applies saved preference on connect, restores pre-session host OS mute on disconnect, mirrors live host OS mute changes)<br/>• **End-to-End 5.1 / 7.1 Opus Multistream Surround Audio** (Win &amp; Mac): discrete 6ch/8ch on surround endpoints, ITU-R BS.775-1 stereo downmix, &amp; graceful 192 kbps HD Stereo fallback preserving **Windows Process Loopback** / **macOS 14.2+ CoreAudio Process Tap** speaker-mute isolation<br/>• **Direct-to-Rust Fullscreen Raw Mouse Input** (`NSEvent` / `WM_INPUT`), **125 Hz XInput / DualSense Gamepad Passthrough** with **Haptic Rumble &amp; macOS Gyro** (`LANE_INPUT` → ViGEmBus / CoreHaptics / `GCMotion`), &amp; **Unattended Local Mic Redirection**<br/>• **Privacy Screen** (built-in ambient wallpaper on Win &amp; macOS or custom wallpaper, **zero-exposure virtual display coexistence**), **Lock on Disconnect** &amp; **Auto-Start** |
| **🎨 Workspace** | • Multi-window clutter<br/>• Legacy host popup dialogs | • **SolunarCanvas Multi-Display Orchestration** (physical-space arrangement, freeform overlapping/Z-order, clean Fullscreen vs. Windowed decoupling restoring native 1:1 multi-monitor windows) + unified top-tab workspace (Desktop, full-speed SolunarUI File Transfer with 3-tier speed selector, Terminal, Camera)<br/>• **Modernized Settings Architecture**: pinned core cards, 3-card visual theme previews, collapsible drawers with live enabled counts, unified **Auto Mode** banners across Security / Network / Streaming, &amp; runtime Debug IPC hot-reload<br/>• **Edge-Docked Host Security Drawer (`--cm`)** with invisible-when-idle proximity **Sunrise Aura**, 5-state alerts &amp; live theme sync<br/>• Clean **Service System Tray / Menu Bar** (live status, Start on boot toggle, Disconnect All, Stop service)<br/>• Responsive dark-glass floating toolbar, **Auto Mode**, &amp; automatic Win ↔ macOS `Ctrl ↔ Command` + reverse scroll wheel linkage<br/>• **True in-place auto-updater** (with rendered Markdown release notes) + auto-relaunch &amp; 6 languages |

---

<h2 id="solunar-canvas">🖼️ SolunarCanvas — Physical-Space Multi-Display Orchestration</h2>

<div align="center">
  <img src="docs/screenshots/09-solunar-canvas.png" alt="SolunarCanvas — Physical-Space Multi-Display Arrangement, Z-Order Layering &amp; Virtual Display Studio" width="100%" />
  <br />
  <sub>📐 Arrange physical and virtual remote displays in real millimeter space — with freeform cross-screen spanning, Z-order stacking, live virtual display presets &amp; 90° rotation, monitor calibration, and per-window native direct scanout.</sub>
</div>

<br />

**SolunarCanvas (`solunar-canvas 1.0.1`)** replaces rigid "one-window-per-monitor" remote desktop layouts with a physical-space multi-display studio built directly into the session cockpit:

- **Physical-Millimeter Spatial Stage &amp; Monitor Calibration**: Maps your local monitors by real physical dimensions (`mm` / `PPI`) so remote windows align seamlessly across mixed laptop and external displays, with a built-in **Calibrate Monitors** mode for exact bezel and size matching.
- **Freeform Spanning, Overlapping &amp; Z-Order Layering**: Drag, resize, snap-to-fit, or span any remote display across multiple local screens — or stack overlapping layers with explicit **Layer Order** (`Top` receives pointer/keyboard input) and **Precision Size** aspect-locked controls.
- **Live Virtual Display Studio**: Add or remove remote virtual displays (`SolunarVDD` on Windows / `CGVirtualDisplay` on macOS) right from the bottom dock, switch between **16:9**, **16:10 Retina**, and **Ultrawide** native resolutions, or **Rotate Orientation (90°)** between landscape and portrait mid-session.
- **Per-Window Native Direct Scanout &amp; Independent Pacing**: Each local monitor renders through its own native scanout surface (**macOS per-`NSWindow` `CAMetalLayer`** with independent per-screen `CVDisplayLink` pacing so `120 Hz + 60 Hz` monitors never throttle each other; **Windows per-`HWND` multi-piece DirectComposition** with isolated D3D11 devices &amp; shared `ID3D11Fence`), while cleanly decoupling Fullscreen from Windowed 1:1 multi-monitor layouts.

---

<h2 id="color-management">🎨 End-to-End Zero-Copy Color Management &amp; Auto Display P3</h2>

<div align="center">
  <img src="docs/screenshots/07-color-p3.png" alt="Automatic Display P3 &amp; 10-Bit HDR10 vs Legacy ICC Drift" width="100%" />
  <br />
  <sub>🎨 Hardware-normalized Display P3 &amp; 10-bit PQ HDR10 without breaking GPU zero-copy — eliminating washed-out reds and cross-display ICC drift automatically.</sub>
</div>

<br />

> **A problem even Apple's built-in macOS Screen Sharing doesn't solve**

When you remotely connect to a Mac attached to a non-Apple / third-party monitor (or cross-connect between macOS and Windows displays with different ICC profiles), **even Apple's native macOS Screen Sharing and legacy remote desktop clients suffer from noticeable color shifts** — oversaturated reds, washed-out grays, or skewed skin tones — regardless of whether you enable YUV `4:4:4` or HDR.

The root cause is **broken color-space provenance**: traditional clients capture raw display-native pixels baked with the host monitor's ICC profile, encode them without canonical color-space conversion or explicit bitstream VUI/NCLC tags, and blindly hand those values to the viewer's display.

SolunarDesk solves this **end-to-end in hardware without breaking GPU zero-copy**, and negotiates wide-gamut **Display P3** completely automatically:

| Capability | 🍎 Apple macOS Screen Sharing | 🏛️ Upstream / Legacy Clients | ⚡ SolunarDesk (`v0.6.7+`) |
| :--- | :--- | :--- | :--- |
| **Remote Mac + Third-Party Monitor** | ❌ Leaks host monitor ICC → shifted / oversaturated colors on viewer | ❌ Leaks raw display RGB → noticeable color drift | ✅ **Hardware-normalized capture** to canonical **sRGB / Rec.709** or **Display P3** |
| **Wide-Gamut Display P3 Negotiation** | ⚠️ Tied to host display profile; breaks on mixed displays | ❌ None (assumes untagged sRGB / Rec.601) | ✅ **100% Automatic Handshake** (`OptionMessage` field `46`) — zero manual switches |
| **Bitstream Color Metadata (VUI / NCLC)** | ⚠️ Inconsistent across third-party displays | ❌ Missing or mismatched (`Rec.601` / unspecified) | ✅ **Explicit end-to-end VUI &amp; NCLC** (`BT.709` / `Display P3` / `BT.2020 PQ`) on H.264, HEVC, &amp; AV1 |
| **GPU Zero-Copy Pipeline** | ✅ Native | ❌ CPU copies / software fallback | ✅ **Zero-copy preserved** (`ScreenCaptureKit` / D3D11 → VideoToolbox / NVENC → Metal / D3D11) |
| **Cross-OS Accuracy (`macOS ↔ Windows`)** | ❌ macOS-only | ❌ Unmanaged sRGB/ICC mismatch | ✅ **Consistent color fidelity** across macOS ↔ macOS and Windows ↔ macOS |

- **How Automatic Negotiation Works**: On connect, the viewer queries whether its active display supports wide-gamut **Display P3** and advertises capability via `wide_gamut_p3` (`OptionMessage` field `46`). When both sides support Display P3, the pipeline locks to **`kCGColorSpaceDisplayP3`** end-to-end; when either side is standard gamut, it automatically normalizes to canonical **sRGB / BT.709** so colors remain accurate on every screen.

---

<h2 id="features">⚡ Features</h2>

### 1. Pure-Rust Transport Kernel (`Solunar Pulse v1.8.0` / `SLNP`)
> *Flight-Control-Inspired 4Hz Congestion Engine — BBRv3 + Delay-Gradient (`dQ/dt`) 3-Zone Continuous Controller + Live `PhaseFeedback`*

<div align="center">
  <img src="docs/screenshots/08-pulse-engine.png" alt="Solunar Pulse v1.8.0 — Flight-Control-Inspired 4Hz Congestion Engine" width="100%" />
</div>

<br />

- **Zero-KCP, Zero-TCP, Zero-C-Dependency Data Plane**: Built in pure Rust with automatic **`LinkClass` detection** (`Wired` / `Strong Wi-Fi` / `Wi-Fi` / `WAN`) and a **4Hz continuous closed-loop controller** backed by isolated, unpaced **`PING/PONG` physical-link probes** that estimate true queueing delay (`Q`) and queue slope (`dQ/dt`) — immune to 3–6 ms delayed-ACK and sender self-queueing bias.
- **3-Zone Continuous Pacing** *(replaces brittle cliff thresholds and sawtooth overshoot)*:
  1. **Clean Acceleration (`S-Curve Ramp`)**: Smooth 2nd-order S-curve ramp up to **1000 Mbps** with zero app-limited lock — sustaining **800+ Mbps** in Gaming mode on wired gigabit LAN.
  2. **Cruise Deadband**: Zero acceleration across benign wireless micro-jitter, locking smoothly onto the physical link sweet spot (**~20 Mbps** with minimal stutter on congested / weak Wi-Fi) without bitrate thrashing.
  3. **Feedforward Pre-Damping &amp; Proportional Brake**: Uses live queue depth and `dQ/dt` slope to pre-damp before hitting the router queue wall, applying smooth `-5%` to `-25%` proportional deceleration on real overshoot instead of cliff-drop bitrate collapses.
- **Zero-HoL 3-Lane Transport (`PRIMARY` / `INPUT` / `AUDIO`)**: Mouse, keyboard, and 125 Hz gamepad events bypass video bursts on Priority-0 **`LANE_INPUT`**, while audio flows on an independent encrypted Priority-1 **`LANE_AUDIO`** with per-packet **`WMM AC_VO` / DSCP EF** QoS and zero-copy UDP batch TX (`sendmsg_x` / `sendmmsg`).
- **Wi-Fi &amp; WAN Resilience**:
  - **LAN &amp; Wi-Fi (`< 25 ms` RTT)**: Dynamic `3×BDP` inflight cap (`512 KB–4 MB`), **1024-bit Extended SACK**, **RFC 8985 TLP-paced RTO** (260 ms Wi-Fi floor), and AWDL cliff shielding absorb macOS off-channel scans cleanly, while 1-RTT surgical NACK recovers drops in 3–6 ms with **0% wasted FEC airtime**.
  - **WAN (`>= 25 ms` RTT)**: **Loss-adaptive GF(256) RLNC 0-RTT FEC** recovers single and double packet drops in zero round-trips, paired with stable-fiber BDP scaling above 100 Mbps.
- **One-Shot Relay → Direct P2P Upgrade &amp; Ethernet-First LAN**: Sessions that start on Relay silently upgrade to Direct P2P once 60 seconds of continuous direct stability is verified (strictly one-shot with standardized transport labels and anti-flapping guard); wired Ethernet NICs are prioritized ahead of Wi-Fi on dual-homed hosts.
- **Extreme NAT Traversal &amp; TUN Proxy Bypass**:
  - Binds P2P UDP sockets directly to the physical NIC (`IP_BOUND_IF` on macOS, `IP_UNICAST_IF` on Windows) when a proxy TUN is active — with a **Settings toggle (default ON)** for Tailscale / WireGuard users.
  - **Multi-egress NAT port-preserving UDP punch**, **Birthday-Paradox 32-socket UDP + 64-port spray**, parallel dual-leg TCP hole punching with `MSG_PEEK` anti-fake-SYN-ACK verification (never hijacking a punched UDP handshake), and **443-first automatic port probing** for both `solunar-signal` and `solunar-relay`.
- **Zero-Disconnect Hot-Swappable Kernels (C-ABI v4)**: Switch live between built-in **Solunar Pulse**, **RustDesk Native**, or external `.dylib`/`.dll`/`.so` transport plugins without dropping your online Signal connection — synced reliably across multi-process Windows IPC (both Portable and Microsoft Store MSIX builds).

### 2. Solunar-Phase 2.0, GPU Zero-Copy Pipeline &amp; End-to-End Scene Policies
- **Solunar-Phase 2.0 (`solunar-phase 2.0.0`) — End-to-End Frame-to-Eye Convex Optimization**:
  - Unifies host capture pacing, hardware encode (`bitrate`, `vbv_window_ms`, `max_frame_bytes`, `min_qp`/`max_qp`, hot `force_idr`), `Solunar Pulse v1.8.0` SLNP congestion target, and client display VSync into a single closed-loop controller with **single bitrate authority**.
  - **Online Weak-Wi-Fi Link Learner &amp; AWDL Decoupling**: Session-scoped trust-region learner identifies sustained weak-Wi-Fi walls, severs 2 Mbps ratchet spirals, and decays transient 200 ms+ macOS AWDL off-channel impulses without collapsing steady-state bitrate.
  - **Smith-Predictor PLL &amp; Display-Hz-Scaled Pacer**: Smoothly nudges host capture phase onto the client VSync beat while wiring live input-intent telemetry and display-Hz-scaled queue-trim thresholds across macOS and Windows.
- **4 End-to-End Scene Policies** (synced live from viewer to host with complete 10-bit SDR auto-mode parity):
  - **Office (`VFR · 60 fps · 4 Mbps · 8-bit SDR`)**: Sharp static text via `StaticRefresh`, low-power office workflow, near-zero idle bandwidth.
  - **Editing 4:4:4 (`VFR · 60 fps · 150 Mbps · Best · YUV 4:4:4 + 10-bit`)**: Zero chroma subsampling color bleed, tightened QP floor, drops frame rate before blurring fine text under weak links.
  - **Cinema (`CFR · 60 fps · 150 Mbps · Balanced · 10-bit SDR/HDR10`)**: Constant-frame-rate cadence with wide VBV cushion (`min_qp=13`) for zero-drop, zero-banding playback.
  - **Gaming (`CFR · 120 fps · 200 Mbps · Balanced · 4:2:0 HW · 10-bit`)**: Tight VBV and low-latency pacing; bitrate yields first under congestion to hold 120 fps, strictly hardware-accelerated.
- **Hardware Encode-Time Closed Loop, Hot `force_idr` &amp; Auto-Recovery**: Tracks host `encode_ms` (EWMA) to prevent GPU queue lag, triggers hot `force_idr` on refresh without tearing down the hardware encoder, and uses per-path exponential backoff cooldowns (`15s → 30s → 60s`) so transient GPU/lockscreen errors automatically recover back to hardware H.265 / H.264 / NVENC `4:4:4` without restarting the host service.
- **Cross-Platform Adaptive Display-Sync Frame Pacing**:
  - VSync-quantized cadence scheduling across **macOS and Windows** adapts cleanly to mismatched refresh rates and VFR streams (e.g., 120Hz/240Hz clients controlling 60Hz/90Hz hosts), eliminating 4-frame sawtooth drops and burst jitter, and dynamically links to macOS **`ScreenCaptureKit` `queueDepth`** (`2` when OFF, `4` for baseline AFP, `8` when Solunar-Phase 2.0 is active).
  - **Windows**: Adaptive VSync/VBlank pacer with burst cushion, direct zero-copy D3D11 presentation (legacy CAS pass removed for lowest latency), synchronous first-frame delivery, and native 3-vendor D3D11 VRAM hardware decoding tuned for 120Hz+.
  - **macOS**: Decoupled VSync GPU waits, `CVPixelBufferPool` reuse, and live pacing telemetry.
- **SolunarCanvas Multi-Display Orchestration &amp; Per-Window Native Direct Scanout**:
  - **Physical-Space Multi-Display Canvas (`solunar-canvas 1.0.1`)**: Arrange physical and virtual remote monitors freely in physical space — including overlapping layouts, Z-order stacking, and clean Fullscreen vs. Windowed decoupling that restores native 1:1 multi-monitor windows (each remote display mapped directly to its own local monitor).
  - **Windows Host &amp; Viewer**: Native 3-vendor D3D11 VRAM zero-copy (**NVENC 12.1 + CUVID NVDEC / AMD AMF v1.5.3 / Intel oneVPL v2.18.0**, `solunar-hwcodec 1.1.0`) up to **480 Hz / 1000 Mbps** with same-GPU zero-copy on wired iGPUs, D3D12 UMA-aware cross-GPU DMA offload, D3DKMT IDD proxy adapter filtering, **per-`HWND` multi-piece DirectComposition** with isolated D3D11 devices &amp; shared `ID3D11Fence` alongside **True HDR10 &amp; DXGI Flip Model bypass** (native 10-bit/FP16 SwapChain with `ALLOW_TEARING`), native **AV1 / H.265 / H.264 / `P010` 10-bit** VRAM decode, and **CUDA–D3D11 Interop 4:4:4 zero-copy**.
  - **macOS Viewer &amp; Host**: Per-`NSWindow` **native `CAMetalLayer` direct-out** with multi-layer `uvRect` cropping &amp; **independent per-screen `CVDisplayLink` pacing** (mixed 120 Hz + 60 Hz monitors never throttle each other), **zero-copy VideoToolbox `'444v'`/`'444f'` `CVPixelBuffer` → Metal** pass-through + Metal 3-plane **`YUV444P`** shader, **macOS 12.3+ `ScreenCaptureKit` 120 Hz ProMotion** paired with **callback-driven async-push zero-copy VideoToolbox (`VT_ZC`)** and micro-pacer (`solunar-hwcodec 1.1.0`, with macOS 15+ native 10-bit `P010` HDR10 capture, automatic `CGDisplayStream` fallback, and live Metal + VideoToolbox hardware capability probing).
- **End-to-End Zero-Copy Color Management, Auto Display P3 &amp; 10-Bit / 8-Bit SDR**:
  - Eliminates cross-display macOS/Windows ICC color shifts (including third-party monitors attached to a Mac) **without breaking GPU zero-copy**. Capture normalizes directly in hardware to canonical **sRGB / Rec.709** or **Display P3 (`kCGColorSpaceDisplayP3`)**.
  - **Fully Automatic Wide-Gamut Negotiation**: Viewer and host automatically detect Display P3 display support and negotiate `wide_gamut_p3` (`OptionMessage` field 46) with zero manual switches — tagging H.264/HEVC/AV1 VUI/NCLC metadata (`BT.709` / `Display P3`) end-to-end for color-accurate Metal &amp; D3D11 rendering.
  - **Cross-Platform 10-Bit / 8-Bit SDR Color Depth Toggle**: Auto-managed per scene preset (`10-bit P010` ON for Editing/Cinema/Gaming, `8-bit NV12` for Office) with a standalone codec-independent override in Settings and the Stream Quality panel (leaving active HDR10 unaffected; 8-bit-only codecs/hardware gracefully remain 8-bit).
- **Virtual Display (`SolunarVDD` &amp; `CGVirtualDisplay`), Adaptive 1:1 Resolution &amp; Bidirectional 10-Bit HDR10**:
  - Built-in Windows **`SolunarVDD 0.6.11.0`** (`IddCx 1.10+`, CTA-861 HDR10 static metadata EDID, hardware cursor plane separation, **90° portrait/landscape rotation &amp; canvas linkage**, 1-click CCD activation, and per-display SDR/HDR10 isolation — bundled in GitHub One-Click Installer &amp; Portable builds; Microsoft Store MSIX falls back to WHQL-signed **Amyuni `usbmmidd_v2`**) and native macOS **`CGVirtualDisplay`** (Display P3 primaries + guarded EDR + **exact `CGDisplayMode` restoration on session end**) with curated **16:10 (4K / 2.5K / MacBook Pro)**, **16:9**, ultrawide, and portrait modes; **Adaptive Remote Resolution** matches remote output 1:1 to your viewer window's physical pixels.
  - **True Bidirectional 10-Bit End-to-End HDR10 (`Win ↔ Mac`)**: Windows HDR hosts convert `RGBA16F` scRGB directly via HLSL into `P010` BT.2020 PQ (HEVC Main10 / AV1 10-bit) and macOS 15+ hosts capture native 10-bit `P010` HDR via `ScreenCaptureKit` + VideoToolbox Main10 — with live mid-session switching, viewer HDR capability / MaxCLL / MaxFALL negotiation, SDR white-level calibration, and native HDR rendering on both **macOS XDR (`CAMetalLayer` `.rgba16Float` EDR)** and **Windows HDR displays (DirectComposition + DXGI Flip Model)**.

### 3. Audio Isolation, Lock-Free Playback, Surround Sound, Gaming Peripherals &amp; Privacy
- **Lock-Free SPSC Playback, 1.0x Unity Gain &amp; Session-Scoped Host Speaker Mute**:
  - Replaced mutex-locked client audio ring buffers with a **lock-free SPSC ring buffer (`ringbuf 0.3`)** to eliminate audio callback contention and declick dips on 96 kHz / 48 kHz outputs, and locked Windows WASAPI client render sessions to **1.0x unity gain**.
  - **Session-Scoped Host Speaker Mute**: Persists your preferred host-mute toggle across sessions (applying automatically on reconnect), cleanly restores the host's pre-session OS mute state on disconnect, and mirrors live host OS mute changes back to the viewer UI.
- **End-to-End 5.1 / 7.1 Opus Multistream Surround, Speaker-Mute Isolation &amp; 5 ms Gaming Opus**:
  - Uses **Windows Process Loopback** (`VIRTUAL_AUDIO_DEVICE_PROCESS_LOOPBACK`) and **macOS 14.2+ CoreAudio Process Tap** to capture system audio *before* endpoint mute.
  - Explicit opt-in **5.1 / 7.1 Surround Audio** over `LANE_AUDIO` (`Opus Multistream` / Vorbis channel mapping) across Windows and macOS hosts &amp; viewers: streams discrete 6ch/8ch audio when the host audio endpoint is configured for surround, gracefully falls back to **192 kbps HD Stereo** (preserving speaker-mute isolation) on stereo-only hosts, applies **ITU-R BS.775-1** stereo downmix on stereo viewers, and scales **5 ms `LowDelay` Gaming Opus** bitrate per channel count.
- **Direct-to-Rust Fullscreen Raw Mouse Input**: Bypasses Flutter input dispatch in fullscreen via native macOS **`NSEvent`** and Windows **`WM_INPUT`** direct-to-Rust for ultra-low-latency camera &amp; aim control.
- **Gamepad Passthrough (with Rumble &amp; Gyro) &amp; Unattended Local Microphone**:
  - **125 Hz XInput / DualSense Gamepad Passthrough** over Priority-0 `LANE_INPUT` — polls Windows XInput (`xinput1_4.dll`) and macOS `GameController.framework` (DualSense, DualShock 4, Xbox, Switch Pro), injects virtual Xbox 360 controllers on Windows hosts via dynamic `ViGEmClient.dll` (ViGEmBus), and relays **haptic rumble &amp; macOS gyro** feedback (`ViGEm` / `CoreHaptics` / `GCMotion`).
  - **One-Click Local Microphone Redirection**: Authenticated control sessions auto-accept reverse microphone streams on unattended hosts.
- **Host Privacy Screen, Virtual Display Coexistence &amp; Custom Wallpaper**: Covers remote physical displays with the built-in Solunar ambient wallpaper (Windows &amp; macOS) or your own **custom privacy wallpaper**, supports adding/removing/switching virtual displays mid-session via **zero-exposure atomic overlay refresh** (zero screen flash and zero false ON/OFF popups), plus optional **Lock on Disconnect**.
- **Unattended Auto-Start**: Built-in Launch-at-Boot service/daemon toggle (`Windows Service` + `macOS LaunchDaemon`).
- **Auto Mode &amp; Cross-OS Input Sync**: One switch (surfaced via unified Solar-accented banners across Security, Network, and Streaming) enables Solunar Pulse, hardware acceleration, adaptive frame pacing, 1:1 HiDPI scaling, TUN bypass, and automatic **Win ↔ macOS `Ctrl ↔ Command` + reverse mouse wheel** linkage—synchronized two-way between the floating Quick Menu and Settings.

### 4. Unified Single-Window Desktop Workspace
- **Top-Tab Multi-Session Workspace**: Remote Desktop, **SolunarUI Dual-Pane File Transfer** (full-speed LAN/Strong Wi-Fi throughput, customizable 3-tier speed selector `Throttled` / `Normal` / `Max Speed` with protocol-aware defaults, full context menu, live Transfer Queue, 6-language i18n), **SolunarUI Multi-Shell Remote Terminal** (multi-shell `+` sub-tabs, reliable MSIX &amp; standard host launch), and Remote Camera live in one window with zero-disconnect tab switching and native fullscreen.
- **Edge-Docked Host Security Drawer (`--cm`)**: Stays completely hidden when idle and wakes automatically on any incoming Desktop, File Transfer, Terminal, or Camera session; docks cleanly along the right screen edge (`348×490`) with an invisible-when-idle proximity **Sunrise Aura**, 5-state alerts (Desktop / File Transfer / Terminal / Chat / Voice Call), and live Lunar/Solar theme sync.
- **Responsive Dark-Glass Floating Toolbar &amp; Live Telemetry HUD**: Compact auto-fitting toolbar with collapsed edge auto-hide, right-pinned Disconnect / Fullscreen / Collapse, Display &amp; Virtual Monitor panel, Stream Quality panel, 2×4 Remote Actions, Keyboard/Mouse, inline Chat + Voice Call, quick media/capture buttons, **zero-overhead per-stage pipeline latency** (`Capture / Encode / Network / Decode / Render` + E2E) + host `TestDelay` congestion/loss/drop telemetry, and a top-right pinned HUD with live **Codec (`H.265` / `H.264` / `AV1` / `VP9`)**, **Chroma (`4:4:4` / `4:2:0`)**, and **HDR (`HDR10` / `SDR`)** badges.
- **Modernized Settings &amp; Runtime Diagnostics**: Pinned core cards, 3-card visual theme previews, collapsible drawers with live enabled counts, unified settings registry (scene-first Streaming &amp; kernel-conditional Network tabs, recording directory picker, keyboard layout type), and runtime **Debug Mode** with IPC hot-reload.
- **True In-Place Auto-Updater &amp; 6 Languages**: View rendered Markdown release notes, download, replace in-place (with automatic `xattr -cr` / UAC elevation when needed), and relaunch directly inside Settings, localized across **English, 简体中文, 繁體中文, 日本語, 한국어, and Español**.

---

<h2 id="codec--hardware-matrix">🎬 Codec &amp; Hardware Matrix</h2>

| Codec | Chroma | Windows Host (Encode) | macOS Host (Encode) | Viewer Decode (macOS &amp; Windows) | Fallback |
| :--- | :---: | :--- | :--- | :--- | :--- |
| **H.265 (HEVC)** *(Default)* | `4:2:0` / `4:4:4` / `10-bit SDR &amp; PQ` | D3D11 VRAM Zero-Copy (`NVENC / AMF / QSV`); **CUDA–D3D11 HW `4:4:4`**; **10-bit / 8-bit SDR** &amp; direct HLSL **`P010` Main10 HDR10**; BT.709 / P3 VUI | VideoToolbox (`hevc_videotoolbox`, `ScreenCaptureKit` 120 Hz `IOSurface`, **10-bit / 8-bit SDR**, macOS 15+ **`P010` HDR10**, Auto **sRGB / P3**) | **macOS**: VideoToolbox → Metal `CAMetalLayer` Direct-Out + EDR / Auto P3 + zero-copy HW `4:4:4`<br/>**Windows**: D3D11VA VRAM → **DirectComposition HDR10 / Flip Model** + CUDA `4:4:4` | HWRAM → SW → VP9 |
| **AV1** | `4:2:0` / `4:4:4` / `10-bit SDR &amp; PQ` | D3D11 VRAM Zero-Copy (`av1_nvenc / av1_amf / av1_qsv`) + **10-bit / 8-bit SDR** &amp; `P010` HDR10 + BT.709 / P3 VUI | Software (`libaom`) | **macOS**: VideoToolbox HW (M3+) / `AomDecoder` (M1/M2)<br/>**Windows**: D3D11VA VRAM (`P010` HDR10 / SDR) → DirectComposition / Flip Model | Multi-threaded `libaom` |
| **H.264 (AVC)** | `4:2:0` / `4:4:4` | D3D11 VRAM Zero-Copy (`NVENC / AMF / QSV`); **CUDA–D3D11 HW `4:4:4`**; BT.709 / P3 VUI | VideoToolbox (`h264_videotoolbox`, `ScreenCaptureKit` 120 Hz `IOSurface`, Auto **sRGB / Display P3**) | **macOS**: VideoToolbox → Metal `CAMetalLayer` Direct-Out + Auto P3 + zero-copy HW `4:4:4`<br/>**Windows**: D3D11VA VRAM + CUDA `4:4:4` | HWRAM → SW → VP9 |
| **VP9** | `4:2:0` / `4:4:4` | Multi-threaded `libvpx` (`StaticRefresh` crisp idle) | Multi-threaded `libvpx` | Software (`libvpx`) | Universal fallback |

---

<h2 id="architecture--modules">🧱 Architecture &amp; Modules</h2>

<div align="center">
  <img src="docs/charts/pipeline-architecture.svg" alt="SolunarDesk End-to-End Streaming Architecture" width="100%" />
</div>

<br />

| Module | Path | Version | ABI / Proto | Role |
| :--- | :--- | :---: | :---: | :--- |
| **SolunarDesk Client** | `Cargo.toml` / `flutter/pubspec.yaml` | `0.7.0` *(base `1.5.4`)* | — | Desktop Host &amp; Viewer (Windows x64 Portable/MSIX/Installer, macOS arm64) |
| **solunar-hwcodec** (`hwcodec`) | `crates/solunar-hwcodec` | `1.1.0` | — | Native 3-vendor Windows D3D11 zero-copy encode/decode (**NVENC 12.1 + CUVID**, **AMD AMF v1.5.3**, **Intel oneVPL v2.18.0**), CUDA–D3D11 `4:4:4`, HLSL `FP16 → P010` HDR10 &amp; auto 10-bit SDR, macOS `ScreenCaptureKit` + async VideoToolbox zero-copy (`VT_ZC`) + live Metal/VideoToolbox hardware probing |
| **solunar-phase** *(End-to-End Frame-to-Eye Phase Engine)* | `crates/solunar-phase` | `2.0.0` | `Phase API v2` | Live end-to-end frame-to-eye convex optimization (`optimizer`, `split`, `learner`, `intent`, `clock`, `cvar`, C-ABI FFI), Smith-Predictor PLL capture alignment, online weak-Wi-Fi/AWDL learner, &amp; vendor-agnostic runtime codec control |
| **scrap** *(Capture &amp; Codec Orchestrator)* | `libs/scrap` | `0.5.3` | — | Cross-platform screen capture (`DXGI` / `ScreenCaptureKit`), unified 3-vendor native capability discovery, hot `force_idr`, learned hardware bitrate ceiling clamping, D3D12 UMA iGPU detection &amp; D3DKMT IDD proxy adapter filtering |
| **solunar-canvas** *(Multi-Display Canvas)* | `flutter/lib/solunar/canvas` | `1.0.1` | — | Cross-platform multi-display topology orchestrator (`SolunarCanvas`), interactive arrangement canvas, primary-monitor pacer designation, per-surface HDR/SDR routing &amp; UV-crop planner |
| **solunar-pulse** *(Default Built-in Kernel)* | `crates/solunar-pulse` | `1.8.0` | `ABI v4 / SLNP v1` | Pure-Rust 3-Lane (`PRIMARY`/`INPUT`/`AUDIO`) + Flight-Control-Inspired 4Hz BBRv3 / `dQ/dt` 3-zone controller + live `PhaseFeedback` telemetry + 1024-bit SACK + `sendmsg_x` + RLNC FEC |
| **solunar-protocol** | `crates/solunar-protocol` | `0.2.4` | `ABI v4 / Proto v1` | Shared wire constants (`OptionMessage` fields 40–49, 59–60 &amp; 64; `TestDelay` fields 50–58 &amp; live host speaker mute feedback; `LANE_INPUT` gamepad rumble/gyro fields 62–63) &amp; C-ABI v4 vtable |
| **solunar-transport** *(Host P2P &amp; Plugin Runtime)* | `crates/solunar-transport` | `0.5.5` | `ABI v4` | Multi-egress NAT traversal, Proxy TUN bypass (including `172.18/19` subnets &amp; delayed TCP `PunchHoleSent` fallback), Ethernet-first LAN, 443-first probing, C-ABI v4 plugin loader &amp; `solunar-net-cli` |
| **hbb_common** | `libs/hbb_common` | `0.1.1` | — | Shared configuration store, protobuf schema, logging, and common runtime utilities |
| **SolunarVDD** *(Windows Virtual Display Driver)* | `drivers/solunar_vdd` | `0.6.11.0` | `IddCx 1.10+` | Built-in Windows virtual display driver (forked from `SudoVDA`) with CTA-861 HDR10 static metadata EDID, hardware cursor plane separation, portrait/ultrawide modes, &amp; 1-click CCD activation |
| **solunar-net-plugin** *(Optional KCP Kernel)* | `crates/solunar-net-plugin` | `0.6.1` | `ABI v4` | Hot-swappable Hybrid KCP + dual-lane adaptive plugin (`libsolunar_net`) |
| **solunar-net-rustdesk** *(Optional Compat Kernel)* | `crates/solunar-net-rustdesk` | `0.5.1` | `ABI v4` | Hot-swappable upstream RustDesk-compatible KCP plugin (`libsolunar_net_rustdesk`) |
| **solunar-signal / solunar-relay** | `server/rustdesk-server` / `deploy/` | `0.3.0` *(base `1.1.17`)* | `Proto v1` | Standalone decoupled Linux P2P Signal &amp; Relay servers + one-click installer |

---

<h2 id="benchmarks">📊 Transport Benchmarks (`2560×1600 @ 120Hz`)</h2>

All C-ABI v4 kernels (**RustDesk Native KCP**, **Hybrid KCP**, and **Solunar Pulse v1.5.0**) plus **Direct TCP** (RustDesk Native's default LAN transport) were benchmarked under `2560×1600 @ 120Hz` video + concurrent `100Hz` input probes across 5 controlled impairment profiles, **Gigabit Wired LAN (`200M / 500M`)**, and **real-hardware 5GHz Dual-Wi-Fi**. See [docs/TRANSPORT_BENCHMARK.md](docs/TRANSPORT_BENCHMARK.md) for full methodology, NIC-level WMM QoS data, and reproduction commands.

<div align="center">
  <img src="docs/charts/benchmark-latency.svg" alt="Input Control Latency p95 Comparison" width="100%" />
</div>

<br />

<div align="center">
  <img src="docs/charts/benchmark-overhead.svg" alt="Wire Retransmit and FEC Overhead Comparison" width="100%" />
</div>

<br />

<div align="center">
  <img src="docs/charts/benchmark-real-world.svg" alt="Solunar Pulse v1.5.0 SLNP vs Direct TCP on Dual-Wi-Fi and Gigabit LAN" width="100%" />
</div>

<br />

<div align="center">
  <img src="docs/charts/benchmark-qos-lanes.svg" alt="Solunar Pulse v1.5.0 3-Lane WMM AC_VO QoS and UDP Batch TX" width="100%" />
</div>

### Wired Gigabit LAN & Real-Hardware Dual-Wi-Fi Summary (`120Hz`)

| Environment & Workload | Transport | Delivered FPS | Sustained Throughput | Frame Gap (`p50 / p95`) | Max Stall | Retx / Stalls |
| :--- | :--- | :---: | :---: | :---: | :---: | :---: |
| **Wired Gigabit LAN · `500M`** | Direct TCP *(RustDesk LAN)* | `120.2 fps` | `499.2 Mbps` | `8.30 / 10.34 ms` | `20.9 ms` | `0` stalls |
| **Wired Gigabit LAN · `500M`** | **Solunar Pulse (`SLNP`)** | **`120.3 fps`** | **`499.6 Mbps`** | **`8.32 / 8.55 ms`** | **`11.0 ms` (-48%)** | **`0.00%` / `0` stalls** |
| **Dual-Wi-Fi (Busy RF) · `20M`** | Direct TCP *(RustDesk LAN)* | `69.5 fps` | `11.7 Mbps` | `3.18 / 58.86 ms` | `149.0 ms` | `94` stalls |
| **Dual-Wi-Fi (Busy RF) · `20M`** | **Solunar Pulse (`SLNP`)** | **`91.2 fps` (+31%)** | **`15.4 Mbps`** | **`8.01 / 35.21 ms`** | **`76.7 ms` (-48%)** | **`0.06%` / `43` stalls** |
| **Dual-Wi-Fi (Busy RF) · `60M`** | Direct TCP *(RustDesk LAN)* | `29.2 fps` | `14.7 Mbps` | `25.54 / 89.65 ms` | `280.3 ms` | `92` stalls |
| **Dual-Wi-Fi (Busy RF) · `60M`** | **Solunar Pulse (`SLNP`)** | **`42.2 fps` (+45%)** | **`21.3 Mbps`** | **`22.23 / 45.12 ms`** | **`90.6 ms` (-68%)** | **`0.00%` / `66` stalls** |
| **Dual-Wi-Fi (Clean RF) · `200M` Auto** | **Solunar Pulse (`SLNP`)** | **`120.4 fps`** | **`39.3–41.3 Mbps`** | **`7.04 / 16.95 ms`** | **`52.7 ms`** | **`0.02%` / `0%` FEC** |

---

<h2 id="roadmap">🗺️ Roadmap</h2>

| Milestone | Scope | Status |
| :--- | :--- | :---: |
| **v0.1 – v0.2** | • Full brand &amp; runtime decoupling from RustDesk (independent config, logs, IPC pipes, installer, coexist-safe)<br/>• Modern Flutter 3.44.9 desktop shell (**Lunar Dark / Solar Light / System**, 6 languages)<br/>• Decoupled standalone Linux **`solunar-signal`** &amp; **`solunar-relay`** servers + one-click deployment script | 🟢 Done |
| **v0.3** | • Modular C-ABI network kernel architecture with runtime plugin hot-loading<br/>• Delay-gradient congestion control &amp; token-bucket pacing<br/>• Dual-lane input separation and independent signaling port probing | 🟢 Done |
| **v0.4** | • Windows cross-vendor **D3D11 VRAM zero-copy** (NVENC / AMF / QSV) with per-display isolation<br/>• Hardware **AV1** encode (`solunar-hwcodec`) &amp; macOS VideoToolbox AV1 decode (`M3+`) with automatic fallback<br/>• Redesigned floating Display, Stream Quality, and Live Telemetry HUD panels | 🟢 Done |
| **v0.5** | • Built-in pure-Rust **`Solunar Pulse v1.4.1` (`SLNP`)**: BBRv3 ProbeBW, `3×BDP` Safe Cruise, GF(256) RLNC 0-RTT FEC, &amp; Priority-0 `AES-256-GCM` Input<br/>• Mihomo-style **C-ABI v4 hot-swap kernels** (`solunar-pulse`, `rustdesk-native`, external plugins)<br/>• Unlocked **30–480 Hz** (VFR / CFR) &amp; **500 Mbps** ceiling + `2560×1600 @ 120 Hz` transport benchmark suite<br/>• Extreme NAT traversal: Birthday-Paradox 32-socket UDP + 64-port spray, parallel dual-leg TCP punch, `MSG_PEEK` anti-fake-SYN-ACK, 443-first auto port probing, &amp; Direct IP | 🟢 Done |
| **v0.6.0** | • **Single-window unified top-tab workspace**: Remote Desktop, Dual-Pane File Transfer (+ live queue), Multi-Shell Remote Terminal, &amp; Camera<br/>• **macOS Zero-Copy Pipeline**: VideoToolbox → Metal `CVPixelBuffer` `FlutterTexture` decode (+ EDR), event-driven `IOSurface` 120 Hz capture, &amp; native `CGVirtualDisplay` (16:10 4K / 2.5K / MBP)<br/>• **Visuals &amp; Color**: NVENC hardware **YUV 4:4:4** negotiation (+ Win→Win fallback), **HDR10 Filmic Roll-Off**, Adaptive 1:1 Remote Resolution, &amp; `FilterQuality.high` HiDPI snapping<br/>• **End-to-End Scene QoS &amp; Dual-Wi-Fi**: 4 synced Scene Policies (`Office Eco / Balanced / Editing / Gaming`), 500 ms Pulse closed-loop, hardware `encode_ms` overload protection, RFC 8985 TLP RTO &amp; BBR link-saturation clamp<br/>• **Audio, Privacy &amp; UX**: Windows Process Loopback &amp; macOS 14.2+ CoreAudio Process Tap audio isolation, Privacy Screen + custom wallpaper, Lock on Disconnect, Proxy TUN Bypass toggle (default ON), Unattended Launch-at-Boot, automatic Win ↔ macOS `Ctrl ↔ Command` keymaps, &amp; one-click in-app updater (auto `xattr -cr` on macOS) | 🟢 Done |
| **v0.6.1** | • **Network Overhaul (`Solunar Pulse v1.5.0`)**: Real-time `LinkClass` (`Wired` / `WiFi` / `Wan`) BBRv3 with `1024-bit` extended SACK (`499.6 Mbps @ 120.3 fps` Wired LAN) &amp; `1s` Wi-Fi `bw_window` fast-forget<br/>• **3-Lane Physical NIC QoS**: Independent encrypted Priority-1 **`LANE_AUDIO`** + per-packet **`WMM AC_VO` / DSCP EF (`0xB8`)** + UDP Batch TX (`sendmsg_x` / `sendmmsg`)<br/>• **One-Shot Relay → Direct Upgrade** (60 s verified stability), Clash/Mihomo TUN Fake-IP &amp; proxied ID-server fixes, 15 s interface cache, &amp; live recording timer | 🟢 Done |
| **v0.6.2** | • **Native Rendering &amp; GPU Sharpening**: macOS fullscreen **`CAMetalLayer` Direct-Out** (auto-fullscreen on connect) + **1-pass FidelityFX CAS** on macOS (Metal fullscreen &amp; windowed) &amp; Windows (D3D11 HLSL) with Settings toggle; pixel-accurate windowed cursor alignment fix<br/>• **Zero-Copy 4:4:4 &amp; True 10-Bit HDR10**: Windows **CUDA–D3D11 Interop 4:4:4** zero-copy (`nvcuda.dll` + PTX 6.0), end-to-end **10-bit PQ HDR10** (Windows `RGBA16F → P010` Main10/AV1 + macOS Metal `.rgba16Float` EDR), &amp; macOS 12.3+ **`ScreenCaptureKit` 120 Hz** + Metal `YUV444P`<br/>• **Gaming Peripherals, Audio &amp; Core Packaging**: **5 ms Gaming Opus**, 125 Hz **XInput / DualSense Gamepad Passthrough** (`LANE_INPUT` → ViGEmBus), unattended **Local Microphone Redirection**, `solunardesk` / `libsolunardesk` native rename, &amp; **true in-place auto-updater + auto-relaunch** | 🟢 Done |
| **v0.6.3** | • **Windows 4:4:4 &amp; TUN Fixes**: Fixed Windows **CUDA–D3D11 Interop `4:4:4`** and **HWRAM `4:4:4`** encode/decode paths, plus **Windows Proxy TUN** P2P connectivity &amp; rendezvous port probing | 🟢 Done |
| **v0.6.4** | • **Windows MSIX &amp; Store Packaging**: Added Windows **MSIX** build workflow, official Microsoft Store identity, `StartupTask` auto-start, uninstall service cleanup, &amp; MSIX runtime adaptation<br/>• **Updater, macOS Tray &amp; Codec Fixes**: Fixed in-place auto-updater on macOS (DMG/App Translocation) &amp; Windows Portable (UAC service stop + `robocopy`), fixed blank macOS menu bar icon, added seamless FFmpeg software fallback for NVENC **HEVC/H.264 `4:4:4`** on Apple Silicon, &amp; restored Apple Silicon **VideoToolbox H.265/H.264** hardware encoding | 🟢 Done |
| **v0.6.5** | • **Official Microsoft Store Release**: Published on the [**Microsoft Store**](https://apps.microsoft.com/detail/9pd71brt505f?ocid=webpdpshare) with MSIX packaging in CI &amp; fixed multi-process Windows IPC net-kernel profile hot-swapping across Store and Portable builds<br/>• **`Solunar Pulse v1.6.0` &amp; Dual-Wi-Fi Tuning**: Automatic `LinkClass` (`Wired` / `Strong Wi-Fi` / `Wi-Fi`) with isolated pure-probe RTT + hysteresis/cooldown, strong-Wi-Fi 15 Mbps deadlock fix (2.0× headroom, 16-pkt/5 ms ACK), idle Wi-Fi AWDL cliff shielding, &amp; P2P UDP/TCP handshake protection<br/>• **macOS Zero-Copy `4:4:4` &amp; Video QoS**: Zero-copy VideoToolbox `'444v'`/`'444f'` `CVPixelBuffer` → Metal pass-through, NVENC low-latency VBV + dynamic FPS, Gaming preset **150 Mbps** default cap, &amp; Office **30 fps**<br/>• **Telemetry &amp; Pinned HUD**: Zero-overhead per-stage pipeline latency (`Capture / Encode / Network / Decode / Render` + E2E), pinned HUD **Codec / `4:4:4` / `HDR10`** badges, collapsed toolbar edge auto-hide, &amp; popover offset fixes | 🟢 Done |
| **v0.6.6** | • **Host Telemetry &amp; MSIX IPC Stability**: Streamed real-time host HDR10, congestion, packet-loss, and frame-drop telemetry via `TestDelay`, and fixed Windows MSIX `--cm` IPC timeout | 🟢 Done |
| **v0.6.7** | • **End-to-End Zero-Copy Color Management &amp; Auto Display P3**: Eliminated cross-display macOS/Windows ICC color shift in hardware without breaking zero-copy; added automatic Display P3 negotiation (`OptionMessage` field 46) and explicit H.264/HEVC/AV1 VUI/NCLC color tagging across macOS &amp; Windows<br/>• **Edge-Docked Host Security Drawer (`--cm`) &amp; Service Tray**: Redesigned host connection manager as a right-edge docked Solunar drawer (`348×490`) with invisible-when-idle proximity **Sunrise Aura**, 5-state alerts (Desktop / File Transfer / Terminal / Chat / Call), live Lunar/Solar theme sync, and enriched service tray with **Start on boot** toggle<br/>• **Full-Speed SolunarUI File Transfer &amp; Remote Terminal**: Removed the ~20 MB/s LAN/Strong Wi-Fi file transfer bottleneck, added a customizable 3-tier speed selector (`Throttled` / `Normal` / `Max Speed`, `solunar-protocol 0.2.1` / `solunar-transport 0.5.1`) with protocol-aware defaults, dual-pane SolunarUI redesign with 6-language i18n, and MSIX/standard Remote Terminal overhaul<br/>• **Privacy Screen + Virtual Display Coexistence &amp; macOS Polish**: Zero-exposure atomic overlay refresh when adding/removing/switching virtual displays in Privacy Mode (Windows &amp; macOS, zero false ON/OFF popups), default Solunar ambient wallpaper on macOS, startup auto-privacy fix, macOS physical-pixel display selector, and Apple Silicon VP9 `4:4:4` multithreading/color optimization<br/>• **P2P, Updater &amp; UI Polish**: Multi-egress NAT port-preserving UDP punch, periodic LAN discovery for WoL, rendered Markdown release notes in the in-app update dialog, standardized transport labels with anti-flapping guard, and Solar Light-theme hover/tab dark-flash fix | 🟢 Done |
| **v0.6.8** | • **`Solunar Pulse v1.7.7` (`v1.6.0` → `v1.7.7`) — *Flight-Control-Inspired 4Hz Congestion Engine***: Upgraded to BBRv3 + `dQ/dt` delay-gradient **3-zone continuous pacing** (`S-Curve Ramp`, `Cruise Deadband`, `Feedforward Pre-Damping & Proportional Brake`) driven by isolated `PING/PONG` physical-link probes, with AWDL/delayed-ACK immunity and LAN/IPv6 TCP/UDP punch race fix<br/>• **1000 Mbps Unlock &amp; Jitter-Free Rate Control**: Raised VRAM hardware encoder and stream quality panel ceiling to **1000 Mbps** (800+ Mbps real-world Gaming LAN, steady ~20 Mbps weak Wi-Fi) and throttled hardware encoder reconfigurations (`≥5%` / `≥500 ms`) to eliminate 4Hz frame-pacing jitter<br/>• **Hardware Codec Auto-Recovery**: Replaced permanent in-memory `HwCodecConfig` clearing with per-path backoff cooldowns (`15s → 30s → 60s`) that automatically restore H.265 / H.264 / NVENC `4:4:4` after transient GPU or lockscreen errors without restarting the Windows service<br/>• **Stability, Windows CM &amp; Packaging**: Fixed `plugin` profile `OnceLock` self-deadlock, Windows CM lockscreen sunrise-aura/layout recovery, `lock-after-session-end` peer sync, and unified `0.6.8` Windows/macOS CI artifacts &amp; uninstall registry version | 🟢 Done |
| **v0.6.9** | • **End-to-End Video Pipeline Overhaul (Capture → Encode → Transport → Decode → Render)**: Rebuilt cross-platform **Adaptive Display-Sync Frame Pacing** with VSync-quantized cadence scheduling for mismatched refresh rates &amp; VFR streams (eliminating 4-frame sawtooth drops); enabled **Windows D3D11 VRAM decode**, 4-slot CAS render ring, synchronous first-frame delivery, opaque CAS alpha, `D3D11_BIND_RENDER_TARGET` copy-ring binding, &amp; full D3D11 pipeline state preservation across CAS/`Nv12ToBgra`; decoupled macOS VSync GPU waits with `CVPixelBufferPool` reuse &amp; pacing telemetry (`solunar-hwcodec 0.9.3`, `solunar-transport 0.5.2`)<br/>• **Cross-OS Auto Mode &amp; Input Sync**: Automatically enables **Win ↔ macOS `Ctrl ↔ Command` + reverse mouse wheel** in Auto Mode, synchronizes Quick Menu overrides two-way with Settings toggles, and unifies Solar-accented **Auto Mode banners** across Security, Network, &amp; Streaming tabs<br/>• **Settings UI Modernization &amp; 6-Language Localization**: Refactored Settings into pinned core cards, 3-card visual theme previews, &amp; collapsible drawers with live enabled counts; introduced unified settings registry, scene-first Streaming &amp; kernel-conditional Network tabs, remote config block, recording dir picker, keyboard layout type, 6-language homepage switcher, &amp; `480 Hz · 1000 Mbps` highlights<br/>• **Diagnostics &amp; macOS Stability**: Wired runtime **Debug Mode** toggle with IPC hot-reload &amp; Windows core DLL log path resolution, downgraded noisy info logs, serialized macOS pasteboard access, &amp; fixed macOS CM vertical centering &amp; aura rendering | 🟢 Done |
| **v0.6.10** | • **Windows Viewer True HDR10 Direct-Out &amp; DXGI Flip Model Bypass**: Bypassed Flutter Windows' 8-bit ANGLE compositor via native **DirectComposition + 10-bit/FP16 `DXGI` SwapChain** (`R10G10B10A2_UNORM` + `G2084_NONE_P2020` / `R16G16B16A16_FLOAT` scRGB, `ALLOW_TEARING`) rendering D3D11VA `P010` directly with CAS sharpening &amp; `SolunarWinFramePacer`<br/>• **Built-In `SolunarVDD` (`v0.6.10.1`) &amp; Bidirectional 10-Bit HDR10 (`Win ↔ Mac`)**: Shipped **`SolunarVDD 0.6.10.1`** (`IddCx 1.10+`, CTA-861 HDR10 static metadata EDID, hardware cursor plane separation, 16:10/16:9 modes, 1-click CCD activation, and automatic Driver Store purge/upgrade) in GitHub One-Click Installer (`-install.exe`) &amp; Portable builds while keeping Microsoft Store MSIX isolated on WHQL-signed Amyuni (`usbmmidd_v2`); added per-display SDR/HDR10 isolation, direct HLSL `FP16 → P010` HDR10 conversion, macOS 15+ `ScreenCaptureKit` native `P010` HDR capture + VideoToolbox `HEVC Main10`, macOS `CGVirtualDisplay` Display P3 + guarded EDR, SDR white-level calibration, and viewer HDR capability / MaxCLL / MaxFALL negotiation (`solunar-protocol 0.2.2`, `solunar-transport 0.5.3`, `solunar-hwcodec 0.9.4`)<br/>• **Cross-Platform Automatic 10-Bit SDR (`P010` BT.709) with 8-Bit Fallback**: Automatically encodes 10-bit SDR on both macOS (`hevc_videotoolbox`) and Windows (`NVENC/AMF/QSV` 4:2:0 H.265/AV1) to eliminate frosted-glass gradient banding while falling back seamlessly to 8-bit `NV12` on unsupported hardware<br/>• **Adaptive Frame Pacing ↔ macOS Capture Queue Linkage &amp; Polish**: Linked viewer Adaptive Frame Pacing live to macOS `ScreenCaptureKit` `queueDepth` (`2` OFF / `4` ON via live `updateConfiguration:`), added 800 Mbps adaptive per-GPU bitrate step-down and Win pacer burst cushion, and fixed macOS Live Text click-swallow, drag responsiveness, and reconnect adaptive resolution | 🟢 Done |
| **v0.6.11** | • **SolunarCanvas (`solunar-canvas 1.0.0`) Multi-Display Orchestration &amp; Per-Window Native Direct Scanout**: Physical-space arrangement canvas supporting freeform multi-display positioning, overlapping/Z-order, and clean Fullscreen vs. Windowed decoupling restoring native 1:1 multi-monitor windows; macOS per-`NSWindow` `CAMetalLayer` with multi-layer `uvRect` cropping &amp; independent per-screen `CVDisplayLink` pacing (120 Hz + 60 Hz never throttle each other); Windows per-`HWND` multi-piece DirectComposition with isolated D3D11 devices &amp; shared `ID3D11Fence`<br/>• **True Zero-Copy macOS Async VideoToolbox (`solunar-hwcodec 0.9.6`) &amp; Virtual Display Upgrades**: Callback-driven async-push zero-copy macOS VideoToolbox (`VT_ZC`) with micro-pacer, opt-in 8-bit SDR fallback, **`SolunarVDD 0.6.11.0`** 90° portrait/landscape rotation &amp; canvas linkage, and macOS `CGVirtualDisplay` ultrawide/portrait modes + exact `CGDisplayMode` restoration on session end<br/>• **End-to-End 5.1 / 7.1 Opus Multistream Surround Audio (Win &amp; Mac)**: Lightweight cross-platform surround pipeline over `LANE_AUDIO` (`solunar-protocol 0.2.3`) with explicit opt-in 5.1 / 7.1 modes, discrete 6ch/8ch capture &amp; playback on surround endpoints, graceful 2ch 192 kbps HD Stereo fallback preserving speaker-mute isolation, ITU-R BS.775-1 stereo downmix, &amp; channel-aware 5 ms Gaming Opus<br/>• **Direct-to-Rust Fullscreen Raw Input, Gamepad Rumble/Gyro &amp; Localization**: Native fullscreen raw mouse input (`NSEvent` / `WM_INPUT`), gamepad haptic rumble &amp; macOS gyro feedback (`ViGEm` / `CoreHaptics` / `GCMotion`), and complete 6-language Streaming UI localization | 🟢 Done |
| **v0.6.12** | • **Native 3-Vendor D3D11 Zero-Copy Video Pipeline (`solunar-hwcodec 1.0.0`, `scrap 0.5.2`)**: Replaced FFmpeg VRAM wrappers across all three Windows GPU vendors with native D3D11 zero-copy encode &amp; decode — **NVIDIA NVENC 12.1 + CUVID NVDEC**, **AMD AMF SDK v1.5.3**, and **Intel oneVPL v2.18.0** (replacing legacy MediaSDK, with 4-step runtime reset ladder), unified 3-vendor native capability discovery, hardware **AV1 VRAM decode**, and zero redundant VRAM copies<br/>• **Solunar Phase (`solunar-phase 1.0.0`)**: Established the end-to-end frame-to-eye phase module pairing baseline Adaptive Frame Pacer (AFP) with vendor-agnostic runtime encoder/decoder control (`bitrate`, `framerate`, `vbv_window_ms`, `max_frame_bytes`, `min_qp`/`max_qp`, `force_idr`) and per-frame hardware telemetry (`encode_us`, `decode_us`, `QP`, `SATD`)<br/>• **Explicit 10-Bit / 8-Bit SDR Toggle, Hybrid-GPU Cleanliness &amp; Live Hardware Profile (`solunar-canvas 1.0.1`)**: Replaced heuristic 8-bit auto-fallback with a standalone, codec-independent **10-bit / 8-bit SDR color depth toggle** (default 10-bit ON) across both Windows and macOS; added D3D12 UMA iGPU detection (keeping same-GPU zero-copy for wired iGPUs), Windows D3DKMT `IndirectDisplayDevice` (IDD) proxy adapter filtering while preserving identical physical GPUs, `SolunarVDD` binding to the highest-ranked DXGI hardware GPU, CCD headless self-healing, removal of legacy CAS pass overhead, restored Adaptive Frame Pacer (AFP) UI &amp; telemetry switches, 100% live macOS Metal + VideoToolbox capability probing, full 6-language UI i18n coverage, unified `SolunarDesk` branding, and single-source-of-truth version management (`versions.toml` + `scripts/sync_versions.py`) | 🟢 Done |
| **v0.7.0** | • **Solunar-Phase 2.0 (`solunar-phase 2.0.0`, `solunar-hwcodec 1.1.0`, `solunar-pulse 1.8.0`, `scrap 0.5.3`)**: Shipped full end-to-end frame-to-eye convex optimization (`optimizer`, `split`, `learner`, `intent`, `clock`, `cvar`, C-ABI FFI) with single bitrate authority hard-clamped to SLNP congestion, Smith-Predictor PLL capture phase alignment, display-Hz-scaled pacer queue trim &amp; input-intent telemetry, session-scoped online weak-Wi-Fi trust-region learner &amp; 200 ms+ AWDL off-channel impulse decoupling, hot `force_idr` without encoder teardown, cross-platform `Solunar-Phase` switch, 4 reordered scene presets (`Office`, `Editing 4:4:4`, `Cinema CFR`, `Gaming 120 fps` with tightened Editing QP, `min_qp=13` Cinema, &amp; 6-language i18n), and complete 10-bit SDR auto-mode parity<br/>• **Default Hybrid Post-Quantum E2E Encryption (NIST FIPS 203, `solunar-pulse 1.8.0`)**: Enabled `X25519 + ML-KEM-768` hybrid key exchange (`fips203`, pure Rust, zero C deps) by default during SLNP v2.0 `PKT_HELLO` / `PKT_HELLO_ACK` handshakes, deriving per-direction stateless explicit-nonce `AES-256-GCM` keys via `HKDF-SHA256` across primary, input, and audio lanes with automatic backward-compatible fallback for legacy peers and zero Signal/Relay server changes<br/>• **Lock-Free SPSC Audio, Unity Gain &amp; Session-Scoped Host Mute (`solunar-protocol 0.2.4`)**: Replaced mutex-locked client audio ring buffer with lock-free SPSC (`ringbuf 0.3`) eliminating 96 kHz / 48 kHz callback contention; locked Windows WASAPI render sessions to 1.0x unity gain; made host speaker mute a persistent session-scoped preference that applies on connect, restores pre-session host OS mute on disconnect, and mirrors live host OS mute changes back to the viewer UI<br/>• **Cross-Platform Proxy TUN Reconnect Hardening (`solunar-transport 0.5.5`)**: Fixed Windows and macOS reconnect failures under active proxy TUN modes by always scheduling delayed TCP `PunchHoleSent` fallback and recognizing `172.18.0.0/16` &amp; `172.19.0.0/16` TUN subnets | 🟢 Done |
| **v0.7.x** *(Next)* | • **Modernized Dual-Engine Terminal &amp; File Transfer (Solunar + Native SSH / SFTP)**: Decoupled tabbed launcher from the home screen supporting both **Solunar ID (SLNP P2P + PQC)** and **standard SSH / SFTP** (zero host install for headless Linux/macOS/BSD servers) — featuring a rebuilt modern terminal (TrueColor / `xterm-256color`, multi-tab &amp; split panes, integrated SFTP drawer), `~/.ssh/config` &amp; key import, port forwarding, and **completely free Jump Host (`ProxyJump`)** support with no paywalls<br/>• **Modern Linux Support (Headless &amp; Desktop)**: Zero-install headless CLI server management via native SSH/SFTP, plus PipeWire / Wayland / DMA-BUF native desktop &amp; headless virtual-display streaming<br/>• **Signed / Notarized macOS Release &amp; Mac App Store**: Official Apple Developer signing &amp; notarization (no more `xattr -cr`) + Mac App Store distribution<br/>• **Microsoft Partner Center Attestation Signing for `SolunarVDD`**: Unify Microsoft Store (MSIX) builds onto `SolunarVDD` once WHQL/Attestation signed<br/>• **Optional Virtual Multi-Channel Audio Driver** *(deferred)*: Dedicated virtual 5.1 / 7.1 audio endpoint for hosts without a native surround output device | 🔵 Planned |
| **v0.8+** | • Open network kernel plugin platform (C-ABI v4 SDK)<br/>• Public transport benchmark sandbox | ⚪ Future |

---

<h2 id="license">📄 License &amp; Privacy</h2>

SolunarDesk is licensed under the **GNU Affero General Public License v3.0 (AGPL-3.0)**, inherited from upstream RustDesk. See [`PRIVACY.md`](PRIVACY.md) for the Privacy Policy.

<div align="center">
  <sub>🌙 Built from RustDesk 1.5.4 — engineered for modern desktops.</sub>
</div>
