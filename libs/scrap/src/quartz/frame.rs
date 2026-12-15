use std::{ops, ptr, slice};

use super::ffi::*;

pub struct Frame {
    surface: IOSurfaceRef,
    inner: &'static [u8],
    /// Zero-copy slice directly backed by the locked read-only IOSurface plane 0.
    plane0: &'static [u8],
    bgra_stride: usize,
}

impl Frame {
    pub unsafe fn new(surface: IOSurfaceRef) -> Frame {
        CFRetain(surface);
        IOSurfaceIncrementUseCount(surface);

        IOSurfaceLock(surface, SURFACE_LOCK_READ_ONLY, ptr::null_mut());

        let base = IOSurfaceGetBaseAddress(surface) as *const u8;
        let alloc_size = IOSurfaceGetAllocSize(surface);
        let inner = slice::from_raw_parts(base, alloc_size);

        Frame {
            surface,
            inner,
            plane0: inner,
            bgra_stride: IOSurfaceGetBytesPerRowOfPlane(surface, 0),
        }
    }

    #[inline]
    pub fn inner(&self) -> &[u8] {
        self.inner
    }

    pub fn stride(&self) -> usize {
        self.bgra_stride
    }

    /// Zero-copy binding to plane 0 of the locked IOSurface (no heap alloc, no memcpy).
    pub fn surface_to_bgra<'a>(&'a mut self, h: usize) {
        unsafe {
            let plane0 = IOSurfaceGetBaseAddressOfPlane(self.surface, 0) as *const u8;
            let stride = IOSurfaceGetBytesPerRowOfPlane(self.surface, 0);
            let alloc_size = IOSurfaceGetAllocSize(self.surface);
            let len = (stride * h).min(alloc_size);
            self.bgra_stride = stride;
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
            IOSurfaceUnlock(self.surface, SURFACE_LOCK_READ_ONLY, ptr::null_mut());

            IOSurfaceDecrementUseCount(self.surface);
            CFRelease(self.surface);
        }
    }
}
