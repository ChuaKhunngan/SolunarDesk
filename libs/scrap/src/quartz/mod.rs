pub use self::capturer::Capturer;
pub use self::config::Config;
pub use self::display::Display;
pub use self::ffi::{CGError, PixelFormat};
pub use self::frame::Frame;

mod capturer;
mod config;
mod display;
pub mod ffi;
mod frame;

use std::sync::atomic::{AtomicBool, AtomicU32, Ordering};
use std::sync::{Arc, Mutex};

lazy_static::lazy_static! {
    pub static ref ENABLE_RETINA: Arc<Mutex<bool>> = Arc::new(Mutex::new(true));
}

/// Set by the host when all connected viewers advertise native Display P3
/// ColorSync rendering (`OPTION_WIDE_GAMUT_P3_FIELD == 2`).
pub static WIDE_GAMUT_P3_REQUESTED: AtomicBool = AtomicBool::new(false);

/// Set by the macOS capturer to indicate whether the currently captured
/// display's ColorSync profile is a wide-gamut RGB space (e.g., Display P3 / XDR).
pub static HOST_DISPLAY_WIDE_GAMUT: AtomicBool = AtomicBool::new(false);

/// Active Display P3 wide-gamut capture/encode state (kept in lockstep with
/// VideoToolbox VUI `AVCOL_PRI_SMPTE432`).
pub static WIDE_GAMUT_P3_ACTIVE: AtomicBool = AtomicBool::new(false);

/// Set by the host when a viewer enables HDR10 (`OPTION_HDR10_FIELD == 2`).
pub static HDR10_REQUESTED: AtomicBool = AtomicBool::new(false);

/// Set by the host when all connected viewers advertise HDR10/EDR display capability
/// (`OPTION_VIEWER_HDR_CAP_FIELD == 2`).
pub static VIEWER_HDR_CAPABLE: AtomicBool = AtomicBool::new(false);

/// Minimum peak luminance (in nits) advertised across connected HDR-capable viewers.
pub static VIEWER_HDR_MAX_NITS: AtomicU32 = AtomicU32::new(0);

/// Set dynamically by the macOS capturer when the captured display supports
/// Extended Dynamic Range (EDR / HDR) headroom (`maximumPotentialEDR > 1.0`).
pub static HOST_DISPLAY_HDR_ACTIVE: AtomicBool = AtomicBool::new(false);

/// Active 10-bit PQ BT.2020 HDR10 capture/encode state on macOS.
pub static HDR10_ACTIVE: AtomicBool = AtomicBool::new(false);

/// Latched true if this Mac's hardware/OS cannot run 10-bit P010 HEVC Main10
/// encode or macOS 15+ SCK HDR capture, preventing repeated switch loops.
pub static HDR10_ENCODE_UNSUPPORTED: AtomicBool = AtomicBool::new(false);

/// Active automatic 10-bit SDR (`P010` BT.709/sRGB or Display P3) capture/encode
/// state on macOS HEVC to eliminate 8-bit translucent gradient banding.
pub static SDR10_ACTIVE: AtomicBool = AtomicBool::new(false);

/// Latched true if 10-bit SDR `P010` capture or HEVC Main10 encode fails on this Mac,
/// automatically falling back to 8-bit `NV12`.
pub static SDR10_ENCODE_UNSUPPORTED: AtomicBool = AtomicBool::new(false);

/// Active 10-bit 4:4:4 capture state on macOS (e.g. hardware HEVC Main 4:4:4 10).
/// When true alongside HDR10 or 10-bit SDR, ScreenCaptureKit captures 10-bit 4:4:4
/// (`kCVPixelFormatType_ARGB2101010LEPacked`) instead of 4:2:0 (`P010`).
pub static I444_ACTIVE: AtomicBool = AtomicBool::new(false);

/// Latched true if ScreenCaptureKit rejects 10-bit 4:4:4 (`l10r`) capture on this Mac,
/// cleanly falling back to 10-bit 4:2:0 (`P010`) without poisoning HDR10/SDR10.
pub static I444_10BIT_CAPTURE_UNSUPPORTED: AtomicBool = AtomicBool::new(false);

/// Viewer's Adaptive Frame Pacing preference (`true` -> SCK `queueDepth = 4` for
/// smooth cadence; `false` -> `queueDepth = 2` for lowest interactive latency).
pub static ADAPTIVE_PACING_ACTIVE: AtomicBool = AtomicBool::new(false);

/// Host display static HDR10 MaxCLL in nits (`0` = unknown).
pub static HOST_HDR_MAX_CLL: AtomicU32 = AtomicU32::new(0);

/// Host display static HDR10 MaxFALL in nits (`0` = unknown).
pub static HOST_HDR_MAX_FALL: AtomicU32 = AtomicU32::new(0);

/// Returns true if the given macOS display's active ColorSync ICC profile is
/// wide-gamut RGB (Display P3, DCI-P3, AdobeRGB, Rec.2020, etc.).
pub fn display_is_wide_gamut(display_id: u32) -> bool {
    unsafe {
        let cs = ffi::CGDisplayCopyColorSpace(display_id);
        if cs.is_null() {
            return false;
        }
        let wide = ffi::CGColorSpaceIsWideGamutRGB(cs);
        ffi::CGColorSpaceRelease(cs);
        wide
    }
}

/// Updates both the capture-side `WIDE_GAMUT_P3_ACTIVE` flag and the
/// VideoToolbox encoder VUI primaries flag atomically.
pub fn set_wide_gamut_p3_active(enabled: bool) {
    WIDE_GAMUT_P3_ACTIVE.store(enabled, Ordering::Relaxed);
    #[cfg(feature = "hwcodec")]
    hwcodec::set_wide_gamut_p3(enabled);
}

/// Updates the active macOS 10-bit PQ HDR10 pipeline state and encoder VUI flag.
pub fn set_hdr10_active(enabled: bool) {
    HDR10_ACTIVE.store(enabled, Ordering::Relaxed);
    #[cfg(feature = "hwcodec")]
    hwcodec::set_hdr10_active(enabled);
}

/// Updates the active macOS 10-bit SDR (`P010` HEVC Main10) pipeline state.
pub fn set_sdr10_active(enabled: bool) {
    SDR10_ACTIVE.store(enabled, Ordering::Relaxed);
}

/// Updates the active macOS 10-bit 4:4:4 capture pixel-format state.
pub fn set_i444_active(enabled: bool) {
    I444_ACTIVE.store(enabled, Ordering::Relaxed);
}

/// Returns the target ScreenCaptureKit `queueDepth`.
/// With zero-copy IOSurface -> VideoToolbox async pipelining, SCK must keep
/// enough IOSurface buffers in its pool (6-8) for `last_surface` + capturer +
/// 3-5 in-flight VideoToolbox frames; `queueDepth = 2` starves SCK to ~60fps.
/// Note: `sck_capture` always drops stale frames immediately, so a larger pool
/// does NOT add capture latency.
#[inline]
pub fn sck_queue_depth() -> i32 {
    if ADAPTIVE_PACING_ACTIVE.load(Ordering::Relaxed) {
        8
    } else {
        6
    }
}

/// Updates Adaptive Frame Pacing state and live-updates any active ScreenCaptureKit
/// stream's `queueDepth` without restarting capture.
pub fn set_adaptive_pacing_active(enabled: bool) {
    ADAPTIVE_PACING_ACTIVE.store(enabled, Ordering::Relaxed);
    #[cfg(feature = "hwcodec")]
    unsafe {
        solunar_sck_set_queue_depth(if enabled { 8 } else { 6 });
    }
}

/// Returns the host display's static HDR10 metadata `(MaxCLL, MaxFALL)` in nits.
#[inline]
pub fn host_hdr_metadata() -> (u32, u32) {
    (
        HOST_HDR_MAX_CLL.load(Ordering::Relaxed),
        HOST_HDR_MAX_FALL.load(Ordering::Relaxed),
    )
}

#[cfg(feature = "hwcodec")]
extern "C" {
    fn solunar_sck_display_hdr_info(display_id: u32, is_hdr: *mut i32, max_nits: *mut i32) -> i32;
    fn solunar_sck_set_queue_depth(queue_depth: i32);
}

/// Probes a specific macOS display's EDR/HDR capability and estimated peak luminance.
/// Returns `(is_hdr_capable, max_cll_nits, max_fall_nits)`.
pub fn probe_display_hdr_info(display_id: u32) -> (bool, u32, u32) {
    #[cfg(feature = "hwcodec")]
    {
        let mut is_hdr: i32 = 0;
        let mut max_nits: i32 = 0;
        let ret = unsafe { solunar_sck_display_hdr_info(display_id, &mut is_hdr, &mut max_nits) };
        if ret != 0 && is_hdr != 0 {
            let max_cll = if max_nits > 0 { max_nits as u32 } else { 1000 };
            let max_fall = (max_cll * 4 / 10).max(200);
            return (true, max_cll, max_fall);
        }
        return (false, 0, 0);
    }
    #[cfg(not(feature = "hwcodec"))]
    {
        if display_id != 0 && display_is_wide_gamut(display_id) {
            (true, 1000, 400)
        } else {
            (false, 0, 0)
        }
    }
}

/// Probes the local primary macOS display's EDR/HDR capability and peak luminance.
/// Returns `(is_hdr_capable, max_cll_nits, max_fall_nits)`.
pub fn probe_primary_display_hdr() -> (bool, u32, u32) {
    let main_id = Display::primary().id();
    probe_display_hdr_info(main_id)
}
