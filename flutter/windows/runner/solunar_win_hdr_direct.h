#ifndef RUNNER_SOLUNAR_WIN_HDR_DIRECT_H_
#define RUNNER_SOLUNAR_WIN_HDR_DIRECT_H_

#include <cstdint>

// Custom message posted from worker threads to the Flutter UI thread to apply
// underlay HWND visibility/Z-order and host DWM transparency without blocking
// or holding DirectComposition locks.
#define SOLUNAR_WM_DIRECT_SYNC (0x8000u + 0x412u)

#ifdef __cplusplus
extern "C" {
#endif

// Describes one non-overlapping video piece to composite directly into an
// HWND's DirectComposition swap chain (matching macOS Multi-Piece Direct Metal).
struct SolunarWinDirectPiece {
  int64_t texture_id;
  float dst_x;  // Normalized [0..1] destination X in HWND client area.
  float dst_y;  // Normalized [0..1] destination Y in HWND client area.
  float dst_w;  // Normalized [0..1] destination width in HWND client area.
  float dst_h;  // Normalized [0..1] destination height in HWND client area.
  float uv_x;   // Normalized [0..1] source UV left.
  float uv_y;   // Normalized [0..1] source UV top.
  float uv_w;   // Normalized [0..1] source UV width.
  float uv_h;   // Normalized [0..1] source UV height.
};

// Updates the active host HDR10 stream state and static mastering/content
// luminance metadata (MaxCLL / MaxFALL in nits) received from TestDelay.
__declspec(dllexport) void SolunarWinSetHdrMetadata(int active,
                                                    uint32_t max_cll,
                                                    uint32_t max_fall);

// Legacy single-window target / fullscreen hooks (retained for symbol
// compatibility with existing callers).
__declspec(dllexport) void SolunarWinHdrSetTargetWindow(void* hwnd);
__declspec(dllexport) void SolunarWinHdrSetFullscreen(int fullscreen);

// Registers / unregisters the mapping between a Flutter GPU textureId and the
// native D3D11 output_ptr passed into SolunarWinSubmitTexture.
__declspec(dllexport) void SolunarWinDirectRegisterTexture(int64_t texture_id,
                                                           void* output_ptr);
__declspec(dllexport) void SolunarWinDirectUnregisterTexture(
    int64_t texture_id);
__declspec(dllexport) void SolunarWinDirectUnregisterOutput(void* output_ptr);

// Configures per-HWND multi-piece DirectComposition direct scanout (fullscreen
// SDR, HDR10, single-display, multi-display, or SolunarCanvas free-layer
// cropped compositions). Returns 1 if active, 0 otherwise.
__declspec(dllexport) int SolunarWinDirectSetPieces(
    void* hwnd,
    const SolunarWinDirectPiece* pieces,
    int count,
    float sharpness);

// Disables DirectComposition direct scanout for a specific HWND (e.g. when
// exiting fullscreen back to Windowed Mode or closing a secondary window).
__declspec(dllexport) void SolunarWinDirectClearHwnd(void* hwnd);

// Updates the global CAS sharpness used by active DirectComposition presenters.
__declspec(dllexport) void SolunarWinDirectSetSharpness(float sharpness);

// Submits a decoded D3D11 VRAM texture for output_ptr. Caches the latest
// texture handle and presents every fullscreen HWND whose active piece list
// references output_ptr. Returns 1 if DirectComposition handled presentation
// (bypassing Flutter's GPU texture delivery), or 0 to deliver to Flutter.
__declspec(dllexport) int SolunarWinDirectSubmitFrame(void* output_ptr,
                                                      void* d3d11_tex,
                                                      float sharpness);

// Fence-synchronized variant of SolunarWinDirectSubmitFrame: when fence_handle
// is a shared ID3D11Fence NT handle signaled by the producer's D3D11 device
// after CopyResource, the private DirectComposition device issues a GPU-side
// ID3D11DeviceContext4::Wait(fence, fence_value) before sampling the texture
// (zero CPU stall, deterministic cross-device ordering).
__declspec(dllexport) int SolunarWinDirectSubmitFrameEx(void* output_ptr,
                                                        void* d3d11_tex,
                                                        void* fence_handle,
                                                        uint64_t fence_id,
                                                        uint64_t fence_value,
                                                        float sharpness);

// Batch-friendly split of SolunarWinDirectSubmitFrame for multi-display VSync
// ticks: SolunarWinDirectUpdateTexture caches the latest texture and marks
// referencing HWNDs dirty (returning 1 if handled by DirectComposition, 0
// otherwise), then SolunarWinDirectPresentDirty composites & presents each
// dirty HWND exactly once.
__declspec(dllexport) int SolunarWinDirectUpdateTexture(void* output_ptr,
                                                        void* d3d11_tex);
__declspec(dllexport) int SolunarWinDirectUpdateTextureEx(void* output_ptr,
                                                          void* d3d11_tex,
                                                          void* fence_handle,
                                                          uint64_t fence_id,
                                                          uint64_t fence_value);
__declspec(dllexport) void SolunarWinDirectPresentDirty(float sharpness);

// Legacy single-texture entry point (kept for ABI compatibility).
__declspec(dllexport) int SolunarWinHdrTryPresent(void* d3d11_tex,
                                                  float sharpness);

// Returns 1 if the DirectComposition visual is currently attached to hwnd.
__declspec(dllexport) int SolunarWinHdrIsActiveForHwnd(void* hwnd);

// Returns 1 if any active DirectComposition presenter is currently bound to
// output_ptr (used by the Frame Pacer to skip pre-CAS before direct scanout).
__declspec(dllexport) int SolunarWinDirectHasActiveTargetForOutput(
    void* output_ptr);

// Synchronizes the dedicated DirectComposition underlay HWND's screen rect,
// Z-order (strictly behind hwnd), and visibility when hwnd moves/resizes/hides.
__declspec(dllexport) void SolunarWinDirectSyncWindowPos(void* hwnd);

// Returns 1 if the remote host stream is currently signaling HDR10 metadata.
__declspec(dllexport) int SolunarWinHdrIsStreamActive();

// Detaches all DirectComposition visuals and releases all swap-chain / shader
// resources cleanly.
__declspec(dllexport) void SolunarWinHdrShutdown();

#ifdef __cplusplus
}
#endif

#endif  // RUNNER_SOLUNAR_WIN_HDR_DIRECT_H_
