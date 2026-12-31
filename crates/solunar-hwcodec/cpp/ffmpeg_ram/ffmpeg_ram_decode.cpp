// SPDX-License-Identifier: AGPL-3.0-only
// Originally based on RustDesk hwcodec; modified and extended by SolunarDesk Contributors (2026).

// https://github.com/FFmpeg/FFmpeg/blob/master/doc/examples/hw_decode.c
// https://github.com/FFmpeg/FFmpeg/blob/master/doc/examples/decode_video.c

extern "C" {
#include <libavcodec/avcodec.h>
#include <libavutil/log.h>
#include <libavutil/opt.h>
#include <libavutil/pixdesc.h>
}

#include <memory>
#include <stdbool.h>

#define LOG_MODULE "FFMPEG_RAM_DEC"
#include <log.h>
#include <util.h>

#ifdef _WIN32
#include <libavutil/hwcontext_d3d11va.h>
#endif

#ifdef __APPLE__
#include <CoreGraphics/CoreGraphics.h>
#include <CoreVideo/CoreVideo.h>
#include <VideoToolbox/VideoToolbox.h>
#endif

#include <cstdio>
#include "common.h"
#include "system.h"

// #define CFG_PKG_TRACE

namespace {
typedef void (*RamDecodeCallback)(const void *obj, int width, int height,
                                  enum AVPixelFormat pixfmt,
                                  int linesize[AV_NUM_DATA_POINTERS],
                                  uint8_t *data[AV_NUM_DATA_POINTERS], int key);

class FFmpegRamDecoder {
public:
  AVCodecContext *c_ = NULL;
  AVBufferRef *hw_device_ctx_ = NULL;
  AVFrame *sw_frame_ = NULL;
  AVFrame *conv_frame_ = NULL;
  AVFrame *frame_ = NULL;
  AVPacket *pkt_ = NULL;
  bool hwaccel_ = true;

  std::string name_;
  AVHWDeviceType device_type_ = AV_HWDEVICE_TYPE_NONE;
  int thread_count_ = 1;
  RamDecodeCallback callback_ = NULL;
  DataFormat data_format_;
#ifdef __APPLE__
  VTPixelTransferSessionRef vt_transfer_session_ = NULL;
  CVPixelBufferPoolRef vt_bgra_pool_ = NULL;
  int vt_pool_width_ = 0;
  int vt_pool_height_ = 0;
  uint32_t last_logged_cv_fmt_ = 0;
#endif

#ifdef CFG_PKG_TRACE
  int in_ = 0;
  int out_ = 0;
#endif

  FFmpegRamDecoder(const char *name, int device_type, int thread_count,
                   RamDecodeCallback callback) {
    this->name_ = name;
    this->device_type_ = (AVHWDeviceType)device_type;
    this->thread_count_ = thread_count;
    this->callback_ = callback;
  }

  ~FFmpegRamDecoder() {}

  void free_decoder() {
#ifdef __APPLE__
    if (vt_transfer_session_) {
      VTPixelTransferSessionInvalidate(vt_transfer_session_);
      CFRelease(vt_transfer_session_);
      vt_transfer_session_ = NULL;
    }
    if (vt_bgra_pool_) {
      CVPixelBufferPoolRelease(vt_bgra_pool_);
      vt_bgra_pool_ = NULL;
    }
    vt_pool_width_ = 0;
    vt_pool_height_ = 0;
    last_logged_cv_fmt_ = 0;
#endif
    if (frame_)
      av_frame_free(&frame_);
    if (pkt_)
      av_packet_free(&pkt_);
    if (sw_frame_)
      av_frame_free(&sw_frame_);
    if (conv_frame_)
      av_frame_free(&conv_frame_);
    if (c_)
      avcodec_free_context(&c_);
    if (hw_device_ctx_)
      av_buffer_unref(&hw_device_ctx_);

    frame_ = NULL;
    pkt_ = NULL;
    sw_frame_ = NULL;
    conv_frame_ = NULL;
    c_ = NULL;
    hw_device_ctx_ = NULL;
  }
  int reset() {
    if (name_.find("h264") != std::string::npos) {
      data_format_ = DataFormat::H264;
    } else if (name_.find("hevc") != std::string::npos) {
      data_format_ = DataFormat::H265;
    } else if (name_.find("av1") != std::string::npos) {
      data_format_ = DataFormat::AV1;
    } else {
      LOG_ERROR(std::string("unsupported data format:") + name_);
      return -1;
    }
    free_decoder();
    const AVCodec *codec = NULL;
    hwaccel_ = device_type_ != AV_HWDEVICE_TYPE_NONE;
    int ret;
    if (!(codec = avcodec_find_decoder_by_name(name_.c_str()))) {
      LOG_ERROR(std::string("avcodec_find_decoder_by_name ") + name_ + " failed");
      return -1;
    }
    if (!(c_ = avcodec_alloc_context3(codec))) {
      LOG_ERROR(std::string("Could not allocate video codec context"));
      return -1;
    }

    c_->flags |= AV_CODEC_FLAG_LOW_DELAY;
    c_->thread_count =
        device_type_ != AV_HWDEVICE_TYPE_NONE ? 1 : thread_count_;
    c_->thread_type = FF_THREAD_SLICE;

    if (name_.find("qsv") != std::string::npos) {
      if ((ret = av_opt_set(c_->priv_data, "async_depth", "1", 0)) < 0) {
        LOG_ERROR(std::string("qsv set opt async_depth 1 failed"));
        return -1;
      }
      // https://github.com/FFmpeg/FFmpeg/blob/c6364b711bad1fe2fbd90e5b2798f87080ddf5ea/libavcodec/qsvdec.c#L932
      // for disable warning
      c_->pkt_timebase = av_make_q(1, 30);
    }

    if (hwaccel_) {
      ret =
          av_hwdevice_ctx_create(&hw_device_ctx_, device_type_, NULL, NULL, 0);
#ifdef _WIN32
      if (ret < 0 && device_type_ == AV_HWDEVICE_TYPE_D3D11VA) {
        LOG_WARN(std::string("av_hwdevice_ctx_create(default) failed, trying explicit DXGI adapter enumeration: ") + av_err2str(ret));
        if (create_d3d11va_ctx_explicit()) {
          ret = 0;
        }
      }
#endif
      if (ret < 0) {
        LOG_ERROR(std::string("av_hwdevice_ctx_create failed, ret = ") + av_err2str(ret));
        return -1;
      }
      c_->hw_device_ctx = av_buffer_ref(hw_device_ctx_);
      if (!check_support()) {
        LOG_ERROR(std::string("check_support failed"));
        return -1;
      }
      if (!(sw_frame_ = av_frame_alloc())) {
        LOG_ERROR(std::string("av_frame_alloc failed"));
        return -1;
      }
    }

    if (!(pkt_ = av_packet_alloc())) {
      LOG_ERROR(std::string("av_packet_alloc failed"));
      return -1;
    }

    if (!(frame_ = av_frame_alloc())) {
      LOG_ERROR(std::string("av_frame_alloc failed"));
      return -1;
    }

    if ((ret = avcodec_open2(c_, codec, NULL)) != 0) {
      LOG_ERROR(std::string("avcodec_open2 failed, ret = ") + av_err2str(ret));
      return -1;
    }
#ifdef CFG_PKG_TRACE
    in_ = 0;
    out_ = 0;
#endif

    return 0;
  }

  int decode(const uint8_t *data, int length, const void *obj) {
    int ret = -1;
#ifdef CFG_PKG_TRACE
    in_++;
    LOG_DEBUG(std::string("delay DI: in:") + in_ + " out:" + out_);
#endif

    if (!data || !length) {
      LOG_ERROR(std::string("illegal decode parameter"));
      return -1;
    }
    pkt_->data = (uint8_t *)data;
    pkt_->size = length;
    ret = do_decode(obj);
    return ret;
  }

private:
#ifdef __APPLE__
  CVPixelBufferRef convert_cv_to_bgra(CVPixelBufferRef src, int width,
                                      int height) {
    if (!src || width <= 0 || height <= 0) {
      return NULL;
    }
    if (!vt_transfer_session_) {
      OSStatus st = VTPixelTransferSessionCreate(kCFAllocatorDefault,
                                                 &vt_transfer_session_);
      if (st != noErr || !vt_transfer_session_) {
        LOG_ERROR(std::string("VTPixelTransferSessionCreate failed: ") +
                  std::to_string((int)st));
        vt_transfer_session_ = NULL;
        return NULL;
      }
    }
    if (!vt_bgra_pool_ || vt_pool_width_ != width ||
        vt_pool_height_ != height) {
      if (vt_bgra_pool_) {
        CVPixelBufferPoolRelease(vt_bgra_pool_);
        vt_bgra_pool_ = NULL;
      }
      int w = width;
      int h = height;
      OSType fmt = kCVPixelFormatType_32BGRA;
      CFNumberRef cf_w =
          CFNumberCreate(kCFAllocatorDefault, kCFNumberIntType, &w);
      CFNumberRef cf_h =
          CFNumberCreate(kCFAllocatorDefault, kCFNumberIntType, &h);
      CFNumberRef cf_fmt =
          CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt32Type, &fmt);
      CFDictionaryRef io_props = CFDictionaryCreate(
          kCFAllocatorDefault, NULL, NULL, 0,
          &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
      const void *keys[] = {
          kCVPixelBufferPixelFormatTypeKey,
          kCVPixelBufferWidthKey,
          kCVPixelBufferHeightKey,
          kCVPixelBufferMetalCompatibilityKey,
          kCVPixelBufferIOSurfacePropertiesKey,
      };
      const void *vals[] = {
          cf_fmt,
          cf_w,
          cf_h,
          kCFBooleanTrue,
          io_props,
      };
      CFDictionaryRef pb_attrs = CFDictionaryCreate(
          kCFAllocatorDefault, keys, vals, 5,
          &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
      CVReturn pool_ret = CVPixelBufferPoolCreate(
          kCFAllocatorDefault, NULL, pb_attrs, &vt_bgra_pool_);
      CFRelease(pb_attrs);
      CFRelease(io_props);
      CFRelease(cf_fmt);
      CFRelease(cf_h);
      CFRelease(cf_w);
      if (pool_ret != kCVReturnSuccess || !vt_bgra_pool_) {
        LOG_ERROR(std::string("CVPixelBufferPoolCreate(32BGRA) failed: ") +
                  std::to_string((int)pool_ret));
        vt_bgra_pool_ = NULL;
        return NULL;
      }
      vt_pool_width_ = width;
      vt_pool_height_ = height;
    }

    CVPixelBufferRef dst = NULL;
    CVReturn alloc_ret = CVPixelBufferPoolCreatePixelBuffer(
        kCFAllocatorDefault, vt_bgra_pool_, &dst);
    if (alloc_ret != kCVReturnSuccess || !dst) {
      LOG_ERROR(std::string("CVPixelBufferPoolCreatePixelBuffer failed: ") +
                std::to_string((int)alloc_ret));
      return NULL;
    }

    // Preserve Display P3 if signaled on the decoded stream; otherwise tag
    // canonical sRGB so VTPixelTransferSession & CoreAnimation ColorSync match.
    CFTypeRef src_primaries =
        CVBufferGetAttachment(src, kCVImageBufferColorPrimariesKey, NULL);
    bool is_p3 = (src_primaries != NULL &&
                  CFEqual(src_primaries, kCVImageBufferColorPrimaries_P3_D65));
    CVBufferSetAttachment(
        dst, kCVImageBufferColorPrimariesKey,
        is_p3 ? kCVImageBufferColorPrimaries_P3_D65
              : kCVImageBufferColorPrimaries_ITU_R_709_2,
        kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(dst, kCVImageBufferTransferFunctionKey,
                          kCVImageBufferTransferFunction_sRGB,
                          kCVAttachmentMode_ShouldPropagate);
    CGColorSpaceRef dst_cs = CGColorSpaceCreateWithName(
        is_p3 ? kCGColorSpaceDisplayP3 : kCGColorSpaceSRGB);
    if (dst_cs) {
      CVBufferSetAttachment(dst, kCVImageBufferCGColorSpaceKey, dst_cs,
                            kCVAttachmentMode_ShouldPropagate);
      CGColorSpaceRelease(dst_cs);
    }

    OSStatus xfer_ret =
        VTPixelTransferSessionTransferImage(vt_transfer_session_, src, dst);
    if (xfer_ret != noErr) {
      LOG_ERROR(std::string("VTPixelTransferSessionTransferImage failed: ") +
                std::to_string((int)xfer_ret));
      CVPixelBufferRelease(dst);
      return NULL;
    }
    return dst;
  }
#endif

  int do_decode(const void *obj) {
    int ret;
    AVFrame *tmp_frame = NULL;
    bool decoded = false;

    ret = avcodec_send_packet(c_, pkt_);
    if (ret < 0) {
      LOG_ERROR(std::string("avcodec_send_packet failed, ret = ") + av_err2str(ret));
      return ret;
    }
    auto start = util::now();
    while (ret >= 0 && util::elapsed_ms(start) < ENCODE_TIMEOUT_MS) {
      if ((ret = avcodec_receive_frame(c_, frame_)) != 0) {
        if (ret != AVERROR(EAGAIN)) {
          LOG_ERROR(std::string("avcodec_receive_frame failed, ret = ") + av_err2str(ret));
        }
        goto _exit;
      }

      if (hwaccel_) {
#ifdef __APPLE__
        if (frame_->format == AV_PIX_FMT_VIDEOTOOLBOX && frame_->data[3] != NULL) {
          CVPixelBufferRef pb = (CVPixelBufferRef)frame_->data[3];
          OSType cv_fmt = CVPixelBufferGetPixelFormatType(pb);
          bool is_native_direct =
              cv_fmt == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ||
              cv_fmt == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange ||
              cv_fmt == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange ||
              cv_fmt == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange ||
              cv_fmt == kCVPixelFormatType_32BGRA;
#if FF_API_FRAME_KEY
          int key_frame = frame_->flags & AV_FRAME_FLAG_KEY;
#else
          int key_frame = frame_->key_frame;
#endif
          if (is_native_direct) {
            if (last_logged_cv_fmt_ != (uint32_t)cv_fmt) {
              last_logged_cv_fmt_ = (uint32_t)cv_fmt;
              char fcc[5] = {(char)((cv_fmt >> 24) & 0xFF),
                             (char)((cv_fmt >> 16) & 0xFF),
                             (char)((cv_fmt >> 8) & 0xFF),
                             (char)(cv_fmt & 0xFF), '\0'};
              char msg[160];
              snprintf(msg, sizeof(msg),
                       "VideoToolbox direct CVPixelBuffer active: %dx%d fourcc='%s'",
                       frame_->width, frame_->height, fcc);
              LOG_INFO(std::string(msg));
            }
            // Zero-copy CVPixelBufferRef path on macOS: skip av_hwframe_transfer_data
            // so the IOSurface-backed CVPixelBuffer flows straight to Metal/FlutterTexture.
            decoded = true;
            callback_(obj, frame_->width, frame_->height,
                      (AVPixelFormat)1000, frame_->linesize,
                      frame_->data, key_frame);
            continue;
          }

          bool is_biplanar_444 =
              cv_fmt == (OSType)0x34343476 || // '444v' kCVPixelFormatType_444YpCbCr8BiPlanarVideoRange
              cv_fmt == (OSType)0x34343466 || // '444f' kCVPixelFormatType_444YpCbCr8BiPlanarFullRange
              cv_fmt == (OSType)0x78343434 || // 'x444' kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange
              cv_fmt == (OSType)0x78663434;   // 'xf44' kCVPixelFormatType_444YpCbCr10BiPlanarFullRange
          if (is_biplanar_444) {
            if (last_logged_cv_fmt_ != (uint32_t)cv_fmt) {
              last_logged_cv_fmt_ = (uint32_t)cv_fmt;
              char fcc[5] = {(char)((cv_fmt >> 24) & 0xFF),
                             (char)((cv_fmt >> 16) & 0xFF),
                             (char)((cv_fmt >> 8) & 0xFF),
                             (char)(cv_fmt & 0xFF), '\0'};
              char msg[180];
              snprintf(msg, sizeof(msg),
                       "VideoToolbox direct 4:4:4 CVPixelBuffer active: %dx%d fourcc='%s'",
                       frame_->width, frame_->height, fcc);
              LOG_INFO(std::string(msg));
            }
            // Zero-copy bi-planar 4:4:4 CVPixelBufferRef path on macOS:
            // MainFlutterWindow.swift samples '444v'/'444f' directly in Metal
            // (both fullscreen CAMetalLayer direct-out and windowed Metal pass),
            // avoiding synchronous VTPixelTransfer 32BGRA conversion on the decode thread.
            decoded = true;
            callback_(obj, frame_->width, frame_->height,
                      (AVPixelFormat)1001, frame_->linesize,
                      frame_->data, key_frame);
            continue;
          }

          // Other non-NV12/P010/BGRA/444v VideoToolbox formats: fall back to GPU
          // VTPixelTransferSession into a pooled IOSurface-backed 32BGRA CVPixelBuffer.
          CVPixelBufferRef bgra_pb = convert_cv_to_bgra(pb, frame_->width, frame_->height);
          if (bgra_pb != NULL) {
            if (last_logged_cv_fmt_ != (uint32_t)cv_fmt) {
              last_logged_cv_fmt_ = (uint32_t)cv_fmt;
              char fcc[5] = {(char)((cv_fmt >> 24) & 0xFF),
                             (char)((cv_fmt >> 16) & 0xFF),
                             (char)((cv_fmt >> 8) & 0xFF),
                             (char)(cv_fmt & 0xFF), '\0'};
              char msg[200];
              snprintf(msg, sizeof(msg),
                       "VideoToolbox 4:4:4 CVPixelBuffer ('%s', %dx%d) -> GPU VTPixelTransfer 32BGRA active",
                       fcc, frame_->width, frame_->height);
              LOG_INFO(std::string(msg));
            }
            uint8_t *out_data[AV_NUM_DATA_POINTERS] = {0};
            out_data[3] = (uint8_t *)bgra_pb;
            decoded = true;
            callback_(obj, frame_->width, frame_->height,
                      (AVPixelFormat)1001, frame_->linesize,
                      out_data, key_frame);
            CVPixelBufferRelease(bgra_pb);
            continue;
          }
        }
#endif
        if (!frame_->hw_frames_ctx) {
          if (frame_->format == AV_PIX_FMT_YUV420P ||
              frame_->format == AV_PIX_FMT_YUV444P ||
              frame_->format == AV_PIX_FMT_NV12 ||
              frame_->format == AV_PIX_FMT_YUV420P10LE ||
              frame_->format == AV_PIX_FMT_P010LE) {
            // FFmpeg fell back internally to software decoding (e.g. HEVC RExt 4:4:4
            // or 10-bit Main10). Deliver directly (downconverting 10-bit below if needed).
            tmp_frame = frame_;
          } else {
            LOG_ERROR(std::string("hw_frames_ctx is NULL, pixfmt = ") +
                      std::to_string(frame_->format));
            goto _exit;
          }
        } else {
          if ((sw_frame_->width != 0 || sw_frame_->height != 0) &&
              (sw_frame_->width != frame_->width ||
               sw_frame_->height != frame_->height)) {
            av_frame_unref(sw_frame_);
          }
          if ((ret = av_hwframe_transfer_data(sw_frame_, frame_, 0)) < 0) {
            LOG_ERROR(std::string("av_hwframe_transfer_data failed, ret = ") +
                      av_err2str(ret));
            goto _exit;
          }

          tmp_frame = sw_frame_;
        }
      } else {
        tmp_frame = frame_;
      }
      if (tmp_frame->format == AV_PIX_FMT_YUV420P10LE ||
          tmp_frame->format == AV_PIX_FMT_P010LE) {
        AVFrame *converted = downconvert_10bit_to_8bit(tmp_frame);
        if (converted) {
          tmp_frame = converted;
        }
      }
      decoded = true;
#ifdef CFG_PKG_TRACE
      out_++;
      LOG_DEBUG(std::string("delay DO: in:") + in_ + " out:" + out_);
#endif
#if FF_API_FRAME_KEY
      int key_frame = frame_->flags & AV_FRAME_FLAG_KEY;
#else
      int key_frame = frame_->key_frame;
#endif

      callback_(obj, tmp_frame->width, tmp_frame->height,
                (AVPixelFormat)tmp_frame->format, tmp_frame->linesize,
                tmp_frame->data, key_frame);
    }
  _exit:
    av_packet_unref(pkt_);
    return decoded ? 0 : -1;
  }

  AVFrame *downconvert_10bit_to_8bit(AVFrame *src) {
    if (!src || src->width <= 0 || src->height <= 0)
      return NULL;
    const AVPixelFormat dst_fmt =
        (src->format == AV_PIX_FMT_P010LE) ? AV_PIX_FMT_NV12 : AV_PIX_FMT_YUV420P;
    if (!conv_frame_) {
      conv_frame_ = av_frame_alloc();
      if (!conv_frame_)
        return NULL;
    }
    if (conv_frame_->format != dst_fmt || conv_frame_->width != src->width ||
        conv_frame_->height != src->height || !conv_frame_->data[0]) {
      av_frame_unref(conv_frame_);
      conv_frame_->format = dst_fmt;
      conv_frame_->width = src->width;
      conv_frame_->height = src->height;
      if (av_frame_get_buffer(conv_frame_, 32) < 0) {
        av_frame_unref(conv_frame_);
        return NULL;
      }
    }
    if (av_frame_make_writable(conv_frame_) < 0) {
      return NULL;
    }
    const int w = src->width;
    const int h = src->height;
    const int cw = (w + 1) / 2;
    const int ch = (h + 1) / 2;
    if (src->format == AV_PIX_FMT_YUV420P10LE) {
      for (int y = 0; y < h; ++y) {
        const uint16_t *sy = (const uint16_t *)(src->data[0] + y * src->linesize[0]);
        uint8_t *dy = conv_frame_->data[0] + y * conv_frame_->linesize[0];
        for (int x = 0; x < w; ++x) {
          dy[x] = (uint8_t)(sy[x] >> 2);
        }
      }
      for (int p = 1; p <= 2; ++p) {
        for (int y = 0; y < ch; ++y) {
          const uint16_t *sc = (const uint16_t *)(src->data[p] + y * src->linesize[p]);
          uint8_t *dc = conv_frame_->data[p] + y * conv_frame_->linesize[p];
          for (int x = 0; x < cw; ++x) {
            dc[x] = (uint8_t)(sc[x] >> 2);
          }
        }
      }
      return conv_frame_;
    } else if (src->format == AV_PIX_FMT_P010LE) {
      for (int y = 0; y < h; ++y) {
        const uint16_t *sy = (const uint16_t *)(src->data[0] + y * src->linesize[0]);
        uint8_t *dy = conv_frame_->data[0] + y * conv_frame_->linesize[0];
        for (int x = 0; x < w; ++x) {
          dy[x] = (uint8_t)(sy[x] >> 8);
        }
      }
      for (int y = 0; y < ch; ++y) {
        const uint16_t *suv = (const uint16_t *)(src->data[1] + y * src->linesize[1]);
        uint8_t *duv = conv_frame_->data[1] + y * conv_frame_->linesize[1];
        for (int x = 0; x < cw * 2; ++x) {
          duv[x] = (uint8_t)(suv[x] >> 8);
        }
      }
      return conv_frame_;
    }
    return NULL;
  }

#ifdef _WIN32
  bool create_d3d11va_ctx_explicit() {
    ComPtr<IDXGIFactory1> factory;
    if (FAILED(CreateDXGIFactory1(IID_PPV_ARGS(&factory))) || !factory) {
      return false;
    }
    ComPtr<IDXGIAdapter1> adapter;
    for (UINT i = 0;
         factory->EnumAdapters1(i, adapter.ReleaseAndGetAddressOf()) != DXGI_ERROR_NOT_FOUND;
         ++i) {
      DXGI_ADAPTER_DESC1 desc = {};
      if (FAILED(adapter->GetDesc1(&desc)))
        continue;
      if (desc.Flags & DXGI_ADAPTER_FLAG_SOFTWARE)
        continue;
      ComPtr<ID3D11Device> dev;
      ComPtr<ID3D11DeviceContext> ctx;
      D3D_FEATURE_LEVEL levels[] = {D3D_FEATURE_LEVEL_11_1, D3D_FEATURE_LEVEL_11_0};
      D3D_FEATURE_LEVEL obtained = D3D_FEATURE_LEVEL_11_0;
      HRESULT hr = D3D11CreateDevice(
          adapter.Get(), D3D_DRIVER_TYPE_UNKNOWN, nullptr,
          D3D11_CREATE_DEVICE_VIDEO_SUPPORT | D3D11_CREATE_DEVICE_BGRA_SUPPORT,
          levels, ARRAYSIZE(levels), D3D11_SDK_VERSION, &dev, &obtained, &ctx);
      if (FAILED(hr) || !dev || !ctx)
        continue;
      ComPtr<ID3D10Multithread> mt;
      if (SUCCEEDED(ctx.As(&mt)) && mt) {
        mt->SetMultithreadProtected(TRUE);
      }
      std::unique_ptr<NativeDevice> native_ = std::make_unique<NativeDevice>();
      if (!native_ || !native_->Init(0, dev.Get(), 0) ||
          !native_->support_decode(data_format_)) {
        continue;
      }
      AVBufferRef *hw_ctx = av_hwdevice_ctx_alloc(AV_HWDEVICE_TYPE_D3D11VA);
      if (!hw_ctx)
        continue;
      AVHWDeviceContext *dev_ctx = (AVHWDeviceContext *)hw_ctx->data;
      AVD3D11VADeviceContext *d3d_ctx = (AVD3D11VADeviceContext *)dev_ctx->hwctx;
      d3d_ctx->device = dev.Detach();
      if (av_hwdevice_ctx_init(hw_ctx) < 0) {
        av_buffer_unref(&hw_ctx);
        continue;
      }
      hw_device_ctx_ = hw_ctx;
      LOG_INFO(std::string("D3D11VA RAM decoder initialized via explicit DXGI adapter index ") +
               std::to_string(i));
      return true;
    }
    return false;
  }
#endif

  bool check_support() {
#ifdef _WIN32
    if (device_type_ == AV_HWDEVICE_TYPE_D3D11VA) {
      if (!c_->hw_device_ctx) {
        LOG_ERROR(std::string("hw_device_ctx is NULL"));
        return false;
      }
      AVHWDeviceContext *deviceContext =
          (AVHWDeviceContext *)hw_device_ctx_->data;
      if (!deviceContext) {
        LOG_ERROR(std::string("deviceContext is NULL"));
        return false;
      }
      AVD3D11VADeviceContext *d3d11vaDeviceContext =
          (AVD3D11VADeviceContext *)deviceContext->hwctx;
      if (!d3d11vaDeviceContext) {
        LOG_ERROR(std::string("d3d11vaDeviceContext is NULL"));
        return false;
      }
      ID3D11Device *device = d3d11vaDeviceContext->device;
      if (!device) {
        LOG_ERROR(std::string("device is NULL"));
        return false;
      }
      std::unique_ptr<NativeDevice> native_ = std::make_unique<NativeDevice>();
      if (!native_) {
        LOG_ERROR(std::string("Failed to create native device"));
        return false;
      }
      if (!native_->Init(0, (ID3D11Device *)device, 0)) {
        LOG_ERROR(std::string("Failed to init native device"));
        return false;
      }
      if (!native_->support_decode(data_format_)) {
        LOG_ERROR(std::string("Failed to check support ") + name_);
        return false;
      }
      return true;
    } else {
      return true;
    }
#else
    return true;
#endif
  }
};

} // namespace

extern "C" void ffmpeg_ram_free_decoder(FFmpegRamDecoder *decoder) {
  try {
    if (!decoder)
      return;
    decoder->free_decoder();
    delete decoder;
    decoder = NULL;
  } catch (const std::exception &e) {
    LOG_ERROR(std::string("ffmpeg_ram_free_decoder exception:") + e.what());
  } catch (...) {
    LOG_ERROR("ffmpeg_ram_free_decoder: unknown exception");
  }
}

extern "C" FFmpegRamDecoder *
ffmpeg_ram_new_decoder(const char *name, int device_type, int thread_count,
                       RamDecodeCallback callback) {
  FFmpegRamDecoder *decoder = NULL;
  try {
    decoder = new FFmpegRamDecoder(name, device_type, thread_count, callback);
    if (decoder) {
      if (decoder->reset() == 0) {
        return decoder;
      }
    }
  } catch (std::exception &e) {
    LOG_ERROR(std::string("new decoder exception:") + e.what());
  } catch (...) {
    LOG_ERROR("ffmpeg_ram_new_decoder: unknown exception");
  }
  if (decoder) {
    decoder->free_decoder();
    delete decoder;
    decoder = NULL;
  }
  return NULL;
}

extern "C" int ffmpeg_ram_decode(FFmpegRamDecoder *decoder, const uint8_t *data,
                                 int length, const void *obj) {
  try {
    int ret = decoder->decode(data, length, obj);
    if (DataFormat::H265 == decoder->data_format_ && util_decode::has_flag_could_not_find_ref_with_poc()) {
      return HWCODEC_ERR_HEVC_COULD_NOT_FIND_POC;
    } else {
      return ret == 0 ? HWCODEC_SUCCESS : HWCODEC_ERR_COMMON;
    }
  } catch (const std::exception &e) {
    LOG_ERROR(std::string("ffmpeg_ram_decode exception:") + e.what());
  } catch (...) {
    LOG_ERROR("ffmpeg_ram_decode: unknown exception");
  }
  return HWCODEC_ERR_COMMON;
}
