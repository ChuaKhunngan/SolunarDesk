// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 SolunarDesk Contributors (ChuaKhunngan/SolunarDesk)

#import <CoreFoundation/CoreFoundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <VideoToolbox/VideoToolbox.h>

#include <cstdint>
#include <cstdio>
#include <cstring>
#include <string>
#include <vector>

namespace gol {
void error(const std::string &message);
void warn(const std::string &message);
void info(const std::string &message);
void debug(const std::string &message);
}  // namespace gol

extern "C" {
// Matches RamDecodeCallback in ffmpeg_ram_decode.cpp / decode.rs so downstream
// rendering, pacing, and canvas layers remain 100% decoupled from the decoder.
typedef void (*SolunarVtZcDecCallback)(const void *obj, int width, int height,
                                       int pixfmt, int linesize[8],
                                       uint8_t *data[8], int key);

void *solunar_vt_zc_dec_create(int is_hevc, SolunarVtZcDecCallback cb);
// Returns 0 on success (frame emitted or parameter-set-only packet accepted),
// < 0 on error (e.g. missing parameter sets before first keyframe or VT error).
int solunar_vt_zc_dec_decode(void *handle, const uint8_t *data, int length,
                             const void *obj);
void solunar_vt_zc_dec_destroy(void *handle);
}

namespace {

static constexpr int kPixFmtVideoToolboxCv = 1000;
static constexpr int kPixFmtVideoToolboxCv444 = 1001;

struct NalView {
  const uint8_t *data;
  size_t size;
};

static inline void LogInfo(const std::string &msg) {
  try {
    gol::info("[VT_ZC_DEC] " + msg);
  } catch (...) {
  }
}

static inline void LogWarn(const std::string &msg) {
  try {
    gol::warn("[VT_ZC_DEC] " + msg);
  } catch (...) {
  }
}

static inline void LogError(const std::string &msg) {
  try {
    gol::error("[VT_ZC_DEC] " + msg);
  } catch (...) {
  }
}

// Hardware-agnostic Annex-B start-code scanner (supports both 3-byte 00 00 01
// and 4-byte 00 00 00 01 start codes, multiple slices, SEI, and AUD).
static void ParseAnnexBNals(const uint8_t *buf, size_t len,
                            std::vector<NalView> &out) {
  out.clear();
  if (!buf || len < 4) return;

  size_t i = 0;
  auto find_start_code = [&](size_t from, size_t &sc_pos,
                             size_t &sc_len) -> bool {
    for (size_t p = from; p + 2 < len; ++p) {
      if (buf[p] == 0x00 && buf[p + 1] == 0x00) {
        if (buf[p + 2] == 0x01) {
          if (p > from && buf[p - 1] == 0x00) {
            sc_pos = p - 1;
            sc_len = 4;
          } else {
            sc_pos = p;
            sc_len = 3;
          }
          return true;
        }
        if (p + 3 < len && buf[p + 2] == 0x00 && buf[p + 3] == 0x01) {
          sc_pos = p;
          sc_len = 4;
          return true;
        }
      }
    }
    return false;
  };

  size_t sc_pos = 0;
  size_t sc_len = 0;
  if (!find_start_code(0, sc_pos, sc_len)) {
    return;
  }
  i = sc_pos + sc_len;

  while (i < len) {
    size_t next_pos = 0;
    size_t next_len = 0;
    if (find_start_code(i, next_pos, next_len)) {
      size_t nal_len = next_pos - i;
      while (nal_len > 0 && buf[i + nal_len - 1] == 0x00) {
        nal_len--;
      }
      if (nal_len > 0) {
        out.push_back(NalView{buf + i, nal_len});
      }
      i = next_pos + next_len;
    } else {
      size_t nal_len = len - i;
      if (nal_len > 0) {
        out.push_back(NalView{buf + i, nal_len});
      }
      break;
    }
  }
}

static bool ParamSetsEqual(const std::vector<std::vector<uint8_t>> &a,
                           const std::vector<NalView> &b) {
  if (a.size() != b.size()) return false;
  for (size_t i = 0; i < a.size(); ++i) {
    if (a[i].size() != b[i].size) return false;
    if (!a[i].empty() &&
        std::memcmp(a[i].data(), b[i].data, a[i].size()) != 0) {
      return false;
    }
  }
  return true;
}

static void CopyParamSets(std::vector<std::vector<uint8_t>> &dst,
                          const std::vector<NalView> &src) {
  dst.clear();
  dst.reserve(src.size());
  for (const auto &v : src) {
    dst.emplace_back(v.data, v.data + v.size);
  }
}

struct SolunarVtZcDecoder {
  bool is_hevc = true;
  SolunarVtZcDecCallback callback = nullptr;

  CMVideoFormatDescriptionRef fmt_desc = nullptr;
  VTDecompressionSessionRef session = nullptr;
  bool hw_accel_active = false;

  std::vector<std::vector<uint8_t>> cached_vps;
  std::vector<std::vector<uint8_t>> cached_sps;
  std::vector<std::vector<uint8_t>> cached_pps;

  // Fallback converter only for non-standard pixel formats not natively
  // sampled by the Metal pipeline.
  VTPixelTransferSessionRef vt_transfer_session = nullptr;
  CVPixelBufferPoolRef vt_bgra_pool = nullptr;
  int vt_pool_width = 0;
  int vt_pool_height = 0;

  uint32_t last_logged_cv_fmt = 0;
  int last_logged_w = 0;
  int last_logged_h = 0;

  // Reused scratch buffers to avoid per-frame allocations.
  std::vector<NalView> nals;
  std::vector<NalView> pkt_vps;
  std::vector<NalView> pkt_sps;
  std::vector<NalView> pkt_pps;
  std::vector<uint8_t> avcc_buf;

  // Per-call synchronous callback state.
  const void *current_obj = nullptr;
  int current_key = 0;
  bool frame_emitted = false;
  OSStatus callback_status = noErr;

  ~SolunarVtZcDecoder() {
    DestroySession();
    if (fmt_desc) {
      CFRelease(fmt_desc);
      fmt_desc = nullptr;
    }
    if (vt_transfer_session) {
      VTPixelTransferSessionInvalidate(vt_transfer_session);
      CFRelease(vt_transfer_session);
      vt_transfer_session = nullptr;
    }
    if (vt_bgra_pool) {
      CVPixelBufferPoolRelease(vt_bgra_pool);
      vt_bgra_pool = nullptr;
    }
  }

  void DestroySession() {
    if (session) {
      VTDecompressionSessionInvalidate(session);
      CFRelease(session);
      session = nullptr;
    }
    hw_accel_active = false;
  }

  CVPixelBufferRef ConvertCvToBgra(CVPixelBufferRef src, int width,
                                   int height) {
    if (!src || width <= 0 || height <= 0) return nullptr;
    if (!vt_transfer_session) {
      OSStatus st = VTPixelTransferSessionCreate(kCFAllocatorDefault,
                                                 &vt_transfer_session);
      if (st != noErr || !vt_transfer_session) {
        LogError("VTPixelTransferSessionCreate failed: " +
                 std::to_string(static_cast<int>(st)));
        vt_transfer_session = nullptr;
        return nullptr;
      }
    }
    if (!vt_bgra_pool || vt_pool_width != width || vt_pool_height != height) {
      if (vt_bgra_pool) {
        CVPixelBufferPoolRelease(vt_bgra_pool);
        vt_bgra_pool = nullptr;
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
          kCFAllocatorDefault, nullptr, nullptr, 0,
          &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
      const void *keys[] = {
          kCVPixelBufferPixelFormatTypeKey,
          kCVPixelBufferWidthKey,
          kCVPixelBufferHeightKey,
          kCVPixelBufferMetalCompatibilityKey,
          kCVPixelBufferIOSurfacePropertiesKey,
      };
      const void *vals[] = {cf_fmt, cf_w, cf_h, kCFBooleanTrue, io_props};
      CFDictionaryRef pb_attrs = CFDictionaryCreate(
          kCFAllocatorDefault, keys, vals, 5, &kCFTypeDictionaryKeyCallBacks,
          &kCFTypeDictionaryValueCallBacks);
      CVReturn pool_ret = CVPixelBufferPoolCreate(kCFAllocatorDefault, nullptr,
                                                  pb_attrs, &vt_bgra_pool);
      CFRelease(pb_attrs);
      CFRelease(io_props);
      CFRelease(cf_fmt);
      CFRelease(cf_h);
      CFRelease(cf_w);
      if (pool_ret != kCVReturnSuccess || !vt_bgra_pool) {
        LogError("CVPixelBufferPoolCreate(32BGRA) failed: " +
                 std::to_string(static_cast<int>(pool_ret)));
        vt_bgra_pool = nullptr;
        return nullptr;
      }
      vt_pool_width = width;
      vt_pool_height = height;
    }

    CVPixelBufferRef dst = nullptr;
    CVReturn alloc_ret = CVPixelBufferPoolCreatePixelBuffer(
        kCFAllocatorDefault, vt_bgra_pool, &dst);
    if (alloc_ret != kCVReturnSuccess || !dst) {
      return nullptr;
    }

    CFTypeRef src_primaries =
        CVBufferCopyAttachment(src, kCVImageBufferColorPrimariesKey, nullptr);
    bool is_p3 = (src_primaries != nullptr &&
                  CFEqual(src_primaries, kCVImageBufferColorPrimaries_P3_D65));
    if (src_primaries) CFRelease(src_primaries);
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
        VTPixelTransferSessionTransferImage(vt_transfer_session, src, dst);
    if (xfer_ret != noErr) {
      CVPixelBufferRelease(dst);
      return nullptr;
    }
    return dst;
  }

  static void OutputCallback(void *decompressionOutputRefCon,
                             void * /*sourceFrameRefCon*/, OSStatus status,
                             VTDecodeInfoFlags infoFlags,
                             CVImageBufferRef imageBuffer,
                             CMTime /*presentationTimeStamp*/,
                             CMTime /*presentationDuration*/) {
    auto *dec = static_cast<SolunarVtZcDecoder *>(decompressionOutputRefCon);
    if (!dec) return;
    if (status != noErr) {
      dec->callback_status = status;
      return;
    }
    if ((infoFlags & kVTDecodeInfo_FrameDropped) != 0 || !imageBuffer ||
        !dec->callback) {
      return;
    }

    CVPixelBufferRef pb = static_cast<CVPixelBufferRef>(imageBuffer);
    const int width = static_cast<int>(CVPixelBufferGetWidth(pb));
    const int height = static_cast<int>(CVPixelBufferGetHeight(pb));
    const OSType cv_fmt = CVPixelBufferGetPixelFormatType(pb);

    const bool is_native_direct =
        cv_fmt == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ||
        cv_fmt == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange ||
        cv_fmt == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange ||
        cv_fmt == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange ||
        cv_fmt == kCVPixelFormatType_32BGRA;

    const bool is_biplanar_444 =
        cv_fmt == static_cast<OSType>(0x34343476) ||  // '444v'
        cv_fmt == static_cast<OSType>(0x34343466) ||  // '444f'
        cv_fmt == static_cast<OSType>(0x78343434) ||  // 'x444'
        cv_fmt == static_cast<OSType>(0x78663434);    // 'xf44'

    int linesize[8] = {0};
    uint8_t *out_data[8] = {nullptr};

    auto log_format_if_changed = [&](const char *kind) {
      if (dec->last_logged_cv_fmt != static_cast<uint32_t>(cv_fmt) ||
          dec->last_logged_w != width || dec->last_logged_h != height) {
        dec->last_logged_cv_fmt = static_cast<uint32_t>(cv_fmt);
        dec->last_logged_w = width;
        dec->last_logged_h = height;
        char fcc[5] = {static_cast<char>((cv_fmt >> 24) & 0xFF),
                       static_cast<char>((cv_fmt >> 16) & 0xFF),
                       static_cast<char>((cv_fmt >> 8) & 0xFF),
                       static_cast<char>(cv_fmt & 0xFF), '\0'};
        char msg[200];
        snprintf(msg, sizeof(msg),
                 "Native VideoToolbox %s active: %dx%d fourcc='%s' (hw_accel=%d)",
                 kind, width, height, fcc, dec->hw_accel_active ? 1 : 0);
        LogInfo(std::string(msg));
      }
    };

    if (is_native_direct) {
      log_format_if_changed("direct CVPixelBuffer");
      out_data[3] = reinterpret_cast<uint8_t *>(pb);
      dec->frame_emitted = true;
      dec->callback(dec->current_obj, width, height, kPixFmtVideoToolboxCv,
                    linesize, out_data, dec->current_key);
      return;
    }

    if (is_biplanar_444) {
      log_format_if_changed("direct 4:4:4 CVPixelBuffer");
      out_data[3] = reinterpret_cast<uint8_t *>(pb);
      dec->frame_emitted = true;
      dec->callback(dec->current_obj, width, height, kPixFmtVideoToolboxCv444,
                    linesize, out_data, dec->current_key);
      return;
    }

    // Future-proof fallback: convert any unrecognized pixel format via GPU
    // VTPixelTransferSession into an IOSurface-backed 32BGRA buffer.
    CVPixelBufferRef bgra_pb = dec->ConvertCvToBgra(pb, width, height);
    if (bgra_pb) {
      log_format_if_changed("VTPixelTransfer 32BGRA fallback");
      out_data[3] = reinterpret_cast<uint8_t *>(bgra_pb);
      dec->frame_emitted = true;
      dec->callback(dec->current_obj, width, height, kPixFmtVideoToolboxCv444,
                    linesize, out_data, dec->current_key);
      CVPixelBufferRelease(bgra_pb);
    }
  }

  bool RebuildFormatAndSession() {
    CMVideoFormatDescriptionRef new_fmt = nullptr;
    OSStatus st = noErr;

    if (is_hevc) {
      if (cached_vps.empty() || cached_sps.empty() || cached_pps.empty()) {
        return false;
      }
      std::vector<const uint8_t *> ptrs;
      std::vector<size_t> sizes;
      ptrs.reserve(cached_vps.size() + cached_sps.size() + cached_pps.size());
      sizes.reserve(ptrs.capacity());
      for (const auto &v : cached_vps) {
        ptrs.push_back(v.data());
        sizes.push_back(v.size());
      }
      for (const auto &s : cached_sps) {
        ptrs.push_back(s.data());
        sizes.push_back(s.size());
      }
      for (const auto &p : cached_pps) {
        ptrs.push_back(p.data());
        sizes.push_back(p.size());
      }
      st = CMVideoFormatDescriptionCreateFromHEVCParameterSets(
          kCFAllocatorDefault, ptrs.size(), ptrs.data(), sizes.data(), 4,
          nullptr, &new_fmt);
    } else {
      if (cached_sps.empty() || cached_pps.empty()) {
        return false;
      }
      std::vector<const uint8_t *> ptrs;
      std::vector<size_t> sizes;
      ptrs.reserve(cached_sps.size() + cached_pps.size());
      sizes.reserve(ptrs.capacity());
      for (const auto &s : cached_sps) {
        ptrs.push_back(s.data());
        sizes.push_back(s.size());
      }
      for (const auto &p : cached_pps) {
        ptrs.push_back(p.data());
        sizes.push_back(p.size());
      }
      st = CMVideoFormatDescriptionCreateFromH264ParameterSets(
          kCFAllocatorDefault, ptrs.size(), ptrs.data(), sizes.data(), 4,
          &new_fmt);
    }

    if (st != noErr || !new_fmt) {
      LogError("CMVideoFormatDescriptionCreateFromParameterSets failed: " +
               std::to_string(static_cast<int>(st)));
      return false;
    }

    if (fmt_desc) {
      CFRelease(fmt_desc);
    }
    fmt_desc = new_fmt;

    // Avoid tearing down the hardware decompression session on benign PPS/SPS
    // updates (e.g. NVENC dynamic QP/bitrate VUI changes) when VideoToolbox can
    // seamlessly accept the new format description on the live session.
    if (session &&
        VTDecompressionSessionCanAcceptFormatDescription(session, fmt_desc)) {
      return true;
    }

    return CreateSessionFromCurrentFormat();
  }

  bool CreateSessionFromCurrentFormat() {
    if (!fmt_desc) return false;
    DestroySession();

    // Hardware-agnostic decoder specification: enable hardware acceleration on
    // any Apple Silicon (M1-M6+) or Intel Mac, without forcing Require so
    // profiles unsupported by older silicon degrade cleanly inside VideoToolbox.
    CFMutableDictionaryRef dec_spec = CFDictionaryCreateMutable(
        kCFAllocatorDefault, 0, &kCFTypeDictionaryKeyCallBacks,
        &kCFTypeDictionaryValueCallBacks);
    if (!dec_spec) return false;
    CFDictionarySetValue(
        dec_spec,
        kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder,
        kCFBooleanTrue);

    // Provide the full set of uncompressed zero-copy IOSurface pixel formats
    // natively sampled by Metal so VideoToolbox picks the exact matching format
    // for the current bitstream (8/10-bit, 4:2:0/4:4:4, video/full range) and
    // does NOT default to Apple lossless-compressed formats ('&8v0'/'&xv0')
    // which would force a VTPixelTransferSession 32BGRA copy per frame.
    const OSType supported_fmts[] = {
        kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,  // '420v'
        kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,   // '420f'
        kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, // 'x420'
        kCVPixelFormatType_420YpCbCr10BiPlanarFullRange,  // 'xf20'
        static_cast<OSType>(0x34343476),                  // '444v'
        static_cast<OSType>(0x34343466),                  // '444f'
        static_cast<OSType>(0x78343434),                  // 'x444'
        static_cast<OSType>(0x78663434),                  // 'xf44'
    };
    constexpr CFIndex kNumFmts =
        static_cast<CFIndex>(sizeof(supported_fmts) / sizeof(supported_fmts[0]));
    CFNumberRef fmt_nums[kNumFmts];
    for (CFIndex i = 0; i < kNumFmts; ++i) {
      fmt_nums[i] = CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt32Type,
                                   &supported_fmts[i]);
    }
    CFArrayRef fmt_array = CFArrayCreate(
        kCFAllocatorDefault, reinterpret_cast<const void **>(fmt_nums),
        kNumFmts, &kCFTypeArrayCallBacks);
    for (CFIndex i = 0; i < kNumFmts; ++i) {
      CFRelease(fmt_nums[i]);
    }

    CFDictionaryRef io_props = CFDictionaryCreate(
        kCFAllocatorDefault, nullptr, nullptr, 0,
        &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    const void *dst_keys[] = {
        kCVPixelBufferPixelFormatTypeKey,
        kCVPixelBufferMetalCompatibilityKey,
        kCVPixelBufferIOSurfacePropertiesKey,
    };
    const void *dst_vals[] = {
        fmt_array,
        kCFBooleanTrue,
        io_props,
    };
    CFDictionaryRef dst_attrs = CFDictionaryCreate(
        kCFAllocatorDefault, dst_keys, dst_vals, 3,
        &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);

    VTDecompressionOutputCallbackRecord cb_rec;
    cb_rec.decompressionOutputCallback = OutputCallback;
    cb_rec.decompressionOutputRefCon = this;

    OSStatus st = VTDecompressionSessionCreate(
        kCFAllocatorDefault, fmt_desc, dec_spec, dst_attrs, &cb_rec, &session);

    CFRelease(dst_attrs);
    CFRelease(io_props);
    CFRelease(fmt_array);
    CFRelease(dec_spec);

    if (st != noErr || !session) {
      LogError("VTDecompressionSessionCreate failed: " +
               std::to_string(static_cast<int>(st)));
      session = nullptr;
      return false;
    }

    VTSessionSetProperty(session, kVTDecompressionPropertyKey_RealTime,
                         kCFBooleanTrue);

    CFBooleanRef using_hw = nullptr;
    if (VTSessionCopyProperty(
            session,
            kVTDecompressionPropertyKey_UsingHardwareAcceleratedVideoDecoder,
            kCFAllocatorDefault, &using_hw) == noErr &&
        using_hw) {
      hw_accel_active = CFBooleanGetValue(using_hw);
      CFRelease(using_hw);
    }

    // Reset format log cache so the first frame of the new session logs its
    // active fourcc and resolution.
    last_logged_cv_fmt = 0;
    last_logged_w = 0;
    last_logged_h = 0;
    return true;
  }

  int DecodePacket(const uint8_t *data, int length, const void *obj) {
    if (!data || length <= 0) return -1;

    ParseAnnexBNals(data, static_cast<size_t>(length), nals);
    if (nals.empty()) return -1;

    pkt_vps.clear();
    pkt_sps.clear();
    pkt_pps.clear();
    avcc_buf.clear();
    avcc_buf.reserve(static_cast<size_t>(length) + 32);

    bool is_key = false;
    bool has_vcl = false;

    for (const auto &nal : nals) {
      if (nal.size == 0) continue;
      if (is_hevc) {
        uint8_t nal_type = (nal.data[0] >> 1) & 0x3F;
        if (nal_type == 32) {
          pkt_vps.push_back(nal);
          continue;
        }
        if (nal_type == 33) {
          pkt_sps.push_back(nal);
          continue;
        }
        if (nal_type == 34) {
          pkt_pps.push_back(nal);
          continue;
        }
        if (nal_type == 35) {
          // AUD
          continue;
        }
        if (nal_type >= 16 && nal_type <= 21) {
          is_key = true;
          has_vcl = true;
        } else if (nal_type <= 31) {
          has_vcl = true;
        } else if (nal_type != 39 && nal_type != 40) {
          // Keep VCL + Prefix/Suffix SEI (HDR10 metadata); skip other non-VCL.
          continue;
        }
      } else {
        uint8_t nal_type = nal.data[0] & 0x1F;
        if (nal_type == 7) {
          pkt_sps.push_back(nal);
          continue;
        }
        if (nal_type == 8) {
          pkt_pps.push_back(nal);
          continue;
        }
        if (nal_type == 9) {
          // AUD
          continue;
        }
        if (nal_type == 5) {
          is_key = true;
          has_vcl = true;
        } else if (nal_type >= 1 && nal_type <= 4) {
          has_vcl = true;
        } else if (nal_type != 6) {
          // Keep VCL + SEI; skip other non-VCL.
          continue;
        }
      }

      uint32_t sz = static_cast<uint32_t>(nal.size);
      uint8_t len_be[4] = {
          static_cast<uint8_t>((sz >> 24) & 0xFF),
          static_cast<uint8_t>((sz >> 16) & 0xFF),
          static_cast<uint8_t>((sz >> 8) & 0xFF),
          static_cast<uint8_t>(sz & 0xFF),
      };
      avcc_buf.insert(avcc_buf.end(), len_be, len_be + 4);
      avcc_buf.insert(avcc_buf.end(), nal.data, nal.data + nal.size);
    }

    bool param_sets_changed = false;
    if (is_hevc) {
      if (!pkt_vps.empty() && !ParamSetsEqual(cached_vps, pkt_vps)) {
        CopyParamSets(cached_vps, pkt_vps);
        param_sets_changed = true;
      }
      if (!pkt_sps.empty() && !ParamSetsEqual(cached_sps, pkt_sps)) {
        CopyParamSets(cached_sps, pkt_sps);
        param_sets_changed = true;
      }
      if (!pkt_pps.empty() && !ParamSetsEqual(cached_pps, pkt_pps)) {
        CopyParamSets(cached_pps, pkt_pps);
        param_sets_changed = true;
      }
    } else {
      if (!pkt_sps.empty() && !ParamSetsEqual(cached_sps, pkt_sps)) {
        CopyParamSets(cached_sps, pkt_sps);
        param_sets_changed = true;
      }
      if (!pkt_pps.empty() && !ParamSetsEqual(cached_pps, pkt_pps)) {
        CopyParamSets(cached_pps, pkt_pps);
        param_sets_changed = true;
      }
    }

    if (param_sets_changed || !session || !fmt_desc) {
      bool ready = is_hevc ? (!cached_vps.empty() && !cached_sps.empty() &&
                              !cached_pps.empty())
                           : (!cached_sps.empty() && !cached_pps.empty());
      if (ready) {
        if (!RebuildFormatAndSession()) {
          return -1;
        }
      }
    }

    if (!has_vcl) {
      return (session != nullptr) ? 0 : -1;
    }
    if (!session || !fmt_desc || avcc_buf.empty()) {
      return -1;
    }

    auto submit_once = [&]() -> OSStatus {
      CMBlockBufferRef block_buf = nullptr;
      OSStatus st = CMBlockBufferCreateWithMemoryBlock(
          kCFAllocatorDefault, avcc_buf.data(), avcc_buf.size(),
          kCFAllocatorNull, nullptr, 0, avcc_buf.size(), 0, &block_buf);
      if (st != kCMBlockBufferNoErr || !block_buf) {
        return st != noErr ? st : -1;
      }

      const size_t sample_size = avcc_buf.size();
      CMSampleBufferRef sample_buf = nullptr;
      st = CMSampleBufferCreateReady(kCFAllocatorDefault, block_buf, fmt_desc,
                                     1, 0, nullptr, 1, &sample_size,
                                     &sample_buf);
      CFRelease(block_buf);
      if (st != noErr || !sample_buf) {
        return st != noErr ? st : -1;
      }

      current_obj = obj;
      current_key = is_key ? 1 : 0;
      frame_emitted = false;
      callback_status = noErr;

      // Synchronous decode (flags = 0): zero frame-reordering delay for
      // zero-B-frame remote desktop streams, and avcc_buf remains valid for
      // the entire decode duration without extra heap copies.
      VTDecodeInfoFlags info_flags = 0;
      st = VTDecompressionSessionDecodeFrame(session, sample_buf, 0, nullptr,
                                             &info_flags);
      CFRelease(sample_buf);
      current_obj = nullptr;
      return st;
    };

    OSStatus st = submit_once();
    if (st == kVTInvalidSessionErr || st == kVTVideoDecoderMalfunctionErr) {
      LogWarn("VTDecompressionSession invalidated (" +
              std::to_string(static_cast<int>(st)) + "), recreating session");
      if (CreateSessionFromCurrentFormat()) {
        st = submit_once();
      }
    }

    if (st != noErr) {
      LogError("VTDecompressionSessionDecodeFrame failed: " +
               std::to_string(static_cast<int>(st)));
      return -1;
    }
    if (callback_status != noErr) {
      LogError("VTDecompressionSession output callback error: " +
               std::to_string(static_cast<int>(callback_status)));
      return -1;
    }
    return frame_emitted ? 0 : -1;
  }
};

}  // namespace

extern "C" void *solunar_vt_zc_dec_create(int is_hevc,
                                          SolunarVtZcDecCallback cb) {
  if (!cb) return nullptr;
  auto *dec = new SolunarVtZcDecoder();
  dec->is_hevc = (is_hevc != 0);
  dec->callback = cb;
  return dec;
}

extern "C" int solunar_vt_zc_dec_decode(void *handle, const uint8_t *data,
                                        int length, const void *obj) {
  if (!handle) return -1;
  auto *dec = static_cast<SolunarVtZcDecoder *>(handle);
  return dec->DecodePacket(data, length, obj);
}

extern "C" void solunar_vt_zc_dec_destroy(void *handle) {
  if (!handle) return;
  auto *dec = static_cast<SolunarVtZcDecoder *>(handle);
  delete dec;
}
