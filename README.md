<div align="center">
  <img src="res/128x128@2x.png" alt="SolunarDesk" width="108" height="108" />
  <h1>SolunarDesk</h1>
  <p><strong>Aggressive P2P NAT Traversal · Dedicated Input Lane · Hot-Swappable Network Kernel</strong></p>

  <p>
    <img src="https://img.shields.io/badge/STATUS-UNDER%20CONSTRUCTION-f59e0b?style=for-the-badge&logo=hardhat&logoColor=white" alt="Under Construction" />
    <img src="https://img.shields.io/badge/LICENSE-AGPL--3.0-7c5df0?style=for-the-badge" alt="AGPL-3.0" />
    <img src="https://img.shields.io/badge/PLATFORMS-Windows%20%7C%20macOS%20%7C%20Linux%20Server-3b82f6?style=for-the-badge" alt="Platforms" />
  </p>
</div>

> [!WARNING]
> **🚧 WORK IN PROGRESS — UNDER ACTIVE CONSTRUCTION 🚧**
>
> SolunarDesk is currently in early active development. UI controls, wire protocols, configuration layouts, and builds are changing rapidly and are **not yet ready for production use**.

---

**SolunarDesk** (*Sun + Lunar*) is an open-source, self-hosted remote desktop client and signaling server focused on **aggressive P2P NAT traversal**, **dedicated low-latency input**, a **hot-swappable network kernel**, and **high-framerate desktop streaming**.

This project is an independent fork derived from [RustDesk](https://github.com/rustdesk/rustdesk) (`v1.5.4`, commit `3996bcf`) and [rustdesk-server](https://github.com/rustdesk/rustdesk-server) (commit `691a45e8`). SolunarDesk ships with **no hardcoded upstream RustDesk public servers** — you bring your own self-hosted `solunar-signal` server.

## ✨ Current Status & Highlights

- **Aggressive P2P Hole-Punching & Dedicated Input Lane**: Improved direct UDP/TCP NAT traversal paired with a dedicated encrypted input channel so keyboard and mouse events do not contend with video frames.
- **Modular, Hot-Swappable Network Kernel**:
  - `crates/soluna-protocol`: Shared wire protocol & C-ABI v1 contract (`SolunaNetPluginV1`) between client and server.
  - `crates/soluna-transport`: Standalone pure-network transport crate (`direct_p2p`, `rendezvous_ports`, `kcp_stream`, `input_lane`) with fast local unit testing.
  - `crates/soluna-net-plugin`: Independently compiled dynamic library (`libsoluna_net.{dylib,so}` / `soluna_net.dll`) with safe runtime fallback to the builtin transport.
- **Modernized Flutter Desktop UI**: Redesigned Lunar (dark) / Solar (light) interface with a minimal home view, one-click **Auto Mode**, and full advanced settings. Unfinished controls are explicitly badged in the UI.
- **Decoupled Runtime Identity**: Independent app name, config directory, Windows service (`SolunarDesk`), macOS bundle (`com.solunardesk.SolunarDesk`), and signaling server (`solunar-signal`).

## 🖥️ Target Platforms

SolunarDesk targets modern 64-bit operating systems:
- **Host (Controlled)**: Windows 10/11 (`x86_64`)
- **Client (Controller)**: Windows 10/11 (`x86_64`) and macOS 14+ (`Apple Silicon / arm64`)
- **Signaling Server**: Linux (`x86_64-unknown-linux-musl` static binary)

Legacy 32-bit Windows (`i686` / Sciter), Windows 7/8, and Intel `x86_64` macOS are intentionally dropped. Linux desktop and mobile builds are deferred until the Windows/macOS core stabilizes.

## 🗺️ Roadmap

- [x] Aggressive P2P hole-punching + dedicated input lane
- [x] Decoupled runtime identity & self-hosted `solunar-signal` server
- [x] Modular network kernel (`soluna-protocol`, `soluna-transport`, `soluna-net-plugin`)
- [x] Redesigned Flutter desktop shell with Rust FFI settings integration
- [ ] Single-binary unified server (merging relay fallback into `solunar-signal`)
- [ ] GPU zero-copy capture & Moonlight-style low-latency streaming pipeline (VFR/CFR, HDR10)
- [ ] Improved transport congestion control for lossy / high-jitter links

## 🛠️ Building

All CI workflows are manually triggered (`workflow_dispatch`) in GitHub Actions:
- **Build Desktop Client (SolunarDesk)** (`.github/workflows/solunar-desktop-build.yml`) — Windows & macOS desktop clients
- **Build Net Kernel (soluna-net-plugin)** (`.github/workflows/solunar-net-kernel-build.yml`) — Standalone hot-swappable transport plugins
- **Build Server (solunar-signal)** (`.github/workflows/solunar-server-build.yml`) — Static Linux `musl` P2P signaling server

For lightweight local verification of the protocol and transport crates:

```bash
cargo test -p soluna-protocol -p soluna-transport
```

## 📄 License

SolunarDesk is licensed under the **GNU Affero General Public License v3.0 (AGPL-3.0)**, inheriting the license of upstream RustDesk. See [LICENCE](LICENCE) for details.
