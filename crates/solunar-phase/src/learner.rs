// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 SolunarDesk Contributors (ChuaKhunngan/SolunarDesk)

//! Session-Scoped Online Link Learner (`SessionLinkLearner`).
//!
//! Bridges the missing medium time-scale (seconds to minutes) between:
//! - Long-term user intent (scene policy, resolution/FPS/bitrate ceilings), and
//! - Fast 60Hz memoryless convex optimization (`HostPhaseController::solve_bitrate_convex`).
//!
//! All internal states are continuous bounded floats evolving via frame-rate-invariant
//! exponential dynamics (`exp(-dt / tau)`) with zero hard-step counters and zero heap
//! allocations. Owned by `HostPhaseController` and destroyed automatically on disconnect.

/// Per-solve observation fed into `SessionLinkLearner`.
#[derive(Clone, Copy, Debug)]
pub struct LinkLearnerInput {
    pub dt_s: f32,
    pub prev_bitrate_kbps: f32,
    pub slnp_target_kbps: u32,
    pub prev_slnp_target_kbps: u32,
    pub q_cur_ms: f32,
    pub loss_frac: f32,
    pub client_cvar_jitter_ms: f32,
    pub has_fresh_client_feedback: bool,
    pub min_bitrate_kbps: f32,
}

/// Continuous trust region produced by `SessionLinkLearner` for the 60Hz convex solver.
#[derive(Clone, Copy, Debug)]
pub struct LinkTrustRegion {
    /// Continuous link headroom factor in `[0.82, 1.00]`.
    pub headroom_cap: f32,
    /// Optional multiplicative upward bitrate slew cap per second (`None` on clean LAN/Wi-Fi so
    /// cold-start ramp and post-AWDL rebound are unthrottled; `Some(rate)` down to `0.08` = +8%/s
    /// on persistently congested weak Wi-Fi). Never restricts downward drops.
    pub max_up_rate_per_sec: Option<f32>,
    /// Optional soft trust-region ceiling derived from learned physical congestion wall.
    pub trust_ceiling_kbps: Option<f32>,
    /// Current continuous air-interface instability index in `[0.0, 1.0]`.
    pub instability: f32,
    /// Current confidence in learned physical wall in `[0.0, 1.0]`.
    pub wall_confidence: f32,
}

#[derive(Clone, Debug)]
pub struct SessionLinkLearner {
    wall_kbps: f32,
    wall_confidence: f32,
    sustained_cong: f32,
    instability: f32,
    jitter_ewma_ms: f32,
    regime_clean_score: f32,
}

impl Default for SessionLinkLearner {
    fn default() -> Self {
        Self::new()
    }
}

impl SessionLinkLearner {
    pub fn new() -> Self {
        Self {
            wall_kbps: 0.0,
            wall_confidence: 0.0,
            sustained_cong: 0.0,
            instability: 0.0,
            jitter_ewma_ms: 0.0,
            regime_clean_score: 0.0,
        }
    }

    pub fn wall_kbps(&self) -> f32 {
        self.wall_kbps
    }

    pub fn wall_confidence(&self) -> f32 {
        self.wall_confidence
    }

    pub fn instability(&self) -> f32 {
        self.instability
    }

    /// Updates online channel identification state and emits the current continuous trust region.
    pub fn observe(&mut self, inp: &LinkLearnerInput) -> LinkTrustRegion {
        let dt_s = inp.dt_s.clamp(0.0015, 0.50);

        // 1. Continuous Client 4Hz tail-jitter tracking.
        //    Strong 120Hz Wi-Fi + macOS AWDL routinely produces 12-18ms CVaR_95 tail jitter
        //    even at 0 queue / 0 loss, so only treat >18ms as excess weak-air stress.
        let jitter_stress = if inp.has_fresh_client_feedback {
            let sample = inp.client_cvar_jitter_ms.clamp(0.0, 150.0);
            let tau_j = if sample > self.jitter_ewma_ms { 0.50 } else { 1.60 };
            let a_j = 1.0 - (-dt_s / tau_j).exp();
            self.jitter_ewma_ms += a_j * (sample - self.jitter_ewma_ms);
            ((self.jitter_ewma_ms - 18.0) / 32.0).clamp(0.0, 1.0)
        } else {
            self.jitter_ewma_ms *= (-dt_s / 3.0).exp();
            0.0
        };

        // 2. Instantaneous congestion severity in [0.0, 1.0] -> continuous sustained congestion.
        //    Isolated 35-250ms AWDL off-channel scans are handled by the 60Hz fast loop's instant
        //    downward drop, while `sustained_cong` (tau_up=0.70s, tau_dn=0.45s) ensures only
        //    persistent or recurring weak-link congestion latches a medium-term physical wall.
        let slnp_drop_frac = if inp.slnp_target_kbps > 0
            && inp.prev_slnp_target_kbps > 0
            && inp.slnp_target_kbps < inp.prev_slnp_target_kbps
        {
            (inp.prev_slnp_target_kbps - inp.slnp_target_kbps) as f32
                / inp.prev_slnp_target_kbps as f32
        } else {
            0.0
        };
        let q_sev = ((inp.q_cur_ms - 5.0) / 15.0).clamp(0.0, 1.0);
        let loss_sev = ((inp.loss_frac - 0.003) / 0.025).clamp(0.0, 1.0);
        let drop_sev = ((slnp_drop_frac - 0.05) / 0.20).clamp(0.0, 1.0);
        let congestion_sev = q_sev.max(loss_sev).max(drop_sev);

        let tau_sc = if congestion_sev > self.sustained_cong {
            0.55
        } else {
            1.40
        };
        let a_sc = 1.0 - (-dt_s / tau_sc).exp();
        self.sustained_cong =
            (self.sustained_cong + a_sc * (congestion_sev - self.sustained_cong)).clamp(0.0, 1.0);

        // 3. Online wall envelope + continuous forgetting + regime-shift detector.
        //    Only update the physical congestion wall while instantaneous congestion is
        //    actively present (`congestion_sev > 0.15`), never during clean coast-down
        //    after switching to a strong link.
        if self.sustained_cong > 0.35 && congestion_sev > 0.15 {
            let eff_sev = ((self.sustained_cong - 0.35) / 0.65).clamp(0.0, 1.0);
            // Anchor candidate_wall strictly to the exogenous physical link observation
            // (`slnp_target_kbps`) rather than feeding the controller's own output
            // (`prev_bitrate_kbps`) back into the wall estimate. Feeding `prev_bitrate_kbps * 0.90`
            // recursively into `wall_kbps` creates an unstable positive-feedback ratchet
            // (dW/dt = -(1 - alpha*beta)/tau * W) that drives bitrate down to min_bitrate_kbps
            // even on a healthy 800 Mbps link.
            let candidate_wall = if inp.slnp_target_kbps > 0 {
                (inp.slnp_target_kbps as f32) * 0.90
            } else {
                inp.prev_bitrate_kbps
            }
            .max(inp.min_bitrate_kbps);

            if self.wall_kbps <= 0.0 || self.wall_confidence < 0.05 {
                self.wall_kbps = candidate_wall;
            } else if candidate_wall < self.wall_kbps {
                let tau_w = 0.50 / eff_sev.max(0.25);
                let a = 1.0 - (-dt_s / tau_w).exp();
                self.wall_kbps += a * (candidate_wall - self.wall_kbps);
            } else {
                // Failed probe at a higher rate: keep wall close to the safe working point.
                let a = 1.0 - (-dt_s / 1.50).exp();
                self.wall_kbps += a * (candidate_wall - self.wall_kbps);
            }

            let tau_conf = 0.75 / eff_sev.max(0.25);
            let a_conf = 1.0 - (-dt_s / tau_conf).exp();
            let target_conf = (0.55 + 0.45 * eff_sev).clamp(0.0, 1.0);
            if target_conf > self.wall_confidence {
                self.wall_confidence =
                    (self.wall_confidence + a_conf * (target_conf - self.wall_confidence))
                        .clamp(0.0, 1.0);
            } else {
                // Repeated sustained congestion reinforces confidence smoothly toward 1.0.
                self.wall_confidence =
                    (self.wall_confidence + a_conf * 0.5 * (1.0 - self.wall_confidence))
                        .clamp(0.0, 1.0);
            }

            // Sustained congestion invalidates any pending strong-link regime shift.
            self.regime_clean_score *= (-dt_s / 0.25).exp();
        } else if congestion_sev <= 0.05 {
            // Orthogonal strong-link evidence: clean uncongested queue/loss + SLNP headroom above
            // old wall, with only a bounded discount for extreme weak-air jitter so normal strong
            // Wi-Fi AWDL tail jitter never deadlocks recovery.
            let jitter_discount = (1.0 - 0.55 * jitter_stress).clamp(0.45, 1.0);
            let slnp_headway = if inp.slnp_target_kbps > 0 && self.wall_kbps > 0.0 {
                ((inp.slnp_target_kbps as f32 / self.wall_kbps) - 1.20).clamp(0.0, 2.5) / 2.5
            } else {
                0.0
            };
            let wall_cleared = if self.wall_kbps > 0.0 && inp.prev_bitrate_kbps >= self.wall_kbps * 0.95 {
                ((inp.prev_bitrate_kbps / self.wall_kbps) - 0.95).clamp(0.0, 0.25) / 0.25
            } else {
                0.0
            };
            let clean_quality = jitter_discount * (0.40 + 0.60 * slnp_headway.max(wall_cleared));
            let tau_clean = if clean_quality > self.regime_clean_score {
                2.0
            } else {
                1.2
            };
            let a_clean = 1.0 - (-dt_s / tau_clean).exp();
            self.regime_clean_score =
                (self.regime_clean_score + a_clean * (clean_quality - self.regime_clean_score))
                    .clamp(0.0, 1.0);

            // Continuous exponential forgetting: slow (~20s) on noisy weak Wi-Fi so 1-2s flickers
            // are ignored, accelerating smoothly to ~1.8s on confirmed strong-link regime shift.
            let s2 = self.regime_clean_score * self.regime_clean_score;
            let tau_forget = (20.0 * (1.0 - 0.91 * s2)).max(1.8);
            self.wall_confidence *= (-dt_s / tau_forget).exp();
            if self.wall_confidence < 0.02 {
                self.wall_confidence = 0.0;
                self.wall_kbps = 0.0;
            } else if inp.prev_bitrate_kbps >= self.wall_kbps * 0.92 && jitter_stress < 0.60 {
                // Clean operation near or above old wall gently lifts the learned safe envelope.
                let a_lift = 1.0 - (-dt_s / 2.5).exp();
                let lift_target = inp.prev_bitrate_kbps.max(self.wall_kbps * 1.06);
                self.wall_kbps += a_lift * (lift_target - self.wall_kbps);
            }
        }

        // 4. Continuous instability index.
        //    Pure AWDL air jitter without a learned bandwidth wall (`wall_confidence ~ 0`) must
        //    never independently throttle strong Wi-Fi; it only reinforces instability on links
        //    that have demonstrated sustained physical congestion.
        let raw_instab = self
            .sustained_cong
            .max(jitter_stress * 0.65 * self.wall_confidence);
        let tau_instab = if raw_instab > self.instability {
            0.40
        } else if self.wall_confidence < 0.05 {
            1.2
        } else {
            (6.0 - 4.4 * self.regime_clean_score).clamp(1.6, 6.0)
        };
        let a_instab = 1.0 - (-dt_s / tau_instab).exp();
        self.instability =
            (self.instability + a_instab * (raw_instab - self.instability)).clamp(0.0, 1.0);

        // 5. Emit continuous trust region for the 60Hz convex solver.
        let risk = (self.wall_confidence * 0.70 + self.instability * 0.85).clamp(0.0, 1.0);
        let headroom_cap = (1.00 - 0.18 * risk).clamp(0.82, 1.00);
        let max_up_rate_per_sec = if risk < 0.22 && self.wall_confidence < 0.05 {
            None
        } else {
            let t = ((risk - 0.12) / 0.88).clamp(0.0, 1.0);
            Some(2.5 * (0.032_f32).powf(t))
        };
        let trust_ceiling_kbps = if self.wall_kbps > 0.0 && self.wall_confidence > 0.10 {
            let s2 = self.regime_clean_score * self.regime_clean_score;
            let conf_relax = (1.0 / self.wall_confidence.max(0.10)).powf(0.45);
            let probe_factor = (1.0 + 0.06 * (1.0 - self.wall_confidence) + 0.65 * s2) * conf_relax;
            Some((self.wall_kbps * probe_factor).max(inp.min_bitrate_kbps))
        } else {
            None
        };

        LinkTrustRegion {
            headroom_cap,
            max_up_rate_per_sec,
            trust_ceiling_kbps,
            instability: self.instability,
            wall_confidence: self.wall_confidence,
        }
    }
}
