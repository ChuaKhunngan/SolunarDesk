#ifndef RUNNER_SOLUNAR_WIN_HDR_DIRECT_H_
#define RUNNER_SOLUNAR_WIN_HDR_DIRECT_H_

#include <cstdint>

#ifdef __cplusplus
extern "C" {
#endif

// Updates the active host HDR10 stream state and static mastering/content
// luminance metadata (MaxCLL / MaxFALL in nits) received from TestDelay.
__declspec(dllexport) void SolunarWinSetHdrMetadata(int active,
                                                    uint32_t max_cll,
                                                    uint32_t max_fall);

// Associates the active Viewer HWND with the DirectComposition HDR presenter.
__declspec(dllexport) void SolunarWinHdrSetTargetWindow(void* hwnd);

// Enables or disables fullscreen DirectComposition / DXGI Flip Model bypass.
__declspec(dllexport) void SolunarWinHdrSetFullscreen(int fullscreen);

// Attempts to present a decoded D3D11 VRAM texture (P010 / NV12 / BGRA /
// R10G10B10A2 / FP16) directly through DirectComposition + IDXGISwapChain4
// (DXGI_SWAP_EFFECT_FLIP_DISCARD + ALLOW_TEARING).
// Returns 1 if presented directly; returns 0 to fall back to Flutter's GPU
// texture renderer.
__declspec(dllexport) int SolunarWinHdrTryPresent(void* d3d11_tex,
                                                  float sharpness);

// Detaches the DirectComposition visual and releases all swap-chain / shader
// resources cleanly.
__declspec(dllexport) void SolunarWinHdrShutdown();

#ifdef __cplusplus
}
#endif

#endif  // RUNNER_SOLUNAR_WIN_HDR_DIRECT_H_
