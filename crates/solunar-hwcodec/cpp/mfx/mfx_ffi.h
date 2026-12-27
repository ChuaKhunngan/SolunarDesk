// SPDX-License-Identifier: AGPL-3.0-only
// Originally based on RustDesk hwcodec; modified and extended by SolunarDesk Contributors (2026).

#ifndef MFX_FFI_H
#define MFX_FFI_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef void (*QsvNativeEncodeCallback)(const uint8_t *data, int len, int key,
                                        const void *obj, int64_t pts);

typedef void (*QsvNativeDecodeCallback)(void *texture, const void *obj);

typedef struct QsvNativeRuntimeParams {
  int32_t kbitrate;        // >0 updates bitrate (kbps), 0 keeps current
  int32_t framerate;       // >0 updates framerate (fps), 0 keeps current
  int32_t vbv_window_ms;   // >0 explicit ms, 0 auto (~1.5 frames), -1 keeps
  int32_t max_frame_bytes; // >0 sets cap, -1 clears cap, 0 keeps current
  int32_t min_qp;          // 0..=51 sets min QP, -2 disables, -1 keeps current
  int32_t max_qp;          // 1..=51 sets max QP, -2 disables, -1 keeps current
  int32_t force_idr;       // non-zero forces next frame to be an IDR keyframe
} QsvNativeRuntimeParams;

typedef struct QsvNativeTelemetry {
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
  int32_t current_min_qp;
  int32_t current_max_qp;
} QsvNativeTelemetry;

typedef struct QsvNativeDecTelemetry {
  uint64_t frames_decoded;
  uint64_t reconfig_count;
  uint64_t error_count;
  uint32_t last_decode_us;
  uint32_t last_convert_us;
  uint32_t avg_decode_us;
  int32_t width;
  int32_t height;
  int32_t bit_depth;
  int32_t chroma_format;
  int32_t is_hdr10;
  int32_t dpb_surfaces;
  uint32_t max_display_delay;
  int32_t direct_interop;
} QsvNativeDecTelemetry;

int mfx_driver_support();
int64_t qsv_find_intel_adapter_luid(char *desc_buf, int desc_buf_len);

void *qsv_enc_native_new_encoder(void *device, int64_t luid, int32_t dataFormat,
                                 int32_t width, int32_t height,
                                 int32_t kbitrate, int32_t framerate,
                                 int32_t gop, int32_t flags);
int qsv_enc_native_encode(void *encoder, void *tex,
                          QsvNativeEncodeCallback callback, void *obj,
                          int64_t ms);
int qsv_enc_native_encode_repeat(void *encoder,
                                 QsvNativeEncodeCallback callback, void *obj,
                                 int64_t ms);
int qsv_enc_native_set_bitrate(void *encoder, int32_t kbitrate);
int qsv_enc_native_set_framerate(void *encoder, int32_t framerate);
int qsv_enc_native_force_idr(void *encoder);
int qsv_enc_native_set_runtime_params(void *encoder,
                                      const QsvNativeRuntimeParams *params);
int qsv_enc_native_get_telemetry(void *encoder, QsvNativeTelemetry *out);
void qsv_enc_native_destroy_encoder(void *encoder);

void *qsv_dec_native_new_decoder(void *device, int64_t luid,
                                 int32_t dataFormat);
int qsv_dec_native_decode(void *decoder, const uint8_t *data, int32_t len,
                          QsvNativeDecodeCallback callback, void *obj);
int qsv_dec_native_flush(void *decoder, QsvNativeDecodeCallback callback,
                         void *obj);
int qsv_dec_native_set_max_display_delay(void *decoder, uint32_t max_delay);
int qsv_dec_native_get_telemetry(void *decoder, QsvNativeDecTelemetry *out);
void qsv_dec_native_destroy_decoder(void *decoder);

#ifdef __cplusplus
}
#endif

#endif // MFX_FFI_H
