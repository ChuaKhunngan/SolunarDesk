// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 SolunarDesk Contributors (ChuaKhunngan/SolunarDesk)

#import <CoreFoundation/CoreFoundation.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <IOSurface/IOSurface.h>
#import <VideoToolbox/VideoToolbox.h>

#include <algorithm>
#include <atomic>
#include <chrono>
#include <condition_variable>
#include <cstdint>
#include <cstring>
#include <deque>
#include <mutex>
#include <unordered_map>
#include <vector>

extern "C" {
typedef void (*SolunarVtZcCallback)(const uint8_t *data, int len, int64_t pts,
                                    int key, void *user_data);

void *solunar_vt_zc_create(int is_hevc, int width, int height, int fps, int gop,
                           int kbs, int is_10bit, int is_hdr10, int is_p3,
                           int is_444);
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
// Returns 1 if MaxFrameDelayCount=1 low-latency mode is currently active,
// 0 if pipelined mode (MaxFrameDelayCount unset) is active.
int solunar_vt_zc_low_latency_mode(void *handle);
void solunar_vt_zc_destroy(void *handle);
}

namespace {

static const uint8_t kAnnexBStartCode[4] = {0x00, 0x00, 0x00, 0x01};
// Allow up to 6 frames in flight so Apple Media Engine's pipelined encoder
// never hits ready_cv backpressure stalls at 120-240fps.
static constexpr int kMaxInFlightFrames = 6;
static constexpr size_t kMaxReadyQueueFrames = 12;

enum class LowLatencyState {
  Probing,
  LockedLowLatency,
  RelaxedPipelined,
};

static std::mutex g_ll_cache_mu;
static std::unordered_map<uint64_t, bool> g_ll_cache;

static int FpsBucket(int fps) {
  if (fps <= 65) return 60;
  if (fps <= 125) return 120;
  return 240;
}

static uint64_t MakeLowLatencyCacheKey(int width, int height, int fps,
                                       bool is_hevc, bool is_10bit,
                                       bool is_444) {
  uint64_t w = static_cast<uint64_t>(width & 0xFFFF);
  uint64_t h = static_cast<uint64_t>(height & 0xFFFF);
  uint64_t fb = static_cast<uint64_t>(FpsBucket(fps) & 0xFFFF);
  uint64_t flags = (is_hevc ? 1ULL : 0ULL) | (is_10bit ? 2ULL : 0ULL) |
                   (is_444 ? 4ULL : 0ULL);
  return (w << 48) | (h << 32) | (fb << 16) | flags;
}

static int LookupLowLatencyCache(uint64_t key) {
  std::lock_guard<std::mutex> lk(g_ll_cache_mu);
  auto it = g_ll_cache.find(key);
  if (it == g_ll_cache.end()) return -1;
  return it->second ? 1 : 0;
}

static void StoreLowLatencyCache(uint64_t key, bool supported) {
  std::lock_guard<std::mutex> lk(g_ll_cache_mu);
  g_ll_cache[key] = supported;
}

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
  bool is_444 = false;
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
  uint64_t total_emitted_frames = 0;
  std::chrono::steady_clock::time_point last_recreate_time{};
  IOSurfaceRef last_surface = nullptr;

  // Hardware-agnostic closed-loop adaptive MaxFrameDelayCount probe:
  // Starts with MaxFrameDelayCount=1 on uncached (res, fps_bucket, bitdepth)
  // modes and relaxes permanently (process-wide cache) to pipelined mode if
  // silicon cannot sustain >=96% real-time FPS or stalls submit (>2ms avg).
  LowLatencyState ll_state = LowLatencyState::Probing;
  bool use_low_latency = true;
  std::atomic<bool> active_low_latency{false};
  std::chrono::steady_clock::time_point probe_window_start{};
  uint32_t probe_submitted = 0;
  uint64_t probe_submit_us = 0;
  uint64_t probe_emitted_base = 0;
  int guard_consecutive_fails = 0;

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
                                               bool use_low_latency,
                                               bool *out_min_qp_applied) {
  if (out_min_qp_applied) *out_min_qp_applied = false;
  CMVideoCodecType codec_type =
      enc->is_hevc ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264;

  // Match FFmpeg hevc_videotoolbox's hardware session specification (without
  // EnableLowLatencyRateControl, which serializes rate control on Apple
  // Silicon and caps high-res 10-bit HEVC throughput).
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

  // Real-time encoding for callback-driven async push:
  // - RealTime=true + AllowFrameReordering=false + PrioritizeEncodingSpeedOverQuality=true
  // - Adaptive MaxFrameDelayCount: set to 1 when probing/locked in low-latency
  //   mode (~8-14ms encode latency on fast silicon or lower-load modes); leave
  //   unset when relaxed to pipelined mode for full throughput on saturated silicon.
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
  if (use_low_latency) {
    SetCfIntProperty(session, kVTCompressionPropertyKey_MaxFrameDelayCount, 1);
  }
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

  // Hardware-only profile ladder (RequireHardwareAcceleratedVideoEncoder=true,
  // zero software fallback). Steps down chroma/bit-depth within Media Engine.
  std::vector<CFStringRef> profile_ladder;
  if (enc->is_hevc) {
    if (enc->is_444) {
      if (enc->is_10bit) {
        profile_ladder.push_back(CFSTR("HEVC_Main44410_AutoLevel"));
        if (!enc->is_hdr10) {
          profile_ladder.push_back(CFSTR("HEVC_Main444_AutoLevel"));
        }
        profile_ladder.push_back(kVTProfileLevel_HEVC_Main10_AutoLevel);
        if (!enc->is_hdr10) {
          profile_ladder.push_back(kVTProfileLevel_HEVC_Main_AutoLevel);
        }
      } else {
        profile_ladder.push_back(CFSTR("HEVC_Main444_AutoLevel"));
        profile_ladder.push_back(kVTProfileLevel_HEVC_Main_AutoLevel);
      }
    } else if (enc->is_10bit) {
      profile_ladder.push_back(kVTProfileLevel_HEVC_Main10_AutoLevel);
      if (!enc->is_hdr10) {
        profile_ladder.push_back(kVTProfileLevel_HEVC_Main_AutoLevel);
      }
    } else {
      profile_ladder.push_back(kVTProfileLevel_HEVC_Main_AutoLevel);
    }
  } else {
    profile_ladder.push_back(kVTProfileLevel_H264_High_AutoLevel);
  }

  OSStatus prep_st = -1;
  for (CFStringRef profile : profile_ladder) {
    OSStatus set_st = VTSessionSetProperty(
        session, kVTCompressionPropertyKey_ProfileLevel, profile);
    if (set_st != noErr) {
      continue;
    }
    prep_st = VTCompressionSessionPrepareToEncodeFrames(session);
    if (prep_st == noErr) {
      break;
    }
  }
  if (prep_st != noErr) {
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
      enc->total_emitted_frames++;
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

static bool RecreateSessionLocked(SolunarVtZcEncoder *enc, int target_min_qp,
                                  bool target_low_latency) {
  bool qp_applied = false;
  VTCompressionSessionRef new_session =
      CreateVtSession(enc, target_min_qp, target_low_latency, &qp_applied);
  if (!new_session) {
    if (target_min_qp >= 0 && target_min_qp != enc->applied_min_qp) {
      // Hardware/codec rejected MinAllowedFrameQP at Prepare time; disable
      // future attempts and keep the existing session running.
      enc->min_qp_supported = false;
    }
    return false;
  }

  VTCompressionSessionRef old_session = enc->session;
  // Flush all in-flight frames from old_session before invalidating so every
  // submitted frame completes its callback cleanly.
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
  enc->use_low_latency = target_low_latency;
  enc->active_low_latency.store(target_low_latency, std::memory_order_relaxed);
  enc->applied_min_qp =
      (target_min_qp >= 0 && qp_applied) ? target_min_qp : -1;
  enc->applied_avg_kbs = enc->kbs;
  enc->applied_fps = enc->fps;
  enc->applied_limit_bytes = 0.0;
  enc->applied_window_sec = 0.0;
  enc->last_recreate_time = std::chrono::steady_clock::now();
  enc->probe_window_start = std::chrono::steady_clock::time_point{};
  enc->probe_submitted = 0;
  enc->probe_submit_us = 0;
  enc->probe_emitted_base = 0;
  enc->guard_consecutive_fails = 0;
  return true;
}

static void EvaluateLowLatencyProbeLocked(SolunarVtZcEncoder *enc,
                                          bool has_emitted,
                                          uint64_t emitted_now,
                                          uint64_t submit_us) {
  if (!enc->use_low_latency ||
      enc->ll_state == LowLatencyState::RelaxedPipelined || !has_emitted) {
    return;
  }

  auto now = std::chrono::steady_clock::now();
  if (enc->probe_window_start == std::chrono::steady_clock::time_point{}) {
    enc->probe_window_start = now;
    enc->probe_submitted = 1;
    enc->probe_submit_us = submit_us;
    enc->probe_emitted_base = emitted_now;
    return;
  }

  enc->probe_submitted++;
  enc->probe_submit_us += submit_us;

  int64_t elapsed_ms = std::chrono::duration_cast<std::chrono::milliseconds>(
                           now - enc->probe_window_start)
                           .count();
  if (enc->probe_submitted < 30) {
    return;
  }

  if (enc->ll_state == LowLatencyState::Probing) {
    if (elapsed_ms < 1000) return;

    double elapsed_sec = static_cast<double>(elapsed_ms) / 1000.0;
    double submit_fps = static_cast<double>(enc->probe_submitted) / elapsed_sec;
    uint64_t emitted_delta = (emitted_now >= enc->probe_emitted_base)
                                 ? (emitted_now - enc->probe_emitted_base)
                                 : 0;
    double actual_fps = static_cast<double>(emitted_delta) / elapsed_sec;
    uint64_t avg_submit_us = enc->probe_submit_us / enc->probe_submitted;
    bool active_stream =
        (submit_fps >= static_cast<double>(enc->fps) * 0.85);

    if (active_stream &&
        (actual_fps < static_cast<double>(enc->fps) * 0.96 ||
         avg_submit_us > 2000)) {
      uint64_t key = MakeLowLatencyCacheKey(enc->width, enc->height, enc->fps,
                                            enc->is_hevc, enc->is_10bit,
                                            enc->is_444);
      StoreLowLatencyCache(key, false);
      enc->ll_state = LowLatencyState::RelaxedPipelined;
      RecreateSessionLocked(enc, enc->applied_min_qp, false);
      return;
    }

    if (elapsed_ms >= 2500) {
      if (active_stream) {
        uint64_t key = MakeLowLatencyCacheKey(enc->width, enc->height, enc->fps,
                                              enc->is_hevc, enc->is_10bit,
                                              enc->is_444);
        StoreLowLatencyCache(key, true);
        enc->ll_state = LowLatencyState::LockedLowLatency;
      }
      enc->probe_window_start = now;
      enc->probe_submitted = 0;
      enc->probe_submit_us = 0;
      enc->probe_emitted_base = emitted_now;
      enc->guard_consecutive_fails = 0;
    }
  } else if (enc->ll_state == LowLatencyState::LockedLowLatency) {
    if (elapsed_ms < 2000) return;

    double elapsed_sec = static_cast<double>(elapsed_ms) / 1000.0;
    double submit_fps = static_cast<double>(enc->probe_submitted) / elapsed_sec;
    uint64_t emitted_delta = (emitted_now >= enc->probe_emitted_base)
                                 ? (emitted_now - enc->probe_emitted_base)
                                 : 0;
    double actual_fps = static_cast<double>(emitted_delta) / elapsed_sec;
    uint64_t avg_submit_us = enc->probe_submit_us / enc->probe_submitted;
    bool active_stream =
        (submit_fps >= static_cast<double>(enc->fps) * 0.85);

    if (active_stream) {
      if (actual_fps < static_cast<double>(enc->fps) * 0.94 ||
          avg_submit_us > 2500) {
        enc->guard_consecutive_fails++;
        if (enc->guard_consecutive_fails >= 2) {
          uint64_t key = MakeLowLatencyCacheKey(enc->width, enc->height,
                                                enc->fps, enc->is_hevc,
                                                enc->is_10bit, enc->is_444);
          StoreLowLatencyCache(key, false);
          enc->ll_state = LowLatencyState::RelaxedPipelined;
          RecreateSessionLocked(enc, enc->applied_min_qp, false);
          return;
        }
      } else {
        enc->guard_consecutive_fails = 0;
      }
    }

    enc->probe_window_start = now;
    enc->probe_submitted = 0;
    enc->probe_submit_us = 0;
    enc->probe_emitted_base = emitted_now;
  }
}

}  // namespace

extern "C" void *solunar_vt_zc_create(int is_hevc, int width, int height,
                                      int fps, int gop, int kbs, int is_10bit,
                                      int is_hdr10, int is_p3, int is_444) {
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
  enc->is_444 = (is_444 != 0);

  uint64_t cache_key = MakeLowLatencyCacheKey(enc->width, enc->height, enc->fps,
                                              enc->is_hevc, enc->is_10bit,
                                              enc->is_444);
  int cached = LookupLowLatencyCache(cache_key);
  if (cached == 0) {
    enc->ll_state = LowLatencyState::RelaxedPipelined;
    enc->use_low_latency = false;
  } else if (cached == 1) {
    enc->ll_state = LowLatencyState::LockedLowLatency;
    enc->use_low_latency = true;
  } else {
    enc->ll_state = LowLatencyState::Probing;
    enc->use_low_latency = true;
  }
  enc->active_low_latency.store(enc->use_low_latency,
                                std::memory_order_relaxed);

  enc->session = CreateVtSession(enc, -1, enc->use_low_latency, nullptr);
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

  auto t_submit_start = std::chrono::steady_clock::now();

  // Bounded async pipeline backpressure: keep up to kMaxInFlightFrames (6)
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

  uint64_t submit_us = static_cast<uint64_t>(
      std::chrono::duration_cast<std::chrono::microseconds>(
          std::chrono::steady_clock::now() - t_submit_start)
          .count());

  if (st != noErr) {
    std::lock_guard<std::mutex> lk(enc->ready_mu);
    if (enc->in_flight > 0) enc->in_flight--;
    return static_cast<int>(st);
  }

  // Callback-driven push mode: completed packets are delivered directly from
  // VtZcOutputCallback without waiting for the next capture tick.
  bool push_mode = false;
  bool has_emitted = false;
  uint64_t emitted_now = 0;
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
    has_emitted = enc->has_emitted_frame;
    emitted_now = enc->total_emitted_frames;
    err = enc->last_error;
    enc->last_error = noErr;
  }

  // Evaluate closed-loop MaxFrameDelayCount=1 probe/guard. If silicon stalls
  // or drops below real-time throughput, cleanly relaxes to pipelined mode and
  // caches the result process-wide for this (res, fps_bucket, codec, bitdepth).
  EvaluateLowLatencyProbeLocked(enc, has_emitted, emitted_now, submit_us);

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

  int prev_fps_bucket = FpsBucket(enc->fps);
  if (fps > 0 && fps <= 480 && fps != enc->applied_fps) {
    enc->fps = fps;
    if (SetCfIntProperty(enc->session,
                         kVTCompressionPropertyKey_ExpectedFrameRate, fps)) {
      enc->applied_fps = fps;
    } else {
      ok = false;
    }
  }
  int new_fps_bucket = FpsBucket(enc->fps);
  bool need_ll_recreate = false;
  bool target_low_latency = enc->use_low_latency;
  if (new_fps_bucket != prev_fps_bucket) {
    uint64_t key = MakeLowLatencyCacheKey(enc->width, enc->height, enc->fps,
                                          enc->is_hevc, enc->is_10bit,
                                          enc->is_444);
    int cached = LookupLowLatencyCache(key);
    if (cached == 0) {
      enc->ll_state = LowLatencyState::RelaxedPipelined;
      target_low_latency = false;
    } else if (cached == 1) {
      enc->ll_state = LowLatencyState::LockedLowLatency;
      target_low_latency = true;
    } else {
      enc->ll_state = LowLatencyState::Probing;
      target_low_latency = true;
    }
    enc->probe_window_start = std::chrono::steady_clock::time_point{};
    enc->probe_submitted = 0;
    enc->probe_submit_us = 0;
    enc->probe_emitted_base = 0;
    enc->guard_consecutive_fails = 0;
    if (target_low_latency != enc->use_low_latency) {
      need_ll_recreate = true;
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

  // Recreate VTCompressionSession when the scene QP floor changes:
  // - Immediately before Frame 0 of the initial session (never recreated yet),
  //   so the stream starts with the active scene's MinAllowedFrameQP.
  // - Mid-stream: only on major scene-level changes (|delta| >= 4 or
  //   enable/disable toggle) with a strict >= 5s cooldown that cannot be
  //   bypassed by !emitted after RecreateSessionLocked resets has_emitted_frame.
  // - Or immediately when fps_bucket switches between low-latency and pipelined.
  const bool never_recreated =
      (enc->last_recreate_time == std::chrono::steady_clock::time_point{});
  const bool initial_qp_setup = (!emitted && never_recreated);
  const bool significant_qp_change =
      (next_min_qp < 0) != (enc->applied_min_qp < 0) ||
      std::abs(next_min_qp - enc->applied_min_qp) >= 4;
  bool need_qp_recreate =
      enc->min_qp_supported && next_min_qp != enc->applied_min_qp &&
      (initial_qp_setup || significant_qp_change);
  if (need_qp_recreate || need_ll_recreate) {
    auto now = std::chrono::steady_clock::now();
    bool cooldown_ok =
        need_ll_recreate || never_recreated ||
        std::chrono::duration_cast<std::chrono::milliseconds>(
            now - enc->last_recreate_time)
                .count() >= 5000;
    if (cooldown_ok) {
      int target_qp = enc->min_qp_supported ? next_min_qp : enc->applied_min_qp;
      if (RecreateSessionLocked(enc, target_qp, target_low_latency)) {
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

extern "C" int solunar_vt_zc_low_latency_mode(void *handle) {
  if (!handle) return 0;
  auto *enc = static_cast<SolunarVtZcEncoder *>(handle);
  return enc->active_low_latency.load(std::memory_order_relaxed) ? 1 : 0;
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
