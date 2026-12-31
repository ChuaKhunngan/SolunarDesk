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

#ifdef _WIN32
// Genuinely probes whether the active NVENC driver/GPU accepts a real D3D11
// 4:4:4 (8-bit or 10-bit) encoder initialization + DXGI texture registration
// without hardcoding GPU architectures.
static bool probeNvencD3D11Profile(ID3D11Device *d3dDev,
                                   NV_ENCODE_API_FUNCTION_LIST &fn,
                                   const GUID &codecGuid, bool use444,
                                   bool use10Bit) {
  if (!d3dDev || !fn.nvEncOpenEncodeSessionEx ||
      !fn.nvEncGetEncodePresetConfigEx || !fn.nvEncInitializeEncoder ||
      !fn.nvEncRegisterResource || !fn.nvEncUnregisterResource ||
      !fn.nvEncDestroyEncoder) {
    return false;
  }

  void *enc = nullptr;
  NV_ENC_OPEN_ENCODE_SESSION_EX_PARAMS openParams = {};
  openParams.version = NV_ENC_OPEN_ENCODE_SESSION_EX_PARAMS_VER;
  openParams.deviceType = NV_ENC_DEVICE_TYPE_DIRECTX;
  openParams.device = d3dDev;
  openParams.apiVersion = NVENCAPI_VERSION;
  if (fn.nvEncOpenEncodeSessionEx(&openParams, &enc) != NV_ENC_SUCCESS ||
      !enc) {
    return false;
  }

  bool ok = false;
  NV_ENC_PRESET_CONFIG presetCfg = {};
  presetCfg.version = NV_ENC_PRESET_CONFIG_VER;
  presetCfg.presetCfg.version = NV_ENC_CONFIG_VER;

  GUID chosenPreset = NV_ENC_PRESET_P1_GUID;
  NV_ENC_TUNING_INFO chosenTuning = NV_ENC_TUNING_INFO_ULTRA_LOW_LATENCY;
  NVENCSTATUS pst = fn.nvEncGetEncodePresetConfigEx(
      enc, codecGuid, chosenPreset, chosenTuning, &presetCfg);
  if (pst != NV_ENC_SUCCESS) {
    chosenTuning = NV_ENC_TUNING_INFO_LOW_LATENCY;
    pst = fn.nvEncGetEncodePresetConfigEx(enc, codecGuid, chosenPreset,
                                          chosenTuning, &presetCfg);
  }
  if (pst != NV_ENC_SUCCESS) {
    chosenPreset = NV_ENC_PRESET_P4_GUID;
    chosenTuning = NV_ENC_TUNING_INFO_HIGH_QUALITY;
    pst = fn.nvEncGetEncodePresetConfigEx(enc, codecGuid, chosenPreset,
                                          chosenTuning, &presetCfg);
  }

  if (pst == NV_ENC_SUCCESS) {
    NV_ENC_CONFIG cfg = presetCfg.presetCfg;
    cfg.version = NV_ENC_CONFIG_VER;
    if (std::memcmp(&codecGuid, &NV_ENC_CODEC_HEVC_GUID, sizeof(GUID)) == 0) {
      if (use444) {
        cfg.profileGUID = NV_ENC_HEVC_PROFILE_FREXT_GUID;
        cfg.encodeCodecConfig.hevcConfig.chromaFormatIDC = 3;
      }
      cfg.encodeCodecConfig.hevcConfig.pixelBitDepthMinus8 = use10Bit ? 2 : 0;
    } else if (std::memcmp(&codecGuid, &NV_ENC_CODEC_H264_GUID, sizeof(GUID)) ==
               0) {
      if (use444) {
        cfg.profileGUID = NV_ENC_H264_PROFILE_HIGH_444_GUID;
        cfg.encodeCodecConfig.h264Config.chromaFormatIDC = 3;
      }
    }

    NV_ENC_INITIALIZE_PARAMS initParams = {};
    initParams.version = NV_ENC_INITIALIZE_PARAMS_VER;
    initParams.encodeGUID = codecGuid;
    initParams.presetGUID = chosenPreset;
    initParams.tuningInfo = chosenTuning;
    initParams.encodeWidth = 256;
    initParams.encodeHeight = 256;
    initParams.darWidth = 256;
    initParams.darHeight = 256;
    initParams.frameRateNum = 60;
    initParams.frameRateDen = 1;
    initParams.enablePTD = 1;
    initParams.encodeConfig = &cfg;

    if (fn.nvEncInitializeEncoder(enc, &initParams) == NV_ENC_SUCCESS) {
      D3D11_TEXTURE2D_DESC texDesc = {};
      texDesc.Width = 256;
      texDesc.Height = 256;
      texDesc.MipLevels = 1;
      texDesc.ArraySize = 1;
      texDesc.Format = use10Bit ? DXGI_FORMAT_R10G10B10A2_UNORM
                                : DXGI_FORMAT_B8G8R8A8_UNORM;
      texDesc.SampleDesc.Count = 1;
      texDesc.Usage = D3D11_USAGE_DEFAULT;
      texDesc.BindFlags = D3D11_BIND_SHADER_RESOURCE;

      Microsoft::WRL::ComPtr<ID3D11Texture2D> tex;
      if (SUCCEEDED(d3dDev->CreateTexture2D(&texDesc, nullptr, &tex)) && tex) {
        NV_ENC_REGISTER_RESOURCE reg = {};
        reg.version = NV_ENC_REGISTER_RESOURCE_VER;
        reg.resourceType = NV_ENC_INPUT_RESOURCE_TYPE_DIRECTX;
        reg.resourceToRegister = tex.Get();
        reg.width = 256;
        reg.height = 256;
        reg.pitch = 0;
        reg.bufferFormat = use10Bit ? NV_ENC_BUFFER_FORMAT_ABGR10
                                    : NV_ENC_BUFFER_FORMAT_ARGB;
        reg.bufferUsage = NV_ENC_INPUT_IMAGE;
        if (fn.nvEncRegisterResource(enc, &reg) == NV_ENC_SUCCESS &&
            reg.registeredResource) {
          ok = true;
          fn.nvEncUnregisterResource(enc, reg.registeredResource);
        }
      }
    }
  }

  fn.nvEncDestroyEncoder(enc);
  return ok;
}
#endif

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

          bool capHevc444_8 = false;
          bool capHevc444_10 = false;
          bool capH264_444 = false;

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
                    capHevc444_8 = true;
                  if (c10 && c444)
                    capHevc444_10 = true;
                }
                if (hasGuid(NV_ENC_CODEC_H264_GUID)) {
                  if (queryCap(NV_ENC_CODEC_H264_GUID,
                               NV_ENC_CAPS_SUPPORT_YUV444_ENCODE) != 0) {
                    capH264_444 = true;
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
            // Destroy cap-query session before opening real D3D11 profile probes
            // so we never hold two concurrent NVENC sessions on consumer GPUs.
            fn.nvEncDestroyEncoder(encoder);
            encoder = nullptr;
          }

          if (capHevc444_8 &&
              probeNvencD3D11Profile(d3dDev.Get(), fn, NV_ENC_CODEC_HEVC_GUID,
                                     true, false)) {
            out->enc_i444_8bit = 1;
          } else if (capH264_444 &&
                     probeNvencD3D11Profile(d3dDev.Get(), fn,
                                            NV_ENC_CODEC_H264_GUID, true,
                                            false)) {
            out->enc_i444_8bit = 1;
          }
          if (capHevc444_10 &&
              probeNvencD3D11Profile(d3dDev.Get(), fn, NV_ENC_CODEC_HEVC_GUID,
                                     true, true)) {
            out->enc_i444_10bit = 1;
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
