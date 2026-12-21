//! Virtual gamepad injection & reverse haptic/gyro service for SolunarDesk Host.
//!
//! On Windows, dynamically loads `ViGEmClient.dll` (zero static dependency) and:
//! - Injects incoming XInput / DualSense `GamepadState` packets into up to 4
//!   virtual Xbox 360 controllers (`XUSB_REPORT`) with <0.1ms latency.
//! - Registers `vigem_target_x360_register_notification` so game haptic rumble
//!   (`large_motor`, `small_motor`) streams back to the viewer over `LANE_INPUT`.
//! - Receives 6-axis `GamepadGyro` telemetry from macOS/DualSense viewers.

use base::message_proto::Message;
use hbb_common::tokio::{sync::mpsc::UnboundedSender, time::Instant};
use solunar_transport::gamepad::{GamepadGyro, GamepadRumble, GamepadState};
use std::collections::HashMap;
use std::sync::{Arc, Mutex};

pub type RumbleSender = UnboundedSender<(Instant, Arc<Message>)>;

lazy_static::lazy_static! {
    static ref RUMBLE_SENDERS: Mutex<HashMap<i32, RumbleSender>> =
        Mutex::new(HashMap::new());
    static ref LATEST_GYRO: Mutex<HashMap<(i32, u8), GamepadGyro>> =
        Mutex::new(HashMap::new());
}

pub fn register_rumble_sender(conn_id: i32, tx: RumbleSender) {
    if let Ok(mut map) = RUMBLE_SENDERS.lock() {
        map.insert(conn_id, tx);
    }
}

pub fn emit_rumble(conn_id: i32, rumble: GamepadRumble) {
    let mut msg = Message::new();
    msg.special_fields
        .mut_unknown_fields()
        .add_length_delimited(
            solunar_transport::GAMEPAD_RUMBLE_FIELD,
            rumble.encode().to_vec(),
        );
    if let Ok(map) = RUMBLE_SENDERS.lock() {
        if let Some(tx) = map.get(&conn_id) {
            let _ = tx.send((Instant::now(), Arc::new(msg)));
        }
    }
}

pub fn submit_gyro(conn_id: i32, gyro: GamepadGyro) {
    if let Ok(mut map) = LATEST_GYRO.lock() {
        map.insert((conn_id, gyro.index & 0x03), gyro);
    }
}

#[cfg(target_os = "windows")]
mod win_vigem {
    use super::{emit_rumble, GamepadRumble, GamepadState};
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

    type PfnX360Notification = unsafe extern "system" fn(
        *mut c_void, // client
        *mut c_void, // target
        u8,          // large_motor
        u8,          // small_motor
        u8,          // led_number
        *mut c_void, // user_data
    );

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
    type PfnTargetX360RegisterNotification = unsafe extern "C" fn(
        *mut c_void,
        *mut c_void,
        PfnX360Notification,
        *mut c_void,
    ) -> u32;
    type PfnTargetX360UnregisterNotification = unsafe extern "C" fn(*mut c_void);

    struct RumbleContext {
        conn_id: i32,
        slot: u8,
    }

    unsafe extern "system" fn x360_rumble_callback(
        _client: *mut c_void,
        _target: *mut c_void,
        large_motor: u8,
        small_motor: u8,
        _led_number: u8,
        user_data: *mut c_void,
    ) {
        if user_data.is_null() {
            return;
        }
        let ctx = &*(user_data as *const RumbleContext);
        emit_rumble(
            ctx.conn_id,
            GamepadRumble {
                index: ctx.slot,
                flags: 0,
                large_motor,
                small_motor,
                duration_ms: 0,
                reserved: 0,
            },
        );
    }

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
        target_x360_register_notification: Option<PfnTargetX360RegisterNotification>,
        target_x360_unregister_notification: Option<PfnTargetX360UnregisterNotification>,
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
                    target_x360_register_notification: lib
                        .symbol("vigem_target_x360_register_notification")
                        .ok(),
                    target_x360_unregister_notification: lib
                        .symbol("vigem_target_x360_unregister_notification")
                        .ok(),
                    _lib: lib,
                })
            }
        }
    }

    struct TargetEntry {
        target: *mut c_void,
        rumble_ctx: *mut RumbleContext,
    }

    struct VigemManager {
        initialized: bool,
        api: Option<VigemApi>,
        client: *mut c_void,
        /// Key: (conn_id, pad_index 0..3) -> TargetEntry
        targets: HashMap<(i32, u8), TargetEntry>,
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
                log::info!("ViGEmBus connected: virtual XInput 360 gamepad passthrough + rumble active");
                self.client = client;
                self.api = Some(api);
                true
            }
        }

        fn remove_entry(api: &VigemApi, client: *mut c_void, entry: TargetEntry) {
            unsafe {
                if let Some(unreg) = api.target_x360_unregister_notification {
                    unreg(entry.target);
                }
                let _ = (api.target_remove)(client, entry.target);
                (api.target_free)(entry.target);
                if !entry.rumble_ctx.is_null() {
                    drop(Box::from_raw(entry.rumble_ctx));
                }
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
                if let Some(entry) = self.targets.remove(&key) {
                    Self::remove_entry(api, self.client, entry);
                    log::info!(
                        "Virtual X360 gamepad unplugged (conn={}, slot={})",
                        conn_id,
                        key.1
                    );
                }
                return;
            }

            let target = match self.targets.get(&key) {
                Some(entry) => entry.target,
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
                    let mut ctx_ptr = std::ptr::null_mut();
                    if let Some(reg) = api.target_x360_register_notification {
                        let ctx = Box::into_raw(Box::new(RumbleContext {
                            conn_id,
                            slot: key.1,
                        }));
                        let nrc = reg(self.client, t, x360_rumble_callback, ctx as *mut c_void);
                        if nrc == VIGEM_ERROR_NONE {
                            ctx_ptr = ctx;
                        } else {
                            drop(Box::from_raw(ctx));
                        }
                    }
                    self.targets.insert(
                        key,
                        TargetEntry {
                            target: t,
                            rumble_ctx: ctx_ptr,
                        },
                    );
                    log::info!(
                        "Virtual X360 gamepad plugged in (conn={}, slot={}, rumble={})",
                        conn_id,
                        key.1,
                        !ctx_ptr.is_null()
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
                if let Some(entry) = self.targets.remove(&k) {
                    Self::remove_entry(api, self.client, entry);
                }
            }
        }
    }

    impl Drop for VigemManager {
        fn drop(&mut self) {
            if let Some(api) = self.api.as_ref() {
                let client = self.client;
                for (_, entry) in self.targets.drain() {
                    Self::remove_entry(api, client, entry);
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
    if let Ok(mut map) = RUMBLE_SENDERS.lock() {
        map.remove(&conn_id);
    }
    if let Ok(mut map) = LATEST_GYRO.lock() {
        map.retain(|(id, _), _| *id != conn_id);
    }
    #[cfg(target_os = "windows")]
    win_vigem::release_session(conn_id);
    #[cfg(not(target_os = "windows"))]
    {
        let _ = conn_id;
    }
}
