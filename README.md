<div align="center">

<img src="res/128x128@2x.png" width="92" height="92" alt="SolunarDesk" />

<h1>SolunarDesk</h1>

<p>
  <strong>Ultra-low-latency remote desktop built for modern 64-bit operating systems.</strong>
</p>

<p>
  <a href="https://github.com/ChuaKhunngan/SolunarDesk/releases">
    <img src="https://img.shields.io/badge/release-v1.0.0-6B7CFF?style=flat-square" alt="Release v1.0.0" />
  </a>&nbsp;
  <a href="crates/solunar-pulse/README.md">
    <img src="https://img.shields.io/badge/transport-Solunar%20Pulse%20v2.0.0%20(SLNP)-10B981?style=flat-square" alt="Solunar Pulse v2.0.0 SLNP" />
  </a>&nbsp;
  <img src="https://img.shields.io/badge/base-RustDesk%201.5.4-4B5563?style=flat-square" alt="Based on RustDesk 1.5.4" />&nbsp;
  <img src="https://img.shields.io/badge/UI-Flutter%203.44.9-02569B?style=flat-square" alt="Flutter 3.44.9" />&nbsp;
  <img src="https://img.shields.io/badge/platforms-Windows%20x64%20%7C%20macOS%20arm64%20%7C%20Linux%20Server-10B981?style=flat-square" alt="Platforms" />&nbsp;
  <img src="https://img.shields.io/badge/license-AGPL--3.0-F59E0B?style=flat-square" alt="License AGPL-3.0" />
</p>

<p>
  <a href="https://apps.microsoft.com/detail/9pd71brt505f?ocid=webpdpshare"><strong>Microsoft Store</strong></a> &nbsp;·&nbsp;
  <a href="#installation">Install</a> &nbsp;·&nbsp;
  <a href="#showcase">Showcase</a> &nbsp;·&nbsp;
  <a href="#color-management">Color &amp; P3</a> &nbsp;·&nbsp;
  <a href="#core-engines">Core Engines</a> &nbsp;·&nbsp;
  <a href="#benchmarks">Benchmarks</a> &nbsp;·&nbsp;
  <a href="#roadmap">Roadmap</a>
</p>

</div>

**SolunarDesk** is an open-source remote desktop stack forked from **RustDesk 1.5.4** and rebuilt for modern 64-bit hardware (**Windows 10/11 x64** &amp; **macOS Apple Silicon**). It pairs **aggressive P2P NAT traversal** with a **Moonlight-class GPU zero-copy pipeline**, **default NIST FIPS 203 post-quantum E2E encryption**, **end-to-end convex frame-to-eye control**, **physical-space multi-display orchestration**, and **automatic Display P3 / 10-bit HDR10 color accuracy**.

<div align="center">
  <img src="docs/screenshots/01-hero-workspace.png" alt="SolunarDesk — Lunar Dark & Solar Light Workspace" width="100%" />
</div>

<br />

| ⚡ Live Pipeline Throughput | 🔐 Default E2E Encryption | 🧠 Perceptual Frame Control | 🖼️ Multi-Display &amp; Virtual Screens |
| :---: | :---: | :---: | :---: |
| **`475.7 fps` · `2.13 GPix/s`**<br/><sub>Dual-Wi-Fi `SLNP v2.0 PQC` · up to `480 Hz / 1 Gbps`</sub><br/>[`solunar-hwcodec →`](crates/solunar-hwcodec/README.md) | **`X25519 + ML-KEM-768`**<br/><sub>NIST FIPS 203 single-MTU 1-RTT · stateless `AES-256-GCM`</sub><br/>[`solunar-pulse →`](crates/solunar-pulse/README.md) | **`Up to 7.2× Lower p95`**<br/><sub>Split 4 Hz convex solver · `< 0.014%` CPU @ 480 Hz</sub><br/>[`solunar-phase →`](crates/solunar-phase/README.md) | **`Arbitrary Hz + HDR10`**<br/><sub>Per-window direct scanout · `SolunarVDD` &amp; `CGVirtualDisplay`</sub><br/>[`SolunarCanvas`](flutter/lib/solunar/canvas/README.md) · [`SolunarVDD →`](drivers/solunar_vdd/README.md) |

---

<h2 id="installation">📦 Installation &amp; Quick Start</h2>

> [!CAUTION]
> # ⚠️ v1.0.0 IS NOT COMPATIBLE WITH v0.7.0 AND EARLIER VERSIONS
>
> **SolunarDesk `v1.0.0`** introduces **Protocol v2** (zero-knowledge PQC Signal v2, decoupled BYOR Relay v2, and RFC 5389 STUN) and removes legacy `rustdesk-server` (`hbbs`/`hbbr`). **All clients and any self-hosted servers must upgrade to `v1.0.0` / `solunar-server v2` together** — `v1.0.0` cannot connect to `v0.7.0` or older peers.

- **Windows (10 / 11, x64)**: Download the **One-Click Installer (`*-install.exe`, Recommended)** or **Portable (`.zip`)** from [**GitHub Releases**](https://github.com/ChuaKhunngan/SolunarDesk/releases) *(includes background service &amp; full HDR10 `SolunarVDD`)*, or install from the [**Microsoft Store**](https://apps.microsoft.com/detail/9pd71brt505f?ocid=webpdpshare) *(automatic updates &amp; Smart App Control; standard SDR virtual display)*.
- **macOS (Apple Silicon)**: Download the notarized `.dmg` from [**GitHub Releases**](https://github.com/ChuaKhunngan/SolunarDesk/releases), drag **`SolunarDesk.app`** into `/Applications`, and grant **Screen Recording** and **Accessibility** permissions on first launch.
- **Ready Out of the Box**: Built-in **Signal v2** and **Smart Auto Mode** are enabled by default — just enter your partner's Device ID and password to connect.

<details>
<summary><strong>Advanced: Proxy TUN / VPN &amp; Self-Hosting (Optional)</strong></summary>

- **Clash / Mihomo / Surge TUN vs. Tailscale / WireGuard**: Full-stack **Proxy TUN Bypass** is enabled by default — Signal v2 (with native TLS 1.3 ECH), STUN, Direct P2P, and Solunar Relay v2 all bind directly to the physical NIC with automatic OS/TUN fallback (zero manual proxy rules required). If you want all traffic routed through **Tailscale / WireGuard** or your system proxy TUN, disable **Settings → Network → Bypass Proxy TUN**.
- **Self-Hosting (Linux)**: Deploy your own static **`solunar-server v2`** (Signal v2, optional BYOR Relay v2, optional STUN) with the interactive POSIX `sh` installer in [`deploy/README.md`](deploy/README.md).

</details>

> [!NOTE]
> Legacy 32-bit Windows and Intel x86 macOS are intentionally unsupported so the entire pipeline can target modern GPU zero-copy and high-refresh APIs. Built-in **SSH / SFTP** for headless servers is included in **v1.0.0**; Linux desktop streaming (PipeWire / Wayland / DMA-BUF) is planned for **v1.x**.

---

<h2 id="showcase">📸 Visual Showcase</h2>

### 🎮 Floating Session Cockpit — 5-Stage Telemetry, 480 Hz Presets &amp; 10-Bit HDR10

<div align="center">
  <img src="docs/screenshots/02-streaming-cockpit.png" alt="Real-Time Telemetry, Quality &amp; Displays Cockpit" width="100%" />
  <br />
  <sub>📊 Dark-glass floating toolbar with zero-overhead 5-stage latency telemetry, 4 end-to-end Scene Policies (<code>Office</code> / <code>Editing 4:4:4</code> / <code>Cinema</code> / <code>Gaming</code>), 10-bit HDR10 &amp; YUV 4:4:4 controls, and pinned HUD badges.</sub>
</div>

### 🖼️ SolunarCanvas — Physical-Space Multi-Display &amp; Virtual Display Studio

<div align="center">
  <img src="docs/screenshots/09-solunar-canvas.png" alt="SolunarCanvas — Physical-Space Multi-Display Arrangement &amp; Virtual Display Studio" width="100%" />
  <br />
  <sub>📐 Arrange physical and virtual remote displays in real millimeter space with cross-screen spanning, Z-order layering, 90° rotation, arbitrary custom refresh rates, and per-window native direct scanout — <a href="flutter/lib/solunar/canvas/README.md"><strong>SolunarCanvas Docs →</strong></a> · <a href="drivers/solunar_vdd/README.md"><strong>SolunarVDD Driver Docs →</strong></a></sub>
</div>

### ⚡ Solunar Pulse v2.0.0 (`SLNP v2.0`) — Flight-Control 4 Hz Engine &amp; Hybrid PQC

<div align="center">
  <img src="docs/screenshots/08-pulse-engine.png" alt="Solunar Pulse v2.0.0 — Flight-Control-Inspired 4Hz Congestion Engine" width="100%" />
  <br />
  <sub>🚀 Pure-Rust 4-lane QoS transport with default <code>X25519 + ML-KEM-768</code> E2E encryption, 3-zone continuous pacing up to 1 Gbps, AWDL scan shielding, MBB path probing, and GF(256) RLNC 0-RTT FEC — <a href="crates/solunar-pulse/README.md"><strong>Solunar Pulse Docs →</strong></a></sub>
</div>

### ✨ Unified Workspace, Host Guard, Hot-Swap Kernels &amp; Peripherals

| 📁 Full-Speed File Transfer &amp; Multi-Shell Terminal | 🛡️ Edge-Docked Host Guard &amp; Sunrise Aura |
| :---: | :---: |
| ![File Transfer & Multi-Shell Terminal](docs/screenshots/03-files-and-terminal.png) | ![Edge-Docked Host Guard & Sunrise Aura](docs/screenshots/04-host-guard-aura.png) |

| 🔌 Hot-Swappable C-ABI v4 Kernels &amp; TUN Bypass | 🎮 125 Hz Gamepad, Privacy Screen &amp; Cross-OS |
| :---: | :---: |
| ![Hot-Swappable Network Kernel](docs/screenshots/05-network-kernel.png) | ![Gaming Peripherals, Privacy & Cross-Platform](docs/screenshots/06-feature-bento.png) |

---

<h2 id="color-management">🎨 End-to-End Zero-Copy Color Management &amp; Auto Display P3</h2>

<div align="center">
  <img src="docs/screenshots/07-color-p3.png" alt="Automatic Display P3 &amp; 10-Bit HDR10 vs Legacy ICC Drift" width="100%" />
  <br />
  <sub>🎨 Hardware-normalized Display P3 &amp; bidirectional 10-bit PQ HDR10 without breaking GPU zero-copy — eliminating washed-out reds and cross-display ICC drift automatically.</sub>
</div>

<br />

Even Apple's native macOS Screen Sharing leaks host monitor ICC profiles when a Mac is connected to a third-party display. SolunarDesk normalizes capture in hardware to canonical **Display P3** (negotiated automatically via `OptionMessage` field `46`) or **sRGB / BT.709**, tags explicit VUI/NCLC metadata on H.264, HEVC, and AV1, and preserves GPU zero-copy end-to-end:

| Capability | 🍎 Apple Screen Sharing | 🏛️ Legacy Clients | ⚡ SolunarDesk |
| :--- | :--- | :--- | :--- |
| **Mac + Third-Party Monitor ICC Drift** | ❌ Leaks host ICC profile | ❌ Leaks raw display RGB | ✅ **Hardware-normalized** (`Display P3` / `BT.709`) |
| **Wide-Gamut Display P3 Negotiation** | ⚠️ Breaks on mixed displays | ❌ Untagged sRGB / Rec.601 | ✅ **100% Automatic Handshake** — zero switches |
| **10-Bit SDR &amp; Bidirectional HDR10** | ❌ 8-bit SDR only | ❌ 8-bit 4:2:0 only | ✅ **10-bit `P010` SDR &amp; `Win ↔ Mac` PQ HDR10** |
| **GPU Zero-Copy Preserved** | ✅ Native | ❌ CPU copies / SW fallback | ✅ **Full VRAM / `IOSurface` Zero-Copy** |

---

<h2 id="core-engines">🧱 Core Engines &amp; Architecture Deep-Dives</h2>

<div align="center">
  <img src="docs/charts/pipeline-architecture.svg" alt="SolunarDesk End-to-End Streaming Architecture" width="100%" />
</div>

<br />

Every major subsystem in SolunarDesk is engineered as an independent, parameterized module with its own technical specification, architecture breakdown, and reproducible benchmarks:

| Engine / Module | Version | Highlights | Deep-Dive Documentation |
| :--- | :---: | :--- | :--- |
| **GPU Zero-Copy Video Pipeline**<br/>`solunar-hwcodec` | `v1.2.0` | Native 3-vendor Windows D3D11 zero-copy (**NVENC 12.1 + CUVID**, **AMD AMF v1.5.3**, **Intel oneVPL v2.18.0**), **10-bit `4:4:4`** zero-copy, zero-copy `FP16 → PQ10` (exact BT.2087 D65), macOS `ScreenCaptureKit` + async `VT_ZC` encode + **decoupled native `VTDecompressionSession` zero-copy decode**, 3-tier SSOT capability probe, live **`475.7 fps` / `2.13 GPix/s`** Dual-Wi-Fi capture log | [**`crates/solunar-hwcodec/README.md` →**](crates/solunar-hwcodec/README.md) |
| **End-to-End Perceptual Control**<br/>`solunar-phase` | `v2.0.0` | Pure-Rust zero-dependency split convex optimizer (`ClientPhasePacer` + `HostPhaseController`), $\text{CVaR}_{95}$ tail jitter, continuous intent simplex + HVS masking, `SessionLinkLearner`, Smith-Predictor VSync PLL, **13-scenario `phase-sim` benchmarks** | [**`crates/solunar-phase/README.md` →**](crates/solunar-phase/README.md) |
| **Pure-Rust PQC Transport Kernel**<br/>`solunar-pulse` | `v2.0.0`<br/>*(SLNP v2.0)* | Fail-closed **NIST FIPS 203 `X25519 + ML-KEM-768`** single-MTU handshake, stateless `AES-256-GCM`, 4-lane QoS (`PRIMARY`/`INPUT`/`AUDIO`/`VIDEO`), 4 Hz BBRv3 + `dQ/dt` 3-zone controller, MBB path probing, `260 ms` AWDL guard, `GF(256)` RLNC FEC, C-ABI v4 plugin | [**`crates/solunar-pulse/README.md` →**](crates/solunar-pulse/README.md) |
| **Multi-Display Orchestration**<br/>`SolunarCanvas` | `v1.0.1` | Millimeter-scale physical stage, freeform spanning &amp; Z-order layering, per-window native direct scanout (`CAMetalLayer` + per-screen `CVDisplayLink` / multi-piece DirectComposition + `ID3D11Fence`), native macOS `CGVirtualDisplay` &amp; Windows VDD comparison | [**`flutter/lib/solunar/canvas/README.md` →**](flutter/lib/solunar/canvas/README.md) |
| **Windows Virtual Display Driver**<br/>`SolunarVDD` | `v0.6.11.0` | Built-in `IddCx 1.10+` UMDF driver (forked from `SudoVDA`), **arbitrary custom refresh rates via IOCTL** (480 Hz verified), CTA-861 HDR10 static metadata EDID, hardware cursor separation, 90° rotation, hardened disconnect/lock-screen teardown, &amp; WDK build guide | [**`drivers/solunar_vdd/README.md` →**](drivers/solunar_vdd/README.md) |

### Beyond the Core Streaming Pipeline
- **Audio Isolation &amp; Surround**: Lock-free SPSC playback (`ringbuf 0.3`), Windows Process Loopback &amp; macOS 14.2+ CoreAudio Process Tap speaker-mute isolation (with persistent session-scoped host mute), **5.1 / 7.1 Opus Multistream** surround, and **5 ms Gaming Opus**.
- **Gaming Peripherals, Privacy &amp; Host Resilience**: Direct-to-Rust fullscreen raw mouse (`NSEvent` / `WM_INPUT`), **125 Hz XInput / DualSense gamepad passthrough** with **haptic rumble &amp; macOS gyro**, unattended local mic redirection, **zero-exposure Privacy Screen** with virtual display coexistence &amp; custom wallpaper, hardened Windows disconnect teardown (guaranteed privacy-screen and `SolunarVDD` unplug even across lock-screen/Winlogon sessions), and Windows SCM / macOS daemon recovery.
- **Unified Desktop Workspace**: Single-window top-tab workspace (Desktop, 3-tier full-speed File Transfer, Multi-Shell Terminal, Native SSH / SFTP, Camera), edge-docked Host Security Drawer (`--cm`) with proximity Sunrise Aura, automatic **Win ↔ macOS `Ctrl ↔ Command` + reverse scroll** linkage, **in-place auto-updater**, and **6 languages** (`EN / 简体中文 / 繁體中文 / 日本語 / 한국어 / ES`).

<details>
<summary><strong>Complete Crate &amp; Module Directory (13 Modules)</strong></summary>

| Module | Path | Version | ABI / Proto | Role |
| :--- | :--- | :---: | :---: | :--- |
| **SolunarDesk Client** | `Cargo.toml` / `flutter/pubspec.yaml` | `1.0.0` *(base `1.5.4`)* | — | Desktop Host &amp; Viewer (Windows x64 Portable/MSIX/Installer, macOS arm64) |
| **solunar-hwcodec** | [`crates/solunar-hwcodec`](crates/solunar-hwcodec/README.md) | `1.2.0` | — | Native 3-vendor Windows D3D11 zero-copy encode/decode, 10-bit 4:4:4 &amp; macOS native `VT_ZC` encode/decode |
| **solunar-phase** | [`crates/solunar-phase`](crates/solunar-phase/README.md) | `2.0.0` | `Phase API v2` | Split end-to-end convex perceptual optimizer, `SessionLinkLearner`, C-ABI pacer &amp; `phase-sim` |
| **solunar-pulse** | [`crates/solunar-pulse`](crates/solunar-pulse/README.md) | `2.0.0` | `ABI v4 / SLNP v2.0` | Default pure-Rust PQC (`X25519+ML-KEM-768`) 4-lane transport &amp; 4 Hz congestion engine |
| **SolunarCanvas** | [`flutter/lib/solunar/canvas`](flutter/lib/solunar/canvas/README.md) | `1.0.1` | — | Physical-space multi-display orchestrator, per-window direct scanout &amp; UV-crop planner |
| **SolunarVDD** | [`drivers/solunar_vdd`](drivers/solunar_vdd/README.md) | `0.6.11.0` | `IddCx 1.10+` | Built-in Windows HDR10 virtual display driver (arbitrary custom Hz, 90° rotation, HW cursor) |
| **scrap** | `libs/scrap` | `0.5.3` | — | Cross-platform screen capture (`DXGI` / `ScreenCaptureKit`), capability discovery &amp; hot `force_idr` |
| **solunar-protocol** | `crates/solunar-protocol` | `0.3.0` | `ABI v4 / Proto v1` | Shared wire constants (`OptionMessage`, `TestDelay`, `LANE_INPUT` rumble/gyro) &amp; C-ABI v4 vtable |
| **solunar-transport** | `crates/solunar-transport` | `0.6.1` | `ABI v4` | Multi-egress NAT punch, Proxy TUN bypass (`172.18/19` + delayed TCP fallback), C-ABI v4 loader |
| **hbb_common** | `libs/hbb_common` | `0.1.2` | — | Shared configuration store, protobuf schema, logging, and runtime utilities |
| **solunar-net-plugin** | `crates/solunar-net-plugin` | `0.6.1` | `ABI v4` | Optional hot-swappable Hybrid KCP + dual-lane adaptive plugin |
| **solunar-net-rustdesk** | `crates/solunar-net-rustdesk` | `0.5.1` | `ABI v4` | Optional hot-swappable upstream RustDesk-compatible KCP plugin |
| **solunar-server** | [`crates/solunar-server`](crates/solunar-server) · [`deploy/README.md`](deploy/README.md) | `2.0.1` | `Signal v2 / Relay v2` | Standalone static Linux server (Signal v2, Relay v2, STUN) + interactive POSIX installer |

</details>

---

<h2 id="benchmarks">📊 Visual Benchmark Highlights</h2>

| Solunar Pulse (`SLNP`) vs. Direct TCP (LAN &amp; Dual-Wi-Fi) | Input Control Latency p95 (Controlled Impairment) |
| :---: | :---: |
| ![Real-World Transport Benchmark](docs/charts/benchmark-real-world.svg) | ![Input Control Latency p95](docs/charts/benchmark-latency.svg) |

| Solunar-Phase 2.0 Interactive Tail Latency (p95) | Solunar-Phase 2.0 Media Cadence Continuity (VSync Miss %) |
| :---: | :---: |
| ![Phase 2.0 Interactive p95 Latency](docs/charts/phase-interactive-p95.svg) | ![Phase 2.0 Media Smoothness](docs/charts/phase-media-smoothness.svg) |

> **Full Data, Tables &amp; Reproducible Logs:**
> - **Live Dual-Wi-Fi `SLNP v2.0 PQC` (`475.7 fps` / `2.13 GPix/s`) + Sanitized Capture Log**: [`crates/solunar-hwcodec/README.md`](crates/solunar-hwcodec/README.md)
> - **13-Scenario `phase-sim` Monte Carlo Tables, Queue Charts &amp; 480 Hz CPU Overhead**: [`crates/solunar-phase/README.md`](crates/solunar-phase/README.md)
> - **Full Transport Tables, Retransmit/FEC Overhead &amp; WMM QoS Charts**: [`crates/solunar-pulse/README.md`](crates/solunar-pulse/README.md) · [`docs/TRANSPORT_BENCHMARK.md`](docs/TRANSPORT_BENCHMARK.md)

---

<h2 id="roadmap">🗺️ Roadmap</h2>

| Milestone | Highlights | Status |
| :--- | :--- | :---: |
| **v1.0.0** *(Pre-Release)* | • **Breaking Protocol v2 (Incompatible with ≤ v0.7.0)**: Zero-knowledge **Signal v2** with **Ed25519 identity auth &amp; fail-closed TOFU pinning**, **fail-closed PQC** (`X25519 + ML-KEM-768`), decoupled multi-slot HMAC **BYOR Relay v2**, RFC 5389 STUN, and Make-Before-Break (`MBB`) path probing (`solunar-pulse 2.0.0`, `solunar-transport 0.6.1`, `solunar-server 2.0.1`)<br/>• **Zero-Copy Video Engine `v1.2.0`**: Decoupled, hardware-agnostic macOS native `VTDecompressionSession` zero-copy decode (HEVC/H.264, 8/10-bit, 4:2:0/4:4:4, session reuse), 10-bit `4:4:4` zero-copy NVENC/NVDEC, zero-copy `FP16 → PQ10` (exact BT.2087 D65), 3-tier SSOT capability probe, and AMD AMF decoder hardening<br/>• **Full-Stack Bypass-TUN + TLS 1.3 ECH &amp; IPv6 Direct P2P**: Physical-NIC bypass for Signal v2 (native TLS 1.3 ECH), STUN, Direct P2P, and Relay v2 with automatic OS/TUN fallback + multi-egress corporate NAT punching<br/>• **Host Resilience, Native SSH / SFTP &amp; Static `solunar-server v2`**: Hardened Windows disconnect cleanup (lock-screen privacy/VDD teardown + 0-session watchdog), Windows SCM / macOS daemon recovery, built-in SSH/SFTP + proxy/ProxyCommand support, and single musl `solunar-server` (`x86_64`/`aarch64`) + POSIX `systemd`/`OpenRC` installer | 🟡 Pre-Release |
| **v1.x** *(Next)* | • **Modern Linux Desktop Streaming**: PipeWire / Wayland / DMA-BUF hardware capture &amp; encode<br/>• **Mac App Store &amp; `SolunarVDD` Attestation Signing**: Official Mac App Store release &amp; unified `SolunarVDD` on Microsoft Store (MSIX) | 🔵 Planned |
| **v2.0+** | • Open network kernel plugin platform (C-ABI v4 SDK) &amp; public transport benchmark sandbox | ⚪ Future |

<details>
<summary><strong>Completed Milestones History (v0.1 – v0.7.0)</strong></summary>

| Milestone | Scope |
| :--- | :--- |
| **v0.7.0** | **Solunar-Phase 2.0 (`2.0.0`)** end-to-end split convex frame-to-eye optimizer, online weak-Wi-Fi/AWDL learner, Smith-Predictor VSync PLL, 4 scene presets; default **NIST FIPS 203 `X25519 + ML-KEM-768`** PQC E2E encryption in `Solunar Pulse v1.8.0`; lock-free SPSC audio (`ringbuf 0.3`) &amp; session-scoped host mute |
| **v0.6.12** | Native 3-vendor Windows D3D11 zero-copy encode/decode (**NVENC 12.1 + CUVID**, **AMD AMF v1.5.3**, **Intel oneVPL v2.18.0**), `solunar-phase 1.0.0`, standalone 10-bit/8-bit SDR toggle, D3D12 UMA &amp; IDD proxy adapter filtering, live macOS Metal/VT probing |
| **v0.6.11** | **SolunarCanvas 1.0.0** physical-space multi-display orchestration &amp; per-window native direct scanout, macOS async zero-copy `VT_ZC`, `SolunarVDD 0.6.11.0` 90° rotation, 5.1/7.1 Opus Multistream surround audio, fullscreen raw mouse, gamepad rumble/gyro |
| **v0.6.10** | Windows True HDR10 DirectComposition / DXGI Flip Model bypass, built-in `SolunarVDD` + bidirectional `Win ↔ Mac` 10-bit PQ HDR10, automatic 10-bit SDR (`P010`), AFP ↔ macOS `ScreenCaptureKit` `queueDepth` linkage |
| **v0.6.9** | Cross-platform Adaptive Display-Sync Frame Pacing, Windows D3D11 VRAM decode, Cross-OS Auto Mode (`Ctrl ↔ Command` + reverse scroll), modernized Settings UI, runtime Debug Mode IPC hot-reload |
| **v0.6.8** | `Solunar Pulse v1.7.7` flight-control 4 Hz congestion engine (3-zone continuous pacing + `PING/PONG` probes), **1000 Mbps** hardware ceiling unlock, per-path hardware codec auto-recovery |
| **v0.6.7** | End-to-end zero-copy Color Management &amp; automatic **Display P3** negotiation, edge-docked Host Security Drawer (`--cm`) with Sunrise Aura, full-speed 3-tier File Transfer &amp; Multi-Shell Terminal, zero-exposure Privacy Screen + virtual display coexistence |
| **v0.6.5 – v0.6.6** | Official **Microsoft Store** MSIX release, `Solunar Pulse v1.6.0` `LinkClass` + Dual-Wi-Fi tuning, macOS zero-copy `4:4:4`, zero-overhead 5-stage pipeline telemetry &amp; pinned HUD badges |
| **v0.6.0 – v0.6.4** | Unified single-window top-tab workspace, macOS `ScreenCaptureKit` 120 Hz + `CAMetalLayer` Direct-Out + `CGVirtualDisplay`, CUDA–D3D11 `4:4:4`, 5 ms Gaming Opus, 125 Hz Gamepad, Process Loopback / CoreAudio Tap audio isolation, in-place auto-updater |
| **v0.1 – v0.5** | Full decoupling from RustDesk 1.5.4, Flutter 3.44.9 shell (Lunar/Solar, 6 languages), standalone `solunar-signal`/`solunar-relay`, C-ABI v4 hot-swap kernels, `Solunar Pulse` SLNP + RLNC FEC, Birthday-Paradox NAT punch &amp; Proxy TUN bypass |

</details>

---

<h2 id="license">📄 License, Copyright &amp; Attribution</h2>

- **Copyright**: Copyright © 2026 SolunarDesk (`ChuaKhunngan/SolunarDesk`) Contributors.
- **License**: Distributed under the **GNU Affero General Public License v3.0 (`AGPL-3.0-only`)**. See [`LICENSE`](LICENSE) and [`PRIVACY.md`](PRIVACY.md).
- **Upstream Attribution**: Huge thanks to the **RustDesk** team and open-source community — SolunarDesk was forked from **RustDesk 1.5.4**, and `SolunarVDD` was forked from **SudoVDA**.

<div align="center">
  <sub>🌙 Built from RustDesk 1.5.4 — engineered for modern desktops.</sub>
</div>
