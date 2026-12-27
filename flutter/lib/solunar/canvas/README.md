# `solunar-canvas` (`SolunarCanvas` v1.0.1)

Cross-platform **physical-space multi-display orchestrator** and **zero-overdraw free-layer compositor** for **SolunarDesk**.

Instead of forcing rigid "one-window-per-monitor" remote desktop layouts, `solunar-canvas` models your local monitors in **real-world millimeters (`mm`)**, lets you freely position, span, overlap, and Z-order remote physical and virtual displays across any combination of screens (`Win ↔ Win`, `Mac ↔ Mac`, `Win ↔ Mac`, `Mac ↔ Win`), and compiles exact zero-overdraw UV-cropped draw calls for native GPU direct scanout (**macOS `CAMetalLayer`** and **Windows `DirectComposition` / `IDXGISwapChain4`**).

<div align="center">
  <img src="../../../../docs/screenshots/09-solunar-canvas.png" alt="SolunarCanvas — Physical-Space Multi-Display Arrangement, Z-Order Layering &amp; Virtual Display Studio" width="100%" />
  <br />
  <sub>📐 Physical-millimeter multi-display stage with cross-screen spanning, Z-order stacking, live virtual display presets &amp; 90° rotation, monitor calibration, and per-window native direct scanout.</sub>
</div>

---

## 1. Core Capabilities

- **Physical-Millimeter (`mm`) Spatial Stage &amp; Monitor Calibration**: Queries OS-authoritative EDID physical panel dimensions (`CGDisplayScreenSize` on macOS, `EnumDisplayMonitors` / `QueryDisplayConfig` on Windows) so mixed-DPI monitors (e.g., 14" MacBook Pro XDR + 27" 4K + 27" 2K) align seamlessly in physical space while every screen renders at its own native resolution, refresh rate, and HDR pipeline. Includes interactive diagonal-inch calibration and rigid non-overlapping monitor collision resolution.
- **Freeform Spanning, Overlapping &amp; Zero-Overdraw Z-Order Compositing**: Place remote displays anywhere on the physical wall — spanning one ultrawide display across two local monitors or stacking overlapping layers with explicit `zIndex` priority. `SolunarCanvasCompositor.compileMonitorPieces()` performs exact axis-aligned rectangle subtraction (`subject \ cut`) so every pixel on every local monitor is rendered **at most once** (zero GPU overdraw).
- **Occlusion-Aware Pointer Mapping &amp; Drag Continuity**: Maps local pointer coordinates to remote display pixels across cropped/spanned pieces with sub-pixel accuracy (`hitTestMonitorPoint`), and supports `lockedDisplayIndex` drag-lock projection so dragging a window or selection marquee started on a lower occluded layer continues smoothly across overlapping upper layers without jumping.
- **Per-Window Native Direct Scanout &amp; Independent Refresh-Rate Pacing**:
  - **macOS (`CanvasRenderBackend.metalDirect`)**: Per-`NSWindow` `CAMetalLayer` direct-out (`solunar/cv_texture` → `setDirectMetalOverlay`) with multi-layer `uvRect` cropping, `.rgba16Float` EDR (`edrExtendedLinear`), and independent per-screen `CVDisplayLink` pacing — a `120 Hz` ProMotion screen and a `60 Hz` external monitor never throttle each other.
  - **Windows (`CanvasRenderBackend.d3d11DirectComposition`)**: Per-`HWND` multi-piece DirectComposition + `IDXGISwapChain4` (`org.solunar.solunardesk/host` → `setDirectSurfaceOverlay`) with isolated D3D11 devices, shared `ID3D11Fence` synchronization, and per-monitor `hdr10Pq` / `autoTonemap` routing.
- **Encoder Envelope &amp; Automatic 2×2 Tile Packing**: Evaluates stitched canvas bounds against `CanvasEncoderConstraints` (`8192×4320` for HEVC/AV1, `4096×4096` for H.264) and automatically selects between direct `singleCanvasCrop` and `tilePackedCrop` (2×2 tile grid) when ultra-wide multi-monitor canvases exceed hardware encoder width ceilings (e.g., triple 4K `11520×2160`).
- **Built-In Live Virtual Display Studio (Windows &amp; macOS)**: Add, remove, resize, and rotate virtual displays directly from the SolunarCanvas bottom dock without leaving your session — powered natively by **`CGVirtualDisplay`** on macOS (Display P3 primaries + guarded EDR, curated 16:10 Retina / 16:9 / Ultrawide / Portrait modes, 90° rotation, up to 120 Hz ProMotion, and exact `CGDisplayMode` restoration on disconnect) and **`SolunarVDD v0.6.11.0`** on Windows (with WHQL-signed Amyuni `usbmmidd_v2` fallback in Microsoft Store MSIX builds).
- **Clean Fullscreen vs. Windowed Decoupling**: Exiting fullscreen or resetting (`resetToSingle()`) cleanly restores native 1:1 multi-monitor windows with zero residual overlay state.

---

## 2. Capability Matrix

### 2.1 SolunarCanvas vs. Traditional Multi-Monitor Remote Desktops

| Capability | 🏛️ Traditional Multi-Monitor Clients | ⚡ `solunar-canvas` (`v1.0.1`) |
| :--- | :--- | :--- |
| **Coordinate Space** | Logical pixels only (mixed-DPI screens misalign across bezels) | **Real-world millimeters (`mm`)** from OS EDID + interactive diagonal calibration |
| **Layout Model** | Rigid 1-window-per-monitor or single scaled desktop | **Freeform spanning, overlapping &amp; Z-order stacking** (`SolunarCanvasLayer`) |
| **Overlapping GPU Cost** | Full alpha-blended overdraw on every overlapping layer | **Zero-overdraw geometric culling** (`SolunarVisiblePiece`, each pixel drawn ≤ 1×) |
| **Mixed Refresh Rates (`120 Hz + 60 Hz`)** | Global compositor throttles entire session to lowest Hz | **Independent per-screen pacing** (`CVDisplayLink` per `NSWindow` / per-`HWND` DComp) + designated primary `FramePacer` |
| **Mixed HDR + SDR Monitors** | Single global SDR/HDR toggle; washes out SDR or clips HDR | **Per-surface `CanvasHdrMode`** (`edrExtendedLinear` / `hdr10Pq` / `autoTonemap` / `sdr`) |
| **Occluded Layer Dragging** | Pointer jumps to upper layer mid-drag | **Drag-lock projection (`lockedDisplayIndex`)** preserves continuous drag across overlapping layers |
| **Live Virtual Display Studio** | External scripts / OS Display Settings | **Built-in bottom dock** (`SolunarVDD` on Windows / `CGVirtualDisplay` on macOS): 16:9 / 16:10 / Ultrawide / Portrait presets &amp; **90° rotation** mid-session |

### 2.2 Windows Virtual Display Driver Comparison (`SolunarVDD` vs. `SudoVDA` vs. Amyuni)

On Windows hosts, `SolunarCanvas` ships with [**`SolunarVDD v0.6.11.0`**](../../../../drivers/solunar_vdd/README.md) (derived from upstream `SudoVDA` and tailored end-to-end for SolunarCanvas) while supporting WHQL-signed **Amyuni `usbmmidd_v2`** as the Microsoft Store MSIX fallback:

| Capability | ⚡ `SolunarVDD` (`v0.6.11.0`, Built-In) | 🔧 Upstream `SudoVDA` *(Origin)* | 🧩 Amyuni `usbmmidd_v2` *(MSIX Fallback)* |
| :--- | :--- | :--- | :--- |
| **Driver Architecture** | UMDF 2.25 / **`IddCx 1.10+`** *(forked from SudoVDA, isolated HWID/GUID/Registry — zero conflict with Apollo/SudoVDA)* | UMDF 2.25 / `IddCx 1.10+` *(open-source MIT/CC0 for Apollo/Sunshine)* | Third-party closed-source WHQL Indirect Display Driver |
| **10-Bit HDR10 / FP16** | ✅ **True 10-bit PQ HDR10** (CTA-861 static metadata EDID + `FP16` on Win11 24H2+) | ✅ `IddCx 1.10` HDR10 / `FP16` | ❌ 8-bit SDR only |
| **Hardware Cursor Separation** | ✅ Dedicated 64×64 alpha/XOR HW cursor plane | ✅ HW cursor plane | ⚠️ Basic / OS-managed |
| **Built-In Canvas Modes (16:10 / Ultrawide / Portrait)** | ✅ Built-in 16:10 (`3840×2400`, `2560×1600`), 21:9/32:9 (`3440×1440`, `5120×1440`), &amp; native Portrait (`1080×1920`–`2160×3840`) + 50–150% scale modes | ⚠️ Custom preferred mode via IOCTL *(no built-in SolunarCanvas ultrawide/portrait mode table)* | ⚠️ Fixed standard modes only |
| **Max Refresh Rate** | **Arbitrary custom Hz via IOCTL** *(no hard cap; `480 Hz` verified live; `30–240 Hz` static presets)* | **Arbitrary custom Hz via IOCTL** | Up to **60–120 Hz** *(fixed driver modes)* |
| **90° Rotation &amp; Canvas Linkage** | ✅ Live mid-session 90° rotation, 1-click CCD activation, &amp; zero-exposure Privacy Mode coexistence | ⚠️ Manual / host-app managed | ⚠️ Standard OS rotation only |
| **GPU Binding &amp; Multi-Monitor** | ✅ Up to 10 virtual monitors + explicit DXGI GPU LUID binding (`IOCTL_SET_RENDER_ADAPTER`) + `solunar-hwcodec` IDD proxy filtering | ✅ Explicit GPU LUID binding via registry / IOCTL | ⚠️ Up to 4 monitors; no explicit GPU LUID binding |
| **Watchdog &amp; Auto-Cleanup** | ✅ Built-in 3 s watchdog cleanly unplugs monitors on unexpected host exit | ✅ Built-in watchdog | ⚠️ Service/manual teardown |
| **Signing &amp; Distribution** | UMDF (Secure Boot compatible via UAC `.cer` install in GitHub Installer &amp; Portable; WHQL Attestation Signing planned `v0.7.x`) | UMDF (self-signed / manual or Apollo installer) | ✅ WHQL-signed out-of-the-box *(Microsoft Store MSIX / Smart App Control)* |

---

## 3. Module Architecture &amp; API Reference

| File | Responsibility &amp; Key Types |
| :--- | :--- |
| `solunar_canvas.dart` | Top-level `SolunarCanvas` (`ChangeNotifier`) singleton: local topology discovery (`refreshLocalTopology()`), primary pacer selection (`setPrimaryLocalDisplay()`), encoder-bound mode resolution (`resolveOptimalCropMode()`), and `CanvasPlan` compilation (`buildPlanFromMapping()`). |
| `canvas_topology.dart` | Versioned constants (`kSolunarCanvasName`, `kSolunarCanvasVersion = '1.0.1'`), platform/backend/HDR/color-space enums (`CanvasPlatform`, `CanvasRenderBackend`, `CanvasHdrMode`, `CanvasColorSpace`), `LocalPhysicalDisplay`, `RemoteDisplaySource`, `CanvasEncoderConstraints`, and `DisplayTopologySnapshot`. |
| `canvas_plan.dart` | Immutable orchestration contracts: `CanvasRenderMode` (`single`, `multiStream`, `singleCanvasCrop`, `tilePackedCrop`), normalized `CanvasUvRect`, per-monitor `CanvasSurfaceAssignment`, and `CanvasPlan`. |
| `canvas_backend.dart` | `CanvasRenderBackendAdapter` interface &amp; `MethodChannelCanvasBackend` bridging `solunar/displays` (`getDisplays`), macOS `solunar/cv_texture` (`setDirectMetalOverlay`), and Windows `org.solunar.solunardesk/host` (`setDirectSurfaceOverlay`). |
| `solunar_canvas_compositor.dart` | Pure-geometry physical-millimeter compositor (`SolunarCanvasCompositor`): EDID/diagonal `mm` layout (`computePhysicalViewports`), rigid monitor collision (`resolveNonOverlappingMonitorMove`), exact zero-overdraw rectangle subtraction (`subtractRect` / `compileMonitorPieces`), occlusion-aware pointer hit-test (`hitTestMonitorPoint`), and reverse cursor mapping (`remoteToMonitorNorm`). |

---

## 4. Copyright, License &amp; Attribution

- **Copyright &amp; License**: Copyright © 2026 **SolunarDesk** (`ChuaKhunngan/SolunarDesk`) Contributors. Distributed under the **GNU Affero General Public License v3.0 (`AGPL-3.0-only`)** — see the repository [`LICENCE`](../../../../LICENCE) for full terms.
- **Originality**: `solunar-canvas` (`flutter/lib/solunar/canvas/`) is an original module authored by **SolunarDesk Contributors (2026)**.
- **Related Virtual Display Drivers**: `SolunarVDD` (`drivers/solunar_vdd/`) is licensed separately under its upstream-compatible `LICENSE` (Microsoft IddSampleDriver + SudoMaker SudoVDA MIT/CC0 + SolunarDesk extensions); Amyuni `usbmmidd_v2` and Apple `CGVirtualDisplay` remain subject to their respective vendor terms.
