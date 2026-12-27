// SPDX-License-Identifier: AGPL-3.0-only
// Originally based on RustDesk hwcodec; modified and extended by SolunarDesk Contributors (2026).

extern "C" {
#include <libavutil/opt.h>
}

#include "util.h"
#include <atomic>
#include <limits>
#include <map>
#include <string.h>
#include <vector>

static std::atomic<bool> g_wide_gamut_p3{false};
static std::atomic<bool> g_hdr10_active{false};

extern "C" void solunar_hwcodec_set_wide_gamut_p3(int enabled) {
  g_wide_gamut_p3.store(enabled != 0, std::memory_order_relaxed);
}

extern "C" void solunar_hwcodec_set_hdr10_active(int enabled) {
  g_hdr10_active.store(enabled != 0, std::memory_order_relaxed);
}

#include "common.h"

#include "common.h"

#define LOG_MODULE "UTIL"
#include "log.h"

namespace util_encode {

void set_av_codec_ctx(AVCodecContext *c, const std::string &name, int kbs,
                      int gop, int fps) {
  c->has_b_frames = 0;
  c->max_b_frames = 0;
  if (gop > 0 && gop < std::numeric_limits<int16_t>::max()) {
    c->gop_size = gop;
  } else if (name.find("vaapi") != std::string::npos) {
    c->gop_size = std::numeric_limits<int16_t>::max();
  } else if (name.find("qsv") != std::string::npos) {
    c->gop_size = std::numeric_limits<uint16_t>::max();
  } else {
    c->gop_size = std::numeric_limits<int>::max();
  }
  c->keyint_min = std::numeric_limits<int>::max();
  /* put sample parameters */
  // https://github.com/FFmpeg/FFmpeg/blob/415f012359364a77e8394436f222b74a8641a3ee/libavcodec/encode.c#L581
  if (kbs > 0) {
    c->bit_rate = (int64_t)kbs * 1000;
    if (name.find("qsv") != std::string::npos) {
      c->rc_max_rate = c->bit_rate;
      c->bit_rate--; // cbr with vbr
    } else if (name.find("nvenc") != std::string::npos) {
      // Tight low-latency VBV (~1.5 frames) prevents single 30/60Hz P-frames from
      // bursting to 60-120 KB and overflowing Wi-Fi's bounded inflight window.
      c->rc_max_rate = c->bit_rate;
      int64_t safe_fps = fps > 15 ? fps : 15;
      int64_t vbv = (c->bit_rate * 3) / (safe_fps * 2);
      if (vbv < 160000) vbv = 160000;
      if (vbv > std::numeric_limits<int>::max())
        vbv = std::numeric_limits<int>::max();
      c->rc_buffer_size = (int)vbv;
    }
  }
  /* frames per second */
  c->time_base = av_make_q(1, 1000);
  c->framerate = av_make_q(fps, 1);
  c->flags |= AV_CODEC_FLAG2_LOCAL_HEADER;
  c->flags |= AV_CODEC_FLAG_LOW_DELAY;
  c->slices = 1;
  c->thread_type = FF_THREAD_SLICE;
  c->thread_count = c->slices;

  // https://github.com/obsproject/obs-studio/blob/3cc7dc0e7cf8b01081dc23e432115f7efd0c8877/plugins/obs-ffmpeg/obs-ffmpeg-mux.c#L160
  if (c->pix_fmt == AV_PIX_FMT_P010LE || c->sw_pix_fmt == AV_PIX_FMT_P010LE) {
    const bool is_vt = name.find("videotoolbox") != std::string::npos;
    const bool is_hdr10 = !is_vt || g_hdr10_active.load(std::memory_order_relaxed);
    c->color_range = AVCOL_RANGE_MPEG;
    if (is_hdr10) {
      c->colorspace = AVCOL_SPC_BT2020_NCL;
      c->color_primaries = AVCOL_PRI_BT2020;
      c->color_trc = AVCOL_TRC_SMPTE2084;
    } else {
      // macOS 10-bit SDR (HEVC Main10 P010): ScreenCaptureKit outputs BT.709
      // studio-range YCbCr on canonical sRGB or Display P3 primaries.
      const bool use_p3 = g_wide_gamut_p3.load(std::memory_order_relaxed);
      c->colorspace = AVCOL_SPC_BT709;
      c->color_primaries = use_p3 ? AVCOL_PRI_SMPTE432 : AVCOL_PRI_BT709;
      c->color_trc = AVCOL_TRC_IEC61966_2_1;
    }
  } else {
    // All SDR BGRA->YUV paths (libyuv, Windows D3D11 VideoProcessor, CUDA 4:4:4)
    // use BT.601 studio-range matrix on canonical sRGB (Rec.709 primaries + sRGB TRC)
    // pixels. Tagging exact VUI/CICP lets macOS VideoToolbox and Windows D3D11
    // apply accurate ColorSync / matrix conversion end-to-end.
    const bool use_p3 = g_wide_gamut_p3.load(std::memory_order_relaxed) &&
                        name.find("videotoolbox") != std::string::npos;
    c->color_range = AVCOL_RANGE_MPEG;
    c->colorspace = AVCOL_SPC_SMPTE170M;
    c->color_primaries = use_p3 ? AVCOL_PRI_SMPTE432 : AVCOL_PRI_BT709;
    c->color_trc = AVCOL_TRC_IEC61966_2_1;
  }

  if (name.find("h264") != std::string::npos) {
    if (c->pix_fmt == AV_PIX_FMT_YUV444P ||
        c->sw_pix_fmt == AV_PIX_FMT_YUV444P) {
#ifdef FF_PROFILE_H264_HIGH_444_PREDICTIVE
      c->profile = FF_PROFILE_H264_HIGH_444_PREDICTIVE;
#else
      c->profile = FF_PROFILE_H264_HIGH;
#endif
    } else {
      c->profile = FF_PROFILE_H264_HIGH;
    }
  } else if (name.find("hevc") != std::string::npos) {
    if (c->pix_fmt == AV_PIX_FMT_YUV444P ||
        c->sw_pix_fmt == AV_PIX_FMT_YUV444P) {
#ifdef FF_PROFILE_HEVC_REXT
      c->profile = FF_PROFILE_HEVC_REXT;
#else
      c->profile = FF_PROFILE_HEVC_MAIN;
#endif
    } else if (c->pix_fmt == AV_PIX_FMT_P010LE ||
               c->sw_pix_fmt == AV_PIX_FMT_P010LE) {
#ifdef FF_PROFILE_HEVC_MAIN_10
      c->profile = FF_PROFILE_HEVC_MAIN_10;
#else
      c->profile = FF_PROFILE_HEVC_MAIN;
#endif
    } else {
      c->profile = FF_PROFILE_HEVC_MAIN;
    }
  }
}

bool set_lantency_free(void *priv_data, const std::string &name) {
  int ret;

  if (name.find("nvenc") != std::string::npos) {
    if ((ret = av_opt_set(priv_data, "delay", "0", 0)) < 0) {
      LOG_ERROR(std::string("nvenc set_lantency_free failed, ret = ") + av_err2str(ret));
      return false;
    }
  }
  if (name.find("amf") != std::string::npos) {
    if ((ret = av_opt_set(priv_data, "query_timeout", "1000", 0)) < 0) {
      LOG_ERROR(std::string("amf set_lantency_free failed, ret = ") + av_err2str(ret));
      return false;
    }
  }
  if (name.find("qsv") != std::string::npos) {
    if ((ret = av_opt_set(priv_data, "async_depth", "1", 0)) < 0) {
      LOG_ERROR(std::string("qsv set_lantency_free failed, ret = ") + av_err2str(ret));
      return false;
    }
  }
  if (name.find("vaapi") != std::string::npos) {
    if ((ret = av_opt_set(priv_data, "async_depth", "1", 0)) < 0) {
      LOG_ERROR(std::string("vaapi set_lantency_free failed, ret = ") + av_err2str(ret));
      return false;
    }
  }
  if (name.find("videotoolbox") != std::string::npos) {
    if ((ret = av_opt_set_int(priv_data, "realtime", 1, 0)) < 0) {
      LOG_WARN(std::string("videotoolbox set realtime failed (non-fatal), ret = ") + av_err2str(ret));
    }
  }
  return true;
}

bool set_quality(void *priv_data, const std::string &name, int quality) {
  int ret = -1;

  if (name.find("nvenc") != std::string::npos) {
    switch (quality) {
    // p7 isn't zero lantency
    case Quality_Medium:
      if ((ret = av_opt_set(priv_data, "preset", "p4", 0)) < 0) {
        LOG_ERROR(std::string("nvenc set opt preset p4 failed, ret = ") + av_err2str(ret));
        return false;
      }
      break;
    case Quality_Low:
      if ((ret = av_opt_set(priv_data, "preset", "p1", 0)) < 0) {
        LOG_ERROR(std::string("nvenc set opt preset p1 failed, ret = ") + av_err2str(ret));
        return false;
      }
      break;
    default:
      break;
    }
  }
  if (name.find("amf") != std::string::npos) {
    switch (quality) {
    case Quality_High:
      if ((ret = av_opt_set(priv_data, "quality", "quality", 0)) < 0) {
        LOG_ERROR(std::string("amf set opt quality quality failed, ret = ") +
                  av_err2str(ret));
        return false;
      }
      break;
    case Quality_Medium:
      if ((ret = av_opt_set(priv_data, "quality", "balanced", 0)) < 0) {
        LOG_ERROR(std::string("amf set opt quality balanced failed, ret = ") +
                  av_err2str(ret));
        return false;
      }
      break;
    case Quality_Low:
      if ((ret = av_opt_set(priv_data, "quality", "speed", 0)) < 0) {
        LOG_ERROR(std::string("amf set opt quality speed failed, ret = ") + av_err2str(ret));
        return false;
      }
      break;
    default:
      break;
    }
  }
  if (name.find("qsv") != std::string::npos) {
    switch (quality) {
    case Quality_High:
      if ((ret = av_opt_set(priv_data, "preset", "veryslow", 0)) < 0) {
        LOG_ERROR(std::string("qsv set opt preset veryslow failed, ret = ") +
                  av_err2str(ret));
        return false;
      }
      break;
    case Quality_Medium:
      if ((ret = av_opt_set(priv_data, "preset", "medium", 0)) < 0) {
        LOG_ERROR(std::string("qsv set opt preset medium failed, ret = ") + av_err2str(ret));
        return false;
      }
      break;
    case Quality_Low:
      if ((ret = av_opt_set(priv_data, "preset", "veryfast", 0)) < 0) {
        LOG_ERROR(std::string("qsv set opt preset veryfast failed, ret = ") +
                  av_err2str(ret));
        return false;
      }
      break;
    default:
      break;
    }
  }
  if (name.find("mediacodec") != std::string::npos) {
    if (name.find("h264") != std::string::npos) {
      if ((ret = av_opt_set(priv_data, "level", "5.1", 0)) < 0) {
        LOG_ERROR(std::string("mediacodec set opt level 5.1 failed, ret = ") +
                  av_err2str(ret));
        return false;
      }
    }
    if (name.find("hevc") != std::string::npos) {
      // https:en.wikipedia.org/wiki/High_Efficiency_Video_Coding_tiers_and_levels
      if ((ret = av_opt_set(priv_data, "level", "h5.1", 0)) < 0) {
        LOG_ERROR(std::string("mediacodec set opt level h5.1 failed, ret = ") +
                  av_err2str(ret));
        return false;
      }
    }
  }
  return true;
}

struct CodecOptions {
  std::string codec_name;
  std::string option_name;
  std::map<int, std::string> rc_values;
};

bool set_rate_control(AVCodecContext *c, const std::string &name, int rc,
                      int q) {
  if (name.find("qsv") != std::string::npos) {
    // https://github.com/LizardByte/Sunshine/blob/3e47cd3cc8fd37a7a88be82444ff4f3c0022856b/src/video.cpp#L1635
    c->strict_std_compliance = FF_COMPLIANCE_UNOFFICIAL;
  }
  std::vector<CodecOptions> codecs = {
      {"nvenc", "rc", {{RC_CBR, "cbr"}, {RC_VBR, "vbr"}}},
      {"amf", "rc", {{RC_CBR, "cbr"}, {RC_VBR, "vbr_latency"}}},
      {"mediacodec",
       "bitrate_mode",
       {{RC_CBR, "cbr"}, {RC_VBR, "vbr"}, {RC_CQ, "cq"}}},
      // {"videotoolbox", "constant_bit_rate", {{RC_CBR, "1"}}},
    };

  for (const auto &codec : codecs) {
    if (name.find(codec.codec_name) != std::string::npos) {
      auto it = codec.rc_values.find(rc);
      if (it != codec.rc_values.end()) {
        int ret = av_opt_set(c->priv_data, codec.option_name.c_str(),
                             it->second.c_str(), 0);
        if (ret < 0) {
          LOG_ERROR(codec.codec_name + " set opt " + codec.option_name + " " +
                    it->second + " failed, ret = " + av_err2str(ret));
          return false;
        }
        if (name.find("mediacodec") != std::string::npos) {
          if (rc == RC_CQ) {
            if (q >= 0 && q <= 51) {
              c->global_quality = q;
            }
          }
        }
      }
      break;
    }
  }

  return true;
}
bool set_gpu(void *priv_data, const std::string &name, int gpu) {
  int ret;
  if (gpu < 0)
    return -1;
  if (name.find("nvenc") != std::string::npos) {
    if ((ret = av_opt_set_int(priv_data, "gpu", gpu, 0)) < 0) {
      LOG_ERROR(std::string("nvenc set gpu failed, ret = ") + av_err2str(ret));
      return false;
    }
  }
  return true;
}

bool force_hw(void *priv_data, const std::string &name) {
  int ret;
  if (name.find("_mf") != std::string::npos) {
    if ((ret = av_opt_set_int(priv_data, "hw_encoding", 1, 0)) < 0) {
      LOG_ERROR(std::string("mediafoundation set hw_encoding failed, ret = ") +
                av_err2str(ret));
      return false;
    }
  }
  if (name.find("videotoolbox") != std::string::npos) {
    if ((ret = av_opt_set_int(priv_data, "allow_sw", 0, 0)) < 0) {
      LOG_ERROR(std::string("mediafoundation set allow_sw failed, ret = ") +
                av_err2str(ret));
      return false;
    }
  }
  return true;
}

bool set_others(void *priv_data, const std::string &name) {
  int ret;
  if (name.find("_mf") != std::string::npos) {
    // ff_eAVScenarioInfo_DisplayRemoting = 1
    if ((ret = av_opt_set_int(priv_data, "scenario", 1, 0)) < 0) {
      LOG_ERROR(std::string("mediafoundation set scenario failed, ret = ") +
                av_err2str(ret));
      return false;
    }
  }
  if (name.find("vaapi") != std::string::npos) {
    if ((ret = av_opt_set_int(priv_data, "idr_interval",
                              std::numeric_limits<int>::max(), 0)) < 0) {
      LOG_ERROR(std::string("vaapi set idr_interval failed, ret = ") + av_err2str(ret));
      return false;
    }
  }
  return true;
}

bool change_bit_rate(AVCodecContext *c, const std::string &name, int kbs) {
  if (kbs > 0) {
    c->bit_rate = (int64_t)kbs * 1000;
    if (name.find("qsv") != std::string::npos) {
      c->rc_max_rate = c->bit_rate;
    } else if (name.find("nvenc") != std::string::npos) {
      c->rc_max_rate = c->bit_rate;
      int64_t safe_fps = (c->framerate.num > 0 && c->framerate.den > 0)
                             ? (c->framerate.num / c->framerate.den)
                             : 60;
      if (safe_fps < 15) safe_fps = 15;
      int64_t vbv = (c->bit_rate * 3) / (safe_fps * 2);
      if (vbv < 160000) vbv = 160000;
      if (vbv > std::numeric_limits<int>::max())
        vbv = std::numeric_limits<int>::max();
      c->rc_buffer_size = (int)vbv;
    }
  }
  return true;
}

void vram_encode_test_callback(const uint8_t *data, int32_t len, int32_t key, const void *obj, int64_t pts) {
  (void)data;
  (void)len;
  (void)pts;
  if (obj) {
    int32_t *pkey = (int32_t *)obj;
    *pkey = key;
  }
}

} // namespace util_encode

namespace util_decode {

static bool g_flag_could_not_find_ref_with_poc = false;

bool has_flag_could_not_find_ref_with_poc() {
  bool v = g_flag_could_not_find_ref_with_poc;
  g_flag_could_not_find_ref_with_poc = false;
  return v;
}

} // namespace util_decode

extern "C" void hwcodec_set_flag_could_not_find_ref_with_poc() {
  util_decode::g_flag_could_not_find_ref_with_poc = true;
}