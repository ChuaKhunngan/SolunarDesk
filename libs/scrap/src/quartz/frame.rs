use std::{ops, ptr, slice};

use super::ffi::*;

/// FourCC for `kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange` (`'x420'`).
const PIXFMT_X420: u32 = 0x7834_3230;
/// FourCC for `kCVPixelFormatType_420YpCbCr10BiPlanarFullRange` (`'xf20'`).
const PIXFMT_XF20: u32 = 0x7866_3230;

pub struct Frame {
    surface: IOSurfaceRef,
    locked: bool,
    inner: &'static [u8],
    /// Zero-copy slice directly backed by the locked read-only IOSurface plane 0
    /// (or spanning plane 0 + plane 1 when capturing 10-bit bi-planar P010).
    plane0: &'static [u8],
    bgra_stride: usize,
    uv_stride: usize,
    uv_offset: usize,
    is_p010: bool,
}

impl Frame {
    pub unsafe fn new(surface: IOSurfaceRef) -> Frame {
        CFRetain(surface);
        IOSurfaceIncrementUseCount(surface);

        let fourcc = IOSurfaceGetPixelFormat(surface);
        let plane_count = IOSurfaceGetPlaneCount(surface);
        let is_p010 = (fourcc == PIXFMT_X420 || fourcc == PIXFMT_XF20) && plane_count >= 2;

        // Do NOT call IOSurfaceLock here: when encoding via macOS VideoToolbox
        // zero-copy IOSurface -> CVPixelBuffer -> VTCompressionSession, keeping
        // the IOSurface unlocked avoids GPU->CPU cache coherency stalls.
        // CPU pixel-buffer paths lazily lock inside `surface_to_bgra()`.
        Frame {
            surface,
            locked: false,
            inner: &[],
            plane0: &[],
            bgra_stride: IOSurfaceGetBytesPerRowOfPlane(surface, 0),
            uv_stride: if is_p010 {
                IOSurfaceGetBytesPerRowOfPlane(surface, 1)
            } else {
                0
            },
            uv_offset: 0,
            is_p010,
        }
    }

    #[inline]
    pub fn raw_iosurface(&self) -> IOSurfaceRef {
        self.surface
    }

    #[inline]
    pub fn inner(&self) -> &[u8] {
        self.inner
    }

    pub fn stride(&self) -> usize {
        self.bgra_stride
    }

    #[inline]
    pub fn is_p010(&self) -> bool {
        self.is_p010
    }

    #[inline]
    pub fn uv_stride(&self) -> usize {
        self.uv_stride
    }

    #[inline]
    pub fn uv_offset(&self) -> usize {
        self.uv_offset
    }

    /// Lazily locks the IOSurface for CPU read-only access and binds `plane0`
    /// without heap allocation or memcpy (used only on CPU/HWRAM fallback paths).
    pub fn surface_to_bgra<'a>(&'a mut self, h: usize) {
        unsafe {
            if !self.locked {
                IOSurfaceLock(self.surface, SURFACE_LOCK_READ_ONLY, ptr::null_mut());
                self.locked = true;
                let base = IOSurfaceGetBaseAddress(self.surface) as *const u8;
                let alloc_size = IOSurfaceGetAllocSize(self.surface);
                if !base.is_null() && alloc_size > 0 {
                    self.inner = slice::from_raw_parts(base, alloc_size);
                }
            }
            let plane0 = IOSurfaceGetBaseAddressOfPlane(self.surface, 0) as *const u8;
            let stride = IOSurfaceGetBytesPerRowOfPlane(self.surface, 0);
            let alloc_size = IOSurfaceGetAllocSize(self.surface);
            self.bgra_stride = stride;
            if self.is_p010 {
                let plane1 = IOSurfaceGetBaseAddressOfPlane(self.surface, 1) as *const u8;
                let uv_stride = IOSurfaceGetBytesPerRowOfPlane(self.surface, 1);
                self.uv_stride = uv_stride;
                if !plane0.is_null() && !plane1.is_null() && (plane1 as usize) >= (plane0 as usize) {
                    let uv_off = (plane1 as usize) - (plane0 as usize);
                    let uv_rows = (h + 1) / 2;
                    let total_len = (uv_off + uv_stride * uv_rows).min(alloc_size);
                    self.uv_offset = uv_off;
                    self.plane0 = slice::from_raw_parts(plane0, total_len);
                    return;
                }
            }
            let len = (stride * h).min(alloc_size);
            self.plane0 = if !plane0.is_null() && len > 0 {
                slice::from_raw_parts(plane0, len)
            } else {
                self.inner
            };
        }
    }
}

impl ops::Deref for Frame {
    type Target = [u8];
    fn deref<'a>(&'a self) -> &'a [u8] {
        self.plane0
    }
}

impl Drop for Frame {
    fn drop(&mut self) {
        unsafe {
            if self.locked {
                IOSurfaceUnlock(self.surface, SURFACE_LOCK_READ_ONLY, ptr::null_mut());
            }
            IOSurfaceDecrementUseCount(self.surface);
            CFRelease(self.surface);
        }
    }
}
