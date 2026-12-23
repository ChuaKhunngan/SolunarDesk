#ifndef RUNNER_SOLUNAR_WIN_PACER_H_
#define RUNNER_SOLUNAR_WIN_PACER_H_

#ifdef __cplusplus
extern "C" {
#endif

typedef void (*SolunarWinDeliverTextureFn)(void* output_ptr, void* d3d11_tex);

// Enables or disables the Windows adaptive VSync frame pacer (default: 1).
// When disabled, queued frames are flushed and subsequent submissions bypass
// the pacer with zero buffering overhead.
__declspec(dllexport) void SolunarWinSetFramePacing(int enabled);

// Returns 1 if the Windows adaptive VSync frame pacer is currently enabled.
__declspec(dllexport) int SolunarWinGetFramePacing();

// Associates the active Viewer HWND so the pacer tracks the exact monitor's
// refresh rate (60/120/144/240/360/480Hz) and DXGI output.
__declspec(dllexport) void SolunarWinSetTargetWindow(void* hwnd);

// Hints whether the active remote session is in fullscreen mode (1) or
// windowed mode (0). Fullscreen mode locks directly to IDXGIOutput::WaitForVBlank
// on the target monitor; windowed mode locks to DwmFlush().
__declspec(dllexport) void SolunarWinSetFullscreenMode(int fullscreen);

// Submits a decoded D3D11 VRAM texture (ID3D11Texture2D*) for optional 1-pass
// FidelityFX CAS sharpening and adaptive VSync-locked delivery to deliver_fn.
__declspec(dllexport) void SolunarWinSubmitTexture(
    void* output_ptr,
    void* d3d11_tex,
    float sharpness,
    SolunarWinDeliverTextureFn deliver_fn);

// Synchronously unregisters an output_ptr before Flutter tears down its GPU
// texture, guaranteeing deliver_fn is never invoked for output_ptr afterward.
__declspec(dllexport) void SolunarWinUnregisterOutput(void* output_ptr);

// Stops the background VSync consumer thread and releases cached GPU textures.
__declspec(dllexport) void SolunarWinShutdownPacer();

#ifdef __cplusplus
}
#endif

#endif  // RUNNER_SOLUNAR_WIN_PACER_H_
