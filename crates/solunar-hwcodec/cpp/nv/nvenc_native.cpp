// Native Direct3D11 + NVENC 12.1 zero-copy encoder for Windows NVIDIA GPUs.
// Bypasses FFmpeg entirely on the hot path while supporting H.265 / H.264 / AV1,
// 10-bit SDR (Main10 + BT.709/sRGB VUI), 10-bit HDR10 (Main10 + BT.2020/PQ VUI),
// 8-bit/10-bit YUV 4:4:4 (with capability ladder), and seamless dynamic
// bitrate/framerate reconfiguration via nvEncReconfigureEncoder.

#define FFNV_LOG_FUNC
#define FFNV_DEBUG_LOG_FUNC
#include <dynlink_loader.h>

#include <algorithm>
#include <climits>
#include <cstdint>
#include <cstring>
#include <string>

#include "common.h"
extern "C" {
#include "nv_ffi.h"
}
#include "platform/win/win.h"

#define LOG_MODULE "NVENC_NATIVE"
#include "log.h"

namespace {

constexpr int32_t kFlagI444 = 1;
constexpr int32_t kFlagHdr10 = 2;
constexpr int32_t kFlagSdr10 = 4;

static uint32_t CalcLowLatencyVbvBytes(int32_t kbs, int32_t fps) {
  int64_t safe_kbs = kbs > 0 ? kbs : 1000;
  int64_t bit_rate = safe_kbs * 1000LL;
  int64_t safe_fps = fps >= 15 ? fps : 15;
  // ~1.5 frames VBV window for tight CBR ultra-low-latency streaming.
  int64_t vbv = (bit_rate * 3LL) / (safe_fps * 2LL);
  if (vbv < 160000LL) vbv = 160000LL;
  if (vbv > INT_MAX) vbv = INT_MAX;
  return static_cast<uint32_t>(vbv);
}

static bool IsSameGuid(const GUID &a, const GUID &b) {
  return std::memcmp(&a, &b, sizeof(GUID)) == 0;
}

class NvencNativeEncoder {
public:
  NvencNativeEncoder() = default;
  ~NvencNativeEncoder() { Destroy(); }

  bool Init(void *handle, int64_t luid, int32_t dataFormat, int32_t width,
            int32_t height, int32_t kbitrate, int32_t framerate, int32_t gop,
            int32_t flags) {
    if (width <= 0 || height <= 0 || (width & 1) || (height & 1)) {
      LOG_ERROR("Invalid dimensions: " + std::to_string(width) + "x" +
                std::to_string(height));
      return false;
    }

    dataFormat_ = static_cast<DataFormat>(dataFormat);
    width_ = width;
    height_ = height;
    kbitrate_ = kbitrate > 0 ? kbitrate : 5000;
    framerate_ = framerate > 0 ? framerate : 60;
    gop_ = gop;
    i444_ = (flags & kFlagI444) != 0;
    hdr10_ = (flags & kFlagHdr10) != 0;
    sdr10_ = (flags & kFlagSdr10) != 0;

    switch (dataFormat_) {
    case H264:
      codecGuid_ = NV_ENC_CODEC_H264_GUID;
      break;
    case H265:
      codecGuid_ = NV_ENC_CODEC_HEVC_GUID;
      break;
    case AV1:
      codecGuid_ = NV_ENC_CODEC_AV1_GUID;
      break;
    default:
      LOG_ERROR("Unsupported codec format: " + std::to_string(dataFormat));
      return false;
    }

    if (!native_.Init(luid, static_cast<ID3D11Device *>(handle), 1)) {
      LOG_ERROR("NativeDevice::Init failed");
      return false;
    }
    if (native_.GetVendor() != ADAPTER_VENDOR_NVIDIA) {
      LOG_TRACE("Adapter is not NVIDIA; skipping nvenc_native");
      return false;
    }

    if (nvenc_load_functions(&nvencLib_, nullptr) != 0 || !nvencLib_) {
      LOG_ERROR("nvenc_load_functions failed");
      return false;
    }

    std::memset(&fn_, 0, sizeof(fn_));
    fn_.version = NV_ENCODE_API_FUNCTION_LIST_VER;
    NVENCSTATUS st = nvencLib_->NvEncodeAPICreateInstance(&fn_);
    if (st != NV_ENC_SUCCESS) {
      LOG_ERROR("NvEncodeAPICreateInstance failed: " + std::to_string(st));
      return false;
    }

    NV_ENC_OPEN_ENCODE_SESSION_EX_PARAMS openParams = {};
    openParams.version = NV_ENC_OPEN_ENCODE_SESSION_EX_PARAMS_VER;
    openParams.deviceType = NV_ENC_DEVICE_TYPE_DIRECTX;
    openParams.device = native_.device_.Get();
    openParams.apiVersion = NVENCAPI_VERSION;

    st = fn_.nvEncOpenEncodeSessionEx(&openParams, &encoder_);
    if (st != NV_ENC_SUCCESS || !encoder_) {
      LOG_ERROR("nvEncOpenEncodeSessionEx failed: " + std::to_string(st));
      return false;
    }

    if (!CheckCodecSupported()) {
      LOG_WARN("Codec GUID not supported by this NVIDIA GPU");
      return false;
    }

    const bool cap10Bit = QueryCap(NV_ENC_CAPS_SUPPORT_10BIT_ENCODE) != 0;
    const bool capYuv444 = QueryCap(NV_ENC_CAPS_SUPPORT_YUV444_ENCODE) != 0;
    const int maxW = QueryCap(NV_ENC_CAPS_WIDTH_MAX);
    const int maxH = QueryCap(NV_ENC_CAPS_HEIGHT_MAX);
    if ((maxW > 0 && width_ > maxW) || (maxH > 0 && height_ > maxH)) {
      LOG_ERROR("Resolution exceeds NVENC max (" + std::to_string(maxW) + "x" +
                std::to_string(maxH) + ")");
      return false;
    }

    // Resolve modern capability ladder: keep 10-bit & 4:4:4 whenever hardware
    // supports it; fall back gracefully only when hardware lacks that cap.
    if (hdr10_ && (!cap10Bit || dataFormat_ == H264)) {
      LOG_ERROR("HDR10 requested but codec/GPU does not support 10-bit");
      return false;
    }

    use10Bit_ = false;
    use444_ = false;
    if (dataFormat_ == H265) {
      if (hdr10_) {
        use10Bit_ = true;
        use444_ = false;
      } else if (i444_ && capYuv444) {
        use444_ = true;
        use10Bit_ = sdr10_ && cap10Bit;
      } else if (sdr10_ && cap10Bit) {
        use10Bit_ = true;
        use444_ = false;
      }
    } else if (dataFormat_ == H264) {
      use10Bit_ = false;
      use444_ = i444_ && capYuv444;
    } else if (dataFormat_ == AV1) {
      // NVENC 12.1 AV1 supports 4:2:0 8-bit and 10-bit (no 4:4:4).
      use444_ = false;
      use10Bit_ = (hdr10_ || sdr10_) && cap10Bit;
    }

    // Select D3D11 input texture format & NVENC buffer format.
    if (use444_) {
      if (use10Bit_) {
        dxgiInputFmt_ = DXGI_FORMAT_R10G10B10A2_UNORM;
        nvBufferFmt_ = NV_ENC_BUFFER_FORMAT_ABGR10;
      } else {
        dxgiInputFmt_ = DXGI_FORMAT_B8G8R8A8_UNORM;
        nvBufferFmt_ = NV_ENC_BUFFER_FORMAT_ARGB;
      }
    } else if (use10Bit_) {
      dxgiInputFmt_ = DXGI_FORMAT_P010;
      nvBufferFmt_ = NV_ENC_BUFFER_FORMAT_YUV420_10BIT;
    } else {
      dxgiInputFmt_ = DXGI_FORMAT_NV12;
      nvBufferFmt_ = NV_ENC_BUFFER_FORMAT_NV12;
    }

    // Fetch ultra-low-latency preset config as baseline.
    NV_ENC_PRESET_CONFIG presetConfig = {};
    presetConfig.version = NV_ENC_PRESET_CONFIG_VER;
    presetConfig.presetCfg.version = NV_ENC_CONFIG_VER;

    st = fn_.nvEncGetEncodePresetConfigEx(
        encoder_, codecGuid_, NV_ENC_PRESET_P1_GUID,
        NV_ENC_TUNING_INFO_ULTRA_LOW_LATENCY, &presetConfig);
    if (st != NV_ENC_SUCCESS) {
      LOG_ERROR("nvEncGetEncodePresetConfigEx failed: " + std::to_string(st));
      return false;
    }

    encodeConfig_ = presetConfig.presetCfg;
    encodeConfig_.version = NV_ENC_CONFIG_VER;
    encodeConfig_.gopLength =
        (gop_ > 0 && gop_ < MAX_GOP) ? static_cast<uint32_t>(gop_)
                                     : NVENC_INFINITE_GOPLENGTH;
    encodeConfig_.frameIntervalP = 1; // IPPP..., zero B-frames

    // Tight CBR low-latency rate control (preserving bandwidth <-> bitrate interaction).
    uint32_t bitRate = static_cast<uint32_t>(
        std::min<int64_t>(static_cast<int64_t>(kbitrate_) * 1000LL, UINT32_MAX));
    uint32_t vbvSize = CalcLowLatencyVbvBytes(kbitrate_, framerate_);
    encodeConfig_.rcParams.version = NV_ENC_RC_PARAMS_VER;
    encodeConfig_.rcParams.rateControlMode = NV_ENC_PARAMS_RC_CBR;
    encodeConfig_.rcParams.averageBitRate = bitRate;
    encodeConfig_.rcParams.maxBitRate = bitRate;
    encodeConfig_.rcParams.vbvBufferSize = vbvSize;
    encodeConfig_.rcParams.vbvInitialDelay = vbvSize;
    encodeConfig_.rcParams.zeroReorderDelay = 1;
    encodeConfig_.rcParams.multiPass = NV_ENC_MULTI_PASS_DISABLED;
    encodeConfig_.rcParams.lowDelayKeyFrameScale = 1;
    encodeConfig_.rcParams.enableLookahead = 0;

    ConfigureCodecSpecific();

    std::memset(&initParams_, 0, sizeof(initParams_));
    initParams_.version = NV_ENC_INITIALIZE_PARAMS_VER;
    initParams_.encodeGUID = codecGuid_;
    initParams_.presetGUID = NV_ENC_PRESET_P1_GUID;
    initParams_.tuningInfo = NV_ENC_TUNING_INFO_ULTRA_LOW_LATENCY;
    initParams_.encodeWidth = static_cast<uint32_t>(width_);
    initParams_.encodeHeight = static_cast<uint32_t>(height_);
    initParams_.darWidth = static_cast<uint32_t>(width_);
    initParams_.darHeight = static_cast<uint32_t>(height_);
    initParams_.frameRateNum = static_cast<uint32_t>(framerate_);
    initParams_.frameRateDen = 1;
    initParams_.enablePTD = 1;
    initParams_.enableEncodeAsync = 0;
    initParams_.encodeConfig = &encodeConfig_;

    st = fn_.nvEncInitializeEncoder(encoder_, &initParams_);
    if (st != NV_ENC_SUCCESS) {
      LOG_ERROR("nvEncInitializeEncoder failed: " + std::to_string(st) +
                " (fmt=" + std::to_string(dataFormat) +
                " 10bit=" + std::to_string(use10Bit_) +
                " 444=" + std::to_string(use444_) +
                " hdr10=" + std::to_string(hdr10_) + ")");
      return false;
    }

    // Create persistent GPU input texture & register once with NVENC.
    D3D11_TEXTURE2D_DESC desc = {};
    desc.Width = static_cast<UINT>(width_);
    desc.Height = static_cast<UINT>(height_);
    desc.MipLevels = 1;
    desc.ArraySize = 1;
    desc.Format = dxgiInputFmt_;
    desc.SampleDesc.Count = 1;
    desc.SampleDesc.Quality = 0;
    desc.Usage = D3D11_USAGE_DEFAULT;
    desc.BindFlags = D3D11_BIND_RENDER_TARGET | D3D11_BIND_SHADER_RESOURCE;
    desc.CPUAccessFlags = 0;
    desc.MiscFlags = 0;

    HRESULT hr = native_.device_->CreateTexture2D(&desc, nullptr, &inputTex_);
    if (FAILED(hr) || !inputTex_) {
      // Some drivers disallow SHADER_RESOURCE on P010/NV12; retry with RTV only.
      desc.BindFlags = D3D11_BIND_RENDER_TARGET;
      hr = native_.device_->CreateTexture2D(&desc, nullptr, &inputTex_);
    }
    if (FAILED(hr) || !inputTex_) {
      LOG_ERROR("CreateTexture2D for NVENC input failed: hr=" +
                std::to_string(hr));
      return false;
    }

    NV_ENC_REGISTER_RESOURCE reg = {};
    reg.version = NV_ENC_REGISTER_RESOURCE_VER;
    reg.resourceType = NV_ENC_INPUT_RESOURCE_TYPE_DIRECTX;
    reg.width = static_cast<uint32_t>(width_);
    reg.height = static_cast<uint32_t>(height_);
    reg.pitch = 0;
    reg.subResourceIndex = 0;
    reg.resourceToRegister = inputTex_.Get();
    reg.bufferFormat = nvBufferFmt_;
    reg.bufferUsage = NV_ENC_INPUT_IMAGE;

    st = fn_.nvEncRegisterResource(encoder_, &reg);
    if (st != NV_ENC_SUCCESS || !reg.registeredResource) {
      LOG_ERROR("nvEncRegisterResource failed: " + std::to_string(st));
      return false;
    }
    registeredResource_ = reg.registeredResource;

    NV_ENC_CREATE_BITSTREAM_BUFFER bsBuf = {};
    bsBuf.version = NV_ENC_CREATE_BITSTREAM_BUFFER_VER;
    st = fn_.nvEncCreateBitstreamBuffer(encoder_, &bsBuf);
    if (st != NV_ENC_SUCCESS || !bsBuf.bitstreamBuffer) {
      LOG_ERROR("nvEncCreateBitstreamBuffer failed: " + std::to_string(st));
      return false;
    }
    bitstreamBuffer_ = bsBuf.bitstreamBuffer;

    LOG_INFO("Initialized native NVENC: codec=" + std::to_string(dataFormat) +
             " " + std::to_string(width_) + "x" + std::to_string(height_) +
             "@" + std::to_string(framerate_) + "fps " +
             std::to_string(kbitrate_) + "kbps 10bit=" +
             std::to_string(use10Bit_) + " 444=" + std::to_string(use444_) +
             " hdr10=" + std::to_string(hdr10_) +
             " sdr10=" + std::to_string(sdr10_));
    return true;
  }

  int Encode(ID3D11Texture2D *inTex, NvencNativeEncodeCallback callback,
             const void *obj, int64_t ms) {
    if (!encoder_ || !inTex || !callback) return -1;
    if (CheckDeviceLost()) {
      hasLastFrame_ = false;
      return -1;
    }

    ID3D11Texture2D *localSrc = PrepareLocalTexture(inTex);
    if (!localSrc) {
      hasLastFrame_ = false;
      return -1;
    }

    if (!ConvertToInputTexture(localSrc)) {
      hasLastFrame_ = false;
      return -1;
    }

    int rc = SubmitAndEmit(callback, obj, ms);
    hasLastFrame_ = (rc == 0);
    return rc;
  }

  int EncodeRepeat(NvencNativeEncodeCallback callback, const void *obj,
                   int64_t ms) {
    if (!encoder_ || !callback || !hasLastFrame_) return -1;
    if (CheckDeviceLost()) {
      hasLastFrame_ = false;
      return -1;
    }
    // inputTex_ already holds the last successfully prepared GPU frame.
    return SubmitAndEmit(callback, obj, ms);
  }

  int SetBitrate(int32_t kbs) {
    if (!encoder_ || kbs <= 0) return -1;
    if (CheckDeviceLost()) return -1;
    if (kbs == kbitrate_) return 0;

    uint32_t bitRate = static_cast<uint32_t>(
        std::min<int64_t>(static_cast<int64_t>(kbs) * 1000LL, UINT32_MAX));
    uint32_t vbvSize = CalcLowLatencyVbvBytes(kbs, framerate_);

    NV_ENC_CONFIG nextCfg = encodeConfig_;
    nextCfg.rcParams.averageBitRate = bitRate;
    nextCfg.rcParams.maxBitRate = bitRate;
    nextCfg.rcParams.vbvBufferSize = vbvSize;
    nextCfg.rcParams.vbvInitialDelay = vbvSize;

    NV_ENC_INITIALIZE_PARAMS nextInit = initParams_;
    nextInit.encodeConfig = &nextCfg;

    NV_ENC_RECONFIGURE_PARAMS reconfig = {};
    reconfig.version = NV_ENC_RECONFIGURE_PARAMS_VER;
    reconfig.reInitEncodeParams = nextInit;
    reconfig.resetEncoder = 0;
    reconfig.forceIDR = 0;

    NVENCSTATUS st = fn_.nvEncReconfigureEncoder(encoder_, &reconfig);
    if (st != NV_ENC_SUCCESS) {
      LOG_WARN("nvEncReconfigureEncoder(bitrate=" + std::to_string(kbs) +
               "k) failed: " + std::to_string(st));
      return -1;
    }

    kbitrate_ = kbs;
    encodeConfig_ = nextCfg;
    initParams_ = nextInit;
    initParams_.encodeConfig = &encodeConfig_;
    return 0;
  }

  int SetFramerate(int32_t fps) {
    if (!encoder_ || fps <= 0) return -1;
    if (CheckDeviceLost()) return -1;
    if (fps == framerate_) return 0;

    uint32_t vbvSize = CalcLowLatencyVbvBytes(kbitrate_, fps);

    NV_ENC_CONFIG nextCfg = encodeConfig_;
    nextCfg.rcParams.vbvBufferSize = vbvSize;
    nextCfg.rcParams.vbvInitialDelay = vbvSize;

    NV_ENC_INITIALIZE_PARAMS nextInit = initParams_;
    nextInit.frameRateNum = static_cast<uint32_t>(fps);
    nextInit.frameRateDen = 1;
    nextInit.encodeConfig = &nextCfg;

    NV_ENC_RECONFIGURE_PARAMS reconfig = {};
    reconfig.version = NV_ENC_RECONFIGURE_PARAMS_VER;
    reconfig.reInitEncodeParams = nextInit;
    reconfig.resetEncoder = 0;
    reconfig.forceIDR = 0;

    NVENCSTATUS st = fn_.nvEncReconfigureEncoder(encoder_, &reconfig);
    if (st != NV_ENC_SUCCESS) {
      LOG_WARN("nvEncReconfigureEncoder(fps=" + std::to_string(fps) +
               ") failed: " + std::to_string(st));
      return -1;
    }

    framerate_ = fps;
    encodeConfig_ = nextCfg;
    initParams_ = nextInit;
    initParams_.encodeConfig = &encodeConfig_;
    return 0;
  }

  void Destroy() {
    if (encoder_) {
      if (bitstreamBuffer_) {
        fn_.nvEncDestroyBitstreamBuffer(encoder_, bitstreamBuffer_);
        bitstreamBuffer_ = nullptr;
      }
      if (registeredResource_) {
        fn_.nvEncUnregisterResource(encoder_, registeredResource_);
        registeredResource_ = nullptr;
      }
      fn_.nvEncDestroyEncoder(encoder_);
      encoder_ = nullptr;
    }
    inputTex_.Reset();
    crossGpuUploadTex_.Reset();
    crossGpuStagingTex_.Reset();
    crossGpuSrcDevice_.Reset();
    if (nvencLib_) {
      nvenc_free_functions(&nvencLib_);
      nvencLib_ = nullptr;
    }
    hasLastFrame_ = false;
  }

private:
  bool CheckDeviceLost() const {
    if (!native_.device_) return true;
    HRESULT reason = native_.device_->GetDeviceRemovedReason();
    if (reason != S_OK) {
      LOG_ERROR("D3D11 device lost: hr=" + std::to_string(reason));
      return true;
    }
    return false;
  }

  bool CheckCodecSupported() {
    uint32_t count = 0;
    if (fn_.nvEncGetEncodeGUIDCount(encoder_, &count) != NV_ENC_SUCCESS ||
        count == 0) {
      return false;
    }
    std::vector<GUID> guids(count);
    uint32_t outCount = 0;
    if (fn_.nvEncGetEncodeGUIDs(encoder_, guids.data(), count, &outCount) !=
        NV_ENC_SUCCESS) {
      return false;
    }
    for (uint32_t i = 0; i < outCount; ++i) {
      if (IsSameGuid(guids[i], codecGuid_)) return true;
    }
    return false;
  }

  int QueryCap(NV_ENC_CAPS cap) {
    NV_ENC_CAPS_PARAM param = {};
    param.version = NV_ENC_CAPS_PARAM_VER;
    param.capsToQuery = cap;
    int val = 0;
    if (fn_.nvEncGetEncodeCaps(encoder_, codecGuid_, &param, &val) !=
        NV_ENC_SUCCESS) {
      return 0;
    }
    return val;
  }

  void ConfigureCodecSpecific() {
    if (dataFormat_ == H265) {
      auto &hevc = encodeConfig_.encodeCodecConfig.hevcConfig;
      if (use444_) {
        encodeConfig_.profileGUID = NV_ENC_HEVC_PROFILE_FREXT_GUID;
        hevc.chromaFormatIDC = 3;
        hevc.pixelBitDepthMinus8 = use10Bit_ ? 2 : 0;
      } else if (use10Bit_) {
        encodeConfig_.profileGUID = NV_ENC_HEVC_PROFILE_MAIN10_GUID;
        hevc.chromaFormatIDC = 1;
        hevc.pixelBitDepthMinus8 = 2;
      } else {
        encodeConfig_.profileGUID = NV_ENC_HEVC_PROFILE_MAIN_GUID;
        hevc.chromaFormatIDC = 1;
        hevc.pixelBitDepthMinus8 = 0;
      }
      hevc.idrPeriod = encodeConfig_.gopLength;
      hevc.repeatSPSPPS = 1;

      auto &vui = hevc.hevcVUIParameters;
      vui.videoSignalTypePresentFlag = 1;
      vui.videoFormat = NV_ENC_VUI_VIDEO_FORMAT_UNSPECIFIED;
      vui.videoFullRangeFlag = 0; // Studio/limited range (matches P010/NV12)
      vui.colourDescriptionPresentFlag = 1;
      if (hdr10_) {
        vui.colourPrimaries = NV_ENC_VUI_COLOR_PRIMARIES_BT2020;
        vui.transferCharacteristics = NV_ENC_VUI_TRANSFER_CHARACTERISTIC_SMPTE2084;
        vui.colourMatrix = NV_ENC_VUI_MATRIX_COEFFS_BT2020_NCL;
      } else {
        vui.colourPrimaries = NV_ENC_VUI_COLOR_PRIMARIES_BT709;
        vui.transferCharacteristics = NV_ENC_VUI_TRANSFER_CHARACTERISTIC_SRGB;
        vui.colourMatrix = NV_ENC_VUI_MATRIX_COEFFS_BT709;
      }
    } else if (dataFormat_ == H264) {
      auto &h264 = encodeConfig_.encodeCodecConfig.h264Config;
      if (use444_) {
        encodeConfig_.profileGUID = NV_ENC_H264_PROFILE_HIGH_444_GUID;
        h264.chromaFormatIDC = 3;
      } else {
        encodeConfig_.profileGUID = NV_ENC_H264_PROFILE_HIGH_GUID;
        h264.chromaFormatIDC = 1;
      }
      h264.idrPeriod = encodeConfig_.gopLength;
      h264.repeatSPSPPS = 1;

      auto &vui = h264.h264VUIParameters;
      vui.videoSignalTypePresentFlag = 1;
      vui.videoFormat = NV_ENC_VUI_VIDEO_FORMAT_UNSPECIFIED;
      vui.videoFullRangeFlag = 0;
      vui.colourDescriptionPresentFlag = 1;
      vui.colourPrimaries = NV_ENC_VUI_COLOR_PRIMARIES_BT709;
      vui.transferCharacteristics = NV_ENC_VUI_TRANSFER_CHARACTERISTIC_SRGB;
      vui.colourMatrix = NV_ENC_VUI_MATRIX_COEFFS_BT709;
    } else if (dataFormat_ == AV1) {
      auto &av1 = encodeConfig_.encodeCodecConfig.av1Config;
      encodeConfig_.profileGUID = NV_ENC_AV1_PROFILE_MAIN_GUID;
      av1.chromaFormatIDC = 1;
      av1.inputPixelBitDepthMinus8 = use10Bit_ ? 2 : 0;
      av1.pixelBitDepthMinus8 = use10Bit_ ? 2 : 0;
      av1.idrPeriod = encodeConfig_.gopLength;
      av1.repeatSeqHdr = 1;
      av1.colorRange = 0;
      if (hdr10_) {
        av1.colorPrimaries = NV_ENC_VUI_COLOR_PRIMARIES_BT2020;
        av1.transferCharacteristics = NV_ENC_VUI_TRANSFER_CHARACTERISTIC_SMPTE2084;
        av1.matrixCoefficients = NV_ENC_VUI_MATRIX_COEFFS_BT2020_NCL;
      } else {
        av1.colorPrimaries = NV_ENC_VUI_COLOR_PRIMARIES_BT709;
        av1.transferCharacteristics = NV_ENC_VUI_TRANSFER_CHARACTERISTIC_SRGB;
        av1.matrixCoefficients = NV_ENC_VUI_MATRIX_COEFFS_BT709;
      }
    }
  }

  // Ensures texture resides on native_.device_. Zero-copy on same device;
  // handles hybrid/multi-GPU setups via shared handle or staging bridge.
  ID3D11Texture2D *PrepareLocalTexture(ID3D11Texture2D *inTex) {
    ComPtr<ID3D11Device> texDev;
    inTex->GetDevice(&texDev);
    if (texDev.Get() == native_.device_.Get()) {
      return inTex;
    }

    // Try DXGI shared handle first (zero-copy across same-adapter devices).
    ComPtr<IDXGIResource> dxgiRes;
    if (SUCCEEDED(inTex->QueryInterface(IID_PPV_ARGS(&dxgiRes)))) {
      HANDLE sharedHandle = nullptr;
      if (SUCCEEDED(dxgiRes->GetSharedHandle(&sharedHandle)) && sharedHandle) {
        ComPtr<ID3D11Texture2D> opened;
        if (SUCCEEDED(native_.device_->OpenSharedResource(
                sharedHandle, IID_PPV_ARGS(&opened))) &&
            opened) {
          openedSharedTex_ = opened;
          return openedSharedTex_.Get();
        }
      }
    }

    // Cross-adapter fallback (e.g., AMD iGPU desktop -> NVIDIA dGPU NVENC).
    D3D11_TEXTURE2D_DESC srcDesc = {};
    inTex->GetDesc(&srcDesc);
    if (!crossGpuStagingTex_ || crossGpuSrcDevice_.Get() != texDev.Get() ||
        crossGpuStagingDesc_.Width != srcDesc.Width ||
        crossGpuStagingDesc_.Height != srcDesc.Height ||
        crossGpuStagingDesc_.Format != srcDesc.Format) {
      crossGpuStagingTex_.Reset();
      crossGpuUploadTex_.Reset();
      crossGpuSrcDevice_ = texDev;
      crossGpuStagingDesc_ = srcDesc;

      D3D11_TEXTURE2D_DESC stDesc = srcDesc;
      stDesc.MipLevels = 1;
      stDesc.ArraySize = 1;
      stDesc.Usage = D3D11_USAGE_STAGING;
      stDesc.BindFlags = 0;
      stDesc.CPUAccessFlags = D3D11_CPU_ACCESS_READ;
      stDesc.MiscFlags = 0;
      if (FAILED(texDev->CreateTexture2D(&stDesc, nullptr, &crossGpuStagingTex_))) {
        return nullptr;
      }

      D3D11_TEXTURE2D_DESC upDesc = srcDesc;
      upDesc.MipLevels = 1;
      upDesc.ArraySize = 1;
      upDesc.Usage = D3D11_USAGE_DEFAULT;
      upDesc.BindFlags = D3D11_BIND_SHADER_RESOURCE | D3D11_BIND_RENDER_TARGET;
      upDesc.CPUAccessFlags = 0;
      upDesc.MiscFlags = 0;
      if (FAILED(native_.device_->CreateTexture2D(&upDesc, nullptr,
                                                  &crossGpuUploadTex_))) {
        upDesc.BindFlags = D3D11_BIND_SHADER_RESOURCE;
        if (FAILED(native_.device_->CreateTexture2D(&upDesc, nullptr,
                                                    &crossGpuUploadTex_))) {
          return nullptr;
        }
      }
    }

    ComPtr<ID3D11DeviceContext> srcCtx;
    texDev->GetImmediateContext(&srcCtx);
    if (!srcCtx) return nullptr;
    srcCtx->CopySubresourceRegion(crossGpuStagingTex_.Get(), 0, 0, 0, 0, inTex,
                                  0, nullptr);
    D3D11_MAPPED_SUBRESOURCE mapped = {};
    if (FAILED(srcCtx->Map(crossGpuStagingTex_.Get(), 0, D3D11_MAP_READ, 0,
                           &mapped))) {
      return nullptr;
    }
    native_.context_->UpdateSubresource(crossGpuUploadTex_.Get(), 0, nullptr,
                                        mapped.pData, mapped.RowPitch, 0);
    srcCtx->Unmap(crossGpuStagingTex_.Get(), 0);
    return crossGpuUploadTex_.Get();
  }

  bool ConvertToInputTexture(ID3D11Texture2D *srcTex) {
    D3D11_TEXTURE2D_DESC srcDesc = {};
    srcTex->GetDesc(&srcDesc);

    // Fast path: exact format & dimensions match -> pure GPU copy.
    if (srcDesc.Format == dxgiInputFmt_ &&
        static_cast<int32_t>(srcDesc.Width) == width_ &&
        static_cast<int32_t>(srcDesc.Height) == height_) {
      native_.context_->CopySubresourceRegion(inputTex_.Get(), 0, 0, 0, 0,
                                              srcTex, 0, nullptr);
      return true;
    }

    if (dxgiInputFmt_ == DXGI_FORMAT_P010) {
      DXGI_COLOR_SPACE_TYPE csIn =
          hdr10_ ? DXGI_COLOR_SPACE_RGB_FULL_G10_NONE_P709
                 : DXGI_COLOR_SPACE_RGB_FULL_G22_NONE_P709;
      DXGI_COLOR_SPACE_TYPE csOut =
          hdr10_ ? DXGI_COLOR_SPACE_YCBCR_STUDIO_G2084_LEFT_P2020
                 : DXGI_COLOR_SPACE_YCBCR_STUDIO_G22_LEFT_P709;
      if (srcDesc.Format == DXGI_FORMAT_R10G10B10A2_UNORM && hdr10_) {
        csIn = DXGI_COLOR_SPACE_RGB_FULL_G2084_NONE_P2020;
      }
      return native_.BgraToNv12(srcTex, inputTex_.Get(), width_, height_, csIn,
                                csOut);
    }

    if (dxgiInputFmt_ == DXGI_FORMAT_NV12) {
      return native_.BgraToNv12(
          srcTex, inputTex_.Get(), width_, height_,
          DXGI_COLOR_SPACE_RGB_FULL_G22_NONE_P709,
          DXGI_COLOR_SPACE_YCBCR_STUDIO_G22_LEFT_P709);
    }

    // 4:4:4 RGB input (DXGI_FORMAT_B8G8R8A8_UNORM or DXGI_FORMAT_R10G10B10A2_UNORM)
    // Use D3D11 VideoProcessor for scaling / format conversion when needed.
    D3D11_VIDEO_PROCESSOR_CONTENT_DESC vpDesc = {};
    vpDesc.InputFrameFormat = D3D11_VIDEO_FRAME_FORMAT_PROGRESSIVE;
    vpDesc.InputWidth = srcDesc.Width;
    vpDesc.InputHeight = srcDesc.Height;
    vpDesc.OutputWidth = static_cast<UINT>(width_);
    vpDesc.OutputHeight = static_cast<UINT>(height_);
    vpDesc.Usage = D3D11_VIDEO_USAGE_PLAYBACK_NORMAL;

    DXGI_COLOR_SPACE_TYPE csIn =
        (srcDesc.Format == DXGI_FORMAT_R16G16B16A16_FLOAT)
            ? DXGI_COLOR_SPACE_RGB_FULL_G10_NONE_P709
            : DXGI_COLOR_SPACE_RGB_FULL_G22_NONE_P709;
    DXGI_COLOR_SPACE_TYPE csOut = DXGI_COLOR_SPACE_RGB_FULL_G22_NONE_P709;
    return native_.Process(srcTex, inputTex_.Get(), width_, height_, vpDesc,
                           csIn, csOut, 0);
  }

  int SubmitAndEmit(NvencNativeEncodeCallback callback, const void *obj,
                    int64_t ms) {
    NV_ENC_MAP_INPUT_RESOURCE map = {};
    map.version = NV_ENC_MAP_INPUT_RESOURCE_VER;
    map.registeredResource = registeredResource_;

    NVENCSTATUS st = fn_.nvEncMapInputResource(encoder_, &map);
    if (st != NV_ENC_SUCCESS || !map.mappedResource) {
      LOG_ERROR("nvEncMapInputResource failed: " + std::to_string(st));
      return -1;
    }

    NV_ENC_PIC_PARAMS pic = {};
    pic.version = NV_ENC_PIC_PARAMS_VER;
    pic.inputWidth = static_cast<uint32_t>(width_);
    pic.inputHeight = static_cast<uint32_t>(height_);
    pic.inputPitch = static_cast<uint32_t>(width_);
    pic.inputBuffer = map.mappedResource;
    pic.outputBitstream = bitstreamBuffer_;
    pic.bufferFmt = nvBufferFmt_;
    pic.pictureStruct = NV_ENC_PIC_STRUCT_FRAME;
    pic.inputTimeStamp = static_cast<uint64_t>(ms);
    pic.frameIdx = frameIdx_++;

    st = fn_.nvEncEncodePicture(encoder_, &pic);
    if (st != NV_ENC_SUCCESS) {
      fn_.nvEncUnmapInputResource(encoder_, map.mappedResource);
      LOG_ERROR("nvEncEncodePicture failed: " + std::to_string(st));
      return -1;
    }

    NV_ENC_LOCK_BITSTREAM lock = {};
    lock.version = NV_ENC_LOCK_BITSTREAM_VER;
    lock.outputBitstream = bitstreamBuffer_;
    st = fn_.nvEncLockBitstream(encoder_, &lock);
    if (st != NV_ENC_SUCCESS) {
      fn_.nvEncUnmapInputResource(encoder_, map.mappedResource);
      LOG_ERROR("nvEncLockBitstream failed: " + std::to_string(st));
      return -1;
    }

    int emitErr = 0;
    if (lock.bitstreamBufferPtr && lock.bitstreamSizeInBytes > 0) {
      const int32_t isKey =
          (lock.pictureType == NV_ENC_PIC_TYPE_IDR ||
           lock.pictureType == NV_ENC_PIC_TYPE_I)
              ? 1
              : 0;
      callback(static_cast<const uint8_t *>(lock.bitstreamBufferPtr),
               static_cast<int32_t>(lock.bitstreamSizeInBytes), isKey, obj,
               static_cast<int64_t>(lock.outputTimeStamp));
    } else {
      emitErr = -1;
    }

    fn_.nvEncUnlockBitstream(encoder_, bitstreamBuffer_);
    fn_.nvEncUnmapInputResource(encoder_, map.mappedResource);
    return emitErr;
  }

  NativeDevice native_;
  NvencFunctions *nvencLib_ = nullptr;
  NV_ENCODE_API_FUNCTION_LIST fn_ = {};
  void *encoder_ = nullptr;

  DataFormat dataFormat_ = H265;
  GUID codecGuid_ = {};
  int32_t width_ = 0;
  int32_t height_ = 0;
  int32_t kbitrate_ = 0;
  int32_t framerate_ = 60;
  int32_t gop_ = MAX_GOP;
  bool i444_ = false;
  bool hdr10_ = false;
  bool sdr10_ = false;
  bool use10Bit_ = false;
  bool use444_ = false;

  DXGI_FORMAT dxgiInputFmt_ = DXGI_FORMAT_NV12;
  NV_ENC_BUFFER_FORMAT nvBufferFmt_ = NV_ENC_BUFFER_FORMAT_NV12;

  NV_ENC_CONFIG encodeConfig_ = {};
  NV_ENC_INITIALIZE_PARAMS initParams_ = {};

  ComPtr<ID3D11Texture2D> inputTex_;
  NV_ENC_REGISTERED_PTR registeredResource_ = nullptr;
  NV_ENC_OUTPUT_PTR bitstreamBuffer_ = nullptr;

  // Cross-device / cross-adapter helpers
  ComPtr<ID3D11Texture2D> openedSharedTex_;
  ComPtr<ID3D11Device> crossGpuSrcDevice_;
  ComPtr<ID3D11Texture2D> crossGpuStagingTex_;
  ComPtr<ID3D11Texture2D> crossGpuUploadTex_;
  D3D11_TEXTURE2D_DESC crossGpuStagingDesc_ = {};

  uint32_t frameIdx_ = 0;
  bool hasLastFrame_ = false;
};

} // namespace

extern "C" {

void *nvenc_native_new_encoder(void *handle, int64_t luid, int32_t dataFormat,
                               int32_t width, int32_t height, int32_t kbitrate,
                               int32_t framerate, int32_t gop,
                               int32_t flags) {
  try {
    auto *enc = new NvencNativeEncoder();
    if (!enc->Init(handle, luid, dataFormat, width, height, kbitrate, framerate,
                   gop, flags)) {
      delete enc;
      return nullptr;
    }
    return enc;
  } catch (...) {
    LOG_ERROR("nvenc_native_new_encoder: unhandled exception");
    return nullptr;
  }
}

int nvenc_native_encode(void *encoder, void *tex,
                        NvencNativeEncodeCallback callback, const void *obj,
                        int64_t ms) {
  if (!encoder) return -1;
  try {
    return static_cast<NvencNativeEncoder *>(encoder)->Encode(
        static_cast<ID3D11Texture2D *>(tex), callback, obj, ms);
  } catch (...) {
    LOG_ERROR("nvenc_native_encode: unhandled exception");
    return -1;
  }
}

int nvenc_native_encode_repeat(void *encoder,
                               NvencNativeEncodeCallback callback,
                               const void *obj, int64_t ms) {
  if (!encoder) return -1;
  try {
    return static_cast<NvencNativeEncoder *>(encoder)->EncodeRepeat(callback,
                                                                    obj, ms);
  } catch (...) {
    LOG_ERROR("nvenc_native_encode_repeat: unhandled exception");
    return -1;
  }
}

int nvenc_native_set_bitrate(void *encoder, int32_t kbs) {
  if (!encoder) return -1;
  try {
    return static_cast<NvencNativeEncoder *>(encoder)->SetBitrate(kbs);
  } catch (...) {
    LOG_ERROR("nvenc_native_set_bitrate: unhandled exception");
    return -1;
  }
}

int nvenc_native_set_framerate(void *encoder, int32_t framerate) {
  if (!encoder) return -1;
  try {
    return static_cast<NvencNativeEncoder *>(encoder)->SetFramerate(framerate);
  } catch (...) {
    LOG_ERROR("nvenc_native_set_framerate: unhandled exception");
    return -1;
  }
}

void nvenc_native_destroy_encoder(void *encoder) {
  if (!encoder) return;
  try {
    delete static_cast<NvencNativeEncoder *>(encoder);
  } catch (...) {
    LOG_ERROR("nvenc_native_destroy_encoder: unhandled exception");
  }
}

} // extern "C"
