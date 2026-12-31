// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 SolunarDesk Contributors (ChuaKhunngan/SolunarDesk)

// Native Direct3D11 + NVDEC (nvcuda.dll + nvcuvid.dll) zero-copy decoder for
// Windows NVIDIA GPUs. Bypasses FFmpeg entirely on the hot path while supporting
// H.264 / H.265 (HEVC) / AV1, 8-bit NV12, 10-bit P016 (SDR BT.709 & HDR10
// BT.2020 PQ->sRGB tone-map), 8-bit YUV444, and 10-bit YUV444_16Bit directly
// into D3D11 BGRA8 textures in VRAM with zero CPU/PCIe round-trip.

#include "platform/win/win.h"

#define FFNV_LOG_FUNC
#define FFNV_DEBUG_LOG_FUNC
#include <dynlink_loader.h>

#include <algorithm>
#include <cstdint>
#include <cstring>
#include <string>
#include <unordered_map>
#include <vector>

#include "common.h"
extern "C" {
#include "nv_ffi.h"
}

#define LOG_MODULE "NVDEC_NATIVE"
#include "log.h"

namespace {

static int64_t QpcNow() {
  LARGE_INTEGER li;
  QueryPerformanceCounter(&li);
  return li.QuadPart;
}

static uint32_t QpcElapsedUs(int64_t start, int64_t end) {
  static int64_t freq = []() {
    LARGE_INTEGER f;
    QueryPerformanceFrequency(&f);
    return f.QuadPart > 0 ? f.QuadPart : 1LL;
  }();
  if (end <= start) return 0;
  int64_t us = ((end - start) * 1000000LL) / freq;
  return us > UINT32_MAX ? UINT32_MAX : static_cast<uint32_t>(us);
}

// Embedded PTX 6.0 (sm_50+, 64-bit) GPU color conversion kernels.
// Runs entirely in GPU VRAM without requiring nvcc or external CUDA toolkits.
static const char *const kNvdecColorPtxParts[] = {
R"PTX(
.version 6.0
.target sm_50
.address_size 64

// 1) NV12 (8-bit 4:2:0 semi-planar) -> BGRA8 with configurable color matrix
.visible .entry nvdec_nv12_to_bgra(
    .param .u64 p_src,
    .param .s32 p_pitch,
    .param .s32 p_uv_offset,
    .param .u64 p_bgra,
    .param .s32 p_bgra_pitch,
    .param .s32 p_width,
    .param .s32 p_height,
    .param .f32 p_y_off,
    .param .f32 p_y_scale,
    .param .f32 p_cr_r,
    .param .f32 p_cb_g,
    .param .f32 p_cr_g,
    .param .f32 p_cb_b
) {
    .reg .pred %p<3>;
    .reg .b32 %r<20>;
    .reg .f32 %f<16>;
    .reg .b64 %rd<10>;

    mov.u32 %r1, %ctaid.x;
    mov.u32 %r2, %ntid.x;
    mov.u32 %r3, %tid.x;
    mad.lo.s32 %r4, %r1, %r2, %r3; // x

    mov.u32 %r5, %ctaid.y;
    mov.u32 %r6, %ntid.y;
    mov.u32 %r7, %tid.y;
    mad.lo.s32 %r8, %r5, %r6, %r7; // y

    ld.param.s32 %r9, [p_width];
    ld.param.s32 %r10, [p_height];
    setp.ge.s32 %p1, %r4, %r9;
    setp.ge.s32 %p2, %r8, %r10;
    or.pred %p1, %p1, %p2;
    @%p1 bra DONE_NV12;

    ld.param.u64 %rd1, [p_src];
    ld.param.s32 %r11, [p_pitch];
    ld.param.s32 %r12, [p_uv_offset];

    // Load Y
    mul.wide.s32 %rd2, %r8, %r11;
    cvt.s64.s32 %rd3, %r4;
    add.s64 %rd4, %rd1, %rd2;
    add.s64 %rd4, %rd4, %rd3;
    ld.global.u8 %r13, [%rd4];

    // Load U, V
    shr.s32 %r14, %r8, 1;
    and.b32 %r15, %r4, -2;
    mul.wide.s32 %rd5, %r14, %r11;
    cvt.s64.s32 %rd6, %r12;
    cvt.s64.s32 %rd7, %r15;
    add.s64 %rd8, %rd1, %rd6;
    add.s64 %rd8, %rd8, %rd5;
    add.s64 %rd8, %rd8, %rd7;
    ld.global.u8 %r16, [%rd8];
    ld.global.u8 %r17, [%rd8+1];

    cvt.rn.f32.u32 %f1, %r13;
    cvt.rn.f32.u32 %f2, %r16;
    cvt.rn.f32.u32 %f3, %r17;

    ld.param.f32 %f4, [p_y_off];
    ld.param.f32 %f5, [p_y_scale];
    ld.param.f32 %f6, [p_cr_r];
    ld.param.f32 %f7, [p_cb_g];
    ld.param.f32 %f8, [p_cr_g];
    ld.param.f32 %f9, [p_cb_b];

    sub.f32 %f1, %f1, %f4;
    mul.f32 %f1, %f1, %f5;
    sub.f32 %f2, %f2, 0f43000000; // - 128.0
    sub.f32 %f3, %f3, 0f43000000; // - 128.0

    // R, G, B
    fma.rn.f32 %f10, %f6, %f3, %f1;
    fma.rn.f32 %f11, %f7, %f2, %f1;
    fma.rn.f32 %f11, %f8, %f3, %f11;
    fma.rn.f32 %f12, %f9, %f2, %f1;

    max.f32 %f10, %f10, 0f00000000;
    min.f32 %f10, %f10, 0f437F0000;
    max.f32 %f11, %f11, 0f00000000;
    min.f32 %f11, %f11, 0f437F0000;
    max.f32 %f12, %f12, 0f00000000;
    min.f32 %f12, %f12, 0f437F0000;

    cvt.rni.u32.f32 %r13, %f10; // R
    cvt.rni.u32.f32 %r14, %f11; // G
    cvt.rni.u32.f32 %r15, %f12; // B
    mov.u32 %r16, 255;

    ld.param.u64 %rd1, [p_bgra];
    ld.param.s32 %r18, [p_bgra_pitch];
    mul.wide.s32 %rd2, %r8, %r18;
    shl.b32 %r19, %r4, 2;
    cvt.s64.s32 %rd3, %r19;
    add.s64 %rd4, %rd1, %rd2;
    add.s64 %rd4, %rd4, %rd3;

    st.global.u8 [%rd4], %r15;
    st.global.u8 [%rd4+1], %r14;
    st.global.u8 [%rd4+2], %r13;
    st.global.u8 [%rd4+3], %r16;

DONE_NV12:
    ret;
}
)PTX",
R"PTX(
// 2) P016 (10-bit MSB-aligned 4:2:0 semi-planar) -> BGRA8 (SDR)
.visible .entry nvdec_p016_to_bgra(
    .param .u64 p_src,
    .param .s32 p_pitch,
    .param .s32 p_uv_offset,
    .param .u64 p_bgra,
    .param .s32 p_bgra_pitch,
    .param .s32 p_width,
    .param .s32 p_height,
    .param .f32 p_y_off,
    .param .f32 p_y_scale,
    .param .f32 p_cr_r,
    .param .f32 p_cb_g,
    .param .f32 p_cr_g,
    .param .f32 p_cb_b
) {
    .reg .pred %p<3>;
    .reg .b32 %r<20>;
    .reg .f32 %f<16>;
    .reg .b64 %rd<10>;

    mov.u32 %r1, %ctaid.x;
    mov.u32 %r2, %ntid.x;
    mov.u32 %r3, %tid.x;
    mad.lo.s32 %r4, %r1, %r2, %r3; // x

    mov.u32 %r5, %ctaid.y;
    mov.u32 %r6, %ntid.y;
    mov.u32 %r7, %tid.y;
    mad.lo.s32 %r8, %r5, %r6, %r7; // y

    ld.param.s32 %r9, [p_width];
    ld.param.s32 %r10, [p_height];
    setp.ge.s32 %p1, %r4, %r9;
    setp.ge.s32 %p2, %r8, %r10;
    or.pred %p1, %p1, %p2;
    @%p1 bra DONE_P016;

    ld.param.u64 %rd1, [p_src];
    ld.param.s32 %r11, [p_pitch];
    ld.param.s32 %r12, [p_uv_offset];

    // Load Y (u16 at y*pitch + x*2)
    mul.wide.s32 %rd2, %r8, %r11;
    shl.b32 %r13, %r4, 1;
    cvt.s64.s32 %rd3, %r13;
    add.s64 %rd4, %rd1, %rd2;
    add.s64 %rd4, %rd4, %rd3;
    ld.global.u16 %r13, [%rd4];

    // Load U, V (u16 at uv_offset + (y>>1)*pitch + (x&~1)*2)
    shr.s32 %r14, %r8, 1;
    and.b32 %r15, %r4, -2;
    shl.b32 %r15, %r15, 1;
    mul.wide.s32 %rd5, %r14, %r11;
    cvt.s64.s32 %rd6, %r12;
    cvt.s64.s32 %rd7, %r15;
    add.s64 %rd8, %rd1, %rd6;
    add.s64 %rd8, %rd8, %rd5;
    add.s64 %rd8, %rd8, %rd7;
    ld.global.u16 %r16, [%rd8];
    ld.global.u16 %r17, [%rd8+2];

    // Scale 16-bit MSB-aligned [0..65535] -> [0..255.996] preserving 10-bit precision
    cvt.rn.f32.u32 %f1, %r13;
    cvt.rn.f32.u32 %f2, %r16;
    cvt.rn.f32.u32 %f3, %r17;
    mul.f32 %f1, %f1, 0f3B800000; // * (1/256)
    mul.f32 %f2, %f2, 0f3B800000;
    mul.f32 %f3, %f3, 0f3B800000;

    ld.param.f32 %f4, [p_y_off];
    ld.param.f32 %f5, [p_y_scale];
    ld.param.f32 %f6, [p_cr_r];
    ld.param.f32 %f7, [p_cb_g];
    ld.param.f32 %f8, [p_cr_g];
    ld.param.f32 %f9, [p_cb_b];

    sub.f32 %f1, %f1, %f4;
    mul.f32 %f1, %f1, %f5;
    sub.f32 %f2, %f2, 0f43000000;
    sub.f32 %f3, %f3, 0f43000000;

    fma.rn.f32 %f10, %f6, %f3, %f1;
    fma.rn.f32 %f11, %f7, %f2, %f1;
    fma.rn.f32 %f11, %f8, %f3, %f11;
    fma.rn.f32 %f12, %f9, %f2, %f1;

    max.f32 %f10, %f10, 0f00000000;
    min.f32 %f10, %f10, 0f437F0000;
    max.f32 %f11, %f11, 0f00000000;
    min.f32 %f11, %f11, 0f437F0000;
    max.f32 %f12, %f12, 0f00000000;
    min.f32 %f12, %f12, 0f437F0000;

    cvt.rni.u32.f32 %r13, %f10;
    cvt.rni.u32.f32 %r14, %f11;
    cvt.rni.u32.f32 %r15, %f12;
    mov.u32 %r16, 255;

    ld.param.u64 %rd1, [p_bgra];
    ld.param.s32 %r18, [p_bgra_pitch];
    mul.wide.s32 %rd2, %r8, %r18;
    shl.b32 %r19, %r4, 2;
    cvt.s64.s32 %rd3, %r19;
    add.s64 %rd4, %rd1, %rd2;
    add.s64 %rd4, %rd4, %rd3;

    st.global.u8 [%rd4], %r15;
    st.global.u8 [%rd4+1], %r14;
    st.global.u8 [%rd4+2], %r13;
    st.global.u8 [%rd4+3], %r16;

DONE_P016:
    ret;
}
)PTX",
R"PTX(
// 3) P016 HDR10 (exact 16-bit studio BT.2020 NCL + SMPTE ST 2084 PQ EOTF
//    -> BT.2020-to-Rec.709 gamut -> luminance-preserving soft shoulder
//    -> exact piecewise sRGB OETF) -> BGRA8
.visible .entry nvdec_p016_hdr10_to_bgra(
    .param .u64 p_src,
    .param .s32 p_pitch,
    .param .s32 p_uv_offset,
    .param .u64 p_bgra,
    .param .s32 p_bgra_pitch,
    .param .s32 p_width,
    .param .s32 p_height
) {
    .reg .pred %p<6>;
    .reg .b32 %r<20>;
    .reg .f32 %f<34>;
    .reg .b64 %rd<10>;

    mov.u32 %r1, %ctaid.x;
    mov.u32 %r2, %ntid.x;
    mov.u32 %r3, %tid.x;
    mad.lo.s32 %r4, %r1, %r2, %r3;

    mov.u32 %r5, %ctaid.y;
    mov.u32 %r6, %ntid.y;
    mov.u32 %r7, %tid.y;
    mad.lo.s32 %r8, %r5, %r6, %r7;

    ld.param.s32 %r9, [p_width];
    ld.param.s32 %r10, [p_height];
    setp.ge.s32 %p1, %r4, %r9;
    setp.ge.s32 %p2, %r8, %r10;
    or.pred %p1, %p1, %p2;
    @%p1 bra DONE_HDR;

    ld.param.u64 %rd1, [p_src];
    ld.param.s32 %r11, [p_pitch];
    ld.param.s32 %r12, [p_uv_offset];

    mul.wide.s32 %rd2, %r8, %r11;
    shl.b32 %r13, %r4, 1;
    cvt.s64.s32 %rd3, %r13;
    add.s64 %rd4, %rd1, %rd2;
    add.s64 %rd4, %rd4, %rd3;
    ld.global.u16 %r13, [%rd4];

    shr.s32 %r14, %r8, 1;
    and.b32 %r15, %r4, -2;
    shl.b32 %r15, %r15, 1;
    mul.wide.s32 %rd5, %r14, %r11;
    cvt.s64.s32 %rd6, %r12;
    cvt.s64.s32 %rd7, %r15;
    add.s64 %rd8, %rd1, %rd6;
    add.s64 %rd8, %rd8, %rd5;
    add.s64 %rd8, %rd8, %rd7;
    ld.global.u16 %r16, [%rd8];
    ld.global.u16 %r17, [%rd8+2];

    // Exact 16-bit UNORM studio-range decode: Y=(u/65535-4096/65535)*(65535/56064),
    // Cb/Cr=(u/65535-32768/65535)*(65535/57344)
    cvt.rn.f32.u32 %f1, %r13;
    cvt.rn.f32.u32 %f2, %r16;
    cvt.rn.f32.u32 %f3, %r17;
    mul.f32 %f1, %f1, 0f37800080;
    mul.f32 %f2, %f2, 0f37800080;
    mul.f32 %f3, %f3, 0f37800080;

    sub.f32 %f1, %f1, 0f3D800080;
    mul.f32 %f1, %f1, 0f3F959F90;
    sub.f32 %f2, %f2, 0f3F000080;
    mul.f32 %f2, %f2, 0f3F924892;
    sub.f32 %f3, %f3, 0f3F000080;
    mul.f32 %f3, %f3, 0f3F924892;

    // Exact BT.2020 NCL full-scale matrix -> PQ RGB [0..1]
    fma.rn.f32 %f10, %f3, 0f3FBCBFB1, %f1;
    fma.rn.f32 %f11, %f2, 0fBE28809D, %f1;
    fma.rn.f32 %f11, %f3, 0fBF124433, %f11;
    fma.rn.f32 %f12, %f2, 0f3FF0D1B7, %f1;

    max.f32 %f10, %f10, 0f358637BD;
    min.f32 %f10, %f10, 0f3F800000;
    max.f32 %f11, %f11, 0f358637BD;
    min.f32 %f11, %f11, 0f3F800000;
    max.f32 %f12, %f12, 0f358637BD;
    min.f32 %f12, %f12, 0f3F800000;

    // SMPTE ST 2084 PQ EOTF -> linear BT.2020 (normalized to 203 nits SDR white)
    // R:
    lg2.approx.f32 %f20, %f10;
    mul.f32 %f20, %f20, 0f3C4FCCF0;
    ex2.approx.f32 %f20, %f20;
    sub.f32 %f21, %f20, 0f3F560000;
    max.f32 %f21, %f21, 0f358637BD;
    fma.rn.f32 %f22, %f20, 0fC1958000, 0f4196D000;
    div.approx.f32 %f21, %f21, %f22;
    lg2.approx.f32 %f21, %f21;
    mul.f32 %f21, %f21, 0f40C8E06A;
    ex2.approx.f32 %f21, %f21;
    mul.f32 %f10, %f21, 0f42450B5A;

    // G:
    lg2.approx.f32 %f20, %f11;
    mul.f32 %f20, %f20, 0f3C4FCCF0;
    ex2.approx.f32 %f20, %f20;
    sub.f32 %f21, %f20, 0f3F560000;
    max.f32 %f21, %f21, 0f358637BD;
    fma.rn.f32 %f22, %f20, 0fC1958000, 0f4196D000;
    div.approx.f32 %f21, %f21, %f22;
    lg2.approx.f32 %f21, %f21;
    mul.f32 %f21, %f21, 0f40C8E06A;
    ex2.approx.f32 %f21, %f21;
    mul.f32 %f11, %f21, 0f42450B5A;

    // B:
    lg2.approx.f32 %f20, %f12;
    mul.f32 %f20, %f20, 0f3C4FCCF0;
    ex2.approx.f32 %f20, %f20;
    sub.f32 %f21, %f20, 0f3F560000;
    max.f32 %f21, %f21, 0f358637BD;
    fma.rn.f32 %f22, %f20, 0fC1958000, 0f4196D000;
    div.approx.f32 %f21, %f21, %f22;
    lg2.approx.f32 %f21, %f21;
    mul.f32 %f21, %f21, 0f40C8E06A;
    ex2.approx.f32 %f21, %f21;
    mul.f32 %f12, %f21, 0f42450B5A;

    // Linear BT.2020 -> Linear Rec.709 (D65) gamut matrix
    mul.f32 %f13, %f10, 0f3FD48AF8;
    fma.rn.f32 %f13, %f11, 0fBF166FA6, %f13;
    fma.rn.f32 %f13, %f12, 0fBD953254, %f13;
    mul.f32 %f14, %f10, 0fBDFF1455;
    fma.rn.f32 %f14, %f11, 0f3F9102DD, %f14;
    fma.rn.f32 %f14, %f12, 0fBC08CBEC, %f14;
    mul.f32 %f15, %f10, 0fBC94B0FD;
    fma.rn.f32 %f15, %f11, 0fBDCDFC4F, %f15;
    fma.rn.f32 %f15, %f12, 0f3F8F3289, %f15;

    max.f32 %f10, %f13, 0f00000000;
    max.f32 %f11, %f14, 0f00000000;
    max.f32 %f12, %f15, 0f00000000;

    // Luminance-preserving C1 soft shoulder roll-off (knee = 0.85, shoulder = 0.15)
    mul.f32 %f24, %f10, 0f3E59B3D0;
    fma.rn.f32 %f24, %f11, 0f3F371759, %f24;
    fma.rn.f32 %f24, %f12, 0f3D93DD98, %f24;
    setp.gt.f32 %p3, %f24, 0f3F59999A;
    @!%p3 bra SKIP_SHOULDER_P016;
    sub.f32 %f25, %f24, 0f3F59999A;
    add.f32 %f26, %f25, 0f3E19999A;
    div.approx.f32 %f25, %f25, %f26;
    fma.rn.f32 %f25, %f25, 0f3E19999A, 0f3F59999A;
    div.approx.f32 %f26, %f25, %f24;
    mul.f32 %f10, %f10, %f26;
    mul.f32 %f11, %f11, %f26;
    mul.f32 %f12, %f12, %f26;
SKIP_SHOULDER_P016:
    min.f32 %f10, %f10, 0f3F800000;
    min.f32 %f11, %f11, 0f3F800000;
    min.f32 %f12, %f12, 0f3F800000;

    // Exact piecewise sRGB OETF
    // R:
    setp.le.f32 %p4, %f10, 0f3B4D2E1C;
    mul.f32 %f27, %f10, 0f414EB852;
    max.f32 %f28, %f10, 0f358637BD;
    lg2.approx.f32 %f28, %f28;
    mul.f32 %f28, %f28, 0f3ED55555;
    ex2.approx.f32 %f28, %f28;
    fma.rn.f32 %f28, %f28, 0f3F870A3D, 0fBD6147AE;
    selp.f32 %f10, %f27, %f28, %p4;
    // G:
    setp.le.f32 %p4, %f11, 0f3B4D2E1C;
    mul.f32 %f27, %f11, 0f414EB852;
    max.f32 %f28, %f11, 0f358637BD;
    lg2.approx.f32 %f28, %f28;
    mul.f32 %f28, %f28, 0f3ED55555;
    ex2.approx.f32 %f28, %f28;
    fma.rn.f32 %f28, %f28, 0f3F870A3D, 0fBD6147AE;
    selp.f32 %f11, %f27, %f28, %p4;
    // B:
    setp.le.f32 %p4, %f12, 0f3B4D2E1C;
    mul.f32 %f27, %f12, 0f414EB852;
    max.f32 %f28, %f12, 0f358637BD;
    lg2.approx.f32 %f28, %f28;
    mul.f32 %f28, %f28, 0f3ED55555;
    ex2.approx.f32 %f28, %f28;
    fma.rn.f32 %f28, %f28, 0f3F870A3D, 0fBD6147AE;
    selp.f32 %f12, %f27, %f28, %p4;

    mul.f32 %f10, %f10, 0f437F0000;
    mul.f32 %f11, %f11, 0f437F0000;
    mul.f32 %f12, %f12, 0f437F0000;
    max.f32 %f10, %f10, 0f00000000;
    min.f32 %f10, %f10, 0f437F0000;
    max.f32 %f11, %f11, 0f00000000;
    min.f32 %f11, %f11, 0f437F0000;
    max.f32 %f12, %f12, 0f00000000;
    min.f32 %f12, %f12, 0f437F0000;

    cvt.rni.u32.f32 %r13, %f10;
    cvt.rni.u32.f32 %r14, %f11;
    cvt.rni.u32.f32 %r15, %f12;
    mov.u32 %r16, 255;

    ld.param.u64 %rd1, [p_bgra];
    ld.param.s32 %r18, [p_bgra_pitch];
    mul.wide.s32 %rd2, %r8, %r18;
    shl.b32 %r19, %r4, 2;
    cvt.s64.s32 %rd3, %r19;
    add.s64 %rd4, %rd1, %rd2;
    add.s64 %rd4, %rd4, %rd3;

    st.global.u8 [%rd4], %r15;
    st.global.u8 [%rd4+1], %r14;
    st.global.u8 [%rd4+2], %r13;
    st.global.u8 [%rd4+3], %r16;

DONE_HDR:
    ret;
}
)PTX",
R"PTX(
// 4) YUV444 (8-bit planar Y, U, V) -> BGRA8
.visible .entry nvdec_yuv444_to_bgra(
    .param .u64 p_src,
    .param .s32 p_pitch,
    .param .s32 p_plane_offset,
    .param .u64 p_bgra,
    .param .s32 p_bgra_pitch,
    .param .s32 p_width,
    .param .s32 p_height,
    .param .f32 p_y_off,
    .param .f32 p_y_scale,
    .param .f32 p_cr_r,
    .param .f32 p_cb_g,
    .param .f32 p_cr_g,
    .param .f32 p_cb_b
) {
    .reg .pred %p<3>;
    .reg .b32 %r<20>;
    .reg .f32 %f<16>;
    .reg .b64 %rd<10>;

    mov.u32 %r1, %ctaid.x;
    mov.u32 %r2, %ntid.x;
    mov.u32 %r3, %tid.x;
    mad.lo.s32 %r4, %r1, %r2, %r3;

    mov.u32 %r5, %ctaid.y;
    mov.u32 %r6, %ntid.y;
    mov.u32 %r7, %tid.y;
    mad.lo.s32 %r8, %r5, %r6, %r7;

    ld.param.s32 %r9, [p_width];
    ld.param.s32 %r10, [p_height];
    setp.ge.s32 %p1, %r4, %r9;
    setp.ge.s32 %p2, %r8, %r10;
    or.pred %p1, %p1, %p2;
    @%p1 bra DONE_444;

    ld.param.u64 %rd1, [p_src];
    ld.param.s32 %r11, [p_pitch];
    ld.param.s32 %r12, [p_plane_offset];

    mul.wide.s32 %rd2, %r8, %r11;
    cvt.s64.s32 %rd3, %r4;
    add.s64 %rd4, %rd1, %rd2;
    add.s64 %rd4, %rd4, %rd3; // Y ptr
    ld.global.u8 %r13, [%rd4];

    cvt.s64.s32 %rd5, %r12;
    add.s64 %rd6, %rd4, %rd5; // U ptr
    ld.global.u8 %r16, [%rd6];

    add.s64 %rd7, %rd6, %rd5; // V ptr
    ld.global.u8 %r17, [%rd7];

    cvt.rn.f32.u32 %f1, %r13;
    cvt.rn.f32.u32 %f2, %r16;
    cvt.rn.f32.u32 %f3, %r17;

    ld.param.f32 %f4, [p_y_off];
    ld.param.f32 %f5, [p_y_scale];
    ld.param.f32 %f6, [p_cr_r];
    ld.param.f32 %f7, [p_cb_g];
    ld.param.f32 %f8, [p_cr_g];
    ld.param.f32 %f9, [p_cb_b];

    sub.f32 %f1, %f1, %f4;
    mul.f32 %f1, %f1, %f5;
    sub.f32 %f2, %f2, 0f43000000;
    sub.f32 %f3, %f3, 0f43000000;

    fma.rn.f32 %f10, %f6, %f3, %f1;
    fma.rn.f32 %f11, %f7, %f2, %f1;
    fma.rn.f32 %f11, %f8, %f3, %f11;
    fma.rn.f32 %f12, %f9, %f2, %f1;

    max.f32 %f10, %f10, 0f00000000;
    min.f32 %f10, %f10, 0f437F0000;
    max.f32 %f11, %f11, 0f00000000;
    min.f32 %f11, %f11, 0f437F0000;
    max.f32 %f12, %f12, 0f00000000;
    min.f32 %f12, %f12, 0f437F0000;

    cvt.rni.u32.f32 %r13, %f10;
    cvt.rni.u32.f32 %r14, %f11;
    cvt.rni.u32.f32 %r15, %f12;
    mov.u32 %r16, 255;

    ld.param.u64 %rd1, [p_bgra];
    ld.param.s32 %r18, [p_bgra_pitch];
    mul.wide.s32 %rd2, %r8, %r18;
    shl.b32 %r19, %r4, 2;
    cvt.s64.s32 %rd3, %r19;
    add.s64 %rd4, %rd1, %rd2;
    add.s64 %rd4, %rd4, %rd3;

    st.global.u8 [%rd4], %r15;
    st.global.u8 [%rd4+1], %r14;
    st.global.u8 [%rd4+2], %r13;
    st.global.u8 [%rd4+3], %r16;

DONE_444:
    ret;
}
)PTX",
R"PTX(
// 5) YUV444_16Bit (10-bit MSB-aligned planar Y, U, V) -> BGRA8
.visible .entry nvdec_yuv444_16bit_to_bgra(
    .param .u64 p_src,
    .param .s32 p_pitch,
    .param .s32 p_plane_offset,
    .param .u64 p_bgra,
    .param .s32 p_bgra_pitch,
    .param .s32 p_width,
    .param .s32 p_height,
    .param .f32 p_y_off,
    .param .f32 p_y_scale,
    .param .f32 p_cr_r,
    .param .f32 p_cb_g,
    .param .f32 p_cr_g,
    .param .f32 p_cb_b
) {
    .reg .pred %p<3>;
    .reg .b32 %r<20>;
    .reg .f32 %f<16>;
    .reg .b64 %rd<10>;

    mov.u32 %r1, %ctaid.x;
    mov.u32 %r2, %ntid.x;
    mov.u32 %r3, %tid.x;
    mad.lo.s32 %r4, %r1, %r2, %r3;

    mov.u32 %r5, %ctaid.y;
    mov.u32 %r6, %ntid.y;
    mov.u32 %r7, %tid.y;
    mad.lo.s32 %r8, %r5, %r6, %r7;

    ld.param.s32 %r9, [p_width];
    ld.param.s32 %r10, [p_height];
    setp.ge.s32 %p1, %r4, %r9;
    setp.ge.s32 %p2, %r8, %r10;
    or.pred %p1, %p1, %p2;
    @%p1 bra DONE_444_16;

    ld.param.u64 %rd1, [p_src];
    ld.param.s32 %r11, [p_pitch];
    ld.param.s32 %r12, [p_plane_offset];

    mul.wide.s32 %rd2, %r8, %r11;
    shl.b32 %r13, %r4, 1;
    cvt.s64.s32 %rd3, %r13;
    add.s64 %rd4, %rd1, %rd2;
    add.s64 %rd4, %rd4, %rd3; // Y ptr
    ld.global.u16 %r13, [%rd4];

    cvt.s64.s32 %rd5, %r12;
    add.s64 %rd6, %rd4, %rd5; // U ptr
    ld.global.u16 %r16, [%rd6];

    add.s64 %rd7, %rd6, %rd5; // V ptr
    ld.global.u16 %r17, [%rd7];

    cvt.rn.f32.u32 %f1, %r13;
    cvt.rn.f32.u32 %f2, %r16;
    cvt.rn.f32.u32 %f3, %r17;
    mul.f32 %f1, %f1, 0f3B800000;
    mul.f32 %f2, %f2, 0f3B800000;
    mul.f32 %f3, %f3, 0f3B800000;

    ld.param.f32 %f4, [p_y_off];
    ld.param.f32 %f5, [p_y_scale];
    ld.param.f32 %f6, [p_cr_r];
    ld.param.f32 %f7, [p_cb_g];
    ld.param.f32 %f8, [p_cr_g];
    ld.param.f32 %f9, [p_cb_b];

    sub.f32 %f1, %f1, %f4;
    mul.f32 %f1, %f1, %f5;
    sub.f32 %f2, %f2, 0f43000000;
    sub.f32 %f3, %f3, 0f43000000;

    fma.rn.f32 %f10, %f6, %f3, %f1;
    fma.rn.f32 %f11, %f7, %f2, %f1;
    fma.rn.f32 %f11, %f8, %f3, %f11;
    fma.rn.f32 %f12, %f9, %f2, %f1;

    max.f32 %f10, %f10, 0f00000000;
    min.f32 %f10, %f10, 0f437F0000;
    max.f32 %f11, %f11, 0f00000000;
    min.f32 %f11, %f11, 0f437F0000;
    max.f32 %f12, %f12, 0f00000000;
    min.f32 %f12, %f12, 0f437F0000;

    cvt.rni.u32.f32 %r13, %f10;
    cvt.rni.u32.f32 %r14, %f11;
    cvt.rni.u32.f32 %r15, %f12;
    mov.u32 %r16, 255;

    ld.param.u64 %rd1, [p_bgra];
    ld.param.s32 %r18, [p_bgra_pitch];
    mul.wide.s32 %rd2, %r8, %r18;
    shl.b32 %r19, %r4, 2;
    cvt.s64.s32 %rd3, %r19;
    add.s64 %rd4, %rd1, %rd2;
    add.s64 %rd4, %rd4, %rd3;

    st.global.u8 [%rd4], %r15;
    st.global.u8 [%rd4+1], %r14;
    st.global.u8 [%rd4+2], %r13;
    st.global.u8 [%rd4+3], %r16;

DONE_444_16:
    ret;
}
)PTX",
R"PTX(
// 6) YUV444_16Bit HDR10 (exact 16-bit studio BT.2020 NCL + SMPTE ST 2084 PQ EOTF
//    -> BT.2020-to-Rec.709 gamut -> luminance-preserving soft shoulder
//    -> exact piecewise sRGB OETF) -> BGRA8
.visible .entry nvdec_yuv444_16bit_hdr10_to_bgra(
    .param .u64 p_src,
    .param .s32 p_pitch,
    .param .s32 p_plane_offset,
    .param .u64 p_bgra,
    .param .s32 p_bgra_pitch,
    .param .s32 p_width,
    .param .s32 p_height
) {
    .reg .pred %p<6>;
    .reg .b32 %r<20>;
    .reg .f32 %f<34>;
    .reg .b64 %rd<10>;

    mov.u32 %r1, %ctaid.x;
    mov.u32 %r2, %ntid.x;
    mov.u32 %r3, %tid.x;
    mad.lo.s32 %r4, %r1, %r2, %r3;

    mov.u32 %r5, %ctaid.y;
    mov.u32 %r6, %ntid.y;
    mov.u32 %r7, %tid.y;
    mad.lo.s32 %r8, %r5, %r6, %r7;

    ld.param.s32 %r9, [p_width];
    ld.param.s32 %r10, [p_height];
    setp.ge.s32 %p1, %r4, %r9;
    setp.ge.s32 %p2, %r8, %r10;
    or.pred %p1, %p1, %p2;
    @%p1 bra DONE_444_16_HDR;

    ld.param.u64 %rd1, [p_src];
    ld.param.s32 %r11, [p_pitch];
    ld.param.s32 %r12, [p_plane_offset];

    mul.wide.s32 %rd2, %r8, %r11;
    shl.b32 %r13, %r4, 1;
    cvt.s64.s32 %rd3, %r13;
    add.s64 %rd4, %rd1, %rd2;
    add.s64 %rd4, %rd4, %rd3;
    ld.global.u16 %r13, [%rd4];

    cvt.s64.s32 %rd5, %r12;
    add.s64 %rd6, %rd4, %rd5;
    ld.global.u16 %r16, [%rd6];

    add.s64 %rd7, %rd6, %rd5;
    ld.global.u16 %r17, [%rd7];

    cvt.rn.f32.u32 %f1, %r13;
    cvt.rn.f32.u32 %f2, %r16;
    cvt.rn.f32.u32 %f3, %r17;
    mul.f32 %f1, %f1, 0f37800080;
    mul.f32 %f2, %f2, 0f37800080;
    mul.f32 %f3, %f3, 0f37800080;

    sub.f32 %f1, %f1, 0f3D800080;
    mul.f32 %f1, %f1, 0f3F959F90;
    sub.f32 %f2, %f2, 0f3F000080;
    mul.f32 %f2, %f2, 0f3F924892;
    sub.f32 %f3, %f3, 0f3F000080;
    mul.f32 %f3, %f3, 0f3F924892;

    fma.rn.f32 %f10, %f3, 0f3FBCBFB1, %f1;
    fma.rn.f32 %f11, %f2, 0fBE28809D, %f1;
    fma.rn.f32 %f11, %f3, 0fBF124433, %f11;
    fma.rn.f32 %f12, %f2, 0f3FF0D1B7, %f1;

    max.f32 %f10, %f10, 0f358637BD;
    min.f32 %f10, %f10, 0f3F800000;
    max.f32 %f11, %f11, 0f358637BD;
    min.f32 %f11, %f11, 0f3F800000;
    max.f32 %f12, %f12, 0f358637BD;
    min.f32 %f12, %f12, 0f3F800000;

    // SMPTE ST 2084 PQ EOTF -> linear BT.2020 (203 nits SDR white)
    lg2.approx.f32 %f20, %f10;
    mul.f32 %f20, %f20, 0f3C4FCCF0;
    ex2.approx.f32 %f20, %f20;
    sub.f32 %f21, %f20, 0f3F560000;
    max.f32 %f21, %f21, 0f358637BD;
    fma.rn.f32 %f22, %f20, 0fC1958000, 0f4196D000;
    div.approx.f32 %f21, %f21, %f22;
    lg2.approx.f32 %f21, %f21;
    mul.f32 %f21, %f21, 0f40C8E06A;
    ex2.approx.f32 %f21, %f21;
    mul.f32 %f10, %f21, 0f42450B5A;

    lg2.approx.f32 %f20, %f11;
    mul.f32 %f20, %f20, 0f3C4FCCF0;
    ex2.approx.f32 %f20, %f20;
    sub.f32 %f21, %f20, 0f3F560000;
    max.f32 %f21, %f21, 0f358637BD;
    fma.rn.f32 %f22, %f20, 0fC1958000, 0f4196D000;
    div.approx.f32 %f21, %f21, %f22;
    lg2.approx.f32 %f21, %f21;
    mul.f32 %f21, %f21, 0f40C8E06A;
    ex2.approx.f32 %f21, %f21;
    mul.f32 %f11, %f21, 0f42450B5A;

    lg2.approx.f32 %f20, %f12;
    mul.f32 %f20, %f20, 0f3C4FCCF0;
    ex2.approx.f32 %f20, %f20;
    sub.f32 %f21, %f20, 0f3F560000;
    max.f32 %f21, %f21, 0f358637BD;
    fma.rn.f32 %f22, %f20, 0fC1958000, 0f4196D000;
    div.approx.f32 %f21, %f21, %f22;
    lg2.approx.f32 %f21, %f21;
    mul.f32 %f21, %f21, 0f40C8E06A;
    ex2.approx.f32 %f21, %f21;
    mul.f32 %f12, %f21, 0f42450B5A;

    // Linear BT.2020 -> Linear Rec.709 (D65) gamut matrix
    mul.f32 %f13, %f10, 0f3FD48AF8;
    fma.rn.f32 %f13, %f11, 0fBF166FA6, %f13;
    fma.rn.f32 %f13, %f12, 0fBD953254, %f13;
    mul.f32 %f14, %f10, 0fBDFF1455;
    fma.rn.f32 %f14, %f11, 0f3F9102DD, %f14;
    fma.rn.f32 %f14, %f12, 0fBC08CBEC, %f14;
    mul.f32 %f15, %f10, 0fBC94B0FD;
    fma.rn.f32 %f15, %f11, 0fBDCDFC4F, %f15;
    fma.rn.f32 %f15, %f12, 0f3F8F3289, %f15;

    max.f32 %f10, %f13, 0f00000000;
    max.f32 %f11, %f14, 0f00000000;
    max.f32 %f12, %f15, 0f00000000;

    // Luminance-preserving C1 soft shoulder roll-off (knee = 0.85, shoulder = 0.15)
    mul.f32 %f24, %f10, 0f3E59B3D0;
    fma.rn.f32 %f24, %f11, 0f3F371759, %f24;
    fma.rn.f32 %f24, %f12, 0f3D93DD98, %f24;
    setp.gt.f32 %p3, %f24, 0f3F59999A;
    @!%p3 bra SKIP_SHOULDER_444_16;
    sub.f32 %f25, %f24, 0f3F59999A;
    add.f32 %f26, %f25, 0f3E19999A;
    div.approx.f32 %f25, %f25, %f26;
    fma.rn.f32 %f25, %f25, 0f3E19999A, 0f3F59999A;
    div.approx.f32 %f26, %f25, %f24;
    mul.f32 %f10, %f10, %f26;
    mul.f32 %f11, %f11, %f26;
    mul.f32 %f12, %f12, %f26;
SKIP_SHOULDER_444_16:
    min.f32 %f10, %f10, 0f3F800000;
    min.f32 %f11, %f11, 0f3F800000;
    min.f32 %f12, %f12, 0f3F800000;

    // Exact piecewise sRGB OETF
    setp.le.f32 %p4, %f10, 0f3B4D2E1C;
    mul.f32 %f27, %f10, 0f414EB852;
    max.f32 %f28, %f10, 0f358637BD;
    lg2.approx.f32 %f28, %f28;
    mul.f32 %f28, %f28, 0f3ED55555;
    ex2.approx.f32 %f28, %f28;
    fma.rn.f32 %f28, %f28, 0f3F870A3D, 0fBD6147AE;
    selp.f32 %f10, %f27, %f28, %p4;

    setp.le.f32 %p4, %f11, 0f3B4D2E1C;
    mul.f32 %f27, %f11, 0f414EB852;
    max.f32 %f28, %f11, 0f358637BD;
    lg2.approx.f32 %f28, %f28;
    mul.f32 %f28, %f28, 0f3ED55555;
    ex2.approx.f32 %f28, %f28;
    fma.rn.f32 %f28, %f28, 0f3F870A3D, 0fBD6147AE;
    selp.f32 %f11, %f27, %f28, %p4;

    setp.le.f32 %p4, %f12, 0f3B4D2E1C;
    mul.f32 %f27, %f12, 0f414EB852;
    max.f32 %f28, %f12, 0f358637BD;
    lg2.approx.f32 %f28, %f28;
    mul.f32 %f28, %f28, 0f3ED55555;
    ex2.approx.f32 %f28, %f28;
    fma.rn.f32 %f28, %f28, 0f3F870A3D, 0fBD6147AE;
    selp.f32 %f12, %f27, %f28, %p4;

    mul.f32 %f10, %f10, 0f437F0000;
    mul.f32 %f11, %f11, 0f437F0000;
    mul.f32 %f12, %f12, 0f437F0000;
    max.f32 %f10, %f10, 0f00000000;
    min.f32 %f10, %f10, 0f437F0000;
    max.f32 %f11, %f11, 0f00000000;
    min.f32 %f11, %f11, 0f437F0000;
    max.f32 %f12, %f12, 0f00000000;
    min.f32 %f12, %f12, 0f437F0000;

    cvt.rni.u32.f32 %r13, %f10;
    cvt.rni.u32.f32 %r14, %f11;
    cvt.rni.u32.f32 %r15, %f12;
    mov.u32 %r16, 255;

    ld.param.u64 %rd1, [p_bgra];
    ld.param.s32 %r18, [p_bgra_pitch];
    mul.wide.s32 %rd2, %r8, %r18;
    shl.b32 %r19, %r4, 2;
    cvt.s64.s32 %rd3, %r19;
    add.s64 %rd4, %rd1, %rd2;
    add.s64 %rd4, %rd4, %rd3;

    st.global.u8 [%rd4], %r15;
    st.global.u8 [%rd4+1], %r14;
    st.global.u8 [%rd4+2], %r13;
    st.global.u8 [%rd4+3], %r16;

DONE_444_16_HDR:
    ret;
}
)PTX"
};

struct ColorMatrixCoeffs {
  float y_off;
  float y_scale;
  float cr_r;
  float cb_g;
  float cr_g;
  float cb_b;
};

static ColorMatrixCoeffs SelectColorMatrix(int matrixCoeffs, bool fullRange) {
  // matrixCoeffs: 1 = BT.709, 5/6 = BT.601, 9 = BT.2020 NCL
  if (matrixCoeffs == 5 || matrixCoeffs == 6) {
    if (fullRange) {
      return {0.0f, 1.0f, 1.402f, -0.344136f, -0.714136f, 1.772f};
    }
    return {16.0f, 1.16438356f, 1.59602678f, -0.39176229f, -0.81296765f,
            2.01723214f};
  }
  if (matrixCoeffs == 9) {
    if (fullRange) {
      return {0.0f, 1.0f, 1.4746f, -0.164553f, -0.571353f, 1.8814f};
    }
    return {16.0f, 1.16438356f, 1.678674f, -0.187326f, -0.650424f, 2.141772f};
  }
  // Default BT.709 (1 or unspecified)
  if (fullRange) {
    return {0.0f, 1.0f, 1.5748f, -0.187324f, -0.468124f, 1.8556f};
  }
  return {16.0f, 1.16438356f, 1.79274107f, -0.21324861f, -0.53290933f,
          2.11240179f};
}

class NvdecNativeDecoder {
public:
  NvdecNativeDecoder() = default;
  ~NvdecNativeDecoder() { Destroy(); }

  bool Init(void *handle, int64_t luid, int32_t dataFormat) {
    dataFormat_ = static_cast<DataFormat>(dataFormat);
    switch (dataFormat_) {
    case H264:
      videoCodec_ = cudaVideoCodec_H264;
      break;
    case H265:
      videoCodec_ = cudaVideoCodec_HEVC;
      break;
    case AV1:
      videoCodec_ = cudaVideoCodec_AV1;
      break;
    default:
      LOG_ERROR("Unsupported codec format: " + std::to_string(dataFormat));
      return false;
    }

    if (!native_.Init(luid, static_cast<ID3D11Device *>(handle), 4)) {
      LOG_ERROR("NativeDevice::Init failed");
      return false;
    }
    if (native_.GetVendor() != ADAPTER_VENDOR_NVIDIA) {
      LOG_TRACE("Adapter is not NVIDIA; skipping nvdec_native");
      return false;
    }

    if (cuda_load_functions(&cudaLib_, nullptr) != 0 || !cudaLib_) {
      LOG_ERROR("cuda_load_functions failed");
      return false;
    }
    if (cuvid_load_functions(&cuvidLib_, nullptr) != 0 || !cuvidLib_) {
      LOG_ERROR("cuvid_load_functions failed");
      return false;
    }

    CUresult cr = cudaLib_->cuInit(0);
    if (cr != CUDA_SUCCESS) {
      LOG_ERROR("cuInit failed: " + std::to_string(cr));
      return false;
    }

    cr = cudaLib_->cuD3D11GetDevice(&cuDevice_, native_.adapter_.Get());
    if (cr != CUDA_SUCCESS) {
      // Fallback for Optimus/hybrid laptops or drivers where cuD3D11GetDevice
      // returns CUDA_ERROR_NO_DEVICE: match exact DXGI AdapterLuid via CUDA.
      int devCount = 0;
      CUresult cntCr = cudaLib_->cuDeviceGetCount(&devCount);
      bool matched = false;
      if (cntCr == CUDA_SUCCESS && devCount > 0) {
        DXGI_ADAPTER_DESC1 adesc = {};
        bool haveDesc =
            native_.adapter1_ && SUCCEEDED(native_.adapter1_->GetDesc1(&adesc));
        if (haveDesc && cudaLib_->cuDeviceGetLuid) {
          for (int i = 0; i < devCount; ++i) {
            CUdevice cand = 0;
            char cuLuid[8] = {};
            unsigned int nodeMask = 0;
            if (cudaLib_->cuDeviceGet(&cand, i) == CUDA_SUCCESS &&
                cudaLib_->cuDeviceGetLuid(cuLuid, &nodeMask, cand) ==
                    CUDA_SUCCESS) {
              if (std::memcmp(cuLuid, &adesc.AdapterLuid,
                              sizeof(adesc.AdapterLuid)) == 0) {
                cuDevice_ = cand;
                matched = true;
                break;
              }
            }
          }
        }
        if (!matched && cudaLib_->cuDeviceGet(&cuDevice_, 0) == CUDA_SUCCESS) {
          matched = true;
        }
      }
      if (!matched) {
        LOG_ERROR("cuD3D11GetDevice failed: " + std::to_string(cr) +
                  " and cuDeviceGetCount=" + std::to_string(devCount));
        return false;
      }
      LOG_INFO("Resolved CUDA device via LUID fallback (cuD3D11GetDevice=" +
               std::to_string(cr) + ", devCount=" + std::to_string(devCount) +
               ")");
    }

    cr = cudaLib_->cuCtxCreate(&cuCtx_, CU_CTX_SCHED_BLOCKING_SYNC, cuDevice_);
    if (cr != CUDA_SUCCESS || !cuCtx_) {
      LOG_ERROR("cuCtxCreate failed: " + std::to_string(cr));
      return false;
    }

    // Load PTX module and create non-blocking stream while context is current.
    cr = cudaLib_->cuStreamCreate(&cuStream_, CU_STREAM_NON_BLOCKING);
    if (cr != CUDA_SUCCESS) {
      LOG_ERROR("cuStreamCreate failed: " + std::to_string(cr));
      PopContextQuiet();
      return false;
    }

    std::string ptxSource;
    for (const char *part : kNvdecColorPtxParts) {
      ptxSource.append(part);
    }
    cr = cudaLib_->cuModuleLoadData(&cuModule_, ptxSource.c_str());
    if (cr != CUDA_SUCCESS || !cuModule_) {
      LOG_ERROR("cuModuleLoadData PTX failed: " + std::to_string(cr));
      PopContextQuiet();
      return false;
    }

    bool kernelsOk =
        (cudaLib_->cuModuleGetFunction(&fnNv12_, cuModule_,
                                       "nvdec_nv12_to_bgra") == CUDA_SUCCESS) &&
        (cudaLib_->cuModuleGetFunction(&fnP016_, cuModule_,
                                       "nvdec_p016_to_bgra") == CUDA_SUCCESS) &&
        (cudaLib_->cuModuleGetFunction(&fnP016Hdr10_, cuModule_,
                                       "nvdec_p016_hdr10_to_bgra") ==
         CUDA_SUCCESS) &&
        (cudaLib_->cuModuleGetFunction(&fnYuv444_, cuModule_,
                                       "nvdec_yuv444_to_bgra") ==
         CUDA_SUCCESS) &&
        (cudaLib_->cuModuleGetFunction(&fnYuv444_16_, cuModule_,
                                       "nvdec_yuv444_16bit_to_bgra") ==
         CUDA_SUCCESS) &&
        (cudaLib_->cuModuleGetFunction(&fnYuv444_16Hdr10_, cuModule_,
                                       "nvdec_yuv444_16bit_hdr10_to_bgra") ==
         CUDA_SUCCESS);
    if (!kernelsOk) {
      LOG_ERROR("cuModuleGetFunction failed for NVDEC PTX kernels");
      PopContextQuiet();
      return false;
    }

    // Verify baseline 8-bit 4:2:0 HW decode support for this codec upfront.
    if (cuvidLib_->cuvidGetDecoderCaps) {
      CUVIDDECODECAPS caps = {};
      caps.eCodecType = videoCodec_;
      caps.eChromaFormat = cudaVideoChromaFormat_420;
      caps.nBitDepthMinus8 = 0;
      if (cuvidLib_->cuvidGetDecoderCaps(&caps) == CUDA_SUCCESS &&
          !caps.bIsSupported) {
        LOG_WARN("NVDEC hardware does not support codec=" +
                 std::to_string(dataFormat));
        PopContextQuiet();
        return false;
      }
    }

    // Pop context so it floats and can be safely locked from any thread.
    PopContextQuiet();

    cr = cuvidLib_->cuvidCtxLockCreate(&ctxLock_, cuCtx_);
    if (cr != CUDA_SUCCESS || !ctxLock_) {
      LOG_ERROR("cuvidCtxLockCreate failed: " + std::to_string(cr));
      return false;
    }

    if (!CreateParser()) {
      return false;
    }

    LOG_INFO("Initialized native NVDEC: codec=" + std::to_string(dataFormat) +
             " max_display_delay=" + std::to_string(maxDisplayDelay_));
    return true;
  }

  int Decode(const uint8_t *data, int32_t length,
             NvdecNativeDecodeCallback callback, const void *obj) {
    if (!parser_ || !callback) return -1;
    if (!data || length <= 0) return 0;

    curCallback_ = callback;
    curObj_ = obj;
    lastCallbackError_ = 0;
    lastConvertUs_ = 0;

    const int64_t t0 = QpcNow();

    CUVIDSOURCEDATAPACKET pkt = {};
    pkt.payload = data;
    pkt.payload_size = static_cast<unsigned long>(length);
    pkt.flags = CUVID_PKT_ENDOFPICTURE;

    CUresult cr = cuvidLib_->cuvidParseVideoData(parser_, &pkt);
    const uint32_t totalUs = QpcElapsedUs(t0, QpcNow());

    curCallback_ = nullptr;
    curObj_ = nullptr;

    if (cr != CUDA_SUCCESS || lastCallbackError_ != 0) {
      errorCount_++;
      if (lastCallbackError_ == -2) {
        return -2;
      }
      LOG_WARN("cuvidParseVideoData failed: cr=" + std::to_string(cr) +
               " cbErr=" + std::to_string(lastCallbackError_));
      return -1;
    }

    lastDecodeUs_ =
        (totalUs > lastConvertUs_) ? (totalUs - lastConvertUs_) : 0;
    if (framesDecoded_ > 0) {
      if (avgDecodeUs_ == 0.0) {
        avgDecodeUs_ = static_cast<double>(totalUs);
      } else {
        avgDecodeUs_ = avgDecodeUs_ * 0.9 + static_cast<double>(totalUs) * 0.1;
      }
    }
    return 0;
  }

  int Flush(NvdecNativeDecodeCallback callback, const void *obj) {
    if (!parser_) return -1;
    curCallback_ = callback;
    curObj_ = obj;
    lastCallbackError_ = 0;

    CUVIDSOURCEDATAPACKET pkt = {};
    pkt.payload = nullptr;
    pkt.payload_size = 0;
    pkt.flags = CUVID_PKT_ENDOFSTREAM;

    CUresult cr = cuvidLib_->cuvidParseVideoData(parser_, &pkt);
    curCallback_ = nullptr;
    curObj_ = nullptr;
    return (cr == CUDA_SUCCESS && lastCallbackError_ == 0) ? 0 : -1;
  }

  int SetMaxDisplayDelay(uint32_t maxDelay) {
    if (maxDelay > 8) maxDelay = 8;
    if (maxDelay == maxDisplayDelay_) return 0;
    maxDisplayDelay_ = maxDelay;
    if (parser_) {
      cuvidLib_->cuvidDestroyVideoParser(parser_);
      parser_ = nullptr;
    }
    return CreateParser() ? 0 : -1;
  }

  int GetTelemetry(NvdecNativeTelemetry *out) const {
    if (!out) return -1;
    std::memset(out, 0, sizeof(*out));
    out->frames_decoded = framesDecoded_;
    out->reconfig_count = reconfigCount_;
    out->error_count = errorCount_;
    out->last_decode_us = lastDecodeUs_;
    out->last_convert_us = lastConvertUs_;
    out->avg_decode_us = static_cast<uint32_t>(avgDecodeUs_);
    out->width = dispWidth_;
    out->height = dispHeight_;
    out->bit_depth = bitDepth_;
    out->chroma_format =
        (chromaFormat_ == cudaVideoChromaFormat_444) ? 3 : 1;
    out->is_hdr10 = isHdr10_ ? 1 : 0;
    out->dpb_surfaces = dpbSurfaces_;
    out->max_display_delay = maxDisplayDelay_;
    out->direct_interop = directInterop_ ? 1 : 0;
    return 0;
  }

  void Destroy() {
    if (parser_ && cuvidLib_) {
      cuvidLib_->cuvidDestroyVideoParser(parser_);
      parser_ = nullptr;
    }
    if (cuCtx_ && cudaLib_) {
      if (cudaLib_->cuCtxPushCurrent(cuCtx_) == CUDA_SUCCESS) {
        if (decoder_ && cuvidLib_) {
          cuvidLib_->cuvidDestroyDecoder(decoder_);
          decoder_ = nullptr;
        }
        ReleaseInteropResources();
        if (cuModule_) {
          cudaLib_->cuModuleUnload(cuModule_);
          cuModule_ = nullptr;
        }
        if (cuStream_) {
          cudaLib_->cuStreamDestroy(cuStream_);
          cuStream_ = nullptr;
        }
        PopContextQuiet();
      }
    }
    if (ctxLock_ && cuvidLib_) {
      cuvidLib_->cuvidCtxLockDestroy(ctxLock_);
      ctxLock_ = nullptr;
    }
    if (cuCtx_ && cudaLib_) {
      cudaLib_->cuCtxDestroy(cuCtx_);
      cuCtx_ = nullptr;
    }
    if (cuvidLib_) {
      cuvid_free_functions(&cuvidLib_);
      cuvidLib_ = nullptr;
    }
    if (cudaLib_) {
      cuda_free_functions(&cudaLib_);
      cudaLib_ = nullptr;
    }
  }

private:
  void PopContextQuiet() {
    CUcontext popped = nullptr;
    if (cudaLib_) {
      cudaLib_->cuCtxPopCurrent(&popped);
    }
  }

  bool CreateParser() {
    CUVIDPARSERPARAMS params = {};
    params.CodecType = videoCodec_;
    params.ulMaxNumDecodeSurfaces = 16;
    params.ulClockRate = 10000000;
    params.ulErrorThreshold = 100;
    params.ulMaxDisplayDelay = maxDisplayDelay_;
    params.pUserData = this;
    params.pfnSequenceCallback = &NvdecNativeDecoder::StaticSequenceCallback;
    params.pfnDecodePicture = &NvdecNativeDecoder::StaticDecodeCallback;
    params.pfnDisplayPicture = &NvdecNativeDecoder::StaticDisplayCallback;

    CUresult cr = cuvidLib_->cuvidCreateVideoParser(&parser_, &params);
    if (cr != CUDA_SUCCESS || !parser_) {
      LOG_ERROR("cuvidCreateVideoParser failed: " + std::to_string(cr));
      return false;
    }
    return true;
  }

  void ReleaseInteropResources() {
    for (auto &kv : directRegCache_) {
      if (kv.second) {
        cudaLib_->cuGraphicsUnregisterResource(kv.second);
      }
    }
    directRegCache_.clear();
    if (stagingReg_) {
      cudaLib_->cuGraphicsUnregisterResource(stagingReg_);
      stagingReg_ = nullptr;
    }
    stagingTex_.Reset();
    hostBgra_.clear();
    if (dBgra_) {
      cudaLib_->cuMemFree(dBgra_);
      dBgra_ = 0;
    }
    bgraAllocW_ = 0;
    bgraAllocH_ = 0;
    bgraPitch_ = 0;
  }

  bool EnsureGpuBuffers(int w, int h) {
    if (w == bgraAllocW_ && h == bgraAllocH_ && dBgra_ != 0) {
      return true;
    }
    ReleaseInteropResources();

    bgraPitch_ = w * 4;
    const size_t bytes =
        static_cast<size_t>(bgraPitch_) * static_cast<size_t>(h);
    CUresult cr = cudaLib_->cuMemAlloc(&dBgra_, bytes);
    if (cr != CUDA_SUCCESS || !dBgra_) {
      LOG_ERROR("cuMemAlloc dBgra failed: " + std::to_string(cr));
      return false;
    }

    bgraAllocW_ = w;
    bgraAllocH_ = h;
    interopMode_ = InteropMode::Direct;
    directInterop_ = true; // optimistic; demotes cleanly if driver/session disallows interop
    return true;
  }

  bool EnsureStagingTexture(int w, int h) {
    if (stagingTex_ && stagingReg_) return true;
    D3D11_TEXTURE2D_DESC desc = {};
    desc.Width = static_cast<UINT>(w);
    desc.Height = static_cast<UINT>(h);
    desc.MipLevels = 1;
    desc.ArraySize = 1;
    desc.Format = DXGI_FORMAT_B8G8R8A8_UNORM;
    desc.SampleDesc.Count = 1;
    desc.SampleDesc.Quality = 0;
    desc.Usage = D3D11_USAGE_DEFAULT;
    desc.BindFlags = D3D11_BIND_SHADER_RESOURCE | D3D11_BIND_RENDER_TARGET;
    desc.CPUAccessFlags = 0;
    desc.MiscFlags = 0;

    HRESULT hr = native_.device_->CreateTexture2D(&desc, nullptr, &stagingTex_);
    if (FAILED(hr) || !stagingTex_) {
      LOG_WARN("CreateTexture2D staging interop failed: hr=" +
               std::to_string(hr));
      return false;
    }
    CUresult cr = cudaLib_->cuGraphicsD3D11RegisterResource(
        &stagingReg_, stagingTex_.Get(), CU_GRAPHICS_REGISTER_FLAGS_NONE);
    if (cr != CUDA_SUCCESS || !stagingReg_) {
      LOG_WARN("cuGraphicsD3D11RegisterResource staging unavailable (cr=" +
               std::to_string(cr) +
               "); falling back to host-staged D3D11 upload");
      stagingTex_.Reset();
      return false;
    }
    return true;
  }

  static int CUDAAPI StaticSequenceCallback(void *userData,
                                            CUVIDEOFORMAT *fmt) {
    return static_cast<NvdecNativeDecoder *>(userData)->HandleSequence(fmt);
  }

  static int CUDAAPI StaticDecodeCallback(void *userData,
                                          CUVIDPICPARAMS *pic) {
    return static_cast<NvdecNativeDecoder *>(userData)->HandleDecode(pic);
  }

  static int CUDAAPI StaticDisplayCallback(void *userData,
                                           CUVIDPARSERDISPINFO *disp) {
    return static_cast<NvdecNativeDecoder *>(userData)->HandleDisplay(disp);
  }

  int HandleSequence(CUVIDEOFORMAT *fmt) {
    if (!fmt) return 0;

    if (cudaLib_->cuCtxPushCurrent(cuCtx_) != CUDA_SUCCESS) {
      lastCallbackError_ = -1;
      return 0;
    }

    int retSurfaces = 0;
    do {
      const int bitDepth = 8 + static_cast<int>(fmt->bit_depth_luma_minus8);
      cudaVideoSurfaceFormat outFmt = cudaVideoSurfaceFormat_NV12;
      if (fmt->chroma_format == cudaVideoChromaFormat_444) {
        outFmt = (bitDepth > 8) ? cudaVideoSurfaceFormat_YUV444_16Bit
                                : cudaVideoSurfaceFormat_YUV444;
      } else {
        outFmt = (bitDepth > 8) ? cudaVideoSurfaceFormat_P016
                                : cudaVideoSurfaceFormat_NV12;
      }

      unsigned int capsMaxW = 8192;
      unsigned int capsMaxH = 8192;
      if (cuvidLib_->cuvidGetDecoderCaps) {
        CUVIDDECODECAPS caps = {};
        caps.eCodecType = fmt->codec;
        caps.eChromaFormat = fmt->chroma_format;
        caps.nBitDepthMinus8 = fmt->bit_depth_luma_minus8;
        if (cuvidLib_->cuvidGetDecoderCaps(&caps) == CUDA_SUCCESS) {
          if (!caps.bIsSupported) {
            LOG_ERROR("NVDEC unsupported stream config: codec=" +
                      std::to_string(fmt->codec) + " chroma=" +
                      std::to_string(fmt->chroma_format) + " bitDepth=" +
                      std::to_string(bitDepth));
            lastCallbackError_ = -1;
            break;
          }
          if (caps.nMaxWidth > 0) capsMaxW = caps.nMaxWidth;
          if (caps.nMaxHeight > 0) capsMaxH = caps.nMaxHeight;
          if (fmt->coded_width > capsMaxW || fmt->coded_height > capsMaxH) {
            LOG_WARN("NVDEC stream resolution " +
                     std::to_string(fmt->coded_width) + "x" +
                     std::to_string(fmt->coded_height) +
                     " exceeds GPU max " + std::to_string(capsMaxW) + "x" +
                     std::to_string(capsMaxH));
            lastCallbackError_ = -1;
            break;
          }
          if ((caps.nOutputFormatMask & (1u << static_cast<int>(outFmt))) == 0) {
            if (fmt->chroma_format == cudaVideoChromaFormat_420 &&
                (caps.nOutputFormatMask &
                 (1u << static_cast<int>(cudaVideoSurfaceFormat_NV12)))) {
              outFmt = cudaVideoSurfaceFormat_NV12;
            } else if (fmt->chroma_format == cudaVideoChromaFormat_444 &&
                       (caps.nOutputFormatMask &
                        (1u << static_cast<int>(
                             cudaVideoSurfaceFormat_YUV444)))) {
              outFmt = cudaVideoSurfaceFormat_YUV444;
            }
          }
        }
      }

      int dLeft = fmt->display_area.left;
      int dTop = fmt->display_area.top;
      int dRight = fmt->display_area.right;
      int dBottom = fmt->display_area.bottom;
      int dispW = (dRight > dLeft) ? (dRight - dLeft)
                                   : static_cast<int>(fmt->coded_width);
      int dispH = (dBottom > dTop) ? (dBottom - dTop)
                                   : static_cast<int>(fmt->coded_height);
      if (dispW <= 0) dispW = static_cast<int>(fmt->coded_width);
      if (dispH <= 0) dispH = static_cast<int>(fmt->coded_height);
      // Ensure even target dimensions for CUVID.
      int targetW = (dispW + 1) & ~1;
      int targetH = (dispH + 1) & ~1;

      int numSurfaces = static_cast<int>(fmt->min_num_decode_surfaces) + 4;
      if (numSurfaces < 8) numSurfaces = 8;
      if (numSurfaces > 32) numSurfaces = 32;

      // Update VUI / HDR10 metadata.
      const auto &vsd = fmt->video_signal_description;
      fullRange_ = (vsd.video_full_range_flag != 0);
      matrixCoeffs_ = static_cast<int>(vsd.matrix_coefficients);
      isHdr10_ = (bitDepth > 8) && (vsd.color_primaries == 9) &&
                 (vsd.transfer_characteristics == 16);

      const bool canReconfigure =
          (decoder_ != nullptr) && (fmt->codec == activeCodec_) &&
          (fmt->chroma_format == chromaFormat_) && (bitDepth == bitDepth_) &&
          (outFmt == surfaceFormat_) &&
          (fmt->coded_width <= maxCodedW_) &&
          (fmt->coded_height <= maxCodedH_);

      if (canReconfigure) {
        CUVIDRECONFIGUREDECODERINFO re = {};
        re.ulWidth = fmt->coded_width;
        re.ulHeight = fmt->coded_height;
        re.ulTargetWidth = static_cast<unsigned int>(targetW);
        re.ulTargetHeight = static_cast<unsigned int>(targetH);
        re.ulNumDecodeSurfaces = static_cast<unsigned int>(numSurfaces);
        re.display_area.left = static_cast<short>(dLeft);
        re.display_area.top = static_cast<short>(dTop);
        re.display_area.right = static_cast<short>(dRight);
        re.display_area.bottom = static_cast<short>(dBottom);
        re.target_rect.left = 0;
        re.target_rect.top = 0;
        re.target_rect.right = static_cast<short>(targetW);
        re.target_rect.bottom = static_cast<short>(targetH);

        CUresult cr = cuvidLib_->cuvidReconfigureDecoder(decoder_, &re);
        if (cr == CUDA_SUCCESS) {
          dispWidth_ = dispW;
          dispHeight_ = dispH;
          targetWidth_ = targetW;
          targetHeight_ = targetH;
          dpbSurfaces_ = numSurfaces;
          reconfigCount_++;
          retSurfaces = numSurfaces;
          break;
        }
        LOG_WARN("cuvidReconfigureDecoder failed (" + std::to_string(cr) +
                 "); recreating decoder");
      }

      if (decoder_) {
        cuvidLib_->cuvidDestroyDecoder(decoder_);
        decoder_ = nullptr;
      }

      unsigned int maxW = std::min(std::max(fmt->coded_width, 3840u), capsMaxW);
      unsigned int maxH =
          std::min(std::max(fmt->coded_height, 2160u), capsMaxH);

      CUVIDDECODECREATEINFO info = {};
      info.CodecType = fmt->codec;
      info.ChromaFormat = fmt->chroma_format;
      info.OutputFormat = outFmt;
      info.bitDepthMinus8 = fmt->bit_depth_luma_minus8;
      info.DeinterlaceMode = fmt->progressive_sequence
                                 ? cudaVideoDeinterlaceMode_Weave
                                 : cudaVideoDeinterlaceMode_Adaptive;
      info.ulNumOutputSurfaces = 2;
      info.ulCreationFlags = cudaVideoCreate_PreferCUVID;
      info.ulNumDecodeSurfaces = static_cast<unsigned long>(numSurfaces);
      info.vidLock = ctxLock_;
      info.ulWidth = fmt->coded_width;
      info.ulHeight = fmt->coded_height;
      info.ulMaxWidth = maxW;
      info.ulMaxHeight = maxH;
      info.ulTargetWidth = static_cast<unsigned long>(targetW);
      info.ulTargetHeight = static_cast<unsigned long>(targetH);
      info.display_area.left = static_cast<short>(dLeft);
      info.display_area.top = static_cast<short>(dTop);
      info.display_area.right = static_cast<short>(dRight);
      info.display_area.bottom = static_cast<short>(dBottom);
      info.target_rect.left = 0;
      info.target_rect.top = 0;
      info.target_rect.right = static_cast<short>(targetW);
      info.target_rect.bottom = static_cast<short>(targetH);

      CUresult cr = cuvidLib_->cuvidCreateDecoder(&decoder_, &info);
      if ((cr != CUDA_SUCCESS || !decoder_) &&
          (maxW > fmt->coded_width || maxH > fmt->coded_height ||
           numSurfaces > static_cast<int>(fmt->min_num_decode_surfaces) + 2)) {
        // Tighter VRAM budget retry for 4GB/6GB entry-level modern GPUs
        // (e.g. RTX 3050 Laptop / GTX 1650) under high-res 10-bit/4:4:4 streams.
        LOG_WARN("cuvidCreateDecoder failed (cr=" + std::to_string(cr) +
                 "); retrying with exact coded bounds and tighter DPB");
        maxW = fmt->coded_width;
        maxH = fmt->coded_height;
        numSurfaces = std::max<int>(
            static_cast<int>(fmt->min_num_decode_surfaces) + 2, 4);
        info.ulMaxWidth = maxW;
        info.ulMaxHeight = maxH;
        info.ulNumDecodeSurfaces = static_cast<unsigned long>(numSurfaces);
        cr = cuvidLib_->cuvidCreateDecoder(&decoder_, &info);
      }
      if (cr != CUDA_SUCCESS || !decoder_) {
        // Final retry with cudaVideoCreate_Default if PreferCUVID was rejected.
        info.ulCreationFlags = cudaVideoCreate_Default;
        cr = cuvidLib_->cuvidCreateDecoder(&decoder_, &info);
      }
      if (cr != CUDA_SUCCESS || !decoder_) {
        LOG_ERROR("cuvidCreateDecoder failed: " + std::to_string(cr));
        lastCallbackError_ = -1;
        break;
      }

      activeCodec_ = fmt->codec;
      chromaFormat_ = fmt->chroma_format;
      surfaceFormat_ = outFmt;
      bitDepth_ = bitDepth;
      dispWidth_ = dispW;
      dispHeight_ = dispH;
      targetWidth_ = targetW;
      targetHeight_ = targetH;
      maxCodedW_ = maxW;
      maxCodedH_ = maxH;
      dpbSurfaces_ = numSurfaces;
      reconfigCount_++;

      LOG_INFO("NVDEC sequence ready: " + std::to_string(dispWidth_) + "x" +
               std::to_string(dispHeight_) + " " + std::to_string(bitDepth_) +
               "-bit chroma=" +
               std::to_string(chromaFormat_ == cudaVideoChromaFormat_444 ? 444
                                                                         : 420) +
               " hdr10=" + std::to_string(isHdr10_) + " dpb=" +
               std::to_string(dpbSurfaces_));
      retSurfaces = numSurfaces;
    } while (false);

    PopContextQuiet();
    return retSurfaces;
  }

  int HandleDecode(CUVIDPICPARAMS *pic) {
    if (!decoder_ || !pic) {
      // Missing sequence header before P-frame -> ask caller for IDR.
      lastCallbackError_ = -2;
      return 0;
    }
    CUresult cr = cuvidLib_->cuvidDecodePicture(decoder_, pic);
    if (cr != CUDA_SUCCESS) {
      LOG_WARN("cuvidDecodePicture failed: " + std::to_string(cr));
      lastCallbackError_ = -1;
      return 0;
    }
    return 1;
  }

  int HandleDisplay(CUVIDPARSERDISPINFO *disp) {
    if (!disp || !decoder_ || !curCallback_) return 1;

    if (cudaLib_->cuCtxPushCurrent(cuCtx_) != CUDA_SUCCESS) {
      lastCallbackError_ = -1;
      return 0;
    }

    int ret = 0;
    unsigned long long srcDevPtr = 0;
    unsigned int srcPitch = 0;
    bool mapped = false;

    do {
      CUVIDPROCPARAMS proc = {};
      proc.progressive_frame = disp->progressive_frame;
      proc.second_field = 0;
      proc.top_field_first = disp->top_field_first;
      proc.unpaired_field = (disp->repeat_first_field < 0) ? 1 : 0;
      proc.output_stream = cuStream_;

      CUresult cr = cuvidLib_->cuvidMapVideoFrame(
          decoder_, disp->picture_index, &srcDevPtr, &srcPitch, &proc);
      if (cr != CUDA_SUCCESS || !srcDevPtr || srcPitch == 0) {
        LOG_WARN("cuvidMapVideoFrame failed: " + std::to_string(cr));
        lastCallbackError_ = -1;
        break;
      }
      mapped = true;

      const int64_t tConv0 = QpcNow();

      if (!native_.EnsureTexture(dispWidth_, dispHeight_)) {
        LOG_ERROR("NativeDevice::EnsureTexture failed");
        lastCallbackError_ = -1;
        break;
      }
      if (!EnsureGpuBuffers(dispWidth_, dispHeight_)) {
        lastCallbackError_ = -1;
        break;
      }

      // Launch PTX YUV -> BGRA8 kernel in VRAM.
      if (!LaunchColorKernel(srcDevPtr, static_cast<int32_t>(srcPitch))) {
        lastCallbackError_ = -1;
        break;
      }

      // Copy dBgra_ -> D3D11 ring texture (zero CPU/PCIe copy).
      native_.next();
      ID3D11Texture2D *dstTex = native_.GetCurrentTexture();
      if (!dstTex) {
        lastCallbackError_ = -1;
        break;
      }

      if (!CopyBgraToD3D11Texture(dstTex)) {
        lastCallbackError_ = -1;
        break;
      }

      lastConvertUs_ = QpcElapsedUs(tConv0, QpcNow());
      framesDecoded_++;

      cuvidLib_->cuvidUnmapVideoFrame(decoder_, srcDevPtr);
      mapped = false;

      PopContextQuiet();
      curCallback_(dstTex, curObj_);
      return 1;
    } while (false);

    if (mapped) {
      cuvidLib_->cuvidUnmapVideoFrame(decoder_, srcDevPtr);
    }
    PopContextQuiet();
    return ret;
  }

  bool LaunchColorKernel(unsigned long long srcDevPtr, int32_t srcPitch) {
    uint64_t p_src = static_cast<uint64_t>(srcDevPtr);
    int32_t p_pitch = srcPitch;
    int32_t p_plane_offset = targetHeight_ * srcPitch;
    uint64_t p_bgra = static_cast<uint64_t>(dBgra_);
    int32_t p_bgra_pitch = bgraPitch_;
    int32_t p_w = dispWidth_;
    int32_t p_h = dispHeight_;

    const unsigned int bx = 16;
    const unsigned int by = 16;
    const unsigned int gx = (static_cast<unsigned int>(dispWidth_) + bx - 1) / bx;
    const unsigned int gy = (static_cast<unsigned int>(dispHeight_) + by - 1) / by;

    CUresult cr = CUDA_SUCCESS;
    if (isHdr10_ &&
        (surfaceFormat_ == cudaVideoSurfaceFormat_P016 ||
         surfaceFormat_ == cudaVideoSurfaceFormat_YUV444_16Bit)) {
      void *params[] = {&p_src, &p_pitch, &p_plane_offset, &p_bgra,
                        &p_bgra_pitch, &p_w, &p_h};
      CUfunction hdrFn =
          (surfaceFormat_ == cudaVideoSurfaceFormat_YUV444_16Bit)
              ? fnYuv444_16Hdr10_
              : fnP016Hdr10_;
      cr = cudaLib_->cuLaunchKernel(hdrFn, gx, gy, 1, bx, by, 1, 0, cuStream_,
                                    params, nullptr);
    } else {
      ColorMatrixCoeffs m = SelectColorMatrix(matrixCoeffs_, fullRange_);
      void *params[] = {&p_src,        &p_pitch,     &p_plane_offset,
                        &p_bgra,       &p_bgra_pitch, &p_w,
                        &p_h,          &m.y_off,     &m.y_scale,
                        &m.cr_r,       &m.cb_g,      &m.cr_g,
                        &m.cb_b};
      CUfunction fn = fnNv12_;
      switch (surfaceFormat_) {
      case cudaVideoSurfaceFormat_P016:
        fn = fnP016_;
        break;
      case cudaVideoSurfaceFormat_YUV444:
        fn = fnYuv444_;
        break;
      case cudaVideoSurfaceFormat_YUV444_16Bit:
        fn = fnYuv444_16_;
        break;
      default:
        fn = fnNv12_;
        break;
      }
      cr = cudaLib_->cuLaunchKernel(fn, gx, gy, 1, bx, by, 1, 0, cuStream_,
                                    params, nullptr);
    }

    if (cr != CUDA_SUCCESS) {
      LOG_ERROR("cuLaunchKernel color convert failed: " + std::to_string(cr));
      return false;
    }
    return true;
  }

  bool CopyBgraToD3D11Texture(ID3D11Texture2D *dstTex) {
    // Path A: Direct CUDA-D3D11 registration on the NativeDevice ring slot
    // (true zero-copy, zero intermediate GPU texture copy).
    if (interopMode_ == InteropMode::Direct) {
      CUgraphicsResource res = nullptr;
      auto it = directRegCache_.find(dstTex);
      if (it != directRegCache_.end()) {
        res = it->second;
      } else {
        CUresult cr = cudaLib_->cuGraphicsD3D11RegisterResource(
            &res, dstTex, CU_GRAPHICS_REGISTER_FLAGS_NONE);
        if (cr == CUDA_SUCCESS && res) {
          directRegCache_[dstTex] = res;
        } else {
          // Driver disallowed MISC_SHARED registration; try non-shared VRAM staging.
          interopMode_ = InteropMode::StagingVram;
          directInterop_ = false;
          for (auto &kv : directRegCache_) {
            if (kv.second) cudaLib_->cuGraphicsUnregisterResource(kv.second);
          }
          directRegCache_.clear();
        }
      }

      if (interopMode_ == InteropMode::Direct && res) {
        if (CopyDeviceBgraToRegisteredResource(res)) {
          return true;
        }
        interopMode_ = InteropMode::StagingVram;
        directInterop_ = false;
      }
    }

    // Path B: Persistent non-shared VRAM interop texture + GPU CopyResource.
    if (interopMode_ == InteropMode::StagingVram) {
      if (EnsureStagingTexture(dispWidth_, dispHeight_) &&
          CopyDeviceBgraToRegisteredResource(stagingReg_)) {
        native_.context_->CopyResource(dstTex, stagingTex_.Get());
        native_.context_->Flush();
        native_.EndQuery();
        native_.Query();
        return true;
      }
      // CUDA-D3D11 interop unavailable (e.g. Windows Session 0 or cross-GPU
      // Optimus where D3D11 device is on iGPU while CUDA is on dGPU).
      interopMode_ = InteropMode::HostStaging;
      directInterop_ = false;
    }

    // Path C: Host-staged CUDA DtoH -> D3D11 UpdateSubresource fallback.
    const size_t bytes =
        static_cast<size_t>(bgraPitch_) * static_cast<size_t>(dispHeight_);
    if (hostBgra_.size() < bytes) {
      hostBgra_.resize(bytes);
    }
    CUresult cr = cudaLib_->cuMemcpyDtoHAsync(hostBgra_.data(), dBgra_, bytes,
                                              cuStream_);
    if (cr != CUDA_SUCCESS) {
      LOG_ERROR("cuMemcpyDtoHAsync fallback failed: " + std::to_string(cr));
      return false;
    }
    cr = cudaLib_->cuStreamSynchronize(cuStream_);
    if (cr != CUDA_SUCCESS) {
      LOG_ERROR("cuStreamSynchronize fallback failed: " + std::to_string(cr));
      return false;
    }
    native_.context_->UpdateSubresource(dstTex, 0, nullptr, hostBgra_.data(),
                                        static_cast<UINT>(bgraPitch_), 0);
    native_.context_->Flush();
    native_.EndQuery();
    native_.Query();
    return true;
  }

  bool CopyDeviceBgraToRegisteredResource(CUgraphicsResource res) {
    CUresult cr = cudaLib_->cuGraphicsMapResources(1, &res, cuStream_);
    if (cr != CUDA_SUCCESS) {
      LOG_WARN("cuGraphicsMapResources failed: " + std::to_string(cr));
      return false;
    }

    CUarray cuArr = nullptr;
    cr = cudaLib_->cuGraphicsSubResourceGetMappedArray(&cuArr, res, 0, 0);
    if (cr != CUDA_SUCCESS || !cuArr) {
      cudaLib_->cuGraphicsUnmapResources(1, &res, cuStream_);
      LOG_WARN("cuGraphicsSubResourceGetMappedArray failed: " +
               std::to_string(cr));
      return false;
    }

    CUDA_MEMCPY2D copy = {};
    copy.srcMemoryType = CU_MEMORYTYPE_DEVICE;
    copy.srcDevice = dBgra_;
    copy.srcPitch = static_cast<size_t>(bgraPitch_);
    copy.dstMemoryType = CU_MEMORYTYPE_ARRAY;
    copy.dstArray = cuArr;
    copy.WidthInBytes = static_cast<size_t>(dispWidth_ * 4);
    copy.Height = static_cast<size_t>(dispHeight_);

    cr = cudaLib_->cuMemcpy2DAsync(&copy, cuStream_);
    cudaLib_->cuGraphicsUnmapResources(1, &res, cuStream_);
    if (cr != CUDA_SUCCESS) {
      LOG_WARN("cuMemcpy2DAsync failed: " + std::to_string(cr));
      return false;
    }

    cr = cudaLib_->cuStreamSynchronize(cuStream_);
    if (cr != CUDA_SUCCESS) {
      LOG_WARN("cuStreamSynchronize failed: " + std::to_string(cr));
      return false;
    }
    return true;
  }

  NativeDevice native_;
  CudaFunctions *cudaLib_ = nullptr;
  CuvidFunctions *cuvidLib_ = nullptr;

  CUdevice cuDevice_ = 0;
  CUcontext cuCtx_ = nullptr;
  CUstream cuStream_ = nullptr;
  CUmodule cuModule_ = nullptr;
  CUvideoctxlock ctxLock_ = nullptr;
  CUvideoparser parser_ = nullptr;
  CUvideodecoder decoder_ = nullptr;

  CUfunction fnNv12_ = nullptr;
  CUfunction fnP016_ = nullptr;
  CUfunction fnP016Hdr10_ = nullptr;
  CUfunction fnYuv444_ = nullptr;
  CUfunction fnYuv444_16_ = nullptr;
  CUfunction fnYuv444_16Hdr10_ = nullptr;

  DataFormat dataFormat_ = H265;
  cudaVideoCodec videoCodec_ = cudaVideoCodec_HEVC;
  cudaVideoCodec activeCodec_ = cudaVideoCodec_HEVC;
  cudaVideoChromaFormat chromaFormat_ = cudaVideoChromaFormat_420;
  cudaVideoSurfaceFormat surfaceFormat_ = cudaVideoSurfaceFormat_NV12;

  int32_t dispWidth_ = 0;
  int32_t dispHeight_ = 0;
  int32_t targetWidth_ = 0;
  int32_t targetHeight_ = 0;
  unsigned int maxCodedW_ = 0;
  unsigned int maxCodedH_ = 0;
  int32_t bitDepth_ = 8;
  int32_t dpbSurfaces_ = 0;
  int32_t matrixCoeffs_ = 1; // BT.709
  bool fullRange_ = false;
  bool isHdr10_ = false;
  uint32_t maxDisplayDelay_ = 0;

  enum class InteropMode { Direct, StagingVram, HostStaging };

  // VRAM conversion & D3D11 interop state
  CUdeviceptr dBgra_ = 0;
  int32_t bgraAllocW_ = 0;
  int32_t bgraAllocH_ = 0;
  int32_t bgraPitch_ = 0;
  InteropMode interopMode_ = InteropMode::Direct;
  bool directInterop_ = true;
  std::unordered_map<ID3D11Texture2D *, CUgraphicsResource> directRegCache_;
  ComPtr<ID3D11Texture2D> stagingTex_;
  CUgraphicsResource stagingReg_ = nullptr;
  std::vector<uint8_t> hostBgra_;

  // Active decode call context
  NvdecNativeDecodeCallback curCallback_ = nullptr;
  const void *curObj_ = nullptr;
  int lastCallbackError_ = 0;

  // Telemetry
  uint64_t framesDecoded_ = 0;
  uint64_t reconfigCount_ = 0;
  uint64_t errorCount_ = 0;
  uint32_t lastDecodeUs_ = 0;
  uint32_t lastConvertUs_ = 0;
  double avgDecodeUs_ = 0.0;
};

} // namespace

extern "C" {

void *nvdec_native_new_decoder(void *handle, int64_t luid, int32_t dataFormat) {
  try {
    auto *dec = new NvdecNativeDecoder();
    if (!dec->Init(handle, luid, dataFormat)) {
      delete dec;
      return nullptr;
    }
    return dec;
  } catch (...) {
    LOG_ERROR("nvdec_native_new_decoder: unhandled exception");
    return nullptr;
  }
}

int nvdec_native_decode(void *decoder, const uint8_t *data, int32_t length,
                        NvdecNativeDecodeCallback callback, const void *obj) {
  if (!decoder) return -1;
  try {
    return static_cast<NvdecNativeDecoder *>(decoder)->Decode(data, length,
                                                              callback, obj);
  } catch (...) {
    LOG_ERROR("nvdec_native_decode: unhandled exception");
    return -1;
  }
}

int nvdec_native_flush(void *decoder, NvdecNativeDecodeCallback callback,
                       const void *obj) {
  if (!decoder) return -1;
  try {
    return static_cast<NvdecNativeDecoder *>(decoder)->Flush(callback, obj);
  } catch (...) {
    LOG_ERROR("nvdec_native_flush: unhandled exception");
    return -1;
  }
}

int nvdec_native_set_max_display_delay(void *decoder, uint32_t max_delay) {
  if (!decoder) return -1;
  try {
    return static_cast<NvdecNativeDecoder *>(decoder)->SetMaxDisplayDelay(
        max_delay);
  } catch (...) {
    LOG_ERROR("nvdec_native_set_max_display_delay: unhandled exception");
    return -1;
  }
}

int nvdec_native_get_telemetry(void *decoder, NvdecNativeTelemetry *out) {
  if (!decoder || !out) return -1;
  try {
    return static_cast<NvdecNativeDecoder *>(decoder)->GetTelemetry(out);
  } catch (...) {
    LOG_ERROR("nvdec_native_get_telemetry: unhandled exception");
    return -1;
  }
}

void nvdec_native_destroy_decoder(void *decoder) {
  if (!decoder) return;
  try {
    delete static_cast<NvdecNativeDecoder *>(decoder);
  } catch (...) {
    LOG_ERROR("nvdec_native_destroy_decoder: unhandled exception");
  }
}

} // extern "C"
