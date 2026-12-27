// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 SolunarDesk Contributors (ChuaKhunngan/SolunarDesk)

#ifndef SOLUNAR_CUDA_D3D11_INTEROP_H_
#define SOLUNAR_CUDA_D3D11_INTEROP_H_

#ifdef _WIN32

#include <d3d11.h>
#include <wrl/client.h>

#include <cstdint>

// ABI-compatible mirror of FFmpeg's AVCUDADeviceContext (libavutil/hwcontext_cuda.h)
// so we do not require the CUDA Toolkit SDK headers at compile time.
struct SolunarAvCudaDeviceContext {
  void *cuda_ctx;
  void *stream;
  void *internal;
};

class CudaD3D11Interop {
public:
  CudaD3D11Interop() = default;
  ~CudaD3D11Interop();

  CudaD3D11Interop(const CudaD3D11Interop &) = delete;
  CudaD3D11Interop &operator=(const CudaD3D11Interop &) = delete;

  // Dynamically loads nvcuda.dll, compiles embedded PTX 6.0 color-conversion
  // kernels, and allocates a registered D3D11<->CUDA BGRA interop texture.
  bool Init(void *cu_ctx, void *cu_stream, ID3D11Device *d3d_device, int width,
            int height);

  // Zero-copy VRAM path: D3D11 BGRA -> CUDA YUV444P (for NVENC 4:4:4 encode).
  bool BgraTextureToCudaYuv444(ID3D11DeviceContext *d3d_ctx,
                               ID3D11Texture2D *src_bgra, uint8_t *dst_y,
                               int y_pitch, uint8_t *dst_u, int u_pitch,
                               uint8_t *dst_v, int v_pitch);

  // Zero-copy VRAM path: CUDA YUV444P -> D3D11 BGRA (for NVDEC 4:4:4 decode).
  bool CudaYuv444ToBgraTexture(ID3D11DeviceContext *d3d_ctx,
                               const uint8_t *src_y, int y_pitch,
                               const uint8_t *src_u, int u_pitch,
                               const uint8_t *src_v, int v_pitch,
                               ID3D11Texture2D *dst_bgra);

  void Destroy() noexcept;
  bool IsInitialized() const { return initialized_; }
  int Width() const { return width_; }
  int Height() const { return height_; }

private:
  bool initialized_ = false;
  int width_ = 0;
  int height_ = 0;
  void *cu_ctx_ = nullptr;
  void *cu_stream_ = nullptr;
  void *cu_module_ = nullptr;
  void *fn_bgra_to_yuv444_ = nullptr;
  void *fn_yuv444_to_bgra_ = nullptr;
  void *cu_graphics_res_ = nullptr;
  uintptr_t d_bgra_ = 0;
  int bgra_pitch_ = 0;
  Microsoft::WRL::ComPtr<ID3D11Texture2D> interop_tex_;
};

#endif  // _WIN32

#endif  // SOLUNAR_CUDA_D3D11_INTEROP_H_
