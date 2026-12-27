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
// Allow up to 6 frames in flight so Apple Media Engine's multi-stage pipeline
// runs at full 120-240 fps without per-frame blocking stalls (matching FFmpeg
// hevc_videotoolbox async throughput while staying zero-copy).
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
  int kbs = 8000;
  int vbv_window_ms = 0;
  int min_qp = -1;
  int max_qp = -1;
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
  enc->kbs = (kbs > 0) ? kbs : 8000;

  CMVideoCodecType codec_type =
      enc->is_hevc ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264;

  // Match FFmpeg hevc_videotoolbox's hardware session specification (without
  // EnableLowLatencyRateControl, which serializes rate control on Apple
  // Silicon and caps 3024x1964 10-bit HEVC to ~60fps / 16ms per frame).
  CFMutableDictionaryRef spec = CFDictionaryCreateMutable(
      kCFAllocatorDefault, 0, &kCFTypeDictionaryKeyCallBacks,
      &kCFTypeDictionaryValueCallBacks);
  if (!spec) {
    delete enc;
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
  OSStatus st = VTCompressionSessionCreate(
      kCFAllocatorDefault, width, height, codec_type, spec,
      nullptr,  // Accept native IOSurface pixel formats directly (zero-copy)
      kCFAllocatorDefault, VtZcOutputCallback, enc, &enc->session);
  CFRelease(spec);
  if (st != noErr || !enc->session) {
    delete enc;
    return nullptr;
  }

  // Pipelined real-time encoding matching FFmpeg hevc_videotoolbox throughput:
  // - RealTime=true + AllowFrameReordering=false + PrioritizeEncodingSpeedOverQuality=true
  // - Leave MaxFrameDelayCount unset so Apple Media Engine pipelines 2-3 frames
  //   concurrently (120-240 fps throughput) instead of draining per frame (~20ms).
  // - Use AverageBitRate without hard DataRateLimits so keyframe bursts at low
  //   initial bitrates never trigger kVTEncodeInfo_FrameDropped.
  VTSessionSetProperty(enc->session, kVTCompressionPropertyKey_RealTime,
                       kCFBooleanTrue);
  VTSessionSetProperty(enc->session,
                       kVTCompressionPropertyKey_AllowFrameReordering,
                       kCFBooleanFalse);
  if (@available(macOS 11.0, *)) {
    VTSessionSetProperty(
        enc->session,
        kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality,
        kCFBooleanTrue);
  }
  SetCfIntProperty(enc->session, kVTCompressionPropertyKey_ExpectedFrameRate,
                   enc->fps);
  if (gop > 0 && gop < 60000) {
    SetCfIntProperty(enc->session, kVTCompressionPropertyKey_MaxKeyFrameInterval,
                     gop);
  }
  SetCfIntProperty(enc->session, kVTCompressionPropertyKey_AverageBitRate,
                   enc->kbs * 1000);

  if (enc->is_hevc) {
    VTSessionSetProperty(
        enc->session, kVTCompressionPropertyKey_ProfileLevel,
        is_10bit ? kVTProfileLevel_HEVC_Main10_AutoLevel
                 : kVTProfileLevel_HEVC_Main_AutoLevel);
  } else {
    VTSessionSetProperty(enc->session, kVTCompressionPropertyKey_ProfileLevel,
                         kVTProfileLevel_H264_High_AutoLevel);
  }

  if (is_hdr10) {
    VTSessionSetProperty(enc->session, kVTCompressionPropertyKey_ColorPrimaries,
                         kCVImageBufferColorPrimaries_ITU_R_2020);
    VTSessionSetProperty(enc->session,
                         kVTCompressionPropertyKey_TransferFunction,
                         kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ);
    VTSessionSetProperty(enc->session, kVTCompressionPropertyKey_YCbCrMatrix,
                         kCVImageBufferYCbCrMatrix_ITU_R_2020);
  } else if (is_p3) {
    VTSessionSetProperty(enc->session, kVTCompressionPropertyKey_ColorPrimaries,
                         kCVImageBufferColorPrimaries_P3_D65);
    VTSessionSetProperty(enc->session,
                         kVTCompressionPropertyKey_TransferFunction,
                         kCVImageBufferTransferFunction_ITU_R_709_2);
    VTSessionSetProperty(enc->session, kVTCompressionPropertyKey_YCbCrMatrix,
                         kCVImageBufferYCbCrMatrix_ITU_R_709_2);
  } else {
    VTSessionSetProperty(enc->session, kVTCompressionPropertyKey_ColorPrimaries,
                         kCVImageBufferColorPrimaries_ITU_R_709_2);
    VTSessionSetProperty(enc->session,
                         kVTCompressionPropertyKey_TransferFunction,
                         kCVImageBufferTransferFunction_ITU_R_709_2);
    VTSessionSetProperty(enc->session, kVTCompressionPropertyKey_YCbCrMatrix,
                         kCVImageBufferYCbCrMatrix_ITU_R_709_2);
  }

  st = VTCompressionSessionPrepareToEncodeFrames(enc->session);
  if (st != noErr) {
    VTCompressionSessionInvalidate(enc->session);
    CFRelease(enc->session);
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
    ok &= SetCfIntProperty(enc->session,
                           kVTCompressionPropertyKey_AverageBitRate,
                           avg_kbs * 1000);
  }
  if (fps > 0 && fps <= 480) {
    enc->fps = fps;
    ok &= SetCfIntProperty(enc->session,
                           kVTCompressionPropertyKey_ExpectedFrameRate, fps);
  }
  if (vbv_window_ms >= 0) {
    enc->vbv_window_ms = vbv_window_ms;
  }

  // Apply Solunar-Phase 2.0 QP bounds using the cross-vendor sentinel contract:
  //   -1 = unchanged, -2 = disable bound, 0..51 = explicit QP bound.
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
  if (next_max_qp != enc->max_qp) {
    if (@available(macOS 12.0, *)) {
      int vt_max_qp = (next_max_qp >= 0) ? next_max_qp : 51;
      SetCfIntProperty(enc->session,
                       kVTCompressionPropertyKey_MaxAllowedFrameQP, vt_max_qp);
    }
    enc->max_qp = next_max_qp;
  }
  if (next_min_qp != enc->min_qp) {
    if (@available(macOS 13.0, *)) {
      int vt_min_qp = (next_min_qp >= 0) ? next_min_qp : 0;
      SetCfIntProperty(enc->session,
                       kVTCompressionPropertyKey_MinAllowedFrameQP, vt_min_qp);
    }
    enc->min_qp = next_min_qp;
  }

  // Tighten DataRateLimits [bytes_in_window, window_sec] proportionally to
  // Solunar-Phase 2.0 vbv_window_ms so Gaming mode (6-16 ms VBV) uses a
  // 100-128 ms sliding cap with 1.20x-1.35x peak headroom instead of a loose
  // 1.0 s window, eliminating bitrate overshoot swings while keeping enough
  // headroom for IDR keyframes to avoid kVTEncodeInfo_FrameDropped.
  if (enc->kbs > 0 && (avg_kbs > 0 || peak_kbs > 0 || vbv_window_ms >= 0)) {
    int eff_vbv = enc->vbv_window_ms;
    double window_sec =
        (eff_vbv > 0)
            ? std::clamp(static_cast<double>(eff_vbv) * 0.008, 0.10, 0.50)
            : 0.25;
    int safe_peak_kbs = 0;
    if (eff_vbv > 0 && eff_vbv <= 20) {
      int min_peak = (enc->kbs * 120) / 100;
      int max_peak = (enc->kbs * 135) / 100;
      safe_peak_kbs =
          (peak_kbs > 0) ? std::clamp(peak_kbs, min_peak, max_peak) : max_peak;
    } else {
      int min_peak = (enc->kbs * 135) / 100;
      int max_peak = (enc->kbs * 175) / 100;
      safe_peak_kbs =
          (peak_kbs > 0) ? std::clamp(peak_kbs, min_peak, max_peak) : min_peak;
    }
    double bytes_in_window =
        static_cast<double>(safe_peak_kbs) * 125.0 * window_sec;
    CFNumberRef limit_bytes = CFNumberCreate(
        kCFAllocatorDefault, kCFNumberDoubleType, &bytes_in_window);
    CFNumberRef limit_secs =
        CFNumberCreate(kCFAllocatorDefault, kCFNumberDoubleType, &window_sec);
    if (limit_bytes && limit_secs) {
      const void *vals[2] = {limit_bytes, limit_secs};
      CFArrayRef limits = CFArrayCreate(kCFAllocatorDefault, vals, 2,
                                        &kCFTypeArrayCallBacks);
      if (limits) {
        VTSessionSetProperty(enc->session,
                             kVTCompressionPropertyKey_DataRateLimits, limits);
        CFRelease(limits);
      }
    }
    if (limit_bytes) CFRelease(limit_bytes);
    if (limit_secs) CFRelease(limit_secs);
  }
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
