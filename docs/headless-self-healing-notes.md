# Windows Headless & Multi-GPU Self-Healing — Field Lab Notes (Post-v0.6.11)

> **Status**: Recorded from real-world remote testing on `v0.6.10` (`2026-12-22`). Deferred until after `v0.6.11` ships; the test host remains available for follow-up validation.

## 1. Test Host Environment (100% Reproducible)

- **OS**: Windows 11 24H2 (Build `26100.8328`, Traditional Chinese)
- **GPUs**:
  - `NVIDIA GeForce RTX 4090` (Driver `32.0.16.1088`)
  - `Intel(R) UHD Graphics 770` (Driver `32.0.101.7085`)
- **Physical Monitors**: **0** (`WmiMonitorBasicDisplayParams Count = 0`, headless host)
- **Virtual Display Adapters Coexisting**:
  - `OrayIddDriver Device` (`17.50.19.949`, Sunlogin / 向日葵)
  - `GameViewer Virtual Display Adapter` (`15.6.5.199`, NetEase UU 远程)
  - `SolunarDesk Virtual Display Adapter` (`0.6.10.1`, SolunarVDD)
- **Third-Party GPU Hooks**: None verified (`solunardesk.exe` loaded only system DLLs + SogouInput IME).

## 2. Observed Symptoms & Root-Cause Evidence

1. **Blank White Installer & Main Window (`#FFFFFF` + Transparent Resize)**
   - Double-clicking `solunardesk-0.6.10-x86_64-install.exe` (and launching the installed main app) displays a borderless 800×600 pure-white window.
   - Flutter Dart logic and hit-testing are **100% alive** (blind-clicking the "Install" button coordinates successfully installed SolunarDesk).
   - Dragging the window border resizes the parent Win32 HWND: the **newly expanded area is transparent** (due to `backgroundColor: Colors.transparent` DWM composition in `getHiddenTitleBarWindowOptions()`), while the original area stays frozen solid white.
   - Even connecting via SolunarDesk itself (bypassing Sunlogin capture) still shows the blank window, proving DWM/DirectComposition never received a presented Flutter frame under `OrayIddDriver`.
   - Forcing either RTX 4090 or Intel UHD 770 in Windows Graphics Settings did **not** resolve the blank window while `OrayIddDriver` owned the desktop.

2. **Additional UI / Display Quirks Under Third-Party Virtual Display**
   - Main window frequently cannot be dragged when controlled via third-party remote tools.
   - Fallback third-party virtual display (`monitor0`) disables manual resolution presets in Display Panel (only Adaptive Resolution works).

3. **Severe Capture & Encode Degradation Under `OrayIddDriver`**
   - Under `OrayIddDriver`: **Capture `60+ ms`**, **Encode `20+ ms`** (still showing H.265).
   - Verified verbatim in host service log (`C:\Windows\ServiceProfiles\LocalService\AppData\Roaming\SolunarDesk\log\`):
     ```text
     [src\server\video_service.rs:1125] No image, fall back to gdi
     [libs\scrap\src\common\vram.rs:449] display monitor0 is in GDI fallback; skipping VRAM for it only
     [libs\scrap\src\common\codec.rs:145] new encoder: HWRAM(HwRamEncoderConfig { name: "hevc_qsv", width: 1920, height: 1080, ... })
     ```
   - Root cause: `OrayIddDriver` fails DXGI Desktop Duplication → host falls back to CPU GDI capture (`60+ ms`) → skips D3D11 VRAM zero-copy → falls back to `HWRAM` and selects `hevc_qsv` (Intel UHD 770) instead of `hevc_nvenc` (RTX 4090), yielding `20+ ms` encode latency.

4. **Immediate Recovery via `SolunarVDD` & Topology Takeover Cycle**
   - Simply installing the `SolunarVDD` driver does not heal the desktop because 0 virtual monitors are plugged in yet.
   - Clicking **Create Virtual Display** in the floating display dropdown triggers `IddCxMonitorArrival` with a compliant modern IddCx 1.10 display:
     - Blank white UI immediately renders normally (and stays normal across SolunarDesk disconnect/reconnect while the virtual monitor remains active).
     - Capture and encode immediately drop from `60+ / 20+ ms` down to `~10+ / ~10+ ms` (DXGI restored; remaining ~10 ms likely due to SolunarVDD/encoder still binding to UHD 770 `hevc_qsv` instead of RTX 4090 `hevc_nvenc`).
   - Quitting SolunarDesk and reconnecting via Sunlogin hands the desktop back to `OrayIddDriver`, immediately re-triggering the blank white window until `SolunarVDD` is activated again.

## 3. Target Post-v0.6.11 Self-Healing Architecture

**Core Principle**: SolunarDesk must not depend on external remote tools or host display hygiene; on startup and session connect, it should self-heal its own display, GPU, and UI pipeline automatically.

1. **Bind `SolunarVDD` to the Best Discrete GPU (`IddCxAdapterSetRenderAdapter`)**
   - Enumerate DXGI adapters and score them (discrete GPU > iGPU: NVIDIA NVENC > AMD AMF > Intel Arc > integrated QSV, tie-breaking by dedicated VRAM size).
   - Pass the winning GPU's LUID into `SolunarVDD` (`IddCxAdapterSetRenderAdapter`) so virtual displays render directly on e.g. RTX 4090, keeping DXGI capture and D3D11 VRAM zero-copy `hevc_nvenc` inside the same GPU's VRAM.

2. **Prefer Best Discrete GPU in Encoder Selection (`VRAM` & `HWRAM`)**
   - Rank hardware encoders by discrete GPU capability (`nvenc` / `amf` ahead of integrated `qsv`) when multiple adapters are present, preventing an idle UHD 770 from shadowing an RTX 4090.

3. **Automatic Headless / GDI-Fallback Self-Healing**
   - On host startup or incoming session connect, detect when the host has **0 physical monitors** or when the active display degrades into **GDI fallback** / legacy third-party IDD.
   - Automatically activate/restore a `SolunarVDD` virtual display so UI rendering, dragging, resolution selection, and DXGI VRAM zero-copy all recover without manual intervention.

4. **Eliminate Unnecessary Transparent DWM Composition on Windows UI**
   - Remove `backgroundColor: Colors.transparent` from Windows installer (`InstallPage`) and main window (`runMainApp`), keeping transparent composition strictly for the edge-docked `--cm` aura drawer.
   - Optionally register `GpuPreference=2;` (High Performance GPU) in `HKCU\Software\Microsoft\DirectX\UserGpuPreferences` during installation for `solunardesk.exe`.
