// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 SolunarDesk Contributors (ChuaKhunngan/SolunarDesk)

#ifdef _WIN32

#include "cuda_d3d11_interop.h"

#include <windows.h>

#include <cstddef>
#include <mutex>
#include <string>

#define LOG_MODULE "CUDA_D3D11"
#include <log.h>

namespace {

using CUresult = int;
using CUcontext = void *;
using CUstream = void *;
using CUmodule = void *;
using CUfunction = void *;
using CUarray = void *;
using CUgraphicsResource = void *;
using CUdeviceptr = uintptr_t;

constexpr CUresult CUDA_SUCCESS = 0;
constexpr unsigned int CU_GRAPHICS_REGISTER_FLAGS_NONE = 0;
constexpr int CU_MEMORYTYPE_DEVICE = 2;
constexpr int CU_MEMORYTYPE_ARRAY = 3;

struct CUDA_MEMCPY2D_v2 {
  size_t srcXInBytes;
  size_t srcY;
  int srcMemoryType;
  const void *srcHost;
  CUdeviceptr srcDevice;
  CUarray srcArray;
  size_t srcPitch;

  size_t dstXInBytes;
  size_t dstY;
  int dstMemoryType;
  void *dstHost;
  CUdeviceptr dstDevice;
  CUarray dstArray;
  size_t dstPitch;

  size_t WidthInBytes;
  size_t Height;
};

#ifdef _WIN64
#define SOLUNAR_CUDAAPI
#else
#define SOLUNAR_CUDAAPI __stdcall
#endif

using PfnCuCtxPushCurrent = CUresult(SOLUNAR_CUDAAPI *)(CUcontext ctx);
using PfnCuCtxPopCurrent = CUresult(SOLUNAR_CUDAAPI *)(CUcontext *pctx);
using PfnCuGraphicsD3D11RegisterResource =
    CUresult(SOLUNAR_CUDAAPI *)(CUgraphicsResource *pCudaResource,
                                ID3D11Resource *pD3DResource,
                                unsigned int Flags);
using PfnCuGraphicsUnregisterResource =
    CUresult(SOLUNAR_CUDAAPI *)(CUgraphicsResource resource);
using PfnCuGraphicsMapResources =
    CUresult(SOLUNAR_CUDAAPI *)(unsigned int count,
                                CUgraphicsResource *resources,
                                CUstream hStream);
using PfnCuGraphicsUnmapResources =
    CUresult(SOLUNAR_CUDAAPI *)(unsigned int count,
                                CUgraphicsResource *resources,
                                CUstream hStream);
using PfnCuGraphicsSubResourceGetMappedArray =
    CUresult(SOLUNAR_CUDAAPI *)(CUarray *pArray, CUgraphicsResource resource,
                                unsigned int arrayIndex, unsigned int mipLevel);
using PfnCuMemAlloc = CUresult(SOLUNAR_CUDAAPI *)(CUdeviceptr *dptr,
                                                  size_t bytesize);
using PfnCuMemFree = CUresult(SOLUNAR_CUDAAPI *)(CUdeviceptr dptr);
using PfnCuMemcpy2DAsync =
    CUresult(SOLUNAR_CUDAAPI *)(const CUDA_MEMCPY2D_v2 *pCopy, CUstream hStream);
using PfnCuModuleLoadData = CUresult(SOLUNAR_CUDAAPI *)(CUmodule *module,
                                                        const void *image);
using PfnCuModuleUnload = CUresult(SOLUNAR_CUDAAPI *)(CUmodule hmod);
using PfnCuModuleGetFunction = CUresult(SOLUNAR_CUDAAPI *)(CUfunction *hfunc,
                                                           CUmodule hmod,
                                                           const char *name);
using PfnCuLaunchKernel = CUresult(SOLUNAR_CUDAAPI *)(
    CUfunction f, unsigned int gridDimX, unsigned int gridDimY,
    unsigned int gridDimZ, unsigned int blockDimX, unsigned int blockDimY,
    unsigned int blockDimZ, unsigned int sharedMemBytes, CUstream hStream,
    void **kernelParams, void **extra);
using PfnCuStreamSynchronize = CUresult(SOLUNAR_CUDAAPI *)(CUstream hStream);

struct CudaApi {
  HMODULE dll = nullptr;
  bool loaded = false;
  bool failed = false;

  PfnCuCtxPushCurrent cuCtxPushCurrent = nullptr;
  PfnCuCtxPopCurrent cuCtxPopCurrent = nullptr;
  PfnCuGraphicsD3D11RegisterResource cuGraphicsD3D11RegisterResource = nullptr;
  PfnCuGraphicsUnregisterResource cuGraphicsUnregisterResource = nullptr;
  PfnCuGraphicsMapResources cuGraphicsMapResources = nullptr;
  PfnCuGraphicsUnmapResources cuGraphicsUnmapResources = nullptr;
  PfnCuGraphicsSubResourceGetMappedArray cuGraphicsSubResourceGetMappedArray =
      nullptr;
  PfnCuMemAlloc cuMemAlloc = nullptr;
  PfnCuMemFree cuMemFree = nullptr;
  PfnCuMemcpy2DAsync cuMemcpy2DAsync = nullptr;
  PfnCuModuleLoadData cuModuleLoadData = nullptr;
  PfnCuModuleUnload cuModuleUnload = nullptr;
  PfnCuModuleGetFunction cuModuleGetFunction = nullptr;
  PfnCuLaunchKernel cuLaunchKernel = nullptr;
  PfnCuStreamSynchronize cuStreamSynchronize = nullptr;
};

std::mutex g_cuda_api_mutex;
CudaApi g_cuda_api;

template <typename T> bool LoadSym(HMODULE dll, const char *name, T &out) {
  out = reinterpret_cast<T>(GetProcAddress(dll, name));
  return out != nullptr;
}

const CudaApi *GetCudaApi() {
  std::lock_guard<std::mutex> lock(g_cuda_api_mutex);
  if (g_cuda_api.loaded) {
    return &g_cuda_api;
  }
  if (g_cuda_api.failed) {
    return nullptr;
  }

  HMODULE dll = LoadLibraryA("nvcuda.dll");
  if (!dll) {
    g_cuda_api.failed = true;
    return nullptr;
  }

  bool ok =
      LoadSym(dll, "cuCtxPushCurrent_v2", g_cuda_api.cuCtxPushCurrent) &&
      LoadSym(dll, "cuCtxPopCurrent_v2", g_cuda_api.cuCtxPopCurrent) &&
      LoadSym(dll, "cuGraphicsD3D11RegisterResource",
              g_cuda_api.cuGraphicsD3D11RegisterResource) &&
      LoadSym(dll, "cuGraphicsUnregisterResource",
              g_cuda_api.cuGraphicsUnregisterResource) &&
      LoadSym(dll, "cuGraphicsMapResources", g_cuda_api.cuGraphicsMapResources) &&
      LoadSym(dll, "cuGraphicsUnmapResources",
              g_cuda_api.cuGraphicsUnmapResources) &&
      LoadSym(dll, "cuGraphicsSubResourceGetMappedArray",
              g_cuda_api.cuGraphicsSubResourceGetMappedArray) &&
      LoadSym(dll, "cuMemAlloc_v2", g_cuda_api.cuMemAlloc) &&
      LoadSym(dll, "cuMemFree_v2", g_cuda_api.cuMemFree) &&
      LoadSym(dll, "cuMemcpy2DAsync_v2", g_cuda_api.cuMemcpy2DAsync) &&
      LoadSym(dll, "cuModuleLoadData", g_cuda_api.cuModuleLoadData) &&
      LoadSym(dll, "cuModuleUnload", g_cuda_api.cuModuleUnload) &&
      LoadSym(dll, "cuModuleGetFunction", g_cuda_api.cuModuleGetFunction) &&
      LoadSym(dll, "cuLaunchKernel", g_cuda_api.cuLaunchKernel) &&
      LoadSym(dll, "cuStreamSynchronize", g_cuda_api.cuStreamSynchronize);

  if (!ok) {
    FreeLibrary(dll);
    g_cuda_api.failed = true;
    return nullptr;
  }

  g_cuda_api.dll = dll;
  g_cuda_api.loaded = true;
  return &g_cuda_api;
}

// Embedded PTX 6.0 (sm_50+) kernels for BT.709 studio-range BGRA <-> YUV444P
// conversion entirely inside GPU VRAM (matching NVENC BT.709 VUI metadata).
constexpr char kSolunarYuv444Ptx[] = R"PTX(
.version 6.0
.target sm_50
.address_size 64

.visible .entry solunar_bgra_to_yuv444p(
    .param .u64 p_bgra,
    .param .s32 p_bgra_pitch,
    .param .u64 p_y,
    .param .s32 p_y_pitch,
    .param .u64 p_u,
    .param .s32 p_u_pitch,
    .param .u64 p_v,
    .param .s32 p_v_pitch,
    .param .s32 p_width,
    .param .s32 p_height
) {
    .reg .pred %p<3>;
    .reg .b32 %r<24>;
    .reg .b64 %rd<12>;

    mov.u32 %r1, %ctaid.x;
    mov.u32 %r2, %ntid.x;
    mov.u32 %r3, %tid.x;
    mad.lo.s32 %r4, %r1, %r2, %r3;

    mov.u32 %r5, %ctaid.y;
    mov.u32 %r6, %ntid.y;
    mov.u32 %r7, %tid.y;
    mad.lo.s32 %r8, %r5, %r6, %r7;

    ld.param.s32 %r9, [p_width];
    ld.param.s32 %r10, [p_height];
    setp.ge.s32 %p1, %r4, %r9;
    setp.ge.s32 %p2, %r8, %r10;
    or.pred %p1, %p1, %p2;
    @%p1 bra DONE_ENC;

    ld.param.u64 %rd1, [p_bgra];
    ld.param.s32 %r11, [p_bgra_pitch];
    mul.wide.s32 %rd2, %r8, %r11;
    shl.b32 %r12, %r4, 2;
    cvt.s64.s32 %rd3, %r12;
    add.s64 %rd4, %rd1, %rd2;
    add.s64 %rd4, %rd4, %rd3;

    ld.global.u8 %r13, [%rd4];
    ld.global.u8 %r14, [%rd4+1];
    ld.global.u8 %r15, [%rd4+2];

    mul.lo.s32 %r16, %r15, 47;
    mad.lo.s32 %r16, %r14, 157, %r16;
    mad.lo.s32 %r16, %r13, 16, %r16;
    add.s32 %r16, %r16, 128;
    shr.s32 %r16, %r16, 8;
    add.s32 %r16, %r16, 16;
    max.s32 %r16, %r16, 16;
    min.s32 %r16, %r16, 235;

    mul.lo.s32 %r17, %r15, -26;
    mad.lo.s32 %r17, %r14, -86, %r17;
    mad.lo.s32 %r17, %r13, 112, %r17;
    add.s32 %r17, %r17, 128;
    shr.s32 %r17, %r17, 8;
    add.s32 %r17, %r17, 128;
    max.s32 %r17, %r17, 16;
    min.s32 %r17, %r17, 240;

    mul.lo.s32 %r18, %r15, 112;
    mad.lo.s32 %r18, %r14, -102, %r18;
    mad.lo.s32 %r18, %r13, -10, %r18;
    add.s32 %r18, %r18, 128;
    shr.s32 %r18, %r18, 8;
    add.s32 %r18, %r18, 128;
    max.s32 %r18, %r18, 16;
    min.s32 %r18, %r18, 240;

    cvt.s64.s32 %rd5, %r4;

    ld.param.u64 %rd6, [p_y];
    ld.param.s32 %r19, [p_y_pitch];
    mul.wide.s32 %rd7, %r8, %r19;
    add.s64 %rd6, %rd6, %rd7;
    add.s64 %rd6, %rd6, %rd5;
    st.global.u8 [%rd6], %r16;

    ld.param.u64 %rd8, [p_u];
    ld.param.s32 %r20, [p_u_pitch];
    mul.wide.s32 %rd9, %r8, %r20;
    add.s64 %rd8, %rd8, %rd9;
    add.s64 %rd8, %rd8, %rd5;
    st.global.u8 [%rd8], %r17;

    ld.param.u64 %rd10, [p_v];
    ld.param.s32 %r21, [p_v_pitch];
    mul.wide.s32 %rd11, %r8, %r21;
    add.s64 %rd10, %rd10, %rd11;
    add.s64 %rd10, %rd10, %rd5;
    st.global.u8 [%rd10], %r18;

DONE_ENC:
    ret;
}

.visible .entry solunar_yuv444p_to_bgra(
    .param .u64 p_y,
    .param .s32 p_y_pitch,
    .param .u64 p_u,
    .param .s32 p_u_pitch,
    .param .u64 p_v,
    .param .s32 p_v_pitch,
    .param .u64 p_bgra,
    .param .s32 p_bgra_pitch,
    .param .s32 p_width,
    .param .s32 p_height
) {
    .reg .pred %p<3>;
    .reg .b32 %r<26>;
    .reg .b64 %rd<12>;

    mov.u32 %r1, %ctaid.x;
    mov.u32 %r2, %ntid.x;
    mov.u32 %r3, %tid.x;
    mad.lo.s32 %r4, %r1, %r2, %r3;

    mov.u32 %r5, %ctaid.y;
    mov.u32 %r6, %ntid.y;
    mov.u32 %r7, %tid.y;
    mad.lo.s32 %r8, %r5, %r6, %r7;

    ld.param.s32 %r9, [p_width];
    ld.param.s32 %r10, [p_height];
    setp.ge.s32 %p1, %r4, %r9;
    setp.ge.s32 %p2, %r8, %r10;
    or.pred %p1, %p1, %p2;
    @%p1 bra DONE_DEC;

    cvt.s64.s32 %rd5, %r4;

    ld.param.u64 %rd6, [p_y];
    ld.param.s32 %r11, [p_y_pitch];
    mul.wide.s32 %rd7, %r8, %r11;
    add.s64 %rd6, %rd6, %rd7;
    add.s64 %rd6, %rd6, %rd5;
    ld.global.u8 %r12, [%rd6];

    ld.param.u64 %rd8, [p_u];
    ld.param.s32 %r13, [p_u_pitch];
    mul.wide.s32 %rd9, %r8, %r13;
    add.s64 %rd8, %rd8, %rd9;
    add.s64 %rd8, %rd8, %rd5;
    ld.global.u8 %r14, [%rd8];

    ld.param.u64 %rd10, [p_v];
    ld.param.s32 %r15, [p_v_pitch];
    mul.wide.s32 %rd11, %r8, %r15;
    add.s64 %rd10, %rd10, %rd11;
    add.s64 %rd10, %rd10, %rd5;
    ld.global.u8 %r16, [%rd10];

    sub.s32 %r17, %r12, 16;
    sub.s32 %r18, %r14, 128;
    sub.s32 %r19, %r16, 128;

    mul.lo.s32 %r20, %r17, 298;
    add.s32 %r20, %r20, 128;

    // R = clamp((298*C + 459*E + 128) >> 8, 0, 255)
    mad.lo.s32 %r21, %r19, 459, %r20;
    shr.s32 %r21, %r21, 8;
    max.s32 %r21, %r21, 0;
    min.s32 %r21, %r21, 255;

    // G = clamp((298*C - 55*D - 136*E + 128) >> 8, 0, 255)
    mad.lo.s32 %r22, %r18, -55, %r20;
    mad.lo.s32 %r22, %r19, -136, %r22;
    shr.s32 %r22, %r22, 8;
    max.s32 %r22, %r22, 0;
    min.s32 %r22, %r22, 255;

    // B = clamp((298*C + 541*D + 128) >> 8, 0, 255)
    mad.lo.s32 %r23, %r18, 541, %r20;
    shr.s32 %r23, %r23, 8;
    max.s32 %r23, %r23, 0;
    min.s32 %r23, %r23, 255;

    mov.u32 %r24, 255;

    ld.param.u64 %rd1, [p_bgra];
    ld.param.s32 %r25, [p_bgra_pitch];
    mul.wide.s32 %rd2, %r8, %r25;
    shl.b32 %r12, %r4, 2;
    cvt.s64.s32 %rd3, %r12;
    add.s64 %rd4, %rd1, %rd2;
    add.s64 %rd4, %rd4, %rd3;

    st.global.u8 [%rd4], %r23;
    st.global.u8 [%rd4+1], %r22;
    st.global.u8 [%rd4+2], %r21;
    st.global.u8 [%rd4+3], %r24;

DONE_DEC:
    ret;
}
)PTX";

struct ScopedCudaContext {
  const CudaApi *api = nullptr;
  bool pushed = false;

  ScopedCudaContext(const CudaApi *a, CUcontext ctx) : api(a) {
    if (api && ctx && api->cuCtxPushCurrent(ctx) == CUDA_SUCCESS) {
      pushed = true;
    }
  }

  ~ScopedCudaContext() {
    if (pushed && api) {
      CUcontext popped = nullptr;
      api->cuCtxPopCurrent(&popped);
    }
  }
};

}  // namespace

CudaD3D11Interop::~CudaD3D11Interop() { Destroy(); }

void CudaD3D11Interop::Destroy() noexcept {
  const CudaApi *api = GetCudaApi();
  if (api && cu_ctx_) {
    ScopedCudaContext guard(api, cu_ctx_);
    if (guard.pushed) {
      if (cu_graphics_res_) {
        api->cuGraphicsUnregisterResource(cu_graphics_res_);
        cu_graphics_res_ = nullptr;
      }
      if (d_bgra_) {
        api->cuMemFree(d_bgra_);
        d_bgra_ = 0;
      }
      if (cu_module_) {
        api->cuModuleUnload(cu_module_);
        cu_module_ = nullptr;
      }
    }
  }
  fn_bgra_to_yuv444_ = nullptr;
  fn_yuv444_to_bgra_ = nullptr;
  interop_tex_.Reset();
  cu_ctx_ = nullptr;
  cu_stream_ = nullptr;
  width_ = 0;
  height_ = 0;
  bgra_pitch_ = 0;
  initialized_ = false;
}

bool CudaD3D11Interop::Init(void *cu_ctx, void *cu_stream,
                            ID3D11Device *d3d_device, int width, int height) {
  Destroy();
  if (!cu_ctx || !d3d_device || width <= 0 || height <= 0) {
    return false;
  }

  const CudaApi *api = GetCudaApi();
  if (!api) {
    LOG_WARN(std::string("nvcuda.dll unavailable for CUDA-D3D11 4:4:4 interop"));
    return false;
  }

  D3D11_TEXTURE2D_DESC desc{};
  desc.Width = static_cast<UINT>(width);
  desc.Height = static_cast<UINT>(height);
  desc.MipLevels = 1;
  desc.ArraySize = 1;
  desc.Format = DXGI_FORMAT_B8G8R8A8_UNORM;
  desc.SampleDesc.Count = 1;
  desc.SampleDesc.Quality = 0;
  desc.Usage = D3D11_USAGE_DEFAULT;
  desc.BindFlags = D3D11_BIND_SHADER_RESOURCE | D3D11_BIND_RENDER_TARGET;
  desc.CPUAccessFlags = 0;
  desc.MiscFlags = 0;

  HRESULT hr = d3d_device->CreateTexture2D(&desc, nullptr, &interop_tex_);
  if (FAILED(hr) || !interop_tex_) {
    LOG_ERROR(std::string("CreateTexture2D failed for CUDA interop"));
    return false;
  }

  cu_ctx_ = cu_ctx;
  cu_stream_ = cu_stream;
  width_ = width;
  height_ = height;
  bgra_pitch_ = width * 4;

  ScopedCudaContext guard(api, cu_ctx_);
  if (!guard.pushed) {
    LOG_ERROR(std::string("cuCtxPushCurrent failed"));
    Destroy();
    return false;
  }

  CUresult rc = api->cuModuleLoadData(&cu_module_, kSolunarYuv444Ptx);
  if (rc != CUDA_SUCCESS || !cu_module_) {
    LOG_ERROR(std::string("cuModuleLoadData PTX failed, rc=") +
              std::to_string(rc));
    Destroy();
    return false;
  }

  rc = api->cuModuleGetFunction(&fn_bgra_to_yuv444_, cu_module_,
                                "solunar_bgra_to_yuv444p");
  if (rc != CUDA_SUCCESS) {
    LOG_ERROR(std::string("cuModuleGetFunction enc failed, rc=") +
              std::to_string(rc));
    Destroy();
    return false;
  }

  rc = api->cuModuleGetFunction(&fn_yuv444_to_bgra_, cu_module_,
                                "solunar_yuv444p_to_bgra");
  if (rc != CUDA_SUCCESS) {
    LOG_ERROR(std::string("cuModuleGetFunction dec failed, rc=") +
              std::to_string(rc));
    Destroy();
    return false;
  }

  const size_t bgra_bytes =
      static_cast<size_t>(bgra_pitch_) * static_cast<size_t>(height_);
  rc = api->cuMemAlloc(&d_bgra_, bgra_bytes);
  if (rc != CUDA_SUCCESS || !d_bgra_) {
    LOG_ERROR(std::string("cuMemAlloc failed, rc=") + std::to_string(rc));
    Destroy();
    return false;
  }

  rc = api->cuGraphicsD3D11RegisterResource(
      &cu_graphics_res_, interop_tex_.Get(), CU_GRAPHICS_REGISTER_FLAGS_NONE);
  if (rc != CUDA_SUCCESS || !cu_graphics_res_) {
    LOG_ERROR(std::string("cuGraphicsD3D11RegisterResource failed, rc=") +
              std::to_string(rc));
    Destroy();
    return false;
  }

  initialized_ = true;
  LOG_INFO(std::string("CUDA-D3D11 4:4:4 zero-copy interop initialized: ") +
           std::to_string(width_) + "x" + std::to_string(height_));
  return true;
}

bool CudaD3D11Interop::BgraTextureToCudaYuv444(
    ID3D11DeviceContext *d3d_ctx, ID3D11Texture2D *src_bgra, uint8_t *dst_y,
    int y_pitch, uint8_t *dst_u, int u_pitch, uint8_t *dst_v, int v_pitch) {
  if (!initialized_ || !d3d_ctx || !src_bgra || !dst_y || !dst_u || !dst_v) {
    LOG_ERROR(std::string("BgraTextureToCudaYuv444 invalid arguments"));
    return false;
  }
  const CudaApi *api = GetCudaApi();
  if (!api) {
    LOG_ERROR(std::string("BgraTextureToCudaYuv444 nvcuda.dll unavailable"));
    return false;
  }

  D3D11_TEXTURE2D_DESC src_desc{};
  src_bgra->GetDesc(&src_desc);
  if (src_desc.Width == static_cast<UINT>(width_) &&
      src_desc.Height == static_cast<UINT>(height_)) {
    d3d_ctx->CopyResource(interop_tex_.Get(), src_bgra);
  } else {
    D3D11_BOX box{};
    box.left = 0;
    box.top = 0;
    box.front = 0;
    box.right = (src_desc.Width < static_cast<UINT>(width_))
                    ? src_desc.Width
                    : static_cast<UINT>(width_);
    box.bottom = (src_desc.Height < static_cast<UINT>(height_))
                     ? src_desc.Height
                     : static_cast<UINT>(height_);
    box.back = 1;
    d3d_ctx->CopySubresourceRegion(interop_tex_.Get(), 0, 0, 0, 0, src_bgra, 0,
                                   &box);
  }
  d3d_ctx->Flush();

  ScopedCudaContext guard(api, cu_ctx_);
  if (!guard.pushed) {
    LOG_ERROR(std::string("BgraTextureToCudaYuv444 cuCtxPushCurrent failed"));
    return false;
  }

  CUresult rc = api->cuGraphicsMapResources(1, &cu_graphics_res_, cu_stream_);
  if (rc != CUDA_SUCCESS) {
    LOG_ERROR(std::string("BgraTextureToCudaYuv444 cuGraphicsMapResources failed, rc=") +
              std::to_string(rc));
    return false;
  }

  CUarray cu_arr = nullptr;
  rc = api->cuGraphicsSubResourceGetMappedArray(&cu_arr, cu_graphics_res_, 0, 0);
  if (rc != CUDA_SUCCESS || !cu_arr) {
    api->cuGraphicsUnmapResources(1, &cu_graphics_res_, cu_stream_);
    LOG_ERROR(std::string("BgraTextureToCudaYuv444 cuGraphicsSubResourceGetMappedArray failed, rc=") +
              std::to_string(rc));
    return false;
  }

  CUDA_MEMCPY2D_v2 copy{};
  copy.srcMemoryType = CU_MEMORYTYPE_ARRAY;
  copy.srcArray = cu_arr;
  copy.dstMemoryType = CU_MEMORYTYPE_DEVICE;
  copy.dstDevice = d_bgra_;
  copy.dstPitch = static_cast<size_t>(bgra_pitch_);
  copy.WidthInBytes = static_cast<size_t>(width_ * 4);
  copy.Height = static_cast<size_t>(height_);

  rc = api->cuMemcpy2DAsync(&copy, cu_stream_);
  api->cuGraphicsUnmapResources(1, &cu_graphics_res_, cu_stream_);
  if (rc != CUDA_SUCCESS) {
    LOG_ERROR(std::string("BgraTextureToCudaYuv444 cuMemcpy2DAsync failed, rc=") +
              std::to_string(rc));
    return false;
  }

  uint64_t p_bgra = static_cast<uint64_t>(d_bgra_);
  int p_bgra_pitch = bgra_pitch_;
  uint64_t p_y = reinterpret_cast<uintptr_t>(dst_y);
  int p_y_pitch = y_pitch;
  uint64_t p_u = reinterpret_cast<uintptr_t>(dst_u);
  int p_u_pitch = u_pitch;
  uint64_t p_v = reinterpret_cast<uintptr_t>(dst_v);
  int p_v_pitch = v_pitch;
  int p_w = width_;
  int p_h = height_;

  void *params[] = {&p_bgra, &p_bgra_pitch, &p_y, &p_y_pitch, &p_u,
                    &p_u_pitch, &p_v, &p_v_pitch, &p_w, &p_h};

  const unsigned int bx = 16;
  const unsigned int by = 16;
  const unsigned int gx = (static_cast<unsigned int>(width_) + bx - 1) / bx;
  const unsigned int gy = (static_cast<unsigned int>(height_) + by - 1) / by;

  rc = api->cuLaunchKernel(fn_bgra_to_yuv444_, gx, gy, 1, bx, by, 1, 0,
                           cu_stream_, params, nullptr);
  if (rc != CUDA_SUCCESS) {
    LOG_ERROR(std::string("BgraTextureToCudaYuv444 cuLaunchKernel failed, rc=") +
              std::to_string(rc));
    return false;
  }

  rc = api->cuStreamSynchronize(cu_stream_);
  if (rc != CUDA_SUCCESS) {
    LOG_ERROR(std::string("BgraTextureToCudaYuv444 cuStreamSynchronize failed, rc=") +
              std::to_string(rc));
    return false;
  }
  return true;
}

bool CudaD3D11Interop::CudaYuv444ToBgraTexture(
    ID3D11DeviceContext *d3d_ctx, const uint8_t *src_y, int y_pitch,
    const uint8_t *src_u, int u_pitch, const uint8_t *src_v, int v_pitch,
    ID3D11Texture2D *dst_bgra) {
  if (!initialized_ || !d3d_ctx || !src_y || !src_u || !src_v || !dst_bgra) {
    LOG_ERROR(std::string("CudaYuv444ToBgraTexture invalid arguments"));
    return false;
  }
  const CudaApi *api = GetCudaApi();
  if (!api) {
    LOG_ERROR(std::string("CudaYuv444ToBgraTexture nvcuda.dll unavailable"));
    return false;
  }

  ScopedCudaContext guard(api, cu_ctx_);
  if (!guard.pushed) {
    LOG_ERROR(std::string("CudaYuv444ToBgraTexture cuCtxPushCurrent failed"));
    return false;
  }

  uint64_t p_y = reinterpret_cast<uintptr_t>(src_y);
  int p_y_pitch = y_pitch;
  uint64_t p_u = reinterpret_cast<uintptr_t>(src_u);
  int p_u_pitch = u_pitch;
  uint64_t p_v = reinterpret_cast<uintptr_t>(src_v);
  int p_v_pitch = v_pitch;
  uint64_t p_bgra = static_cast<uint64_t>(d_bgra_);
  int p_bgra_pitch = bgra_pitch_;
  int p_w = width_;
  int p_h = height_;

  void *params[] = {&p_y, &p_y_pitch, &p_u, &p_u_pitch, &p_v,
                    &p_v_pitch, &p_bgra, &p_bgra_pitch, &p_w, &p_h};

  const unsigned int bx = 16;
  const unsigned int by = 16;
  const unsigned int gx = (static_cast<unsigned int>(width_) + bx - 1) / bx;
  const unsigned int gy = (static_cast<unsigned int>(height_) + by - 1) / by;

  CUresult rc = api->cuLaunchKernel(fn_yuv444_to_bgra_, gx, gy, 1, bx, by, 1, 0,
                                    cu_stream_, params, nullptr);
  if (rc != CUDA_SUCCESS) {
    LOG_ERROR(std::string("CudaYuv444ToBgraTexture cuLaunchKernel failed, rc=") +
              std::to_string(rc));
    return false;
  }

  rc = api->cuGraphicsMapResources(1, &cu_graphics_res_, cu_stream_);
  if (rc != CUDA_SUCCESS) {
    LOG_ERROR(std::string("CudaYuv444ToBgraTexture cuGraphicsMapResources failed, rc=") +
              std::to_string(rc));
    return false;
  }

  CUarray cu_arr = nullptr;
  rc = api->cuGraphicsSubResourceGetMappedArray(&cu_arr, cu_graphics_res_, 0, 0);
  if (rc != CUDA_SUCCESS || !cu_arr) {
    api->cuGraphicsUnmapResources(1, &cu_graphics_res_, cu_stream_);
    LOG_ERROR(std::string("CudaYuv444ToBgraTexture cuGraphicsSubResourceGetMappedArray failed, rc=") +
              std::to_string(rc));
    return false;
  }

  CUDA_MEMCPY2D_v2 copy{};
  copy.srcMemoryType = CU_MEMORYTYPE_DEVICE;
  copy.srcDevice = d_bgra_;
  copy.srcPitch = static_cast<size_t>(bgra_pitch_);
  copy.dstMemoryType = CU_MEMORYTYPE_ARRAY;
  copy.dstArray = cu_arr;
  copy.WidthInBytes = static_cast<size_t>(width_ * 4);
  copy.Height = static_cast<size_t>(height_);

  rc = api->cuMemcpy2DAsync(&copy, cu_stream_);
  api->cuGraphicsUnmapResources(1, &cu_graphics_res_, cu_stream_);
  if (rc != CUDA_SUCCESS) {
    LOG_ERROR(std::string("CudaYuv444ToBgraTexture cuMemcpy2DAsync failed, rc=") +
              std::to_string(rc));
    return false;
  }

  rc = api->cuStreamSynchronize(cu_stream_);
  if (rc != CUDA_SUCCESS) {
    LOG_ERROR(std::string("CudaYuv444ToBgraTexture cuStreamSynchronize failed, rc=") +
              std::to_string(rc));
    return false;
  }

  D3D11_TEXTURE2D_DESC dst_desc{};
  dst_bgra->GetDesc(&dst_desc);
  if (dst_desc.Width == static_cast<UINT>(width_) &&
      dst_desc.Height == static_cast<UINT>(height_)) {
    d3d_ctx->CopyResource(dst_bgra, interop_tex_.Get());
  } else {
    D3D11_BOX box{};
    box.left = 0;
    box.top = 0;
    box.front = 0;
    box.right = (dst_desc.Width < static_cast<UINT>(width_))
                    ? dst_desc.Width
                    : static_cast<UINT>(width_);
    box.bottom = (dst_desc.Height < static_cast<UINT>(height_))
                     ? dst_desc.Height
                     : static_cast<UINT>(height_);
    box.back = 1;
    d3d_ctx->CopySubresourceRegion(dst_bgra, 0, 0, 0, 0, interop_tex_.Get(), 0,
                                   &box);
  }
  d3d_ctx->Flush();
  return true;
}

#endif  // _WIN32
