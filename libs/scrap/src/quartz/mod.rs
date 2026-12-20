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

/// Updates the active macOS 10-bit PQ HDR10 pipeline state.
pub fn set_hdr10_active(enabled: bool) {
    HDR10_ACTIVE.store(enabled, Ordering::Relaxed);
}

/// Returns the host display's static HDR10 metadata `(MaxCLL, MaxFALL)` in nits.
#[inline]
pub fn host_hdr_metadata() -> (u32, u32) {
    (
        HOST_HDR_MAX_CLL.load(Ordering::Relaxed),
        HOST_HDR_MAX_FALL.load(Ordering::Relaxed),
    )
}

/// Probes the local primary macOS display's EDR/HDR capability and peak luminance.
/// Returns `(is_hdr_capable, max_cll_nits, max_fall_nits)`.
pub fn probe_primary_display_hdr() -> (bool, u32, u32) {
    let max_cll = HOST_HDR_MAX_CLL.load(Ordering::Relaxed);
    let max_fall = HOST_HDR_MAX_FALL.load(Ordering::Relaxed);
    if HOST_DISPLAY_HDR_ACTIVE.load(Ordering::Relaxed) || max_cll > 0 {
        return (
            true,
            if max_cll > 0 { max_cll } else { 1000 },
            if max_fall > 0 { max_fall } else { 400 },
        );
    }
    let main_id = Display::primary().map(|d| d.id()).unwrap_or(0);
    if main_id != 0 && display_is_wide_gamut(main_id) {
        (true, 1000, 400)
    } else {
        (false, 0, 0)
    }
}
