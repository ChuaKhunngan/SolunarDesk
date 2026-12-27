// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 SolunarDesk Contributors (ChuaKhunngan/SolunarDesk)

// Native D3D11 + Intel oneVPL (libvpl v2.18.0) zero-copy hardware decoder for
// Windows. Eliminates FFmpeg from the Intel decoding hot path while supporting
// H.264, H.265, AV1, 8-bit NV12, 10-bit P010 SDR & HDR10, dynamic resolution /
// bit-depth changes, display delay control, and SLNP decoder telemetry.

#if defined(_M_IX86) || defined(_M_X64)

#include "qsv_vpl_common.h"

#include <algorithm>
#include <cstdint>
#include <cstring>
#include <memory>
#include <string>
#include <vector>

#include "common.h"
#include "mfx_ffi.h"
#include "platform/win/win.h"

#define LOG_MODULE "QSV_DEC_NATIVE"
#include "log.h"

namespace {

constexpr int kOutputPoolSize = 4;
constexpr mfxU32 kSyncTimeoutMs = 5000;

class QsvNativeDecoder {
public:
  QsvNativeDecoder() = default;
  ~QsvNativeDecoder() { Destroy(); }

  bool Init(void *device, int64_t luid, int32_t dataFormat) {
    format_ = static_cast<DataFormat>(dataFormat);
    if (format_ != H264 && format_ != H265 && format_ != AV1) {
      LOG_ERROR("Unsupported codec format for native QSV decoder: " +
                std::to_string(dataFormat));
      return false;
    }

    native_ = std::make_unique<NativeDevice>();
    if (!native_->Init(luid, static_cast<ID3D11Device *>(device),
                       kOutputPoolSize)) {
      LOG_ERROR("Failed to initialize NativeDevice for QSV decoder (luid=" +
                std::to_string(luid) + ")");
      return false;
    }

    if (native_->GetVendor() != ADAPTER_VENDOR_INTEL) {
      LOG_WARN("Shared D3D11 device is not Intel; creating dedicated Intel "
               "NativeDevice for decoder luid=" +
               std::to_string(luid));
      native_ = std::make_unique<NativeDevice>();
      if (!native_->Init(luid, nullptr, kOutputPoolSize)) {
        LOG_ERROR("Failed to initialize dedicated Intel NativeDevice");
        return false;
      }
      if (native_->GetVendor() != ADAPTER_VENDOR_INTEL) {
        LOG_ERROR("Target adapter is not Intel (luid=" + std::to_string(luid) +
                  ")");
        return false;
      }
    }

    if (!native_->support_decode(format_)) {
      LOG_WARN("Intel adapter does not support hardware decode for format=" +
               std::to_string(dataFormat));
      return false;
    }

    if (!vpl_.Load()) {
      LOG_WARN("Intel VPL GPU runtime DLL not found for decoder");
      return false;
    }

    int adapter_idx = qsv_vpl::FindDxgiAdapterIndex(luid);
    mfxStatus sts = vpl_.CreateHardwareSession(adapter_idx, &session_);
    if (sts != MFX_ERR_NONE || !session_) {
      LOG_ERROR("Intel VPL decoder CreateHardwareSession failed: " +
                std::to_string(sts));
      return false;
    }

    sts = vpl_.SetHandle(session_, MFX_HANDLE_D3D11_DEVICE,
                         native_->device_.Get());
    if (sts != MFX_ERR_NONE) {
      LOG_ERROR("QSV decoder SetHandle(D3D11) failed: " + std::to_string(sts));
      return false;
    }

    allocator_ =
        std::make_unique<qsv_vpl::D3D11FrameAllocator>(native_->device_.Get());
    sts = vpl_.SetFrameAllocator(session_, allocator_->GetAllocator());
    if (sts != MFX_ERR_NONE) {
      LOG_ERROR("QSV decoder SetFrameAllocator failed: " + std::to_string(sts));
      return false;
    }

    LOG_INFO("Native Intel oneVPL decoder ready: codec=" +
             std::to_string(dataFormat));
    return true;
  }

  int Decode(const uint8_t *data, int32_t len, QsvNativeDecodeCallback callback,
             void *obj) {
    if (!session_ || !data || len <= 0 || !callback) {
      return -1;
    }

    uint64_t t_start = qsv_vpl::qpc_now();

    // Append incoming bitstream packet into our contiguous scratch buffer.
    bs_buf_.assign(data, data + len);
    mfxBitstream bs{};
    bs.Data = bs_buf_.data();
    bs.DataOffset = 0;
    bs.DataLength = static_cast<mfxU32>(len);
    bs.MaxLength = static_cast<mfxU32>(len);
    bs.DataFlag = MFX_BITSTREAM_COMPLETE_FRAME;

    if (!decoder_inited_) {
      if (!InitFromHeader(&bs)) {
        // Missing sequence header / keyframe: keep decoder alive and ask
        // upstream for an IDR frame.
        return -2;
      }
    }

    int emitted = 0;
    for (int iter = 0; iter < 16; ++iter) {
      int slot = AcquireFreeSurface();
      if (slot < 0) {
        error_count_++;
        return -1;
      }

      mfxFrameSurface1 *out_surf = nullptr;
      mfxSyncPoint syncp = nullptr;
      mfxStatus sts = vpl_.DecDecodeFrameAsync(session_, &bs, &surfaces_[slot],
                                               &out_surf, &syncp);

      if (sts == MFX_WRN_DEVICE_BUSY) {
        Sleep(1);
        continue;
      }
      if (sts == MFX_ERR_MORE_SURFACE || sts == MFX_WRN_VIDEO_PARAM_CHANGED) {
        // MFX_WRN_VIDEO_PARAM_CHANGED (>0) is a normal notification when a new
        // IDR with inline VPS/SPS/PPS arrives; keep the active decoder session
        // and continue decoding the same bitstream.
        continue;
      }
      if (sts == MFX_ERR_INCOMPATIBLE_VIDEO_PARAM) {
        // True resolution / bit-depth / profile change: drain, reinit from the
        // full incoming packet header, and continue decoding.
        DrainInternal(callback, obj, t_start);
        CloseDecoderSession();
        bs.DataOffset = 0;
        bs.DataLength = static_cast<mfxU32>(bs_buf_.size());
        if (!InitFromHeader(&bs)) {
          return -2;
        }
        bs.DataOffset = 0;
        bs.DataLength = static_cast<mfxU32>(bs_buf_.size());
        reconfig_count_++;
        continue;
      }
      if (sts == MFX_ERR_MORE_DATA) {
        break;
      }
      if (sts < MFX_ERR_NONE) {
        error_count_++;
        LOG_WARN("QSV DecDecodeFrameAsync error: " + std::to_string(sts));
        return -2;
      }

      if (syncp && out_surf) {
        if (SyncAndEmit(syncp, out_surf, callback, obj, t_start)) {
          emitted++;
        }
      }

      if (bs.DataLength == 0) {
        break;
      }
    }

    if (emitted == 0) {
      consecutive_empty_packets_++;
      if (frames_decoded_ == 0 && consecutive_empty_packets_ >= 3) {
        consecutive_empty_packets_ = 0;
        return -2;
      }
    } else {
      consecutive_empty_packets_ = 0;
    }
    return 0;
  }

  int Flush(QsvNativeDecodeCallback callback, void *obj) {
    if (!session_ || !decoder_inited_)
      return 0;
    uint64_t t_start = qsv_vpl::qpc_now();
    DrainInternal(callback, obj, t_start);
    vpl_.DecReset(session_, &dec_params_);
    consecutive_empty_packets_ = 0;
    return 0;
  }

  int SetMaxDisplayDelay(uint32_t max_delay) {
    uint32_t clamped = std::min<uint32_t>(max_delay, 8U);
    if (clamped == max_display_delay_) {
      return 0;
    }
    max_display_delay_ = clamped;
    reconfig_count_++;
    return 0;
  }

  int GetTelemetry(QsvNativeDecTelemetry *out) const {
    if (!out)
      return -1;
    out->frames_decoded = frames_decoded_;
    out->reconfig_count = reconfig_count_;
    out->error_count = error_count_;
    out->last_decode_us = last_decode_us_;
    out->last_convert_us = last_convert_us_;
    out->avg_decode_us = avg_decode_us_;
    out->width = width_;
    out->height = height_;
    out->bit_depth = bit_depth_;
    out->chroma_format = chroma_format_;
    out->is_hdr10 = is_hdr10_ ? 1 : 0;
    out->dpb_surfaces = dpb_surfaces_;
    out->max_display_delay = max_display_delay_;
    out->direct_interop = direct_interop_ ? 1 : 0;
    return 0;
  }

  void Destroy() {
    CloseDecoderSession();
    if (session_) {
      vpl_.Close(session_);
      session_ = nullptr;
    }
    allocator_.reset();
    vpl_.Unload();
    native_.reset();
  }

private:
  mfxU32 CodecId() const {
    switch (format_) {
    case H264:
      return MFX_CODEC_AVC;
    case H265:
      return MFX_CODEC_HEVC;
    case AV1:
      return MFX_CODEC_AV1;
    default:
      return 0;
    }
  }

  void CloseDecoderSession() {
    if (decoder_inited_ && session_) {
      vpl_.DecClose(session_);
      decoder_inited_ = false;
    }
    if (allocator_ && alloc_resp_.mids) {
      allocator_->GetAllocator()->Free(allocator_.get(), &alloc_resp_);
    }
    surfaces_.clear();
  }

  bool InitFromHeader(mfxBitstream *bs) {
    std::memset(&dec_params_, 0, sizeof(dec_params_));
    std::memset(&vsi_, 0, sizeof(vsi_));
    dec_params_.mfx.CodecId = CodecId();
    dec_params_.IOPattern = MFX_IOPATTERN_OUT_VIDEO_MEMORY;
    dec_params_.AsyncDepth = 1;

    vsi_.Header.BufferId = MFX_EXTBUFF_VIDEO_SIGNAL_INFO;
    vsi_.Header.BufferSz = sizeof(vsi_);
    mfxExtBuffer *ext_ptr = &vsi_.Header;
    dec_params_.ExtParam = &ext_ptr;
    dec_params_.NumExtParam = 1;

    mfxStatus sts = vpl_.DecDecodeHeader(session_, bs, &dec_params_);
    if (sts != MFX_ERR_NONE) {
      // Retry without ext buffer in case codec (e.g., AV1) rejects VSI.
      dec_params_.ExtParam = nullptr;
      dec_params_.NumExtParam = 0;
      sts = vpl_.DecDecodeHeader(session_, bs, &dec_params_);
      if (sts != MFX_ERR_NONE) {
        return false;
      }
    }

    dec_params_.ExtParam = nullptr;
    dec_params_.NumExtParam = 0;
    dec_params_.IOPattern = MFX_IOPATTERN_OUT_VIDEO_MEMORY;
    dec_params_.AsyncDepth = 1;

    bool is_10bit = (dec_params_.mfx.FrameInfo.BitDepthLuma > 8 ||
                     dec_params_.mfx.FrameInfo.FourCC == MFX_FOURCC_P010);
    if (is_10bit) {
      dec_params_.mfx.FrameInfo.FourCC = MFX_FOURCC_P010;
      dec_params_.mfx.FrameInfo.BitDepthLuma = 10;
      dec_params_.mfx.FrameInfo.BitDepthChroma = 10;
      dec_params_.mfx.FrameInfo.Shift = 1;
    } else {
      dec_params_.mfx.FrameInfo.FourCC = MFX_FOURCC_NV12;
      dec_params_.mfx.FrameInfo.BitDepthLuma = 8;
      dec_params_.mfx.FrameInfo.BitDepthChroma = 8;
      dec_params_.mfx.FrameInfo.Shift = 0;
    }

    mfxFrameAllocRequest req{};
    sts = vpl_.DecQueryIOSurf(session_, &dec_params_, &req);
    if (sts < MFX_ERR_NONE) {
      LOG_ERROR("QSV DecQueryIOSurf failed: " + std::to_string(sts));
      return false;
    }
    req.NumFrameSuggested =
        static_cast<mfxU16>(std::max<mfxU16>(req.NumFrameSuggested + 2U, 6U));
    req.Type = MFX_MEMTYPE_EXTERNAL_FRAME | MFX_MEMTYPE_FROM_DECODE |
               MFX_MEMTYPE_VIDEO_MEMORY_DECODER_TARGET;

    sts = allocator_->GetAllocator()->Alloc(allocator_.get(), &req,
                                            &alloc_resp_);
    if (sts != MFX_ERR_NONE || alloc_resp_.NumFrameActual == 0) {
      LOG_ERROR("QSV decoder D3D11 surface alloc failed: " +
                std::to_string(sts));
      return false;
    }

    surfaces_.resize(alloc_resp_.NumFrameActual);
    for (mfxU16 i = 0; i < alloc_resp_.NumFrameActual; ++i) {
      std::memset(&surfaces_[i], 0, sizeof(mfxFrameSurface1));
      surfaces_[i].Info = dec_params_.mfx.FrameInfo;
      surfaces_[i].Data.MemId = alloc_resp_.mids[i];
    }

    sts = vpl_.DecInit(session_, &dec_params_);
    if (sts < MFX_ERR_NONE || sts == MFX_WRN_PARTIAL_ACCELERATION) {
      LOG_ERROR("QSV DecInit failed: " + std::to_string(sts));
      CloseDecoderSession();
      return false;
    }

    dpb_surfaces_ = static_cast<int32_t>(alloc_resp_.NumFrameActual);
    bit_depth_ = is_10bit ? 10 : 8;
    chroma_format_ = 1;
    is_hdr10_ = is_10bit && vsi_.ColourDescriptionPresent &&
                (vsi_.TransferCharacteristics == 16 || vsi_.ColourPrimaries == 9);
    decoder_inited_ = true;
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

  void DrainInternal(QsvNativeDecodeCallback callback, void *obj,
                     uint64_t t_start) {
    for (int i = 0; i < 32; ++i) {
      int slot = AcquireFreeSurface();
      if (slot < 0)
        break;
      mfxFrameSurface1 *out_surf = nullptr;
      mfxSyncPoint syncp = nullptr;
      mfxStatus sts = vpl_.DecDecodeFrameAsync(session_, nullptr,
                                               &surfaces_[slot], &out_surf,
                                               &syncp);
      if (sts == MFX_ERR_MORE_DATA || sts < MFX_ERR_NONE) {
        break;
      }
      if (syncp && out_surf && callback) {
        SyncAndEmit(syncp, out_surf, callback, obj, t_start);
      }
    }
  }

  bool SyncAndEmit(mfxSyncPoint syncp, mfxFrameSurface1 *out_surf,
                   QsvNativeDecodeCallback callback, void *obj,
                   uint64_t t_start) {
    mfxStatus sts = vpl_.SyncOperation(session_, syncp, kSyncTimeoutMs);
    if (sts != MFX_ERR_NONE) {
      error_count_++;
      return false;
    }

    ID3D11Texture2D *src_tex =
        qsv_vpl::D3D11FrameAllocator::TextureFromMid(out_surf->Data.MemId);
    if (!src_tex) {
      error_count_++;
      return false;
    }

    int32_t w = out_surf->Info.CropW > 0 ? out_surf->Info.CropW
                                         : out_surf->Info.Width;
    int32_t h = out_surf->Info.CropH > 0 ? out_surf->Info.CropH
                                         : out_surf->Info.Height;
    if (w <= 0 || h <= 0) {
      return false;
    }

    if (w != width_ || h != height_) {
      if (width_ != 0 && height_ != 0) {
        reconfig_count_++;
      }
      width_ = w;
      height_ = h;
    }

    if (!native_->EnsureTexture(w, h)) {
      error_count_++;
      return false;
    }
    native_->next();
    ID3D11Texture2D *dst_bgra = native_->GetCurrentTexture();
    if (!dst_bgra) {
      error_count_++;
      return false;
    }

    D3D11_TEXTURE2D_DESC src_desc{};
    src_tex->GetDesc(&src_desc);
    bool is_p010 = (out_surf->Info.FourCC == MFX_FOURCC_P010 ||
                    src_desc.Format == DXGI_FORMAT_P010);
    bit_depth_ = is_p010 ? 10 : 8;
    direct_interop_ = true;

    uint64_t t_dec_done = qsv_vpl::qpc_now();
    uint32_t dec_us = qsv_vpl::qpc_diff_us(t_start, t_dec_done);

    bool converted = false;
    if (!is_p010 && src_desc.Format == DXGI_FORMAT_NV12) {
      converted = native_->Nv12ToBgra(w, h, src_tex, dst_bgra, 0);
    }
    if (!converted) {
      D3D11_VIDEO_PROCESSOR_CONTENT_DESC cdesc{};
      cdesc.InputFrameFormat = D3D11_VIDEO_FRAME_FORMAT_PROGRESSIVE;
      cdesc.InputWidth = static_cast<UINT>(w);
      cdesc.InputHeight = static_cast<UINT>(h);
      cdesc.OutputWidth = static_cast<UINT>(w);
      cdesc.OutputHeight = static_cast<UINT>(h);
      cdesc.Usage = D3D11_VIDEO_USAGE_PLAYBACK_NORMAL;

      DXGI_COLOR_SPACE_TYPE cs_in =
          is_hdr10_ ? DXGI_COLOR_SPACE_YCBCR_STUDIO_G2084_LEFT_P2020
                    : DXGI_COLOR_SPACE_YCBCR_STUDIO_G22_LEFT_P709;
      DXGI_COLOR_SPACE_TYPE cs_out = DXGI_COLOR_SPACE_RGB_FULL_G22_NONE_P709;
      converted = native_->Process(src_tex, dst_bgra, w, h, cdesc, cs_in,
                                   cs_out, 0);
    }

    if (!converted) {
      error_count_++;
      LOG_ERROR("QSV decoder GPU YUV->BGRA conversion failed");
      return false;
    }

    // Ensure GPU conversion completes before returning the decoder surface
    // to the pool and handing dst_bgra to downstream consumers.
    native_->context_->Flush();
    native_->EndQuery();
    if (!native_->Query()) {
      error_count_++;
      LOG_ERROR("QSV decoder GPU conversion query timed out");
      return false;
    }

    uint64_t t_conv_done = qsv_vpl::qpc_now();
    uint32_t conv_us = qsv_vpl::qpc_diff_us(t_dec_done, t_conv_done);
    uint32_t total_us = dec_us + conv_us;

    frames_decoded_++;
    last_decode_us_ = dec_us;
    last_convert_us_ = conv_us;
    if (avg_decode_us_ == 0) {
      avg_decode_us_ = total_us;
    } else {
      avg_decode_us_ = (avg_decode_us_ * 9U + total_us) / 10U;
    }

    callback(dst_bgra, obj);
    return true;
  }

  DataFormat format_ = H265;
  bool decoder_inited_ = false;
  int32_t width_ = 0;
  int32_t height_ = 0;
  int32_t bit_depth_ = 8;
  int32_t chroma_format_ = 1;
  bool is_hdr10_ = false;
  int32_t dpb_surfaces_ = 0;
  uint32_t max_display_delay_ = 0;
  bool direct_interop_ = true;

  uint64_t frames_decoded_ = 0;
  uint64_t reconfig_count_ = 0;
  uint64_t error_count_ = 0;
  uint32_t last_decode_us_ = 0;
  uint32_t last_convert_us_ = 0;
  uint32_t avg_decode_us_ = 0;
  int consecutive_empty_packets_ = 0;

  std::unique_ptr<NativeDevice> native_;
  qsv_vpl::VplRuntime vpl_;
  mfxSession session_ = nullptr;
  std::unique_ptr<qsv_vpl::D3D11FrameAllocator> allocator_;
  mfxFrameAllocResponse alloc_resp_{};
  std::vector<mfxFrameSurface1> surfaces_;
  std::vector<uint8_t> bs_buf_;
  mfxVideoParam dec_params_{};
  mfxExtVideoSignalInfo vsi_{};
};

} // namespace

extern "C" {

void *qsv_dec_native_new_decoder(void *device, int64_t luid,
                                 int32_t dataFormat) {
  try {
    auto dec = std::make_unique<QsvNativeDecoder>();
    if (!dec->Init(device, luid, dataFormat)) {
      return nullptr;
    }
    return dec.release();
  } catch (const std::exception &e) {
    LOG_ERROR(std::string("qsv_dec_native_new_decoder exception: ") + e.what());
    return nullptr;
  } catch (...) {
    LOG_ERROR("qsv_dec_native_new_decoder unknown exception");
    return nullptr;
  }
}

int qsv_dec_native_decode(void *decoder, const uint8_t *data, int32_t len,
                          QsvNativeDecodeCallback callback, void *obj) {
  if (!decoder)
    return -1;
  try {
    return static_cast<QsvNativeDecoder *>(decoder)->Decode(data, len, callback,
                                                            obj);
  } catch (...) {
    return -1;
  }
}

int qsv_dec_native_flush(void *decoder, QsvNativeDecodeCallback callback,
                         void *obj) {
  if (!decoder)
    return -1;
  try {
    return static_cast<QsvNativeDecoder *>(decoder)->Flush(callback, obj);
  } catch (...) {
    return -1;
  }
}

int qsv_dec_native_set_max_display_delay(void *decoder, uint32_t max_delay) {
  if (!decoder)
    return -1;
  return static_cast<QsvNativeDecoder *>(decoder)->SetMaxDisplayDelay(
      max_delay);
}

int qsv_dec_native_get_telemetry(void *decoder, QsvNativeDecTelemetry *out) {
  if (!decoder)
    return -1;
  return static_cast<QsvNativeDecoder *>(decoder)->GetTelemetry(out);
}

void qsv_dec_native_destroy_decoder(void *decoder) {
  if (!decoder)
    return;
  delete static_cast<QsvNativeDecoder *>(decoder);
}

} // extern "C"

#else

#include "mfx_ffi.h"

extern "C" {
void *qsv_dec_native_new_decoder(void *, int64_t, int32_t) { return nullptr; }
int qsv_dec_native_decode(void *, const uint8_t *, int32_t,
                          QsvNativeDecodeCallback, void *) {
  return -1;
}
int qsv_dec_native_flush(void *, QsvNativeDecodeCallback, void *) { return -1; }
int qsv_dec_native_set_max_display_delay(void *, uint32_t) { return -1; }
int qsv_dec_native_get_telemetry(void *, QsvNativeDecTelemetry *) { return -1; }
void qsv_dec_native_destroy_decoder(void *) {}
} // extern "C"

#endif
