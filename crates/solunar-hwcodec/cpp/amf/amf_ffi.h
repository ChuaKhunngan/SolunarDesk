// SPDX-License-Identifier: AGPL-3.0-only
// Originally based on RustDesk hwcodec; modified and extended by SolunarDesk Contributors (2026).

#ifndef AMF_FFI_H
#define AMF_FFI_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef void (*AmfNativeEncodeCallback)(const uint8_t *data, int len, int key,
                                        const void *obj, int64_t pts);

typedef void (*AmfNativeDecodeCallback)(void *texture, const void *obj);

// Runtime encoder control parameters for upper-layer adaptive pacing / SLNP.
// Identical semantics to NvencNativeRuntimeParams.
typedef struct AmfNativeRuntimeParams {
  int32_t kbitrate;        // >0: update target bitrate (kbps); <=0: unchanged
  int32_t framerate;       // >0: update framerate (fps); <=0: unchanged
  int32_t vbv_window_ms;   // >0: explicit VBV window (ms); 0: auto; <0: unchanged
  int32_t max_frame_bytes; // >0: cap frame size (bytes); -1: clear cap; 0: unchanged
  int32_t min_qp;          // 0..51: set min QP; -2: disable; -1: unchanged
  int32_t max_qp;          // 1..51: set max QP; -2: disable; -1: unchanged
  int32_t force_idr;       // !=0: force next frame to be IDR with inline headers
} AmfNativeRuntimeParams;

// Hardware encoder telemetry snapshot for closed-loop pacing / SLNP feedback.
typedef struct AmfNativeTelemetry {
  uint64_t frames_encoded;
  uint64_t idr_count;
  uint64_t reconfig_count;
  uint32_t last_encode_us;
  uint32_t last_convert_us;
  uint32_t avg_encode_us;
  uint32_t last_frame_bytes;
  uint32_t last_frame_qp;
  uint32_t last_frame_satd;
  int32_t last_frame_is_key;
  int32_t current_bitrate_kbps;
  int32_t current_framerate;
  uint32_t current_vbv_bits;
  uint32_t current_max_frame_bytes;
  int32_t current_min_qp; // -1 if disabled
  int32_t current_max_qp; // -1 if disabled
} AmfNativeTelemetry;

// Hardware decoder telemetry snapshot for closed-loop pacing / SLNP feedback.
typedef struct AmfNativeDecTelemetry {
  uint64_t frames_decoded;
  uint64_t reconfig_count;
  uint64_t error_count;
  uint32_t last_decode_us;
  uint32_t last_convert_us;
  uint32_t avg_decode_us;
  int32_t width;
  int32_t height;
  int32_t bit_depth;         // 8 or 10
  int32_t chroma_format;     // 1 = 4:2:0, 3 = 4:4:4
  int32_t is_hdr10;          // 1 if BT.2020 + ST.2084 PQ
  int32_t dpb_surfaces;
  uint32_t max_display_delay;
  int32_t direct_interop;    // 1 if zero-copy D3D11 surface path is active
} AmfNativeDecTelemetry;

int amf_driver_support();

// --- Native D3D11 + AMF v1.5.3 zero-copy encoder ---
// flags: bit0 = i444, bit1 = hdr10 (10-bit BT.2020 PQ), bit2 = sdr10 (10-bit BT.709)
void *amf_enc_native_new_encoder(void *device, int64_t luid, int32_t dataFormat,
                                 int32_t width, int32_t height,
                                 int32_t kbitrate, int32_t framerate,
                                 int32_t gop, int32_t flags);
int amf_enc_native_encode(void *encoder, void *tex,
                          AmfNativeEncodeCallback callback, void *obj,
                          int64_t ms);
int amf_enc_native_encode_repeat(void *encoder,
                                 AmfNativeEncodeCallback callback, void *obj,
                                 int64_t ms);
int amf_enc_native_set_bitrate(void *encoder, int32_t kbitrate);
int amf_enc_native_set_framerate(void *encoder, int32_t framerate);
int amf_enc_native_force_idr(void *encoder);
int amf_enc_native_set_runtime_params(void *encoder,
                                      const AmfNativeRuntimeParams *params);
int amf_enc_native_get_telemetry(void *encoder, AmfNativeTelemetry *out);
void amf_enc_native_destroy_encoder(void *encoder);

// --- Native D3D11 + AMF v1.5.3 zero-copy decoder ---
void *amf_dec_native_new_decoder(void *device, int64_t luid,
                                 int32_t dataFormat);
int amf_dec_native_decode(void *decoder, const uint8_t *data, int32_t len,
                          AmfNativeDecodeCallback callback, void *obj);
int amf_dec_native_flush(void *decoder, AmfNativeDecodeCallback callback,
                         void *obj);
int amf_dec_native_set_max_display_delay(void *decoder, uint32_t max_delay);
int amf_dec_native_get_telemetry(void *decoder, AmfNativeDecTelemetry *out);
void amf_dec_native_destroy_decoder(void *decoder);

#ifdef __cplusplus
}
#endif

#endif // AMF_FFI_H
