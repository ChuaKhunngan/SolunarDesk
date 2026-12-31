// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 SolunarDesk Contributors (ChuaKhunngan/SolunarDesk)

// Native D3D11 + AMD AMF v1.5.3 zero-copy hardware decoder for Windows.
// Eliminates FFmpeg from the AMD decoding hot path while supporting H.264,
// H.265, AV1, 8-bit NV12, 10-bit P010 SDR & HDR10, adaptive resolution change,
// low-latency display delay control, and SLNP decoder telemetry.

#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <d3d11.h>
#include <dxgi.h>
#include <wrl/client.h>

#include <algorithm>
#include <cstdint>
#include <cstring>
#include <memory>
#include <string>
#include <vector>

#include <public/common/AMFFactory.h>
#include <public/common/Thread.h>
#include <public/include/components/ColorSpace.h>
#include <public/include/components/VideoDecoderUVD.h>
#include <public/include/core/Buffer.h>
#include <public/include/core/Context.h>
#include <public/include/core/Factory.h>
#include <public/include/core/Surface.h>

#include "amf_ffi.h"
#include "common.h"
#include "platform/win/win.h"

#define LOG_MODULE "AMF_DEC_NATIVE"
#include "log.h"

using Microsoft::WRL::ComPtr;

namespace {

constexpr int kOutputPoolSize = 4;
constexpr int kInitialAllocWidth = 1920;
constexpr int kInitialAllocHeight = 1088;
constexpr int kFallbackLargeWidth = 3840;
constexpr int kFallbackLargeHeight = 2160;

static inline uint64_t qpc_now() {
  LARGE_INTEGER t;
  QueryPerformanceCounter(&t);
  return static_cast<uint64_t>(t.QuadPart);
}

static inline uint32_t qpc_diff_us(uint64_t start, uint64_t end) {
  static uint64_t freq = 0;
  if (freq == 0) {
    LARGE_INTEGER f;
    QueryPerformanceFrequency(&f);
    freq = static_cast<uint64_t>(f.QuadPart > 0 ? f.QuadPart : 1);
  }
  if (end <= start) {
    return 0;
  }
  return static_cast<uint32_t>(((end - start) * 1000000ULL) / freq);
}

struct BitReader {
  const uint8_t *data = nullptr;
  size_t size = 0;
  size_t bit_pos = 0;

  bool read_bit(uint32_t &out) {
    if (bit_pos >= size * 8)
      return false;
    out = (data[bit_pos >> 3] >> (7 - (bit_pos & 7))) & 1u;
    bit_pos++;
    return true;
  }

  bool read_bits(int n, uint32_t &out) {
    if (n <= 0 || n > 32 || bit_pos + static_cast<size_t>(n) > size * 8)
      return false;
    uint32_t v = 0;
    for (int i = 0; i < n; ++i) {
      v = (v << 1) | ((data[bit_pos >> 3] >> (7 - (bit_pos & 7))) & 1u);
      bit_pos++;
    }
    out = v;
    return true;
  }

  bool skip_bits(size_t n) {
    if (bit_pos + n > size * 8)
      return false;
    bit_pos += n;
    return true;
  }

  bool read_ue(uint32_t &out) {
    int leading_zeros = 0;
    uint32_t bit = 0;
    while (read_bit(bit) && bit == 0) {
      leading_zeros++;
      if (leading_zeros > 30)
        return false;
    }
    if (bit == 0)
      return false;
    if (leading_zeros == 0) {
      out = 0;
      return true;
    }
    uint32_t suffix = 0;
    if (!read_bits(leading_zeros, suffix))
      return false;
    out = ((1u << leading_zeros) - 1u) + suffix;
    return true;
  }

  bool read_se(int32_t &out) {
    uint32_t ue = 0;
    if (!read_ue(ue))
      return false;
    int32_t mag = static_cast<int32_t>((ue + 1u) >> 1);
    out = (ue & 1u) ? mag : -mag;
    return true;
  }
};

static std::vector<uint8_t> ExtractRbsp(const uint8_t *nal, int32_t max_len,
                                        size_t limit_bytes) {
  std::vector<uint8_t> rbsp;
  rbsp.reserve(std::min<size_t>(static_cast<size_t>(max_len), limit_bytes));
  int zero_count = 0;
  for (int32_t p = 0; p < max_len && rbsp.size() < limit_bytes; ++p) {
    uint8_t b = nal[p];
    if (zero_count == 2 && b == 3) {
      zero_count = 0;
      continue;
    }
    if (zero_count >= 2 && b == 1) {
      while (!rbsp.empty() && rbsp.back() == 0) {
        rbsp.pop_back();
      }
      break;
    }
    rbsp.push_back(b);
    zero_count = (b == 0) ? (zero_count + 1) : 0;
  }
  return rbsp;
}

struct SpsProbeResult {
  bool found_sps = false;
  bool is_10bit = false;
  int32_t width = 0;
  int32_t height = 0;
};

// Lightweight HEVC Annex-B SPS probe: extracts bit depth (8-bit NV12 vs 10-bit
// P010) and coded dimensions (pic_width_in_luma_samples x
// pic_height_in_luma_samples) so AMF initializes directly at the exact stream
// size without triggering an AMF_RESOLUTION_CHANGED reinit on frame 1.
static SpsProbeResult ProbeHevcSps(const uint8_t *data, int32_t len) {
  SpsProbeResult out{};
  if (!data || len < 8)
    return out;

  for (int32_t i = 0; i + 5 < len; ++i) {
    int32_t sc_len = 0;
    if (data[i] == 0 && data[i + 1] == 0 && data[i + 2] == 1) {
      sc_len = 3;
    } else if (data[i] == 0 && data[i + 1] == 0 && data[i + 2] == 0 &&
               data[i + 3] == 1) {
      sc_len = 4;
    } else {
      continue;
    }
    int32_t nal_start = i + sc_len;
    if (nal_start + 4 >= len)
      break;
    uint8_t nal_type = (data[nal_start] >> 1) & 0x3F;
    if (nal_type == 33) { // HEVC SPS
      out.found_sps = true;
      auto rbsp = ExtractRbsp(data + nal_start + 2, len - (nal_start + 2), 128);
      BitReader br{rbsp.data(), rbsp.size(), 0};
      uint32_t vps_id = 0, max_sub_layers_minus1 = 0, temporal_nesting = 0;
      uint32_t profile_space = 0, tier_flag = 0, profile_idc = 0;
      if (!br.read_bits(4, vps_id) ||
          !br.read_bits(3, max_sub_layers_minus1) ||
          !br.read_bits(1, temporal_nesting) ||
          !br.read_bits(2, profile_space) || !br.read_bits(1, tier_flag) ||
          !br.read_bits(5, profile_idc)) {
        return out;
      }
      if (profile_idc == 2 || profile_idc == 4) {
        out.is_10bit = true;
      }
      // Skip general_profile_compatibility_flag[32] (32) +
      // general_constraint_indicator_flags (48) + general_level_idc (8) = 88.
      if (!br.skip_bits(88) || max_sub_layers_minus1 > 6) {
        return out;
      }
      bool sub_profile_present[7] = {};
      bool sub_level_present[7] = {};
      for (uint32_t s = 0; s < max_sub_layers_minus1; ++s) {
        uint32_t p = 0, l = 0;
        if (!br.read_bit(p) || !br.read_bit(l))
          return out;
        sub_profile_present[s] = (p != 0);
        sub_level_present[s] = (l != 0);
      }
      if (max_sub_layers_minus1 > 0) {
        for (uint32_t s = max_sub_layers_minus1; s < 8; ++s) {
          if (!br.skip_bits(2))
            return out;
        }
      }
      for (uint32_t s = 0; s < max_sub_layers_minus1; ++s) {
        if (sub_profile_present[s] && !br.skip_bits(88))
          return out;
        if (sub_level_present[s] && !br.skip_bits(8))
          return out;
      }
      uint32_t sps_id = 0, chroma_format_idc = 0, pic_w = 0, pic_h = 0;
      if (!br.read_ue(sps_id) || !br.read_ue(chroma_format_idc))
        return out;
      if (chroma_format_idc == 3 && !br.skip_bits(1))
        return out;
      if (!br.read_ue(pic_w) || !br.read_ue(pic_h))
        return out;
      if (pic_w >= 64 && pic_w <= 8192 && pic_h >= 64 && pic_h <= 8192) {
        out.width = static_cast<int32_t>(pic_w);
        out.height = static_cast<int32_t>(pic_h);
      }
      uint32_t conf_win = 0;
      if (br.read_bit(conf_win)) {
        bool ok = true;
        if (conf_win) {
          uint32_t dummy = 0;
          ok = br.read_ue(dummy) && br.read_ue(dummy) && br.read_ue(dummy) &&
               br.read_ue(dummy);
        }
        uint32_t bit_depth_luma_minus8 = 0;
        if (ok && br.read_ue(bit_depth_luma_minus8) &&
            bit_depth_luma_minus8 > 0) {
          out.is_10bit = true;
        }
      }
      return out;
    }
    i = nal_start;
  }
  return out;
}

// Lightweight H.264 Annex-B SPS probe: extracts coded dimensions so AMF
// initializes directly at the exact stream size without a first-frame reinit.
static SpsProbeResult ProbeH264Sps(const uint8_t *data, int32_t len) {
  SpsProbeResult out{};
  if (!data || len < 8)
    return out;

  for (int32_t i = 0; i + 4 < len; ++i) {
    int32_t sc_len = 0;
    if (data[i] == 0 && data[i + 1] == 0 && data[i + 2] == 1) {
      sc_len = 3;
    } else if (data[i] == 0 && data[i + 1] == 0 && data[i + 2] == 0 &&
               data[i + 3] == 1) {
      sc_len = 4;
    } else {
      continue;
    }
    int32_t nal_start = i + sc_len;
    if (nal_start + 3 >= len)
      break;
    uint8_t nal_type = data[nal_start] & 0x1F;
    if (nal_type == 7) { // H.264 SPS
      out.found_sps = true;
      auto rbsp = ExtractRbsp(data + nal_start + 1, len - (nal_start + 1), 128);
      BitReader br{rbsp.data(), rbsp.size(), 0};
      uint32_t profile_idc = 0, flags = 0, level_idc = 0, sps_id = 0;
      if (!br.read_bits(8, profile_idc) || !br.read_bits(8, flags) ||
          !br.read_bits(8, level_idc) || !br.read_ue(sps_id)) {
        return out;
      }
      if (profile_idc == 100 || profile_idc == 110 || profile_idc == 122 ||
          profile_idc == 244 || profile_idc == 44 || profile_idc == 83 ||
          profile_idc == 86 || profile_idc == 118 || profile_idc == 128 ||
          profile_idc == 138 || profile_idc == 139 || profile_idc == 134 ||
          profile_idc == 135) {
        uint32_t chroma_format_idc = 0, bd_luma = 0, bd_chroma = 0,
                 qpprime = 0, scaling_present = 0;
        if (!br.read_ue(chroma_format_idc))
          return out;
        if (chroma_format_idc == 3 && !br.skip_bits(1))
          return out;
        if (!br.read_ue(bd_luma) || !br.read_ue(bd_chroma) ||
            !br.read_bit(qpprime) || !br.read_bit(scaling_present))
          return out;
        if (scaling_present) {
          int count = (chroma_format_idc != 3) ? 8 : 12;
          for (int k = 0; k < count; ++k) {
            uint32_t list_present = 0;
            if (!br.read_bit(list_present))
              return out;
            if (list_present) {
              int list_sz = (k < 6) ? 16 : 64;
              int last_scale = 8, next_scale = 8;
              for (int j = 0; j < list_sz; ++j) {
                if (next_scale != 0) {
                  int32_t delta = 0;
                  if (!br.read_se(delta))
                    return out;
                  next_scale = (last_scale + delta + 256) % 256;
                }
                last_scale = (next_scale == 0) ? last_scale : next_scale;
              }
            }
          }
        }
      }
      uint32_t log2_max_frame_num = 0, poc_type = 0;
      if (!br.read_ue(log2_max_frame_num) || !br.read_ue(poc_type))
        return out;
      if (poc_type == 0) {
        uint32_t dummy = 0;
        if (!br.read_ue(dummy))
          return out;
      } else if (poc_type == 1) {
        uint32_t dummy_u = 0, cycle = 0;
        int32_t dummy_s = 0;
        if (!br.read_bit(dummy_u) || !br.read_se(dummy_s) ||
            !br.read_se(dummy_s) || !br.read_ue(cycle))
          return out;
        for (uint32_t c = 0; c < cycle; ++c) {
          if (!br.read_se(dummy_s))
            return out;
        }
      }
      uint32_t max_ref = 0, gaps = 0, w_mbs_m1 = 0, h_units_m1 = 0,
               frame_mbs_only = 0;
      if (!br.read_ue(max_ref) || !br.read_bit(gaps) ||
          !br.read_ue(w_mbs_m1) || !br.read_ue(h_units_m1) ||
          !br.read_bit(frame_mbs_only)) {
        return out;
      }
      uint32_t pic_w = (w_mbs_m1 + 1u) * 16u;
      uint32_t pic_h = (2u - frame_mbs_only) * (h_units_m1 + 1u) * 16u;
      if (pic_w >= 64 && pic_w <= 8192 && pic_h >= 64 && pic_h <= 8192) {
        out.width = static_cast<int32_t>(pic_w);
        out.height = static_cast<int32_t>(pic_h);
      }
      return out;
    }
    i = nal_start;
  }
  return out;
}

class AmfNativeDecoder {
public:
  AmfNativeDecoder() = default;
  ~AmfNativeDecoder() { Destroy(); }

  bool Init(void *device, int64_t luid, int32_t dataFormat) {
    format_ = static_cast<DataFormat>(dataFormat);
    if (format_ != H264 && format_ != H265 && format_ != AV1) {
      LOG_ERROR("Unsupported codec format for native AMF decoder: " +
                std::to_string(dataFormat));
      return false;
    }

    native_ = std::make_unique<NativeDevice>();
    if (!native_->Init(luid, static_cast<ID3D11Device *>(device),
                       kOutputPoolSize)) {
      LOG_ERROR("Failed to initialize NativeDevice for AMF decoder (luid=" +
                std::to_string(luid) + ")");
      return false;
    }

    if (native_->GetVendor() != ADAPTER_VENDOR_AMD) {
      LOG_WARN("Shared D3D11 device is not AMD; creating dedicated AMD "
               "NativeDevice for decoder luid=" +
               std::to_string(luid));
      native_ = std::make_unique<NativeDevice>();
      if (!native_->Init(luid, nullptr, kOutputPoolSize)) {
        LOG_ERROR("Failed to initialize dedicated AMD NativeDevice for decoder");
        return false;
      }
    }

    AMF_RESULT res = factory_.Init();
    if (res != AMF_OK) {
      LOG_ERROR("AMFFactoryHelper::Init failed: " + std::to_string(res));
      return false;
    }
    factory_inited_ = true;

    amf_uint64 amf_ver = factory_.AMFQueryVersion();
    amf_uint64 ver_major = AMF_GET_MAJOR_VERSION(amf_ver);
    amf_uint64 ver_minor = AMF_GET_MINOR_VERSION(amf_ver);
    amf_uint64 ver_sub = AMF_GET_SUBMINOR_VERSION(amf_ver);
    // Matches FFmpeg libavcodec/amfdec.c: AMF >= 1.4.36 supports dynamic
    // 8/10-bit detection directly inside AMFVideoDecoderHW_H265_HEVC with
    // AMF_SURFACE_UNKNOWN; AMFVideoDecoderHW_H265_MAIN10 is deprecated.
    legacy_no_bitness_detect_ =
        (ver_major <= 1 && ver_minor <= 4 && ver_sub < 36);

    res = factory_.GetFactory()->CreateContext(&context_);
    if (res != AMF_OK || !context_) {
      LOG_ERROR("AMF CreateContext failed: " + std::to_string(res));
      return false;
    }

    res = context_->InitDX11(native_->device_.Get(), amf::AMF_DX11_0);
    if (res != AMF_OK) {
      LOG_ERROR("AMFContext::InitDX11 failed: " + std::to_string(res));
      return false;
    }

    // Create AMF decoder component now to validate codec support on this GPU.
    // For H.264 and H.265, defer decoder_->Init() until the first packet
    // arrives so we can probe SPS resolution and 8-bit/10-bit format upfront
    // and avoid an AMF_RESOLUTION_CHANGED reinit on the very first keyframe.
    if (!CreateDecoderComponent(false)) {
      return false;
    }
    if (format_ != H265 && format_ != H264) {
      if (!InitDecoderComponent(amf::AMF_SURFACE_NV12, kInitialAllocWidth,
                                kInitialAllocHeight)) {
        return false;
      }
    }

    LOG_INFO("Native AMF v1.5.3 decoder ready: codec=" +
             std::to_string(dataFormat) + " runtime=" +
             std::to_string(ver_major) + "." + std::to_string(ver_minor) +
             "." + std::to_string(ver_sub) +
             " low_latency=" + std::to_string(max_display_delay_ == 0 ? 1 : 0));
    return true;
  }

  int Decode(const uint8_t *data, int32_t len, AmfNativeDecodeCallback callback,
             void *obj) {
    if (!decoder_ || !data || len <= 0 || !callback) {
      return -1;
    }

    // Lazy init (or resolution / bit-depth reinit) from Annex-B SPS upfront.
    if (format_ == H265 || format_ == H264) {
      SpsProbeResult sps = (format_ == H265) ? ProbeHevcSps(data, len)
                                             : ProbeH264Sps(data, len);
      int32_t probed_w = (sps.width > 0) ? sps.width : alloc_w_;
      int32_t probed_h = (sps.height > 0) ? sps.height : alloc_h_;
      amf::AMF_SURFACE_FORMAT target_fmt =
          (format_ == H265 && sps.is_10bit) ? amf::AMF_SURFACE_P010
                                            : amf::AMF_SURFACE_NV12;
      amf::AMF_SURFACE_FORMAT init_fmt =
          (format_ == H265 && !legacy_no_bitness_detect_)
              ? amf::AMF_SURFACE_UNKNOWN
              : target_fmt;

      if (!decoder_inited_) {
        if (format_ == H265 && sps.is_10bit && legacy_no_bitness_detect_ &&
            !using_main10_component_) {
          decoder_->Terminate();
          decoder_ = nullptr;
          if (!CreateDecoderComponent(true)) {
            error_count_++;
            return -1;
          }
        }
        int32_t init_w = std::max<int32_t>(probed_w, kInitialAllocWidth);
        int32_t init_h = std::max<int32_t>(probed_h, kInitialAllocHeight);
        if (!InitDecoderComponent(init_fmt, init_w, init_h)) {
          // Fallback to explicit target_fmt or NV12 if driver rejects UNKNOWN/P010.
          if ((init_fmt == amf::AMF_SURFACE_UNKNOWN &&
               InitDecoderComponent(target_fmt, init_w, init_h)) ||
              (target_fmt == amf::AMF_SURFACE_P010 &&
               InitDecoderComponent(amf::AMF_SURFACE_NV12, init_w, init_h))) {
            LOG_WARN("AMF decoder fell back to fmt=" +
                     std::to_string(active_init_fmt_));
          } else {
            error_count_++;
            return -1;
          }
        }
        if (sps.width > 0 && sps.height > 0) {
          LOG_INFO("AMF decoder initialized directly from SPS: " +
                   std::to_string(sps.width) + "x" +
                   std::to_string(sps.height) +
                   " fmt=" + std::to_string(active_init_fmt_) +
                   " 10bit=" + std::to_string(sps.is_10bit ? 1 : 0));
        }
      } else if (sps.found_sps) {
        bool fmt_changed =
            (format_ == H265 && active_init_fmt_ != amf::AMF_SURFACE_UNKNOWN &&
             target_fmt != active_init_fmt_);
        bool size_grew = (sps.width > alloc_w_ || sps.height > alloc_h_);
        if (fmt_changed || size_grew) {
          int32_t target_w = std::max<int32_t>(probed_w, alloc_w_);
          int32_t target_h = std::max<int32_t>(probed_h, alloc_h_);
          LOG_INFO("AMF SPS change detected; reinitializing to " +
                   std::to_string(target_w) + "x" + std::to_string(target_h) +
                   " fmt=" + std::to_string(target_fmt));
          if (!ReinitDecoder(target_fmt, target_w, target_h, callback, obj,
                             qpc_now())) {
            error_count_++;
            return -1;
          }
          reconfig_count_++;
        }
      }
    }

    uint64_t t_start = qpc_now();
    amf_pts pkt_pts = static_cast<amf_pts>(++packet_index_);

    amf::AMFBufferPtr buffer;
    if (!AllocInputBuffer(data, len, pkt_pts, buffer)) {
      error_count_++;
      return -1;
    }

    bool submitted = false;
    bool query_fatal = false;
    AMF_RESULT last_res = AMF_OK;
    int res_change_retries = 0;
    for (int attempt = 0; attempt < 16; ++attempt) {
      AMF_RESULT res = decoder_->SubmitInput(buffer);
      last_res = res;
      if (res == AMF_OK || res == AMF_NEED_MORE_INPUT) {
        submitted = true;
        break;
      }
      if (res == AMF_INPUT_FULL || res == AMF_DECODER_NO_FREE_SURFACES) {
        DrainReadyOutputs(callback, obj, t_start, nullptr, &query_fatal);
        if (query_fatal) {
          break;
        }
        Sleep(1);
        continue;
      }
      if (res == AMF_RESOLUTION_CHANGED || res == AMF_RESOLUTION_UPDATED) {
        if (++res_change_retries > 3) {
          LOG_WARN("AMF decoder repeated resolution change in SubmitInput (res=" +
                   std::to_string(res) + ")");
          break;
        }
        if (!HandleResolutionChange(res, callback, obj, t_start)) {
          error_count_++;
          return -1;
        }
        if (!AllocInputBuffer(data, len, pkt_pts, buffer)) {
          error_count_++;
          return -1;
        }
        continue;
      }
      error_count_++;
      LOG_WARN("AMF decoder SubmitInput returned " + std::to_string(res));
      return (res == AMF_DIRECTX_FAILED) ? -1 : -2;
    }

    if (!submitted) {
      error_count_++;
      consecutive_submit_stalls_++;
      if (query_fatal || consecutive_submit_stalls_ >= 3) {
        LOG_ERROR("AMF decoder surface pool wedged / fatal error (last_res=" +
                  std::to_string(last_res) + ", last_query_res=" +
                  std::to_string(last_query_res_) + ", alloc=" +
                  std::to_string(alloc_w_) + "x" + std::to_string(alloc_h_) +
                  "); returning fatal -1 for fallback");
        return -1;
      }
      LOG_WARN("AMF decoder SubmitInput did not accept packet (last_res=" +
               std::to_string(last_res) + ", alloc=" + std::to_string(alloc_w_) +
               "x" + std::to_string(alloc_h_) + ")");
      return -2;
    }
    consecutive_submit_stalls_ = 0;

    bool needs_resubmit = false;
    int emitted = DrainReadyOutputs(callback, obj, t_start, &needs_resubmit,
                                    &query_fatal);
    if (query_fatal) {
      LOG_ERROR("AMF decoder fatal QueryOutput error (res=" +
                std::to_string(last_query_res_) +
                "); returning fatal -1 for fallback");
      return -1;
    }

    if (needs_resubmit) {
      // QueryOutput signaled AMF_RESOLUTION_CHANGED and we reinitialized the
      // decoder with the new stream dimensions; resubmit a fresh copy of this
      // keyframe packet immediately so it decodes without waiting for an IDR.
      amf::AMFBufferPtr fresh_buf;
      if (AllocInputBuffer(data, len, pkt_pts, fresh_buf)) {
        AMF_RESULT r2 = decoder_->SubmitInput(fresh_buf);
        if (r2 == AMF_OK || r2 == AMF_NEED_MORE_INPUT) {
          emitted += DrainReadyOutputs(callback, obj, t_start, nullptr,
                                       &query_fatal);
        } else {
          LOG_WARN("AMF decoder resubmit after QueryOutput resolution change returned " +
                   std::to_string(r2));
        }
      }
    }
    if (query_fatal) {
      LOG_ERROR("AMF decoder fatal QueryOutput error after resubmit (res=" +
                std::to_string(last_query_res_) +
                "); returning fatal -1 for fallback");
      return -1;
    }

    if (emitted == 0 && max_display_delay_ == 0) {
      bool resubmitted_in_poll = false;
      for (int poll = 0; poll < 40 && emitted == 0 && !query_fatal; ++poll) {
        Sleep(1);
        bool poll_resubmit = false;
        emitted += DrainReadyOutputs(callback, obj, t_start, &poll_resubmit,
                                     &query_fatal);
        if (query_fatal) {
          break;
        }
        if (poll_resubmit && !resubmitted_in_poll) {
          resubmitted_in_poll = true;
          amf::AMFBufferPtr fresh_buf;
          if (AllocInputBuffer(data, len, pkt_pts, fresh_buf)) {
            AMF_RESULT r2 = decoder_->SubmitInput(fresh_buf);
            if (r2 == AMF_OK || r2 == AMF_NEED_MORE_INPUT) {
              emitted += DrainReadyOutputs(callback, obj, t_start, nullptr,
                                           &query_fatal);
              poll = 0;
            }
          }
        }
      }
    }
    if (query_fatal) {
      LOG_ERROR("AMF decoder fatal QueryOutput error in poll (res=" +
                std::to_string(last_query_res_) +
                "); returning fatal -1 for fallback");
      return -1;
    }

    if (emitted == 0) {
      consecutive_empty_packets_++;
      if (frames_decoded_ == 0 && consecutive_empty_packets_ >= 3) {
        LOG_WARN("AMF decoder emitted 0 frames after 3 packets (last_query_res=" +
                 std::to_string(last_query_res_) + ", fmt=" +
                 std::to_string(active_init_fmt_) + ", alloc=" +
                 std::to_string(alloc_w_) + "x" + std::to_string(alloc_h_) +
                 ", main10_comp=" +
                 std::to_string(using_main10_component_ ? 1 : 0) + ")");
        consecutive_empty_packets_ = 0;
        return (last_query_res_ != AMF_OK && last_query_res_ != AMF_REPEAT)
                   ? -1
                   : -2;
      }
    } else {
      consecutive_empty_packets_ = 0;
    }

    return 0;
  }

  int Flush(AmfNativeDecodeCallback callback, void *obj) {
    if (!decoder_ || !decoder_inited_)
      return 0;
    uint64_t t_start = qpc_now();
    decoder_->Drain();
    for (int i = 0; i < 32; ++i) {
      amf::AMFDataPtr out;
      AMF_RESULT res = decoder_->QueryOutput(&out);
      if (res == AMF_EOF) {
        break;
      }
      if (res == AMF_OK && out) {
        if (callback) {
          EmitSurface(out, callback, obj, t_start);
        }
        continue;
      }
      if (res == AMF_REPEAT) {
        Sleep(1);
        continue;
      }
      break;
    }
    decoder_->Flush();
    consecutive_empty_packets_ = 0;
    consecutive_query_errors_ = 0;
    consecutive_submit_stalls_ = 0;
    return 0;
  }

  int SetMaxDisplayDelay(uint32_t max_delay) {
    uint32_t clamped = std::min<uint32_t>(max_delay, 8U);
    if (clamped == max_display_delay_) {
      return 0;
    }
    max_display_delay_ = clamped;
    if (!decoder_) {
      return 0;
    }
    bool low_lat = (max_display_delay_ == 0);
    decoder_->SetProperty(AMF_VIDEO_DECODER_LOW_LATENCY, low_lat);
    decoder_->SetProperty(
        AMF_VIDEO_DECODER_REORDER_MODE,
        static_cast<amf_int64>(low_lat ? AMF_VIDEO_DECODER_MODE_LOW_LATENCY
                                       : AMF_VIDEO_DECODER_MODE_REGULAR));
    reconfig_count_++;
    return 0;
  }

  int GetTelemetry(AmfNativeDecTelemetry *out) const {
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
    if (decoder_) {
      decoder_->Terminate();
      decoder_ = nullptr;
    }
    decoder_inited_ = false;
    if (context_) {
      context_->Terminate();
      context_ = nullptr;
    }
    if (factory_inited_) {
      factory_.Terminate();
      factory_inited_ = false;
    }
    native_.reset();
  }

private:
  bool AllocInputBuffer(const uint8_t *data, int32_t len, amf_pts pts,
                        amf::AMFBufferPtr &out) {
    if (!context_ || !data || len <= 0)
      return false;
    constexpr amf_size kPadding = 64;
    amf::AMFBufferPtr buf;
    AMF_RESULT res = context_->AllocBuffer(
        amf::AMF_MEMORY_HOST, static_cast<amf_size>(len) + kPadding, &buf);
    if (res != AMF_OK || !buf)
      return false;
    auto *dst = static_cast<uint8_t *>(buf->GetNative());
    if (!dst)
      return false;
    std::memcpy(dst, data, static_cast<size_t>(len));
    std::memset(dst + len, 0, kPadding);
    buf->SetSize(static_cast<amf_size>(len));
    buf->SetPts(pts);
    out = buf;
    return true;
  }
  bool CreateDecoderComponent(bool want_main10) {
    const wchar_t *comp_id = nullptr;
    using_main10_component_ = false;
    const bool use_legacy_main10 = (want_main10 && legacy_no_bitness_detect_);
    switch (format_) {
    case H264:
      comp_id = AMFVideoDecoderUVD_H264_AVC;
      break;
    case H265:
      comp_id = use_legacy_main10 ? AMFVideoDecoderHW_H265_MAIN10
                                  : AMFVideoDecoderHW_H265_HEVC;
      break;
    case AV1:
      comp_id = AMFVideoDecoderHW_AV1;
      break;
    default:
      return false;
    }

    AMF_RESULT res =
        factory_.GetFactory()->CreateComponent(context_, comp_id, &decoder_);
    if ((res != AMF_OK || !decoder_) && format_ == H265 && use_legacy_main10) {
      LOG_WARN("AMFVideoDecoderHW_H265_MAIN10 unavailable (" +
               std::to_string(res) + "); falling back to H265_HEVC");
      res = factory_.GetFactory()->CreateComponent(
          context_, AMFVideoDecoderHW_H265_HEVC, &decoder_);
    }
    if (res != AMF_OK || !decoder_) {
      LOG_ERROR("AMF CreateComponent failed for decoder codec " +
                std::to_string(format_) + ": " + std::to_string(res));
      return false;
    }
    using_main10_component_ =
        (format_ == H265 && comp_id == AMFVideoDecoderHW_H265_MAIN10);
    return true;
  }

  bool InitDecoderComponent(amf::AMF_SURFACE_FORMAT surf_fmt, int32_t init_w,
                            int32_t init_h) {
    int32_t w = std::max<int32_t>(init_w, kInitialAllocWidth);
    int32_t h = std::max<int32_t>(init_h, kInitialAllocHeight);
    bool low_lat = (max_display_delay_ == 0);
    decoder_->SetProperty(AMF_TIMESTAMP_MODE,
                          static_cast<amf_int64>(AMF_TS_DECODE));
    // Keep AMF_VIDEO_DECODER_SURFACE_COPY disabled across both 8-bit NV12 and
    // 10-bit P010 / AMF_SURFACE_UNKNOWN streams. AMD AMF's internal
    // SURFACE_COPY CreateTexture2D fails with E_INVALIDARG (0x80070057 ->
    // AMF_DIRECTX_FAILED 18) in QueryOutput on both P010 and non-1080p 8-bit
    // NV12 (e.g. 2560x1600 on AMD iGPU runtime 1.4.34). EmitSurface already
    // holds AMFSurfacePtr alive across AMFDX11Locker + YUV->BGRA + Flush() +
    // EndQuery() + Query(), so no extra AMF internal surface copy is needed.
    decoder_->SetProperty(AMF_VIDEO_DECODER_SURFACE_COPY, false);
    decoder_->SetProperty(AMF_VIDEO_DECODER_LOW_LATENCY, low_lat);
    decoder_->SetProperty(
        AMF_VIDEO_DECODER_REORDER_MODE,
        static_cast<amf_int64>(low_lat ? AMF_VIDEO_DECODER_MODE_LOW_LATENCY
                                       : AMF_VIDEO_DECODER_MODE_REGULAR));
    decoder_->SetProperty(AMF_VIDEO_DECODER_ADAPTIVE_RESOLUTION_CHANGE, true);
    decoder_->SetProperty(AMF_VIDEO_DECODER_ALLOC_SIZE, AMFConstructSize(w, h));

    // Provide sufficient DPB + transit headroom for high-FPS 10-bit HEVC
    // streams, stepping down gracefully on tighter VRAM budgets (0 = AMF auto).
    const amf_int64 pool_candidates[] = {24, 16, 0};
    for (amf_int64 pool : pool_candidates) {
      decoder_->SetProperty(AMF_VIDEO_DECODER_SURFACE_POOL_SIZE, pool);
      AMF_RESULT res = decoder_->Init(surf_fmt, w, h);
      if (res == AMF_OK) {
        dpb_surfaces_ = static_cast<int32_t>(pool > 0 ? pool : 16);
        active_init_fmt_ = surf_fmt;
        alloc_w_ = w;
        alloc_h_ = h;
        decoder_inited_ = true;
        return true;
      }
      LOG_WARN("AMF decoder Init failed (fmt=" + std::to_string(surf_fmt) +
               ", size=" + std::to_string(w) + "x" + std::to_string(h) +
               ", pool=" + std::to_string(pool) + "): " + std::to_string(res));
    }

    LOG_ERROR("All AMF decoder init attempts failed for fmt=" +
              std::to_string(surf_fmt));
    return false;
  }

  bool ReinitDecoder(amf::AMF_SURFACE_FORMAT target_fmt, int32_t new_w,
                     int32_t new_h, AmfNativeDecodeCallback callback, void *obj,
                     uint64_t t_start) {
    if (decoder_ && decoder_inited_) {
      decoder_->Drain();
      for (int i = 0; i < 16; ++i) {
        amf::AMFDataPtr out;
        AMF_RESULT dres = decoder_->QueryOutput(&out);
        if (dres == AMF_OK && out) {
          if (callback) {
            EmitSurface(out, callback, obj, t_start);
          }
          continue;
        }
        if (dres == AMF_REPEAT) {
          Sleep(1);
          continue;
        }
        break;
      }
      decoder_->Terminate();
      decoder_ = nullptr;
      decoder_inited_ = false;
    }
    consecutive_empty_packets_ = 0;
    consecutive_query_errors_ = 0;
    consecutive_submit_stalls_ = 0;
    if (!CreateDecoderComponent(target_fmt == amf::AMF_SURFACE_P010)) {
      return false;
    }
    amf::AMF_SURFACE_FORMAT init_fmt =
        (format_ == H265 && !legacy_no_bitness_detect_)
            ? amf::AMF_SURFACE_UNKNOWN
            : target_fmt;
    if (!InitDecoderComponent(init_fmt, new_w, new_h)) {
      if ((init_fmt == amf::AMF_SURFACE_UNKNOWN &&
           InitDecoderComponent(target_fmt, new_w, new_h)) ||
          (target_fmt == amf::AMF_SURFACE_P010 &&
           InitDecoderComponent(amf::AMF_SURFACE_NV12, new_w, new_h))) {
        LOG_WARN("AMF decoder Reinit fell back to fmt=" +
                 std::to_string(active_init_fmt_));
        return true;
      }
      return false;
    }
    return true;
  }

  bool HandleResolutionChange(AMF_RESULT reason,
                              AmfNativeDecodeCallback callback, void *obj,
                              uint64_t t_start) {
    AMFSize cur_size = AMFConstructSize(0, 0);
    if (decoder_) {
      decoder_->GetProperty(AMF_VIDEO_DECODER_CURRENT_SIZE, &cur_size);
    }
    amf::AMF_SURFACE_FORMAT target_fmt = active_init_fmt_;
    if (target_fmt == amf::AMF_SURFACE_UNKNOWN) {
      target_fmt = amf::AMF_SURFACE_NV12;
    }
    if (decoder_) {
      amf_int64 detected_fmt = amf::AMF_SURFACE_UNKNOWN;
      if (decoder_->GetProperty(AMF_VIDEO_DECODER_OUTPUT_FORMAT,
                                &detected_fmt) == AMF_OK &&
          (detected_fmt == amf::AMF_SURFACE_P010 ||
           detected_fmt == amf::AMF_SURFACE_NV12)) {
        target_fmt = static_cast<amf::AMF_SURFACE_FORMAT>(detected_fmt);
      }
    }

    int32_t new_w = static_cast<int32_t>(cur_size.width);
    int32_t new_h = static_cast<int32_t>(cur_size.height);
    if (new_w <= 0 || new_h <= 0) {
      new_w = std::max<int32_t>(alloc_w_, kFallbackLargeWidth);
      new_h = std::max<int32_t>(alloc_h_, kFallbackLargeHeight);
    }
    // Grow allocation ceiling monotonically so subsequent smaller/larger swings
    // reuse surfaces without thrashing.
    int32_t target_w = std::max<int32_t>(new_w, alloc_w_);
    int32_t target_h = std::max<int32_t>(new_h, alloc_h_);

    reconfig_count_++;

    // Per AMF Result.h: AMF_RESOLUTION_UPDATED can use ReInit if it fits within
    // the current allocation, whereas AMF_RESOLUTION_CHANGED requires full
    // Drain/Terminate/Init with the larger surface allocation.
    if (reason == AMF_RESOLUTION_UPDATED && decoder_ && new_w <= alloc_w_ &&
        new_h <= alloc_h_ && target_fmt == active_init_fmt_) {
      AMF_RESULT r = decoder_->ReInit(new_w, new_h);
      if (r == AMF_OK) {
        LOG_INFO("AMF decoder ReInit (AMF_RESOLUTION_UPDATED) -> " +
                 std::to_string(new_w) + "x" + std::to_string(new_h));
        return true;
      }
      LOG_WARN("AMF decoder ReInit failed (" + std::to_string(r) +
               "); performing full Terminate/Init");
    }

    LOG_INFO("AMF decoder resolution/format change (res=" +
             std::to_string(reason) + "): reinitializing to " +
             std::to_string(target_w) + "x" + std::to_string(target_h) +
             " fmt=" + std::to_string(target_fmt));
    return ReinitDecoder(target_fmt, target_w, target_h, callback, obj,
                         t_start);
  }

  int DrainReadyOutputs(AmfNativeDecodeCallback callback, void *obj,
                        uint64_t t_start, bool *needs_resubmit = nullptr,
                        bool *fatal_error = nullptr) {
    int count = 0;
    for (int i = 0; i < 8; ++i) {
      amf::AMFDataPtr data;
      AMF_RESULT res = decoder_->QueryOutput(&data);
      last_query_res_ = res;
      if (res == AMF_OK && data) {
        if (EmitSurface(data, callback, obj, t_start)) {
          consecutive_query_errors_ = 0;
          count++;
        }
        continue;
      }
      if (res == AMF_RESOLUTION_CHANGED || res == AMF_RESOLUTION_UPDATED) {
        if (HandleResolutionChange(res, callback, obj, t_start)) {
          if (needs_resubmit) {
            *needs_resubmit = true;
          }
        }
        break;
      }
      if (res != AMF_REPEAT && res != AMF_OK && res != AMF_EOF) {
        error_count_++;
        consecutive_query_errors_++;
        LOG_WARN("AMF decoder QueryOutput returned " + std::to_string(res));
        if (fatal_error &&
            (res == AMF_DIRECTX_FAILED || consecutive_query_errors_ >= 3)) {
          *fatal_error = true;
        }
      }
      break;
    }
    return count;
  }

  bool EmitSurface(const amf::AMFDataPtr &data,
                   AmfNativeDecodeCallback callback, void *obj,
                   uint64_t t_start) {
    amf::AMFSurfacePtr surface(data);
    if (!surface) {
      LOG_WARN("AMF EmitSurface: QueryOutput data is not an AMFSurface");
      return false;
    }

    if (surface->GetMemoryType() != amf::AMF_MEMORY_DX11) {
      AMF_RESULT cres = surface->Convert(amf::AMF_MEMORY_DX11);
      if (cres != AMF_OK) {
        LOG_WARN("AMF EmitSurface: Convert(DX11) failed: " +
                 std::to_string(cres));
        error_count_++;
        return false;
      }
      direct_interop_ = false;
    } else {
      direct_interop_ = true;
    }

    amf::AMFPlane *plane0 = surface->GetPlaneAt(0);
    if (!plane0) {
      LOG_WARN("AMF EmitSurface: GetPlaneAt(0) returned null");
      return false;
    }
    auto *src_tex = static_cast<ID3D11Texture2D *>(plane0->GetNative());
    if (!src_tex) {
      LOG_WARN("AMF EmitSurface: plane0 GetNative() returned null");
      return false;
    }

    int32_t w = plane0->GetWidth();
    int32_t h = plane0->GetHeight();
    if (w <= 0 || h <= 0) {
      D3D11_TEXTURE2D_DESC d{};
      src_tex->GetDesc(&d);
      w = static_cast<int32_t>(d.Width);
      h = static_cast<int32_t>(d.Height);
    }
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

    amf::AMF_SURFACE_FORMAT sfmt = surface->GetFormat();
    D3D11_TEXTURE2D_DESC src_desc{};
    src_tex->GetDesc(&src_desc);
    bool is_p010 = (sfmt == amf::AMF_SURFACE_P010 ||
                    src_desc.Format == DXGI_FORMAT_P010);
    bit_depth_ = is_p010 ? 10 : 8;
    chroma_format_ = 1; // 4:2:0

    amf_int64 primaries = AMF_COLOR_PRIMARIES_UNDEFINED;
    amf_int64 transfer = AMF_COLOR_TRANSFER_CHARACTERISTIC_UNDEFINED;
    surface->GetProperty(AMF_VIDEO_DECODER_COLOR_PRIMARIES, &primaries);
    if (primaries == AMF_COLOR_PRIMARIES_UNDEFINED) {
      decoder_->GetProperty(AMF_VIDEO_DECODER_COLOR_PRIMARIES, &primaries);
    }
    surface->GetProperty(AMF_VIDEO_DECODER_COLOR_TRANSFER_CHARACTERISTIC,
                         &transfer);
    if (transfer == AMF_COLOR_TRANSFER_CHARACTERISTIC_UNDEFINED) {
      decoder_->GetProperty(AMF_VIDEO_DECODER_COLOR_TRANSFER_CHARACTERISTIC,
                            &transfer);
    }
    is_hdr10_ = is_p010 &&
                (transfer == AMF_COLOR_TRANSFER_CHARACTERISTIC_SMPTE2084 ||
                 primaries == AMF_COLOR_PRIMARIES_BT2020);

    uint64_t t_dec_done = qpc_now();
    uint32_t dec_us = qpc_diff_us(t_start, t_dec_done);

    ID3D11Texture2D *dst_bgra = nullptr;
    {
      // Hold AMF's DX11 lock only while submitting immediate-context commands
      // so AMF's internal decode thread is not stalled during GPU query wait.
      amf::AMFContext::AMFDX11Locker dx11_lock(context_);

      if (!native_->EnsureTexture(w, h)) {
        error_count_++;
        return false;
      }
      native_->next();
      dst_bgra = native_->GetCurrentTexture();
      if (!dst_bgra) {
        error_count_++;
        return false;
      }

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
        LOG_ERROR("AMF decoder GPU YUV->BGRA conversion failed");
        return false;
      }

      native_->context_->Flush();
      native_->EndQuery();
    }
    if (!native_->Query()) {
      error_count_++;
      LOG_ERROR("AMF decoder GPU conversion query timed out");
      return false;
    }

    uint64_t t_conv_done = qpc_now();
    uint32_t conv_us = qpc_diff_us(t_dec_done, t_conv_done);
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
  amf::AMF_SURFACE_FORMAT active_init_fmt_ = amf::AMF_SURFACE_UNKNOWN;
  bool decoder_inited_ = false;
  bool using_main10_component_ = false;
  bool legacy_no_bitness_detect_ = false;
  int32_t alloc_w_ = kInitialAllocWidth;
  int32_t alloc_h_ = kInitialAllocHeight;
  int32_t width_ = 0;
  int32_t height_ = 0;
  int32_t bit_depth_ = 8;
  int32_t chroma_format_ = 1;
  bool is_hdr10_ = false;
  int32_t dpb_surfaces_ = 0;
  uint32_t max_display_delay_ = 0;
  bool direct_interop_ = true;

  uint64_t packet_index_ = 0;
  uint64_t frames_decoded_ = 0;
  uint64_t reconfig_count_ = 0;
  uint64_t error_count_ = 0;
  uint32_t last_decode_us_ = 0;
  uint32_t last_convert_us_ = 0;
  uint32_t avg_decode_us_ = 0;
  int consecutive_empty_packets_ = 0;
  int consecutive_query_errors_ = 0;
  int consecutive_submit_stalls_ = 0;
  AMF_RESULT last_query_res_ = AMF_OK;

  std::unique_ptr<NativeDevice> native_;
  AMFFactoryHelper factory_;
  bool factory_inited_ = false;
  amf::AMFContextPtr context_;
  amf::AMFComponentPtr decoder_;
};

} // namespace

extern "C" {

void *amf_dec_native_new_decoder(void *device, int64_t luid,
                                 int32_t dataFormat) {
  try {
    auto dec = std::make_unique<AmfNativeDecoder>();
    if (!dec->Init(device, luid, dataFormat)) {
      return nullptr;
    }
    return dec.release();
  } catch (const std::exception &e) {
    LOG_ERROR(std::string("amf_dec_native_new_decoder exception: ") + e.what());
    return nullptr;
  } catch (...) {
    LOG_ERROR("amf_dec_native_new_decoder unknown exception");
    return nullptr;
  }
}

int amf_dec_native_decode(void *decoder, const uint8_t *data, int32_t len,
                          AmfNativeDecodeCallback callback, void *obj) {
  if (!decoder)
    return -1;
  try {
    return static_cast<AmfNativeDecoder *>(decoder)->Decode(data, len, callback,
                                                            obj);
  } catch (...) {
    return -1;
  }
}

int amf_dec_native_flush(void *decoder, AmfNativeDecodeCallback callback,
                         void *obj) {
  if (!decoder)
    return -1;
  try {
    return static_cast<AmfNativeDecoder *>(decoder)->Flush(callback, obj);
  } catch (...) {
    return -1;
  }
}

int amf_dec_native_set_max_display_delay(void *decoder, uint32_t max_delay) {
  if (!decoder)
    return -1;
  return static_cast<AmfNativeDecoder *>(decoder)->SetMaxDisplayDelay(
      max_delay);
}

int amf_dec_native_get_telemetry(void *decoder, AmfNativeDecTelemetry *out) {
  if (!decoder)
    return -1;
  return static_cast<AmfNativeDecoder *>(decoder)->GetTelemetry(out);
}

void amf_dec_native_destroy_decoder(void *decoder) {
  if (!decoder)
    return;
  delete static_cast<AmfNativeDecoder *>(decoder);
}

} // extern "C"
