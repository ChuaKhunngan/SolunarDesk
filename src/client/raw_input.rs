//! Ultra-low-latency fullscreen raw input C-ABI direct-to-Rust channel.
//!
//! When a remote desktop session is in fullscreen (macOS `NSEvent` local monitor
//! or Windows `WM_INPUT` raw mouse/keyboard), native platform code can bypass
//! Flutter's gesture/pointer/widget pipeline and push input events directly onto
//! the active control session's Priority-0 `LANE_INPUT` channel.

use base::message_proto::{ControlKey, KeyEvent, Message, MouseEvent};
use hbb_common::tokio::sync::mpsc::UnboundedSender;
use std::sync::{
    atomic::{AtomicBool, Ordering},
    Mutex,
};

use crate::client::Data;
use crate::input::{
    MOUSE_BUTTON_BACK, MOUSE_BUTTON_FORWARD, MOUSE_BUTTON_LEFT, MOUSE_BUTTON_RIGHT,
    MOUSE_BUTTON_WHEEL, MOUSE_TYPE_DOWN, MOUSE_TYPE_MOVE_RELATIVE, MOUSE_TYPE_UP, MOUSE_TYPE_WHEEL,
};

/// Modifier bitmask passed from macOS/Windows native raw input hooks.
pub const RAW_MOD_ALT: u32 = 1 << 0;
pub const RAW_MOD_CTRL: u32 = 1 << 1;
pub const RAW_MOD_SHIFT: u32 = 1 << 2;
pub const RAW_MOD_META: u32 = 1 << 3;

#[derive(Clone, Copy, Debug, Default)]
pub struct RawInputViewport {
    pub origin_x: i32,
    pub origin_y: i32,
    pub remote_w: i32,
    pub remote_h: i32,
}

struct ActiveRawSession {
    tx: UnboundedSender<Data>,
    viewport: RawInputViewport,
}

lazy_static::lazy_static! {
    static ref ACTIVE_RAW_SESSION: Mutex<Option<ActiveRawSession>> = Mutex::new(None);
}

static RAW_INPUT_ENABLED: AtomicBool = AtomicBool::new(false);

pub struct RawInputSessionGuard;

impl Drop for RawInputSessionGuard {
    fn drop(&mut self) {
        RAW_INPUT_ENABLED.store(false, Ordering::Release);
        if let Ok(mut guard) = ACTIVE_RAW_SESSION.lock() {
            *guard = None;
        }
    }
}

pub fn start_session(tx: UnboundedSender<Data>) -> RawInputSessionGuard {
    if let Ok(mut guard) = ACTIVE_RAW_SESSION.lock() {
        *guard = Some(ActiveRawSession {
            tx,
            viewport: RawInputViewport::default(),
        });
    }
    RawInputSessionGuard
}

#[inline]
fn attach_mouse_modifiers(evt: &mut MouseEvent, modifiers: u32) {
    if modifiers & RAW_MOD_ALT != 0 {
        evt.modifiers.push(ControlKey::Alt.into());
    }
    if modifiers & RAW_MOD_SHIFT != 0 {
        evt.modifiers.push(ControlKey::Shift.into());
    }
    if modifiers & RAW_MOD_CTRL != 0 {
        evt.modifiers.push(ControlKey::Control.into());
    }
    if modifiers & RAW_MOD_META != 0 {
        evt.modifiers.push(ControlKey::Meta.into());
    }
}

#[inline]
fn button_to_mask(button: u32) -> i32 {
    let b = match button {
        1 => MOUSE_BUTTON_LEFT,
        2 => MOUSE_BUTTON_RIGHT,
        3 => MOUSE_BUTTON_WHEEL,
        4 => MOUSE_BUTTON_BACK,
        5 => MOUSE_BUTTON_FORWARD,
        _ => 0,
    };
    b << 3
}

#[inline]
fn send_mouse_event(mask: i32, x: i32, y: i32, modifiers: u32) -> bool {
    if !RAW_INPUT_ENABLED.load(Ordering::Acquire) {
        return false;
    }
    let mut evt = MouseEvent {
        mask,
        x,
        y,
        ..Default::default()
    };
    attach_mouse_modifiers(&mut evt, modifiers);
    let mut msg = Message::new();
    msg.set_mouse_event(evt);
    if let Ok(guard) = ACTIVE_RAW_SESSION.lock() {
        if let Some(sess) = guard.as_ref() {
            return sess.tx.send(Data::Message(msg)).is_ok();
        }
    }
    false
}

/// Enables/disables the direct-to-Rust raw fullscreen input channel and updates
/// the current remote display origin/dimensions for coordinate clamping.
#[no_mangle]
pub extern "C" fn solunar_raw_input_configure(
    enabled: i32,
    origin_x: i32,
    origin_y: i32,
    remote_w: i32,
    remote_h: i32,
) {
    let active = enabled != 0 && remote_w > 0 && remote_h > 0;
    if let Ok(mut guard) = ACTIVE_RAW_SESSION.lock() {
        if let Some(sess) = guard.as_mut() {
            sess.viewport = RawInputViewport {
                origin_x,
                origin_y,
                remote_w,
                remote_h,
            };
        }
    }
    RAW_INPUT_ENABLED.store(active, Ordering::Release);
}

/// Sends an absolute mouse move directly into Priority-0 `LANE_INPUT`.
#[no_mangle]
pub extern "C" fn solunar_raw_mouse_move(x: i32, y: i32, modifiers: u32) -> i32 {
    if send_mouse_event(0, x, y, modifiers) {
        1
    } else {
        0
    }
}

/// Sends a relative mouse delta (used in FPS/gaming mouse-lock mode) directly into `LANE_INPUT`.
#[no_mangle]
pub extern "C" fn solunar_raw_mouse_move_relative(dx: i32, dy: i32, modifiers: u32) -> i32 {
    if send_mouse_event(MOUSE_TYPE_MOVE_RELATIVE, dx, dy, modifiers) {
        1
    } else {
        0
    }
}

/// Sends a mouse button down/up event directly into `LANE_INPUT`.
/// `button`: 1=left, 2=right, 3=middle/wheel, 4=back, 5=forward.
#[no_mangle]
pub extern "C" fn solunar_raw_mouse_button(
    button: u32,
    down: i32,
    x: i32,
    y: i32,
    modifiers: u32,
) -> i32 {
    let base = if down != 0 {
        MOUSE_TYPE_DOWN
    } else {
        MOUSE_TYPE_UP
    };
    let mask = base | button_to_mask(button);
    if send_mouse_event(mask, x, y, modifiers) {
        1
    } else {
        0
    }
}

/// Sends a mouse wheel delta directly into `LANE_INPUT`.
#[no_mangle]
pub extern "C" fn solunar_raw_mouse_wheel(dx: i32, dy: i32, modifiers: u32) -> i32 {
    if send_mouse_event(MOUSE_TYPE_WHEEL, dx, dy, modifiers) {
        1
    } else {
        0
    }
}

/// Sends a raw keyboard event (`chr` Unicode scalar / ASCII code) directly into `LANE_INPUT`.
#[no_mangle]
pub extern "C" fn solunar_raw_key_event(chr: u32, down: i32, modifiers: u32) -> i32 {
    if !RAW_INPUT_ENABLED.load(Ordering::Acquire) || chr == 0 {
        return 0;
    }
    let mut ke = KeyEvent {
        down: down != 0,
        press: false,
        ..Default::default()
    };
    ke.set_chr(chr);
    if modifiers & RAW_MOD_ALT != 0 {
        ke.modifiers.push(ControlKey::Alt.into());
    }
    if modifiers & RAW_MOD_SHIFT != 0 {
        ke.modifiers.push(ControlKey::Shift.into());
    }
    if modifiers & RAW_MOD_CTRL != 0 {
        ke.modifiers.push(ControlKey::Control.into());
    }
    if modifiers & RAW_MOD_META != 0 {
        ke.modifiers.push(ControlKey::Meta.into());
    }
    let mut msg = Message::new();
    msg.set_key_event(ke);
    if let Ok(guard) = ACTIVE_RAW_SESSION.lock() {
        if let Some(sess) = guard.as_ref() {
            return if sess.tx.send(Data::Message(msg)).is_ok() {
                1
            } else {
                0
            };
        }
    }
    0
}

#[cfg(test)]
mod tests {
    use super::*;
    use hbb_common::tokio::sync::mpsc::unbounded_channel;

    #[test]
    fn raw_input_mouse_and_button_dispatch() {
        let (tx, mut rx) = unbounded_channel();
        let _guard = start_session(tx);
        solunar_raw_input_configure(1, 0, 0, 3840, 2160);

        assert_eq!(solunar_raw_mouse_move(1920, 1080, RAW_MOD_SHIFT), 1);
        assert_eq!(solunar_raw_mouse_button(1, 1, 1920, 1080, 0), 1);
        assert_eq!(solunar_raw_mouse_move_relative(12, -8, RAW_MOD_CTRL), 1);
        assert_eq!(solunar_raw_mouse_wheel(0, -120, 0), 1);

        let mut received = 0;
        while let Ok(Data::Message(msg)) = rx.try_recv() {
            assert!(msg.has_mouse_event());
            received += 1;
        }
        assert_eq!(received, 4);

        solunar_raw_input_configure(0, 0, 0, 0, 0);
        assert_eq!(solunar_raw_mouse_move(10, 10, 0), 0);
    }
}
