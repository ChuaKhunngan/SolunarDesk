use std::ptr;

use block::{Block, ConcreteBlock};
use hbb_common::libc::c_void;
use std::sync::{Arc, Mutex};

use super::config::Config;
use super::display::Display;
use super::ffi::*;
use super::frame::Frame;

#[cfg(feature = "hwcodec")]
extern "C" {
    fn solunar_sck_start(
        display_id: u32,
        width: i32,
        height: i32,
        max_fps: i32,
        wide_gamut_p3: i32,
        hdr10: i32,
        sdr_10bit: i32,
        i444: i32,
        queue_depth: i32,
        cb: extern "C" fn(*mut c_void, *mut c_void),
        user_data: *mut c_void,
    ) -> *mut c_void;
    fn solunar_sck_stop(handle: *mut c_void);
}

#[cfg(feature = "hwcodec")]
struct SckContext {
    handle: *mut c_void,
    cb_box: *mut Box<dyn Fn(Frame) + 'static>,
}

#[cfg(feature = "hwcodec")]
extern "C" fn sck_trampoline(iosurface: *mut c_void, user_data: *mut c_void) {
    if iosurface.is_null() || user_data.is_null() {
        return;
    }
    unsafe {
        let cb = &*(user_data as *const Box<dyn Fn(Frame) + 'static>);
        cb(Frame::new(iosurface as IOSurfaceRef));
    }
}

pub struct Capturer {
    stream: CGDisplayStreamRef,
    queue: DispatchQueue,
    #[cfg(feature = "hwcodec")]
    sck: Option<SckContext>,

    width: usize,
    height: usize,
    format: PixelFormat,
    display: Display,
    stopped: Arc<Mutex<bool>>,
}

impl Capturer {
    pub fn new<F: Fn(Frame) + 'static>(
        display: Display,
        width: usize,
        height: usize,
        format: PixelFormat,
        config: Config,
        handler: F,
    ) -> Result<Capturer, CGError> {
        let stopped = Arc::new(Mutex::new(false));
        let is_wide_gamut = super::display_is_wide_gamut(display.id());
        super::HOST_DISPLAY_WIDE_GAMUT
            .store(is_wide_gamut, std::sync::atomic::Ordering::Relaxed);
        let (is_hdr_display, max_cll, max_fall) = super::probe_display_hdr_info(display.id());
        super::HOST_DISPLAY_HDR_ACTIVE
            .store(is_hdr_display, std::sync::atomic::Ordering::Relaxed);
        super::HOST_HDR_MAX_CLL.store(max_cll, std::sync::atomic::Ordering::Relaxed);
        super::HOST_HDR_MAX_FALL.store(max_fall, std::sync::atomic::Ordering::Relaxed);
        let use_hdr10 = super::HDR10_ACTIVE
            .load(std::sync::atomic::Ordering::Relaxed)
            && is_hdr_display
            && !super::HDR10_ENCODE_UNSUPPORTED
                .load(std::sync::atomic::Ordering::Relaxed);
        let use_sdr10 = !use_hdr10
            && super::SDR10_ACTIVE
                .load(std::sync::atomic::Ordering::Relaxed)
            && !super::SDR10_ENCODE_UNSUPPORTED
                .load(std::sync::atomic::Ordering::Relaxed);
        let use_p3 = !use_hdr10
            && super::WIDE_GAMUT_P3_ACTIVE
                .load(std::sync::atomic::Ordering::Relaxed)
            && is_wide_gamut;
        let use_i444 = (use_hdr10 || use_sdr10)
            && super::I444_ACTIVE.load(std::sync::atomic::Ordering::Relaxed)
            && !super::I444_10BIT_CAPTURE_UNSUPPORTED
                .load(std::sync::atomic::Ordering::Relaxed);
        let queue_depth = super::sck_queue_depth();

        // Prefer modern ScreenCaptureKit (120Hz ProMotion zero-copy IOSurface)
        // on macOS 12.3+; gracefully fall back to CGDisplayStream if unavailable.
        #[cfg(feature = "hwcodec")]
        {
            let boxed: Box<Box<dyn Fn(Frame) + 'static>> = Box::new(Box::new(handler));
            let cb_ptr = Box::into_raw(boxed);
            let mut sck_handle = unsafe {
                solunar_sck_start(
                    display.id(),
                    width as i32,
                    height as i32,
                    120,
                    if use_p3 { 1 } else { 0 },
                    if use_hdr10 { 1 } else { 0 },
                    if use_sdr10 { 1 } else { 0 },
                    if use_i444 { 1 } else { 0 },
                    queue_depth,
                    sck_trampoline,
                    cb_ptr as *mut c_void,
                )
            };
            // If 10-bit 4:4:4 (l10r) SCK capture failed, retry 10-bit 4:2:0 (P010)
            // first without latching HDR10/SDR10 unsupported.
            if sck_handle.is_null() && use_i444 {
                super::I444_10BIT_CAPTURE_UNSUPPORTED
                    .store(true, std::sync::atomic::Ordering::Relaxed);
                super::set_i444_active(false);
                sck_handle = unsafe {
                    solunar_sck_start(
                        display.id(),
                        width as i32,
                        height as i32,
                        120,
                        if use_p3 { 1 } else { 0 },
                        if use_hdr10 { 1 } else { 0 },
                        if use_sdr10 { 1 } else { 0 },
                        0,
                        queue_depth,
                        sck_trampoline,
                        cb_ptr as *mut c_void,
                    )
                };
            }
            // If macOS 15+ SCK HDR capture is unavailable or failed, latch unsupported
            // and immediately retry in canonical P3 / sRGB mode.
            if sck_handle.is_null() && use_hdr10 {
                super::HDR10_ENCODE_UNSUPPORTED
                    .store(true, std::sync::atomic::Ordering::Relaxed);
                super::set_hdr10_active(false);
                let fallback_p3 = super::WIDE_GAMUT_P3_ACTIVE
                    .load(std::sync::atomic::Ordering::Relaxed)
                    && is_wide_gamut;
                sck_handle = unsafe {
                    solunar_sck_start(
                        display.id(),
                        width as i32,
                        height as i32,
                        120,
                        if fallback_p3 { 1 } else { 0 },
                        0,
                        0,
                        0,
                        queue_depth,
                        sck_trampoline,
                        cb_ptr as *mut c_void,
                    )
                };
            } else if sck_handle.is_null() && use_sdr10 {
                // If 10-bit SDR P010 capture failed, latch unsupported and fall back to 8-bit BGRA.
                super::SDR10_ENCODE_UNSUPPORTED
                    .store(true, std::sync::atomic::Ordering::Relaxed);
                super::set_sdr10_active(false);
                sck_handle = unsafe {
                    solunar_sck_start(
                        display.id(),
                        width as i32,
                        height as i32,
                        120,
                        if use_p3 { 1 } else { 0 },
                        0,
                        0,
                        0,
                        queue_depth,
                        sck_trampoline,
                        cb_ptr as *mut c_void,
                    )
                };
            }
            if !sck_handle.is_null() {
                return Ok(Capturer {
                    stream: ptr::null_mut(),
                    queue: ptr::null_mut(),
                    sck: Some(SckContext {
                        handle: sck_handle,
                        cb_box: cb_ptr,
                    }),
                    width,
                    height,
                    format,
                    display,
                    stopped,
                });
            }
            // Recover closure for CGDisplayStream fallback without leaking.
            let handler = *unsafe { Box::from_raw(cb_ptr) };
            let cloned_stopped = stopped.clone();
            let handler: FrameAvailableHandler = ConcreteBlock::new(move |status, _, surface, _| {
                use self::CGDisplayStreamFrameStatus::*;
                if status == Stopped {
                    let mut lock = cloned_stopped.lock().unwrap();
                    *lock = true;
                    return;
                }
                if status == FrameComplete {
                    handler(unsafe { Frame::new(surface) });
                }
            })
            .copy();

            let queue = unsafe {
                dispatch_queue_create(
                    b"quadrupleslap.scrap\0".as_ptr() as *const i8,
                    ptr::null_mut(),
                )
            };

            let stream = unsafe {
                let config = config.build();
                let stream = CGDisplayStreamCreateWithDispatchQueue(
                    display.id(),
                    width,
                    height,
                    format,
                    config,
                    queue,
                    &*handler as *const Block<_, _> as *const c_void,
                );
                CFRelease(config);
                stream
            };

            return match unsafe { CGDisplayStreamStart(stream) } {
                CGError::Success => Ok(Capturer {
                    stream,
                    queue,
                    sck: None,
                    width,
                    height,
                    format,
                    display,
                    stopped,
                }),
                x => Err(x),
            };
        }

        #[cfg(not(feature = "hwcodec"))]
        {
            let cloned_stopped = stopped.clone();
            let handler: FrameAvailableHandler = ConcreteBlock::new(move |status, _, surface, _| {
                use self::CGDisplayStreamFrameStatus::*;
                if status == Stopped {
                    let mut lock = cloned_stopped.lock().unwrap();
                    *lock = true;
                    return;
                }
                if status == FrameComplete {
                    handler(unsafe { Frame::new(surface) });
                }
            })
            .copy();

            let queue = unsafe {
                dispatch_queue_create(
                    b"quadrupleslap.scrap\0".as_ptr() as *const i8,
                    ptr::null_mut(),
                )
            };

            let stream = unsafe {
                let config = config.build();
                let stream = CGDisplayStreamCreateWithDispatchQueue(
                    display.id(),
                    width,
                    height,
                    format,
                    config,
                    queue,
                    &*handler as *const Block<_, _> as *const c_void,
                );
                CFRelease(config);
                stream
            };

            match unsafe { CGDisplayStreamStart(stream) } {
                CGError::Success => Ok(Capturer {
                    stream,
                    queue,
                    width,
                    height,
                    format,
                    display,
                    stopped,
                }),
                x => Err(x),
            }
        }
    }

    pub fn width(&self) -> usize {
        self.width
    }
    pub fn height(&self) -> usize {
        self.height
    }
    pub fn format(&self) -> PixelFormat {
        self.format
    }
    pub fn display(&self) -> Display {
        self.display
    }
}

impl Drop for Capturer {
    fn drop(&mut self) {
        #[cfg(feature = "hwcodec")]
        if let Some(sck) = self.sck.take() {
            unsafe {
                solunar_sck_stop(sck.handle);
                drop(Box::from_raw(sck.cb_box));
            }
            return;
        }
        unsafe {
            if !self.stream.is_null() {
                let _ = CGDisplayStreamStop(self.stream);
                loop {
                    if *self.stopped.lock().unwrap() {
                        break;
                    }
                    std::thread::sleep(std::time::Duration::from_millis(30));
                }
                CFRelease(self.stream);
            }
            if !self.queue.is_null() {
                dispatch_release(self.queue);
            }
        }
    }
}
