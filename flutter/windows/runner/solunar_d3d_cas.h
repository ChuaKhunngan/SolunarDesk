#ifndef RUNNER_SOLUNAR_D3D_CAS_H_
#define RUNNER_SOLUNAR_D3D_CAS_H_

#ifdef __cplusplus
extern "C" {
#endif

// Runs a 1-pass HLSL FidelityFX CAS (Contrast Adaptive Sharpening) pixel shader
// on a decoded D3D11 VRAM texture (ID3D11Texture2D*) in GPU memory without any
// CPU readback. Returns a shared ID3D11Texture2D* suitable for
// flutter_gpu_texture_renderer, or returns d3d11_tex unchanged when
// sharpness <= 0.001f or on any unsupported format / D3D11 error.
__declspec(dllexport) void* SolunarWinProcessCasTexture(void* d3d11_tex,
                                                        float sharpness);

// Releases all cached per-device CAS pipelines and output texture rings.
__declspec(dllexport) void SolunarWinCasClearCache();

#ifdef __cplusplus
}
#endif

#endif  // RUNNER_SOLUNAR_D3D_CAS_H_
