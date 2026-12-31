# `SolunarVDD` (`v0.6.11.0`)

Windows User-Mode Indirect Display Driver (**UMDF 2.25 / `IddCx 1.10+`**) for **SolunarDesk**, derived from [SudoMaker/SudoVDA](https://github.com/SudoMaker/SudoVDA) (`MIT / CC0`) and the Microsoft Indirect Display Driver Sample.

> **Module Boundaries &amp; Linkage**:
> - For cross-platform physical-space multi-display arrangement, Z-order zero-overdraw compositing, and the Windows driver comparison (`SolunarVDD` vs. `SudoVDA` vs. Amyuni), see [**`solunar-canvas`**](../../flutter/lib/solunar/canvas/README.md).
> - For D3D11 zero-copy capture/encode, D3DKMT IDD proxy adapter filtering, and real-world throughput benchmarks recorded on a `SolunarVDD` virtual display (`3840×2400 @ 230.9 fps` / `2560×1600 @ 475.7 fps` 10-bit HDR10 over Dual Wi-Fi), see [**`solunar-hwcodec`**](../../crates/solunar-hwcodec/README.md).

---

## 1. Architecture &amp; Capabilities

- **Native `IddCx 1.10` 10-Bit PQ HDR10 &amp; `FP16` Swapchain**: Advertises `IDDCX_ADAPTER_FLAGS_CAN_PROCESS_FP16` and `IDDCX_TARGET_CAPS_HIGH_COLOR_SPACE | IDDCX_TARGET_CAPS_WIDE_COLOR_SPACE` on Windows 11 24H2+ (automatically falling back to standard SDR `IddCx` callbacks on older Windows 10/11 builds).
- **Dynamic 256-Byte CTA-861 HDR10 EDID (`SolunarVDD/edid.h`)**: Injects per-monitor serial number, 13-byte product name (`SolunarVDD`), and recalculated EDID checksum on top of a CEA-861 HDR Static Metadata Data Block (`BT.2020 / PQ`).
- **Hardware Cursor Plane Separation**: Configures a dedicated `64×64` hardware cursor plane (`IDDCX_XOR_CURSOR_SUPPORT_FULL` + alpha cursor) via `IddCxMonitorSetupHardwareCursor`, allowing SolunarDesk to separate or composite host cursors cleanly.
- **Explicit GPU LUID Binding &amp; Multi-Monitor**: Supports up to `10` concurrent virtual monitors (configurable via registry) and binds the D3D11 swapchain render adapter explicitly via `IOCTL_SET_RENDER_ADAPTER` (`IddCxAdapterSetRenderAdapter`).
- **Built-In Host Watchdog &amp; Hardened Disconnect Cleanup**: A background watchdog thread (default `3 s` timeout, reset on any non-query IOCTL) automatically calls `IddCxMonitorDeparture` for all virtual monitors if the host service exits unexpectedly. On the host side, SolunarDesk reinforces this with a `force_all` unplug path across lock-screen/Winlogon sessions, 5-attempt IOCTL removal retries, and a 0-remote-session watchdog reset to prevent orphaned ghost displays.
- **Zero-Conflict Coexistence with Apollo / `SudoVDA`**: Uses completely isolated Windows device identifiers so `SolunarVDD` never collides with an existing `SudoVDA` or Apollo installation:

| Identifier | Value |
| :--- | :--- |
| **Hardware ID** | `root\solunardesk\solunarvdd` |
| **Interface GUID** | `{7c9b3a41-6e2d-4f88-9b5a-2c4e8d1a90f3}` |
| **Display Class GUID** | `{4d36e968-e325-11ce-bfc1-08002be10318}` |
| **DeviceGroupId** | `SolunarVDDGroup` |
| **Registry Path** | `HKLM\SOFTWARE\SolunarDesk\SolunarVDD` |
| **Protocol Version** | `0.2.1` (`VDAProtocolVersion`) |

---

## 2. Arbitrary Custom Modes &amp; Built-In Presets (`SolunarVDD/Driver.cpp`)

**No hard refresh-rate ceiling**: Via `IOCTL_ADD_VIRTUAL_DISPLAY`, `SolunarVDD` accepts **any custom `(Width, Height, RefreshRate)`** (e.g. `360 Hz`, `480 Hz`, or non-standard rates — bounded only by Windows DWM/IddCx and GPU throughput, with `2560×1600 @ 480 Hz` verified live in `solunar-hwcodec`), and automatically synthesizes `50%`, `75%`, `100%`, `125%`, and `150%` scaled resolutions at `1×` and `2×` the requested refresh rate.

In addition to arbitrary IOCTL-requested modes, `s_DefaultModes[]` provides curated built-in presets for `SolunarCanvas`:

| Category | Built-In Default Presets (`s_DefaultModes`) | Default Preset Refresh Rates *(arbitrary rates supported via IOCTL)* |
| :--- | :--- | :--- |
| **Standard 4:3 / 16:9** | `800×600`, `1280×720`, `1366×768`, `1920×1080`, `2560×1440`, `3840×2160` | `30`, `59.94`, `60`, `72`, `90`, `120`, `144`, `240 Hz` |
| **16:10 Retina / Laptop** | `1920×1200`, `2560×1600`, `2880×1800`, `3840×2400` | `60`, `120`, `144`, `240 Hz` |
| **Ultrawide (21:9 / 32:9)** | `2560×1080`, `3440×1440`, `3840×1600`, `5120×1440` | `60`, `120`, `144 Hz` |
| **Native Portrait (9:16 / 10:16)** | `1080×1920`, `1200×1920`, `1440×2560`, `1600×2560`, `2160×3840` | `60`, `120`, `144 Hz` |

---

## 3. IOCTL Protocol Reference (`Common/Include/solunarvdd-ioctl.h`)

All IOCTLs use `FILE_DEVICE_UNKNOWN`, `METHOD_BUFFERED`, `FILE_ANY_ACCESS`:

| IOCTL | Function Code | Input Struct | Output Struct | Behavior |
| :--- | :---: | :--- | :--- | :--- |
| `IOCTL_ADD_VIRTUAL_DISPLAY` | `0x800` | `VIRTUAL_DISPLAY_ADD_PARAMS` (`Width`, `Height`, `RefreshRate`, `MonitorGuid`, `DeviceName[14]`, `SerialNumber[14]`) | `VIRTUAL_DISPLAY_ADD_OUT` (`AdapterLuid`, `TargetId`) | Idempotently creates (or returns existing) virtual monitor for `MonitorGuid` with dynamic EDID and preferred mode |
| `IOCTL_REMOVE_VIRTUAL_DISPLAY` | `0x801` | `VIRTUAL_DISPLAY_REMOVE_PARAMS` (`MonitorGuid`) | — | Triggers `IddCxMonitorDeparture` and returns connector slot to free pool |
| `IOCTL_SET_RENDER_ADAPTER` | `0x802` | `VIRTUAL_DISPLAY_SET_RENDER_ADAPTER_PARAMS` (`AdapterLuid`) | — | Rebinds `IddCxAdapterSetRenderAdapter` to target physical DXGI GPU LUID |
| `IOCTL_GET_WATCHDOG` | `0x803` | — | `VIRTUAL_DISPLAY_GET_WATCHDOG_OUT` (`Timeout`, `Countdown`) | Reads watchdog timeout and remaining countdown (does not reset countdown) |
| `IOCTL_DRIVER_PING` | `0x888` | — | — | Lightweight keepalive ping (resets watchdog countdown) |
| `IOCTL_GET_PROTOCOL_VERSION` | `0x8FF` | — | `VIRTUAL_DISPLAY_GET_PROTOCOL_VERSION_OUT` (`Major`, `Minor`, `Incremental`, `TestBuild`) | Returns `VDAProtocolVersion` (`0.2.1`) |

---

## 4. Registry Configuration (`HKLM\SOFTWARE\SolunarDesk\SolunarVDD`)

Read once at `DriverEntry` (`LoadSettings()` in `SolunarVDD/Driver.cpp`):

| Value Name | Type | Default | Description |
| :--- | :---: | :---: | :--- |
| `gpuName` | `REG_SZ` | *(auto)* | Optional substring matched against DXGI adapters via `AdapterOption::selectGPU()` to pin the initial render GPU |
| `maxMonitors` | `REG_DWORD` | `10` | Maximum concurrent virtual display connectors exposed by the adapter |
| `watchdog` | `REG_DWORD` | `3` | Watchdog timeout in seconds (`0` disables automatic disconnect on idle) |
| `sdrBits` | `REG_DWORD` | `8` | SDR bits per color component (`10` switches `SDRBITS` to `IDDCX_BITS_PER_COMPONENT_10`) |
| `hdrBits` | `REG_DWORD` | `10` | HDR bits per color component (`12` switches `HDRBITS` to `IDDCX_BITS_PER_COMPONENT_12`) |
| `testMode` | `REG_DWORD` | `0` | When non-zero, auto-spawns a `1920×1080 @ 120 Hz` test monitor (`SolunarVDD #0`) on adapter init |

---

## 5. Build, Signing &amp; Distribution

### Build Requirements (Windows `x64` / `ARM64`)

Requires **Visual Studio 2022 Build Tools** and **Windows Driver Kit (WDK) `10.0.26100+`**:

```powershell
msbuild SolunarVDD.sln /p:Configuration=Release /p:Platform=x64
```

Or run the bundled packaging script [`build.ps1`](build.ps1).

### UMDF Signing &amp; Channel Split

Because `SolunarVDD` is a **user-mode (UMDF)** driver (`SolunarVDD.dll` hosted inside `WUDFHost.exe`) rather than a kernel-mode `.sys` driver, it is **not** blocked by Secure Boot KMCI:
- **GitHub One-Click Installer (`-install.exe`) &amp; Portable Builds**: Ship `SolunarVDD` with UAC-elevated `.cer` import (`LocalMachine\Root` + `LocalMachine\TrustedPublisher`) and silent `pnputil` / SetupAPI installation on stock Windows 10/11 with Secure Boot enabled.
- **Microsoft Store (`MSIX`) Builds**: Fall back to WHQL-signed Amyuni `usbmmidd_v2` for out-of-the-box Store / Smart App Control compatibility until `SolunarVDD` completes Microsoft Partner Center Attestation Signing (planned for `v1.x`).

---

## 6. Copyright, License &amp; Upstream Attribution

- **Copyright**:
  - Copyright © Microsoft Corporation *(Windows Indirect Display Driver Sample)*
  - Copyright © SudoMaker *(`SudoVDA`, MIT / CC0)*
  - Copyright © 2026 **SolunarDesk** (`ChuaKhunngan/SolunarDesk`) Contributors
- **License**: `SolunarVDD` is distributed under its standalone upstream-compatible [`LICENSE`](LICENSE) (`MIT / CC0` terms inherited from `SudoVDA` + Microsoft sample notice), distinct from the main application's `AGPL-3.0-only` license.
