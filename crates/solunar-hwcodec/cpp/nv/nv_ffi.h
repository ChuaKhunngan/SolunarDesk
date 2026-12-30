// SPDX-License-Identifier: AGPL-3.0-only
// Originally based on RustDesk hwcodec; modified and extended by SolunarDesk Contributors (2026).

#ifndef NV_FFI_H
#define NV_FFI_H

#include <stdint.h>

typedef void (*NvencNativeEncodeCallback)(const uint8_t *data, int32_t len,
                                          int32_t key, const void *obj,
                                          int64_t pts);

typedef void (*NvdecNativeDecodeCallback)(void *texture, const void *obj);

// Runtime control parameters for native NVENC (reserved for upper-layer
// adaptive frame pacing & SLNP closed-loop controller).
typedef struct NvencNativeRuntimeParams {
  int32_t kbitrate;        // >0: update target bitrate (kbps); 0: keep current
  int32_t framerate;       // >0: update target framerate (fps); 0: keep current
  int32_t vbv_window_ms;   // >0: explicit VBV buffer duration (ms); 0: auto (~1.5 frames); -1: keep
  int32_t max_frame_bytes; // >0: cap VBV/frame size (bytes); -1: clear cap; 0: keep
  int32_t min_qp;          // 0..51: enable QP floor; -2: disable; -1: keep
  int32_t max_qp;          // 1..51: enable QP ceiling; -2: disable; -1: keep
  int32_t force_idr;       // !=0: force IDR + SPS/PPS on next encoded frame
} NvencNativeRuntimeParams;

// Hardware telemetry snapshot from native NVENC.
typedef struct NvencNativeTelemetry {
  uint64_t frames_encoded;
  uint64_t idr_count;
  uint64_t reconfig_count;
  uint32_t last_encode_us;       // NVENC HW encode + lock time (us)
  uint32_t last_convert_us;      // D3D11 color/scale conversion time (us)
  uint32_t avg_encode_us;        // EMA of last_encode_us (us)
  uint32_t last_frame_bytes;
  uint32_t last_frame_qp;        // NV_ENC_LOCK_BITSTREAM::frameAvgQP
  uint32_t last_frame_satd;      // NV_ENC_LOCK_BITSTREAM::frameSatd
  uint32_t last_frame_is_key;    // 1 if IDR/I, 0 otherwise
  int32_t current_bitrate_kbps;
  int32_t current_framerate;
  uint32_t current_vbv_bits;
  uint32_t current_max_frame_bytes;
  int32_t current_min_qp;        // -1 if disabled
  int32_t current_max_qp;        // -1 if disabled
} NvencNativeTelemetry;

// Hardware telemetry snapshot from native NVDEC.
typedef struct NvdecNativeTelemetry {
  uint64_t frames_decoded;
  uint64_t reconfig_count;
  uint64_t error_count;
  uint32_t last_decode_us;       // cuvidParseVideoData + HW decode + map time (us)
  uint32_t last_convert_us;      // CUDA YUV->BGRA + D3D11 interop copy time (us)
  uint32_t avg_decode_us;        // EMA of total decode+convert time (us)
  int32_t width;
  int32_t height;
  int32_t bit_depth;             // 8 or 10
  int32_t chroma_format;         // 1 = 4:2:0, 3 = 4:4:4
  int32_t is_hdr10;              // 1 if BT.2020 + SMPTE ST 2084 PQ
  int32_t dpb_surfaces;
  uint32_t max_display_delay;
  int32_t direct_interop;        // 1 if direct zero-copy onto D3D11 ring, 0 if staging copy
} NvdecNativeTelemetry;

typedef struct NvHwCaps {
  int32_t enc_10bit;
  int32_t enc_i444_8bit;
  int32_t enc_i444_10bit;
  int32_t dec_10bit;
  int32_t dec_i444_8bit;
  int32_t dec_i444_10bit;
} NvHwCaps;

int nv_encode_driver_support();

int nv_decode_driver_support();

int nv_query_hw_caps(NvHwCaps *out);

// --- Native NVENC Encoder ---
void *nvenc_native_new_encoder(void *handle, int64_t luid, int32_t dataFormat,
                               int32_t width, int32_t height, int32_t kbitrate,
                               int32_t framerate, int32_t gop, int32_t flags);

int nvenc_native_encode(void *encoder, void *tex,
                        NvencNativeEncodeCallback callback, const void *obj,
                        int64_t ms);

int nvenc_native_encode_repeat(void *encoder,
                               NvencNativeEncodeCallback callback,
                               const void *obj, int64_t ms);

int nvenc_native_set_bitrate(void *encoder, int32_t kbs);

int nvenc_native_set_framerate(void *encoder, int32_t framerate);

int nvenc_native_force_idr(void *encoder);

int nvenc_native_set_runtime_params(void *encoder,
                                    const NvencNativeRuntimeParams *params);

int nvenc_native_get_telemetry(void *encoder, NvencNativeTelemetry *out);

void nvenc_native_destroy_encoder(void *encoder);

// --- Native NVDEC Decoder ---
void *nvdec_native_new_decoder(void *handle, int64_t luid, int32_t dataFormat);

int nvdec_native_decode(void *decoder, const uint8_t *data, int32_t length,
                        NvdecNativeDecodeCallback callback, const void *obj);

int nvdec_native_flush(void *decoder, NvdecNativeDecodeCallback callback,
                       const void *obj);

int nvdec_native_set_max_display_delay(void *decoder, uint32_t max_delay);

int nvdec_native_get_telemetry(void *decoder, NvdecNativeTelemetry *out);

void nvdec_native_destroy_decoder(void *decoder);

#endif // NV_FFI_H
