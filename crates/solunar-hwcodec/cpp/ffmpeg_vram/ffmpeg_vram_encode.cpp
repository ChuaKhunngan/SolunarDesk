// SPDX-License-Identifier: AGPL-3.0-only
// Originally based on RustDesk hwcodec; modified and extended by SolunarDesk Contributors (2026).

extern "C" {
#include <libavcodec/avcodec.h>
#include <libavcodec/bsf.h>
#include <libavutil/hwcontext.h>
#include <libavutil/imgutils.h>
#include <libavutil/log.h>
#include <libavutil/opt.h>
}

#ifdef _WIN32
#include <libavutil/hwcontext_d3d11va.h>
#include "cuda_d3d11_interop.h"
#endif

#include <algorithm>
#include <memory>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "callback.h"
#include "common.h"
#include "system.h"

#define LOG_MODULE "FFMPEG_VRAM_ENC"
#include <log.h>
#include <util.h>

namespace {

void lockContext(void *lock_ctx);
void unlockContext(void *lock_ctx);

enum class EncoderDriver {
  NVENC,
  AMF,
  QSV,
};

class Encoder {
public:
  Encoder(EncoderDriver driver, const char *name, AVHWDeviceType device_type,
          AVHWDeviceType derived_device_type, AVPixelFormat hw_pixfmt,
          AVPixelFormat sw_pixfmt) {
    driver_ = driver;
    name_ = name;
    device_type_ = device_type;
    derived_device_type_ = derived_device_type;
    hw_pixfmt_ = hw_pixfmt;
    sw_pixfmt_ = sw_pixfmt;
  };
  EncoderDriver driver_;
  std::string name_;
  AVHWDeviceType device_type_;
  AVHWDeviceType derived_device_type_;
  AVPixelFormat hw_pixfmt_;
  AVPixelFormat sw_pixfmt_;
};

class FFmpegVRamEncoder {
public:
  AVCodecContext *c_ = NULL;
  AVBufferRef *hw_device_ctx_ = NULL;
  // These frames own the NV12 input; encode_texture_ only borrows their texture.
  // Releasing the original capture texture does not invalidate this input.
  AVFrame *frame_ = NULL;
  AVFrame *mapped_frame_ = NULL;
  ID3D11Texture2D *encode_texture_ = NULL; // no free
  // Failed normal encode or detected device loss invalidates the repeat input;
  // other repeat failures allow retries. Encoder recreation (including resize)
  // requires a new successful normal encode before repeating.
  bool repeat_ready_ = false;
  AVPacket *pkt_ = NULL;
  AVBSFContext *vui_bsf_ = NULL;
  AVPacket *bsf_pkt_ = NULL;
  std::unique_ptr<NativeDevice> native_ = nullptr;
  ID3D11Device *d3d11Device_ = NULL;
  ID3D11DeviceContext *d3d11DeviceContext_ = NULL;
  std::unique_ptr<Encoder> encoder_ = nullptr;

  void *handle_ = nullptr;
  int64_t luid_;
  DataFormat dataFormat_;
  int32_t width_ = 0;
  int32_t height_ = 0;
  int32_t kbs_;
  int32_t framerate_;
  int32_t gop_;
  bool i444_ = false;
  bool hdr10_ = false;
  bool sdr10_ = false;
#ifdef _WIN32
  CudaD3D11Interop cuda_interop_;
  // Lossless native-format cross-GPU staging bridge (used only when capture
  // texture lives on a different D3D11 device than the encode dGPU). Uses a
  // double-buffered write-combined staging upload ring on the dGPU plus
  // CopyResource DMA to avoid per-frame driver staging copies from
  // UpdateSubresource while keeping zero extra frame latency.
  static constexpr size_t kCrossUploadRingSize = 2;
  ComPtr<ID3D11Device> cross_src_device_ = nullptr;
  ComPtr<ID3D11DeviceContext> cross_src_ctx_ = nullptr;
  ComPtr<ID3D11Texture2D> cross_src_staging_ = nullptr;
  ComPtr<ID3D11Texture2D> cross_dst_staging_[kCrossUploadRingSize];
  ComPtr<ID3D11Texture2D> cross_dst_texture_ = nullptr;
  size_t cross_upload_slot_ = 0;
  UINT cross_width_ = 0;
  UINT cross_height_ = 0;
  DXGI_FORMAT cross_format_ = DXGI_FORMAT_UNKNOWN;
#endif

  const int align_ = 0;
  const bool full_range_ = false;
  const bool bt709_ = false;
  FFmpegVRamEncoder(void *handle, int64_t luid, DataFormat dataFormat,
                    int32_t width, int32_t height, int32_t kbs,
                    int32_t framerate, int32_t gop, bool i444 = false,
                    bool hdr10 = false, bool sdr10 = false) {
    handle_ = handle;
    luid_ = luid;
    dataFormat_ = dataFormat;
    width_ = width;
    height_ = height;
    kbs_ = kbs;
    framerate_ = framerate;
    gop_ = gop;
    i444_ = i444;
    hdr10_ = hdr10 && !i444 && (dataFormat == H265 || dataFormat == AV1);
    sdr10_ = !hdr10_ && sdr10 && !i444 && (dataFormat == H265 || dataFormat == AV1);
  }

  ~FFmpegVRamEncoder() {}

  bool init() {
    const AVCodec *codec = NULL;
    int ret;

    native_ = std::make_unique<NativeDevice>();
    if (!native_->Init(luid_, (ID3D11Device *)handle_)) {
      LOG_ERROR(std::string("NativeDevice init failed"));
      return false;
    }
    d3d11Device_ = native_->device_.Get();
    d3d11Device_->AddRef();
    d3d11DeviceContext_ = native_->context_.Get();
    d3d11DeviceContext_->AddRef();

    AdapterVendor vendor = native_->GetVendor();
    if (!choose_encoder(vendor)) {
      return false;
    }
          LOG_INFO(std::string("encoder name: ") + encoder_->name_);
    if (!(codec = avcodec_find_encoder_by_name(encoder_->name_.c_str()))) {
      LOG_ERROR(std::string("Codec ") + encoder_->name_ + " not found");
      return false;
    }

    if (!(c_ = avcodec_alloc_context3(codec))) {
      LOG_ERROR(std::string("Could not allocate video codec context"));
      return false;
    }

    /* resolution must be a multiple of two */
    c_->width = width_;
    c_->height = height_;
    c_->pix_fmt = encoder_->hw_pixfmt_;
    c_->sw_pix_fmt = encoder_->sw_pixfmt_;
    util_encode::set_av_codec_ctx(c_, encoder_->name_, kbs_, gop_, framerate_);
    if (sdr10_) {
      // Per-instance 10-bit SDR (P010 BT.709/sRGB) VUI so side-by-side HDR10
      // and 10-bit SDR displays can run concurrently without shared state.
      c_->color_range = AVCOL_RANGE_MPEG;
      c_->colorspace = AVCOL_SPC_BT709;
      c_->color_primaries = AVCOL_PRI_BT709;
      c_->color_trc = AVCOL_TRC_IEC61966_2_1;
    }
    if (!util_encode::set_lantency_free(c_->priv_data, encoder_->name_)) {
      return false;
    }
    // util_encode::set_quality(c_->priv_data, encoder_->name_, Quality_Default);
    util_encode::set_rate_control(c_, encoder_->name_, RC_CBR, -1);
    util_encode::set_others(c_->priv_data, encoder_->name_);

    hw_device_ctx_ = av_hwdevice_ctx_alloc(encoder_->device_type_);
    if (!hw_device_ctx_) {
      LOG_ERROR(std::string("av_hwdevice_ctx_create failed"));
      return false;
    }

    AVHWDeviceContext *deviceContext =
        (AVHWDeviceContext *)hw_device_ctx_->data;
    AVD3D11VADeviceContext *d3d11vaDeviceContext =
        (AVD3D11VADeviceContext *)deviceContext->hwctx;
    d3d11vaDeviceContext->device = d3d11Device_;
    d3d11vaDeviceContext->device_context = d3d11DeviceContext_;
    d3d11vaDeviceContext->lock = lockContext;
    d3d11vaDeviceContext->unlock = unlockContext;
    d3d11vaDeviceContext->lock_ctx = this;
    ret = av_hwdevice_ctx_init(hw_device_ctx_);
    if (ret < 0) {
      LOG_ERROR(std::string("av_hwdevice_ctx_init failed, ret = ") + av_err2str(ret));
      return false;
    }
    if (encoder_->derived_device_type_ != AV_HWDEVICE_TYPE_NONE) {
      AVBufferRef *derived_context = nullptr;
      if (encoder_->derived_device_type_ == AV_HWDEVICE_TYPE_CUDA) {
        // FFmpeg does not implement d3d11va -> cuda derivation; create a
        // standalone CUDA device context and bridge via CudaD3D11Interop.
        ret = av_hwdevice_ctx_create(&derived_context, AV_HWDEVICE_TYPE_CUDA,
                                     NULL, NULL, 0);
      } else {
        ret = av_hwdevice_ctx_create_derived(
            &derived_context, encoder_->derived_device_type_, hw_device_ctx_, 0);
      }
      if (ret || !derived_context) {
        LOG_ERROR(std::string("av_hwdevice_ctx_create/derived failed, err = ") +
                  av_err2str(ret));
        return false;
      }
      av_buffer_unref(&hw_device_ctx_);
      hw_device_ctx_ = derived_context;
    }
    c_->hw_device_ctx = av_buffer_ref(hw_device_ctx_);
    if (!set_hwframe_ctx()) {
      return false;
    }

    if (!(pkt_ = av_packet_alloc())) {
      LOG_ERROR(std::string("Could not allocate video packet"));
      return false;
    }

    if ((ret = avcodec_open2(c_, codec, NULL)) < 0) {
      LOG_ERROR(std::string("avcodec_open2 failed, ret = ") + av_err2str(ret) +
                ", name: " + encoder_->name_);
      return false;
    }

    // Work around FFmpeg 7.x bug #11269: hevc_amf / av1_amf hardcode BT.2020 +
    // SMPTE ST 2084 (PQ) VUI metadata whenever encoding 10-bit P010, ignoring
    // avctx->color_primaries and avctx->color_trc. Rewrite the SPS/sequence VUI
    // in-band back to BT.709 / sRGB / studio range so 10-bit SDR stays enabled
    // on AMD GPUs without triggering false HDR10 PQ decode/tonemapping.
    if (encoder_->driver_ == EncoderDriver::AMF && sdr10_) {
      if (!init_amf_sdr10_vui_bsf()) {
        return false;
      }
    }

    if (!(frame_ = av_frame_alloc())) {
      LOG_ERROR(std::string("Could not allocate video frame"));
      return false;
    }
    frame_->format = c_->pix_fmt;
    frame_->width = c_->width;
    frame_->height = c_->height;
    frame_->color_range = c_->color_range;
    frame_->color_primaries = c_->color_primaries;
    frame_->color_trc = c_->color_trc;
    frame_->colorspace = c_->colorspace;
    frame_->chroma_location = c_->chroma_sample_location;

    if ((ret = av_hwframe_get_buffer(c_->hw_frames_ctx, frame_, 0)) < 0) {
      LOG_ERROR(std::string("av_frame_get_buffer failed, ret = ") + av_err2str(ret));
      return false;
    }
    if (frame_->format == AV_PIX_FMT_QSV) {
      mapped_frame_ = av_frame_alloc();
      if (!mapped_frame_) {
        LOG_ERROR(std::string("Could not allocate mapped video frame"));
        return false;
      }
      mapped_frame_->format = AV_PIX_FMT_D3D11;
      ret = av_hwframe_map(mapped_frame_, frame_,
                           AV_HWFRAME_MAP_WRITE | AV_HWFRAME_MAP_OVERWRITE);
      if (ret) {
        LOG_ERROR(std::string("av_hwframe_map failed, err = ") + av_err2str(ret));
        return false;
      }
      encode_texture_ = (ID3D11Texture2D *)mapped_frame_->data[0];
    } else if (frame_->format == AV_PIX_FMT_CUDA) {
#ifdef _WIN32
      AVHWDeviceContext *cuda_dev_ctx = (AVHWDeviceContext *)hw_device_ctx_->data;
      auto *cuda_hwctx =
          reinterpret_cast<SolunarAvCudaDeviceContext *>(cuda_dev_ctx->hwctx);
      if (!cuda_hwctx || !cuda_hwctx->cuda_ctx ||
          !cuda_interop_.Init(cuda_hwctx->cuda_ctx, nullptr,
                              d3d11Device_, width_, height_)) {
        LOG_ERROR(std::string("CUDA-D3D11 4:4:4 interop init failed"));
        return false;
      }
#else
      return false;
#endif
    } else {
      encode_texture_ = (ID3D11Texture2D *)frame_->data[0];
    }

    return true;
  }

  int encode(void *texture, EncodeCallback callback, void *obj, int64_t ms) {
    repeat_ready_ = false;
    if (!texture || !convert(texture))
      return -1;

    int result = do_encode(callback, obj, ms);
    repeat_ready_ = result == 0;
    return result;
  }

  int encode_repeat(EncodeCallback callback, void *obj, int64_t ms) {
    if (!repeat_ready_)
      return -1;

    const HRESULT hr = d3d11Device_->GetDeviceRemovedReason();
    if (FAILED(hr)) {
      repeat_ready_ = false;
      LOG_ERROR([&] {
        std::stringstream message;
        message << "encode_repeat: device lost, cached input invalidated, hr=0x"
                << std::hex << hr << std::dec << ", luid=" << luid_
                << ", encoder=" << encoder_->name_;
        return message.str();
      }());
      return -1;
    }

    int result = do_encode(callback, obj, ms);
    return result;
  }

  int destroy() noexcept {
    int result = 0;
    auto release = [&result](auto cleanup) noexcept {
      try {
        cleanup();
      } catch (const std::exception &e) {
        result = -1;
        LOG_ERROR(std::string("encoder cleanup failed: ") + e.what());
      } catch (...) {
        result = -1;
        LOG_ERROR("encoder cleanup: unknown exception");
      }
    };
    if (bsf_pkt_)
      release([&] { av_packet_free(&bsf_pkt_); });
    if (vui_bsf_)
      release([&] { av_bsf_free(&vui_bsf_); });
    if (pkt_)
      release([&] { av_packet_free(&pkt_); });
#ifdef _WIN32
    release([&] { cuda_interop_.Destroy(); });
    release([&] {
      cross_src_staging_.Reset();
      for (auto &slot : cross_dst_staging_) {
        slot.Reset();
      }
      cross_dst_texture_.Reset();
      cross_src_ctx_.Reset();
      cross_src_device_.Reset();
      cross_upload_slot_ = 0;
      cross_width_ = 0;
      cross_height_ = 0;
      cross_format_ = DXGI_FORMAT_UNKNOWN;
    });
#endif
    if (frame_)
      release([&] { av_frame_free(&frame_); });
    if (mapped_frame_)
      release([&] { av_frame_free(&mapped_frame_); });
    if (c_)
      release([&] { avcodec_free_context(&c_); });
    if (hw_device_ctx_) {
      release([&] { av_buffer_unref(&hw_device_ctx_); });
      // AVHWDeviceContext takes ownership of d3d11 object
      d3d11Device_ = nullptr;
      d3d11DeviceContext_ = nullptr;
    } else {
      release([&] { SAFE_RELEASE(d3d11Device_); });
      release([&] { SAFE_RELEASE(d3d11DeviceContext_); });
    }
    return result;
  }

  int set_bitrate(int kbs) {
    return util_encode::change_bit_rate(c_, encoder_->name_, kbs) ? 0 : -1;
  }

  int set_framerate(int framerate) {
    if (framerate <= 0)
      return -1;
    framerate_ = framerate;
    c_->framerate = av_make_q(framerate, 1);
    if (encoder_ && encoder_->driver_ == EncoderDriver::NVENC && c_->bit_rate > 0) {
      // Recompute 1.5-frame VBV so FFmpeg nvenc.c triggers nvEncReconfigureEncoder
      // with the updated frameRateNum and tight per-frame burst budget.
      int64_t safe_fps = framerate > 15 ? framerate : 15;
      int64_t vbv = (c_->bit_rate * 3) / (safe_fps * 2);
      if (vbv < 160000) vbv = 160000;
      if (vbv > std::numeric_limits<int>::max())
        vbv = std::numeric_limits<int>::max();
      c_->rc_buffer_size = (int)vbv;
    }
    return 0;
  }

private:
  bool choose_encoder(AdapterVendor vendor) {
    if (ADAPTER_VENDOR_NVIDIA == vendor) {
      const char *name = nullptr;
      if (dataFormat_ == H264) {
        name = "h264_nvenc";
      } else if (dataFormat_ == H265) {
        name = "hevc_nvenc";
      } else if (dataFormat_ == AV1) {
        name = "av1_nvenc";
      } else {
        LOG_ERROR(std::string("Unsupported data format: ") + std::to_string(dataFormat_));
        return false;
      }
      if (i444_) {
        if (dataFormat_ != H264 && dataFormat_ != H265) {
          LOG_ERROR(std::string("NVENC VRAM 4:4:4 only supports H264/H265"));
          return false;
        }
        encoder_ = std::make_unique<Encoder>(
            EncoderDriver::NVENC, name, AV_HWDEVICE_TYPE_D3D11VA,
            AV_HWDEVICE_TYPE_CUDA, AV_PIX_FMT_CUDA, AV_PIX_FMT_YUV444P);
        return true;
      }
      encoder_ = std::make_unique<Encoder>(
          EncoderDriver::NVENC, name, AV_HWDEVICE_TYPE_D3D11VA,
          AV_HWDEVICE_TYPE_NONE, AV_PIX_FMT_D3D11,
          (hdr10_ || sdr10_) ? AV_PIX_FMT_P010LE : AV_PIX_FMT_NV12);
      return true;
    } else if (i444_) {
      LOG_INFO(std::string("VRAM 4:4:4 zero-copy requires NVIDIA CUDA interop"));
      return false;
    } else if (ADAPTER_VENDOR_AMD == vendor) {
      const char *name = nullptr;
      if (dataFormat_ == H264) {
        name = "h264_amf";
      } else if (dataFormat_ == H265) {
        name = "hevc_amf";
      } else if (dataFormat_ == AV1) {
        name = "av1_amf";
      } else {
        LOG_ERROR(std::string("Unsupported data format: ") + std::to_string(dataFormat_));
        return false;
      }
      encoder_ = std::make_unique<Encoder>(
          EncoderDriver::AMF, name, AV_HWDEVICE_TYPE_D3D11VA,
          AV_HWDEVICE_TYPE_NONE, AV_PIX_FMT_D3D11,
          (hdr10_ || sdr10_) ? AV_PIX_FMT_P010LE : AV_PIX_FMT_NV12);
      return true;
    } else if (ADAPTER_VENDOR_INTEL == vendor) {
      const char *name = nullptr;
      if (dataFormat_ == H264) {
        name = "h264_qsv";
      } else if (dataFormat_ == H265) {
        name = "hevc_qsv";
      } else if (dataFormat_ == AV1) {
        name = "av1_qsv";
      } else {
        LOG_ERROR(std::string("Unsupported data format: ") + std::to_string(dataFormat_));
        return false;
      }
      encoder_ = std::make_unique<Encoder>(
          EncoderDriver::QSV, name, AV_HWDEVICE_TYPE_D3D11VA,
          AV_HWDEVICE_TYPE_QSV, AV_PIX_FMT_QSV,
          (hdr10_ || sdr10_) ? AV_PIX_FMT_P010LE : AV_PIX_FMT_NV12);
      return true;
    } else {
      LOG_ERROR(std::string("Unsupported vendor: ") + std::to_string(vendor));
      return false;
    }
    return false;
  }
  int do_encode(EncodeCallback callback, const void *obj, int64_t ms) {
    int ret;
    bool encoded = false;
    frame_->pts = ms;
    if ((ret = avcodec_send_frame(c_, frame_)) < 0) {
      LOG_ERROR(std::string("avcodec_send_frame failed, ret = ") + av_err2str(ret));
      return ret;
    }

    auto start = util::now();
    while (ret >= 0 && util::elapsed_ms(start) < ENCODE_TIMEOUT_MS) {
      if ((ret = avcodec_receive_packet(c_, pkt_)) < 0) {
        if (ret != AVERROR(EAGAIN)) {
          LOG_ERROR(std::string("avcodec_receive_packet failed, ret = ") + av_err2str(ret));
        }
        goto _exit;
      }
      if (!pkt_->data || !pkt_->size) {
        LOG_ERROR(std::string("avcodec_receive_packet failed, pkt size is 0"));
        goto _exit;
      }
      if (vui_bsf_ && bsf_pkt_) {
        int bsf_ret = av_bsf_send_packet(vui_bsf_, pkt_);
        if (bsf_ret < 0) {
          LOG_ERROR(std::string("vui_bsf av_bsf_send_packet failed, ret = ") +
                    av_err2str(bsf_ret));
          goto _exit;
        }
        while ((bsf_ret = av_bsf_receive_packet(vui_bsf_, bsf_pkt_)) >= 0) {
          if (bsf_pkt_->data && bsf_pkt_->size > 0) {
            encoded = true;
            if (callback)
              callback(bsf_pkt_->data, bsf_pkt_->size,
                       bsf_pkt_->flags & AV_PKT_FLAG_KEY, obj, bsf_pkt_->pts);
          }
          av_packet_unref(bsf_pkt_);
        }
        if (bsf_ret != AVERROR(EAGAIN) && bsf_ret != AVERROR_EOF) {
          LOG_ERROR(std::string("vui_bsf av_bsf_receive_packet failed, ret = ") +
                    av_err2str(bsf_ret));
          goto _exit;
        }
      } else {
        encoded = true;
        if (callback)
          callback(pkt_->data, pkt_->size, pkt_->flags & AV_PKT_FLAG_KEY, obj,
                   pkt_->pts);
      }
    }
  _exit:
    if (bsf_pkt_)
      av_packet_unref(bsf_pkt_);
    av_packet_unref(pkt_);
    return encoded ? 0 : -1;
  }

  bool init_amf_sdr10_vui_bsf() {
    const char *bsf_name =
        (dataFormat_ == H265) ? "hevc_metadata"
                              : ((dataFormat_ == AV1) ? "av1_metadata" : nullptr);
    if (!bsf_name) {
      return true;
    }
    const AVBitStreamFilter *bsf = av_bsf_get_by_name(bsf_name);
    if (!bsf) {
      LOG_WARN(std::string("AMF 10-bit SDR VUI fix requires ") + bsf_name +
               " BSF (unavailable in this FFmpeg build); rejecting sdr10 to fall back to 8-bit");
      return false;
    }
    int ret = av_bsf_alloc(bsf, &vui_bsf_);
    if (ret < 0 || !vui_bsf_) {
      LOG_ERROR(std::string("av_bsf_alloc failed for ") + bsf_name);
      return false;
    }
    ret = avcodec_parameters_from_context(vui_bsf_->par_in, c_);
    if (ret < 0) {
      LOG_ERROR(std::string("avcodec_parameters_from_context failed, ret = ") +
                av_err2str(ret));
      return false;
    }
    // hevc_amf can populate c_->extradata with partial Annex-B headers missing
    // VPS id 0, causing hevc_metadata's av_bsf_init() to fail. Keyframe packets
    // carry complete in-band VPS/SPS/PPS, so clear par_in->extradata before init.
    if (vui_bsf_->par_in->extradata) {
      av_freep(&vui_bsf_->par_in->extradata);
      vui_bsf_->par_in->extradata_size = 0;
    }
    vui_bsf_->time_base_in = c_->time_base;
    if (dataFormat_ == H265) {
      av_opt_set_int(vui_bsf_->priv_data, "colour_primaries", AVCOL_PRI_BT709, 0);
      av_opt_set_int(vui_bsf_->priv_data, "transfer_characteristics", AVCOL_TRC_IEC61966_2_1, 0);
      av_opt_set_int(vui_bsf_->priv_data, "matrix_coefficients", AVCOL_SPC_BT709, 0);
      av_opt_set_int(vui_bsf_->priv_data, "video_full_range_flag", 0, 0);
    } else if (dataFormat_ == AV1) {
      av_opt_set_int(vui_bsf_->priv_data, "color_primaries", AVCOL_PRI_BT709, 0);
      av_opt_set_int(vui_bsf_->priv_data, "transfer_characteristics", AVCOL_TRC_IEC61966_2_1, 0);
      av_opt_set_int(vui_bsf_->priv_data, "matrix_coefficients", AVCOL_SPC_BT709, 0);
      av_opt_set(vui_bsf_->priv_data, "color_range", "tv", 0);
    }
    ret = av_bsf_init(vui_bsf_);
    if (ret < 0) {
      LOG_ERROR(std::string("av_bsf_init failed for ") + bsf_name + ", ret = " +
                av_err2str(ret));
      return false;
    }
    bsf_pkt_ = av_packet_alloc();
    if (!bsf_pkt_) {
      LOG_ERROR("Could not allocate bsf packet");
      return false;
    }
    LOG_INFO(std::string("AMF 10-bit SDR VUI correction active via ") + bsf_name +
             " (BT.709/sRGB/tv)");
    return true;
  }

#ifdef _WIN32
  // If `srcTex` already lives on `d3d11Device_` (same-GPU zero-copy), return it
  // directly with zero overhead. If it lives on another GPU (e.g. hybrid-GPU
  // iGPU capture -> dGPU encode), copy the raw native DXGI texture bit-for-bit
  // (preserving exact BGRA8 / FP16 scRGB format and full bit depth, with zero
  // intermediate color-space conversion) onto `d3d11Device_`.
  static size_t bytes_per_pixel_for_dxgi_format(DXGI_FORMAT fmt) {
    switch (fmt) {
    case DXGI_FORMAT_R16G16B16A16_FLOAT:
    case DXGI_FORMAT_R16G16B16A16_UNORM:
      return 8;
    case DXGI_FORMAT_B8G8R8A8_UNORM:
    case DXGI_FORMAT_B8G8R8A8_UNORM_SRGB:
    case DXGI_FORMAT_R8G8B8A8_UNORM:
    case DXGI_FORMAT_R8G8B8A8_UNORM_SRGB:
    case DXGI_FORMAT_R10G10B10A2_UNORM:
      return 4;
    default:
      return 0;
    }
  }

  ID3D11Texture2D *stage_cross_gpu_texture(ID3D11Texture2D *srcTex) {
    if (!srcTex || !d3d11Device_ || !d3d11DeviceContext_) {
      return nullptr;
    }
    ComPtr<ID3D11Device> srcDev;
    srcTex->GetDevice(&srcDev);
    if (!srcDev || srcDev.Get() == d3d11Device_) {
      return srcTex;
    }

    D3D11_TEXTURE2D_DESC srcDesc{};
    srcTex->GetDesc(&srcDesc);
    if (cross_src_device_.Get() != srcDev.Get() ||
        cross_width_ != srcDesc.Width ||
        cross_height_ != srcDesc.Height ||
        cross_format_ != srcDesc.Format ||
        !cross_src_ctx_ || !cross_src_staging_ || !cross_dst_texture_) {
      cross_src_staging_.Reset();
      for (auto &slot : cross_dst_staging_) {
        slot.Reset();
      }
      cross_dst_texture_.Reset();
      cross_src_ctx_.Reset();
      cross_src_device_ = srcDev;
      cross_upload_slot_ = 0;
      cross_width_ = srcDesc.Width;
      cross_height_ = srcDesc.Height;
      cross_format_ = srcDesc.Format;

      srcDev->GetImmediateContext(&cross_src_ctx_);
      if (!cross_src_ctx_) {
        LOG_ERROR(std::string("stage_cross_gpu_texture: failed to get source immediate context"));
        return nullptr;
      }

      D3D11_TEXTURE2D_DESC stagingDesc{};
      stagingDesc.Width = srcDesc.Width;
      stagingDesc.Height = srcDesc.Height;
      stagingDesc.MipLevels = 1;
      stagingDesc.ArraySize = 1;
      stagingDesc.Format = srcDesc.Format;
      stagingDesc.SampleDesc.Count = 1;
      stagingDesc.SampleDesc.Quality = 0;
      stagingDesc.Usage = D3D11_USAGE_STAGING;
      stagingDesc.BindFlags = 0;
      stagingDesc.CPUAccessFlags = D3D11_CPU_ACCESS_READ;
      stagingDesc.MiscFlags = 0;
      HRESULT hr = srcDev->CreateTexture2D(&stagingDesc, nullptr, &cross_src_staging_);
      if (FAILED(hr)) {
        LOG_ERROR(std::string("stage_cross_gpu_texture: CreateTexture2D(src staging) failed, fmt=") +
                  std::to_string(srcDesc.Format));
        return nullptr;
      }

      D3D11_TEXTURE2D_DESC uploadDesc = stagingDesc;
      uploadDesc.CPUAccessFlags = D3D11_CPU_ACCESS_WRITE;
      bool uploadRingReady = true;
      for (size_t i = 0; i < kCrossUploadRingSize; ++i) {
        hr = d3d11Device_->CreateTexture2D(&uploadDesc, nullptr, &cross_dst_staging_[i]);
        if (FAILED(hr)) {
          uploadRingReady = false;
          break;
        }
      }
      if (!uploadRingReady) {
        for (auto &slot : cross_dst_staging_) {
          slot.Reset();
        }
      }

      D3D11_TEXTURE2D_DESC dstDesc{};
      dstDesc.Width = srcDesc.Width;
      dstDesc.Height = srcDesc.Height;
      dstDesc.MipLevels = 1;
      dstDesc.ArraySize = 1;
      dstDesc.Format = srcDesc.Format;
      dstDesc.SampleDesc.Count = 1;
      dstDesc.SampleDesc.Quality = 0;
      dstDesc.Usage = D3D11_USAGE_DEFAULT;
      dstDesc.BindFlags = D3D11_BIND_SHADER_RESOURCE;
      dstDesc.CPUAccessFlags = 0;
      dstDesc.MiscFlags = 0;
      hr = d3d11Device_->CreateTexture2D(&dstDesc, nullptr, &cross_dst_texture_);
      if (FAILED(hr)) {
        LOG_ERROR(std::string("stage_cross_gpu_texture: CreateTexture2D(dst) failed, fmt=") +
                  std::to_string(srcDesc.Format));
        cross_src_staging_.Reset();
        for (auto &slot : cross_dst_staging_) {
          slot.Reset();
        }
        return nullptr;
      }
      LOG_INFO(std::string("Cross-GPU native texture bridge initialized: ") +
               std::to_string(srcDesc.Width) + "x" + std::to_string(srcDesc.Height) +
               ", dxgi_fmt=" + std::to_string(srcDesc.Format) +
               ", upload_ring=" + (uploadRingReady ? "dma_double_buffer" : "update_subresource"));
    }

    cross_src_ctx_->CopySubresourceRegion(cross_src_staging_.Get(), 0, 0, 0, 0, srcTex, 0, nullptr);
    D3D11_MAPPED_SUBRESOURCE srcMapped{};
    HRESULT hr = cross_src_ctx_->Map(cross_src_staging_.Get(), 0, D3D11_MAP_READ, 0, &srcMapped);
    if (FAILED(hr)) {
      LOG_ERROR(std::string("stage_cross_gpu_texture: src Map failed"));
      return nullptr;
    }

    ID3D11Texture2D *dstStaging = cross_dst_staging_[cross_upload_slot_].Get();
    D3D11_MAPPED_SUBRESOURCE dstMapped{};
    if (dstStaging &&
        SUCCEEDED(d3d11DeviceContext_->Map(dstStaging, 0, D3D11_MAP_WRITE, 0, &dstMapped))) {
      cross_upload_slot_ = (cross_upload_slot_ + 1) % kCrossUploadRingSize;
      if (srcMapped.RowPitch == dstMapped.RowPitch) {
        memcpy(dstMapped.pData, srcMapped.pData,
               static_cast<size_t>(srcMapped.RowPitch) * cross_height_);
      } else {
        const size_t minPitch = (std::min)(
            static_cast<size_t>(srcMapped.RowPitch),
            static_cast<size_t>(dstMapped.RowPitch));
        const size_t bpp = bytes_per_pixel_for_dxgi_format(cross_format_);
        const size_t rowBytes =
            bpp > 0 ? (std::min)(static_cast<size_t>(cross_width_) * bpp, minPitch) : minPitch;
        const uint8_t *srcRow = static_cast<const uint8_t *>(srcMapped.pData);
        uint8_t *dstRow = static_cast<uint8_t *>(dstMapped.pData);
        for (UINT y = 0; y < cross_height_; ++y) {
          memcpy(dstRow, srcRow, rowBytes);
          srcRow += srcMapped.RowPitch;
          dstRow += dstMapped.RowPitch;
        }
      }
      d3d11DeviceContext_->Unmap(dstStaging, 0);
      cross_src_ctx_->Unmap(cross_src_staging_.Get(), 0);
      d3d11DeviceContext_->CopyResource(cross_dst_texture_.Get(), dstStaging);
    } else {
      d3d11DeviceContext_->UpdateSubresource(
          cross_dst_texture_.Get(), 0, nullptr, srcMapped.pData, srcMapped.RowPitch, 0);
      cross_src_ctx_->Unmap(cross_src_staging_.Get(), 0);
    }
    return cross_dst_texture_.Get();
  }
#endif

  bool convert(void *texture) {
#ifdef _WIN32
    ID3D11Texture2D *inputTex = stage_cross_gpu_texture((ID3D11Texture2D *)texture);
    if (!inputTex) {
      return false;
    }
#else
    ID3D11Texture2D *inputTex = (ID3D11Texture2D *)texture;
#endif
    if (frame_->format == AV_PIX_FMT_D3D11 ||
        frame_->format == AV_PIX_FMT_QSV) {
      ID3D11Texture2D *texture2D = (ID3D11Texture2D *)encode_texture_;
      D3D11_TEXTURE2D_DESC desc;
      texture2D->GetDesc(&desc);
      if (desc.Format != DXGI_FORMAT_NV12 && desc.Format != DXGI_FORMAT_P010) {
        LOG_ERROR(std::string("convert: texture format mismatch, ") +
                  std::to_string(desc.Format));
        return false;
      }
      D3D11_TEXTURE2D_DESC srcDesc;
      inputTex->GetDesc(&srcDesc);
      DXGI_COLOR_SPACE_TYPE colorSpace_in =
          (srcDesc.Format == DXGI_FORMAT_R16G16B16A16_FLOAT)
              ? DXGI_COLOR_SPACE_RGB_FULL_G10_NONE_P709
              : DXGI_COLOR_SPACE_RGB_FULL_G22_NONE_P709;
      DXGI_COLOR_SPACE_TYPE colorSpace_out;
      if (desc.Format == DXGI_FORMAT_P010) {
        colorSpace_out = hdr10_
                             ? DXGI_COLOR_SPACE_YCBCR_STUDIO_G2084_LEFT_P2020
                             : DXGI_COLOR_SPACE_YCBCR_STUDIO_G22_LEFT_P709;
      } else if (bt709_) {
        if (full_range_) {
          colorSpace_out = DXGI_COLOR_SPACE_YCBCR_FULL_G22_LEFT_P709;
        } else {
          colorSpace_out = DXGI_COLOR_SPACE_YCBCR_STUDIO_G22_LEFT_P709;
        }
      } else {
        if (full_range_) {
          colorSpace_out = DXGI_COLOR_SPACE_YCBCR_FULL_G22_LEFT_P601;
        } else {
          colorSpace_out = DXGI_COLOR_SPACE_YCBCR_STUDIO_G22_LEFT_P601;
        }
      }
      if (!native_->BgraToNv12(inputTex, texture2D, width_,
                               height_, colorSpace_in, colorSpace_out)) {
        LOG_ERROR(std::string("convert: BgraToNv12 failed"));
        return false;
      }
      return true;
    } else if (frame_->format == AV_PIX_FMT_CUDA) {
#ifdef _WIN32
      if (!cuda_interop_.BgraTextureToCudaYuv444(
              d3d11DeviceContext_, inputTex, frame_->data[0],
              frame_->linesize[0], frame_->data[1], frame_->linesize[1],
              frame_->data[2], frame_->linesize[2])) {
        LOG_ERROR(std::string("convert: CUDA-D3D11 BGRA->YUV444P failed"));
        return false;
      }
      return true;
#else
      return false;
#endif
    } else {
      LOG_ERROR(std::string("convert: unsupported format, ") +
                std::to_string(frame_->format));
      return false;
    }
  }

  bool set_hwframe_ctx() {
    AVBufferRef *hw_frames_ref;
    AVHWFramesContext *frames_ctx = NULL;
    int err = 0;
    bool ret = true;

    if (!(hw_frames_ref = av_hwframe_ctx_alloc(hw_device_ctx_))) {
      LOG_ERROR(std::string("av_hwframe_ctx_alloc failed."));
      return false;
    }
    frames_ctx = (AVHWFramesContext *)(hw_frames_ref->data);
    frames_ctx->format = encoder_->hw_pixfmt_;
    frames_ctx->sw_format = encoder_->sw_pixfmt_;
    frames_ctx->width = width_;
    frames_ctx->height = height_;
    frames_ctx->initial_pool_size = 0;
    if (encoder_->derived_device_type_ == AV_HWDEVICE_TYPE_NONE &&
        encoder_->device_type_ == AV_HWDEVICE_TYPE_D3D11VA) {
      frames_ctx->initial_pool_size = 1;
      AVD3D11VAFramesContext *frames_hwctx =
          (AVD3D11VAFramesContext *)frames_ctx->hwctx;
      frames_hwctx->BindFlags = D3D11_BIND_RENDER_TARGET;
      frames_hwctx->MiscFlags = 0;
    } else if (encoder_->derived_device_type_ == AV_HWDEVICE_TYPE_CUDA) {
      frames_ctx->initial_pool_size = 2;
    }
    if ((err = av_hwframe_ctx_init(hw_frames_ref)) < 0) {
      LOG_ERROR(std::string("av_hwframe_ctx_init failed."));
      av_buffer_unref(&hw_frames_ref);
      return false;
    }
    c_->hw_frames_ctx = av_buffer_ref(hw_frames_ref);
    if (!c_->hw_frames_ctx) {
      LOG_ERROR(std::string("av_buffer_ref failed"));
      ret = false;
    }
    av_buffer_unref(&hw_frames_ref);

    return ret;
  }
};

void lockContext(void *lock_ctx) { (void)lock_ctx; }

void unlockContext(void *lock_ctx) { (void)lock_ctx; }

} // namespace

extern "C" {
int ffmpeg_vram_destroy_encoder(FFmpegVRamEncoder *encoder) noexcept;

FFmpegVRamEncoder *ffmpeg_vram_new_encoder(void *handle, int64_t luid,
                                           DataFormat dataFormat, int32_t width,
                                           int32_t height, int32_t kbs,
                                           int32_t framerate, int32_t gop,
                                           int32_t i444) noexcept {
  try {
    const bool use_i444 = (i444 & 1) != 0;
    const bool use_hdr10 = (i444 & 2) != 0;
    const bool use_sdr10 = (i444 & 4) != 0;
    std::unique_ptr<FFmpegVRamEncoder, decltype(&ffmpeg_vram_destroy_encoder)> encoder(
        new FFmpegVRamEncoder(handle, luid, dataFormat, width,
                              height, kbs, framerate, gop, use_i444, use_hdr10, use_sdr10),
        ffmpeg_vram_destroy_encoder);
    if (encoder) {
      if (encoder->init()) {
        return encoder.release();
      }
    }
  } catch (const std::exception &e) {
    LOG_ERROR(std::string("new FFmpegVRamEncoder failed, ") + std::string(e.what()));
  } catch (...) {
    LOG_ERROR("ffmpeg_vram_new_encoder: unknown exception");
  }
  return NULL;
}

int ffmpeg_vram_encode(FFmpegVRamEncoder *encoder, void *texture,
                       EncodeCallback callback, void *obj, int64_t ms) noexcept {
  try {
    return encoder->encode(texture, callback, obj, ms);
  } catch (const std::exception &e) {
    LOG_ERROR(std::string("ffmpeg_vram_encode failed, ") + std::string(e.what()));
  } catch (...) {
    LOG_ERROR("ffmpeg_vram_encode: unknown exception");
  }
  return -1;
}

int ffmpeg_vram_encode_repeat(FFmpegVRamEncoder *encoder,
                              EncodeCallback callback, void *obj, int64_t ms) noexcept {
  try {
    return encoder->encode_repeat(callback, obj, ms);
  } catch (const std::exception &e) {
    LOG_ERROR(std::string("ffmpeg_vram_encode_repeat failed, ") + std::string(e.what()));
  } catch (...) {
    LOG_ERROR("ffmpeg_vram_encode_repeat: unknown exception");
  }
  return -1;
}

int ffmpeg_vram_destroy_encoder(FFmpegVRamEncoder *encoder) noexcept {
  std::unique_ptr<FFmpegVRamEncoder> owner(encoder);
  try {
    if (!encoder)
      return 0;
    return encoder->destroy();
  } catch (const std::exception &e) {
    LOG_ERROR(std::string("free encoder failed, ") + std::string(e.what()));
  } catch (...) {
    LOG_ERROR("ffmpeg_vram_destroy_encoder: unknown exception");
  }
  return -1;
}

int ffmpeg_vram_set_bitrate(FFmpegVRamEncoder *encoder, int kbs) noexcept {
  try {
    return encoder->set_bitrate(kbs);
  } catch (const std::exception &e) {
    LOG_ERROR(std::string("ffmpeg_ram_set_bitrate failed, ") + std::string(e.what()));
  } catch (...) {
    LOG_ERROR("ffmpeg_vram_set_bitrate: unknown exception");
  }
  return -1;
}

int ffmpeg_vram_set_framerate(FFmpegVRamEncoder *encoder, int32_t framerate) noexcept {
  try {
    return encoder->set_framerate(framerate);
  } catch (const std::exception &e) {
    LOG_ERROR(std::string("ffmpeg_vram_set_framerate failed, ") + std::string(e.what()));
  } catch (...) {
    LOG_ERROR("ffmpeg_vram_set_framerate: unknown exception");
  }
  return -1;
}

int ffmpeg_vram_test_encode(int64_t *outLuids, int32_t *outVendors, int32_t maxDescNum,
                            int32_t *outDescNum, DataFormat dataFormat,
                            int32_t width, int32_t height, int32_t kbs,
                            int32_t framerate, int32_t gop,
                            const int64_t *excludedLuids, const int32_t *excludeFormats, int32_t excludeCount) noexcept {
  try {
    using EncoderPtr = std::unique_ptr<FFmpegVRamEncoder,
                                      decltype(&ffmpeg_vram_destroy_encoder)>;
    int count = 0;
    struct VendorMapping {
       AdapterVendor adapter_vendor;
       int driver_vendor;
    };
    VendorMapping vendors[] = {
      {ADAPTER_VENDOR_INTEL, VENDOR_INTEL},
      {ADAPTER_VENDOR_NVIDIA, VENDOR_NV},
      {ADAPTER_VENDOR_AMD, VENDOR_AMD}
    };
    
    for (auto vendorMap : vendors) {
      Adapters adapters;
      if (!adapters.Init(vendorMap.adapter_vendor))
        continue;
      for (auto &adapter : adapters.adapters_) {
        int64_t currentLuid = LUID(adapter.get()->desc1_);
        if (util::skip_test(excludedLuids, excludeFormats, excludeCount, currentLuid, dataFormat)) {
          continue;
        }
        
        EncoderPtr e(
            ffmpeg_vram_new_encoder(
                (void *)adapter.get()->device_.Get(), currentLuid,
                dataFormat, width, height, kbs, framerate, gop, 0),
            ffmpeg_vram_destroy_encoder);
        if (!e)
          continue;
        if (e->native_->EnsureTexture(e->width_, e->height_)) {
          e->native_->next();
          int32_t key_obj = 0;
          auto start = util::now();
          bool succ = ffmpeg_vram_encode(e.get(), e->native_->GetCurrentTexture(), util_encode::vram_encode_test_callback,
                                 &key_obj, 0) == 0 && key_obj == 1;
          int64_t elapsed = util::elapsed_ms(start);
          if (succ && elapsed < TEST_TIMEOUT_MS) {
            outLuids[count] = currentLuid;
            outVendors[count] = (int32_t)vendorMap.driver_vendor;  // Map adapter vendor to driver vendor
            count += 1;
          }
        }
        if (count >= maxDescNum)
          break;
      }
      if (count >= maxDescNum)
        break;
    }
    *outDescNum = count;
    return 0;
  } catch (const std::exception &e) {
    LOG_ERROR(std::string("test failed: ") + e.what());
  } catch (...) {
    LOG_ERROR("ffmpeg_vram_test_encode: unknown exception");
  }
  return -1;
}

} // extern "C"
