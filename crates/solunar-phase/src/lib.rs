// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 SolunarDesk Contributors (ChuaKhunngan/SolunarDesk)

//! **Solunar-Phase 2.0** — End-to-End Human-Perceptual Convex Optimization Controller.
//!
//! Unifies SLNP (network + hardware codec control/telemetry) and AFP (Adaptive Frame Pacing)
//! into a single strictly convex control system optimizing human perception:
//! - Hand-eye responsiveness (motion-to-photon latency)
//! - Frame cadence continuity (VSync lock / zero judder)
//! - Spatial sharpness & inter-frame stability
//! - Color & 10-bit tonal fidelity
//! - HVS motion/scene-cut masking & continuous interact <-> media intent transitions.

pub mod clock;
pub mod cvar;
pub mod ffi;
pub mod intent;
pub mod learner;
pub mod optimizer;
pub mod sim;
pub mod split;
pub mod types;

pub use clock::ClockSyncTracker;
pub use cvar::OnlineCvarEstimator;
pub use intent::IntentAndHvsEngine;
pub use learner::{LinkLearnerInput, LinkTrustRegion, SessionLinkLearner};
pub use optimizer::SolunarPhaseController;
pub use split::{
    ClientFrameObservation, ClientPacingDecision, ClientPhaseFeedback, ClientPhasePacer,
    HostCodecDecision, HostFrameObservation, HostPhaseController,
};
pub use types::{
    FpsMode, FrameObservation, InputActivity, IntentSimplex, PerceptualWeights, PhaseDecision,
    PipelineConstraints, ScenePolicy,
};
