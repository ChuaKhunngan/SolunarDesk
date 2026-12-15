//! Virtual gamepad injection service for SolunarDesk Host.
//!
//! On Windows, dynamically loads `ViGEmClient.dll` (zero static dependency) and
//! injects incoming XInput / DualSense `GamepadState` packets into up to 4
//! virtual Xbox 360 controllers (`XUSB_REPORT`) with <0.1ms latency.
//! If `ViGEmClient.dll` or the ViGEmBus kernel driver is not installed, logs a
//! single informational message and safely ignores gamepad packets.

use solunar_transport::gamepad::GamepadState;

#[cfg(target_os = "windows")]
mod win_vigem {
    use super::GamepadState;
    use hbb_common::log;
    use solunar_transport::gamepad::FLAG_CONNECTED;
    use std::collections::HashMap;
    use std::ffi::c_void;
    use std::sync::Mutex;

    const VIGEM_ERROR_NONE: u32 = 0x2000_0000;

    #[repr(C)]
    #[derive(Clone, Copy, Default)]
    struct XusbReport {
        w_buttons: u16,
        b_left_trigger: u8,
        b_right_trigger: u8,
        s_thumb_lx: i16,
        s_thumb_ly: i16,
        s_thumb_rx: i16,
        s_thumb_ry: i16,
    }

    type PfnAlloc = unsafe extern "C" fn() -> *mut c_void;
    type PfnFree = unsafe extern "C" fn(*mut c_void);
    type PfnConnect = unsafe extern "C" fn(*mut c_void) -> u32;
    type PfnDisconnect = unsafe extern "C" fn(*mut c_void);
    type PfnTargetX360Alloc = unsafe extern "C" fn() -> *mut c_void;
    type PfnTargetFree = unsafe extern "C" fn(*mut c_void);
    type PfnTargetAdd = unsafe extern "C" fn(*mut c_void, *mut c_void) -> u32;
    type PfnTargetRemove = unsafe extern "C" fn(*mut c_void, *mut c_void) -> u32;
    type PfnTargetX360Update =
        unsafe extern "C" fn(*mut c_void, *mut c_void, XusbReport) -> u32;

    struct VigemApi {
        _lib: hbb_common::dlopen::raw::Library,
        alloc: PfnAlloc,
        free: PfnFree,
        connect: PfnConnect,
        disconnect: PfnDisconnect,
        target_x360_alloc: PfnTargetX360Alloc,
        target_free: PfnTargetFree,
        target_add: PfnTargetAdd,
        target_remove: PfnTargetRemove,
        target_x360_update: PfnTargetX360Update,
    }

    unsafe impl Send for VigemApi {}

    impl VigemApi {
        fn load() -> Option<Self> {
            let candidates = [
                std::env::current_exe()
                    .ok()
                    .and_then(|p| p.parent().map(|d| d.join("ViGEmClient.dll")))
                    .map(|p| p.to_string_lossy().into_owned()),
                Some("ViGEmClient.dll".to_string()),
            ];
            let mut lib = None;
            for cand in candidates.into_iter().flatten() {
                if let Ok(loaded) = hbb_common::dlopen::raw::Library::open(&cand) {
                    lib = Some(loaded);
                    break;
                }
            }
            let lib = lib?;
            unsafe {
                Some(Self {
                    alloc: lib.symbol("vigem_alloc").ok()?,
                    free: lib.symbol("vigem_free").ok()?,
                    connect: lib.symbol("vigem_connect").ok()?,
                    disconnect: lib.symbol("vigem_disconnect").ok()?,
                    target_x360_alloc: lib.symbol("vigem_target_x360_alloc").ok()?,
                    target_free: lib.symbol("vigem_target_free").ok()?,
                    target_add: lib.symbol("vigem_target_add").ok()?,
                    target_remove: lib.symbol("vigem_target_remove").ok()?,
                    target_x360_update: lib.symbol("vigem_target_x360_update").ok()?,
                    _lib: lib,
                })
            }
        }
    }

    struct VigemManager {
        initialized: bool,
        api: Option<VigemApi>,
        client: *mut c_void,
        /// Key: (conn_id, pad_index 0..3) -> PVIGEM_TARGET
        targets: HashMap<(i32, u8), *mut c_void>,
    }

    unsafe impl Send for VigemManager {}

    impl VigemManager {
        fn new() -> Self {
            Self {
                initialized: false,
                api: None,
                client: std::ptr::null_mut(),
                targets: HashMap::new(),
            }
        }

        fn ensure_ready(&mut self) -> bool {
            if self.initialized {
                return self.api.is_some() && !self.client.is_null();
            }
            self.initialized = true;
            let Some(api) = VigemApi::load() else {
                log::info!(
                    "ViGEmClient.dll not found; install ViGEmBus to enable virtual XInput gamepad injection"
                );
                return false;
            };
            unsafe {
                let client = (api.alloc)();
                if client.is_null() {
                    return false;
                }
                let rc = (api.connect)(client);
                if rc != VIGEM_ERROR_NONE {
                    (api.free)(client);
                    log::info!(
                        "ViGEmBus driver not available (rc=0x{:08x}); virtual gamepad injection disabled",
                        rc
                    );
                    return false;
                }
                log::info!("ViGEmBus connected: virtual XInput 360 gamepad passthrough active");
                self.client = client;
                self.api = Some(api);
                true
            }
        }

        fn submit(&mut self, conn_id: i32, state: GamepadState) {
            if !self.ensure_ready() {
                return;
            }
            let key = (conn_id, state.index & 0x03);
            let connected = (state.flags & FLAG_CONNECTED) != 0;
            let Some(api) = self.api.as_ref() else {
                return;
            };

            if !connected {
                if let Some(target) = self.targets.remove(&key) {
                    unsafe {
                        let _ = (api.target_remove)(self.client, target);
                        (api.target_free)(target);
                    }
                    log::info!(
                        "Virtual X360 gamepad unplugged (conn={}, slot={})",
                        conn_id,
                        key.1
                    );
                }
                return;
            }

            let target = match self.targets.get(&key).copied() {
                Some(t) => t,
                None => unsafe {
                    let t = (api.target_x360_alloc)();
                    if t.is_null() {
                        return;
                    }
                    let rc = (api.target_add)(self.client, t);
                    if rc != VIGEM_ERROR_NONE {
                        (api.target_free)(t);
                        log::warn!("vigem_target_add failed (rc=0x{:08x})", rc);
                        return;
                    }
                    self.targets.insert(key, t);
                    log::info!(
                        "Virtual X360 gamepad plugged in (conn={}, slot={})",
                        conn_id,
                        key.1
                    );
                    t
                },
            };

            let report = XusbReport {
                w_buttons: state.buttons,
                b_left_trigger: state.left_trigger,
                b_right_trigger: state.right_trigger,
                s_thumb_lx: state.thumb_lx,
                s_thumb_ly: state.thumb_ly,
                s_thumb_rx: state.thumb_rx,
                s_thumb_ry: state.thumb_ry,
            };
            unsafe {
                let _ = (api.target_x360_update)(self.client, target, report);
            }
        }

        fn release_session(&mut self, conn_id: i32) {
            let Some(api) = self.api.as_ref() else {
                return;
            };
            let keys: Vec<(i32, u8)> = self
                .targets
                .keys()
                .copied()
                .filter(|(id, _)| *id == conn_id)
                .collect();
            for k in keys {
                if let Some(target) = self.targets.remove(&k) {
                    unsafe {
                        let _ = (api.target_remove)(self.client, target);
                        (api.target_free)(target);
                    }
                }
            }
        }
    }

    impl Drop for VigemManager {
        fn drop(&mut self) {
            if let Some(api) = self.api.as_ref() {
                for (_, target) in self.targets.drain() {
                    unsafe {
                        let _ = (api.target_remove)(self.client, target);
                        (api.target_free)(target);
                    }
                }
                if !self.client.is_null() {
                    unsafe {
                        (api.disconnect)(self.client);
                        (api.free)(self.client);
                    }
                    self.client = std::ptr::null_mut();
                }
            }
        }
    }

    lazy_static::lazy_static! {
        static ref MANAGER: Mutex<VigemManager> = Mutex::new(VigemManager::new());
    }

    pub fn submit_state(conn_id: i32, state: GamepadState) {
        if let Ok(mut mgr) = MANAGER.lock() {
            mgr.submit(conn_id, state);
        }
    }

    pub fn release_session(conn_id: i32) {
        if let Ok(mut mgr) = MANAGER.lock() {
            mgr.release_session(conn_id);
        }
    }
}

pub fn submit_state(conn_id: i32, state: GamepadState) {
    #[cfg(target_os = "windows")]
    win_vigem::submit_state(conn_id, state);
    #[cfg(not(target_os = "windows"))]
    {
        let _ = (conn_id, state);
    }
}

pub fn release_session(conn_id: i32) {
    #[cfg(target_os = "windows")]
    win_vigem::release_session(conn_id);
    #[cfg(not(target_os = "windows"))]
    {
        let _ = conn_id;
    }
}
