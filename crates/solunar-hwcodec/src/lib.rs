// SPDX-License-Identifier: AGPL-3.0-only
// Originally based on RustDesk hwcodec; modified and extended by SolunarDesk Contributors (2026).

/// Compile-time module version embedded inside `solunar-hwcodec` (`hwcodec`).
pub const MODULE_VERSION: &str = env!("CARGO_PKG_VERSION");

pub mod common;
#[path = "vram/control.rs"]
pub mod control;
pub mod ffmpeg;
pub mod ffmpeg_ram;
pub mod mux;
#[cfg(all(windows, feature = "vram"))]
pub mod vram;
#[cfg(target_os = "android")]
pub mod android;

extern "C" {
    fn solunar_hwcodec_set_wide_gamut_p3(enabled: i32);
    fn solunar_hwcodec_set_hdr10_active(enabled: i32);
}

/// Configures whether macOS VideoToolbox SDR encoders tag Display P3 (`SMPTE432`)
/// primaries instead of canonical sRGB (`BT.709`) after automatic capability negotiation.
pub fn set_wide_gamut_p3(enabled: bool) {
    unsafe {
        solunar_hwcodec_set_wide_gamut_p3(if enabled { 1 } else { 0 });
    }
}

/// Configures whether macOS VideoToolbox 10-bit `P010LE` encodes tag HDR10
/// (`BT.2020` + `SMPTE2084` PQ) vs 10-bit SDR (`BT.709` + `sRGB`/`Display P3`).
pub fn set_hdr10_active(enabled: bool) {
    unsafe {
        solunar_hwcodec_set_hdr10_active(if enabled { 1 } else { 0 });
    }
}

#[no_mangle]
pub extern "C" fn hwcodec_log(level: i32, message: *const std::os::raw::c_char) {
    unsafe {
        let c_str = std::ffi::CStr::from_ptr(message);
        if let Ok(str_slice) = c_str.to_str() {
            let string = String::from(str_slice);
            match level {
                0 => log::error!("{}", string),
                1 => log::warn!("{}", string),
                2 => log::info!("{}", string),
                3 => log::debug!("{}", string),
                4 => log::trace!("{}", string),
                _ => {}
            }
        }
    }
}
