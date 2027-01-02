// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 SolunarDesk Contributors (ChuaKhunngan/SolunarDesk)

// Native D3D11 + Intel oneVPL (libvpl v2.18.0) zero-copy hardware encoder for
// Windows. Eliminates FFmpeg from the Intel encoding hot path while preserving
// full modern Intel GPU capabilities (Gen12 Xe / Iris Xe / Arc Alchemist /
// Battlemage / Core Ultra: H.265 / H.264 / AV1, 8-bit NV12, 10-bit P010 SDR &
// HDR10, cross-GPU OpenSharedResource + staging fallback, SKU fallback ladders,
// and vendor-agnostic SLNP runtime control + hardware telemetry).

#if defined(_M_IX86) || defined(_M_X64)

#include "qsv_vpl_common.h"

#include <cmath>
#include <memory>
#include <string>
#include <vector>

#include "common.h"
#include "mfx_ffi.h"
#include "platform/win/win.h"

#define LOG_MODULE "QSV_ENC_NATIVE"
#include "log.h"

using Microsoft::WRL::ComPtr;

namespace {

constexpr mfxU32 kSyncTimeoutMs = 5000;
constexpr size_t kMinBitstreamBytes = 4 * 1024 * 1024;

static inline mfxU32 AlignUp(mfxU32 val, mfxU32 align) {
  return (val + align - 1U) & ~(align - 1U);
}

class QsvNativeEncoder {
public:
  QsvNativeEncoder() = default;
  ~QsvNativeEncoder() { Destroy(); }

  bool Init(void *device, int64_t luid, int32_t dataFormat, int32_t width,
            int32_t height, int32_t kbitrate, int32_t framerate, int32_t gop,
            int32_t flags) {
    format_ = static_cast<DataFormat>(dataFormat);
    width_ = width;
    height_ = height;
    kbitrate_ = std::max(kbitrate, 100);
    framerate_ = qsv_vpl::clamp_val(framerate, 1, 240);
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
      LOG_ERROR("Unsupported codec format for native QSV encoder: " +
                std::to_string(dataFormat));
      return false;
    }

    // Decline 4:4:4 cleanly so caller steps down or falls back.
    if (i444_) {
      LOG_WARN("Native QSV encoder does not enable 4:4:4; declining init so "
               "caller can step down or fallback");
      return false;
    }

    // H.264 on Intel QSV is 8-bit.
    if (format_ == H264) {
      if (hdr10_) {
        LOG_ERROR("H.264 does not support 10-bit HDR10 on QSV");
        return false;
      }
      if (sdr10_) {
        LOG_WARN("H.264 does not support 10-bit SDR on QSV; stepping down to "
                 "8-bit NV12");
        sdr10_ = false;
      }
    }

    // 1. Initialize D3D11 NativeDevice on target Intel adapter.
    native_ = std::make_unique<NativeDevice>();
    if (!native_->Init(luid, static_cast<ID3D11Device *>(device), 1)) {
      LOG_ERROR("Failed to initialize NativeDevice for QSV encoder (luid=" +
                std::to_string(luid) + ")");
      return false;
    }

    if (native_->GetVendor() != ADAPTER_VENDOR_INTEL) {
      LOG_WARN("Shared D3D11 device is not Intel; creating dedicated Intel "
               "NativeDevice for luid=" +
               std::to_string(luid));
      native_ = std::make_unique<NativeDevice>();
      if (!native_->Init(luid, nullptr, 1)) {
        LOG_ERROR("Failed to initialize dedicated Intel NativeDevice");
        return false;
      }
      if (native_->GetVendor() != ADAPTER_VENDOR_INTEL) {
        LOG_ERROR("Target adapter is not Intel (luid=" + std::to_string(luid) +
                  ")");
        return false;
      }
    }

    // 2. Dynamically load Intel VPL GPU runtime (libmfx64-gen.dll /
    //    libmfxhw64.dll) without linking legacy libmfx.lib.
    if (!vpl_.Load()) {
      LOG_WARN("Intel VPL GPU runtime DLL not found");
      return false;
    }

    int adapter_idx = qsv_vpl::FindDxgiAdapterIndex(luid);
    mfxStatus sts = vpl_.CreateHardwareSession(adapter_idx, &session_);
    if (sts != MFX_ERR_NONE || !session_) {
      LOG_ERROR("Intel VPL CreateHardwareSession failed: " +
                std::to_string(sts));
      return false;
    }

    mfxVersion ver{};
    vpl_.QueryVersion(session_, &ver);

    sts = vpl_.SetHandle(session_, MFX_HANDLE_D3D11_DEVICE,
                         native_->device_.Get());
    if (sts != MFX_ERR_NONE) {
      LOG_ERROR("MFXVideoCORE_SetHandle(D3D11) failed: " + std::to_string(sts));
      return false;
    }

    allocator_ =
        std::make_unique<qsv_vpl::D3D11FrameAllocator>(native_->device_.Get());
    sts = vpl_.SetFrameAllocator(session_, allocator_->GetAllocator());
    if (sts != MFX_ERR_NONE) {
      LOG_ERROR("MFXVideoCORE_SetFrameAllocator failed: " +
                std::to_string(sts));
      return false;
    }

    // 3. Configure & initialize encoder with modern Intel SKU fallback ladder.
    if (!ConfigureAndInitWithFallbacks()) {
      return false;
    }

    // 4. Allocate zero-copy D3D11 input surface pool via our allocator.
    if (!AllocateSurfacePool()) {
      return false;
    }

    // 5. Allocate output bitstream buffer.
    size_t bs_bytes = std::max<size_t>(
        kMinBitstreamBytes,
        static_cast<size_t>(width_) * static_cast<size_t>(height_) * 2U);
    bs_storage_.resize(bs_bytes);
    std::memset(&bitstream_, 0, sizeof(bitstream_));
    bitstream_.Data = bs_storage_.data();
    bitstream_.MaxLength = static_cast<mfxU32>(bs_storage_.size());

    LOG_INFO("Native Intel oneVPL encoder ready (API " +
             std::to_string(ver.Major) + "." + std::to_string(ver.Minor) +
             ", vpl_gen=" + std::to_string(vpl_.is_vpl_gen ? 1 : 0) +
             "): codec=" + std::to_string(dataFormat) + " " +
             std::to_string(width_) + "x" + std::to_string(height_) + "@" +
             std::to_string(framerate_) + "fps " + std::to_string(kbitrate_) +
             "kbps " +
             (is_10bit() ? (hdr10_ ? "P010-HDR10" : "P010-SDR10") : "NV12") +
             " tier=" + std::to_string(init_tier_));
    return true;
  }

  int Encode(void *tex, QsvNativeEncodeCallback callback, void *obj,
             int64_t ms) {
    if (!encoder_inited_ || !tex || !callback) {
      return -1;
    }
    int slot = AcquireFreeSurface();
    if (slot < 0) {
      LOG_ERROR("No unlocked QSV encoder surface available");
      return -1;
    }
    auto *input_tex = static_cast<ID3D11Texture2D *>(tex);
    ID3D11Texture2D *dst_yuv =
        qsv_vpl::D3D11FrameAllocator::TextureFromMid(surfaces_[slot].Data.MemId);
    if (!dst_yuv || !ConvertInputToYuv(input_tex, dst_yuv)) {
      return -1;
    }
    last_surface_slot_ = slot;
    has_valid_yuv_ = true;
    return SubmitAndSync(slot, callback, obj, ms);
  }

  int EncodeRepeat(QsvNativeEncodeCallback callback, void *obj, int64_t ms) {
    if (!encoder_inited_ || !callback || !has_valid_yuv_ ||
        last_surface_slot_ < 0 ||
        last_surface_slot_ >= static_cast<int>(surfaces_.size())) {
      return -1;
    }
    last_convert_us_ = 0;
    return SubmitAndSync(last_surface_slot_, callback, obj, ms);
  }

  int SetBitrate(int32_t kbitrate) {
    if (kbitrate <= 0)
      return -1;
    QsvNativeRuntimeParams p{};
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
    QsvNativeRuntimeParams p{};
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

  int SetRuntimeParams(const QsvNativeRuntimeParams *params) {
    if (!encoder_inited_ || !params) {
      return -1;
    }

    bool changed = false;

    if (params->kbitrate > 0 && params->kbitrate != kbitrate_) {
      kbitrate_ = std::max(params->kbitrate, 100);
      changed = true;
    }
    if (params->framerate > 0 && params->framerate != framerate_) {
      framerate_ = qsv_vpl::clamp_val(params->framerate, 1, 240);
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
      int clamped = qsv_vpl::clamp_val(static_cast<int>(params->min_qp), 0, 51);
      if (min_qp_ != clamped) {
        min_qp_ = clamped;
        changed = true;
      }
    } else if (params->min_qp == -2 && min_qp_ != -1) {
      min_qp_ = -1;
      changed = true;
    }

    if (params->max_qp >= 1) {
      int clamped = qsv_vpl::clamp_val(static_cast<int>(params->max_qp), 1, 51);
      if (max_qp_ != clamped) {
        max_qp_ = clamped;
        changed = true;
      }
    } else if (params->max_qp == -2 && max_qp_ != -1) {
      max_qp_ = -1;
      changed = true;
    }

    if (min_qp_ >= 0 && max_qp_ >= 0 && min_qp_ > max_qp_) {
      min_qp_ = max_qp_;
    }

    if (params->force_idr != 0) {
      pending_force_idr_ = true;
    }

    if (changed) {
      if (ApplyDynamicReset(true, false) || ApplyDynamicReset(false, false) ||
          ApplyDynamicReset(false, true) || ReinitEncoderInPlace()) {
        reconfig_count_++;
      } else {
        LOG_WARN("MFXVideoENCODE_Reset and in-place reinit rejected runtime "
                 "update; keeping active session");
      }
    }
    return 0;
  }

  int GetTelemetry(QsvNativeTelemetry *out) const {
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
    if (encoder_inited_ && session_) {
      vpl_.EncClose(session_);
      encoder_inited_ = false;
    }
    if (allocator_ && alloc_resp_.mids) {
      allocator_->GetAllocator()->Free(allocator_.get(), &alloc_resp_);
    }
    surfaces_.clear();
    if (session_) {
      vpl_.Close(session_);
      session_ = nullptr;
    }
    allocator_.reset();
    opened_shared_tex_.Reset();
    cross_upload_tex_.Reset();
    cross_staging_tex_.Reset();
    cross_staging_dev_.Reset();
    cross_staging_ctx_.Reset();
    vpl_.Unload();
    native_.reset();
  }

private:
  bool is_10bit() const { return hdr10_ || sdr10_; }

  mfxU32 CodecId() const {
    switch (format_) {
    case H265:
      return MFX_CODEC_HEVC;
    case H264:
      return MFX_CODEC_AVC;
    case AV1:
      return MFX_CODEC_AV1;
    default:
      return 0;
    }
  }

  uint32_t ComputeVbvBits() const {
    int64_t bps = static_cast<int64_t>(kbitrate_) * 1000LL;
    int64_t vbv = 0;
    if (vbv_window_ms_ > 0) {
      vbv = (bps * vbv_window_ms_) / 1000LL;
    } else {
      vbv = (bps * 3LL) / (std::max(framerate_, 1) * 2LL);
    }
    if (max_frame_bytes_ > 0) {
      int64_t cap_bits = static_cast<int64_t>(max_frame_bytes_) * 8LL;
      vbv = std::min(vbv, std::max<int64_t>(cap_bits, 65536LL));
    }
    vbv = qsv_vpl::clamp_val<int64_t>(vbv, 65536LL, 200000000LL);
    return static_cast<uint32_t>(vbv);
  }

  void BuildVideoParam(int tier, bool include_qp, bool lock_hrd = false) {
    std::memset(&enc_params_, 0, sizeof(enc_params_));
    std::memset(&co2_, 0, sizeof(co2_));
    std::memset(&co3_, 0, sizeof(co3_));
    std::memset(&vsi_, 0, sizeof(vsi_));
    ext_bufs_.clear();

    uint32_t vbv_bits = ComputeVbvBits();
    current_vbv_bits_ = vbv_bits;

    // Select BRC multiplier if bitrate exceeds 16-bit TargetKbps limit.
    mfxU16 brc_mult = lock_hrd ? init_brc_mult_ : 1;
    int32_t scaled_kbps = kbitrate_;
    int32_t scaled_max_kbps = (kbitrate_ * 5) / 4;
    if (!lock_hrd && scaled_max_kbps > 60000) {
      brc_mult = static_cast<mfxU16>((scaled_max_kbps + 59999) / 60000);
    }
    if (brc_mult > 1) {
      scaled_kbps = std::max(1, kbitrate_ / brc_mult);
      scaled_max_kbps = std::max(scaled_kbps, scaled_max_kbps / brc_mult);
    }
    scaled_kbps = std::min(scaled_kbps, 65000);
    scaled_max_kbps = std::min(scaled_max_kbps, 65000);

    mfxU32 vbv_kb = std::max<mfxU32>(8U, (vbv_bits + 8191U) / 8192U);
    if (brc_mult > 1) {
      vbv_kb = std::max<mfxU32>(8U, vbv_kb / brc_mult);
    }
    vbv_kb = std::min<mfxU32>(vbv_kb, 65535U);
    mfxU32 init_delay_kb = vbv_kb / 2U;
    if (lock_hrd && init_vbv_kb_ > 0) {
      vbv_kb = init_vbv_kb_;
      init_delay_kb = init_delay_kb_;
    }

    enc_params_.IOPattern = MFX_IOPATTERN_IN_VIDEO_MEMORY;
    enc_params_.AsyncDepth = 1;
    enc_params_.mfx.CodecId = CodecId();

    if (tier == 0) {
      enc_params_.mfx.LowPower = MFX_CODINGOPTION_ON;
      enc_params_.mfx.TargetUsage = MFX_TARGETUSAGE_BEST_SPEED;
    } else if (tier == 1) {
      enc_params_.mfx.LowPower = MFX_CODINGOPTION_ON;
      enc_params_.mfx.TargetUsage = MFX_TARGETUSAGE_BALANCED;
    } else if (tier == 2) {
      enc_params_.mfx.LowPower = MFX_CODINGOPTION_OFF;
      enc_params_.mfx.TargetUsage = MFX_TARGETUSAGE_BEST_SPEED;
    } else {
      enc_params_.mfx.LowPower = MFX_CODINGOPTION_UNKNOWN;
      enc_params_.mfx.TargetUsage = MFX_TARGETUSAGE_BALANCED;
    }

    if (format_ == H265) {
      enc_params_.mfx.CodecProfile =
          is_10bit() ? MFX_PROFILE_HEVC_MAIN10 : MFX_PROFILE_HEVC_MAIN;
    } else if (format_ == H264) {
      enc_params_.mfx.CodecProfile = MFX_PROFILE_AVC_HIGH;
    } else if (format_ == AV1) {
      enc_params_.mfx.CodecProfile = MFX_PROFILE_AV1_MAIN;
    }

    enc_params_.mfx.RateControlMethod = MFX_RATECONTROL_CBR;
    enc_params_.mfx.BRCParamMultiplier = brc_mult;
    enc_params_.mfx.TargetKbps = static_cast<mfxU16>(scaled_kbps);
    enc_params_.mfx.MaxKbps = static_cast<mfxU16>(scaled_max_kbps);
    enc_params_.mfx.BufferSizeInKB = static_cast<mfxU16>(vbv_kb);
    enc_params_.mfx.InitialDelayInKB = static_cast<mfxU16>(init_delay_kb);

    enc_params_.mfx.GopPicSize =
        (gop_ > 0 && gop_ < 0xFFFF) ? static_cast<mfxU16>(gop_) : 0xFFFF;
    enc_params_.mfx.GopRefDist = 1; // Zero B-frames for ultra-low latency
    enc_params_.mfx.NumRefFrame = 1;
    enc_params_.mfx.IdrInterval = (format_ == H265) ? 1 : 0;

    enc_params_.mfx.FrameInfo.FourCC =
        is_10bit() ? MFX_FOURCC_P010 : MFX_FOURCC_NV12;
    enc_params_.mfx.FrameInfo.ChromaFormat = MFX_CHROMAFORMAT_YUV420;
    enc_params_.mfx.FrameInfo.BitDepthLuma = is_10bit() ? 10 : 8;
    enc_params_.mfx.FrameInfo.BitDepthChroma = is_10bit() ? 10 : 8;
    enc_params_.mfx.FrameInfo.Shift = is_10bit() ? 1 : 0;
    enc_params_.mfx.FrameInfo.PicStruct = MFX_PICSTRUCT_PROGRESSIVE;
    enc_params_.mfx.FrameInfo.FrameRateExtN = static_cast<mfxU32>(framerate_);
    enc_params_.mfx.FrameInfo.FrameRateExtD = 1;
    enc_params_.mfx.FrameInfo.CropX = 0;
    enc_params_.mfx.FrameInfo.CropY = 0;
    enc_params_.mfx.FrameInfo.CropW = static_cast<mfxU16>(width_);
    enc_params_.mfx.FrameInfo.CropH = static_cast<mfxU16>(height_);
    enc_params_.mfx.FrameInfo.Width =
        static_cast<mfxU16>(AlignUp(static_cast<mfxU32>(width_), 16));
    enc_params_.mfx.FrameInfo.Height =
        static_cast<mfxU16>(AlignUp(static_cast<mfxU32>(height_), 16));

    if (tier <= 2) {
      co2_.Header.BufferId = MFX_EXTBUFF_CODING_OPTION2;
      co2_.Header.BufferSz = sizeof(co2_);
      co2_.RepeatPPS = MFX_CODINGOPTION_ON;
      co2_.MaxFrameSize = lock_hrd ? init_max_frame_bytes_ : max_frame_bytes_;
      if (include_qp) {
        if (min_qp_ >= 0) {
          mfxU8 q = static_cast<mfxU8>(std::max(1, min_qp_));
          co2_.MinQPI = q;
          co2_.MinQPP = q;
        }
        if (max_qp_ >= 1) {
          mfxU8 q = static_cast<mfxU8>(max_qp_);
          co2_.MaxQPI = q;
          co2_.MaxQPP = q;
        }
      }
      ext_bufs_.push_back(&co2_.Header);
    }

    if (tier == 0) {
      co3_.Header.BufferId = MFX_EXTBUFF_CODING_OPTION3;
      co3_.Header.BufferSz = sizeof(co3_);
      co3_.LowDelayBRC = MFX_CODINGOPTION_ON;
      ext_bufs_.push_back(&co3_.Header);
    }

    if (tier <= 1 && (format_ == H265 || format_ == H264)) {
      vsi_.Header.BufferId = MFX_EXTBUFF_VIDEO_SIGNAL_INFO;
      vsi_.Header.BufferSz = sizeof(vsi_);
      vsi_.VideoFormat = 5; // Unspecified
      vsi_.VideoFullRange = 0; // Studio range
      vsi_.ColourDescriptionPresent = 1;
      if (hdr10_) {
        vsi_.ColourPrimaries = 9;          // BT.2020
        vsi_.TransferCharacteristics = 16; // SMPTE ST 2084 PQ
        vsi_.MatrixCoefficients = 9;       // BT.2020 NCL
      } else {
        vsi_.ColourPrimaries = 1;          // BT.709
        vsi_.TransferCharacteristics = 1;  // BT.709
        vsi_.MatrixCoefficients = 1;       // BT.709
      }
      ext_bufs_.push_back(&vsi_.Header);
    }

    if (!ext_bufs_.empty()) {
      enc_params_.ExtParam = ext_bufs_.data();
      enc_params_.NumExtParam = static_cast<mfxU16>(ext_bufs_.size());
    }
  }

  bool TryInitTier(int tier, bool include_qp = false) {
    BuildVideoParam(tier, include_qp, false);
    mfxStatus sts = vpl_.EncInit(session_, &enc_params_);
    if (sts == MFX_ERR_NONE || sts == MFX_WRN_PARTIAL_ACCELERATION ||
        sts == MFX_WRN_INCOMPATIBLE_VIDEO_PARAM) {
      if (sts == MFX_WRN_PARTIAL_ACCELERATION) {
        vpl_.EncClose(session_);
        return false;
      }
      init_tier_ = tier;
      init_brc_mult_ = enc_params_.mfx.BRCParamMultiplier;
      init_vbv_kb_ = enc_params_.mfx.BufferSizeInKB;
      init_delay_kb_ = enc_params_.mfx.InitialDelayInKB;
      init_max_frame_bytes_ = max_frame_bytes_;
      encoder_inited_ = true;
      return true;
    }
    LOG_WARN("QSV EncInit failed (tier=" + std::to_string(tier) +
             ", 10bit=" + std::to_string(is_10bit() ? 1 : 0) +
             "): " + std::to_string(sts));
    return false;
  }

  bool ConfigureAndInitWithFallbacks() {
    for (int tier = 0; tier <= 3; ++tier) {
      if (TryInitTier(tier)) {
        return true;
      }
    }

    // Modern SKU fallback: if 10-bit SDR was requested and hardware rejected
    // P010, step down gracefully to 8-bit NV12 (never silently step down HDR10).
    if (sdr10_) {
      LOG_WARN("QSV hardware rejected 10-bit SDR P010; stepping down to 8-bit "
               "NV12");
      sdr10_ = false;
      for (int tier = 0; tier <= 3; ++tier) {
        if (TryInitTier(tier)) {
          return true;
        }
      }
    }

    LOG_ERROR("All Intel oneVPL encoder init tiers failed");
    return false;
  }

  bool ApplyDynamicReset(bool include_qp, bool lock_hrd) {
    BuildVideoParam(init_tier_, include_qp, lock_hrd);
    mfxStatus sts = vpl_.EncReset(session_, &enc_params_);
    return (sts == MFX_ERR_NONE || sts == MFX_WRN_INCOMPATIBLE_VIDEO_PARAM);
  }

  bool ReinitEncoderInPlace() {
    if (!session_) {
      return false;
    }
    vpl_.EncClose(session_);
    encoder_inited_ = false;
    if (TryInitTier(init_tier_, true) || TryInitTier(init_tier_, false)) {
      pending_force_idr_ = true;
      return true;
    }
    return false;
  }

  bool AllocateSurfacePool() {
    mfxFrameAllocRequest req{};
    mfxStatus sts = vpl_.EncQueryIOSurf(session_, &enc_params_, &req);
    if (sts < MFX_ERR_NONE) {
      LOG_ERROR("MFXVideoENCODE_QueryIOSurf failed: " + std::to_string(sts));
      return false;
    }
    req.NumFrameSuggested =
        static_cast<mfxU16>(std::max<mfxU16>(req.NumFrameSuggested, 4U));
    req.Type = MFX_MEMTYPE_EXTERNAL_FRAME | MFX_MEMTYPE_FROM_ENCODE |
               MFX_MEMTYPE_VIDEO_MEMORY_PROCESSOR_TARGET;

    sts = allocator_->GetAllocator()->Alloc(allocator_.get(), &req,
                                            &alloc_resp_);
    if (sts != MFX_ERR_NONE || alloc_resp_.NumFrameActual == 0) {
      LOG_ERROR("QSV encoder D3D11 surface allocation failed: " +
                std::to_string(sts));
      return false;
    }

    surfaces_.resize(alloc_resp_.NumFrameActual);
    for (mfxU16 i = 0; i < alloc_resp_.NumFrameActual; ++i) {
      std::memset(&surfaces_[i], 0, sizeof(mfxFrameSurface1));
      surfaces_[i].Info = enc_params_.mfx.FrameInfo;
      surfaces_[i].Data.MemId = alloc_resp_.mids[i];
    }
    return true;
  }

  int AcquireFreeSurface() {
    for (int attempt = 0; attempt < 20; ++attempt) {
      for (size_t i = 0; i < surfaces_.size(); ++i) {
        if (surfaces_[i].Data.Locked == 0) {
          return static_cast<int>(i);
        }
      }
      Sleep(1);
    }
    return -1;
  }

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

  bool ConvertInputToYuv(ID3D11Texture2D *input_tex, ID3D11Texture2D *dst_yuv) {
    uint64_t t0 = qsv_vpl::qpc_now();
    ID3D11Texture2D *local_tex = EnsureLocalTexture(input_tex);
    if (!local_tex) {
      return false;
    }

    D3D11_TEXTURE2D_DESC in_desc{};
    local_tex->GetDesc(&in_desc);
    D3D11_TEXTURE2D_DESC dst_desc{};
    dst_yuv->GetDesc(&dst_desc);
    DXGI_FORMAT expected_yuv = is_10bit() ? DXGI_FORMAT_P010 : DXGI_FORMAT_NV12;

    if (in_desc.Format == expected_yuv &&
        in_desc.Width == dst_desc.Width &&
        in_desc.Height == dst_desc.Height) {
      native_->context_->CopyResource(dst_yuv, local_tex);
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
      if (!native_->BgraToNv12(local_tex, dst_yuv, width_, height_, cs_in,
                               cs_out)) {
        LOG_ERROR("NativeDevice::BgraToNv12 failed for QSV input");
        return false;
      }
    }

    native_->context_->Flush();
    last_convert_us_ = qsv_vpl::qpc_diff_us(t0, qsv_vpl::qpc_now());
    return true;
  }

  int SubmitAndSync(int slot, QsvNativeEncodeCallback callback, void *obj,
                    int64_t ms) {
    uint64_t t0 = qsv_vpl::qpc_now();

    mfxFrameSurface1 *surf = &surfaces_[slot];
    surf->Data.TimeStamp = static_cast<mfxU64>(ms) * 90ULL;

    mfxEncodeCtrl ctrl{};
    mfxEncodeCtrl *ctrl_ptr = nullptr;
    bool force_idr = pending_force_idr_ || (frames_encoded_ == 0);
    if (force_idr) {
      ctrl.FrameType =
          MFX_FRAMETYPE_I | MFX_FRAMETYPE_IDR | MFX_FRAMETYPE_REF;
      ctrl_ptr = &ctrl;
    }

    bitstream_.DataOffset = 0;
    bitstream_.DataLength = 0;

    mfxSyncPoint syncp = nullptr;
    mfxStatus sts = MFX_ERR_NONE;
    for (int attempt = 0; attempt < 32; ++attempt) {
      sts = vpl_.EncEncodeFrameAsync(session_, ctrl_ptr, surf, &bitstream_,
                                     &syncp);
      if (sts == MFX_WRN_DEVICE_BUSY) {
        Sleep(1);
        continue;
      }
      break;
    }

    if (sts < MFX_ERR_NONE && sts != MFX_ERR_MORE_DATA) {
      LOG_ERROR("MFXVideoENCODE_EncodeFrameAsync failed: " +
                std::to_string(sts));
      return -1;
    }

    if (force_idr) {
      pending_force_idr_ = false;
    }

    if (!syncp) {
      return 0;
    }

    sts = vpl_.SyncOperation(session_, syncp, kSyncTimeoutMs);
    if (sts != MFX_ERR_NONE) {
      LOG_ERROR("MFXVideoCORE_SyncOperation(encode) failed: " +
                std::to_string(sts));
      return -1;
    }

    if (bitstream_.DataLength == 0) {
      return 0;
    }

    const uint8_t *ptr = bitstream_.Data + bitstream_.DataOffset;
    int len = static_cast<int>(bitstream_.DataLength);
    bool is_key =
        (bitstream_.FrameType & (MFX_FRAMETYPE_IDR | MFX_FRAMETYPE_I)) != 0;

    uint32_t enc_us = qsv_vpl::qpc_diff_us(t0, qsv_vpl::qpc_now());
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
  int init_tier_ = 0;
  mfxU16 init_brc_mult_ = 1;
  mfxU32 init_vbv_kb_ = 0;
  mfxU32 init_delay_kb_ = 0;
  uint32_t init_max_frame_bytes_ = 0;
  bool encoder_inited_ = false;

  int32_t vbv_window_ms_ = 0;
  uint32_t current_vbv_bits_ = 0;
  uint32_t max_frame_bytes_ = 0;
  int32_t min_qp_ = -1;
  int32_t max_qp_ = -1;
  bool pending_force_idr_ = false;
  bool has_valid_yuv_ = false;
  int last_surface_slot_ = -1;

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
  qsv_vpl::VplRuntime vpl_;
  mfxSession session_ = nullptr;
  std::unique_ptr<qsv_vpl::D3D11FrameAllocator> allocator_;
  mfxFrameAllocResponse alloc_resp_{};
  std::vector<mfxFrameSurface1> surfaces_;
  std::vector<uint8_t> bs_storage_;
  mfxBitstream bitstream_{};

  mfxVideoParam enc_params_{};
  mfxExtCodingOption2 co2_{};
  mfxExtCodingOption3 co3_{};
  mfxExtVideoSignalInfo vsi_{};
  std::vector<mfxExtBuffer *> ext_bufs_;

  ComPtr<ID3D11Texture2D> opened_shared_tex_;
  ComPtr<ID3D11Texture2D> cross_staging_tex_;
  ComPtr<ID3D11Texture2D> cross_upload_tex_;
  ComPtr<ID3D11Device> cross_staging_dev_;
  ComPtr<ID3D11DeviceContext> cross_staging_ctx_;
  D3D11_TEXTURE2D_DESC cross_staging_desc_{};
};

} // namespace

extern "C" {

void *qsv_enc_native_new_encoder(void *device, int64_t luid, int32_t dataFormat,
                                 int32_t width, int32_t height,
                                 int32_t kbitrate, int32_t framerate,
                                 int32_t gop, int32_t flags) {
  try {
    auto enc = std::make_unique<QsvNativeEncoder>();
    if (!enc->Init(device, luid, dataFormat, width, height, kbitrate, framerate,
                   gop, flags)) {
      return nullptr;
    }
    return enc.release();
  } catch (const std::exception &e) {
    LOG_ERROR(std::string("qsv_enc_native_new_encoder exception: ") + e.what());
    return nullptr;
  } catch (...) {
    LOG_ERROR("qsv_enc_native_new_encoder unknown exception");
    return nullptr;
  }
}

int qsv_enc_native_encode(void *encoder, void *tex,
                          QsvNativeEncodeCallback callback, void *obj,
                          int64_t ms) {
  if (!encoder)
    return -1;
  try {
    return static_cast<QsvNativeEncoder *>(encoder)->Encode(tex, callback, obj,
                                                            ms);
  } catch (...) {
    return -1;
  }
}

int qsv_enc_native_encode_repeat(void *encoder,
                                 QsvNativeEncodeCallback callback, void *obj,
                                 int64_t ms) {
  if (!encoder)
    return -1;
  try {
    return static_cast<QsvNativeEncoder *>(encoder)->EncodeRepeat(callback, obj,
                                                                  ms);
  } catch (...) {
    return -1;
  }
}

int qsv_enc_native_set_bitrate(void *encoder, int32_t kbitrate) {
  if (!encoder)
    return -1;
  return static_cast<QsvNativeEncoder *>(encoder)->SetBitrate(kbitrate);
}

int qsv_enc_native_set_framerate(void *encoder, int32_t framerate) {
  if (!encoder)
    return -1;
  return static_cast<QsvNativeEncoder *>(encoder)->SetFramerate(framerate);
}

int qsv_enc_native_force_idr(void *encoder) {
  if (!encoder)
    return -1;
  return static_cast<QsvNativeEncoder *>(encoder)->ForceIdr();
}

int qsv_enc_native_set_runtime_params(void *encoder,
                                      const QsvNativeRuntimeParams *params) {
  if (!encoder)
    return -1;
  return static_cast<QsvNativeEncoder *>(encoder)->SetRuntimeParams(params);
}

int qsv_enc_native_get_telemetry(void *encoder, QsvNativeTelemetry *out) {
  if (!encoder)
    return -1;
  return static_cast<QsvNativeEncoder *>(encoder)->GetTelemetry(out);
}

void qsv_enc_native_destroy_encoder(void *encoder) {
  if (!encoder)
    return;
  delete static_cast<QsvNativeEncoder *>(encoder);
}

} // extern "C"

#else

#include "mfx_ffi.h"

extern "C" {
void *qsv_enc_native_new_encoder(void *, int64_t, int32_t, int32_t, int32_t,
                                 int32_t, int32_t, int32_t, int32_t) {
  return nullptr;
}
int qsv_enc_native_encode(void *, void *, QsvNativeEncodeCallback, void *,
                          int64_t) {
  return -1;
}
int qsv_enc_native_encode_repeat(void *, QsvNativeEncodeCallback, void *,
                                 int64_t) {
  return -1;
}
int qsv_enc_native_set_bitrate(void *, int32_t) { return -1; }
int qsv_enc_native_set_framerate(void *, int32_t) { return -1; }
int qsv_enc_native_force_idr(void *) { return -1; }
int qsv_enc_native_set_runtime_params(void *, const QsvNativeRuntimeParams *) {
  return -1;
}
int qsv_enc_native_get_telemetry(void *, QsvNativeTelemetry *) { return -1; }
void qsv_enc_native_destroy_encoder(void *) {}
} // extern "C"

#endif
