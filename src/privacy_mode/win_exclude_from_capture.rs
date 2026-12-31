//! Native Windows 10 2004+ / Windows 11 Solunar Privacy Screen (`WDA_EXCLUDEFROMCAPTURE`).
//!
//! Renders a sleek dark-obsidian privacy overlay — or a user-configured custom
//! wallpaper (`solunar-privacy-wallpaper`) — over every physical monitor while
//! remaining completely invisible to DXGI Desktop Duplication capture.

use super::{PrivacyMode, PrivacyModeState, INVALID_PRIVACY_MODE_CONN_ID};
use base::platform::windows::is_windows_version_or_greater;
use hbb_common::{allow_err, bail, config::Config, log, ResultType};
use std::{
    ffi::OsStr,
    mem::{size_of, zeroed},
    os::windows::ffi::OsStrExt,
    path::Path,
    ptr::{null, null_mut},
    sync::{
        atomic::{AtomicBool, Ordering},
        mpsc, Arc, Mutex,
    },
    thread::{self, JoinHandle},
    time::Duration,
};
use winapi::{
    shared::{
        minwindef::{BOOL, HINSTANCE, LPARAM, LRESULT, TRUE, UINT, WPARAM},
        windef::{HBRUSH, HDC, HMONITOR, HWND, LPRECT, RECT},
    },
    um::{
        libloaderapi::GetModuleHandleW,
        processthreadsapi::GetCurrentThreadId,
        wingdi::{
            CreateFontW, CreateSolidBrush, DeleteObject, SelectObject, SetBkMode,
            SetStretchBltMode, SetTextColor, StretchDIBits, BITMAPINFO, BITMAPINFOHEADER, BI_RGB,
            CLEARTYPE_QUALITY, CLIP_DEFAULT_PRECIS, DEFAULT_CHARSET, DEFAULT_PITCH,
            DIB_RGB_COLORS, FF_SWISS, FW_MEDIUM, FW_SEMIBOLD, HALFTONE, OUT_DEFAULT_PRECIS,
            SRCCOPY, TRANSPARENT,
        },
        winuser::{
            BeginPaint, CreateWindowExW, DefWindowProcW, DestroyWindow, DispatchMessageW,
            DrawTextW, EndPaint, EnumDisplayMonitors, FillRect, GetClientRect, GetMessageW,
            LoadCursorW, PeekMessageW, PostMessageW, PostQuitMessage, PostThreadMessageW,
            RegisterClassW, SetLayeredWindowAttributes, SetWindowDisplayAffinity, ShowWindow,
            TranslateMessage, UpdateWindow, CS_HREDRAW, CS_VREDRAW, DT_CENTER, DT_SINGLELINE,
            DT_VCENTER, HTTRANSPARENT, IDC_ARROW, LWA_ALPHA, MSG, PAINTSTRUCT, PM_REMOVE,
            SW_SHOWNOACTIVATE, WM_APP, WM_DESTROY, WM_DISPLAYCHANGE, WM_ERASEBKGND, WM_NCHITTEST,
            WM_PAINT, WM_QUIT, WNDCLASSW, WS_EX_LAYERED, WS_EX_NOACTIVATE, WS_EX_TOOLWINDOW,
            WS_EX_TOPMOST, WS_EX_TRANSPARENT, WS_POPUP,
        },
    },
};

pub(super) const PRIVACY_MODE_IMPL: &str = super::PRIVACY_MODE_IMPL_WIN_EXCLUDE_FROM_CAPTURE;

const WDA_EXCLUDEFROMCAPTURE: u32 = 0x0000_0011;
const WM_SOLUNAR_PRIVACY_QUIT: u32 = WM_APP + 101;
const WM_SOLUNAR_PRIVACY_REFRESH: u32 = WM_APP + 102;
const CLASS_NAME: &str = "SolunarPrivacyOverlayClass";

struct CachedWallpaper {
    width: i32,
    height: i32,
    /// Top-down 32-bit BGRA pixels suitable for `StretchDIBits` (`biHeight = -height`).
    bgra: Vec<u8>,
}

fn render_soluna_ambient_bg() -> CachedWallpaper {
    const W: i32 = 256;
    const H: i32 = 144;
    let mut bgra = Vec::with_capacity((W * H * 4) as usize);
    // Base deep obsidian #0A0D16
    let (br, bg, bb) = (10.0f64, 13.0f64, 22.0f64);
    // Lunar violet #7C6CF6 at top-left (11%, 14%) & Solar gold #F5C451 at bottom-right (89%, 86%)
    for y in 0..H {
        let ny = (y as f64 + 0.5) / (H as f64);
        for x in 0..W {
            let nx = (x as f64 + 0.5) / (W as f64);
            let dx_m = (nx - 0.11) * 1.35;
            let dy_m = ny - 0.14;
            let dm = (dx_m * dx_m + dy_m * dy_m).sqrt();
            let tm = (1.0 - dm / 0.62).clamp(0.0, 1.0);
            let moon = tm * tm * tm * 0.105;

            let dx_s = (nx - 0.89) * 1.35;
            let dy_s = ny - 0.86;
            let ds = (dx_s * dx_s + dy_s * dy_s).sqrt();
            let ts = (1.0 - ds / 0.56).clamp(0.0, 1.0);
            let sun = ts * ts * ts * 0.085;

            let r = (br + (124.0 - br) * moon + (245.0 - br) * sun).clamp(0.0, 255.0) as u8;
            let g = (bg + (108.0 - bg) * moon + (196.0 - bg) * sun).clamp(0.0, 255.0) as u8;
            let b = (bb + (246.0 - bb) * moon + (81.0 - bb) * sun).clamp(0.0, 255.0) as u8;
            bgra.push(b);
            bgra.push(g);
            bgra.push(r);
            bgra.push(255);
        }
    }
    CachedWallpaper {
        width: W,
        height: H,
        bgra,
    }
}

lazy_static::lazy_static! {
    static ref ACTIVE_WALLPAPER: Mutex<Option<Arc<CachedWallpaper>>> = Mutex::new(None);
    static ref DEFAULT_SOLUNA_BG: CachedWallpaper = render_soluna_ambient_bg();
    static ref OVERLAY_HWNDS: Mutex<Vec<usize>> = Mutex::new(Vec::new());
}

/// Atomically rebuilds privacy overlay windows to match the latest monitor topology
/// (e.g. after plugging in or unplugging a virtual display) without toggling privacy
/// mode off or exposing physical monitors.
pub fn refresh_overlays() {
    if let Ok(guard) = OVERLAY_HWNDS.lock() {
        if let Some(&first) = guard.iter().find(|&&h| h != 0) {
            unsafe {
                PostMessageW(first as HWND, WM_SOLUNAR_PRIVACY_REFRESH, 0, 0);
            }
        }
    }
}

pub(super) fn is_supported() -> bool {
    is_windows_version_or_greater(10, 0, 19041, 0, 0)
}

fn to_wide(s: &str) -> Vec<u16> {
    OsStr::new(s).encode_wide().chain(Some(0)).collect()
}

fn load_custom_wallpaper() -> Option<Arc<CachedWallpaper>> {
    let raw_path = Config::get_option("solunar-privacy-wallpaper");
    let path = raw_path.trim();
    if path.is_empty() || !Path::new(path).is_file() {
        return None;
    }
    match image::open(path) {
        Ok(img) => {
            let rgba = img.to_rgba8();
            let (w, h) = rgba.dimensions();
            if w == 0 || h == 0 {
                return None;
            }
            let mut bgra = Vec::with_capacity((w * h * 4) as usize);
            for px in rgba.pixels() {
                bgra.push(px[2]); // B
                bgra.push(px[1]); // G
                bgra.push(px[0]); // R
                bgra.push(255); // A
            }
            log::info!(
                "Loaded custom privacy wallpaper ({}x{}) from {}",
                w,
                h,
                path
            );
            Some(Arc::new(CachedWallpaper {
                width: w as i32,
                height: h as i32,
                bgra,
            }))
        }
        Err(e) => {
            log::warn!("Failed to load custom privacy wallpaper '{}': {}", path, e);
            None
        }
    }
}

unsafe extern "system" fn privacy_wnd_proc(
    hwnd: HWND,
    msg: UINT,
    wparam: WPARAM,
    lparam: LPARAM,
) -> LRESULT {
    match msg {
        WM_NCHITTEST => HTTRANSPARENT as LRESULT,
        WM_ERASEBKGND => 1,
        WM_PAINT => {
            let mut ps: PAINTSTRUCT = zeroed();
            let hdc = BeginPaint(hwnd, &mut ps);
            if !hdc.is_null() {
                let mut rc: RECT = zeroed();
                GetClientRect(hwnd, &mut rc);
                let dst_w = (rc.right - rc.left).max(1);
                let dst_h = (rc.bottom - rc.top).max(1);

                // Deep Solunar obsidian background (#0A0D16 -> BGR 0x00160D0A)
                let bg_brush: HBRUSH = CreateSolidBrush(0x0016_0D0A);
                FillRect(hdc, &rc, bg_brush);
                DeleteObject(bg_brush as _);

                let wp = ACTIVE_WALLPAPER.lock().ok().and_then(|g| g.clone());
                if let Some(wp) = wp {
                    // Aspect-fill (cover) scaling onto the monitor rect.
                    let scale_x = dst_w as f64 / wp.width as f64;
                    let scale_y = dst_h as f64 / wp.height as f64;
                    let scale = scale_x.max(scale_y);
                    let draw_w = (wp.width as f64 * scale).round() as i32;
                    let draw_h = (wp.height as f64 * scale).round() as i32;
                    let draw_x = (dst_w - draw_w) / 2;
                    let draw_y = (dst_h - draw_h) / 2;

                    let bmi = BITMAPINFO {
                        bmiHeader: BITMAPINFOHEADER {
                            biSize: size_of::<BITMAPINFOHEADER>() as u32,
                            biWidth: wp.width,
                            biHeight: -wp.height, // top-down DIB
                            biPlanes: 1,
                            biBitCount: 32,
                            biCompression: BI_RGB,
                            biSizeImage: 0,
                            biXPelsPerMeter: 0,
                            biYPelsPerMeter: 0,
                            biClrUsed: 0,
                            biClrImportant: 0,
                        },
                        bmiColors: [zeroed()],
                    };
                    StretchDIBits(
                        hdc,
                        draw_x,
                        draw_y,
                        draw_w,
                        draw_h,
                        0,
                        0,
                        wp.width,
                        wp.height,
                        wp.bgra.as_ptr() as _,
                        &bmi,
                        DIB_RGB_COLORS,
                        SRCCOPY,
                    );
                } else {
                    // Subtle asymmetric Soluna (Sun & Moon) ambient corner glows over deep obsidian
                    let bg = &*DEFAULT_SOLUNA_BG;
                    let bmi = BITMAPINFO {
                        bmiHeader: BITMAPINFOHEADER {
                            biSize: size_of::<BITMAPINFOHEADER>() as u32,
                            biWidth: bg.width,
                            biHeight: -bg.height,
                            biPlanes: 1,
                            biBitCount: 32,
                            biCompression: BI_RGB,
                            biSizeImage: 0,
                            biXPelsPerMeter: 0,
                            biYPelsPerMeter: 0,
                            biClrUsed: 0,
                            biClrImportant: 0,
                        },
                        bmiColors: [zeroed()],
                    };
                    SetStretchBltMode(hdc, HALFTONE as i32);
                    StretchDIBits(
                        hdc,
                        0,
                        0,
                        dst_w,
                        dst_h,
                        0,
                        0,
                        bg.width,
                        bg.height,
                        bg.bgra.as_ptr() as _,
                        &bmi,
                        DIB_RGB_COLORS,
                        SRCCOPY,
                    );

                    // Sleek minimal SolunarDesk privacy typography scaled to monitor height
                    SetBkMode(hdc, TRANSPARENT as i32);
                    let font_face = to_wide("Segoe UI");
                    let title_px = (dst_h / 20).clamp(48, 96);
                    let sub_px = (dst_h / 44).clamp(24, 48);

                    let title_font = CreateFontW(
                        -title_px,
                        0,
                        0,
                        0,
                        FW_SEMIBOLD,
                        0,
                        0,
                        0,
                        DEFAULT_CHARSET,
                        OUT_DEFAULT_PRECIS,
                        CLIP_DEFAULT_PRECIS,
                        CLEARTYPE_QUALITY,
                        DEFAULT_PITCH | FF_SWISS,
                        font_face.as_ptr(),
                    );
                    let sub_font = CreateFontW(
                        -sub_px,
                        0,
                        0,
                        0,
                        FW_MEDIUM,
                        0,
                        0,
                        0,
                        DEFAULT_CHARSET,
                        OUT_DEFAULT_PRECIS,
                        CLIP_DEFAULT_PRECIS,
                        CLEARTYPE_QUALITY,
                        DEFAULT_PITCH | FF_SWISS,
                        font_face.as_ptr(),
                    );

                    let mut title_rc = RECT {
                        left: 0,
                        top: dst_h / 2 - title_px - 16,
                        right: dst_w,
                        bottom: dst_h / 2,
                    };
                    let mut sub_rc = RECT {
                        left: 0,
                        top: dst_h / 2 + 12,
                        right: dst_w,
                        bottom: dst_h / 2 + 12 + sub_px + 16,
                    };

                    let old_font = SelectObject(hdc, title_font as _);
                    // Crisp soft-white title (#E8ECF4 -> BGR 0x00F4ECE8)
                    SetTextColor(hdc, 0x00F4_ECE8);
                    let title_txt = to_wide("SolunarDesk");
                    DrawTextW(
                        hdc,
                        title_txt.as_ptr(),
                        -1,
                        &mut title_rc,
                        DT_CENTER | DT_VCENTER | DT_SINGLELINE,
                    );

                    SelectObject(hdc, sub_font as _);
                    // Muted slate subtitle (#8A94A8 -> BGR 0x00A8948A)
                    SetTextColor(hdc, 0x00A8_948A);
                    let sub_txt = to_wide("Privacy Mode Active  ·  Press Ctrl + P to exit");
                    DrawTextW(
                        hdc,
                        sub_txt.as_ptr(),
                        -1,
                        &mut sub_rc,
                        DT_CENTER | DT_VCENTER | DT_SINGLELINE,
                    );

                    SelectObject(hdc, old_font);
                    DeleteObject(title_font as _);
                    DeleteObject(sub_font as _);
                }
            }
            EndPaint(hwnd, &ps);
            0
        }
        WM_DISPLAYCHANGE => {
            PostMessageW(hwnd, WM_SOLUNAR_PRIVACY_REFRESH, 0, 0);
            0
        }
        WM_SOLUNAR_PRIVACY_QUIT => {
            PostQuitMessage(0);
            0
        }
        WM_DESTROY => 0,
        _ => DefWindowProcW(hwnd, msg, wparam, lparam),
    }
}

unsafe extern "system" fn enum_monitors_cb(
    _hmon: HMONITOR,
    _hdc: HDC,
    rect: LPRECT,
    lparam: LPARAM,
) -> BOOL {
    if !rect.is_null() && lparam != 0 {
        let rects = &mut *(lparam as *mut Vec<RECT>);
        rects.push(*rect);
    }
    TRUE
}

unsafe fn create_overlays_for_current_monitors(
    hinstance: HINSTANCE,
    class_name: &[u16],
    title: &[u16],
) -> Vec<HWND> {
    let mut rects: Vec<RECT> = Vec::new();
    EnumDisplayMonitors(
        null_mut(),
        null(),
        Some(enum_monitors_cb),
        (&mut rects as *mut Vec<RECT>) as LPARAM,
    );
    let mut hwnds: Vec<HWND> = Vec::with_capacity(rects.len());
    for r in &rects {
        let hwnd = CreateWindowExW(
            WS_EX_TOPMOST
                | WS_EX_TOOLWINDOW
                | WS_EX_NOACTIVATE
                | WS_EX_LAYERED
                | WS_EX_TRANSPARENT,
            class_name.as_ptr(),
            title.as_ptr(),
            WS_POPUP,
            r.left,
            r.top,
            r.right - r.left,
            r.bottom - r.top,
            null_mut(),
            null_mut(),
            hinstance,
            null_mut(),
        );
        if hwnd.is_null() {
            continue;
        }
        SetLayeredWindowAttributes(hwnd, 0, 255, LWA_ALPHA);
        if SetWindowDisplayAffinity(hwnd, WDA_EXCLUDEFROMCAPTURE) == 0 {
            log::warn!("SetWindowDisplayAffinity(WDA_EXCLUDEFROMCAPTURE) failed on monitor");
            DestroyWindow(hwnd);
            continue;
        }
        ShowWindow(hwnd, SW_SHOWNOACTIVATE);
        UpdateWindow(hwnd);
        hwnds.push(hwnd);
    }
    hwnds
}

fn run_overlay_thread(
    ready_tx: mpsc::Sender<ResultType<(u32, Vec<usize>)>>,
    stop: Arc<AtomicBool>,
) {
    unsafe {
        let hinstance = GetModuleHandleW(null());
        let class_name = to_wide(CLASS_NAME);
        let wc = WNDCLASSW {
            style: CS_HREDRAW | CS_VREDRAW,
            lpfnWndProc: Some(privacy_wnd_proc),
            cbClsExtra: 0,
            cbWndExtra: 0,
            hInstance: hinstance,
            hIcon: null_mut(),
            hCursor: LoadCursorW(null_mut(), IDC_ARROW),
            hbrBackground: null_mut(),
            lpszMenuName: null(),
            lpszClassName: class_name.as_ptr(),
        };
        RegisterClassW(&wc);

        let title = to_wide("SolunarDesk Privacy Overlay");
        let mut hwnds = create_overlays_for_current_monitors(hinstance, &class_name, &title);
        if hwnds.is_empty() {
            let _ = ready_tx.send(Err(hbb_common::anyhow::anyhow!(
                "Failed to create exclude-from-capture privacy overlay"
            )));
            return;
        }

        let tid = GetCurrentThreadId();
        let raw_hwnds: Vec<usize> = hwnds.iter().map(|h| *h as usize).collect();
        if let Ok(mut guard) = OVERLAY_HWNDS.lock() {
            *guard = raw_hwnds.clone();
        }
        let _ = ready_tx.send(Ok((tid, raw_hwnds)));

        let mut msg: MSG = zeroed();
        while !stop.load(Ordering::Acquire) {
            let ret = GetMessageW(&mut msg, null_mut(), 0, 0);
            if ret <= 0 || stop.load(Ordering::Acquire) {
                break;
            }
            if msg.message == WM_SOLUNAR_PRIVACY_REFRESH {
                // Coalesce burst WM_DISPLAYCHANGE / virtual-display refresh notifications.
                let mut extra: MSG = zeroed();
                while PeekMessageW(
                    &mut extra,
                    null_mut(),
                    WM_SOLUNAR_PRIVACY_REFRESH,
                    WM_SOLUNAR_PRIVACY_REFRESH,
                    PM_REMOVE,
                ) != 0
                {}
                if stop.load(Ordering::Acquire) {
                    break;
                }
                // Privacy-first zero-exposure swap: create and show all NEW overlay windows
                // covering the updated monitor topology BEFORE destroying any old ones.
                let new_hwnds =
                    create_overlays_for_current_monitors(hinstance, &class_name, &title);
                if !new_hwnds.is_empty() {
                    let new_raw: Vec<usize> = new_hwnds.iter().map(|h| *h as usize).collect();
                    if let Ok(mut guard) = OVERLAY_HWNDS.lock() {
                        *guard = new_raw;
                    }
                    let old_hwnds = std::mem::replace(&mut hwnds, new_hwnds);
                    for old in old_hwnds {
                        DestroyWindow(old);
                    }
                } else {
                    log::warn!("Privacy overlay refresh returned 0 windows; keeping existing overlays active");
                }
                continue;
            }
            TranslateMessage(&msg);
            DispatchMessageW(&msg);
        }

        if let Ok(mut guard) = OVERLAY_HWNDS.lock() {
            guard.clear();
        }
        for h in hwnds {
            DestroyWindow(h);
        }
    }
}

pub struct PrivacyModeImpl {
    impl_key: String,
    conn_id: i32,
    hwnds: Vec<usize>,
    worker_tid: u32,
    stop: Arc<AtomicBool>,
    worker: Option<JoinHandle<()>>,
}

impl PrivacyModeImpl {
    pub fn new(impl_key: &str) -> Self {
        Self {
            impl_key: impl_key.to_owned(),
            conn_id: INVALID_PRIVACY_MODE_CONN_ID,
            hwnds: Vec::new(),
            worker_tid: 0,
            stop: Arc::new(AtomicBool::new(false)),
            worker: None,
        }
    }

    fn stop_overlay(&mut self) {
        self.stop.store(true, Ordering::SeqCst);
        let live_hwnds = OVERLAY_HWNDS
            .lock()
            .map(|g| g.clone())
            .unwrap_or_default();
        let targets = if !live_hwnds.is_empty() {
            live_hwnds
        } else {
            self.hwnds.clone()
        };
        for h in targets {
            if h != 0 {
                unsafe {
                    PostMessageW(h as HWND, WM_SOLUNAR_PRIVACY_QUIT, 0, 0);
                }
            }
        }
        // Unconditionally post WM_QUIT to the overlay thread ID so GetMessageW
        // always wakes up even if all cached HWNDs were swapped or invalidated
        // during a concurrent display topology change.
        if self.worker_tid != 0 {
            unsafe {
                let _ = PostThreadMessageW(self.worker_tid, WM_QUIT, 0, 0);
            }
            self.worker_tid = 0;
        }
        self.hwnds.clear();
        if let Some(worker) = self.worker.take() {
            let _ = worker.join();
        }
        if let Ok(mut guard) = OVERLAY_HWNDS.lock() {
            guard.clear();
        }
        if let Ok(mut wp) = ACTIVE_WALLPAPER.lock() {
            *wp = None;
        }
    }
}

impl Drop for PrivacyModeImpl {
    fn drop(&mut self) {
        self.clear();
    }
}

impl PrivacyMode for PrivacyModeImpl {
    fn is_async_privacy_mode(&self) -> bool {
        false
    }

    fn init(&self) -> ResultType<()> {
        Ok(())
    }

    fn clear(&mut self) {
        allow_err!(self.turn_off_privacy(self.conn_id, None));
    }

    fn turn_on_privacy(&mut self, conn_id: i32) -> ResultType<bool> {
        if self.check_on_conn_id(conn_id)? {
            return Ok(true);
        }

        self.stop_overlay();
        let wp = load_custom_wallpaper();
        if let Ok(mut guard) = ACTIVE_WALLPAPER.lock() {
            *guard = wp;
        }

        let stop = Arc::new(AtomicBool::new(false));
        let stop_clone = stop.clone();
        let (tx, rx) = mpsc::channel();
        let worker = thread::Builder::new()
            .name("solunar-privacy-overlay".into())
            .spawn(move || run_overlay_thread(tx, stop_clone))?;

        match rx.recv_timeout(Duration::from_secs(3)) {
            Ok(Ok((tid, hwnds))) => {
                if let Err(e) = super::win_input::hook() {
                    log::warn!("Privacy mode input hook failed: {}", e);
                }
                self.stop = stop;
                self.hwnds = hwnds;
                self.worker_tid = tid;
                self.worker = Some(worker);
                self.conn_id = conn_id;
                Ok(true)
            }
            Ok(Err(e)) => {
                stop.store(true, Ordering::SeqCst);
                let _ = worker.join();
                Err(e)
            }
            Err(_) => {
                stop.store(true, Ordering::SeqCst);
                bail!("Timed out starting Solunar privacy overlay")
            }
        }
    }

    fn turn_off_privacy(
        &mut self,
        conn_id: i32,
        state: Option<PrivacyModeState>,
    ) -> ResultType<()> {
        self.check_off_conn_id(conn_id)?;
        allow_err!(super::win_input::unhook());
        self.stop_overlay();
        if self.conn_id != INVALID_PRIVACY_MODE_CONN_ID {
            if let Some(state) = state {
                allow_err!(super::set_privacy_mode_state(
                    conn_id,
                    state,
                    self.impl_key.clone(),
                    1_000
                ));
            }
            self.conn_id = INVALID_PRIVACY_MODE_CONN_ID;
        }
        Ok(())
    }

    fn pre_conn_id(&self) -> i32 {
        self.conn_id
    }

    fn get_impl_key(&self) -> &str {
        &self.impl_key
    }
}
