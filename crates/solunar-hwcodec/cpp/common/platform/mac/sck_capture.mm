// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 SolunarDesk Contributors (ChuaKhunngan/SolunarDesk)

#import <AppKit/AppKit.h>
#import <CoreGraphics/CoreGraphics.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <Foundation/Foundation.h>
#import <IOSurface/IOSurface.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>

#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstdint>
#include <mutex>
#include <vector>

extern "C" {
typedef void (*SolunarSckFrameCallback)(void *iosurface, void *user_data);
int solunar_sck_display_is_wide_gamut(uint32_t display_id);
int solunar_sck_display_hdr_info(uint32_t display_id, int *is_hdr,
                                 int *max_nits);
void *solunar_sck_start(uint32_t display_id, int width, int height, int max_fps,
                        int wide_gamut_p3, int hdr10, int sdr_10bit, int i444,
                        int queue_depth, SolunarSckFrameCallback cb,
                        void *user_data);
void solunar_sck_set_queue_depth(int queue_depth);
void solunar_sck_stop(void *handle);
}

extern "C" int solunar_sck_display_is_wide_gamut(uint32_t display_id) {
  CGColorSpaceRef cs = CGDisplayCopyColorSpace((CGDirectDisplayID)display_id);
  if (!cs) {
    return 0;
  }
  bool wide = CGColorSpaceIsWideGamutRGB(cs);
  CGColorSpaceRelease(cs);
  return wide ? 1 : 0;
}

extern "C" int solunar_sck_display_hdr_info(uint32_t display_id, int *is_hdr,
                                            int *max_nits) {
  if (is_hdr) {
    *is_hdr = 0;
  }
  if (max_nits) {
    *max_nits = 0;
  }
  @autoreleasepool {
    NSArray<NSScreen *> *screens = [NSScreen screens];
    NSScreen *matched = nil;
    for (NSScreen *screen in screens) {
      NSNumber *num = screen.deviceDescription[@"NSScreenNumber"];
      if (num && num.unsignedIntValue == display_id) {
        matched = screen;
        break;
      }
    }
    if (!matched) {
      matched = [NSScreen mainScreen];
    }
    if (!matched) {
      return 0;
    }
    if (@available(macOS 10.15, *)) {
      CGFloat potentialEdr =
          matched.maximumPotentialExtendedDynamicRangeColorComponentValue;
      if (potentialEdr > 1.05) {
        if (is_hdr) {
          *is_hdr = 1;
        }
        // macOS SDR reference white is nominally 100 nits; scale EDR headroom
        // into a practical HDR10 MaxCLL estimate clamped to [400, 10000] nits.
        int nits = (int)std::llround(potentialEdr * 100.0);
        if (nits < 400) nits = 400;
        if (nits > 10000) nits = 10000;
        if (max_nits) {
          *max_nits = nits;
        }
        return 1;
      }
    }
  }
  return 0;
}

API_AVAILABLE(macos(12.3))
@interface SolunarSckOutputDelegate : NSObject <SCStreamOutput, SCStreamDelegate>
@property(nonatomic, assign) SolunarSckFrameCallback callback;
@property(nonatomic, assign) void *userData;
@property(nonatomic, assign) std::atomic<bool> *activeFlag;
@end

@implementation SolunarSckOutputDelegate

- (void)stream:(SCStream *)stream
    didOutputSampleBuffer:(CMSampleBufferRef)sampleBuffer
                   ofType:(SCStreamOutputType)type {
  (void)stream;
  if (type != SCStreamOutputTypeScreen || !self.callback || !self.activeFlag ||
      !self.activeFlag->load(std::memory_order_acquire)) {
    return;
  }
  if (!CMSampleBufferIsValid(sampleBuffer)) {
    return;
  }

  CFArrayRef attachments =
      CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, false);
  if (attachments && CFArrayGetCount(attachments) > 0) {
    CFDictionaryRef dict =
        (CFDictionaryRef)CFArrayGetValueAtIndex(attachments, 0);
    if (dict) {
      CFNumberRef statusNum = (CFNumberRef)CFDictionaryGetValue(
          dict, (__bridge const void *)SCStreamFrameInfoStatus);
      if (statusNum) {
        NSInteger status = 0;
        CFNumberGetValue(statusNum, kCFNumberNSIntegerType, &status);
        if (status != SCFrameStatusComplete) {
          return;
        }
      }
    }
  }

  CVImageBufferRef imageBuffer = CMSampleBufferGetImageBuffer(sampleBuffer);
  if (!imageBuffer) {
    return;
  }
  IOSurfaceRef surface = CVPixelBufferGetIOSurface(imageBuffer);
  if (!surface) {
    return;
  }
  self.callback((void *)surface, self.userData);
}

- (void)stream:(SCStream *)stream didStopWithError:(NSError *)error {
  (void)stream;
  (void)error;
  if (self.activeFlag) {
    self.activeFlag->store(false, std::memory_order_release);
  }
}

@end

namespace {

struct API_AVAILABLE(macos(12.3)) SolunarSckSession {
  SCStream *stream = nil;
  SCStreamConfiguration *config = nil;
  SolunarSckOutputDelegate *delegate = nil;
  dispatch_queue_t queue = nil;
  std::atomic<bool> active{true};
};

std::mutex g_sck_sessions_mu;
std::vector<void *> g_sck_sessions;

int clamp_queue_depth(int q) {
  if (q < 2) return 2;
  if (q > 8) return 8;
  return q;
}

}  // namespace

extern "C" void *solunar_sck_start(uint32_t display_id, int width, int height,
                                   int max_fps, int wide_gamut_p3, int hdr10,
                                   int sdr_10bit, int i444, int queue_depth,
                                   SolunarSckFrameCallback cb,
                                   void *user_data) {
  if (!cb || width <= 0 || height <= 0) {
    return nullptr;
  }
  if (@available(macOS 12.3, *)) {
    @autoreleasepool {
      dispatch_semaphore_t sem = dispatch_semaphore_create(0);
      __block SCDisplay *targetDisplay = nil;

      [SCShareableContent
          getShareableContentExcludingDesktopWindows:NO
                                 onScreenWindowsOnly:YES
                                   completionHandler:^(
                                       SCShareableContent *content,
                                       NSError *error) {
                                     if (!error && content) {
                                       for (SCDisplay *d in content.displays) {
                                         if (d.displayID ==
                                             (CGDirectDisplayID)display_id) {
                                           targetDisplay = d;
                                           break;
                                         }
                                       }
                                     }
                                     dispatch_semaphore_signal(sem);
                                   }];

      if (dispatch_semaphore_wait(
              sem, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC)) != 0 ||
          !targetDisplay) {
        return nullptr;
      }

      SCContentFilter *filter = [[SCContentFilter alloc]
           initWithDisplay:targetDisplay
          excludingWindows:@[]];

      SCStreamConfiguration *cfg = [[SCStreamConfiguration alloc] init];
      cfg.width = (size_t)width;
      cfg.height = (size_t)height;
      bool hdr_configured = false;
      if (hdr10) {
        if (@available(macOS 15.0, *)) {
          SEL setRangeSel = NSSelectorFromString(@"setCaptureDynamicRange:");
          if ([cfg respondsToSelector:setRangeSel]) {
            // SCCaptureDynamicRangeHDRCanonicalDisplay == 2
            [cfg setValue:@(2) forKey:@"captureDynamicRange"];
            cfg.pixelFormat = i444
                                  ? kCVPixelFormatType_ARGB2101010LEPacked
                                  : kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange;
            cfg.colorSpaceName = kCGColorSpaceITUR_2100_PQ;
            hdr_configured = true;
          }
        }
        if (!hdr_configured) {
          // macOS < 15.0 lacks ScreenCaptureKit HDR dynamic range capture;
          // return nullptr so the Rust capturer cleanly falls back to SDR/P3.
          return nullptr;
        }
      }
      if (!hdr_configured) {
        cfg.pixelFormat = sdr_10bit
                              ? (i444 ? kCVPixelFormatType_ARGB2101010LEPacked
                                      : kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange)
                              : kCVPixelFormatType_32BGRA;
        // Convert from the host display's native ICC profile (including third-party
        // monitors) into canonical Display P3 (when auto-negotiated on wide-gamut
        // pairs) or canonical sRGB directly inside WindowServer's GPU compositor
        // so the zero-copy IOSurface carries device-independent color.
        cfg.colorSpaceName =
            wide_gamut_p3 ? kCGColorSpaceDisplayP3 : kCGColorSpaceSRGB;
      }
      cfg.showsCursor = NO;
      cfg.queueDepth = (NSInteger)clamp_queue_depth(queue_depth);
      int clampedFps = (max_fps > 0 && max_fps <= 240) ? max_fps : 120;
      cfg.minimumFrameInterval = CMTimeMake(1, clampedFps);

      auto *session = new SolunarSckSession();
      session->queue = dispatch_queue_create(
          "com.solunar.sck.capture",
          dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL,
                                                  QOS_CLASS_USER_INTERACTIVE,
                                                  0));

      SolunarSckOutputDelegate *delegate =
          [[SolunarSckOutputDelegate alloc] init];
      delegate.callback = cb;
      delegate.userData = user_data;
      delegate.activeFlag = &session->active;
      session->delegate = delegate;

      SCStream *stream = [[SCStream alloc] initWithFilter:filter
                                            configuration:cfg
                                                 delegate:delegate];
      if (!stream) {
        delete session;
        return nullptr;
      }

      NSError *addErr = nil;
      BOOL added = [stream addStreamOutput:delegate
                                      type:SCStreamOutputTypeScreen
                        sampleHandlerQueue:session->queue
                                     error:&addErr];
      if (!added || addErr) {
        delete session;
        return nullptr;
      }

      dispatch_semaphore_t startSem = dispatch_semaphore_create(0);
      __block BOOL started = NO;
      [stream startCaptureWithCompletionHandler:^(NSError *error) {
        started = (error == nil);
        dispatch_semaphore_signal(startSem);
      }];

      if (dispatch_semaphore_wait(
              startSem, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC)) !=
              0 ||
          !started) {
        delete session;
        return nullptr;
      }

      session->stream = stream;
      session->config = cfg;
      {
        std::lock_guard<std::mutex> lock(g_sck_sessions_mu);
        g_sck_sessions.push_back((void *)session);
      }
      return (void *)session;
    }
  }
  return nullptr;
}

extern "C" void solunar_sck_set_queue_depth(int queue_depth) {
  if (@available(macOS 12.3, *)) {
    @autoreleasepool {
      NSInteger target = (NSInteger)clamp_queue_depth(queue_depth);
      std::lock_guard<std::mutex> lock(g_sck_sessions_mu);
      for (void *raw : g_sck_sessions) {
        auto *session = static_cast<SolunarSckSession *>(raw);
        if (!session || !session->active.load(std::memory_order_acquire) ||
            !session->stream || !session->config) {
          continue;
        }
        if (session->config.queueDepth != target) {
          session->config.queueDepth = target;
          [session->stream updateConfiguration:session->config
                              completionHandler:^(NSError *error) {
                                (void)error;
                              }];
        }
      }
    }
  }
}

extern "C" void solunar_sck_stop(void *handle) {
  if (!handle) {
    return;
  }
  if (@available(macOS 12.3, *)) {
    @autoreleasepool {
      auto *session = static_cast<SolunarSckSession *>(handle);
      {
        std::lock_guard<std::mutex> lock(g_sck_sessions_mu);
        g_sck_sessions.erase(std::remove(g_sck_sessions.begin(),
                                         g_sck_sessions.end(), handle),
                             g_sck_sessions.end());
      }
      session->active.store(false, std::memory_order_release);
      if (session->stream) {
        dispatch_semaphore_t stopSem = dispatch_semaphore_create(0);
        [session->stream stopCaptureWithCompletionHandler:^(NSError *error) {
          (void)error;
          dispatch_semaphore_signal(stopSem);
        }];
        dispatch_semaphore_wait(
            stopSem, dispatch_time(DISPATCH_TIME_NOW, 1 * NSEC_PER_SEC));
        session->stream = nil;
      }
      session->config = nil;
      session->delegate = nil;
      session->queue = nil;
      delete session;
    }
  }
}
