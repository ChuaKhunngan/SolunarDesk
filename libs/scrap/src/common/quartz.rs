use crate::{quartz, Frame, Pixfmt};
use std::sync::{Arc, Condvar, Mutex};
use std::{io, mem};

pub struct Capturer {
    inner: quartz::Capturer,
    frame_slot: Arc<(Mutex<Option<quartz::Frame>>, Condvar)>,
    output_texture: bool,
    current_texture_frame: Option<quartz::Frame>,
}

impl Capturer {
    pub fn new(display: Display) -> io::Result<Capturer> {
        let frame_slot = Arc::new((Mutex::new(None), Condvar::new()));

        let slot = frame_slot.clone();
        let cfg = quartz::Config {
            cursor: false,
            letterbox: true,
            throttle: 0.0, // Uncapped for 120Hz+ ProMotion capture
            queue_length: 4,
        };
        let inner = quartz::Capturer::new(
            display.0,
            display.width(),
            display.height(),
            quartz::PixelFormat::Argb8888,
            cfg,
            move |inner| {
                let (lock, cvar) = &*slot;
                if let Ok(mut f) = lock.lock() {
                    *f = Some(inner);
                    cvar.notify_one();
                }
            },
        )
        .map_err(|_| io::Error::from(io::ErrorKind::Other))?;

        Ok(Capturer {
            inner,
            frame_slot,
            output_texture: false,
            current_texture_frame: None,
        })
    }

    pub fn width(&self) -> usize {
        self.inner.width()
    }

    pub fn height(&self) -> usize {
        self.inner.height()
    }
}

impl crate::TraitCapturer for Capturer {
    fn frame<'a>(&'a mut self, timeout_ms: std::time::Duration) -> io::Result<Frame<'a>> {
        let (lock, cvar) = &*self.frame_slot;
        let mut guard = lock.lock().map_err(|_| io::Error::from(io::ErrorKind::Other))?;
        if guard.is_none() && !timeout_ms.is_zero() {
            let (g, _) = cvar
                .wait_timeout_while(guard, timeout_ms, |slot| slot.is_none())
                .map_err(|_| io::Error::from(io::ErrorKind::Other))?;
            guard = g;
        }
        let mut frame = None;
        mem::swap(&mut frame, &mut *guard);
        drop(guard);

        match frame {
            Some(mut frame) => {
                if self.output_texture {
                    // True zero-copy GPU path: keep IOSurface retained without
                    // locking CPU memory and hand raw IOSurfaceRef to VideoToolbox.
                    let surf = frame.raw_iosurface();
                    self.current_texture_frame = Some(frame);
                    return Ok(Frame::Texture((surf, 0)));
                }
                // Fallback CPU path (VP9/AV1/I444/HWRAM): lazily lock IOSurface.
                frame.surface_to_bgra(self.height());
                Ok(Frame::PixelBuffer(PixelBuffer {
                    source: PixelSource::Screen(frame),
                    width: self.width(),
                    height: self.height(),
                }))
            }
            None => Err(io::ErrorKind::WouldBlock.into()),
        }
    }

    #[cfg(target_os = "macos")]
    fn set_output_texture(&mut self, texture: bool) {
        self.output_texture = texture;
        if !texture {
            self.current_texture_frame = None;
        }
    }
}

enum PixelSource<'a> {
    Screen(quartz::Frame),
    Bytes {
        data: &'a [u8],
        pixfmt: Pixfmt,
        stride: usize,
    },
}

pub struct PixelBuffer<'a> {
    source: PixelSource<'a>,
    width: usize,
    height: usize,
}

impl<'a> PixelBuffer<'a> {
    /// Wraps tightly packed data (e.g. RGBA from a camera).
    pub fn new(data: &'a [u8], pixfmt: Pixfmt, width: usize, height: usize) -> Self {
        let stride = width * pixfmt.bytes_per_pixel();
        PixelBuffer {
            source: PixelSource::Bytes {
                data,
                pixfmt,
                stride,
            },
            width,
            height,
        }
    }
}

impl<'a> crate::TraitPixelBuffer for PixelBuffer<'a> {
    fn data(&self) -> &[u8] {
        match &self.source {
            PixelSource::Screen(frame) => &**frame,
            PixelSource::Bytes { data, .. } => data,
        }
    }

    fn width(&self) -> usize {
        self.width
    }

    fn height(&self) -> usize {
        self.height
    }

    fn stride(&self) -> Vec<usize> {
        match &self.source {
            PixelSource::Screen(frame) => {
                if frame.is_p010() {
                    vec![frame.stride(), frame.uv_stride(), frame.uv_offset()]
                } else {
                    vec![frame.stride()]
                }
            }
            PixelSource::Bytes { stride, .. } => vec![*stride],
        }
    }

    fn pixfmt(&self) -> Pixfmt {
        match &self.source {
            PixelSource::Screen(frame) => {
                if frame.is_p010() {
                    Pixfmt::P010
                } else {
                    Pixfmt::BGRA
                }
            }
            PixelSource::Bytes { pixfmt, .. } => *pixfmt,
        }
    }
}

pub struct Display(quartz::Display);

impl Display {
    pub fn primary() -> io::Result<Display> {
        Ok(Display(quartz::Display::primary()))
    }

    pub fn all() -> io::Result<Vec<Display>> {
        Ok(quartz::Display::online()
            .map_err(|_| io::Error::from(io::ErrorKind::Other))?
            .into_iter()
            .map(Display)
            .collect())
    }

    pub fn width(&self) -> usize {
        self.0.width()
    }

    pub fn height(&self) -> usize {
        self.0.height()
    }

    pub fn scale(&self) -> f64 {
        self.0.scale()
    }

    pub fn name(&self) -> String {
        self.0.id().to_string()
    }

    pub fn is_online(&self) -> bool {
        self.0.is_online()
    }

    pub fn origin(&self) -> (i32, i32) {
        let o = self.0.bounds().origin;
        (o.x as _, o.y as _)
    }

    pub fn is_primary(&self) -> bool {
        self.0.is_primary()
    }
}
