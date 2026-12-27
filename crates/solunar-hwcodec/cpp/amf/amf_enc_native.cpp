// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 SolunarDesk Contributors (ChuaKhunngan/SolunarDesk)

// Native D3D11 + AMD AMF v1.5.3 zero-copy hardware encoder for Windows.
// Eliminates FFmpeg from the AMD encoding hot path while preserving full
// modern AMD GPU capabilities (H.265 / H.264 / AV1, 8-bit NV12, 10-bit P010
// SDR & HDR10, cross-GPU staging fallback, SKU fallback ladders, and
// vendor-agnostic SLNP runtime control + hardware telemetry).

#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <d3d11.h>
#include <dxgi.h>
#include <wrl/client.h>

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <cstring>
#include <memory>
#include <string>

#include <public/common/AMFFactory.h>
#include <public/common/Thread.h>
#include <public/include/components/ColorSpace.h>
#include <public/include/components/VideoEncoderAV1.h>
#include <public/include/components/VideoEncoderHEVC.h>
#include <public/include/components/VideoEncoderVCE.h>
#include <public/include/core/Buffer.h>
#include <public/include/core/Context.h>
#include <public/include/core/Factory.h>
#include <public/include/core/Surface.h>

#include "amf_ffi.h"
#include "common.h"
#include "platform/win/win.h"

#define LOG_MODULE "AMF_ENC_NATIVE"
#include "log.h"

using Microsoft::WRL::ComPtr;

namespace {

constexpr int kAmfQueryTimeoutMs = 25;
constexpr int kAmfMaxPollRetries = 200; // up to ~5s worst-case drain guard

static inline uint64_t qpc_now() {
  LARGE_INTEGER t;
  QueryPerformanceCounter(&t);
  return static_cast<uint64_t>(t.QuadPart);
}

static inline uint32_t qpc_diff_us(uint64_t start, uint64_t end) {
  static uint64_t freq = 0;
  if (freq == 0) {
    LARGE_INTEGER f;
    QueryPerformanceFrequency(&f);
    freq = static_cast<uint64_t>(f.QuadPart > 0 ? f.QuadPart : 1);
  }
  if (end <= start) {
    return 0;
  }
  return static_cast<uint32_t>(((end - start) * 1000000ULL) / freq);
}

template <typename T>
static inline T clamp_val(T v, T lo, T hi) {
  return v < lo ? lo : (v > hi ? hi : v);
}

static inline int qp_to_av1_qindex(int qp) {
  // Map H.264/HEVC QP (0..51) -> AV1 QIndex (1..255).
  int clamped = clamp_val(qp, 0, 51);
  return clamp_val(clamped * 5, 1, 255);
}

static inline uint32_t av1_qindex_to_qp(int qindex) {
  if (qindex <= 0)
    return 0;
  return static_cast<uint32_t>(clamp_val((qindex + 2) / 5, 0, 51));
}

class AmfNativeEncoder {
public:
  AmfNativeEncoder() = default;
  ~AmfNativeEncoder() { Destroy(); }

  bool Init(void *device, int64_t luid, int32_t dataFormat, int32_t width,
            int32_t height, int32_t kbitrate, int32_t framerate, int32_t gop,
            int32_t flags) {
    format_ = static_cast<DataFormat>(dataFormat);
    width_ = width;
    height_ = height;
    kbitrate_ = std::max(kbitrate, 100);
    framerate_ = clamp_val(framerate, 1, 240);
    gop_ = gop;
    i444_ = (flags & 1) != 0;
    hdr10_ = (flags & 2) != 0;
    sdr10_ = (flags & 4) != 0 && !hdr10_;

    if (width_ <= 0 || height_ <= 0 || (width_ & 1) || (height_ & 1)) {
      LOG_ERROR("Invalid encode dimensions: " + std::to_string(width_) + "x" +
                std::to_string(height_));
      return false;
    }

    if (format_ != H265 && format_ != H264 && format_ != AV1) {
      LOG_ERROR("Unsupported codec format for native AMF encoder: " +
                std::to_string(dataFormat));
      return false;
    }

    // Modern AMD VCN hardware encoders do not support native YUV 4:4:4.
    if (i444_) {
      LOG_WARN("Native AMF encoder does not support YUV 4:4:4; declining init "
               "so caller can step down or fallback");
      return false;
    }

    // H.264 on AMD VCN is strictly 8-bit.
    if (format_ == H264) {
      if (hdr10_) {
        LOG_ERROR("H.264 does not support 10-bit HDR10 on AMF");
        return false;
      }
      if (sdr10_) {
        LOG_WARN("H.264 does not support 10-bit SDR on AMF; stepping down to "
                 "8-bit NV12");
        sdr10_ = false;
      }
    }

    // 1. Initialize D3D11 NativeDevice on target AMD adapter / shared device.
    native_ = std::make_unique<NativeDevice>();
    if (!native_->Init(luid, static_cast<ID3D11Device *>(device), 1)) {
      LOG_ERROR("Failed to initialize NativeDevice for AMF encoder (luid=" +
                std::to_string(luid) + ")");
      return false;
    }

    // Verify this adapter is actually AMD when a caller passed a shared device
    // (on hybrid laptops, shared capture device may belong to another vendor).
    if (native_->GetVendor() != ADAPTER_VENDOR_AMD) {
      LOG_WARN("Shared D3D11 device is not AMD; creating dedicated AMD "
               "NativeDevice for luid=" +
               std::to_string(luid));
      native_ = std::make_unique<NativeDevice>();
      if (!native_->Init(luid, nullptr, 1)) {
        LOG_ERROR("Failed to initialize dedicated AMD NativeDevice");
        return false;
      }
    }

    // 2. Initialize AMF runtime factory & DX11 context.
    AMF_RESULT res = factory_.Init();
    if (res != AMF_OK) {
      LOG_ERROR("AMFFactoryHelper::Init failed: " + std::to_string(res));
      return false;
    }
    factory_inited_ = true;

    res = factory_.GetFactory()->CreateContext(&context_);
    if (res != AMF_OK || !context_) {
      LOG_ERROR("AMF CreateContext failed: " + std::to_string(res));
      return false;
    }

    res = context_->InitDX11(native_->device_.Get(), amf::AMF_DX11_0);
    if (res != AMF_OK) {
      LOG_ERROR("AMFContext::InitDX11 failed: " + std::to_string(res));
      return false;
    }

    // 3. Create AMF encoder component for the requested codec.
    const wchar_t *comp_id = nullptr;
    switch (format_) {
    case H265:
      comp_id = AMFVideoEncoder_HEVC;
      break;
    case H264:
      comp_id = AMFVideoEncoderVCE_AVC;
      break;
    case AV1:
      comp_id = AMFVideoEncoder_AV1;
      break;
    default:
      return false;
    }

    res = factory_.GetFactory()->CreateComponent(context_, comp_id, &encoder_);
    if (res != AMF_OK || !encoder_) {
      LOG_ERROR("AMF CreateComponent failed for codec " +
                std::to_string(dataFormat) + ": " + std::to_string(res));
      return false;
    }

    // 4. Configure & initialize encoder with modern AMD SKU fallback ladder:
    //    - Usage: ULTRA_LOW_LATENCY -> LOW_LATENCY -> TRANSCODING
    //    - 10-bit SDR: P010 -> NV12 stepdown if hardware rejects 10-bit
    if (!ConfigureAndInitWithFallbacks()) {
      return false;
    }

    // 5. Allocate internal D3D11 YUV texture (NV12 or P010) for zero-copy
    //    submission into AMF via CreateSurfaceFromDX11Native.
    if (!AllocateYuvTexture()) {
      return false;
    }

    LOG_INFO("Native AMF v1.5.3 encoder ready: codec=" +
             std::to_string(dataFormat) + " " + std::to_string(width_) + "x" +
             std::to_string(height_) + "@" + std::to_string(framerate_) +
             "fps " + std::to_string(kbitrate_) + "kbps " +
             (is_10bit() ? (hdr10_ ? "P010-HDR10" : "P010-SDR10") : "NV12") +
             " usage_tier=" + std::to_string(usage_tier_));
    return true;
  }

  int Encode(void *tex, AmfNativeEncodeCallback callback, void *obj,
             int64_t ms) {
    if (!encoder_ || !tex || !callback) {
      return -1;
    }
    auto *input_tex = static_cast<ID3D11Texture2D *>(tex);
    if (!ConvertInputToYuv(input_tex)) {
      return -1;
    }
    has_valid_yuv_ = true;
    return SubmitAndDrain(callback, obj, ms);
  }

  int EncodeRepeat(AmfNativeEncodeCallback callback, void *obj, int64_t ms) {
    if (!encoder_ || !callback || !has_valid_yuv_) {
      return -1;
    }
    last_convert_us_ = 0;
    return SubmitAndDrain(callback, obj, ms);
  }

  int SetBitrate(int32_t kbitrate) {
    if (kbitrate <= 0)
      return -1;
    AmfNativeRuntimeParams p{};
    p.kbitrate = kbitrate;
    p.framerate = 0;
    p.vbv_window_ms = -1;
    p.max_frame_bytes = 0;
    p.min_qp = -1;
    p.max_qp = -1;
    p.force_idr = 0;
    return SetRuntimeParams(&p);
  }

  int SetFramerate(int32_t framerate) {
    if (framerate <= 0)
      return -1;
    AmfNativeRuntimeParams p{};
    p.kbitrate = 0;
    p.framerate = framerate;
    p.vbv_window_ms = -1;
    p.max_frame_bytes = 0;
    p.min_qp = -1;
    p.max_qp = -1;
    p.force_idr = 0;
    return SetRuntimeParams(&p);
  }

  int ForceIdr() {
    pending_force_idr_ = true;
    return 0;
  }

  int SetRuntimeParams(const AmfNativeRuntimeParams *params) {
    if (!encoder_ || !params) {
      return -1;
    }

    bool changed = false;

    if (params->kbitrate > 0 && params->kbitrate != kbitrate_) {
      kbitrate_ = std::max(params->kbitrate, 100);
      changed = true;
    }
    if (params->framerate > 0 && params->framerate != framerate_) {
      framerate_ = clamp_val(params->framerate, 1, 240);
      changed = true;
    }
    if (params->vbv_window_ms >= 0 && params->vbv_window_ms != vbv_window_ms_) {
      vbv_window_ms_ = params->vbv_window_ms;
      changed = true;
    }
    if (params->max_frame_bytes > 0) {
      uint32_t new_cap = static_cast<uint32_t>(params->max_frame_bytes);
      if (new_cap != max_frame_bytes_) {
        max_frame_bytes_ = new_cap;
        changed = true;
      }
    } else if (params->max_frame_bytes == -1 && max_frame_bytes_ != 0) {
      max_frame_bytes_ = 0;
      changed = true;
    }

    if (params->min_qp >= 0) {
      int clamped = clamp_val(static_cast<int>(params->min_qp), 0, 51);
      if (min_qp_ != clamped) {
        min_qp_ = clamped;
        changed = true;
      }
    } else if (params->min_qp == -2 && min_qp_ != -1) {
      min_qp_ = -1;
      changed = true;
    }

    if (params->max_qp >= 1) {
      int clamped = clamp_val(static_cast<int>(params->max_qp), 1, 51);
      if (max_qp_ != clamped) {
        max_qp_ = clamped;
        changed = true;
      }
    } else if (params->max_qp == -2 && max_qp_ != -1) {
      max_qp_ = -1;
      changed = true;
    }

    // Ensure min_qp <= max_qp if both active.
    if (min_qp_ >= 0 && max_qp_ >= 0 && min_qp_ > max_qp_) {
      min_qp_ = max_qp_;
    }

    if (params->force_idr != 0) {
      pending_force_idr_ = true;
    }

    if (changed) {
      ApplyDynamicRateControl();
      reconfig_count_++;
    }
    return 0;
  }

  int GetTelemetry(AmfNativeTelemetry *out) const {
    if (!out)
      return -1;
    out->frames_encoded = frames_encoded_;
    out->idr_count = idr_count_;
    out->reconfig_count = reconfig_count_;
    out->last_encode_us = last_encode_us_;
    out->last_convert_us = last_convert_us_;
    out->avg_encode_us = avg_encode_us_;
    out->last_frame_bytes = last_frame_bytes_;
    out->last_frame_qp = last_frame_qp_;
    out->last_frame_satd = last_frame_satd_;
    out->last_frame_is_key = last_frame_is_key_ ? 1 : 0;
    out->current_bitrate_kbps = kbitrate_;
    out->current_framerate = framerate_;
    out->current_vbv_bits = current_vbv_bits_;
    out->current_max_frame_bytes = max_frame_bytes_;
    out->current_min_qp = min_qp_;
    out->current_max_qp = max_qp_;
    return 0;
  }

  void Destroy() {
    if (encoder_) {
      encoder_->Terminate();
      encoder_ = nullptr;
    }
    yuv_tex_.Reset();
    opened_shared_tex_.Reset();
    cross_upload_tex_.Reset();
    cross_staging_tex_.Reset();
    cross_staging_dev_.Reset();
    cross_staging_ctx_.Reset();
    if (context_) {
      context_->Terminate();
      context_ = nullptr;
    }
    if (factory_inited_) {
      factory_.Terminate();
      factory_inited_ = false;
    }
    native_.reset();
  }

private:
  bool is_10bit() const { return hdr10_ || sdr10_; }

  uint32_t ComputeVbvBits() const {
    int64_t bps = static_cast<int64_t>(kbitrate_) * 1000LL;
    int64_t vbv = 0;
    if (vbv_window_ms_ > 0) {
      vbv = (bps * vbv_window_ms_) / 1000LL;
    } else {
      // Auto low-latency window: ~1.5 frames of bitrate, matching NVENC native.
      vbv = (bps * 3LL) / (std::max(framerate_, 1) * 2LL);
    }
    if (max_frame_bytes_ > 0) {
      int64_t cap_bits = static_cast<int64_t>(max_frame_bytes_) * 8LL;
      vbv = std::min(vbv, std::max<int64_t>(cap_bits, 65536LL));
    }
    vbv = clamp_val<int64_t>(vbv, 65536LL, 200000000LL);
    return static_cast<uint32_t>(vbv);
  }

  void ApplyStaticProperties(int usage_tier) {
    int64_t bps = static_cast<int64_t>(kbitrate_) * 1000LL;
    int64_t peak_bps = (bps * 5LL) / 4LL;
    uint32_t vbv_bits = ComputeVbvBits();
    current_vbv_bits_ = vbv_bits;
    int64_t gop_frames =
        (gop_ > 0 && gop_ < 0xFFFF) ? static_cast<int64_t>(gop_) : 0;

    if (format_ == H265) {
      amf_int64 usage = AMF_VIDEO_ENCODER_HEVC_USAGE_ULTRA_LOW_LATENCY;
      if (usage_tier == 1)
        usage = AMF_VIDEO_ENCODER_HEVC_USAGE_LOW_LATENCY;
      else if (usage_tier >= 2)
        usage = AMF_VIDEO_ENCODER_HEVC_USAGE_TRANSCODING;

      encoder_->SetProperty(AMF_VIDEO_ENCODER_HEVC_USAGE, usage);
      encoder_->SetProperty(AMF_VIDEO_ENCODER_HEVC_QUALITY_PRESET,
                            AMF_VIDEO_ENCODER_HEVC_QUALITY_PRESET_SPEED);
      encoder_->SetProperty(AMF_VIDEO_ENCODER_HEVC_LOWLATENCY_MODE, true);
      encoder_->SetProperty(
          AMF_VIDEO_ENCODER_HEVC_PROFILE,
          is_10bit() ? AMF_VIDEO_ENCODER_HEVC_PROFILE_MAIN_10
                     : AMF_VIDEO_ENCODER_HEVC_PROFILE_MAIN);
      encoder_->SetProperty(AMF_VIDEO_ENCODER_HEVC_TIER,
                            AMF_VIDEO_ENCODER_HEVC_TIER_MAIN);
      encoder_->SetProperty(AMF_VIDEO_ENCODER_HEVC_COLOR_BIT_DEPTH,
                            is_10bit() ? AMF_COLOR_BIT_DEPTH_10
                                       : AMF_COLOR_BIT_DEPTH_8);
      encoder_->SetProperty(
          AMF_VIDEO_ENCODER_HEVC_HEADER_INSERTION_MODE,
          AMF_VIDEO_ENCODER_HEVC_HEADER_INSERTION_MODE_IDR_ALIGNED);
      encoder_->SetProperty(AMF_VIDEO_ENCODER_HEVC_GOP_SIZE, gop_frames);
      encoder_->SetProperty(AMF_VIDEO_ENCODER_HEVC_NUM_GOPS_PER_IDR,
                            static_cast<amf_int64>(gop_frames > 0 ? 1 : 0));
      encoder_->SetProperty(AMF_VIDEO_ENCODER_HEVC_RATE_CONTROL_METHOD,
                            AMF_VIDEO_ENCODER_HEVC_RATE_CONTROL_METHOD_CBR);
      encoder_->SetProperty(AMF_VIDEO_ENCODER_HEVC_FRAMERATE,
                            AMFConstructRate(framerate_, 1));
      encoder_->SetProperty(AMF_VIDEO_ENCODER_HEVC_TARGET_BITRATE, bps);
      encoder_->SetProperty(AMF_VIDEO_ENCODER_HEVC_PEAK_BITRATE, peak_bps);
      encoder_->SetProperty(AMF_VIDEO_ENCODER_HEVC_VBV_BUFFER_SIZE,
                            static_cast<amf_int64>(vbv_bits));
      encoder_->SetProperty(AMF_VIDEO_ENCODER_HEVC_INITIAL_VBV_BUFFER_FULLNESS,
                            static_cast<amf_int64>(64));
      encoder_->SetProperty(AMF_VIDEO_ENCODER_HEVC_FILLER_DATA_ENABLE, false);
      encoder_->SetProperty(AMF_VIDEO_ENCODER_HEVC_ENFORCE_HRD, false);
      encoder_->SetProperty(AMF_VIDEO_ENCODER_HEVC_QUERY_TIMEOUT,
                            static_cast<amf_int64>(kAmfQueryTimeoutMs));

      // Colorimetry metadata (BT.709 Studio SDR vs BT.2020 PQ HDR10).
      encoder_->SetProperty(AMF_VIDEO_ENCODER_HEVC_NOMINAL_RANGE,
                            AMF_VIDEO_ENCODER_HEVC_NOMINAL_RANGE_STUDIO);
      if (hdr10_) {
        encoder_->SetProperty(AMF_VIDEO_ENCODER_HEVC_INPUT_COLOR_PROFILE,
                              AMF_VIDEO_CONVERTER_COLOR_PROFILE_2020);
        encoder_->SetProperty(AMF_VIDEO_ENCODER_HEVC_OUTPUT_COLOR_PROFILE,
                              AMF_VIDEO_CONVERTER_COLOR_PROFILE_2020);
        encoder_->SetProperty(
            AMF_VIDEO_ENCODER_HEVC_INPUT_TRANSFER_CHARACTERISTIC,
            AMF_COLOR_TRANSFER_CHARACTERISTIC_SMPTE2084);
        encoder_->SetProperty(
            AMF_VIDEO_ENCODER_HEVC_OUTPUT_TRANSFER_CHARACTERISTIC,
            AMF_COLOR_TRANSFER_CHARACTERISTIC_SMPTE2084);
        encoder_->SetProperty(AMF_VIDEO_ENCODER_HEVC_INPUT_COLOR_PRIMARIES,
                              AMF_COLOR_PRIMARIES_BT2020);
        encoder_->SetProperty(AMF_VIDEO_ENCODER_HEVC_OUTPUT_COLOR_PRIMARIES,
                              AMF_COLOR_PRIMARIES_BT2020);
      } else {
        encoder_->SetProperty(AMF_VIDEO_ENCODER_HEVC_INPUT_COLOR_PROFILE,
                              AMF_VIDEO_CONVERTER_COLOR_PROFILE_709);
        encoder_->SetProperty(AMF_VIDEO_ENCODER_HEVC_OUTPUT_COLOR_PROFILE,
                              AMF_VIDEO_CONVERTER_COLOR_PROFILE_709);
        encoder_->SetProperty(
            AMF_VIDEO_ENCODER_HEVC_INPUT_TRANSFER_CHARACTERISTIC,
            AMF_COLOR_TRANSFER_CHARACTERISTIC_BT709);
        encoder_->SetProperty(
            AMF_VIDEO_ENCODER_HEVC_OUTPUT_TRANSFER_CHARACTERISTIC,
            AMF_COLOR_TRANSFER_CHARACTERISTIC_BT709);
        encoder_->SetProperty(AMF_VIDEO_ENCODER_HEVC_INPUT_COLOR_PRIMARIES,
                              AMF_COLOR_PRIMARIES_BT709);
        encoder_->SetProperty(AMF_VIDEO_ENCODER_HEVC_OUTPUT_COLOR_PRIMARIES,
                              AMF_COLOR_PRIMARIES_BT709);
      }
    } else if (format_ == H264) {
      amf_int64 usage = AMF_VIDEO_ENCODER_USAGE_ULTRA_LOW_LATENCY;
      if (usage_tier == 1)
        usage = AMF_VIDEO_ENCODER_USAGE_LOW_LATENCY;
      else if (usage_tier >= 2)
        usage = AMF_VIDEO_ENCODER_USAGE_TRANSCODING;

      encoder_->SetProperty(AMF_VIDEO_ENCODER_USAGE, usage);
      encoder_->SetProperty(AMF_VIDEO_ENCODER_QUALITY_PRESET,
                            AMF_VIDEO_ENCODER_QUALITY_PRESET_SPEED);
      encoder_->SetProperty(AMF_VIDEO_ENCODER_LOWLATENCY_MODE, true);
      encoder_->SetProperty(AMF_VIDEO_ENCODER_PROFILE,
                            AMF_VIDEO_ENCODER_PROFILE_HIGH);
      encoder_->SetProperty(AMF_VIDEO_ENCODER_B_PIC_PATTERN,
                            static_cast<amf_int64>(0));
      encoder_->SetProperty(AMF_VIDEO_ENCODER_MAX_CONSECUTIVE_BPICTURES,
                            static_cast<amf_int64>(0));
      encoder_->SetProperty(AMF_VIDEO_ENCODER_IDR_PERIOD, gop_frames);
      encoder_->SetProperty(AMF_VIDEO_ENCODER_HEADER_INSERTION_SPACING,
                            gop_frames);
      encoder_->SetProperty(AMF_VIDEO_ENCODER_RATE_CONTROL_METHOD,
                            AMF_VIDEO_ENCODER_RATE_CONTROL_METHOD_CBR);
      encoder_->SetProperty(AMF_VIDEO_ENCODER_FRAMERATE,
                            AMFConstructRate(framerate_, 1));
      encoder_->SetProperty(AMF_VIDEO_ENCODER_TARGET_BITRATE, bps);
      encoder_->SetProperty(AMF_VIDEO_ENCODER_PEAK_BITRATE, peak_bps);
      encoder_->SetProperty(AMF_VIDEO_ENCODER_VBV_BUFFER_SIZE,
                            static_cast<amf_int64>(vbv_bits));
      encoder_->SetProperty(AMF_VIDEO_ENCODER_INITIAL_VBV_BUFFER_FULLNESS,
                            static_cast<amf_int64>(64));
      encoder_->SetProperty(AMF_VIDEO_ENCODER_FILLER_DATA_ENABLE, false);
      encoder_->SetProperty(AMF_VIDEO_ENCODER_ENFORCE_HRD, false);
      encoder_->SetProperty(AMF_VIDEO_ENCODER_FULL_RANGE_COLOR, false);
      encoder_->SetProperty(AMF_VIDEO_ENCODER_INPUT_COLOR_PROFILE,
                            AMF_VIDEO_CONVERTER_COLOR_PROFILE_709);
      encoder_->SetProperty(AMF_VIDEO_ENCODER_OUTPUT_COLOR_PROFILE,
                            AMF_VIDEO_CONVERTER_COLOR_PROFILE_709);
      encoder_->SetProperty(AMF_VIDEO_ENCODER_INPUT_TRANSFER_CHARACTERISTIC,
                            AMF_COLOR_TRANSFER_CHARACTERISTIC_BT709);
      encoder_->SetProperty(AMF_VIDEO_ENCODER_OUTPUT_TRANSFER_CHARACTERISTIC,
                            AMF_COLOR_TRANSFER_CHARACTERISTIC_BT709);
      encoder_->SetProperty(AMF_VIDEO_ENCODER_INPUT_COLOR_PRIMARIES,
                            AMF_COLOR_PRIMARIES_BT709);
      encoder_->SetProperty(AMF_VIDEO_ENCODER_OUTPUT_COLOR_PRIMARIES,
                            AMF_COLOR_PRIMARIES_BT709);
      encoder_->SetProperty(AMF_VIDEO_ENCODER_QUERY_TIMEOUT,
                            static_cast<amf_int64>(kAmfQueryTimeoutMs));
    } else if (format_ == AV1) {
      amf_int64 usage = AMF_VIDEO_ENCODER_AV1_USAGE_ULTRA_LOW_LATENCY;
      if (usage_tier == 1)
        usage = AMF_VIDEO_ENCODER_AV1_USAGE_LOW_LATENCY;
      else if (usage_tier >= 2)
        usage = AMF_VIDEO_ENCODER_AV1_USAGE_TRANSCODING;

      encoder_->SetProperty(AMF_VIDEO_ENCODER_AV1_USAGE, usage);
      encoder_->SetProperty(
          AMF_VIDEO_ENCODER_AV1_ENCODING_LATENCY_MODE,
          AMF_VIDEO_ENCODER_AV1_ENCODING_LATENCY_MODE_LOWEST_LATENCY);
      encoder_->SetProperty(AMF_VIDEO_ENCODER_AV1_QUALITY_PRESET,
                            AMF_VIDEO_ENCODER_AV1_QUALITY_PRESET_SPEED);
      encoder_->SetProperty(AMF_VIDEO_ENCODER_AV1_PROFILE,
                            AMF_VIDEO_ENCODER_AV1_PROFILE_MAIN);
      encoder_->SetProperty(AMF_VIDEO_ENCODER_AV1_COLOR_BIT_DEPTH,
                            is_10bit() ? AMF_COLOR_BIT_DEPTH_10
                                       : AMF_COLOR_BIT_DEPTH_8);
      if (encoder_->SetProperty(AMF_VIDEO_ENCODER_AV1_ALIGNMENT_MODE,
                                AMF_VIDEO_ENCODER_AV1_ALIGNMENT_MODE_NO_RESTRICTIONS) !=
          AMF_OK) {
        encoder_->SetProperty(AMF_VIDEO_ENCODER_AV1_ALIGNMENT_MODE,
                              AMF_VIDEO_ENCODER_AV1_ALIGNMENT_MODE_8X2_ONLY);
      }
      encoder_->SetProperty(
          AMF_VIDEO_ENCODER_AV1_HEADER_INSERTION_MODE,
          AMF_VIDEO_ENCODER_AV1_HEADER_INSERTION_MODE_KEY_FRAME_ALIGNED);
      encoder_->SetProperty(AMF_VIDEO_ENCODER_AV1_GOP_SIZE, gop_frames);
      encoder_->SetProperty(AMF_VIDEO_ENCODER_AV1_RATE_CONTROL_METHOD,
                            AMF_VIDEO_ENCODER_AV1_RATE_CONTROL_METHOD_CBR);
      encoder_->SetProperty(AMF_VIDEO_ENCODER_AV1_FRAMERATE,
                            AMFConstructRate(framerate_, 1));
      encoder_->SetProperty(AMF_VIDEO_ENCODER_AV1_TARGET_BITRATE, bps);
      encoder_->SetProperty(AMF_VIDEO_ENCODER_AV1_PEAK_BITRATE, peak_bps);
      encoder_->SetProperty(AMF_VIDEO_ENCODER_AV1_VBV_BUFFER_SIZE,
                            static_cast<amf_int64>(vbv_bits));
      encoder_->SetProperty(AMF_VIDEO_ENCODER_AV1_INITIAL_VBV_BUFFER_FULLNESS,
                            static_cast<amf_int64>(64));
      encoder_->SetProperty(AMF_VIDEO_ENCODER_AV1_FILLER_DATA, false);
      encoder_->SetProperty(AMF_VIDEO_ENCODER_AV1_ENFORCE_HRD, false);
      encoder_->SetProperty(AMF_VIDEO_ENCODER_AV1_PRE_ANALYSIS_ENABLE, false);
      encoder_->SetProperty(AMF_VIDEO_ENCODER_AV1_QUERY_TIMEOUT,
                            static_cast<amf_int64>(kAmfQueryTimeoutMs));

      if (hdr10_) {
        encoder_->SetProperty(AMF_VIDEO_ENCODER_AV1_INPUT_COLOR_PROFILE,
                              AMF_VIDEO_CONVERTER_COLOR_PROFILE_2020);
        encoder_->SetProperty(AMF_VIDEO_ENCODER_AV1_OUTPUT_COLOR_PROFILE,
                              AMF_VIDEO_CONVERTER_COLOR_PROFILE_2020);
        encoder_->SetProperty(
            AMF_VIDEO_ENCODER_AV1_INPUT_TRANSFER_CHARACTERISTIC,
            AMF_COLOR_TRANSFER_CHARACTERISTIC_SMPTE2084);
        encoder_->SetProperty(
            AMF_VIDEO_ENCODER_AV1_OUTPUT_TRANSFER_CHARACTERISTIC,
            AMF_COLOR_TRANSFER_CHARACTERISTIC_SMPTE2084);
        encoder_->SetProperty(AMF_VIDEO_ENCODER_AV1_INPUT_COLOR_PRIMARIES,
                              AMF_COLOR_PRIMARIES_BT2020);
        encoder_->SetProperty(AMF_VIDEO_ENCODER_AV1_OUTPUT_COLOR_PRIMARIES,
                              AMF_COLOR_PRIMARIES_BT2020);
      } else {
        encoder_->SetProperty(AMF_VIDEO_ENCODER_AV1_INPUT_COLOR_PROFILE,
                              AMF_VIDEO_CONVERTER_COLOR_PROFILE_709);
        encoder_->SetProperty(AMF_VIDEO_ENCODER_AV1_OUTPUT_COLOR_PROFILE,
                              AMF_VIDEO_CONVERTER_COLOR_PROFILE_709);
        encoder_->SetProperty(
            AMF_VIDEO_ENCODER_AV1_INPUT_TRANSFER_CHARACTERISTIC,
            AMF_COLOR_TRANSFER_CHARACTERISTIC_BT709);
        encoder_->SetProperty(
            AMF_VIDEO_ENCODER_AV1_OUTPUT_TRANSFER_CHARACTERISTIC,
            AMF_COLOR_TRANSFER_CHARACTERISTIC_BT709);
        encoder_->SetProperty(AMF_VIDEO_ENCODER_AV1_INPUT_COLOR_PRIMARIES,
                              AMF_COLOR_PRIMARIES_BT709);
        encoder_->SetProperty(AMF_VIDEO_ENCODER_AV1_OUTPUT_COLOR_PRIMARIES,
                              AMF_COLOR_PRIMARIES_BT709);
      }
    }
  }

  bool ConfigureAndInitWithFallbacks() {
    auto try_init = [&](int usage_tier) -> bool {
      ApplyStaticProperties(usage_tier);
      amf::AMF_SURFACE_FORMAT surf_fmt =
          is_10bit() ? amf::AMF_SURFACE_P010 : amf::AMF_SURFACE_NV12;
      AMF_RESULT res = encoder_->Init(surf_fmt, width_, height_);
      if (res == AMF_OK) {
        usage_tier_ = usage_tier;
        return true;
      }
      LOG_WARN("AMF encoder Init failed (tier=" + std::to_string(usage_tier) +
               ", 10bit=" + std::to_string(is_10bit() ? 1 : 0) +
               "): " + std::to_string(res));
      return false;
    };

    for (int tier = 0; tier <= 2; ++tier) {
      if (try_init(tier)) {
        return true;
      }
    }

    // Modern SKU fallback: if 10-bit SDR was requested and hardware rejected
    // P010, step down gracefully to 8-bit NV12 (never silently step down HDR10).
    if (sdr10_) {
      LOG_WARN("AMF hardware rejected 10-bit SDR P010; stepping down to 8-bit "
               "NV12");
      sdr10_ = false;
      for (int tier = 0; tier <= 2; ++tier) {
        if (try_init(tier)) {
          return true;
        }
      }
    }

    LOG_ERROR("All AMF encoder init tiers failed");
    return false;
  }

  void ApplyDynamicRateControl() {
    int64_t bps = static_cast<int64_t>(kbitrate_) * 1000LL;
    int64_t peak_bps = (bps * 5LL) / 4LL;
    uint32_t vbv_bits = ComputeVbvBits();
    current_vbv_bits_ = vbv_bits;
    int64_t max_au_bits =
        max_frame_bytes_ > 0 ? static_cast<int64_t>(max_frame_bytes_) * 8LL : 0;

    if (format_ == H265) {
      encoder_->SetProperty(AMF_VIDEO_ENCODER_HEVC_FRAMERATE,
                            AMFConstructRate(framerate_, 1));
      encoder_->SetProperty(AMF_VIDEO_ENCODER_HEVC_TARGET_BITRATE, bps);
      encoder_->SetProperty(AMF_VIDEO_ENCODER_HEVC_PEAK_BITRATE, peak_bps);
      encoder_->SetProperty(AMF_VIDEO_ENCODER_HEVC_VBV_BUFFER_SIZE,
                            static_cast<amf_int64>(vbv_bits));
      encoder_->SetProperty(AMF_VIDEO_ENCODER_HEVC_MAX_AU_SIZE, max_au_bits);
      if (min_qp_ >= 0) {
        encoder_->SetProperty(AMF_VIDEO_ENCODER_HEVC_MIN_QP_I,
                              static_cast<amf_int64>(min_qp_));
        encoder_->SetProperty(AMF_VIDEO_ENCODER_HEVC_MIN_QP_P,
                              static_cast<amf_int64>(min_qp_));
      } else {
        encoder_->SetProperty(AMF_VIDEO_ENCODER_HEVC_MIN_QP_I,
                              static_cast<amf_int64>(0));
        encoder_->SetProperty(AMF_VIDEO_ENCODER_HEVC_MIN_QP_P,
                              static_cast<amf_int64>(0));
      }
      if (max_qp_ >= 1) {
        encoder_->SetProperty(AMF_VIDEO_ENCODER_HEVC_MAX_QP_I,
                              static_cast<amf_int64>(max_qp_));
        encoder_->SetProperty(AMF_VIDEO_ENCODER_HEVC_MAX_QP_P,
                              static_cast<amf_int64>(max_qp_));
      } else {
        encoder_->SetProperty(AMF_VIDEO_ENCODER_HEVC_MAX_QP_I,
                              static_cast<amf_int64>(51));
        encoder_->SetProperty(AMF_VIDEO_ENCODER_HEVC_MAX_QP_P,
                              static_cast<amf_int64>(51));
      }
    } else if (format_ == H264) {
      encoder_->SetProperty(AMF_VIDEO_ENCODER_FRAMERATE,
                            AMFConstructRate(framerate_, 1));
      encoder_->SetProperty(AMF_VIDEO_ENCODER_TARGET_BITRATE, bps);
      encoder_->SetProperty(AMF_VIDEO_ENCODER_PEAK_BITRATE, peak_bps);
      encoder_->SetProperty(AMF_VIDEO_ENCODER_VBV_BUFFER_SIZE,
                            static_cast<amf_int64>(vbv_bits));
      encoder_->SetProperty(AMF_VIDEO_ENCODER_MAX_AU_SIZE, max_au_bits);
      encoder_->SetProperty(AMF_VIDEO_ENCODER_MIN_QP,
                            static_cast<amf_int64>(min_qp_ >= 0 ? min_qp_ : 0));
      encoder_->SetProperty(
          AMF_VIDEO_ENCODER_MAX_QP,
          static_cast<amf_int64>(max_qp_ >= 1 ? max_qp_ : 51));
    } else if (format_ == AV1) {
      encoder_->SetProperty(AMF_VIDEO_ENCODER_AV1_FRAMERATE,
                            AMFConstructRate(framerate_, 1));
      encoder_->SetProperty(AMF_VIDEO_ENCODER_AV1_TARGET_BITRATE, bps);
      encoder_->SetProperty(AMF_VIDEO_ENCODER_AV1_PEAK_BITRATE, peak_bps);
      encoder_->SetProperty(AMF_VIDEO_ENCODER_AV1_VBV_BUFFER_SIZE,
                            static_cast<amf_int64>(vbv_bits));
      encoder_->SetProperty(AMF_VIDEO_ENCODER_AV1_MAX_COMPRESSED_FRAME_SIZE,
                            max_au_bits);
      int min_qi = min_qp_ >= 0 ? qp_to_av1_qindex(min_qp_) : 1;
      int max_qi = max_qp_ >= 1 ? qp_to_av1_qindex(max_qp_) : 255;
      encoder_->SetProperty(AMF_VIDEO_ENCODER_AV1_MIN_Q_INDEX_INTRA,
                            static_cast<amf_int64>(min_qi));
      encoder_->SetProperty(AMF_VIDEO_ENCODER_AV1_MIN_Q_INDEX_INTER,
                            static_cast<amf_int64>(min_qi));
      encoder_->SetProperty(AMF_VIDEO_ENCODER_AV1_MAX_Q_INDEX_INTRA,
                            static_cast<amf_int64>(max_qi));
      encoder_->SetProperty(AMF_VIDEO_ENCODER_AV1_MAX_Q_INDEX_INTER,
                            static_cast<amf_int64>(max_qi));
    }
  }

  bool AllocateYuvTexture() {
    D3D11_TEXTURE2D_DESC desc{};
    desc.Width = static_cast<UINT>(width_);
    desc.Height = static_cast<UINT>(height_);
    desc.MipLevels = 1;
    desc.ArraySize = 1;
    desc.Format = is_10bit() ? DXGI_FORMAT_P010 : DXGI_FORMAT_NV12;
    desc.SampleDesc.Count = 1;
    desc.Usage = D3D11_USAGE_DEFAULT;
    desc.BindFlags = D3D11_BIND_RENDER_TARGET | D3D11_BIND_SHADER_RESOURCE;
    desc.CPUAccessFlags = 0;
    desc.MiscFlags = 0;

    HRESULT hr =
        native_->device_->CreateTexture2D(&desc, nullptr, yuv_tex_.GetAddressOf());
    if (FAILED(hr)) {
      // Fallback: some drivers restrict BIND_SHADER_RESOURCE on P010.
      desc.BindFlags = D3D11_BIND_RENDER_TARGET;
      hr = native_->device_->CreateTexture2D(&desc, nullptr,
                                             yuv_tex_.GetAddressOf());
    }
    if (FAILED(hr)) {
      LOG_ERROR("Failed to allocate AMF input YUV texture (hr=" +
                std::to_string(hr) + ")");
      return false;
    }
    return true;
  }

  // Ensures `input_tex` is accessible on `native_->device_` (zero-copy when on
  // same device; tries DXGI OpenSharedResource cross-device handle first,
  // then falls back to CPU-staged copy when capture is on a different GPU).
  ID3D11Texture2D *EnsureLocalTexture(ID3D11Texture2D *input_tex) {
    ComPtr<ID3D11Device> src_dev;
    input_tex->GetDevice(src_dev.GetAddressOf());
    if (src_dev.Get() == native_->device_.Get()) {
      return input_tex;
    }

    ComPtr<IDXGIResource> dxgi_res;
    if (SUCCEEDED(input_tex->QueryInterface(IID_PPV_ARGS(&dxgi_res)))) {
      HANDLE shared_handle = nullptr;
      if (SUCCEEDED(dxgi_res->GetSharedHandle(&shared_handle)) &&
          shared_handle) {
        ComPtr<ID3D11Texture2D> opened;
        if (SUCCEEDED(native_->device_->OpenSharedResource(
                shared_handle, IID_PPV_ARGS(&opened))) &&
            opened) {
          opened_shared_tex_ = opened;
          return opened_shared_tex_.Get();
        }
      }
    }

    D3D11_TEXTURE2D_DESC src_desc{};
    input_tex->GetDesc(&src_desc);

    if (!cross_staging_tex_ || cross_staging_dev_.Get() != src_dev.Get() ||
        cross_staging_desc_.Width != src_desc.Width ||
        cross_staging_desc_.Height != src_desc.Height ||
        cross_staging_desc_.Format != src_desc.Format) {
      cross_staging_tex_.Reset();
      cross_upload_tex_.Reset();
      cross_staging_dev_ = src_dev;
      src_dev->GetImmediateContext(cross_staging_ctx_.ReleaseAndGetAddressOf());

      D3D11_TEXTURE2D_DESC st_desc = src_desc;
      st_desc.MipLevels = 1;
      st_desc.ArraySize = 1;
      st_desc.Usage = D3D11_USAGE_STAGING;
      st_desc.BindFlags = 0;
      st_desc.CPUAccessFlags = D3D11_CPU_ACCESS_READ;
      st_desc.MiscFlags = 0;
      if (FAILED(src_dev->CreateTexture2D(&st_desc, nullptr,
                                          cross_staging_tex_.GetAddressOf()))) {
        LOG_ERROR("Cross-GPU staging texture creation failed");
        return nullptr;
      }

      D3D11_TEXTURE2D_DESC up_desc = src_desc;
      up_desc.MipLevels = 1;
      up_desc.ArraySize = 1;
      up_desc.Usage = D3D11_USAGE_DEFAULT;
      up_desc.BindFlags = D3D11_BIND_SHADER_RESOURCE;
      up_desc.CPUAccessFlags = 0;
      up_desc.MiscFlags = 0;
      if (FAILED(native_->device_->CreateTexture2D(
              &up_desc, nullptr, cross_upload_tex_.GetAddressOf()))) {
        LOG_ERROR("Cross-GPU upload texture creation failed");
        return nullptr;
      }
      cross_staging_desc_ = src_desc;
    }

    cross_staging_ctx_->CopySubresourceRegion(cross_staging_tex_.Get(), 0, 0, 0,
                                              0, input_tex, 0, nullptr);
    D3D11_MAPPED_SUBRESOURCE mapped{};
    if (FAILED(cross_staging_ctx_->Map(cross_staging_tex_.Get(), 0,
                                       D3D11_MAP_READ, 0, &mapped))) {
      return nullptr;
    }
    native_->context_->UpdateSubresource(cross_upload_tex_.Get(), 0, nullptr,
                                         mapped.pData, mapped.RowPitch, 0);
    cross_staging_ctx_->Unmap(cross_staging_tex_.Get(), 0);
    return cross_upload_tex_.Get();
  }

  bool ConvertInputToYuv(ID3D11Texture2D *input_tex) {
    uint64_t t0 = qpc_now();
    ID3D11Texture2D *local_tex = EnsureLocalTexture(input_tex);
    if (!local_tex) {
      return false;
    }

    D3D11_TEXTURE2D_DESC in_desc{};
    local_tex->GetDesc(&in_desc);
    DXGI_FORMAT expected_yuv = is_10bit() ? DXGI_FORMAT_P010 : DXGI_FORMAT_NV12;

    if (in_desc.Format == expected_yuv &&
        static_cast<int32_t>(in_desc.Width) == width_ &&
        static_cast<int32_t>(in_desc.Height) == height_) {
      native_->context_->CopyResource(yuv_tex_.Get(), local_tex);
    } else {
      DXGI_COLOR_SPACE_TYPE cs_in =
          DXGI_COLOR_SPACE_RGB_FULL_G22_NONE_P709;
      DXGI_COLOR_SPACE_TYPE cs_out =
          DXGI_COLOR_SPACE_YCBCR_STUDIO_G22_LEFT_P709;
      if (hdr10_) {
        cs_in = (in_desc.Format == DXGI_FORMAT_R16G16B16A16_FLOAT)
                    ? DXGI_COLOR_SPACE_RGB_FULL_G10_NONE_P709
                    : DXGI_COLOR_SPACE_RGB_FULL_G2084_NONE_P2020;
        cs_out = DXGI_COLOR_SPACE_YCBCR_STUDIO_G2084_LEFT_P2020;
      }
      if (!native_->BgraToNv12(local_tex, yuv_tex_.Get(), width_, height_,
                               cs_in, cs_out)) {
        LOG_ERROR("NativeDevice::BgraToNv12 failed for AMF input");
        return false;
      }
    }

    last_convert_us_ = qpc_diff_us(t0, qpc_now());
    return true;
  }

  void TagFrameProperties(amf::AMFSurface *surface, bool force_idr) {
    if (format_ == H265) {
      surface->SetProperty(AMF_VIDEO_ENCODER_HEVC_STATISTICS_FEEDBACK, true);
      if (force_idr) {
        surface->SetProperty(AMF_VIDEO_ENCODER_HEVC_FORCE_PICTURE_TYPE,
                             AMF_VIDEO_ENCODER_HEVC_PICTURE_TYPE_IDR);
        surface->SetProperty(AMF_VIDEO_ENCODER_HEVC_INSERT_HEADER, true);
      }
    } else if (format_ == H264) {
      surface->SetProperty(AMF_VIDEO_ENCODER_STATISTICS_FEEDBACK, true);
      if (force_idr) {
        surface->SetProperty(AMF_VIDEO_ENCODER_FORCE_PICTURE_TYPE,
                             AMF_VIDEO_ENCODER_PICTURE_TYPE_IDR);
        surface->SetProperty(AMF_VIDEO_ENCODER_INSERT_SPS, true);
        surface->SetProperty(AMF_VIDEO_ENCODER_INSERT_PPS, true);
      }
    } else if (format_ == AV1) {
      surface->SetProperty(AMF_VIDEO_ENCODER_AV1_STATISTICS_FEEDBACK, true);
      if (force_idr) {
        surface->SetProperty(AMF_VIDEO_ENCODER_AV1_FORCE_FRAME_TYPE,
                             AMF_VIDEO_ENCODER_AV1_FORCE_FRAME_TYPE_KEY);
        surface->SetProperty(
            AMF_VIDEO_ENCODER_AV1_FORCE_INSERT_SEQUENCE_HEADER, true);
      }
    }
  }

  void ExtractOutputTelemetry(amf::AMFBuffer *buf, bool &is_key,
                              uint32_t &avg_qp, uint32_t &satd) const {
    is_key = false;
    avg_qp = 0;
    satd = 0;
    amf_int64 val = 0;

    if (format_ == H265) {
      if (buf->GetProperty(AMF_VIDEO_ENCODER_HEVC_OUTPUT_DATA_TYPE, &val) ==
          AMF_OK) {
        is_key = (val == AMF_VIDEO_ENCODER_HEVC_OUTPUT_DATA_TYPE_IDR ||
                  val == AMF_VIDEO_ENCODER_HEVC_OUTPUT_DATA_TYPE_I);
      }
      if (buf->GetProperty(AMF_VIDEO_ENCODER_HEVC_STATISTIC_AVERAGE_QP, &val) ==
              AMF_OK ||
          buf->GetProperty(AMF_VIDEO_ENCODER_HEVC_STATISTIC_FRAME_QP, &val) ==
              AMF_OK) {
        avg_qp = static_cast<uint32_t>(std::max<amf_int64>(0, val));
      }
      if (buf->GetProperty(AMF_VIDEO_ENCODER_HEVC_STATISTIC_SAD_FINAL, &val) ==
          AMF_OK) {
        satd = static_cast<uint32_t>(clamp_val<amf_int64>(val, 0, UINT32_MAX));
      }
    } else if (format_ == H264) {
      if (buf->GetProperty(AMF_VIDEO_ENCODER_OUTPUT_DATA_TYPE, &val) == AMF_OK) {
        is_key = (val == AMF_VIDEO_ENCODER_OUTPUT_DATA_TYPE_IDR ||
                  val == AMF_VIDEO_ENCODER_OUTPUT_DATA_TYPE_I);
      }
      if (buf->GetProperty(AMF_VIDEO_ENCODER_STATISTIC_AVERAGE_QP, &val) ==
              AMF_OK ||
          buf->GetProperty(AMF_VIDEO_ENCODER_STATISTIC_FRAME_QP, &val) ==
              AMF_OK) {
        avg_qp = static_cast<uint32_t>(std::max<amf_int64>(0, val));
      }
      if (buf->GetProperty(AMF_VIDEO_ENCODER_STATISTIC_SATD_FINAL, &val) ==
          AMF_OK) {
        satd = static_cast<uint32_t>(clamp_val<amf_int64>(val, 0, UINT32_MAX));
      }
    } else if (format_ == AV1) {
      if (buf->GetProperty(AMF_VIDEO_ENCODER_AV1_OUTPUT_FRAME_TYPE, &val) ==
          AMF_OK) {
        is_key = (val == AMF_VIDEO_ENCODER_AV1_OUTPUT_FRAME_TYPE_KEY ||
                  val == AMF_VIDEO_ENCODER_AV1_OUTPUT_FRAME_TYPE_INTRA_ONLY);
      }
      if (buf->GetProperty(AMF_VIDEO_ENCODER_AV1_STATISTIC_AVERAGE_Q_INDEX,
                           &val) == AMF_OK) {
        avg_qp = av1_qindex_to_qp(static_cast<int>(val));
      }
      if (buf->GetProperty(AMF_VIDEO_ENCODER_AV1_STATISTIC_SAD_FINAL, &val) ==
          AMF_OK) {
        satd = static_cast<uint32_t>(clamp_val<amf_int64>(val, 0, UINT32_MAX));
      }
    }
  }

  int SubmitAndDrain(AmfNativeEncodeCallback callback, void *obj, int64_t ms) {
    uint64_t t0 = qpc_now();

    amf::AMFSurfacePtr surface;
    AMF_RESULT res = context_->CreateSurfaceFromDX11Native(yuv_tex_.Get(),
                                                           &surface, nullptr);
    if (res != AMF_OK || !surface) {
      LOG_ERROR("CreateSurfaceFromDX11Native failed: " + std::to_string(res));
      return -1;
    }

    surface->SetPts(ms);
    bool force_idr = pending_force_idr_ || (frames_encoded_ == 0);
    TagFrameProperties(surface, force_idr);

    // Submit input (if AMF_INPUT_FULL, drain one output first and retry).
    for (int attempt = 0; attempt < 8; ++attempt) {
      res = encoder_->SubmitInput(surface);
      if (res == AMF_OK) {
        break;
      }
      if (res == AMF_INPUT_FULL || res == AMF_NEED_MORE_INPUT) {
        amf::AMFDataPtr stale;
        encoder_->QueryOutput(&stale);
        Sleep(1);
        continue;
      }
      LOG_ERROR("AMF SubmitInput failed: " + std::to_string(res));
      return -1;
    }
    if (res != AMF_OK) {
      LOG_ERROR("AMF SubmitInput exhausted retries");
      return -1;
    }

    if (force_idr) {
      pending_force_idr_ = false;
    }

    // Query output bitstream (AMF_QUERY_TIMEOUT blocks up to 25ms in driver).
    amf::AMFDataPtr data;
    for (int i = 0; i < kAmfMaxPollRetries; ++i) {
      res = encoder_->QueryOutput(&data);
      if (res == AMF_OK && data) {
        break;
      }
      if (res == AMF_REPEAT) {
        Sleep(1);
        continue;
      }
      if (res != AMF_OK) {
        LOG_ERROR("AMF QueryOutput failed: " + std::to_string(res));
        return -1;
      }
    }
    if (!data) {
      LOG_ERROR("AMF QueryOutput timed out without data");
      return -1;
    }

    amf::AMFBufferPtr buffer(data);
    if (!buffer) {
      LOG_ERROR("AMF output data is not an AMFBuffer");
      return -1;
    }

    const uint8_t *ptr = static_cast<const uint8_t *>(buffer->GetNative());
    int len = static_cast<int>(buffer->GetSize());
    if (!ptr || len <= 0) {
      return -1;
    }

    bool is_key = false;
    uint32_t avg_qp = 0;
    uint32_t satd = 0;
    ExtractOutputTelemetry(buffer, is_key, avg_qp, satd);

    uint32_t enc_us = qpc_diff_us(t0, qpc_now());
    frames_encoded_++;
    if (is_key) {
      idr_count_++;
    }
    last_encode_us_ = enc_us;
    if (avg_encode_us_ == 0) {
      avg_encode_us_ = enc_us;
    } else {
      avg_encode_us_ = (avg_encode_us_ * 9U + enc_us) / 10U;
    }
    last_frame_bytes_ = static_cast<uint32_t>(len);
    last_frame_qp_ = avg_qp;
    last_frame_satd_ = satd;
    last_frame_is_key_ = is_key;

    callback(ptr, len, is_key ? 1 : 0, obj, ms);
    return 0;
  }

  DataFormat format_ = H265;
  int32_t width_ = 0;
  int32_t height_ = 0;
  int32_t kbitrate_ = 8000;
  int32_t framerate_ = 60;
  int32_t gop_ = 0;
  bool i444_ = false;
  bool hdr10_ = false;
  bool sdr10_ = false;
  int usage_tier_ = 0;

  int32_t vbv_window_ms_ = 0;
  uint32_t current_vbv_bits_ = 0;
  uint32_t max_frame_bytes_ = 0;
  int32_t min_qp_ = -1;
  int32_t max_qp_ = -1;
  bool pending_force_idr_ = false;
  bool has_valid_yuv_ = false;

  uint64_t frames_encoded_ = 0;
  uint64_t idr_count_ = 0;
  uint64_t reconfig_count_ = 0;
  uint32_t last_encode_us_ = 0;
  uint32_t last_convert_us_ = 0;
  uint32_t avg_encode_us_ = 0;
  uint32_t last_frame_bytes_ = 0;
  uint32_t last_frame_qp_ = 0;
  uint32_t last_frame_satd_ = 0;
  bool last_frame_is_key_ = false;

  std::unique_ptr<NativeDevice> native_;
  AMFFactoryHelper factory_;
  bool factory_inited_ = false;
  amf::AMFContextPtr context_;
  amf::AMFComponentPtr encoder_;

  ComPtr<ID3D11Texture2D> yuv_tex_;
  ComPtr<ID3D11Texture2D> opened_shared_tex_;
  ComPtr<ID3D11Texture2D> cross_staging_tex_;
  ComPtr<ID3D11Texture2D> cross_upload_tex_;
  ComPtr<ID3D11Device> cross_staging_dev_;
  ComPtr<ID3D11DeviceContext> cross_staging_ctx_;
  D3D11_TEXTURE2D_DESC cross_staging_desc_{};
};

} // namespace

extern "C" {

void *amf_enc_native_new_encoder(void *device, int64_t luid, int32_t dataFormat,
                                 int32_t width, int32_t height,
                                 int32_t kbitrate, int32_t framerate,
                                 int32_t gop, int32_t flags) {
  try {
    auto enc = std::make_unique<AmfNativeEncoder>();
    if (!enc->Init(device, luid, dataFormat, width, height, kbitrate, framerate,
                   gop, flags)) {
      return nullptr;
    }
    return enc.release();
  } catch (const std::exception &e) {
    LOG_ERROR(std::string("amf_enc_native_new_encoder exception: ") + e.what());
    return nullptr;
  } catch (...) {
    LOG_ERROR("amf_enc_native_new_encoder unknown exception");
    return nullptr;
  }
}

int amf_enc_native_encode(void *encoder, void *tex,
                          AmfNativeEncodeCallback callback, void *obj,
                          int64_t ms) {
  if (!encoder)
    return -1;
  try {
    return static_cast<AmfNativeEncoder *>(encoder)->Encode(tex, callback, obj,
                                                            ms);
  } catch (...) {
    return -1;
  }
}

int amf_enc_native_encode_repeat(void *encoder,
                                 AmfNativeEncodeCallback callback, void *obj,
                                 int64_t ms) {
  if (!encoder)
    return -1;
  try {
    return static_cast<AmfNativeEncoder *>(encoder)->EncodeRepeat(callback, obj,
                                                                  ms);
  } catch (...) {
    return -1;
  }
}

int amf_enc_native_set_bitrate(void *encoder, int32_t kbitrate) {
  if (!encoder)
    return -1;
  return static_cast<AmfNativeEncoder *>(encoder)->SetBitrate(kbitrate);
}

int amf_enc_native_set_framerate(void *encoder, int32_t framerate) {
  if (!encoder)
    return -1;
  return static_cast<AmfNativeEncoder *>(encoder)->SetFramerate(framerate);
}

int amf_enc_native_force_idr(void *encoder) {
  if (!encoder)
    return -1;
  return static_cast<AmfNativeEncoder *>(encoder)->ForceIdr();
}

int amf_enc_native_set_runtime_params(void *encoder,
                                      const AmfNativeRuntimeParams *params) {
  if (!encoder)
    return -1;
  return static_cast<AmfNativeEncoder *>(encoder)->SetRuntimeParams(params);
}

int amf_enc_native_get_telemetry(void *encoder, AmfNativeTelemetry *out) {
  if (!encoder)
    return -1;
  return static_cast<AmfNativeEncoder *>(encoder)->GetTelemetry(out);
}

void amf_enc_native_destroy_encoder(void *encoder) {
  if (!encoder)
    return;
  delete static_cast<AmfNativeEncoder *>(encoder);
}

} // extern "C"
