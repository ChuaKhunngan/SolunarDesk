<div align="center">

<img src="res/128x128@2x.png" width="88" height="88" alt="SolunarDesk" />

<h1>SolunarDesk</h1>

<p>
  <strong>480 Hz GPU zero-copy remote desktop and open-source workstation — zero accounts, post-quantum by default.</strong><br />
  <sub>10-bit 4:4:4 &amp; HDR10 · Auto Display P3 · Post-Quantum E2E Encryption · Virtual Displays · File Transfer &amp; Native SSH/SFTP</sub>
</p>

<p>
  <a href="https://github.com/ChuaKhunngan/SolunarDesk/releases">
    <img src="https://img.shields.io/badge/release-v1.0.1-6B7CFF?style=flat-square" alt="Release v1.0.1" />
  </a>&nbsp;
  <a href="crates/solunar-pulse/README.md">
    <img src="https://img.shields.io/badge/transport-Solunar%20Pulse%20v2.0.1%20(SLNP)-10B981?style=flat-square" alt="Solunar Pulse v2.0.1 SLNP" />
  </a>&nbsp;
  <img src="https://img.shields.io/badge/platforms-Windows%20x64%20%7C%20macOS%20arm64%20%7C%20Linux%20Server-10B981?style=flat-square" alt="Platforms" />&nbsp;
  <a href="LICENSE">
    <img src="https://img.shields.io/badge/license-AGPL--3.0-F59E0B?style=flat-square" alt="License AGPL-3.0" />
  </a>
</p>

<p>
  <a href="https://github.com/ChuaKhunngan/SolunarDesk/releases"><strong>Download</strong></a> &nbsp;·&nbsp;
  <a href="https://apps.microsoft.com/detail/9pd71brt505f?ocid=webpdpshare"><strong>Microsoft Store</strong></a> &nbsp;·&nbsp;
  <a href="https://github.com/ChuaKhunngan/SolunarDesk-mobile"><strong>Android Client</strong></a> &nbsp;·&nbsp;
  <a href="#why-solunardesk">Why SolunarDesk</a> &nbsp;·&nbsp;
  <a href="#quick-start">Quick Start</a> &nbsp;·&nbsp;
  <a href="#showcase">Showcase</a> &nbsp;·&nbsp;
  <a href="#core-engines">Core Engines</a> &nbsp;·&nbsp;
  <a href="#benchmarks">Benchmarks</a> &nbsp;·&nbsp;
  <a href="deploy/README.md">Self-Host</a>
</p>

</div>

**SolunarDesk** is a free, open-source remote desktop engineered for modern 64-bit hardware (**Windows 10/11 x64** and **Apple Silicon macOS**, with a companion [**Android**](https://github.com/ChuaKhunngan/SolunarDesk-mobile) viewer). It works out of the box with **zero accounts and zero telemetry**, combining an **end-to-end GPU zero-copy pipeline** (up to **480 Hz / 1000 Mbps**, **10-bit 4:4:4**, **HDR10**, and **hardware-normalized Display P3**) with **post-quantum P2P encryption**, **virtual displays**, **file transfer**, and **native SSH/SFTP**.

<div align="center">
  <img src="docs/screenshots/01-hero-workspace.png" alt="SolunarDesk — Lunar Dark & Solar Light Workspace" width="100%" />
</div>

<br />

| ⚡ 480 Hz GPU Zero-Copy | 🎨 True Color &amp; HDR10 | 🔐 Post-Quantum, Zero Account | 🖥️ Built-In Workstation |
| :---: | :---: | :---: | :---: |
| **`475.7 fps` · `2.13 GPix/s`**<br/><sub>NVIDIA · AMD · Intel · Apple Silicon<br/>Up to `480 Hz / 1000 Mbps`</sub><br/>[`solunar-hwcodec →`](crates/solunar-hwcodec/README.md) | **`10-bit 4:4:4` · Auto P3**<br/><sub>Bidirectional `Win ↔ Mac` PQ HDR10<br/>Zero macOS monitor ICC drift</sub><br/>[`Color Management →`](#color-management) | **`X25519 + ML-KEM-768`**<br/><sub>NIST FIPS 203 1-RTT · `AES-256-GCM`<br/>Zero login · Zero tracking · AGPL-3.0</sub><br/>[`solunar-pulse →`](crates/solunar-pulse/README.md) | **Virtual Screens · SSH · Files**<br/><sub>Arbitrary Hz `SolunarVDD` &amp; `CGVD`<br/>5.1/7.1 Audio · 125 Hz Gamepad</sub><br/>[`SolunarCanvas →`](flutter/lib/solunar/canvas/README.md) |

---

<h2 id="why-solunardesk">✨ Why SolunarDesk?</h2>

Each tool below excels at a specific slice of remote access — high-refresh game streaming, Apple-only LAN sharing, or general-purpose remote support. SolunarDesk is engineered to combine GPU zero-copy performance, macOS/Windows color accuracy, and a full zero-account workstation in one open-source stack:

| Capability | ⚡ **SolunarDesk** | Apple Screen Sharing | Parsec | Moonlight + Sunshine | RustDesk |
| :--- | :---: | :---: | :---: | :---: | :---: |
| **Open Source &amp; Zero Account** | ✅ AGPL-3.0 · Zero login | ❌ Closed (macOS built-in) | ❌ Closed · Account required | ✅ Open · Zero login | ✅ Open · Zero login |
| **Cross-OS &amp; P2P NAT Punch** | ✅ Win · macOS · Android · PQC P2P | ❌ macOS ↔ macOS · LAN / VPN | ✅ Win · macOS · Android · P2P | ⚠️ Cross-OS · LAN / VPN setup | ✅ Cross-OS · P2P |
| **GPU Zero-Copy (4:4:4 / HDR10)** | ✅ Up to 480 Hz · 10-bit 4:4:4 &amp; HDR10 | ⚠️ High-Perf mode (60 Hz SDR) | ✅ Low-latency GPU (4:4:4 / HDR paid) | ✅ High-Hz HDR &amp; 4:4:4 | ⚠️ Standard 8-bit 4:2:0 |
| **macOS Pipeline &amp; Display P3** | ✅ Native `VT_ZC` · Auto P3 (no ICC drift) | ⚠️ Leaks ICC on 3rd-party monitors | ❌ No Display P3 pipeline | ⚠️ Windows-first host | ❌ Untagged sRGB / Rec.601 |
| **Virtual Displays &amp; Workstation** | ✅ `SolunarVDD` &amp; `CGVD` · Files · SSH | ⚠️ Virtual displays · Basic copy | ⚠️ Virtual displays (paid) · Stream only | ⚠️ 3rd-party VDD · Stream only | ✅ Files · Terminal · Basic multi-screen |

---

<h2 id="quick-start">📦 Quick Start &amp; Platform Support</h2>

| Platform | Architecture | Role | Distribution |
| :--- | :--- | :--- | :--- |
| **Windows 10 / 11** | `x86_64` | Host &amp; Viewer | [**GitHub Releases**](https://github.com/ChuaKhunngan/SolunarDesk/releases) (`*-install.exe` w/ HDR10 `SolunarVDD`, or Portable `.zip`) · [**Microsoft Store**](https://apps.microsoft.com/detail/9pd71brt505f?ocid=webpdpshare) |
| **macOS 13+** | Apple Silicon (`arm64`) | Host &amp; Viewer | [**GitHub Releases**](https://github.com/ChuaKhunngan/SolunarDesk/releases) (Notarized `.dmg`) |
| **Android** | `arm64-v8a` | Viewer | [**SolunarDesk-mobile**](https://github.com/ChuaKhunngan/SolunarDesk-mobile) *(open-source companion repo &amp; prebuilt APK)* |
| **Linux** | `x86_64` / `aarch64` | `solunar-server v2` | Static musl binary + POSIX installer ([`deploy/README.md`](deploy/README.md)); desktop streaming planned for `v1.x` |

1. **Install** on both machines (on macOS, grant **Screen Recording** and **Accessibility** on first launch).
2. **Connect immediately** — built-in **Signal v2** and **Smart Auto Mode** are enabled out of the box. Just enter your partner's Device ID and password.
3. **Optional Self-Hosting** — run your own zero-knowledge `solunar-server v2` (Signal v2 + optional Relay v2 + STUN) on any Linux box in one command.

<details>
<summary><strong>⚠️ Upgrading from v0.7.0 or earlier? (Protocol v2 Breaking Change)</strong></summary>

<br />

**SolunarDesk `v1.0.0`** introduces **Protocol v2** (zero-knowledge PQC Signal v2 with Ed25519 TOFU pinning, decoupled BYOR Relay v2, and RFC 5389 STUN) and removes legacy `rustdesk-server` (`hbbs`/`hbbr`). **All clients and any self-hosted servers must upgrade to `v1.0.0` / `solunar-server v2` together** — `v1.0.0` cannot connect to `v0.7.0` or older peers.

</details>

<details>
<summary><strong>🌐 Advanced: Proxy TUN / VPN Bypass &amp; Self-Hosting</strong></summary>

- **Clash / Mihomo / Surge TUN vs. Tailscale / WireGuard**: Full-stack **Proxy TUN Bypass** is enabled by default — Signal v2, STUN, Direct P2P, and Solunar Relay v2 bind directly to the physical NIC while enabled (zero manual proxy rules required). To route traffic through **Tailscale / WireGuard** or your system proxy TUN, disable **Settings → Network → Bypass Proxy TUN**.
- **Self-Hosting (Linux)**: Deploy your own static **`solunar-server v2`** (`x86_64` / `aarch64`) using the interactive POSIX `sh` installer in [`deploy/README.md`](deploy/README.md).
- **Platform Scope**: Legacy 32-bit Windows and Intel x86 macOS are intentionally unsupported so the entire video and display pipeline targets modern GPU zero-copy APIs. Headless Linux servers are already supported via built-in **Native SSH / SFTP**; Linux desktop streaming (PipeWire / Wayland / DMA-BUF) is planned for **v1.x**.

</details>

---

<h2 id="showcase">📸 Product Showcase</h2>

### 🎮 Floating Session Cockpit — 5-Stage Telemetry, 480 Hz Presets &amp; 10-Bit HDR10

<div align="center">
  <img src="docs/screenshots/02-streaming-cockpit.png" alt="Real-Time Telemetry, Quality &amp; Displays Cockpit" width="100%" />
  <br />
  <sub>Zero-overhead 5-stage pipeline telemetry, 4 end-to-end Scene Policies (<code>Office</code> / <code>Editing 4:4:4</code> / <code>Cinema</code> / <code>Gaming</code>), 10-bit HDR10 &amp; YUV 4:4:4 controls, and pinned HUD badges.</sub>
</div>

### 🖼️ SolunarCanvas — Physical-Space Multi-Display &amp; Virtual Display Studio

<div align="center">
  <img src="docs/screenshots/09-solunar-canvas.png" alt="SolunarCanvas — Physical-Space Multi-Display Arrangement &amp; Virtual Display Studio" width="100%" />
  <br />
  <sub>Arrange physical and virtual displays in real millimeter space with cross-screen spanning, Z-order layering, 90° rotation, arbitrary custom refresh rates, and per-window native direct scanout — <a href="flutter/lib/solunar/canvas/README.md"><strong>SolunarCanvas Docs →</strong></a> · <a href="drivers/solunar_vdd/README.md"><strong>SolunarVDD Docs →</strong></a></sub>
</div>

<details id="color-management">
<summary><strong>🎨 Automatic Display P3 &amp; 10-Bit HDR10 Color Accuracy (Zero macOS ICC Drift)</strong></summary>

<br />

Even Apple's native macOS Screen Sharing leaks host monitor ICC profiles when a Mac drives a third-party monitor. SolunarDesk normalizes capture in hardware to canonical **Display P3** (negotiated automatically) or **sRGB / BT.709**, tags explicit VUI/NCLC metadata on H.264, HEVC, and AV1, and preserves GPU zero-copy end-to-end:

<div align="center">
  <img src="docs/screenshots/07-color-p3.png" alt="Automatic Display P3 &amp; 10-Bit HDR10 vs Legacy ICC Drift" width="100%" />
</div>

| Capability | 🍎 Apple Screen Sharing | 🏛️ Legacy Clients | ⚡ SolunarDesk |
| :--- | :--- | :--- | :--- |
| **Mac + Third-Party Monitor ICC Drift** | ❌ Leaks host ICC profile | ❌ Leaks raw display RGB | ✅ **Hardware-normalized** (`Display P3` / `BT.709`) |
| **Wide-Gamut Display P3 Negotiation** | ⚠️ Breaks on mixed displays | ❌ Untagged sRGB / Rec.601 | ✅ **100% Automatic Handshake** — zero switches |
| **10-Bit SDR &amp; Bidirectional HDR10** | ❌ 8-bit SDR only | ❌ 8-bit 4:2:0 only | ✅ **10-bit `P010` SDR &amp; `Win ↔ Mac` PQ HDR10** |
| **GPU Zero-Copy Preserved** | ✅ Native | ❌ CPU copies / SW fallback | ✅ **Full VRAM / `IOSurface` Zero-Copy** |

</details>

<details>
<summary><strong>📸 More Screenshots — Pulse Engine, File Transfer &amp; SSH, Host Guard, Gamepad &amp; Privacy</strong></summary>

<br />

<div align="center">
  <img src="docs/screenshots/08-pulse-engine.png" alt="Solunar Pulse v2.0.1 — Flight-Control-Inspired 4Hz Congestion Engine" width="100%" />
  <br />
  <sub>Pure-Rust 4-lane QoS transport with default <code>X25519 + ML-KEM-768</code> PQC E2E encryption, 3-zone continuous pacing up to 1000 Mbps, AWDL scan shielding, MBB path probing, and GF(256) RLNC FEC — <a href="crates/solunar-pulse/README.md"><strong>Solunar Pulse Docs →</strong></a></sub>
</div>

<br />

| 📁 Full-Speed File Transfer &amp; Multi-Shell Terminal | 🛡️ Edge-Docked Host Guard &amp; Sunrise Aura |
| :---: | :---: |
| ![File Transfer & Multi-Shell Terminal](docs/screenshots/03-files-and-terminal.png) | ![Edge-Docked Host Guard & Sunrise Aura](docs/screenshots/04-host-guard-aura.png) |

| 🔌 Hot-Swappable C-ABI v4 Kernels &amp; TUN Bypass | 🎮 125 Hz Gamepad, Privacy Screen &amp; Cross-OS |
| :---: | :---: |
| ![Hot-Swappable Network Kernel](docs/screenshots/05-network-kernel.png) | ![Gaming Peripherals, Privacy & Cross-Platform](docs/screenshots/06-feature-bento.png) |

</details>

---

<h2 id="core-engines">🧱 Core Engines &amp; Technical Deep-Dives</h2>

Every major subsystem is built as an independent module with its own specification, architecture notes, and reproducible benchmarks:

| Engine / Module | Version | Highlights | Deep-Dive |
| :--- | :---: | :--- | :--- |
| **GPU Zero-Copy Video Pipeline**<br/>`solunar-hwcodec` | `v1.2.0` | Native 3-vendor Windows D3D11 zero-copy (**NVENC 12.1 + CUVID**, **AMD AMF v1.5.3**, **Intel oneVPL v2.18.0**), **10-bit `4:4:4`** zero-copy, `FP16 → PQ10` (BT.2087 D65), macOS `ScreenCaptureKit` + async `VT_ZC` encode &amp; decoupled native `VTDecompressionSession` decode | [**Docs →**](crates/solunar-hwcodec/README.md) |
| **Perceptual Frame Control**<br/>`solunar-phase` | `v2.0.0` | Pure-Rust zero-dependency split convex optimizer (`ClientPhasePacer` + `HostPhaseController`), $\text{CVaR}_{95}$ tail jitter, continuous intent simplex + HVS masking, `SessionLinkLearner`, Smith-Predictor VSync PLL (`< 0.014%` CPU @ 480 Hz) | [**Docs →**](crates/solunar-phase/README.md) |
| **Pure-Rust PQC Transport**<br/>`solunar-pulse` | `v2.0.1`<br/>*(SLNP v2.0)* | Fail-closed **NIST FIPS 203 `X25519 + ML-KEM-768`** single-MTU 1-RTT handshake, stateless `AES-256-GCM`, 4-lane QoS (`PRIMARY`/`INPUT`/`AUDIO`/`VIDEO`), 4 Hz BBRv3 + `dQ/dt` pacing, MBB probing, `260 ms` AWDL guard, `GF(256)` RLNC FEC | [**Docs →**](crates/solunar-pulse/README.md) |
| **Multi-Display Orchestration**<br/>`SolunarCanvas` | `v1.0.1` | Millimeter-scale physical stage, freeform spanning &amp; Z-order layering, per-window native direct scanout (`CAMetalLayer` + per-screen `CVDisplayLink` / DirectComposition + `ID3D11Fence`), native `CGVirtualDisplay` &amp; Windows VDD | [**Docs →**](flutter/lib/solunar/canvas/README.md) |
| **Windows Virtual Display Driver**<br/>`SolunarVDD` | `v0.6.11.0` | Built-in `IddCx 1.10+` UMDF driver (forked from `SudoVDA`), **arbitrary custom refresh rates via IOCTL** (480 Hz verified), CTA-861 HDR10 EDID, hardware cursor separation, 90° rotation, hardened lock-screen teardown | [**Docs →**](drivers/solunar_vdd/README.md) |

<details>
<summary><strong>📐 End-to-End Pipeline Architecture Diagram</strong></summary>

<br />

<div align="center">
  <img src="docs/charts/pipeline-architecture.svg" alt="SolunarDesk End-to-End Streaming Architecture" width="100%" />
</div>

</details>

<details>
<summary><strong>🧰 Beyond the Core Pipeline — Audio, Peripherals, Privacy &amp; Workspace</strong></summary>

- **Audio Isolation &amp; Surround**: Lock-free SPSC playback (`ringbuf 0.3`), Windows Process Loopback &amp; macOS 14.2+ CoreAudio Process Tap speaker-mute isolation (with persistent session-scoped host mute), **5.1 / 7.1 Opus Multistream** surround, and **5 ms Gaming Opus**.
- **Gaming Peripherals, Privacy &amp; Host Resilience**: Direct-to-Rust fullscreen raw mouse (`NSEvent` / `WM_INPUT`), **125 Hz XInput / DualSense gamepad passthrough** with **haptic rumble &amp; macOS gyro**, unattended local mic redirection, **zero-exposure Privacy Screen** with virtual display coexistence &amp; custom wallpaper, hardened Windows disconnect teardown (guaranteed privacy-screen &amp; `SolunarVDD` unplug across lock-screen/Winlogon sessions), and Windows SCM / macOS daemon recovery.
- **Unified Desktop Workspace**: Single-window top-tab workspace (Desktop, 3-tier full-speed File Transfer, Multi-Shell Terminal, Native SSH / SFTP, Camera), edge-docked Host Security Drawer (`--cm`) with Sunrise Aura, automatic **Win ↔ macOS `Ctrl ↔ Command` + reverse scroll** linkage, **in-place auto-updater**, and **6 languages** (`EN / 简体中文 / 繁體中文 / 日本語 / 한국어 / ES`).

</details>

<details>
<summary><strong>📂 Complete Crate &amp; Module Directory (13 Modules)</strong></summary>

<br />

| Module | Path | Version | ABI / Proto | Role |
| :--- | :--- | :---: | :---: | :--- |
| **SolunarDesk Client** | `Cargo.toml` / `flutter/pubspec.yaml` | `1.0.1` *(base `1.5.5`)* | — | Desktop Host &amp; Viewer (Windows x64 Portable/MSIX/Installer, macOS arm64) |
| **solunar-hwcodec** | [`crates/solunar-hwcodec`](crates/solunar-hwcodec/README.md) | `1.2.0` | — | Native 3-vendor Windows D3D11 zero-copy encode/decode, 10-bit 4:4:4 &amp; macOS native `VT_ZC` encode/decode |
| **solunar-phase** | [`crates/solunar-phase`](crates/solunar-phase/README.md) | `2.0.0` | `Phase API v2` | Split end-to-end convex perceptual optimizer, `SessionLinkLearner`, C-ABI pacer &amp; `phase-sim` |
| **solunar-pulse** | [`crates/solunar-pulse`](crates/solunar-pulse/README.md) | `2.0.1` | `ABI v4 / SLNP v2.0` | Default pure-Rust PQC (`X25519+ML-KEM-768`) 4-lane transport &amp; 4 Hz congestion engine |
| **SolunarCanvas** | [`flutter/lib/solunar/canvas`](flutter/lib/solunar/canvas/README.md) | `1.0.1` | — | Physical-space multi-display orchestrator, per-window direct scanout &amp; UV-crop planner |
| **SolunarVDD** | [`drivers/solunar_vdd`](drivers/solunar_vdd/README.md) | `0.6.11.0` | `IddCx 1.10+` | Built-in Windows HDR10 virtual display driver (arbitrary custom Hz, 90° rotation, HW cursor) |
| **scrap** | `libs/scrap` | `0.5.3` | — | Cross-platform screen capture (`DXGI` / `ScreenCaptureKit`), capability discovery &amp; hot `force_idr` |
| **solunar-protocol** | `crates/solunar-protocol` | `0.3.0` | `ABI v4 / Proto v1` | Shared wire constants (`OptionMessage`, `TestDelay`, `LANE_INPUT` rumble/gyro) &amp; C-ABI v4 vtable |
| **solunar-transport** | `crates/solunar-transport` | `0.6.2` | `ABI v4` | Multi-egress NAT punch, Proxy TUN bypass (`172.18/19` + delayed TCP fallback), C-ABI v4 loader |
| **hbb_common** | `libs/hbb_common` | `0.1.2` | — | Shared configuration store, protobuf schema, logging, and runtime utilities |
| **solunar-net-plugin** | `crates/solunar-net-plugin` | `0.6.1` | `ABI v4` | Optional hot-swappable Hybrid KCP + dual-lane adaptive plugin |
| **solunar-net-rustdesk** | `crates/solunar-net-rustdesk` | `0.5.1` | `ABI v4` | Optional hot-swappable upstream RustDesk-compatible KCP plugin |
| **solunar-server** | [`crates/solunar-server`](crates/solunar-server) · [`deploy/README.md`](deploy/README.md) | `2.0.2` | `Signal v2 / Relay v2` | Standalone static Linux server (Signal v2, Relay v2, STUN) + interactive POSIX installer |

</details>

---

<h2 id="benchmarks">📊 Benchmarks</h2>

| Solunar Pulse (`SLNP`) vs. Direct TCP (LAN &amp; Dual-Wi-Fi) | Solunar-Phase 2.0 Interactive Tail Latency (p95) |
| :---: | :---: |
| ![Real-World Transport Benchmark](docs/charts/benchmark-real-world.svg) | ![Phase 2.0 Interactive p95 Latency](docs/charts/phase-interactive-p95.svg) |

<details>
<summary><strong>📈 More Charts &amp; Full Reproducible Benchmark Reports</strong></summary>

<br />

| Input Control Latency p95 (Controlled Impairment) | Solunar-Phase 2.0 Media Cadence Continuity (VSync Miss %) |
| :---: | :---: |
| ![Input Control Latency p95](docs/charts/benchmark-latency.svg) | ![Phase 2.0 Media Smoothness](docs/charts/phase-media-smoothness.svg) |

- **Live Dual-Wi-Fi `SLNP v2.0 PQC` (`475.7 fps` / `2.13 GPix/s`) + Sanitized Capture Log**: [`crates/solunar-hwcodec/README.md`](crates/solunar-hwcodec/README.md)
- **13-Scenario `phase-sim` Monte Carlo Tables, Queue Charts &amp; 480 Hz CPU Overhead**: [`crates/solunar-phase/README.md`](crates/solunar-phase/README.md)
- **Full Transport Tables, Retransmit/FEC Overhead &amp; WMM QoS Charts**: [`crates/solunar-pulse/README.md`](crates/solunar-pulse/README.md) · [`docs/TRANSPORT_BENCHMARK.md`](docs/TRANSPORT_BENCHMARK.md)

</details>

---

<h2 id="roadmap">🗺️ Roadmap</h2>

| Milestone | Scope | Status |
| :--- | :--- | :---: |
| **v1.0.1** | WAN direct connection &amp; parallel Relay v2 fallback stability, strict TUN bypass refinements, audio/video &amp; input fixes, restored remote-configuration guard, Windows installer port-conflict fix, and unified WSS `solunar-server v2` installer | 🟢 Current |
| **v1.x** | Modern Linux desktop streaming (PipeWire / Wayland / DMA-BUF) · Mac App Store release &amp; unified `SolunarVDD` on Microsoft Store | 🔵 Planned |
| **v2.0+** | Open C-ABI v4 network kernel plugin SDK &amp; public transport benchmark sandbox | ⚪ Future |

<details>
<summary><strong>📜 Completed Milestones History (v0.1 – v1.0.0)</strong></summary>

<br />

| Milestone | Scope |
| :--- | :--- |
| **v1.0.0** | Protocol v2 (zero-knowledge Signal v2 + Ed25519 TOFU, fail-closed PQC, BYOR Relay v2, STUN, MBB), `solunar-hwcodec v1.2.0` (10-bit 4:4:4 NVENC/NVDEC, decoupled macOS `VTDecompressionSession` zero-copy, `FP16 → PQ10`), Full-Stack Bypass-TUN + TLS 1.3 ECH, Native SSH/SFTP, and static `solunar-server v2` |
| **v0.7.0** | **Solunar-Phase 2.0 (`2.0.0`)** split convex frame-to-eye optimizer, online weak-Wi-Fi/AWDL learner, Smith-Predictor VSync PLL, 4 scene presets; default **NIST FIPS 203 `X25519 + ML-KEM-768`** PQC E2E encryption in `Solunar Pulse v1.8.0`; lock-free SPSC audio (`ringbuf 0.3`) &amp; session-scoped host mute |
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

<h2 id="license">📄 License &amp; Attribution</h2>

- **License**: Distributed under the **GNU Affero General Public License v3.0 (`AGPL-3.0-only`)**. See [`LICENSE`](LICENSE) and [`PRIVACY.md`](PRIVACY.md).
- **Upstream Attribution**: Originally forked from **RustDesk 1.5.4**, with `SolunarVDD` forked from **SudoVDA** — huge thanks to both teams and the open-source community.

<div align="center">
  <sub>🌙 Copyright © 2026 SolunarDesk Contributors · Engineered for modern 64-bit desktops.</sub>
</div>
