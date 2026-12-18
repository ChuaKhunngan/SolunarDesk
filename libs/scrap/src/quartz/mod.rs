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

use std::sync::atomic::{AtomicBool, Ordering};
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
