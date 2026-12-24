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
#include <memory>
#include <mutex>
#include <vector>

extern "C" {
typedef void (*SolunarVtZcCallback)(const uint8_t *data, int len, int64_t pts,
                                    int key, void *user_data);

void *solunar_vt_zc_create(int is_hevc, int width, int height, int fps, int gop,
                           int kbs, int is_10bit, int is_hdr10, int is_p3);
int solunar_vt_zc_encode_iosurface(void *handle, void *iosurface,
                                   int64_t pts_ms, int force_keyframe,
                                   SolunarVtZcCallback cb, void *user_data);
int solunar_vt_zc_set_bitrate(void *handle, int kbs);
void solunar_vt_zc_destroy(void *handle);
}

namespace {

static const uint8_t kAnnexBStartCode[4] = {0x00, 0x00, 0x00, 0x01};

struct VtZcFrameSink {
  int64_t pts_ms = 0;
  std::mutex mu;
  std::condition_variable cv;
  std::vector<uint8_t> out_buf;
  bool is_keyframe = false;
  bool encoded = false;
  bool done = false;
  bool abandoned = false;
  OSStatus status = noErr;
};

struct SolunarVtZcEncoder {
  VTCompressionSessionRef session = nullptr;
  bool is_hevc = true;
  int width = 0;
  int height = 0;
  int fps = 60;
  int kbs = 8000;
  bool force_complete_frames = false;
  int consecutive_timeouts = 0;
  IOSurfaceRef last_surface = nullptr;
  std::mutex cb_mu;
  std::vector<uint8_t> raw_buf;
  std::mutex encode_mu;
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

static void SetDataRateLimits(VTCompressionSessionRef session, int kbs) {
  if (kbs <= 0) return;
  // Allow 1.5x burst headroom over average bitrate per 1-second window.
  int64_t bytes_per_sec =
      (std::max)(static_cast<int64_t>(kbs) * 1000LL * 3LL / 16LL, 50000LL);
  double window_sec = 1.0;
  CFNumberRef bytes_num =
      CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt64Type, &bytes_per_sec);
  CFNumberRef sec_num =
      CFNumberCreate(kCFAllocatorDefault, kCFNumberDoubleType, &window_sec);
  if (bytes_num && sec_num) {
    const void *values[2] = {bytes_num, sec_num};
    CFArrayRef limits = CFArrayCreate(kCFAllocatorDefault, values, 2,
                                      &kCFTypeArrayCallBacks);
    if (limits) {
      VTSessionSetProperty(session, kVTCompressionPropertyKey_DataRateLimits,
                           limits);
      CFRelease(limits);
    }
  }
  if (bytes_num) CFRelease(bytes_num);
  if (sec_num) CFRelease(sec_num);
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
  (void)infoFlags;
  std::unique_ptr<std::shared_ptr<VtZcFrameSink>> holder(
      static_cast<std::shared_ptr<VtZcFrameSink> *>(sourceFrameRefCon));
  auto *enc = static_cast<SolunarVtZcEncoder *>(outputCallbackRefCon);
  if (!holder || !(*holder)) return;
  auto sink = *holder;

  std::lock_guard<std::mutex> lk(sink->mu);
  if (sink->abandoned || !enc) {
    sink->done = true;
    sink->cv.notify_one();
    return;
  }

  if (status != noErr) {
    sink->status = status;
    sink->done = true;
    sink->cv.notify_one();
    return;
  }
  if (!sampleBuffer || !CMSampleBufferDataIsReady(sampleBuffer)) {
    sink->done = true;
    sink->cv.notify_one();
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
    sink->done = true;
    sink->cv.notify_one();
    return;
  }

  size_t total_len = CMBlockBufferGetDataLength(block_buf);
  if (total_len == 0) {
    sink->done = true;
    sink->cv.notify_one();
    return;
  }

  std::lock_guard<std::mutex> cb_lk(enc->cb_mu);
  const uint8_t *src = nullptr;
  if (CMBlockBufferIsRangeContiguous(block_buf, 0, total_len)) {
    char *data_ptr = nullptr;
    size_t length_at_offset = 0;
    if (CMBlockBufferGetDataPointer(block_buf, 0, &length_at_offset, nullptr,
                                    &data_ptr) != kCMBlockBufferNoErr ||
        !data_ptr || length_at_offset < total_len) {
      sink->done = true;
      sink->cv.notify_one();
      return;
    }
    src = reinterpret_cast<const uint8_t *>(data_ptr);
  } else {
    enc->raw_buf.resize(total_len);
    if (CMBlockBufferCopyDataBytes(block_buf, 0, total_len,
                                   enc->raw_buf.data()) !=
        kCMBlockBufferNoErr) {
      sink->done = true;
      sink->cv.notify_one();
      return;
    }
    src = enc->raw_buf.data();
  }

  // Determine NALU length header size (typically 4 bytes for AVCC/HVCC).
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

  auto &out = sink->out_buf;
  out.clear();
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

  sink->is_keyframe = is_keyframe;
  sink->encoded = !out.empty();
  sink->done = true;
  sink->cv.notify_one();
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

  auto create_session = [&](bool enable_low_latency_rc) -> OSStatus {
    CFMutableDictionaryRef spec = CFDictionaryCreateMutable(
        kCFAllocatorDefault, 0, &kCFTypeDictionaryKeyCallBacks,
        &kCFTypeDictionaryValueCallBacks);
    if (!spec) return kVTAllocationFailedErr;
    CFDictionarySetValue(
        spec,
        kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder,
        kCFBooleanTrue);
    CFDictionarySetValue(
        spec,
        kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder,
        kCFBooleanTrue);
    if (enable_low_latency_rc) {
      if (@available(macOS 11.3, *)) {
        CFDictionarySetValue(
            spec, kVTVideoEncoderSpecification_EnableLowLatencyRateControl,
            kCFBooleanTrue);
      }
    }
    OSStatus res = VTCompressionSessionCreate(
        kCFAllocatorDefault, width, height, codec_type, spec,
        nullptr,  // sourceImageBufferAttributes: accept native IOSurface pixel
                  // formats directly
        kCFAllocatorDefault, VtZcOutputCallback, enc, &enc->session);
    CFRelease(spec);
    return res;
  };

  OSStatus st = create_session(true);
  if (st != noErr || !enc->session) {
    enc->session = nullptr;
    st = create_session(false);
  }
  if (st != noErr || !enc->session) {
    delete enc;
    return nullptr;
  }

  // Ultra-low-latency real-time streaming settings per Apple VideoToolbox spec:
  // EnableLowLatencyRateControl + RealTime + AllowFrameReordering=false +
  // MaxFrameDelayCount=0 ensures frame N is emitted immediately without holding
  // it in a compression window (MaxFrameDelayCount=1 allows VT to hold frame N
  // until frame N+1 arrives, which causes per-frame timeout stalls).
  VTSessionSetProperty(enc->session, kVTCompressionPropertyKey_RealTime,
                       kCFBooleanTrue);
  VTSessionSetProperty(enc->session,
                       kVTCompressionPropertyKey_AllowFrameReordering,
                       kCFBooleanFalse);
  SetCfIntProperty(enc->session, kVTCompressionPropertyKey_MaxFrameDelayCount,
                   0);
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
  SetDataRateLimits(enc->session, enc->kbs);

  // Profile level: Main10 for 10-bit HEVC, Main for 8-bit HEVC, High for H.264.
  if (enc->is_hevc) {
    VTSessionSetProperty(
        enc->session, kVTCompressionPropertyKey_ProfileLevel,
        is_10bit ? kVTProfileLevel_HEVC_Main10_AutoLevel
                 : kVTProfileLevel_HEVC_Main_AutoLevel);
  } else {
    VTSessionSetProperty(enc->session, kVTCompressionPropertyKey_ProfileLevel,
                         kVTProfileLevel_H264_High_AutoLevel);
  }

  // Colorimetry VUI tags matching SCK capture color space.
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

  auto sink = std::make_shared<VtZcFrameSink>();
  sink->pts_ms = pts_ms;
  auto *holder = new std::shared_ptr<VtZcFrameSink>(sink);

  CMTime pts = CMTimeMake(pts_ms, 1000);
  VTEncodeInfoFlags info_flags = 0;
  OSStatus st = VTCompressionSessionEncodeFrame(
      enc->session, pixel_buf, pts, kCMTimeInvalid, frame_props, holder,
      &info_flags);

  if (frame_props) CFRelease(frame_props);
  CFRelease(pixel_buf);

  if (st != noErr) {
    delete holder;
    return static_cast<int>(st);
  }

  // With EnableLowLatencyRateControl + MaxFrameDelayCount=0, Apple Media Engine
  // emits frame N immediately (typically 2-5ms) without needing CompleteFrames.
  // If an encoder ignores MaxFrameDelayCount=0 and buffers, fall back after
  // 12ms and latch force_complete_frames after 3 consecutive timeouts so we
  // never stall in a timeout loop.
  std::unique_lock<std::mutex> lk(sink->mu);
  if (!sink->done) {
    if (enc->force_complete_frames) {
      lk.unlock();
      OSStatus flush_st = VTCompressionSessionCompleteFrames(enc->session, pts);
      lk.lock();
      if (!sink->done) {
        sink->abandoned = true;
        return (flush_st != noErr) ? static_cast<int>(flush_st) : -4;
      }
    } else {
      sink->cv.wait_for(lk, std::chrono::milliseconds(12),
                        [&]() { return sink->done; });
      if (sink->done) {
        enc->consecutive_timeouts = 0;
      } else {
        enc->consecutive_timeouts++;
        if (enc->consecutive_timeouts >= 3) {
          enc->force_complete_frames = true;
        }
        lk.unlock();
        OSStatus flush_st =
            VTCompressionSessionCompleteFrames(enc->session, pts);
        lk.lock();
        if (!sink->done) {
          sink->abandoned = true;
          return (flush_st != noErr) ? static_cast<int>(flush_st) : -4;
        }
      }
    }
  }
  if (sink->status != noErr) {
    return static_cast<int>(sink->status);
  }
  if (!sink->encoded || sink->out_buf.empty()) {
    return -4;
  }

  cb(sink->out_buf.data(), static_cast<int>(sink->out_buf.size()), sink->pts_ms,
     sink->is_keyframe ? 1 : 0, user_data);
  return 0;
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
  SetDataRateLimits(enc->session, kbs);
  return ok ? 0 : -1;
}

extern "C" void solunar_vt_zc_destroy(void *handle) {
  if (!handle) return;
  auto *enc = static_cast<SolunarVtZcEncoder *>(handle);
  {
    std::lock_guard<std::mutex> lock(enc->encode_mu);
    if (enc->session) {
      VTCompressionSessionInvalidate(enc->session);
      CFRelease(enc->session);
      enc->session = nullptr;
    }
    if (enc->last_surface) {
      IOSurfaceDecrementUseCount(enc->last_surface);
      CFRelease(enc->last_surface);
      enc->last_surface = nullptr;
    }
  }
  delete enc;
}
