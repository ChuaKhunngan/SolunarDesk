//! Native macOS `CGVirtualDisplay` manager (macOS 12+ / Apple Silicon & Intel).
//!
//! Dynamically resolves `CGVirtualDisplay`, `CGVirtualDisplayDescriptor`,
//! `CGVirtualDisplaySettings`, and `CGVirtualDisplayMode` through the Objective-C
//! runtime so headless Mac Mini / Mac Studio hosts can create HiDPI virtual
//! displays matching the remote viewer's resolution without linking private headers.

use hbb_common::{anyhow::bail, log, ResultType};
use objc::{
    msg_send,
    rc::autoreleasepool,
    runtime::{Class, Object, BOOL, YES},
    sel, sel_impl, Encode, Encoding,
};
use std::sync::{
    atomic::{AtomicU32, Ordering},
    Mutex,
};

#[repr(C)]
#[derive(Clone, Copy)]
struct VDispSize {
    width: f64,
    height: f64,
}

unsafe impl Encode for VDispSize {
    fn encode() -> Encoding {
        unsafe { Encoding::from_str("{CGSize=dd}") }
    }
}

#[repr(C)]
#[derive(Clone, Copy)]
struct VDispPoint {
    x: f64,
    y: f64,
}

unsafe impl Encode for VDispPoint {
    fn encode() -> Encoding {
        unsafe { Encoding::from_str("{CGPoint=dd}") }
    }
}

struct SendableObj(*mut Object);
unsafe impl Send for SendableObj {}

struct VirtualDisplayEntry {
    id: u32,
    obj: SendableObj,
    base_name: String,
    width: u32,
    height: u32,
    refresh_rate: f64,
    hidpi: bool,
    serial: u32,
}

static ACTIVE_VIRTUAL_DISPLAYS: Mutex<Vec<VirtualDisplayEntry>> = Mutex::new(Vec::new());
static NEXT_SERIAL_NUM: AtomicU32 = AtomicU32::new(1);

/// Returns true if the macOS CoreGraphics runtime exposes `CGVirtualDisplay`.
pub fn is_virtual_display_supported() -> bool {
    Class::get("CGVirtualDisplay").is_some()
        && Class::get("CGVirtualDisplayDescriptor").is_some()
        && Class::get("CGVirtualDisplaySettings").is_some()
        && Class::get("CGVirtualDisplayMode").is_some()
}

/// Creates a native macOS HiDPI virtual display (`width × height` target
/// at `refresh_rate` Hz) and returns its `CGDirectDisplayID`.
pub fn create_virtual_display(
    name: &str,
    width: u32,
    height: u32,
    refresh_rate: f64,
    hidpi: bool,
) -> ResultType<u32> {
    let serial = NEXT_SERIAL_NUM.fetch_add(1, Ordering::Relaxed);
    create_virtual_display_with_serial(name, width, height, refresh_rate, hidpi, serial)
}

fn create_virtual_display_with_serial(
    name: &str,
    width: u32,
    height: u32,
    refresh_rate: f64,
    hidpi: bool,
    serial: u32,
) -> ResultType<u32> {
    if !is_virtual_display_supported() {
        bail!("CGVirtualDisplay is not available on this macOS version");
    }
    let width = width.clamp(480, 7680);
    let height = height.clamp(480, 7680);
    let refresh_rate = refresh_rate.clamp(30.0, 240.0);
    let is_portrait = height > width;

    let display_id = autoreleasepool(|| unsafe {
        let desc_cls = Class::get("CGVirtualDisplayDescriptor").unwrap();
        let settings_cls = Class::get("CGVirtualDisplaySettings").unwrap();
        let mode_cls = Class::get("CGVirtualDisplayMode").unwrap();
        let display_cls = Class::get("CGVirtualDisplay").unwrap();
        let ns_string_cls = Class::get("NSString").unwrap();
        let _ = Class::get("NSArray");

        let descriptor: *mut Object = msg_send![desc_cls, alloc];
        let descriptor: *mut Object = msg_send![descriptor, init];
        if descriptor.is_null() {
            bail!("Failed to allocate CGVirtualDisplayDescriptor");
        }

        let unique_name = if serial == 1 {
            name.to_string()
        } else {
            format!("{} {}", name, serial)
        };
        let c_name = std::ffi::CString::new(unique_name).unwrap_or_else(|_| {
            std::ffi::CString::new("SolunarDesk Virtual Display").unwrap()
        });
        let ns_name: *mut Object =
            msg_send![ns_string_cls, stringWithUTF8String: c_name.as_ptr()];

        // Match descriptor physical orientation and pixel bounds to the target
        // orientation: macOS WindowServer filters out portrait modes when a
        // CGVirtualDisplayDescriptor is configured with landscape geometry.
        // maxPixelsWide/High are in physical backing pixels. Do not inflate them
        // to 2x of the requested physical dimensions when hidpi is enabled, or
        // WindowServer may select a 2x-oversized backing mode (e.g. 3200x5120 for
        // a 1600x2560 portrait virtual display), slashing dual-display FPS.
        let (max_w, max_h, size_mm) = if is_portrait {
            let mw = width.max(2400).min(5120);
            let mh = height.max(3840).min(5120);
            (
                mw,
                mh,
                VDispSize {
                    width: 340.0,
                    height: 600.0,
                },
            )
        } else {
            let mw = width.max(3840).min(5120);
            let mh = height.max(2400).min(3840);
            (
                mw,
                mh,
                VDispSize {
                    width: 600.0,
                    height: 340.0,
                },
            )
        };

        let () = msg_send![descriptor, setName: ns_name];
        let () = msg_send![descriptor, setMaxPixelsWide: max_w];
        let () = msg_send![descriptor, setMaxPixelsHigh: max_h];
        let () = msg_send![descriptor, setSizeInMillimeters: size_mm];
        let () = msg_send![descriptor, setProductID: 0x534Cu32];
        let () = msg_send![descriptor, setVendorID: 0x534Cu32];
        let () = msg_send![descriptor, setSerialNum: serial];
        // Advertise wide-gamut Display P3 primaries (D65 white point) so headless
        // Mac Mini / Mac Studio hosts expose a native Display P3 ColorSync profile
        // matching Apple Silicon Retina / ProMotion displays.
        let () = msg_send![descriptor, setWhitePoint: VDispPoint { x: 0.3127, y: 0.3290 }];
        let () = msg_send![descriptor, setRedPrimary: VDispPoint { x: 0.6800, y: 0.3200 }];
        let () = msg_send![descriptor, setGreenPrimary: VDispPoint { x: 0.2650, y: 0.6900 }];
        let () = msg_send![descriptor, setBluePrimary: VDispPoint { x: 0.1500, y: 0.0600 }];

        // Runtime-guarded optional 10-bit / EDR descriptor properties across macOS 12-15+.
        let mut edr_configured = false;
        let sel_max_lum = sel!(setMaxLuminance:);
        let has_max_lum: BOOL = msg_send![descriptor, respondsToSelector: sel_max_lum];
        if has_max_lum == YES {
            let () = msg_send![descriptor, setMaxLuminance: 1000.0f64];
            edr_configured = true;
        }
        let sel_min_lum = sel!(setMinLuminance:);
        let has_min_lum: BOOL = msg_send![descriptor, respondsToSelector: sel_min_lum];
        if has_min_lum == YES {
            let () = msg_send![descriptor, setMinLuminance: 0.005f64];
        }
        let sel_supports_hdr = sel!(setSupportsHDR:);
        let has_supports_hdr: BOOL = msg_send![descriptor, respondsToSelector: sel_supports_hdr];
        if has_supports_hdr == YES {
            let () = msg_send![descriptor, setSupportsHDR: YES];
            edr_configured = true;
        }

        let display: *mut Object = msg_send![display_cls, alloc];
        let display: *mut Object = msg_send![display, initWithDescriptor: descriptor];
        let () = msg_send![descriptor, release];
        if display.is_null() {
            bail!("CGVirtualDisplay initWithDescriptor returned null");
        }

        let ns_mut_array_cls = Class::get("NSMutableArray").unwrap();
        let modes: *mut Object = msg_send![ns_mut_array_cls, array];
        let mut preset_modes: Vec<(u32, u32)> = Vec::new();
        // Register the requested target mode first.
        // In HiDPI mode, CGVirtualDisplayMode dimensions are logical points (2x
        // backing pixels), so only push (width/2, height/2) for HiDPI targets and
        // avoid registering (width, height) as a 2x logical mode.
        if hidpi && width >= 1000 && height >= 1000 {
            preset_modes.push((width / 2, height / 2));
        } else {
            preset_modes.push((width, height));
        }

        // In HiDPI mode, CGVirtualDisplayMode dimensions are logical points (2x backing pixels).
        // Register orientation-matched presets so MacSetMode can switch cleanly without
        // WindowServer dropping mixed-orientation modes.
        if is_portrait {
            preset_modes.extend_from_slice(&[
                (540, 960),   // 1080x1920 HiDPI
                (600, 960),   // 1200x1920 HiDPI
                (720, 1280),  // 1440x2560 HiDPI
                (800, 1280),  // 1600x2560 HiDPI
                (900, 1440),  // 1800x2880 HiDPI
                (1080, 1920), // 1080p portrait & 2160x3840 HiDPI
                (1200, 1920), // 16:10 portrait & 2400x3840 HiDPI
                (1440, 2560), // 1440p portrait
                (1600, 2560), // 2560x1600 portrait
                (2160, 3840), // 4K 9:16 portrait
                (2400, 3840), // 4K 10:16 portrait
                (1080, 2560), // Rotated ultrawide
                (1440, 3440),
                (1600, 3840),
            ]);
        } else {
            preset_modes.extend_from_slice(&[
                (1280, 800),  // 2560x1600 HiDPI (16:10)
                (1280, 720),  // 2560x1440 HiDPI (16:9)
                (1920, 1200), // 3840x2400 HiDPI & 1920x1200 1x
                (1920, 1080), // 3840x2160 HiDPI & 1920x1080 1x
                (1728, 1117), // 3456x2234 HiDPI (MBP 16")
                (1512, 982),  // 3024x1964 HiDPI (MBP 14")
                (1440, 900),  // 2880x1800 HiDPI (16:10)
                (960, 600),   // 1920x1200 HiDPI (16:10)
                (960, 540),   // 1920x1080 HiDPI (16:9)
                (3840, 2400), // 4K 16:10
                (3840, 2160), // 4K 16:9
                (3456, 2234), // MacBook Pro 16" native
                (3024, 1964), // MacBook Pro 14" native
                (2880, 1800), // Retina 16:10
                (2560, 1600), // 2.5K 16:10
                (2560, 1440), // 2K 16:9
                // Ultrawide (21:9 / 32:9) + HiDPI logical counterparts
                (2560, 1080),
                (1280, 540),
                (3440, 1440),
                (1720, 720),
                (3840, 1600),
                (1920, 800),
                (5120, 1440),
                (2560, 720),
            ]);
        }
        let mut seen = Vec::with_capacity(preset_modes.len());
        for &(w, h) in &preset_modes {
            let (eff_w, eff_h) = if hidpi {
                (w.saturating_mul(2), h.saturating_mul(2))
            } else {
                (w, h)
            };
            if w == 0 || h == 0 || eff_w > max_w || eff_h > max_h || seen.contains(&(w, h)) {
                continue;
            }
            seen.push((w, h));
            let mode: *mut Object = msg_send![mode_cls, alloc];
            let mode: *mut Object = msg_send![
                mode,
                initWithWidth: w as usize
                height: h as usize
                refreshRate: refresh_rate
            ];
            if !mode.is_null() {
                let () = msg_send![modes, addObject: mode];
                let () = msg_send![mode, release];
            }
        }
        let count: usize = msg_send![modes, count];
        if count == 0 {
            let () = msg_send![display, release];
            bail!("CGVirtualDisplayMode allocation failed");
        }

        let settings: *mut Object = msg_send![settings_cls, alloc];
        let settings: *mut Object = msg_send![settings, init];
        let () = msg_send![settings, setHiDPI: if hidpi { 1u32 } else { 0u32 }];
        let () = msg_send![settings, setModes: modes];

        // Register the virtual display before `applySettings:` so any CoreGraphics
        // display-change callback or display_service poll triggered synchronously
        // by `applySettings:` already sees the updated count and display ID.
        let initial_id: u32 = msg_send![display, displayID];
        ACTIVE_VIRTUAL_DISPLAYS
            .lock()
            .unwrap()
            .push(VirtualDisplayEntry {
                id: initial_id,
                obj: SendableObj(display),
                base_name: name.to_string(),
                width,
                height,
                refresh_rate,
                hidpi,
                serial,
            });

        let applied: BOOL = msg_send![display, applySettings: settings];
        let () = msg_send![settings, release];
        if applied != YES {
            ACTIVE_VIRTUAL_DISPLAYS
                .lock()
                .unwrap()
                .retain(|e| e.obj.0 != display);
            let () = msg_send![display, release];
            bail!("CGVirtualDisplay applySettings returned NO");
        }

        let display_id: u32 = msg_send![display, displayID];
        if display_id != initial_id {
            let mut guard = ACTIVE_VIRTUAL_DISPLAYS.lock().unwrap();
            if let Some(entry) = guard.iter_mut().find(|e| e.obj.0 == display) {
                entry.id = display_id;
            }
        }
        log::info!(
            "Created macOS CGVirtualDisplay id={} serial={} ({}x{} @ {}Hz, portrait={}, hidpi={}, gamut=Display-P3, edr_props={})",
            display_id,
            serial,
            width,
            height,
            refresh_rate,
            is_portrait,
            hidpi,
            edr_configured
        );
        Ok(display_id)
    })?;

    // Explicitly lock the newly created virtual display to the requested target
    // mode so WindowServer doesn't default to maxPixelsWide x maxPixelsHigh.
    // WindowServer registers new CGVirtualDisplays asynchronously, so retry briefly.
    let id_str = display_id.to_string();
    let mut last_err = None;
    for attempt in 0..10 {
        match crate::platform::change_resolution(&id_str, width as usize, height as usize) {
            Ok(()) => {
                last_err = None;
                break;
            }
            Err(e) => {
                last_err = Some(e);
                if attempt < 9 {
                    std::thread::sleep(std::time::Duration::from_millis(50));
                }
            }
        }
    }
    if let Some(e) = last_err {
        log::debug!(
            "Initial MacSetMode on virtual display id={} ({}x{}) skipped/deferred after retries: {e:#}",
            display_id,
            width,
            height
        );
    }

    Ok(display_id)
}

/// Changes the resolution (and orientation, including landscape <-> portrait) of
/// a SolunarDesk-managed macOS virtual display.
///
/// Returns `None` if `name` is not an active SolunarDesk virtual display so the
/// caller falls through to standard physical-display `change_resolution`.
pub fn change_virtual_display_resolution(
    name: &str,
    width: u32,
    height: u32,
) -> Option<ResultType<()>> {
    let display_id: u32 = name.parse().ok()?;
    let (cur_w, cur_h) = {
        let guard = ACTIVE_VIRTUAL_DISPLAYS.lock().unwrap();
        let entry = guard.iter().find(|e| e.id == display_id)?;
        (entry.width, entry.height)
    };

    let same_orientation = (height > width) == (cur_h > cur_w);
    if same_orientation {
        if crate::platform::change_resolution(name, width as usize, height as usize).is_ok() {
            let mut guard = ACTIVE_VIRTUAL_DISPLAYS.lock().unwrap();
            if let Some(entry) = guard.iter_mut().find(|e| e.id == display_id) {
                entry.width = width;
                entry.height = height;
            }
            return Some(Ok(()));
        }
    }

    // Switching orientation (landscape <-> portrait) or selecting a custom mode
    // not in the current descriptor's mode list requires recreating the
    // CGVirtualDisplay with orientation-matched descriptor geometry.
    let removed = {
        let mut guard = ACTIVE_VIRTUAL_DISPLAYS.lock().unwrap();
        let pos = guard.iter().position(|e| e.id == display_id)?;
        guard.remove(pos)
    };
    let base_name = removed.base_name.clone();
    let refresh_rate = removed.refresh_rate;
    let hidpi = removed.hidpi;
    let serial = removed.serial;

    autoreleasepool(|| unsafe {
        if !removed.obj.0.is_null() {
            let () = msg_send![removed.obj.0, release];
        }
    });
    log::info!(
        "Recreating macOS CGVirtualDisplay id={} serial={} for {}x{} (was {}x{})",
        display_id,
        serial,
        width,
        height,
        cur_w,
        cur_h
    );

    // Give WindowServer a brief window to tear down the old virtual display
    // cleanly before registering the replacement with the same serial.
    std::thread::sleep(std::time::Duration::from_millis(60));

    match create_virtual_display_with_serial(
        &base_name,
        width,
        height,
        refresh_rate,
        hidpi,
        serial,
    ) {
        Ok(_new_id) => Some(Ok(())),
        Err(e) => Some(Err(e)),
    }
}

/// Destroys all SolunarDesk-created macOS virtual displays.
pub fn destroy_all_virtual_displays() {
    let items: Vec<VirtualDisplayEntry> = {
        let mut guard = ACTIVE_VIRTUAL_DISPLAYS.lock().unwrap();
        std::mem::take(&mut *guard)
    };
    autoreleasepool(|| unsafe {
        for entry in items {
            if !entry.obj.0.is_null() {
                let () = msg_send![entry.obj.0, release];
            }
            log::info!("Destroyed macOS CGVirtualDisplay id={}", entry.id);
        }
    });
}

pub fn active_virtual_display_count() -> usize {
    ACTIVE_VIRTUAL_DISPLAYS.lock().unwrap().len()
}

pub fn is_virtual_display_id(display_id: u32) -> bool {
    ACTIVE_VIRTUAL_DISPLAYS
        .lock()
        .unwrap()
        .iter()
        .any(|e| e.id == display_id)
}
