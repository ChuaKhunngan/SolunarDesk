#ifdef _WIN32
#include <d3d11.h>
#include <dxgi.h>
#include <wrl/client.h>
#endif

#define FFNV_LOG_FUNC
#define FFNV_DEBUG_LOG_FUNC
#include <dynlink_loader.h>
#include <cstring>
#include <vector>

extern "C" {
#include "nv_ffi.h"
}

#define LOG_MODULE "NV_SUPPORT"
#include "log.h"

extern "C" {

int nv_encode_driver_support() {
  CudaFunctions *cuda = NULL;
  NvencFunctions *nvenc = NULL;
  try {
    int result = cuda_load_functions(&cuda, NULL);
    if (result == 0)
      result = nvenc_load_functions(&nvenc, NULL);
    nvenc_free_functions(&nvenc);
    cuda_free_functions(&cuda);
    if (result != 0)
      LOG_TRACE(std::string("CUDA or NVENC driver unavailable"));
    return result == 0 ? 0 : -1;
  } catch (...) {
    nvenc_free_functions(&nvenc);
    cuda_free_functions(&cuda);
    LOG_ERROR("nv_encode_driver_support: unknown exception");
    return -1;
  }
}

int nv_decode_driver_support() {
  CudaFunctions *cuda = NULL;
  CuvidFunctions *cuvid = NULL;
  try {
    int result = cuda_load_functions(&cuda, NULL);
    if (result == 0)
      result = cuvid_load_functions(&cuvid, NULL);
    cuvid_free_functions(&cuvid);
    cuda_free_functions(&cuda);
    if (result != 0)
      LOG_TRACE(std::string("CUDA or CUVID driver unavailable"));
    return result == 0 ? 0 : -1;
  } catch (...) {
    cuvid_free_functions(&cuvid);
    cuda_free_functions(&cuda);
    LOG_ERROR("nv_decode_driver_support: unknown exception");
    return -1;
  }
}

int nv_query_hw_caps(NvHwCaps *out) {
  if (!out)
    return -1;
  std::memset(out, 0, sizeof(NvHwCaps));

#ifdef _WIN32
  bool any_ok = false;

  // 1. Probe NVENC 10-bit and 4:4:4 caps via lightweight D3D11 encode session.
  NvencFunctions *nvenc = nullptr;
  void *encoder = nullptr;
  NV_ENCODE_API_FUNCTION_LIST fn = {};
  try {
    Microsoft::WRL::ComPtr<IDXGIFactory1> factory;
    if (SUCCEEDED(CreateDXGIFactory1(IID_PPV_ARGS(&factory))) && factory) {
      Microsoft::WRL::ComPtr<ID3D11Device> d3dDev;
      for (UINT i = 0;; ++i) {
        Microsoft::WRL::ComPtr<IDXGIAdapter1> adapter;
        if (factory->EnumAdapters1(i, &adapter) == DXGI_ERROR_NOT_FOUND)
          break;
        if (!adapter)
          continue;
        DXGI_ADAPTER_DESC1 desc = {};
        if (FAILED(adapter->GetDesc1(&desc)))
          continue;
        if (desc.VendorId != 0x10DE)
          continue;
        if (desc.Flags &
            (DXGI_ADAPTER_FLAG_SOFTWARE | DXGI_ADAPTER_FLAG_REMOTE))
          continue;
        D3D_FEATURE_LEVEL fl = D3D_FEATURE_LEVEL_11_0;
        if (SUCCEEDED(D3D11CreateDevice(
                adapter.Get(), D3D_DRIVER_TYPE_UNKNOWN, nullptr,
                D3D11_CREATE_DEVICE_VIDEO_SUPPORT, nullptr, 0,
                D3D11_SDK_VERSION, &d3dDev, &fl, nullptr)) &&
            d3dDev) {
          break;
        }
      }

      if (d3dDev && nvenc_load_functions(&nvenc, nullptr) == 0 && nvenc) {
        fn.version = NV_ENCODE_API_FUNCTION_LIST_VER;
        if (nvenc->NvEncodeAPICreateInstance(&fn) == NV_ENC_SUCCESS) {
          NV_ENC_OPEN_ENCODE_SESSION_EX_PARAMS openParams = {};
          openParams.version = NV_ENC_OPEN_ENCODE_SESSION_EX_PARAMS_VER;
          openParams.deviceType = NV_ENC_DEVICE_TYPE_DIRECTX;
          openParams.device = d3dDev.Get();
          openParams.apiVersion = NVENCAPI_VERSION;

          if (fn.nvEncOpenEncodeSessionEx(&openParams, &encoder) ==
                  NV_ENC_SUCCESS &&
              encoder) {
            any_ok = true;
            uint32_t guidCount = 0;
            if (fn.nvEncGetEncodeGUIDCount(encoder, &guidCount) ==
                    NV_ENC_SUCCESS &&
                guidCount > 0) {
              std::vector<GUID> guids(guidCount);
              uint32_t actual = 0;
              if (fn.nvEncGetEncodeGUIDs(encoder, guids.data(), guidCount,
                                         &actual) == NV_ENC_SUCCESS) {
                auto hasGuid = [&](const GUID &target) {
                  for (uint32_t g = 0; g < actual; ++g) {
                    if (std::memcmp(&guids[g], &target, sizeof(GUID)) == 0)
                      return true;
                  }
                  return false;
                };
                auto queryCap = [&](const GUID &codecGuid,
                                    NV_ENC_CAPS cap) -> int {
                  NV_ENC_CAPS_PARAM p = {};
                  p.version = NV_ENC_CAPS_PARAM_VER;
                  p.capsToQuery = cap;
                  int val = 0;
                  if (fn.nvEncGetEncodeCaps(encoder, codecGuid, &p, &val) !=
                      NV_ENC_SUCCESS) {
                    return 0;
                  }
                  return val;
                };

                if (hasGuid(NV_ENC_CODEC_HEVC_GUID)) {
                  const bool c10 =
                      queryCap(NV_ENC_CODEC_HEVC_GUID,
                               NV_ENC_CAPS_SUPPORT_10BIT_ENCODE) != 0;
                  const bool c444 =
                      queryCap(NV_ENC_CODEC_HEVC_GUID,
                               NV_ENC_CAPS_SUPPORT_YUV444_ENCODE) != 0;
                  if (c10)
                    out->enc_10bit = 1;
                  if (c444)
                    out->enc_i444_8bit = 1;
                  if (c10 && c444)
                    out->enc_i444_10bit = 1;
                }
                if (hasGuid(NV_ENC_CODEC_H264_GUID)) {
                  if (queryCap(NV_ENC_CODEC_H264_GUID,
                               NV_ENC_CAPS_SUPPORT_YUV444_ENCODE) != 0) {
                    out->enc_i444_8bit = 1;
                  }
                }
                if (hasGuid(NV_ENC_CODEC_AV1_GUID)) {
                  if (queryCap(NV_ENC_CODEC_AV1_GUID,
                               NV_ENC_CAPS_SUPPORT_10BIT_ENCODE) != 0) {
                    out->enc_10bit = 1;
                  }
                }
              }
            }
            fn.nvEncDestroyEncoder(encoder);
            encoder = nullptr;
          }
        }
      }
    }
  } catch (...) {
    if (encoder && fn.nvEncDestroyEncoder) {
      fn.nvEncDestroyEncoder(encoder);
    }
  }
  nvenc_free_functions(&nvenc);

  // 2. Probe NVDEC 10-bit and 4:4:4 (8-bit & 10-bit) caps via cuvidGetDecoderCaps.
  CudaFunctions *cuda = nullptr;
  CuvidFunctions *cuvid = nullptr;
  try {
    if (cuda_load_functions(&cuda, nullptr) == 0 && cuda &&
        cuvid_load_functions(&cuvid, nullptr) == 0 && cuvid &&
        cuvid->cuvidGetDecoderCaps) {
      if (cuda->cuInit(0) == CUDA_SUCCESS) {
        CUdevice dev = 0;
        if (cuda->cuDeviceGet(&dev, 0) == CUDA_SUCCESS) {
          CUcontext ctx = nullptr;
          if (cuda->cuCtxCreate(&ctx, CU_CTX_SCHED_BLOCKING_SYNC, dev) ==
                  CUDA_SUCCESS &&
              ctx) {
            any_ok = true;
            auto checkDec = [&](cudaVideoCodec codec,
                                cudaVideoChromaFormat chroma,
                                unsigned int bitDepthMinus8) -> bool {
              CUVIDDECODECAPS caps = {};
              caps.eCodecType = codec;
              caps.eChromaFormat = chroma;
              caps.nBitDepthMinus8 = bitDepthMinus8;
              return cuvid->cuvidGetDecoderCaps(&caps) == CUDA_SUCCESS &&
                     caps.bIsSupported != 0;
            };

            if (checkDec(cudaVideoCodec_HEVC, cudaVideoChromaFormat_420, 2) ||
                checkDec(cudaVideoCodec_AV1, cudaVideoChromaFormat_420, 2)) {
              out->dec_10bit = 1;
            }
            if (checkDec(cudaVideoCodec_HEVC, cudaVideoChromaFormat_444, 0)) {
              out->dec_i444_8bit = 1;
            }
            if (checkDec(cudaVideoCodec_HEVC, cudaVideoChromaFormat_444, 2)) {
              out->dec_i444_10bit = 1;
            }

            CUcontext popped = nullptr;
            cuda->cuCtxPopCurrent(&popped);
            cuda->cuCtxDestroy(ctx);
          }
        }
      }
    }
  } catch (...) {
  }
  cuvid_free_functions(&cuvid);
  cuda_free_functions(&cuda);

  return any_ok ? 0 : -1;
#else
  return -1;
#endif
}

} // extern "C"
