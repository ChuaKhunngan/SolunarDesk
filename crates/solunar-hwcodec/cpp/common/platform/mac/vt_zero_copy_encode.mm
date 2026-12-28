// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 SolunarDesk Contributors (ChuaKhunngan/SolunarDesk)

#import <CoreFoundation/CoreFoundation.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <IOSurface/IOSurface.h>
#import <VideoToolbox/VideoToolbox.h>

#include <algorithm>
#include <chrono>
#include <condition_variable>
#include <cstdint>
#include <cstring>
#include <deque>
#include <mutex>
#include <vector>

extern "C" {
typedef void (*SolunarVtZcCallback)(const uint8_t *data, int len, int64_t pts,
                                    int key, void *user_data);

void *solunar_vt_zc_create(int is_hevc, int width, int height, int fps, int gop,
                           int kbs, int is_10bit, int is_hdr10, int is_p3);
// Optional callback-driven push sink: when set, VtZcOutputCallback delivers
// each encoded frame immediately on completion instead of buffering in
// ready_frames for the next capture tick to drain.
void solunar_vt_zc_set_async_sink(void *handle, SolunarVtZcCallback cb,
                                  void *user_data);
// Returns:
//   0  -> one or more encoded frames emitted via cb (pull mode)
//   1  -> frame submitted to async pipeline, no completed packet ready yet (pull mode warmup / EAGAIN)
//   2  -> frame submitted to async push sink (completed packets delivered via async_cb)
//  <0  -> error (local error code or OSStatus)
int solunar_vt_zc_encode_iosurface(void *handle, void *iosurface,
                                   int64_t pts_ms, int force_keyframe,
                                   SolunarVtZcCallback cb, void *user_data);
int solunar_vt_zc_set_bitrate(void *handle, int kbs);
int solunar_vt_zc_set_rate_control(void *handle, int avg_kbs, int peak_kbs,
                                   int fps, int vbv_window_ms, int min_qp,
                                   int max_qp);
void solunar_vt_zc_destroy(void *handle);
}

namespace {

static const uint8_t kAnnexBStartCode[4] = {0x00, 0x00, 0x00, 0x01};
// Allow up to 6 frames in flight so Apple Media Engine's ~22ms (3-frame)
// pipeline at 120fps never hits ready_cv backpressure stalls.
static constexpr int kMaxInFlightFrames = 6;
static constexpr size_t kMaxReadyQueueFrames = 12;

struct VtZcEncodedFrame {
  std::vector<uint8_t> data;
  int64_t pts_ms = 0;
  bool is_keyframe = false;
};

struct SolunarVtZcEncoder {
  VTCompressionSessionRef session = nullptr;
  bool is_hevc = true;
  int width = 0;
  int height = 0;
  int fps = 60;
  int gop = 0;
  int kbs = 8000;
  bool is_10bit = false;
  bool is_hdr10 = false;
  bool is_p3 = false;
  int vbv_window_ms = 0;
  int min_qp = -1;
  int max_qp = -1;
  int applied_min_qp = -1;
  int applied_avg_kbs = -1;
  int applied_fps = -1;
  double applied_limit_bytes = 0.0;
  double applied_window_sec = 0.0;
  bool min_qp_supported = true;
  bool has_emitted_frame = false;
  std::chrono::steady_clock::time_point last_recreate_time{};
  IOSurfaceRef last_surface = nullptr;

  std::mutex encode_mu;
  std::mutex ready_mu;
  std::condition_variable ready_cv;
  std::deque<VtZcEncodedFrame> ready_frames;
  SolunarVtZcCallback async_cb = nullptr;
  void *async_user_data = nullptr;
  int in_flight = 0;
  OSStatus last_error = noErr;
  bool destroyed = false;
};

static bool SetCfIntProperty(VTCompressionSessionRef session, CFStringRef key,
                             int value) {
  CFNumberRef num =
      CFNumberCreate(kCFAllocatorDefault, kCFNumberIntType, &value);
  if (!num) return false;
  OSStatus st = VTSessionSetProperty(session, key, num);
  CFRelease(num);
  return st == noErr;
}

static void VtZcOutputCallback(void *outputCallbackRefCon,
                               void *sourceFrameRefCon, OSStatus status,
                               VTEncodeInfoFlags infoFlags,
                               CMSampleBufferRef sampleBuffer);

static VTCompressionSessionRef CreateVtSession(SolunarVtZcEncoder *enc,
                                               int min_qp,
                                               bool *out_min_qp_applied) {
  if (out_min_qp_applied) *out_min_qp_applied = false;
  CMVideoCodecType codec_type =
      enc->is_hevc ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264;

  // Match FFmpeg hevc_videotoolbox's hardware session specification (without
  // EnableLowLatencyRateControl, which serializes rate control on Apple
  // Silicon and caps 3024x1964 10-bit HEVC to ~60fps / 16ms per frame).
  CFMutableDictionaryRef spec = CFDictionaryCreateMutable(
      kCFAllocatorDefault, 0, &kCFTypeDictionaryKeyCallBacks,
      &kCFTypeDictionaryValueCallBacks);
  if (!spec) {
    return nullptr;
  }
  CFDictionarySetValue(
      spec,
      kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder,
      kCFBooleanTrue);
  CFDictionarySetValue(
      spec,
      kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder,
      kCFBooleanTrue);

  VTCompressionSessionRef session = nullptr;
  OSStatus st = VTCompressionSessionCreate(
      kCFAllocatorDefault, enc->width, enc->height, codec_type, spec,
      nullptr,  // Accept native IOSurface pixel formats directly (zero-copy)
      kCFAllocatorDefault, VtZcOutputCallback, enc, &session);
  CFRelease(spec);
  if (st != noErr || !session) {
    return nullptr;
  }

  // Pipelined real-time encoding for callback-driven async push:
  // - RealTime=true + AllowFrameReordering=false + PrioritizeEncodingSpeedOverQuality=true
  // - Leave MaxFrameDelayCount unset: Apple Silicon Media Engine's pipelined
  //   HEVC encoder runs at ~22ms (~3 frames at 120fps); setting
  //   MaxFrameDelayCount=1 caps 3024x1964 to ~90fps and =2 stalls submit.
  // - Set MinAllowedFrameQP BEFORE VTCompressionSessionPrepareToEncodeFrames
  //   (matching Apple VTCompressionProperties.h / FFmpeg videotoolboxenc.c)
  //   so VideoToolbox respects Solunar-Phase 2.0's scene QP floor.
  // - Do NOT set DataRateLimits: hard sliding-window DataRateLimits induces
  //   8-13ms rate-controller stalls; AverageBitRate + MinAllowedFrameQP suffice.
  VTSessionSetProperty(session, kVTCompressionPropertyKey_RealTime,
                       kCFBooleanTrue);
  VTSessionSetProperty(session,
                       kVTCompressionPropertyKey_AllowFrameReordering,
                       kCFBooleanFalse);
  if (@available(macOS 11.0, *)) {
    VTSessionSetProperty(
        session,
        kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality,
        kCFBooleanTrue);
  }
  SetCfIntProperty(session, kVTCompressionPropertyKey_ExpectedFrameRate,
                   enc->fps);
  if (enc->gop > 0 && enc->gop < 60000) {
    SetCfIntProperty(session, kVTCompressionPropertyKey_MaxKeyFrameInterval,
                     enc->gop);
  }
  SetCfIntProperty(session, kVTCompressionPropertyKey_AverageBitRate,
                   enc->kbs * 1000);

  bool applied_qp = false;
  if (min_qp >= 0 && enc->min_qp_supported) {
    if (@available(macOS 13.0, *)) {
      if (SetCfIntProperty(session, kVTCompressionPropertyKey_MinAllowedFrameQP,
                           min_qp)) {
        applied_qp = true;
      } else {
        enc->min_qp_supported = false;
      }
    } else {
      enc->min_qp_supported = false;
    }
  }

  if (enc->is_hevc) {
    VTSessionSetProperty(
        session, kVTCompressionPropertyKey_ProfileLevel,
        enc->is_10bit ? kVTProfileLevel_HEVC_Main10_AutoLevel
                      : kVTProfileLevel_HEVC_Main_AutoLevel);
  } else {
    VTSessionSetProperty(session, kVTCompressionPropertyKey_ProfileLevel,
                         kVTProfileLevel_H264_High_AutoLevel);
  }

  if (enc->is_hdr10) {
    VTSessionSetProperty(session, kVTCompressionPropertyKey_ColorPrimaries,
                         kCVImageBufferColorPrimaries_ITU_R_2020);
    VTSessionSetProperty(session,
                         kVTCompressionPropertyKey_TransferFunction,
                         kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ);
    VTSessionSetProperty(session, kVTCompressionPropertyKey_YCbCrMatrix,
                         kCVImageBufferYCbCrMatrix_ITU_R_2020);
  } else if (enc->is_p3) {
    VTSessionSetProperty(session, kVTCompressionPropertyKey_ColorPrimaries,
                         kCVImageBufferColorPrimaries_P3_D65);
    VTSessionSetProperty(session,
                         kVTCompressionPropertyKey_TransferFunction,
                         kCVImageBufferTransferFunction_ITU_R_709_2);
    VTSessionSetProperty(session, kVTCompressionPropertyKey_YCbCrMatrix,
                         kCVImageBufferYCbCrMatrix_ITU_R_709_2);
  } else {
    VTSessionSetProperty(session, kVTCompressionPropertyKey_ColorPrimaries,
                         kCVImageBufferColorPrimaries_ITU_R_709_2);
    VTSessionSetProperty(session,
                         kVTCompressionPropertyKey_TransferFunction,
                         kCVImageBufferTransferFunction_ITU_R_709_2);
    VTSessionSetProperty(session, kVTCompressionPropertyKey_YCbCrMatrix,
                         kCVImageBufferYCbCrMatrix_ITU_R_709_2);
  }

  st = VTCompressionSessionPrepareToEncodeFrames(session);
  if (st != noErr) {
    VTCompressionSessionInvalidate(session);
    CFRelease(session);
    return nullptr;
  }

  if (out_min_qp_applied) *out_min_qp_applied = applied_qp;
  return session;
}

static void AppendParamSets(CMFormatDescriptionRef fmt, bool is_hevc,
                            std::vector<uint8_t> &out) {
  if (!fmt) return;
  if (is_hevc) {
    size_t count = 0;
    if (CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
            fmt, 0, nullptr, nullptr, &count, nullptr) != noErr) {
      return;
    }
    for (size_t i = 0; i < count; ++i) {
      const uint8_t *ps = nullptr;
      size_t ps_size = 0;
      if (CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
              fmt, i, &ps, &ps_size, nullptr, nullptr) == noErr &&
          ps && ps_size > 0) {
        out.insert(out.end(), kAnnexBStartCode, kAnnexBStartCode + 4);
        out.insert(out.end(), ps, ps + ps_size);
      }
    }
  } else {
    size_t count = 0;
    if (CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
            fmt, 0, nullptr, nullptr, &count, nullptr) != noErr) {
      return;
    }
    for (size_t i = 0; i < count; ++i) {
      const uint8_t *ps = nullptr;
      size_t ps_size = 0;
      if (CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
              fmt, i, &ps, &ps_size, nullptr, nullptr) == noErr &&
          ps && ps_size > 0) {
        out.insert(out.end(), kAnnexBStartCode, kAnnexBStartCode + 4);
        out.insert(out.end(), ps, ps + ps_size);
      }
    }
  }
}

static void VtZcOutputCallback(void *outputCallbackRefCon,
                               void *sourceFrameRefCon, OSStatus status,
                               VTEncodeInfoFlags infoFlags,
                               CMSampleBufferRef sampleBuffer) {
  auto *enc = static_cast<SolunarVtZcEncoder *>(outputCallbackRefCon);
  if (!enc) return;

  const int64_t pts_ms =
      static_cast<int64_t>(reinterpret_cast<intptr_t>(sourceFrameRefCon));

  auto finish_no_output = [&](OSStatus err) {
    std::lock_guard<std::mutex> lk(enc->ready_mu);
    if (enc->in_flight > 0) enc->in_flight--;
    if (!enc->destroyed && err != noErr) {
      enc->last_error = err;
    }
    enc->ready_cv.notify_all();
  };

  if (status != noErr) {
    finish_no_output(status);
    return;
  }
  if ((infoFlags & kVTEncodeInfo_FrameDropped) != 0 || !sampleBuffer ||
      !CMSampleBufferDataIsReady(sampleBuffer)) {
    finish_no_output(noErr);
    return;
  }

  bool is_keyframe = true;
  CFArrayRef attachments =
      CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, false);
  if (attachments && CFArrayGetCount(attachments) > 0) {
    CFDictionaryRef dict =
        (CFDictionaryRef)CFArrayGetValueAtIndex(attachments, 0);
    if (dict) {
      CFBooleanRef not_sync = (CFBooleanRef)CFDictionaryGetValue(
          dict, kCMSampleAttachmentKey_NotSync);
      if (not_sync && CFBooleanGetValue(not_sync)) {
        is_keyframe = false;
      }
    }
  }

  CMBlockBufferRef block_buf = CMSampleBufferGetDataBuffer(sampleBuffer);
  if (!block_buf) {
    finish_no_output(noErr);
    return;
  }

  size_t total_len = CMBlockBufferGetDataLength(block_buf);
  if (total_len == 0) {
    finish_no_output(noErr);
    return;
  }

  std::vector<uint8_t> scratch;
  const uint8_t *src = nullptr;
  if (CMBlockBufferIsRangeContiguous(block_buf, 0, total_len)) {
    char *data_ptr = nullptr;
    size_t length_at_offset = 0;
    if (CMBlockBufferGetDataPointer(block_buf, 0, &length_at_offset, nullptr,
                                    &data_ptr) != kCMBlockBufferNoErr ||
        !data_ptr || length_at_offset < total_len) {
      finish_no_output(noErr);
      return;
    }
    src = reinterpret_cast<const uint8_t *>(data_ptr);
  } else {
    scratch.resize(total_len);
    if (CMBlockBufferCopyDataBytes(block_buf, 0, total_len, scratch.data()) !=
        kCMBlockBufferNoErr) {
      finish_no_output(noErr);
      return;
    }
    src = scratch.data();
  }

  int nalu_len_bytes = 4;
  CMFormatDescriptionRef fmt = CMSampleBufferGetFormatDescription(sampleBuffer);
  if (fmt) {
    int header_len = 4;
    if (enc->is_hevc) {
      if (CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
              fmt, 0, nullptr, nullptr, nullptr, &header_len) == noErr &&
          header_len > 0 && header_len <= 4) {
        nalu_len_bytes = header_len;
      }
    } else {
      if (CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
              fmt, 0, nullptr, nullptr, nullptr, &header_len) == noErr &&
          header_len > 0 && header_len <= 4) {
        nalu_len_bytes = header_len;
      }
    }
  }

  std::vector<uint8_t> out;
  out.reserve(total_len + 256);

  if (is_keyframe && fmt) {
    AppendParamSets(fmt, enc->is_hevc, out);
  }

  size_t offset = 0;
  while (offset + static_cast<size_t>(nalu_len_bytes) <= total_len) {
    uint32_t nalu_len = 0;
    for (int i = 0; i < nalu_len_bytes; ++i) {
      nalu_len = (nalu_len << 8) | src[offset + static_cast<size_t>(i)];
    }
    offset += static_cast<size_t>(nalu_len_bytes);
    if (nalu_len == 0 || offset + nalu_len > total_len) {
      break;
    }
    out.insert(out.end(), kAnnexBStartCode, kAnnexBStartCode + 4);
    out.insert(out.end(), src + offset, src + offset + nalu_len);
    offset += nalu_len;
  }

  SolunarVtZcCallback push_cb = nullptr;
  void *push_user_data = nullptr;
  {
    std::lock_guard<std::mutex> lk(enc->ready_mu);
    if (enc->in_flight > 0) enc->in_flight--;
    if (!enc->destroyed && !out.empty()) {
      enc->has_emitted_frame = true;
      if (enc->async_cb) {
        push_cb = enc->async_cb;
        push_user_data = enc->async_user_data;
      } else {
        if (enc->ready_frames.size() >= kMaxReadyQueueFrames) {
          enc->ready_frames.pop_front();
        }
        enc->ready_frames.push_back(
            VtZcEncodedFrame{std::move(out), pts_ms, is_keyframe});
      }
    }
    enc->ready_cv.notify_all();
  }
  // Callback-driven push: emit outside ready_mu immediately when Media Engine
  // finishes encoding, eliminating capture-tick pull clumping.
  if (push_cb && !out.empty()) {
    push_cb(out.data(), static_cast<int>(out.size()), pts_ms,
            is_keyframe ? 1 : 0, push_user_data);
  }
}

}  // namespace

extern "C" void *solunar_vt_zc_create(int is_hevc, int width, int height,
                                      int fps, int gop, int kbs, int is_10bit,
                                      int is_hdr10, int is_p3) {
  if (width <= 0 || height <= 0 || (width % 2) != 0 || (height % 2) != 0) {
    return nullptr;
  }
  auto *enc = new SolunarVtZcEncoder();
  enc->is_hevc = (is_hevc != 0);
  enc->width = width;
  enc->height = height;
  enc->fps = (fps > 0 && fps <= 480) ? fps : 60;
  enc->gop = gop;
  enc->kbs = (kbs > 0) ? kbs : 8000;
  enc->is_10bit = (is_10bit != 0);
  enc->is_hdr10 = (is_hdr10 != 0);
  enc->is_p3 = (is_p3 != 0);

  enc->session = CreateVtSession(enc, -1, nullptr);
  if (!enc->session) {
    delete enc;
    return nullptr;
  }
  return enc;
}

extern "C" void solunar_vt_zc_set_async_sink(void *handle,
                                             SolunarVtZcCallback cb,
                                             void *user_data) {
  if (!handle) return;
  auto *enc = static_cast<SolunarVtZcEncoder *>(handle);
  std::lock_guard<std::mutex> lk(enc->ready_mu);
  enc->async_cb = cb;
  enc->async_user_data = user_data;
}

extern "C" int solunar_vt_zc_encode_iosurface(void *handle, void *iosurface,
                                              int64_t pts_ms,
                                              int force_keyframe,
                                              SolunarVtZcCallback cb,
                                              void *user_data) {
  if (!handle || !cb) return -1;
  auto *enc = static_cast<SolunarVtZcEncoder *>(handle);
  std::lock_guard<std::mutex> lock(enc->encode_mu);
  if (!enc->session) return -1;

  IOSurfaceRef surf = static_cast<IOSurfaceRef>(iosurface);
  if (surf) {
    if (surf != enc->last_surface) {
      CFRetain(surf);
      IOSurfaceIncrementUseCount(surf);
      if (enc->last_surface) {
        IOSurfaceDecrementUseCount(enc->last_surface);
        CFRelease(enc->last_surface);
      }
      enc->last_surface = surf;
    }
  } else {
    surf = enc->last_surface;
  }
  if (!surf) return -2;

  // Bounded async pipeline backpressure: keep up to kMaxInFlightFrames (3)
  // frames in Apple Media Engine simultaneously for full 120-240 fps throughput
  // without letting queue latency grow unbounded.
  {
    std::unique_lock<std::mutex> lk(enc->ready_mu);
    if (enc->in_flight >= kMaxInFlightFrames && enc->ready_frames.empty() &&
        enc->last_error == noErr) {
      enc->ready_cv.wait_for(lk, std::chrono::milliseconds(25), [&]() {
        return enc->in_flight < kMaxInFlightFrames ||
               !enc->ready_frames.empty() || enc->last_error != noErr;
      });
    }
  }

  CVPixelBufferRef pixel_buf = nullptr;
  CVReturn cv_ret = CVPixelBufferCreateWithIOSurface(kCFAllocatorDefault, surf,
                                                     nullptr, &pixel_buf);
  if (cv_ret != kCVReturnSuccess || !pixel_buf) {
    return -3;
  }

  CFDictionaryRef frame_props = nullptr;
  if (force_keyframe) {
    const void *keys[1] = {kVTEncodeFrameOptionKey_ForceKeyFrame};
    const void *vals[1] = {kCFBooleanTrue};
    frame_props = CFDictionaryCreate(kCFAllocatorDefault, keys, vals, 1,
                                     &kCFTypeDictionaryKeyCallBacks,
                                     &kCFTypeDictionaryValueCallBacks);
  }

  {
    std::lock_guard<std::mutex> lk(enc->ready_mu);
    enc->in_flight++;
  }

  CMTime pts = CMTimeMake(pts_ms, 1000);
  VTEncodeInfoFlags info_flags = 0;
  OSStatus st = VTCompressionSessionEncodeFrame(
      enc->session, pixel_buf, pts, kCMTimeInvalid, frame_props,
      reinterpret_cast<void *>(static_cast<intptr_t>(pts_ms)), &info_flags);

  if (frame_props) CFRelease(frame_props);
  CFRelease(pixel_buf);

  if (st != noErr) {
    std::lock_guard<std::mutex> lk(enc->ready_mu);
    if (enc->in_flight > 0) enc->in_flight--;
    return static_cast<int>(st);
  }

  // Callback-driven push mode: completed packets are delivered directly from
  // VtZcOutputCallback without waiting for the next capture tick.
  bool push_mode = false;
  OSStatus err = noErr;
  std::deque<VtZcEncodedFrame> to_emit;
  {
    std::unique_lock<std::mutex> lk(enc->ready_mu);
    push_mode = (enc->async_cb != nullptr);
    if (!push_mode) {
      if (enc->ready_frames.empty() && enc->in_flight >= 2 &&
          enc->last_error == noErr && !enc->destroyed) {
        enc->ready_cv.wait_for(lk, std::chrono::microseconds(1500), [&]() {
          return !enc->ready_frames.empty() || enc->last_error != noErr ||
                 enc->destroyed;
        });
      }
      to_emit.swap(enc->ready_frames);
    }
    err = enc->last_error;
    enc->last_error = noErr;
  }

  if (push_mode) {
    if (err != noErr) {
      return static_cast<int>(err);
    }
    return 2;
  }

  if (!to_emit.empty()) {
    for (const auto &f : to_emit) {
      cb(f.data.data(), static_cast<int>(f.data.size()), f.pts_ms,
         f.is_keyframe ? 1 : 0, user_data);
    }
    return 0;
  }

  if (err != noErr) {
    return static_cast<int>(err);
  }

  // Pipeline warmup / no completed packet ready yet (non-fatal EAGAIN).
  return 1;
}

extern "C" int solunar_vt_zc_set_bitrate(void *handle, int kbs) {
  if (!handle || kbs <= 0) return -1;
  auto *enc = static_cast<SolunarVtZcEncoder *>(handle);
  std::lock_guard<std::mutex> lock(enc->encode_mu);
  if (!enc->session) return -1;
  enc->kbs = kbs;
  bool ok = SetCfIntProperty(enc->session,
                             kVTCompressionPropertyKey_AverageBitRate,
                             kbs * 1000);
  return ok ? 0 : -1;
}

extern "C" int solunar_vt_zc_set_rate_control(void *handle, int avg_kbs,
                                              int peak_kbs, int fps,
                                              int vbv_window_ms, int min_qp,
                                              int max_qp) {
  if (!handle) return -1;
  auto *enc = static_cast<SolunarVtZcEncoder *>(handle);
  std::lock_guard<std::mutex> lock(enc->encode_mu);
  if (!enc->session) return -1;
  bool ok = true;
  if (avg_kbs > 0) {
    enc->kbs = avg_kbs;
    int prev_kbs = enc->applied_avg_kbs;
    bool need_br = (prev_kbs <= 0) ||
                   (std::abs(avg_kbs - prev_kbs) * 20 >= prev_kbs);
    if (need_br) {
      if (SetCfIntProperty(enc->session,
                           kVTCompressionPropertyKey_AverageBitRate,
                           avg_kbs * 1000)) {
        enc->applied_avg_kbs = avg_kbs;
      } else {
        ok = false;
      }
    }
  }
  if (fps > 0 && fps <= 480 && fps != enc->applied_fps) {
    enc->fps = fps;
    if (SetCfIntProperty(enc->session,
                         kVTCompressionPropertyKey_ExpectedFrameRate, fps)) {
      enc->applied_fps = fps;
    } else {
      ok = false;
    }
  }
  if (vbv_window_ms >= 0) {
    enc->vbv_window_ms = vbv_window_ms;
  }

  // Track Solunar-Phase 2.0 QP bounds. On macOS VideoToolbox, setting
  // MinAllowedFrameQP BEFORE VTCompressionSessionPrepareToEncodeFrames
  // (matching Apple VTCompressionProperties.h / FFmpeg videotoolboxenc.c)
  // enforces the scene QP floor cleanly without mid-flight stalls or IDR
  // drops. MaxAllowedFrameQP is intentionally not forced because Apple's
  // encoder may drop frames to satisfy MaxAllowedFrameQP.
  int next_min_qp = enc->min_qp;
  int next_max_qp = enc->max_qp;
  if (min_qp == -2) {
    next_min_qp = -1;
  } else if (min_qp >= 0) {
    next_min_qp = std::clamp(min_qp, 0, 51);
  }
  if (max_qp == -2) {
    next_max_qp = -1;
  } else if (max_qp >= 0) {
    next_max_qp = std::clamp(max_qp, 1, 51);
  }
  if (next_min_qp >= 0 && next_max_qp >= 0 && next_min_qp > next_max_qp) {
    next_min_qp = next_max_qp;
  }
  enc->min_qp = next_min_qp;
  enc->max_qp = next_max_qp;

  bool emitted = false;
  {
    std::lock_guard<std::mutex> rlk(enc->ready_mu);
    emitted = enc->has_emitted_frame;
  }

  // Recreate VTCompressionSession with the new MinAllowedFrameQP before
  // PrepareToEncodeFrames when the scene QP floor changes (immediately before
  // Frame 0, or with a 1.5s cooldown mid-stream to prevent oscillation).
  if (enc->min_qp_supported && next_min_qp != enc->applied_min_qp) {
    auto now = std::chrono::steady_clock::now();
    bool cooldown_ok =
        !emitted ||
        enc->last_recreate_time == std::chrono::steady_clock::time_point{} ||
        std::chrono::duration_cast<std::chrono::milliseconds>(
            now - enc->last_recreate_time)
                .count() >= 1500;
    if (cooldown_ok) {
      bool qp_applied = false;
      VTCompressionSessionRef new_session =
          CreateVtSession(enc, next_min_qp, &qp_applied);
      if (!new_session && next_min_qp >= 0) {
        // Hardware/codec rejected MinAllowedFrameQP at Prepare time; disable
        // future attempts and keep the existing session running.
        enc->min_qp_supported = false;
      } else if (new_session) {
        VTCompressionSessionRef old_session = enc->session;
        // Flush all in-flight frames from old_session before invalidating so
        // every submitted frame completes its callback and Rust's in_flight
        // counter stays balanced.
        VTCompressionSessionCompleteFrames(old_session, kCMTimeInvalid);
        VTCompressionSessionInvalidate(old_session);
        CFRelease(old_session);
        {
          std::lock_guard<std::mutex> rlk(enc->ready_mu);
          enc->in_flight = 0;
          enc->has_emitted_frame = false;
          enc->last_error = noErr;
        }
        enc->session = new_session;
        enc->applied_min_qp =
            (next_min_qp >= 0 && qp_applied) ? next_min_qp : -1;
        enc->applied_avg_kbs = enc->kbs;
        enc->applied_fps = enc->fps;
        enc->applied_limit_bytes = 0.0;
        enc->applied_window_sec = 0.0;
        enc->last_recreate_time = now;
        // Return 1 to signal a clean session recreation (fresh IDR will emit
        // without DataRateLimits, and AverageBitRate/FPS/MinAllowedFrameQP are
        // already configured on new_session).
        return 1;
      }
    }
  }

  // Intentionally do NOT set kVTCompressionPropertyKey_DataRateLimits on
  // Apple Silicon VideoToolbox: hard sliding-window DataRateLimits induces
  // 8-13ms per-frame rate-controller stalls and inflates pipeline lookahead
  // latency (~30ms). AverageBitRate + MinAllowedFrameQP already keep bitrate
  // bounded cleanly.
  (void)peak_kbs;
  return ok ? 0 : -1;
}

extern "C" void solunar_vt_zc_destroy(void *handle) {
  if (!handle) return;
  auto *enc = static_cast<SolunarVtZcEncoder *>(handle);
  {
    std::lock_guard<std::mutex> lock(enc->encode_mu);
    {
      std::lock_guard<std::mutex> rlk(enc->ready_mu);
      enc->destroyed = true;
      enc->ready_cv.notify_all();
    }
    if (enc->session) {
      // VTCompressionSessionInvalidate blocks until all in-flight
      // VtZcOutputCallback invocations return, guaranteeing async_user_data
      // is never touched after solunar_vt_zc_destroy completes.
      VTCompressionSessionInvalidate(enc->session);
      CFRelease(enc->session);
      enc->session = nullptr;
    }
    {
      std::lock_guard<std::mutex> rlk(enc->ready_mu);
      enc->async_cb = nullptr;
      enc->async_user_data = nullptr;
    }
    if (enc->last_surface) {
      IOSurfaceDecrementUseCount(enc->last_surface);
      CFRelease(enc->last_surface);
      enc->last_surface = nullptr;
    }
  }
  delete enc;
}
