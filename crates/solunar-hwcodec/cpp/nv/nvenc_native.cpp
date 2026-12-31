// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 SolunarDesk Contributors (ChuaKhunngan/SolunarDesk)

// Native Direct3D11 + NVENC 12.1 zero-copy encoder for Windows NVIDIA GPUs.
// Bypasses FFmpeg entirely on the hot path while supporting H.265 / H.264 / AV1,
// 10-bit SDR (Main10 + BT.709/sRGB VUI), 10-bit HDR10 (Main10 + BT.2020/PQ VUI),
// 8-bit/10-bit YUV 4:4:4 (with capability ladder), seamless dynamic runtime
// control (bitrate/fps/VBV/max-frame-cap/QP-bounds/forced-IDR), and per-frame
// hardware telemetry for upper-layer adaptive frame pacing & SLNP feedback.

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

static int64_t QpcNow() {
  LARGE_INTEGER li;
  QueryPerformanceCounter(&li);
  return li.QuadPart;
}

static uint32_t QpcElapsedUs(int64_t start, int64_t end) {
  static int64_t freq = []() {
    LARGE_INTEGER f;
    QueryPerformanceFrequency(&f);
    return f.QuadPart > 0 ? f.QuadPart : 1LL;
  }();
  if (end <= start) return 0;
  int64_t us = ((end - start) * 1000000LL) / freq;
  return us > UINT32_MAX ? UINT32_MAX : static_cast<uint32_t>(us);
}

static uint32_t CalcVbvBits(int32_t kbs, int32_t fps, int32_t vbvWindowMs,
                            int32_t maxFrameBytes) {
  int64_t safe_kbs = kbs > 0 ? kbs : 1000;
  int64_t bit_rate = safe_kbs * 1000LL;
  int64_t safe_fps = fps >= 15 ? fps : 15;
  int64_t vbv = 0;
  if (vbvWindowMs > 0) {
    vbv = (bit_rate * static_cast<int64_t>(vbvWindowMs)) / 1000LL;
  } else {
    // Default ~1.5 frames VBV window for tight CBR ultra-low-latency streaming.
    vbv = (bit_rate * 3LL) / (safe_fps * 2LL);
    if (vbv < 160000LL) vbv = 160000LL;
  }
  if (maxFrameBytes > 0) {
    int64_t cap_bits = static_cast<int64_t>(maxFrameBytes) * 8LL;
    if (cap_bits < vbv) vbv = cap_bits;
  }
  if (vbv < 64000LL) vbv = 64000LL;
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
    const int minW = QueryCap(NV_ENC_CAPS_WIDTH_MIN);
    const int minH = QueryCap(NV_ENC_CAPS_HEIGHT_MIN);
    const int maxW = QueryCap(NV_ENC_CAPS_WIDTH_MAX);
    const int maxH = QueryCap(NV_ENC_CAPS_HEIGHT_MAX);
    if ((minW > 0 && width_ < minW) || (minH > 0 && height_ < minH) ||
        (maxW > 0 && width_ > maxW) || (maxH > 0 && height_ > maxH)) {
      LOG_ERROR("Resolution " + std::to_string(width_) + "x" +
                std::to_string(height_) + " outside NVENC bounds (" +
                std::to_string(minW) + "x" + std::to_string(minH) + " .. " +
                std::to_string(maxW) + "x" + std::to_string(maxH) + ")");
      return false;
    }

    if (hdr10_ && (!cap10Bit || dataFormat_ == H264)) {
      LOG_WARN("HDR10 requested but codec/GPU does not support 10-bit");
      return false;
    }

    // Ordered capability ladder across modern NVIDIA GPU tiers (GTX 16 / RTX 20 /
    // 30 / 40 / 50). HDR10 never silently downgrades to SDR here (so VRamEncoder
    // can latch HDR10 unsupported and fall back cleanly); SDR 10-bit and 4:4:4
    // step down within native NVENC so lower-tier GPUs stay zero-copy.
    struct FormatAttempt {
      bool use10Bit;
      bool use444;
    };
    std::vector<FormatAttempt> ladder;
    if (dataFormat_ == H265) {
      if (hdr10_) {
        if (i444_ && capYuv444 && cap10Bit) {
          ladder.push_back({true, true});
        }
        ladder.push_back({true, false});
      } else if (i444_ && capYuv444) {
        if (sdr10_ && cap10Bit) ladder.push_back({true, true});
        ladder.push_back({false, true});
        if (sdr10_ && cap10Bit) ladder.push_back({true, false});
        ladder.push_back({false, false});
      } else if (sdr10_ && cap10Bit) {
        ladder.push_back({true, false});
        ladder.push_back({false, false});
      } else {
        ladder.push_back({false, false});
      }
    } else if (dataFormat_ == H264) {
      if (i444_ && capYuv444) {
        ladder.push_back({false, true});
      }
      ladder.push_back({false, false});
    } else if (dataFormat_ == AV1) {
      if (hdr10_) {
        ladder.push_back({true, false});
      } else if (sdr10_ && cap10Bit) {
        ladder.push_back({true, false});
        ladder.push_back({false, false});
      } else {
        ladder.push_back({false, false});
      }
    }

    struct PresetChoice {
      GUID preset;
      NV_ENC_TUNING_INFO tuning;
    };
    const PresetChoice presetChoices[] = {
        {NV_ENC_PRESET_P1_GUID, NV_ENC_TUNING_INFO_ULTRA_LOW_LATENCY},
        {NV_ENC_PRESET_P1_GUID, NV_ENC_TUNING_INFO_LOW_LATENCY},
        {NV_ENC_PRESET_P3_GUID, NV_ENC_TUNING_INFO_ULTRA_LOW_LATENCY},
        {NV_ENC_PRESET_P4_GUID, NV_ENC_TUNING_INFO_LOW_LATENCY},
    };

    bool initialized = false;
    for (size_t idx = 0; idx < ladder.size(); ++idx) {
      const auto &cand = ladder[idx];
      if (idx > 0) {
        ResetEncoderSessionOnly();
        NV_ENC_OPEN_ENCODE_SESSION_EX_PARAMS reopenParams = {};
        reopenParams.version = NV_ENC_OPEN_ENCODE_SESSION_EX_PARAMS_VER;
        reopenParams.deviceType = NV_ENC_DEVICE_TYPE_DIRECTX;
        reopenParams.device = native_.device_.Get();
        reopenParams.apiVersion = NVENCAPI_VERSION;
        if (fn_.nvEncOpenEncodeSessionEx(&reopenParams, &encoder_) !=
                NV_ENC_SUCCESS ||
            !encoder_) {
          LOG_ERROR("nvEncOpenEncodeSessionEx failed during fallback ladder");
          return false;
        }
      }

      use10Bit_ = cand.use10Bit;
      use444_ = cand.use444;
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

      NV_ENC_PRESET_CONFIG presetConfig = {};
      GUID chosenPreset = NV_ENC_PRESET_P1_GUID;
      NV_ENC_TUNING_INFO chosenTuning = NV_ENC_TUNING_INFO_ULTRA_LOW_LATENCY;
      bool presetOk = false;
      for (const auto &pc : presetChoices) {
        std::memset(&presetConfig, 0, sizeof(presetConfig));
        presetConfig.version = NV_ENC_PRESET_CONFIG_VER;
        presetConfig.presetCfg.version = NV_ENC_CONFIG_VER;
        if (fn_.nvEncGetEncodePresetConfigEx(encoder_, codecGuid_, pc.preset,
                                             pc.tuning, &presetConfig) ==
            NV_ENC_SUCCESS) {
          chosenPreset = pc.preset;
          chosenTuning = pc.tuning;
          presetOk = true;
          break;
        }
      }
      if (!presetOk) {
        LOG_WARN("All NVENC preset/tuning options rejected for codec=" +
                 std::to_string(dataFormat));
        return false;
      }

      encodeConfig_ = presetConfig.presetCfg;
      encodeConfig_.version = NV_ENC_CONFIG_VER;
      encodeConfig_.gopLength =
          (gop_ > 0 && gop_ < MAX_GOP) ? static_cast<uint32_t>(gop_)
                                       : NVENC_INFINITE_GOPLENGTH;
      encodeConfig_.frameIntervalP = 1; // IPPP..., zero B-frames

      uint32_t bitRate = static_cast<uint32_t>(std::min<int64_t>(
          static_cast<int64_t>(kbitrate_) * 1000LL, UINT32_MAX));
      uint32_t vbvBits =
          CalcVbvBits(kbitrate_, framerate_, vbvWindowMs_, maxFrameBytes_);
      encodeConfig_.rcParams.version = NV_ENC_RC_PARAMS_VER;
      encodeConfig_.rcParams.rateControlMode = NV_ENC_PARAMS_RC_CBR;
      encodeConfig_.rcParams.averageBitRate = bitRate;
      encodeConfig_.rcParams.maxBitRate = bitRate;
      encodeConfig_.rcParams.vbvBufferSize = vbvBits;
      encodeConfig_.rcParams.vbvInitialDelay = vbvBits;
      encodeConfig_.rcParams.zeroReorderDelay = 1;
      encodeConfig_.rcParams.multiPass = NV_ENC_MULTI_PASS_DISABLED;
      encodeConfig_.rcParams.lowDelayKeyFrameScale = 1;
      encodeConfig_.rcParams.enableLookahead = 0;

      ConfigureCodecSpecific();

      std::memset(&initParams_, 0, sizeof(initParams_));
      initParams_.version = NV_ENC_INITIALIZE_PARAMS_VER;
      initParams_.encodeGUID = codecGuid_;
      initParams_.presetGUID = chosenPreset;
      initParams_.tuningInfo = chosenTuning;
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
        LOG_WARN("nvEncInitializeEncoder failed: st=" + std::to_string(st) +
                 " (fmt=" + std::to_string(dataFormat) +
                 " 10bit=" + std::to_string(use10Bit_) +
                 " 444=" + std::to_string(use444_) +
                 " hdr10=" + std::to_string(hdr10_) + "); trying next tier");
        continue;
      }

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
        desc.BindFlags = D3D11_BIND_RENDER_TARGET;
        hr = native_.device_->CreateTexture2D(&desc, nullptr, &inputTex_);
      }
      if (FAILED(hr) || !inputTex_) {
        LOG_WARN("CreateTexture2D failed for dxgiFmt=" +
                 std::to_string(dxgiInputFmt_) + " hr=" + std::to_string(hr) +
                 "; trying next tier");
        continue;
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
        LOG_WARN("nvEncRegisterResource failed: st=" + std::to_string(st) +
                 " nvFmt=" + std::to_string(nvBufferFmt_) +
                 "; trying next tier");
        continue;
      }
      registeredResource_ = reg.registeredResource;

      NV_ENC_CREATE_BITSTREAM_BUFFER bsBuf = {};
      bsBuf.version = NV_ENC_CREATE_BITSTREAM_BUFFER_VER;
      st = fn_.nvEncCreateBitstreamBuffer(encoder_, &bsBuf);
      if (st != NV_ENC_SUCCESS || !bsBuf.bitstreamBuffer) {
        LOG_WARN("nvEncCreateBitstreamBuffer failed: st=" + std::to_string(st) +
                 "; trying next tier");
        continue;
      }
      bitstreamBuffer_ = bsBuf.bitstreamBuffer;

      initialized = true;
      break;
    }

    if (!initialized) {
      LOG_ERROR("All native NVENC capability ladder tiers failed");
      return false;
    }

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

    const int64_t tConv0 = QpcNow();
    ID3D11Texture2D *localSrc = PrepareLocalTexture(inTex);
    if (!localSrc) {
      hasLastFrame_ = false;
      return -1;
    }

    if (!ConvertToInputTexture(localSrc)) {
      hasLastFrame_ = false;
      return -1;
    }
    lastConvertUs_ = QpcElapsedUs(tConv0, QpcNow());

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
    lastConvertUs_ = 0;
    return SubmitAndEmit(callback, obj, ms);
  }

  int ForceIdr() {
    if (!encoder_) return -1;
    pendingForceIdr_ = true;
    return 0;
  }

  int SetBitrate(int32_t kbs) {
    if (!encoder_ || kbs <= 0) return -1;
    NvencNativeRuntimeParams p = {};
    p.kbitrate = kbs;
    p.framerate = 0;
    p.vbv_window_ms = -1;
    p.max_frame_bytes = 0;
    p.min_qp = -1;
    p.max_qp = -1;
    p.force_idr = 0;
    return SetRuntimeParams(&p);
  }

  int SetFramerate(int32_t fps) {
    if (!encoder_ || fps <= 0) return -1;
    NvencNativeRuntimeParams p = {};
    p.kbitrate = 0;
    p.framerate = fps;
    p.vbv_window_ms = -1;
    p.max_frame_bytes = 0;
    p.min_qp = -1;
    p.max_qp = -1;
    p.force_idr = 0;
    return SetRuntimeParams(&p);
  }

  int SetRuntimeParams(const NvencNativeRuntimeParams *p) {
    if (!encoder_ || !p) return -1;
    if (CheckDeviceLost()) return -1;

    if (p->force_idr != 0) {
      pendingForceIdr_ = true;
    }

    int32_t nextBitrate = (p->kbitrate > 0) ? p->kbitrate : kbitrate_;
    int32_t nextFps = (p->framerate > 0) ? p->framerate : framerate_;
    int32_t nextVbvMs = vbvWindowMs_;
    if (p->vbv_window_ms >= 0) {
      nextVbvMs = p->vbv_window_ms; // 0 = auto, >0 = explicit ms
    }
    int32_t nextMaxFrameBytes = maxFrameBytes_;
    if (p->max_frame_bytes > 0) {
      nextMaxFrameBytes = p->max_frame_bytes;
    } else if (p->max_frame_bytes < 0) {
      nextMaxFrameBytes = 0; // clear cap
    }

    int32_t nextMinQp = minQp_;
    if (p->min_qp >= 0 && p->min_qp <= 51) {
      nextMinQp = p->min_qp;
    } else if (p->min_qp == -2) {
      nextMinQp = -1; // disable
    }

    int32_t nextMaxQp = maxQp_;
    if (p->max_qp >= 1 && p->max_qp <= 51) {
      nextMaxQp = p->max_qp;
    } else if (p->max_qp == -2) {
      nextMaxQp = -1; // disable
    }
    if (nextMinQp >= 0 && nextMaxQp >= 0 && nextMinQp > nextMaxQp) {
      nextMinQp = nextMaxQp;
    }

    const bool changed = (nextBitrate != kbitrate_) ||
                         (nextFps != framerate_) ||
                         (nextVbvMs != vbvWindowMs_) ||
                         (nextMaxFrameBytes != maxFrameBytes_) ||
                         (nextMinQp != minQp_) || (nextMaxQp != maxQp_);
    if (!changed) {
      return 0;
    }

    uint32_t bitRate = static_cast<uint32_t>(std::min<int64_t>(
        static_cast<int64_t>(nextBitrate) * 1000LL, UINT32_MAX));
    uint32_t vbvBits =
        CalcVbvBits(nextBitrate, nextFps, nextVbvMs, nextMaxFrameBytes);

    NV_ENC_CONFIG nextCfg = encodeConfig_;
    nextCfg.rcParams.averageBitRate = bitRate;
    nextCfg.rcParams.maxBitRate = bitRate;
    nextCfg.rcParams.vbvBufferSize = vbvBits;
    nextCfg.rcParams.vbvInitialDelay = vbvBits;

    if (nextMinQp >= 0) {
      nextCfg.rcParams.enableMinQP = 1;
      nextCfg.rcParams.minQP.qpInterP = static_cast<uint32_t>(nextMinQp);
      nextCfg.rcParams.minQP.qpInterB = static_cast<uint32_t>(nextMinQp);
      nextCfg.rcParams.minQP.qpIntra = static_cast<uint32_t>(nextMinQp);
    } else {
      nextCfg.rcParams.enableMinQP = 0;
    }
    if (nextMaxQp >= 0) {
      nextCfg.rcParams.enableMaxQP = 1;
      nextCfg.rcParams.maxQP.qpInterP = static_cast<uint32_t>(nextMaxQp);
      nextCfg.rcParams.maxQP.qpInterB = static_cast<uint32_t>(nextMaxQp);
      nextCfg.rcParams.maxQP.qpIntra = static_cast<uint32_t>(nextMaxQp);
    } else {
      nextCfg.rcParams.enableMaxQP = 0;
    }

    NV_ENC_INITIALIZE_PARAMS nextInit = initParams_;
    nextInit.frameRateNum = static_cast<uint32_t>(nextFps);
    nextInit.frameRateDen = 1;
    nextInit.encodeConfig = &nextCfg;

    NV_ENC_RECONFIGURE_PARAMS reconfig = {};
    reconfig.version = NV_ENC_RECONFIGURE_PARAMS_VER;
    reconfig.reInitEncodeParams = nextInit;
    reconfig.resetEncoder = 0;
    reconfig.forceIDR = 0;

    NVENCSTATUS st = fn_.nvEncReconfigureEncoder(encoder_, &reconfig);
    if (st != NV_ENC_SUCCESS && (nextMinQp >= 0 || nextMaxQp >= 0)) {
      // Some modern SKU/codec combinations (e.g. AV1 CBR) reject dynamic QP
      // bounds; degrade gracefully by retrying without QP bounds so bitrate
      // and framerate control never fail.
      LOG_WARN("nvEncReconfigureEncoder rejected QP bounds (st=" +
               std::to_string(st) + "); retrying without QP bounds");
      nextCfg.rcParams.enableMinQP = 0;
      nextCfg.rcParams.enableMaxQP = 0;
      nextMinQp = -1;
      nextMaxQp = -1;
      reconfig.reInitEncodeParams.encodeConfig = &nextCfg;
      st = fn_.nvEncReconfigureEncoder(encoder_, &reconfig);
    }
    if (st != NV_ENC_SUCCESS) {
      LOG_WARN("nvEncReconfigureEncoder failed: st=" + std::to_string(st) +
               " bitrate=" + std::to_string(nextBitrate) +
               "k fps=" + std::to_string(nextFps) +
               " vbv_bits=" + std::to_string(vbvBits));
      return -1;
    }

    kbitrate_ = nextBitrate;
    framerate_ = nextFps;
    vbvWindowMs_ = nextVbvMs;
    maxFrameBytes_ = nextMaxFrameBytes;
    minQp_ = nextMinQp;
    maxQp_ = nextMaxQp;
    encodeConfig_ = nextCfg;
    initParams_ = nextInit;
    initParams_.encodeConfig = &encodeConfig_;
    reconfigCount_++;
    return 0;
  }

  int GetTelemetry(NvencNativeTelemetry *out) const {
    if (!out) return -1;
    std::memset(out, 0, sizeof(*out));
    out->frames_encoded = framesEncoded_;
    out->idr_count = idrCount_;
    out->reconfig_count = reconfigCount_;
    out->last_encode_us = lastEncodeUs_;
    out->last_convert_us = lastConvertUs_;
    out->avg_encode_us = static_cast<uint32_t>(avgEncodeUs_);
    out->last_frame_bytes = lastFrameBytes_;
    out->last_frame_qp = lastFrameQp_;
    out->last_frame_satd = lastFrameSatd_;
    out->last_frame_is_key = lastFrameIsKey_;
    out->current_bitrate_kbps = kbitrate_;
    out->current_framerate = framerate_;
    out->current_vbv_bits = encodeConfig_.rcParams.vbvBufferSize;
    out->current_max_frame_bytes =
        maxFrameBytes_ > 0 ? static_cast<uint32_t>(maxFrameBytes_) : 0;
    out->current_min_qp = minQp_;
    out->current_max_qp = maxQp_;
    return 0;
  }

  void ResetEncoderSessionOnly() {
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
  }

  void Destroy() {
    ResetEncoderSessionOnly();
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
      vui.videoFullRangeFlag = 0;
      vui.colourDescriptionPresentFlag = 1;
      if (hdr10_) {
        vui.colourPrimaries = NV_ENC_VUI_COLOR_PRIMARIES_BT2020;
        vui.transferCharacteristics =
            NV_ENC_VUI_TRANSFER_CHARACTERISTIC_SMPTE2084;
        vui.colourMatrix = NV_ENC_VUI_MATRIX_COEFFS_BT2020_NCL;
      } else {
        vui.colourPrimaries = NV_ENC_VUI_COLOR_PRIMARIES_BT709;
        vui.transferCharacteristics = NV_ENC_VUI_TRANSFER_CHARACTERISTIC_SRGB;
        vui.colourMatrix = NV_ENC_VUI_MATRIX_COEFFS_BT709;
      }
      if (!use444_) {
        vui.chromaSampleLocationFlag = 1;
        vui.chromaSampleLocationTop = 0;
        vui.chromaSampleLocationBot = 0;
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
      if (!use444_) {
        vui.chromaSampleLocationFlag = 1;
        vui.chromaSampleLocationTop = 0;
        vui.chromaSampleLocationBot = 0;
      }
    } else if (dataFormat_ == AV1) {
      auto &av1 = encodeConfig_.encodeCodecConfig.av1Config;
      encodeConfig_.profileGUID = NV_ENC_AV1_PROFILE_MAIN_GUID;
      av1.chromaFormatIDC = 1;
      av1.inputPixelBitDepthMinus8 = use10Bit_ ? 2 : 0;
      av1.pixelBitDepthMinus8 = use10Bit_ ? 2 : 0;
      av1.idrPeriod = encodeConfig_.gopLength;
      av1.repeatSeqHdr = 1;
      av1.colorRange = 0;
      av1.chromaSamplePosition = 1; // CSP_VERTICAL (LEFT-sited, matches DXGI_*_LEFT_*)
      if (hdr10_) {
        av1.colorPrimaries = NV_ENC_VUI_COLOR_PRIMARIES_BT2020;
        av1.transferCharacteristics =
            NV_ENC_VUI_TRANSFER_CHARACTERISTIC_SMPTE2084;
        av1.matrixCoefficients = NV_ENC_VUI_MATRIX_COEFFS_BT2020_NCL;
      } else {
        av1.colorPrimaries = NV_ENC_VUI_COLOR_PRIMARIES_BT709;
        av1.transferCharacteristics = NV_ENC_VUI_TRANSFER_CHARACTERISTIC_SRGB;
        av1.matrixCoefficients = NV_ENC_VUI_MATRIX_COEFFS_BT709;
      }
    }
  }

  ID3D11Texture2D *PrepareLocalTexture(ID3D11Texture2D *inTex) {
    ComPtr<ID3D11Device> texDev;
    inTex->GetDevice(&texDev);
    if (texDev.Get() == native_.device_.Get()) {
      return inTex;
    }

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
      if (FAILED(texDev->CreateTexture2D(&stDesc, nullptr,
                                         &crossGpuStagingTex_))) {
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
    DXGI_COLOR_SPACE_TYPE csOut =
        (dxgiInputFmt_ == DXGI_FORMAT_R10G10B10A2_UNORM && hdr10_)
            ? DXGI_COLOR_SPACE_RGB_FULL_G2084_NONE_P2020
            : DXGI_COLOR_SPACE_RGB_FULL_G22_NONE_P709;
    return native_.Process(srcTex, inputTex_.Get(), width_, height_, vpDesc,
                           csIn, csOut, 0);
  }

  int SubmitAndEmit(NvencNativeEncodeCallback callback, const void *obj,
                    int64_t ms) {
    const int64_t tEnc0 = QpcNow();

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

    if (pendingForceIdr_) {
      pic.encodePicFlags |=
          NV_ENC_PIC_FLAG_FORCEIDR | NV_ENC_PIC_FLAG_OUTPUT_SPSPPS;
      pendingForceIdr_ = false;
    }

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

    const uint32_t encUs = QpcElapsedUs(tEnc0, QpcNow());
    int emitErr = 0;
    if (lock.bitstreamBufferPtr && lock.bitstreamSizeInBytes > 0) {
      const int32_t isKey =
          (lock.pictureType == NV_ENC_PIC_TYPE_IDR ||
           lock.pictureType == NV_ENC_PIC_TYPE_I)
              ? 1
              : 0;

      // Record hardware telemetry before invoking callback so a controller
      // reading telemetry inside or right after encode sees the latest frame.
      framesEncoded_++;
      if (isKey) idrCount_++;
      lastEncodeUs_ = encUs;
      if (framesEncoded_ == 1) {
        avgEncodeUs_ = static_cast<double>(encUs);
      } else {
        avgEncodeUs_ = avgEncodeUs_ * 0.9 + static_cast<double>(encUs) * 0.1;
      }
      lastFrameBytes_ = lock.bitstreamSizeInBytes;
      lastFrameQp_ = lock.frameAvgQP;
      lastFrameSatd_ = lock.frameSatd;
      lastFrameIsKey_ = static_cast<uint32_t>(isKey);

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
  int32_t vbvWindowMs_ = 0;    // 0 = auto (~1.5 frames)
  int32_t maxFrameBytes_ = 0;  // 0 = unlimited
  int32_t minQp_ = -1;         // -1 = disabled
  int32_t maxQp_ = -1;         // -1 = disabled
  bool pendingForceIdr_ = false;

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

  ComPtr<ID3D11Texture2D> openedSharedTex_;
  ComPtr<ID3D11Device> crossGpuSrcDevice_;
  ComPtr<ID3D11Texture2D> crossGpuStagingTex_;
  ComPtr<ID3D11Texture2D> crossGpuUploadTex_;
  D3D11_TEXTURE2D_DESC crossGpuStagingDesc_ = {};

  uint32_t frameIdx_ = 0;
  bool hasLastFrame_ = false;

  // Telemetry state
  uint64_t framesEncoded_ = 0;
  uint64_t idrCount_ = 0;
  uint64_t reconfigCount_ = 0;
  uint32_t lastEncodeUs_ = 0;
  uint32_t lastConvertUs_ = 0;
  double avgEncodeUs_ = 0.0;
  uint32_t lastFrameBytes_ = 0;
  uint32_t lastFrameQp_ = 0;
  uint32_t lastFrameSatd_ = 0;
  uint32_t lastFrameIsKey_ = 0;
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

int nvenc_native_force_idr(void *encoder) {
  if (!encoder) return -1;
  try {
    return static_cast<NvencNativeEncoder *>(encoder)->ForceIdr();
  } catch (...) {
    LOG_ERROR("nvenc_native_force_idr: unhandled exception");
    return -1;
  }
}

int nvenc_native_set_runtime_params(void *encoder,
                                    const NvencNativeRuntimeParams *params) {
  if (!encoder || !params) return -1;
  try {
    return static_cast<NvencNativeEncoder *>(encoder)->SetRuntimeParams(params);
  } catch (...) {
    LOG_ERROR("nvenc_native_set_runtime_params: unhandled exception");
    return -1;
  }
}

int nvenc_native_get_telemetry(void *encoder, NvencNativeTelemetry *out) {
  if (!encoder || !out) return -1;
  try {
    return static_cast<NvencNativeEncoder *>(encoder)->GetTelemetry(out);
  } catch (...) {
    LOG_ERROR("nvenc_native_get_telemetry: unhandled exception");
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
