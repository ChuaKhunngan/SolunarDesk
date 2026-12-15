//! Viewer-side gamepad polling & Priority-0 `LANE_INPUT` forwarding.
//!
//! - On Windows: dynamically loads `xinput1_4.dll` (fallback `xinput1_3.dll` /
//!   `xinput9_1_0.dll`) and polls XInput slots 0..3 at 125Hz with delta
//!   compression (sends only when state changes).
//! - On macOS: `MainFlutterWindow.swift` polls Apple `GameController.framework`
//!   (DualSense, DualShock 4, Xbox, Switch Pro) and invokes
//!   `solunar_push_gamepad_state`, which forwards directly into the active
//!   control session's `LANE_INPUT`.

use base::message_proto::Message;
use hbb_common::tokio::sync::mpsc::UnboundedSender;
use solunar_transport::gamepad::{GamepadState, FLAG_CONNECTED, GAMEPAD_PACKET_LEN};
use std::sync::{
    atomic::{AtomicBool, Ordering},
    Arc, Mutex,
};

use crate::client::Data;

lazy_static::lazy_static! {
    static ref ACTIVE_GAMEPAD_TX: Mutex<Option<UnboundedSender<Data>>> = Mutex::new(None);
}

fn build_gamepad_message(state: GamepadState) -> Message {
    let mut msg = Message::new();
    msg.special_fields
        .mut_unknown_fields()
        .add_length_delimited(
            solunar_transport::GAMEPAD_STATE_FIELD,
            state.encode().to_vec(),
        );
    msg
}

/// C-ABI entry point invoked by macOS `GameController.framework` poller
/// (`MainFlutterWindow.swift`) to push a 16-byte `GamepadState` payload onto
/// Priority-0 `LANE_INPUT` of the active remote control session.
#[no_mangle]
pub extern "C" fn solunar_push_gamepad_state(ptr: *const u8, len: usize) {
    if ptr.is_null() || len != GAMEPAD_PACKET_LEN {
        return;
    }
    let slice = unsafe { std::slice::from_raw_parts(ptr, len) };
    let Some(state) = GamepadState::decode(slice) else {
        return;
    };
    if let Ok(guard) = ACTIVE_GAMEPAD_TX.lock() {
        if let Some(tx) = guard.as_ref() {
            let _ = tx.send(Data::Message(build_gamepad_message(state)));
        }
    }
}

pub struct GamepadPollerGuard {
    stop: Arc<AtomicBool>,
}

impl Drop for GamepadPollerGuard {
    fn drop(&mut self) {
        self.stop.store(true, Ordering::Relaxed);
        if let Ok(mut guard) = ACTIVE_GAMEPAD_TX.lock() {
            *guard = None;
        }
    }
}

pub fn start_poller(tx: UnboundedSender<Data>) -> GamepadPollerGuard {
    if let Ok(mut guard) = ACTIVE_GAMEPAD_TX.lock() {
        *guard = Some(tx.clone());
    }
    let stop = Arc::new(AtomicBool::new(false));
    #[cfg(target_os = "windows")]
    {
        let stop_c = stop.clone();
        std::thread::Builder::new()
            .name("solunar-xinput".into())
            .spawn(move || win_xinput_loop(tx, stop_c))
            .ok();
    }
    GamepadPollerGuard { stop }
}

#[cfg(target_os = "windows")]
fn win_xinput_loop(tx: UnboundedSender<Data>, stop: Arc<AtomicBool>) {
    #[repr(C)]
    #[derive(Clone, Copy, Default)]
    struct XinputGamepad {
        w_buttons: u16,
        b_left_trigger: u8,
        b_right_trigger: u8,
        s_thumb_lx: i16,
        s_thumb_ly: i16,
        s_thumb_rx: i16,
        s_thumb_ry: i16,
    }

    #[repr(C)]
    #[derive(Clone, Copy, Default)]
    struct XinputState {
        dw_packet_number: u32,
        gamepad: XinputGamepad,
    }

    type PfnXInputGetState = unsafe extern "system" fn(u32, *mut XinputState) -> u32;

    let lib = ["xinput1_4.dll", "xinput1_3.dll", "xinput9_1_0.dll"]
        .iter()
        .find_map(|name| hbb_common::dlopen::raw::Library::open(name).ok());
    let Some(lib) = lib else {
        return;
    };
    let Ok(xinput_get_state): Result<PfnXInputGetState, _> =
        (unsafe { lib.symbol("XInputGetState") })
    else {
        return;
    };

    let mut last_states = [GamepadState::default(); 4];
    let mut was_connected = [false; 4];

    while !stop.load(Ordering::Relaxed) {
        for slot in 0..4u32 {
            let mut raw = XinputState::default();
            let rc = unsafe { xinput_get_state(slot, &mut raw) };
            let idx = slot as usize;
            if rc == 0 {
                let state = GamepadState {
                    index: slot as u8,
                    flags: FLAG_CONNECTED,
                    buttons: raw.gamepad.w_buttons,
                    left_trigger: raw.gamepad.b_left_trigger,
                    right_trigger: raw.gamepad.b_right_trigger,
                    thumb_lx: raw.gamepad.s_thumb_lx,
                    thumb_ly: raw.gamepad.s_thumb_ly,
                    thumb_rx: raw.gamepad.s_thumb_rx,
                    thumb_ry: raw.gamepad.s_thumb_ry,
                    reserved: 0,
                };
                if !was_connected[idx] || state != last_states[idx] {
                    was_connected[idx] = true;
                    last_states[idx] = state;
                    if tx.send(Data::Message(build_gamepad_message(state))).is_err() {
                        return;
                    }
                }
            } else if was_connected[idx] {
                was_connected[idx] = false;
                let disconnected = GamepadState {
                    index: slot as u8,
                    flags: 0,
                    ..Default::default()
                };
                last_states[idx] = disconnected;
                if tx
                    .send(Data::Message(build_gamepad_message(disconnected)))
                    .is_err()
                {
                    return;
                }
            }
        }
        std::thread::sleep(std::time::Duration::from_millis(8)); // 125Hz polling
    }
}
