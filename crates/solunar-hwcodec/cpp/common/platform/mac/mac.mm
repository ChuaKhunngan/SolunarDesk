// SPDX-License-Identifier: AGPL-3.0-only
// Originally based on RustDesk hwcodec; modified and extended by SolunarDesk Contributors (2026).

#include <AVFoundation/AVFoundation.h>
#include <CoreFoundation/CoreFoundation.h>
#include <CoreMedia/CoreMedia.h>
#include <MacTypes.h>
#import <Metal/Metal.h>
#include <VideoToolbox/VideoToolbox.h>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <pthread.h>
#include <ratio>
#include <sys/_types/_int32_t.h>
#include <sys/event.h>
#include <unistd.h>
#include "../../log.h"

#if defined(__APPLE__)
#include <TargetConditionals.h>
#endif

static const CMVideoCodecType kSolunarCodecAV1 = (CMVideoCodecType)0x61763031; // 'av01'

// ---------------------- Core: More Robust Hardware Encoder Detection ----------------------
static int32_t hasHardwareEncoderForCodec(CMVideoCodecType codecType) {
    // ---------- Path A: Quick Query with Enable + Require ----------
    CFMutableDictionaryRef spec = CFDictionaryCreateMutable(kCFAllocatorDefault, 0,
                                                            &kCFTypeDictionaryKeyCallBacks,
                                                            &kCFTypeDictionaryValueCallBacks);
    CFDictionarySetValue(spec, kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder, kCFBooleanTrue);
    CFDictionarySetValue(spec, kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder, kCFBooleanTrue);

    CFDictionaryRef properties = NULL;
    CFStringRef outID = NULL;

    // Use 1280x720 for capability detection to reduce the probability of "no hardware encoding" due to resolution/level issues.
    OSStatus result = VTCopySupportedPropertyDictionaryForEncoder(1280, 720, codecType, spec, &outID, &properties);

    if (properties) CFRelease(properties);
    if (outID) CFRelease(outID);
    if (spec) CFRelease(spec);

    if (result == noErr) {
        return 1;
    }

    // ---------- Path B: Create Session and Read UsingHardwareAcceleratedVideoEncoder ----------
    CFMutableDictionaryRef enableOnly = CFDictionaryCreateMutable(kCFAllocatorDefault, 0,
                                                                  &kCFTypeDictionaryKeyCallBacks,
                                                                  &kCFTypeDictionaryValueCallBacks);
    CFDictionarySetValue(enableOnly, kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder, kCFBooleanTrue);

    VTCompressionSessionRef session = NULL;
    OSStatus st = VTCompressionSessionCreate(kCFAllocatorDefault,
                                             1280, 720, codecType,
                                             enableOnly,      /* encoderSpecification */
                                             NULL,            /* sourceImageBufferAttributes */
                                             NULL,            /* compressedDataAllocator */
                                             NULL,            /* outputCallback */
                                             NULL,            /* outputRefCon */
                                             &session);
    if (enableOnly) CFRelease(enableOnly);

    if (st != noErr || !session) {
        return 0;
    }

    OSStatus prepareStatus = VTCompressionSessionPrepareToEncodeFrames(session);
    if (prepareStatus != noErr) {
        VTCompressionSessionInvalidate(session);
        CFRelease(session);
        return 0;
    }

    CFBooleanRef usingHW = NULL;
    st = VTSessionCopyProperty(session,
                               kVTCompressionPropertyKey_UsingHardwareAcceleratedVideoEncoder,
                               kCFAllocatorDefault,
                               (void **)&usingHW);

    Boolean isHW = (st == noErr && usingHW && CFBooleanGetValue(usingHW));

    if (usingHW) CFRelease(usingHW);
    VTCompressionSessionInvalidate(session);
    CFRelease(session);

    return isHW ? 1 : 0;
}

static int32_t hasHardwareEncoder(bool h265) {
    return hasHardwareEncoderForCodec(h265 ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264);
}

// Dynamically probes whether a specific hardware-accelerated VideoToolbox profile
// (e.g. HEVC Main10 for HDR10, or HEVC Main 4:4:4) is supported by the active Media Engine.
static int32_t hasHardwareEncoderProfile(CMVideoCodecType codecType, CFStringRef profileLevel) {
    if (!profileLevel) return 0;
    CFMutableDictionaryRef spec = CFDictionaryCreateMutable(kCFAllocatorDefault, 0,
                                                            &kCFTypeDictionaryKeyCallBacks,
                                                            &kCFTypeDictionaryValueCallBacks);
    CFDictionarySetValue(spec, kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder, kCFBooleanTrue);
    CFDictionarySetValue(spec, kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder, kCFBooleanTrue);

    VTCompressionSessionRef session = NULL;
    OSStatus st = VTCompressionSessionCreate(kCFAllocatorDefault,
                                             1280, 720, codecType,
                                             spec,
                                             NULL,
                                             NULL,
                                             NULL,
                                             NULL,
                                             &session);
    if (spec) CFRelease(spec);
    if (st != noErr || !session) {
        return 0;
    }

    // Match real-time streaming path when probing profile support (best-effort).
    VTSessionSetProperty(session, kVTCompressionPropertyKey_RealTime, kCFBooleanTrue);

    st = VTSessionSetProperty(session, kVTCompressionPropertyKey_ProfileLevel, profileLevel);
    if (st != noErr) {
        VTCompressionSessionInvalidate(session);
        CFRelease(session);
        return 0;
    }

    OSStatus prep = VTCompressionSessionPrepareToEncodeFrames(session);
    Boolean isHW = false;
    if (prep == noErr) {
        CFBooleanRef usingHW = NULL;
        OSStatus propSt = VTSessionCopyProperty(session,
                                                kVTCompressionPropertyKey_UsingHardwareAcceleratedVideoEncoder,
                                                kCFAllocatorDefault,
                                                (void **)&usingHW);
        isHW = (propSt == noErr && usingHW && CFBooleanGetValue(usingHW));
        if (usingHW) CFRelease(usingHW);
    }

    VTCompressionSessionInvalidate(session);
    CFRelease(session);
    return isHW ? 1 : 0;
}

// -------------- Your Public Interface: Unchanged ------------------
extern "C" void checkVideoToolboxSupport(int32_t *h264Encoder, int32_t *h265Encoder, int32_t *h264Decoder, int32_t *h265Decoder) {
    // https://stackoverflow.com/questions/50956097/determine-if-ios-device-can-support-hevc-encoding
    *h264Encoder = hasHardwareEncoder(false);
    *h265Encoder = hasHardwareEncoder(true);

    *h264Decoder = VTIsHardwareDecodeSupported(kCMVideoCodecType_H264);
    *h265Decoder = VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC);

    return;
}

extern "C" int32_t checkVideoToolboxAv1DecodeSupport() {
    // kCMVideoCodecType_AV1 = 'av01' (0x61763031); M3/M4/M5+ returns 1, M1/M2 returns 0.
    return VTIsHardwareDecodeSupported(kSolunarCodecAV1) ? 1 : 0;
}

extern "C" int32_t checkVideoToolboxAv1EncodeSupport() {
    // Dynamically probes VideoToolbox hardware AV1 encoding (future-proof for M5/M6+).
    return hasHardwareEncoderForCodec(kSolunarCodecAV1);
}

typedef struct MacGpuInfoFFI {
    char name[128];
    uint64_t vram_mb;
    int32_t is_uma;
} MacGpuInfoFFI;

typedef struct MacHardwareProfileFFI {
    int32_t gpu_count;
    MacGpuInfoFFI gpus[4];
    int32_t enc_h264;
    int32_t enc_h265;
    int32_t enc_av1;
    int32_t enc_sdr10;
    int32_t enc_hdr10;
    int32_t enc_i444;
    int32_t enc_i444_8bit;
    int32_t enc_i444_10bit;
    int32_t dec_h264;
    int32_t dec_h265;
    int32_t dec_av1;
    int32_t dec_sdr10;
    int32_t dec_hdr10;
    int32_t dec_i444;
    int32_t dec_i444_8bit;
    int32_t dec_i444_10bit;
} MacHardwareProfileFFI;

struct MiniProbeEncOut {
    CMFormatDescriptionRef fmt = NULL;
    CMSampleBufferRef sbuf = NULL;
};

static void miniProbeEncCallback(void *refCon, void *, OSStatus status,
                                 VTEncodeInfoFlags infoFlags, CMSampleBufferRef sbuf) {
    MiniProbeEncOut *out = (MiniProbeEncOut *)refCon;
    if (!out || out->fmt || status != noErr || !sbuf) return;
    if ((infoFlags & kVTEncodeInfo_FrameDropped) != 0) return;
    if (CMSampleBufferGetTotalSampleSize(sbuf) == 0) return;
    CMFormatDescriptionRef f = CMSampleBufferGetFormatDescription(sbuf);
    if (f) {
        out->fmt = (CMFormatDescriptionRef)CFRetain(f);
        out->sbuf = (CMSampleBufferRef)CFRetain(sbuf);
    }
}

static bool verifyHvcc444(CMFormatDescriptionRef fmt, int expectedBitDepthMinus8) {
    if (!fmt) return false;
    CFDictionaryRef atoms = (CFDictionaryRef)CMFormatDescriptionGetExtension(
        fmt, kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms);
    if (!atoms) return false;
    CFDataRef hvcc = (CFDataRef)CFDictionaryGetValue(atoms, CFSTR("hvcC"));
    if (!hvcc || CFDataGetLength(hvcc) < 23) return false;
    const uint8_t *bytes = CFDataGetBytePtr(hvcc);
    if (!bytes) return false;
    // ISO/IEC 14496-15 §8.3.3.1.2 HEVCDecoderConfigurationRecord:
    // byte 16 bits [1:0] = chromaFormat (1=4:2:0, 2=4:2:2, 3=4:4:4)
    // byte 17 bits [2:0] = bitDepthLumaMinus8 (0=8-bit, 2=10-bit)
    // byte 18 bits [2:0] = bitDepthChromaMinus8 (0=8-bit, 2=10-bit)
    int chromaFormat = bytes[16] & 0x03;
    int bitDepthLumaMinus8 = bytes[17] & 0x07;
    int bitDepthChromaMinus8 = bytes[18] & 0x07;
    return (chromaFormat == 3) &&
           (bitDepthLumaMinus8 >= expectedBitDepthMinus8) &&
           (bitDepthChromaMinus8 >= expectedBitDepthMinus8);
}

static bool probeMiniHevc444Encode(CFStringRef profileLevel, OSType pixFmt,
                                   bool requireHW, int expectedBitDepthMinus8,
                                   CMFormatDescriptionRef *outFmt,
                                   CMSampleBufferRef *outSample) {
    if (outFmt) *outFmt = NULL;
    if (outSample) *outSample = NULL;
    if (!profileLevel) return false;

    CFMutableDictionaryRef spec = CFDictionaryCreateMutable(
        kCFAllocatorDefault, 0, &kCFTypeDictionaryKeyCallBacks,
        &kCFTypeDictionaryValueCallBacks);
    if (requireHW) {
        CFDictionarySetValue(spec, kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder, kCFBooleanTrue);
        CFDictionarySetValue(spec, kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder, kCFBooleanTrue);
    } else {
        CFDictionarySetValue(spec, kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder, kCFBooleanFalse);
    }

    MiniProbeEncOut encOut;
    VTCompressionSessionRef session = NULL;
    OSStatus st = VTCompressionSessionCreate(
        kCFAllocatorDefault, 128, 128, kCMVideoCodecType_HEVC, spec, NULL, NULL,
        miniProbeEncCallback, &encOut, &session);
    if (spec) CFRelease(spec);
    if (st != noErr || !session) return false;

    if (requireHW) {
        VTSessionSetProperty(session, kVTCompressionPropertyKey_RealTime, kCFBooleanTrue);
    }
    st = VTSessionSetProperty(session, kVTCompressionPropertyKey_ProfileLevel, profileLevel);
    if (st != noErr) {
        VTCompressionSessionInvalidate(session);
        CFRelease(session);
        return false;
    }

    bool ok = false;
    if (VTCompressionSessionPrepareToEncodeFrames(session) == noErr) {
        bool hwOk = true;
        if (requireHW) {
            CFBooleanRef usingHW = NULL;
            OSStatus pst = VTSessionCopyProperty(
                session, kVTCompressionPropertyKey_UsingHardwareAcceleratedVideoEncoder,
                kCFAllocatorDefault, (void **)&usingHW);
            hwOk = (pst == noErr && usingHW && CFBooleanGetValue(usingHW));
            if (usingHW) CFRelease(usingHW);
        }
        if (hwOk) {
            CVPixelBufferRef pb = NULL;
            bool encoded = false;
            if (CVPixelBufferCreate(kCFAllocatorDefault, 128, 128, pixFmt, NULL, &pb) == kCVReturnSuccess && pb) {
                OSStatus est = VTCompressionSessionEncodeFrame(
                    session, pb, CMTimeMake(0, 60), kCMTimeInvalid, NULL, NULL, NULL);
                OSStatus cst = VTCompressionSessionCompleteFrames(session, kCMTimeInvalid);
                encoded = (est == noErr && cst == noErr);
                CVPixelBufferRelease(pb);
            }
            if (encoded && requireHW) {
                // Re-verify after encoding that VideoToolbox did not silently fall back to SW.
                CFBooleanRef usingHWAfter = NULL;
                OSStatus pstAfter = VTSessionCopyProperty(
                    session, kVTCompressionPropertyKey_UsingHardwareAcceleratedVideoEncoder,
                    kCFAllocatorDefault, (void **)&usingHWAfter);
                hwOk = (pstAfter == noErr && usingHWAfter && CFBooleanGetValue(usingHWAfter));
                if (usingHWAfter) CFRelease(usingHWAfter);
            }
            if (encoded && hwOk && encOut.fmt && encOut.sbuf &&
                verifyHvcc444(encOut.fmt, expectedBitDepthMinus8)) {
                ok = true;
                if (outFmt) {
                    *outFmt = encOut.fmt;
                    encOut.fmt = NULL;
                }
                if (outSample) {
                    *outSample = encOut.sbuf;
                    encOut.sbuf = NULL;
                }
            }
        }
    }

    if (encOut.fmt) CFRelease(encOut.fmt);
    if (encOut.sbuf) CFRelease(encOut.sbuf);
    VTCompressionSessionInvalidate(session);
    CFRelease(session);
    return ok;
}

struct MiniProbeDecOut {
    bool decodedOk = false;
};

static void miniProbeDecCallback(void *refCon, void *, OSStatus status, VTDecodeInfoFlags,
                                 CVImageBufferRef imageBuffer, CMTime, CMTime) {
    MiniProbeDecOut *out = (MiniProbeDecOut *)refCon;
    if (out && status == noErr && imageBuffer != NULL) {
        out->decodedOk = true;
    }
}

static bool probeMiniHevc444Decode(CMFormatDescriptionRef fmt, CMSampleBufferRef sbuf) {
    if (!fmt || !sbuf) return false;
    CFMutableDictionaryRef decSpec = CFDictionaryCreateMutable(
        kCFAllocatorDefault, 0, &kCFTypeDictionaryKeyCallBacks,
        &kCFTypeDictionaryValueCallBacks);
    CFDictionarySetValue(decSpec, kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder, kCFBooleanTrue);
    CFDictionarySetValue(decSpec, kVTVideoDecoderSpecification_RequireHardwareAcceleratedVideoDecoder, kCFBooleanTrue);

    MiniProbeDecOut decOut;
    VTDecompressionSessionRef dec = NULL;
    VTDecompressionOutputCallbackRecord cbRec = { miniProbeDecCallback, &decOut };
    OSStatus st = VTDecompressionSessionCreate(
        kCFAllocatorDefault, fmt, decSpec, NULL, &cbRec, &dec);
    if (decSpec) CFRelease(decSpec);
    if (st != noErr || !dec) return false;

    CFBooleanRef usingHW = NULL;
    OSStatus pst = VTSessionCopyProperty(
        dec, kVTDecompressionPropertyKey_UsingHardwareAcceleratedVideoDecoder,
        kCFAllocatorDefault, (void **)&usingHW);
    bool isHW = (pst == noErr && usingHW && CFBooleanGetValue(usingHW));
    if (usingHW) CFRelease(usingHW);

    bool frameOk = false;
    if (isHW) {
        OSStatus dst = VTDecompressionSessionDecodeFrame(dec, sbuf, 0, NULL, NULL);
        if (dst == noErr) {
            VTDecompressionSessionWaitForAsynchronousFrames(dec);
            frameOk = decOut.decodedOk;
        }
    }

    VTDecompressionSessionInvalidate(dec);
    CFRelease(dec);
    return isHW && frameOk;
}

static void probeHardwareHevc444Profile(CFStringRef profileLevel, OSType pixFmt,
                                        int expectedBitDepthMinus8,
                                        int32_t *outEncHw, int32_t *outDecHw) {
    *outEncHw = 0;
    *outDecHw = 0;
    CMFormatDescriptionRef fmt = NULL;
    CMSampleBufferRef sbuf = NULL;
    if (probeMiniHevc444Encode(profileLevel, pixFmt, true, expectedBitDepthMinus8, &fmt, &sbuf)) {
        *outEncHw = 1;
    } else {
        // Hardware 4:4:4 encode unavailable; synthesize a 128x128 4:4:4 CMSampleBuffer
        // in software so hardware 4:4:4 decode is probed independently without chip hardcoding.
        const OSType swCandidates10[] = {
            kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange,
            kCVPixelFormatType_444YpCbCr10,
            kCVPixelFormatType_ARGB2101010LEPacked,
        };
        const OSType swCandidates8[] = {
            kCVPixelFormatType_444YpCbCr8,
            kCVPixelFormatType_444YpCbCr8BiPlanarVideoRange,
            kCVPixelFormatType_32BGRA,
        };
        const OSType *candidates = (expectedBitDepthMinus8 >= 2) ? swCandidates10 : swCandidates8;
        const size_t count = (expectedBitDepthMinus8 >= 2)
            ? (sizeof(swCandidates10) / sizeof(swCandidates10[0]))
            : (sizeof(swCandidates8) / sizeof(swCandidates8[0]));
        for (size_t i = 0; i < count && !(fmt && sbuf); ++i) {
            if (fmt) { CFRelease(fmt); fmt = NULL; }
            if (sbuf) { CFRelease(sbuf); sbuf = NULL; }
            probeMiniHevc444Encode(profileLevel, candidates[i], false,
                                   expectedBitDepthMinus8, &fmt, &sbuf);
        }
    }
    if (fmt && sbuf) {
        if (probeMiniHevc444Decode(fmt, sbuf)) {
            *outDecHw = 1;
        }
    }
    if (fmt) CFRelease(fmt);
    if (sbuf) CFRelease(sbuf);
}

extern "C" void hwcodec_macos_query_hardware_profile(MacHardwareProfileFFI *out) {
    if (!out) return;
    memset(out, 0, sizeof(MacHardwareProfileFFI));

    @autoreleasepool {
        NSArray<id<MTLDevice>> *devices = MTLCopyAllDevices();
        if (devices.count == 0) {
            id<MTLDevice> def = MTLCreateSystemDefaultDevice();
            if (def) {
                devices = @[ def ];
            }
        }
        int32_t count = 0;
        for (id<MTLDevice> dev in devices) {
            if (count >= 4) break;
            if (!dev) continue;
            NSString *devName = dev.name ?: @"Metal GPU";
            const char *utf8 = [devName UTF8String];
            if (utf8) {
                snprintf(out->gpus[count].name, sizeof(out->gpus[count].name), "%s", utf8);
            }
            out->gpus[count].vram_mb = (uint64_t)(dev.recommendedMaxWorkingSetSize / (1024ULL * 1024ULL));
            out->gpus[count].is_uma = dev.hasUnifiedMemory ? 1 : 0;
            count++;
        }
        out->gpu_count = count;
    }

    out->enc_h264 = hasHardwareEncoderForCodec(kCMVideoCodecType_H264);
    out->enc_h265 = hasHardwareEncoderForCodec(kCMVideoCodecType_HEVC);
    out->enc_av1 = hasHardwareEncoderForCodec(kSolunarCodecAV1);
    out->enc_sdr10 = (out->enc_h265 && hasHardwareEncoderProfile(kCMVideoCodecType_HEVC, kVTProfileLevel_HEVC_Main10_AutoLevel)) ? 1 : 0;
    // ScreenCaptureKit native HDR10 PQ capture requires macOS 15.0+ (Sequoia);
    // on macOS 14 and earlier, SDR 10-bit still works, but HDR10 host capture is unavailable.
    NSOperatingSystemVersion osVer = [[NSProcessInfo processInfo] operatingSystemVersion];
    out->enc_hdr10 = (osVer.majorVersion >= 15) ? out->enc_sdr10 : 0;

    out->dec_h264 = VTIsHardwareDecodeSupported(kCMVideoCodecType_H264) ? 1 : 0;
    out->dec_h265 = VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC) ? 1 : 0;
    out->dec_av1 = VTIsHardwareDecodeSupported(kSolunarCodecAV1) ? 1 : 0;
    // VideoToolbox HEVC Main10 and AV1 hardware decoders natively output 10-bit P010.
    out->dec_sdr10 = (out->dec_h265 || out->dec_av1) ? 1 : 0;
    out->dec_hdr10 = out->dec_sdr10;

    // Mini-session round-trip probe for HEVC 4:4:4 (8-bit and 10-bit) hardware encode & decode:
    // verifies actual hvcC chroma_format_idc==3 + bit depth and RequireHardwareAcceleratedVideoDecoder.
    if (out->enc_h265 || out->dec_h265) {
        probeHardwareHevc444Profile(CFSTR("HEVC_Main444_AutoLevel"),
                                     kCVPixelFormatType_32BGRA, 0,
                                     &out->enc_i444_8bit, &out->dec_i444_8bit);
        probeHardwareHevc444Profile(CFSTR("HEVC_Main44410_AutoLevel"),
                                     kCVPixelFormatType_ARGB2101010LEPacked, 2,
                                     &out->enc_i444_10bit, &out->dec_i444_10bit);
    }
    out->enc_i444 = (out->enc_i444_8bit || out->enc_i444_10bit) ? 1 : 0;
    out->dec_i444 = (out->dec_i444_8bit || out->dec_i444_10bit) ? 1 : 0;
}

extern "C" uint64_t GetHwcodecGpuSignature() {
    int32_t h264Encoder = 0;
    int32_t h265Encoder = 0;
    int32_t h264Decoder = 0;
    int32_t h265Decoder = 0;
    checkVideoToolboxSupport(&h264Encoder, &h265Encoder, &h264Decoder, &h265Decoder);
    int32_t av1Decoder = checkVideoToolboxAv1DecodeSupport();
    int32_t av1Encoder = checkVideoToolboxAv1EncodeSupport();
    return ((uint64_t)av1Encoder << 40) | ((uint64_t)av1Decoder << 32) | ((uint64_t)h264Encoder << 24) | ((uint64_t)h265Encoder << 16) | ((uint64_t)h264Decoder << 8) | (uint64_t)h265Decoder;
}

static void *parent_death_monitor_thread(void *arg) {
  int kq = (intptr_t)arg;
  struct kevent events[1];

  int ret = kevent(kq, NULL, 0, events, 1, NULL);

  if (ret > 0) {
    // Parent process died, terminate this process
    LOG_INFO("Parent process died, terminating hwcodec check process");
    exit(1);
  }

  return NULL;
}

extern "C" int setup_parent_death_signal() {
  // On macOS, use kqueue to monitor parent process death
  pid_t parent_pid = getppid();
  int kq = kqueue();

  if (kq == -1) {
    LOG_DEBUG("Failed to create kqueue for parent monitoring");
    return -1;
  }

  struct kevent event;
  EV_SET(&event, parent_pid, EVFILT_PROC, EV_ADD | EV_ONESHOT, NOTE_EXIT, 0,
         NULL);

  int ret = kevent(kq, &event, 1, NULL, 0, NULL);

  if (ret == -1) {
    LOG_ERROR("Failed to register parent death monitoring on macOS\n");
    close(kq);
    return -1;
  } else {

    // Spawn a thread to monitor parent death
    pthread_t monitor_thread;
    ret = pthread_create(&monitor_thread, NULL, parent_death_monitor_thread,
                         (void *)(intptr_t)kq);

    if (ret != 0) {
      LOG_ERROR("Failed to create parent death monitor thread");
      close(kq);
      return -1;
    }

    // Detach the thread so it can run independently
    pthread_detach(monitor_thread);
    return 0;
  }
}
