#![allow(non_upper_case_globals)]
#![allow(non_camel_case_types)]
#![allow(non_snake_case)]

use serde_derive::{Deserialize, Serialize};
include!(concat!(env!("OUT_DIR"), "/common_ffi.rs"));

pub(crate) const DATA_H264_720P: &[u8] = include_bytes!("res/720p.h264");
pub(crate) const DATA_H265_720P: &[u8] = include_bytes!("res/720p.h265");

#[derive(Debug, Clone, PartialEq, Eq, Deserialize, Serialize)]
pub enum Driver {
    NV,
    AMF,
    MFX,
    FFMPEG,
}

#[cfg(any(windows, target_os = "linux"))]
pub(crate) fn supported_gpu(_encode: bool) -> (bool, bool, bool) {
    #[cfg(target_os = "linux")]
    use std::ffi::c_int;
    #[cfg(target_os = "linux")]
    extern "C" {
        pub(crate) fn linux_support_nv() -> c_int;
        pub(crate) fn linux_support_amd() -> c_int;
        pub(crate) fn linux_support_intel() -> c_int;
    }

    #[allow(unused_unsafe)]
    unsafe {
        #[cfg(windows)]
        {
            #[cfg(feature = "vram")]
            return (
                _encode && crate::vram::nv::nv_encode_driver_support() == 0
                    || !_encode && crate::vram::nv::nv_decode_driver_support() == 0,
                crate::vram::amf::amf_driver_support() == 0,
                crate::vram::mfx::mfx_driver_support() == 0,
            );
            #[cfg(not(feature = "vram"))]
            return (true, true, true);
        }

        #[cfg(target_os = "linux")]
        return (
            linux_support_nv() == 0,
            linux_support_amd() == 0,
            linux_support_intel() == 0,
        );
        #[allow(unreachable_code)]
        (false, false, false)
    }
}

#[cfg(target_os = "macos")]
pub(crate) fn get_video_toolbox_codec_support() -> (bool, bool, bool, bool) {
    use std::ffi::c_void;

    extern "C" {
        fn checkVideoToolboxSupport(
            h264_encode: *mut i32,
            h265_encode: *mut i32,
            h264_decode: *mut i32,
            h265_decode: *mut i32,
        ) -> c_void;
    }

    let mut h264_encode = 0;
    let mut h265_encode = 0;
    let mut h264_decode = 0;
    let mut h265_decode = 0;
    unsafe {
        checkVideoToolboxSupport(
            &mut h264_encode as *mut _,
            &mut h265_encode as *mut _,
            &mut h264_decode as *mut _,
            &mut h265_decode as *mut _,
        );
    }
    (
        h264_encode == 1,
        h265_encode == 1,
        h264_decode == 1,
        h265_decode == 1,
    )
}

#[cfg(target_os = "macos")]
pub(crate) fn get_video_toolbox_av1_decode_support() -> bool {
    extern "C" {
        fn checkVideoToolboxAv1DecodeSupport() -> i32;
    }
    unsafe { checkVideoToolboxAv1DecodeSupport() == 1 }
}

pub fn get_gpu_signature() -> u64 {
    #[cfg(any(windows, target_os = "macos"))]
    {
        extern "C" {
            pub fn GetHwcodecGpuSignature() -> u64;
        }
        unsafe { GetHwcodecGpuSignature() }
    }
    #[cfg(not(any(windows, target_os = "macos")))]
    {
        0
    }
}

/// Returns `Some(true)` if the DXGI adapter with `luid` uses Unified Memory
/// Architecture (integrated GPU), `Some(false)` if discrete, or `None` if
/// unavailable on this platform or driver.
pub fn query_adapter_is_uma(luid: i64) -> Option<bool> {
    #[cfg(windows)]
    {
        extern "C" {
            fn hwcodec_query_adapter_is_uma(luid: i64) -> i32;
        }
        match unsafe { hwcodec_query_adapter_is_uma(luid) } {
            1 => Some(true),
            0 => Some(false),
            _ => None,
        }
    }
    #[cfg(not(windows))]
    {
        let _ = luid;
        None
    }
}

/// Enumerates hardware DXGI adapters on Windows via read-only `EnumAdapters1`
/// (zero D3D11 device creation, skips WARP/software adapters), returning
/// `(luid, vendor)` pairs where `vendor` is `Driver::NV`, `Driver::AMF`, or `Driver::MFX`.
#[cfg(windows)]
pub(crate) fn enum_dxgi_adapters() -> Vec<(i64, Driver)> {
    extern "C" {
        fn hwcodec_enum_dxgi_adapters(luids: *mut i64, vendors: *mut i32, max_count: i32) -> i32;
    }
    const MAX_ADAPTERS: usize = 16;
    let mut luids = [0i64; MAX_ADAPTERS];
    let mut vendors = [0i32; MAX_ADAPTERS];
    let count = unsafe {
        hwcodec_enum_dxgi_adapters(luids.as_mut_ptr(), vendors.as_mut_ptr(), MAX_ADAPTERS as i32)
    };
    if count <= 0 {
        return Vec::new();
    }
    let n = (count as usize).min(MAX_ADAPTERS);
    let mut out = Vec::with_capacity(n);
    for i in 0..n {
        let vendor = match vendors[i] {
            0 => Driver::NV,
            1 => Driver::AMF,
            2 => Driver::MFX,
            _ => continue,
        };
        out.push((luids[i], vendor));
    }
    out
}

// called by child process
#[cfg(any(target_os = "linux", target_os = "macos"))]
pub fn setup_parent_death_signal() {
    use std::sync::Once;

    static INIT: Once = Once::new();

    INIT.call_once(|| {
        use std::ffi::c_int;
        extern "C" {
            fn setup_parent_death_signal() -> c_int;
        }
        unsafe {
            let result = setup_parent_death_signal();
            if result == 0 {
                log::debug!("Successfully set up parent death signal");
            } else {
                log::warn!("Failed to set up parent death signal: {}", result);
            }
        }
    });
}

// called by parent process
#[cfg(windows)]
pub fn child_exit_when_parent_exit(child_process_id: u32) -> bool {
    unsafe {
        extern "C" {
             fn add_process_to_new_job(child_process_id: u32) -> i32;
        }
        let result = add_process_to_new_job(child_process_id);
        result == 0
    }
}