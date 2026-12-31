// SPDX-License-Identifier: AGPL-3.0-only
// Originally based on RustDesk hwcodec; modified and extended by SolunarDesk Contributors (2026).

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
pub fn get_video_toolbox_codec_support() -> (bool, bool, bool, bool) {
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
pub fn get_video_toolbox_av1_decode_support() -> bool {
    extern "C" {
        fn checkVideoToolboxAv1DecodeSupport() -> i32;
    }
    unsafe { checkVideoToolboxAv1DecodeSupport() == 1 }
}

#[cfg(target_os = "macos")]
#[derive(Debug, Clone)]
pub struct MacGpuInfo {
    pub name: String,
    pub vram_mb: u64,
    pub is_uma: bool,
}

#[cfg(target_os = "macos")]
#[derive(Debug, Clone)]
pub struct MacHardwareProfile {
    pub gpus: Vec<MacGpuInfo>,
    pub enc_h264: bool,
    pub enc_h265: bool,
    pub enc_av1: bool,
    pub enc_sdr10: bool,
    pub enc_hdr10: bool,
    pub enc_i444: bool,
    pub enc_i444_8bit: bool,
    pub enc_i444_10bit: bool,
    pub dec_h264: bool,
    pub dec_h265: bool,
    pub dec_av1: bool,
    pub dec_sdr10: bool,
    pub dec_hdr10: bool,
    pub dec_i444: bool,
    pub dec_i444_8bit: bool,
    pub dec_i444_10bit: bool,
}

#[cfg(target_os = "macos")]
pub fn query_macos_hardware_profile() -> MacHardwareProfile {
    #[repr(C)]
    struct MacGpuInfoFFI {
        name: [std::os::raw::c_char; 128],
        vram_mb: u64,
        is_uma: i32,
    }

    #[repr(C)]
    struct MacHardwareProfileFFI {
        gpu_count: i32,
        gpus: [MacGpuInfoFFI; 4],
        enc_h264: i32,
        enc_h265: i32,
        enc_av1: i32,
        enc_sdr10: i32,
        enc_hdr10: i32,
        enc_i444: i32,
        enc_i444_8bit: i32,
        enc_i444_10bit: i32,
        dec_h264: i32,
        dec_h265: i32,
        dec_av1: i32,
        dec_sdr10: i32,
        dec_hdr10: i32,
        dec_i444: i32,
        dec_i444_8bit: i32,
        dec_i444_10bit: i32,
    }

    extern "C" {
        fn hwcodec_macos_query_hardware_profile(out: *mut MacHardwareProfileFFI);
    }

    let mut raw: MacHardwareProfileFFI = unsafe { std::mem::zeroed() };
    unsafe {
        hwcodec_macos_query_hardware_profile(&mut raw as *mut _);
    }

    let count = (raw.gpu_count.max(0) as usize).min(4);
    let mut gpus = Vec::with_capacity(count);
    for i in 0..count {
        let cstr = unsafe { std::ffi::CStr::from_ptr(raw.gpus[i].name.as_ptr()) };
        let name = cstr.to_string_lossy().trim().to_string();
        if !name.is_empty() {
            gpus.push(MacGpuInfo {
                name,
                vram_mb: raw.gpus[i].vram_mb,
                is_uma: raw.gpus[i].is_uma != 0,
            });
        }
    }

    MacHardwareProfile {
        gpus,
        enc_h264: raw.enc_h264 != 0,
        enc_h265: raw.enc_h265 != 0,
        enc_av1: raw.enc_av1 != 0,
        enc_sdr10: raw.enc_sdr10 != 0,
        enc_hdr10: raw.enc_hdr10 != 0,
        enc_i444: raw.enc_i444 != 0,
        enc_i444_8bit: raw.enc_i444_8bit != 0,
        enc_i444_10bit: raw.enc_i444_10bit != 0,
        dec_h264: raw.dec_h264 != 0,
        dec_h265: raw.dec_h265 != 0,
        dec_av1: raw.dec_av1 != 0,
        dec_sdr10: raw.dec_sdr10 != 0,
        dec_hdr10: raw.dec_hdr10 != 0,
        dec_i444: raw.dec_i444 != 0,
        dec_i444_8bit: raw.dec_i444_8bit != 0,
        dec_i444_10bit: raw.dec_i444_10bit != 0,
    }
}

#[cfg(windows)]
#[derive(Debug, Clone, Default)]
pub struct WinHardwareCaps {
    pub enc_nv_10bit: bool,
    pub enc_nv_i444_8bit: bool,
    pub enc_nv_i444_10bit: bool,
    pub dec_h264: bool,
    pub dec_h265: bool,
    pub dec_av1: bool,
    pub dec_sdr10: bool,
    pub dec_hdr10: bool,
    /// True when either D3D11VA or NVDEC RAM-assisted decoder supports 4:4:4 8-bit.
    pub dec_i444_8bit: bool,
    /// True when either D3D11VA or NVDEC RAM-assisted decoder supports 4:4:4 10-bit.
    pub dec_i444_10bit: bool,
    /// True only when D3D11VA itself reports native 4:4:4 8-bit profile.
    pub dec_d3d11_i444_8bit: bool,
    /// True only when D3D11VA itself reports native 4:4:4 10-bit profile.
    pub dec_d3d11_i444_10bit: bool,
    /// True when CUVID/NVDEC reports 4:4:4 8-bit (uses HwRamDecoder, Tier 1).
    pub dec_nv_ram_i444_8bit: bool,
    /// True when CUVID/NVDEC reports 4:4:4 10-bit (uses HwRamDecoder, Tier 1).
    pub dec_nv_ram_i444_10bit: bool,
}

#[cfg(windows)]
pub fn query_windows_hardware_caps() -> WinHardwareCaps {
    #[repr(C)]
    struct WinD3D11DecodeCapsFFI {
        dec_h264: i32,
        dec_h265: i32,
        dec_av1: i32,
        dec_sdr10: i32,
        dec_hdr10: i32,
        dec_i444_8bit: i32,
        dec_i444_10bit: i32,
    }

    extern "C" {
        fn hwcodec_windows_query_d3d11_decode_caps(out: *mut WinD3D11DecodeCapsFFI);
    }

    let mut d3d: WinD3D11DecodeCapsFFI = unsafe { std::mem::zeroed() };
    unsafe {
        hwcodec_windows_query_d3d11_decode_caps(&mut d3d as *mut _);
    }

    let mut out = WinHardwareCaps {
        enc_nv_10bit: false,
        enc_nv_i444_8bit: false,
        enc_nv_i444_10bit: false,
        dec_h264: d3d.dec_h264 != 0,
        dec_h265: d3d.dec_h265 != 0,
        dec_av1: d3d.dec_av1 != 0,
        dec_sdr10: d3d.dec_sdr10 != 0,
        dec_hdr10: d3d.dec_hdr10 != 0,
        dec_i444_8bit: d3d.dec_i444_8bit != 0,
        dec_i444_10bit: d3d.dec_i444_10bit != 0,
        dec_d3d11_i444_8bit: d3d.dec_i444_8bit != 0,
        dec_d3d11_i444_10bit: d3d.dec_i444_10bit != 0,
        dec_nv_ram_i444_8bit: false,
        dec_nv_ram_i444_10bit: false,
    };

    #[cfg(feature = "vram")]
    {
        let mut nv: crate::vram::nv::NvHwCaps = unsafe { std::mem::zeroed() };
        if unsafe { crate::vram::nv::nv_query_hw_caps(&mut nv as *mut _) } == 0 {
            out.enc_nv_10bit = nv.enc_10bit != 0;
            out.enc_nv_i444_8bit = nv.enc_i444_8bit != 0;
            out.enc_nv_i444_10bit = nv.enc_i444_10bit != 0;
            if nv.dec_10bit != 0 {
                out.dec_sdr10 = true;
                out.dec_hdr10 = true;
            }
            if nv.dec_i444_8bit != 0 {
                out.dec_nv_ram_i444_8bit = true;
                out.dec_i444_8bit = true;
            }
            if nv.dec_i444_10bit != 0 {
                out.dec_nv_ram_i444_10bit = true;
                out.dec_i444_10bit = true;
            }
        }
    }

    out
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

/// Returns `true` if `luid` corresponds to a physical hardware render/compute
/// GPU (excluding Indirect Display / virtual display proxy adapters such as
/// SolunarVDD / usbmmidd / ParsecVDA and software adapters). Multiple identical
/// physical GPUs each have distinct LUIDs and all return `true`.
pub fn is_physical_render_adapter(luid: i64) -> bool {
    #[cfg(windows)]
    {
        extern "C" {
            fn hwcodec_is_physical_render_adapter(luid: i64) -> i32;
        }
        unsafe { hwcodec_is_physical_render_adapter(luid) != 0 }
    }
    #[cfg(not(windows))]
    {
        let _ = luid;
        true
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