// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 SolunarDesk Contributors (ChuaKhunngan/SolunarDesk)

//! Continuous Intent Simplex & Human Visual System (HVS) Psychophysical Masking Engine.
//!
//! Combines:
//! 1. ScenePolicy prior (`Office`, `Balanced`, `Editing`, `Gaming`)
//! 2. Continuous real-time intent simplex `(interact, media, static_view)` with
//!    asymmetric attack/release smoothing (fast attack on input < 40ms, gentle release ~2s)
//! 3. HVS motion & scene-cut spatial masking factor `M_k in [0, 1]` (~120ms recovery)
//!    so violent motion can borrow invisible spatial precision to protect zero-judder cadence.

use crate::types::{FrameObservation, IntentSimplex, PerceptualWeights, PipelineConstraints, ScenePolicy};

/// Tracks live user intent and HVS perceptual masking continuously across frames.
#[derive(Clone, Debug)]
pub struct IntentAndHvsEngine {
    /// Exponentially filtered interaction probability in [0, 1].
    interact_env: f32,
    /// Exponentially filtered sustained media-motion score in [0, 1].
    media_motion_env: f32,
    /// Current HVS spatial-temporal masking factor M_k in [0, 1].
    hvs_masking: f32,
    /// Previous normalized complexity for scene-cut / whip-pan derivative detection.
    prev_complexity: f32,
    /// Smoothed normalized complexity in [0, 1].
    complexity_ewma: f32,
    /// Time elapsed since last user input (seconds).
    idle_secs: f32,
    /// Current normalized intent simplex.
    intent: IntentSimplex,
}

impl Default for IntentAndHvsEngine {
    fn default() -> Self {
        Self {
            interact_env: 0.5,
            media_motion_env: 0.0,
            hvs_masking: 0.0,
            prev_complexity: 0.0,
            complexity_ewma: 0.2,
            idle_secs: 0.0,
            intent: IntentSimplex::default(),
        }
    }
}

impl IntentAndHvsEngine {
    /// Compute dimensionless frame complexity in `[0.0, 1.0]`.
    /// Uses hardware `SATD` when available (NVIDIA NVENC / AMD AMF), and transparently
    /// falls back to normalized `frame_bytes / nominal_budget` for backends without SATD (Intel oneVPL).
    pub fn normalized_complexity(
        obs: &FrameObservation,
        constraints: &PipelineConstraints,
        current_bitrate_kbps: u32,
    ) -> f32 {
        let pixels = (constraints.width.max(640) as f32) * (constraints.height.max(360) as f32);
        if obs.frame_satd > 0 {
            // Typical 2560x1600 (~4.1M px) SATD ranges from ~50k (static) to ~12M (violent pan).
            let satd_per_px = obs.frame_satd as f32 / pixels;
            // Smooth saturating map: 0.02 -> ~0.05 (static), 0.5 -> ~0.45 (movie), 2.5+ -> ~0.95 (violent)
            return (satd_per_px / (satd_per_px + 0.65)).clamp(0.0, 1.0);
        }
        // Complexity proxy when SATD == 0 (e.g., Intel oneVPL):
        // Compare actual encoded bytes against nominal per-frame budget at current bitrate.
        let fps = constraints.target_fps.max(15.0);
        let nominal_bytes = ((current_bitrate_kbps.max(2_000) as f32) * 125.0 / fps).max(2_000.0);
        let ratio = obs.frame_bytes as f32 / nominal_bytes;
        // Static screens emit ~0.05..0.2x budget; movie ~0.7..1.3x; violent motion / scene cut >= 2.0x.
        ((ratio - 0.10) / 1.90).clamp(0.0, 1.0)
    }

    /// Update intent simplex, HVS masking, and synthesize convex perceptual weights.
    pub fn update(
        &mut self,
        obs: &FrameObservation,
        constraints: &PipelineConstraints,
        scene: ScenePolicy,
        dt_s: f32,
        current_bitrate_kbps: u32,
    ) -> (IntentSimplex, f32, PerceptualWeights) {
        let dt = dt_s.clamp(0.001, 0.25);
        let complexity = Self::normalized_complexity(obs, constraints, current_bitrate_kbps);
        let complexity_jump = (complexity - self.prev_complexity).max(0.0);
        self.prev_complexity = complexity;
        self.complexity_ewma = self.complexity_ewma * 0.90 + complexity * 0.10;

        // 1. Asymmetric interaction tracker:
        //    - Fast attack (tau ~ 25ms): instant hand-eye responsiveness when user touches mouse/keys/gamepad.
        //    - Gentle release (tau ~ 1.8s): smooth, invisible transition into media/static mode when hands off.
        let has_input = obs.input.event_count > 0 || obs.input.gamepad_active;
        if has_input {
            self.idle_secs = 0.0;
            let attack_alpha = 1.0 - (-dt / 0.025).exp();
            let strength = if obs.input.gamepad_active || obs.input.drag_velocity > 0.25 || obs.input.event_count >= 2 {
                1.0
            } else {
                0.85
            };
            self.interact_env += (strength - self.interact_env) * attack_alpha;
        } else {
            self.idle_secs = (self.idle_secs + dt).min(60.0);
            // Hold brief 250ms grace window (between keystrokes / micro-pauses) before releasing.
            if self.idle_secs > 0.25 {
                let release_alpha = 1.0 - (-dt / 1.80).exp();
                self.interact_env *= 1.0 - release_alpha;
            }
        }
        self.interact_env = self.interact_env.clamp(0.0, 1.0);

        // 2. Media motion continuity score:
        //    Video playback produces sustained moderate-to-high frame complexity (~0.25..0.95)
        //    without needing constant input. Static code/doc reading stays < 0.12.
        let instant_media = ((complexity - 0.14) / 0.36).clamp(0.0, 1.0);
        let media_tau = if instant_media > self.media_motion_env { 0.60 } else { 1.20 };
        let media_alpha = 1.0 - (-dt / media_tau).exp();
        self.media_motion_env += (instant_media - self.media_motion_env) * media_alpha;
        self.media_motion_env = self.media_motion_env.clamp(0.0, 1.0);

        // 3. Build normalized continuous intent simplex (sums strictly to 1.0).
        let interact = self.interact_env;
        let remainder = (1.0 - interact).max(0.0);
        let media = remainder * self.media_motion_env;
        let static_view = (remainder - media).max(0.0);
        self.intent = IntentSimplex {
            interact,
            media,
            static_view,
        };

        // 4. HVS visual masking factor M_k in [0, 1]:
        //    Triggered by violent motion (high complexity), sudden scene cut (complexity_jump),
        //    or fast window drag. Decays over ~130ms (matching human post-saccadic visual recovery)
        //    so sharpness snaps back before the eye focuses on the resting frame.
        let motion_impulse = ((complexity - 0.55) / 0.45).clamp(0.0, 1.0);
        let cut_impulse = (complexity_jump * 2.2).clamp(0.0, 1.0);
        let drag_impulse = (obs.input.drag_velocity * 0.85).clamp(0.0, 1.0);
        let target_mask = motion_impulse.max(cut_impulse).max(drag_impulse);
        let mask_tau = if target_mask > self.hvs_masking { 0.018 } else { 0.130 };
        let mask_alpha = 1.0 - (-dt / mask_tau).exp();
        self.hvs_masking += (target_mask - self.hvs_masking) * mask_alpha;
        self.hvs_masking = self.hvs_masking.clamp(0.0, 1.0);

        // 5. Synthesize convex perceptual weights from ScenePolicy prior x IntentSimplex x HVS masking.
        let weights = Self::synthesize_weights(scene, self.intent, self.hvs_masking);
        (self.intent, self.hvs_masking, weights)
    }

    fn synthesize_weights(
        scene: ScenePolicy,
        pi: IntentSimplex,
        hvs_mask: f32,
    ) -> PerceptualWeights {
        // Basis weight vectors for the 3 pure behavioral regimes:
        // (w_L, w_J, w_Q, w_dQ, w_C, w_tail)
        // - Interact: latency dominates; minor color precision can yield.
        let w_int = [6.5_f32, 2.5, 1.2, 0.8, 0.5, 4.5];
        // - Media (watching movie): frame cadence continuity + color/tonal fidelity dominate; latency relaxes!
        let w_med = [0.45_f32, 8.5, 2.8, 3.0, 4.5, 9.5];
        // - Static (reading code / retouching): sharpness, color accuracy, zero QP breathing dominate.
        let w_sta = [1.8_f32, 2.0, 5.5, 4.5, 4.8, 3.0];

        // Convex combination over the intent simplex.
        let mut w = [0.0_f32; 6];
        for i in 0..6 {
            w[i] = pi.interact * w_int[i] + pi.media * w_med[i] + pi.static_view * w_sta[i];
        }

        // ScenePolicy prior multipliers (modulate without breaking convexity or intent sensitivity).
        let prior = match scene {
            ScenePolicy::Gaming => [1.75_f32, 1.35, 0.75, 0.70, 0.60, 1.40],
            ScenePolicy::Editing => [0.85, 1.00, 1.65, 1.50, 1.85, 1.15],
            ScenePolicy::Office => [1.15, 0.90, 1.45, 1.35, 1.20, 1.00],
            ScenePolicy::Balanced => [1.00, 1.00, 1.00, 1.00, 1.00, 1.00],
        };
        for i in 0..6 {
            w[i] *= prior[i];
        }

        // HVS visual masking modulation:
        // During violent motion / scene cuts (hvs_mask -> 1), spatial detail & color-precision
        // weights gracefully yield (up to -55% / -60%), while judder & tail-risk weights rise
        // (+40% / +50%) so the optimizer protects VSync continuity over invisible spatial detail.
        let spatial_atten = 1.0 - 0.55 * hvs_mask;
        let color_atten = 1.0 - 0.60 * hvs_mask;
        let temporal_boost = 1.0 + 0.45 * hvs_mask;

        PerceptualWeights {
            w_latency: w[0].max(0.1),
            w_judder: (w[1] * temporal_boost).max(0.1),
            w_sharpness: (w[2] * spatial_atten).max(0.1),
            w_smooth_q: (w[3] * (1.0 - 0.35 * hvs_mask)).max(0.1),
            w_color: (w[4] * color_atten).max(0.1),
            w_tail: (w[5] * temporal_boost).max(0.1),
        }
    }

    pub fn intent(&self) -> IntentSimplex {
        self.intent
    }

    pub fn hvs_masking(&self) -> f32 {
        self.hvs_masking
    }

    pub fn complexity_ewma(&self) -> f32 {
        self.complexity_ewma
    }
}
