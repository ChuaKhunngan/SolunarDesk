// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 SolunarDesk Contributors (ChuaKhunngan/SolunarDesk)

//! Zero-allocation C-ABI bindings for `ClientPhasePacer` (Solunar-Phase 2.0).
//!
//! Dynamically loaded via `GetProcAddress` on Windows (`solunar_win_pacer.cpp`)
//! and `dlsym(RTLD_DEFAULT, ...)` on macOS (`MainFlutterWindow.swift`).

use crate::split::{ClientFrameObservation, ClientPhaseFeedback, ClientPhasePacer};
use crate::types::{FpsMode, InputActivity, PipelineConstraints, ScenePolicy};

/// Scene policy enum values for C-ABI.
pub const SOLUNAR_PHASE_SCENE_OFFICE: u32 = 0;
pub const SOLUNAR_PHASE_SCENE_BALANCED: u32 = 1;
pub const SOLUNAR_PHASE_SCENE_EDITING: u32 = 2;
pub const SOLUNAR_PHASE_SCENE_GAMING: u32 = 3;

/// FPS mode enum values for C-ABI.
pub const SOLUNAR_PHASE_FPS_VFR: u32 = 0;
pub const SOLUNAR_PHASE_FPS_CFR: u32 = 1;

#[repr(C)]
#[derive(Clone, Copy, Debug)]
pub struct SolunarPhaseConfigC {
    /// 0=Office, 1=Balanced, 2=Editing, 3=Gaming
    pub scene_policy: u32,
    /// 0=VFR, 1=CFR
    pub fps_mode: u32,
    pub target_fps: f32,
    pub min_fps: f32,
    pub max_pacing_buffer_us: u32,
    pub width: u32,
    pub height: u32,
    pub is_10bit: u8,
    pub _pad: [u8; 3],
}

impl SolunarPhaseConfigC {
    fn to_rust(&self) -> (ScenePolicy, PipelineConstraints) {
        let scene = match self.scene_policy {
            SOLUNAR_PHASE_SCENE_OFFICE => ScenePolicy::Office,
            SOLUNAR_PHASE_SCENE_EDITING => ScenePolicy::Editing,
            SOLUNAR_PHASE_SCENE_GAMING => ScenePolicy::Gaming,
            _ => ScenePolicy::Balanced,
        };
        let fps_mode = if self.fps_mode == SOLUNAR_PHASE_FPS_VFR {
            FpsMode::Vfr
        } else {
            FpsMode::Cfr
        };
        let target_fps = if self.target_fps > 1.0 {
            self.target_fps.clamp(15.0, 480.0)
        } else {
            60.0
        };
        let min_fps = if self.min_fps > 1.0 {
            self.min_fps.clamp(5.0, target_fps)
        } else {
            24.0_f32.min(target_fps)
        };
        let constraints = PipelineConstraints {
            min_bitrate_kbps: 2_000,
            max_bitrate_kbps: 1_000_000,
            target_fps,
            min_fps,
            fps_mode,
            max_pacing_buffer_us: if self.max_pacing_buffer_us > 0 {
                self.max_pacing_buffer_us.clamp(2_000, 80_000)
            } else {
                45_000
            },
            width: if self.width > 0 { self.width } else { 1920 },
            height: if self.height > 0 { self.height } else { 1080 },
            is_10bit: self.is_10bit != 0,
        };
        (scene, constraints)
    }
}

#[repr(C)]
#[derive(Clone, Copy, Debug)]
pub struct SolunarPhaseClientObsC {
    pub capture_ts_us: u64,
    pub client_ready_ts_us: u64,
    pub decode_us: u32,
    pub render_us: u32,
    pub vsync_period_us: u32,
    pub vsync_phase_err_us: i32,
    pub input_event_count: u32,
    pub drag_velocity: f32,
    pub missed_vsync: u8,
    pub gamepad_active: u8,
    pub _pad: [u8; 2],
}

#[repr(C)]
#[derive(Clone, Copy, Debug)]
pub struct SolunarPhaseClientDecisionC {
    pub pacing_buffer_us: u32,
    pub max_display_delay: u32,
    pub interact_prob: f32,
    pub cvar_jitter_us: u32,
    /// 1 when `feedback_bytes` holds a fresh 22-byte 4Hz `ClientPhaseFeedback` payload.
    pub has_feedback: u8,
    pub feedback_bytes: [u8; ClientPhaseFeedback::WIRE_SIZE_BYTES],
    pub _pad: u8,
}

/// Allocates a new `ClientPhasePacer` on the heap and returns an opaque handle.
#[no_mangle]
pub extern "C" fn solunar_phase_pacer_new(
    cfg: *const SolunarPhaseConfigC,
) -> *mut ClientPhasePacer {
    let (scene, constraints) = if cfg.is_null() {
        (ScenePolicy::Balanced, PipelineConstraints::default())
    } else {
        unsafe { (*cfg).to_rust() }
    };
    Box::into_raw(Box::new(ClientPhasePacer::new(scene, constraints)))
}

/// Frees a `ClientPhasePacer` allocated by `solunar_phase_pacer_new`.
#[no_mangle]
pub extern "C" fn solunar_phase_pacer_free(ptr: *mut ClientPhasePacer) {
    if !ptr.is_null() {
        unsafe {
            drop(Box::from_raw(ptr));
        }
    }
}

/// Updates scene policy and constraints dynamically without resetting CVaR / clock filters.
/// Returns 0 on success, -1 on null pointer.
#[no_mangle]
pub extern "C" fn solunar_phase_pacer_update_config(
    ptr: *mut ClientPhasePacer,
    cfg: *const SolunarPhaseConfigC,
) -> i32 {
    if ptr.is_null() || cfg.is_null() {
        return -1;
    }
    let pacer = unsafe { &mut *ptr };
    let (scene, constraints) = unsafe { (*cfg).to_rust() };
    pacer.update_constraints(scene, constraints);
    0
}

/// Executes one zero-allocation convex pacing step on the client (~0.4 µs).
/// Returns 0 on success, -1 on null pointer.
#[no_mangle]
pub extern "C" fn solunar_phase_pacer_step(
    ptr: *mut ClientPhasePacer,
    obs: *const SolunarPhaseClientObsC,
    out: *mut SolunarPhaseClientDecisionC,
) -> i32 {
    if ptr.is_null() || obs.is_null() || out.is_null() {
        return -1;
    }
    let pacer = unsafe { &mut *ptr };
    let o = unsafe { &*obs };
    let rust_obs = ClientFrameObservation {
        capture_ts_us: o.capture_ts_us,
        client_ready_ts_us: o.client_ready_ts_us,
        decode_us: o.decode_us,
        render_us: o.render_us,
        vsync_period_us: o.vsync_period_us,
        vsync_phase_err_us: o.vsync_phase_err_us,
        missed_vsync: o.missed_vsync != 0,
        input: InputActivity {
            event_count: o.input_event_count,
            drag_velocity: o.drag_velocity,
            gamepad_active: o.gamepad_active != 0,
        },
    };
    let dec = pacer.step(&rust_obs);
    let (has_feedback, feedback_bytes) = match dec.feedback_to_send {
        Some(fb) => (1u8, fb.to_bytes()),
        None => (0u8, [0u8; ClientPhaseFeedback::WIRE_SIZE_BYTES]),
    };
    unsafe {
        *out = SolunarPhaseClientDecisionC {
            pacing_buffer_us: dec.pacing_buffer_us,
            max_display_delay: dec.max_display_delay,
            interact_prob: dec.interact_prob,
            cvar_jitter_us: dec.cvar_jitter_us,
            has_feedback,
            feedback_bytes,
            _pad: 0,
        };
    }
    0
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ffi_pacer_lifecycle_and_4hz_feedback_roundtrip() {
        let cfg = SolunarPhaseConfigC {
            scene_policy: SOLUNAR_PHASE_SCENE_BALANCED,
            fps_mode: SOLUNAR_PHASE_FPS_CFR,
            target_fps: 120.0,
            min_fps: 30.0,
            max_pacing_buffer_us: 30_000,
            width: 2560,
            height: 1600,
            is_10bit: 1,
            _pad: [0; 3],
        };
        let ptr = solunar_phase_pacer_new(&cfg);
        assert!(!ptr.is_null());

        let mut out = SolunarPhaseClientDecisionC {
            pacing_buffer_us: 0,
            max_display_delay: 0,
            interact_prob: 0.0,
            cvar_jitter_us: 0,
            has_feedback: 0,
            feedback_bytes: [0u8; 22],
            _pad: 0,
        };

        let obs = SolunarPhaseClientObsC {
            capture_ts_us: 1_000_000,
            client_ready_ts_us: 1_005_000,
            decode_us: 1_500,
            render_us: 800,
            vsync_period_us: 8_333,
            vsync_phase_err_us: 450,
            input_event_count: 2,
            drag_velocity: 0.5,
            missed_vsync: 0,
            gamepad_active: 0,
            _pad: [0; 2],
        };
        assert_eq!(solunar_phase_pacer_step(ptr, &obs, &mut out), 0);
        assert_eq!(out.has_feedback, 1);
        let fb = ClientPhaseFeedback::from_bytes(&out.feedback_bytes);
        assert_eq!(fb.feedback_seq, 1);
        assert_eq!(fb.vsync_period_us, 8_333);

        // Update config dynamically and verify null-pointer safety.
        assert_eq!(solunar_phase_pacer_update_config(ptr, &cfg), 0);
        assert_eq!(solunar_phase_pacer_step(std::ptr::null_mut(), &obs, &mut out), -1);

        solunar_phase_pacer_free(ptr);
    }
}
