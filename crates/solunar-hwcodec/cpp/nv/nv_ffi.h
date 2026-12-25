#ifndef NV_FFI_H
#define NV_FFI_H

#include <stdint.h>

typedef void (*NvencNativeEncodeCallback)(const uint8_t *data, int32_t len,
                                          int32_t key, const void *obj,
                                          int64_t pts);

int nv_encode_driver_support();

int nv_decode_driver_support();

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

void nvenc_native_destroy_encoder(void *encoder);

#endif // NV_FFI_H
