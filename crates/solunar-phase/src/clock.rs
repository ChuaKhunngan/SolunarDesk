// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 SolunarDesk Contributors (ChuaKhunngan/SolunarDesk)

//! NTP-free relative monotonic clock offset & drift estimator using Min-OWD envelope.
//!
//! Tracks `client_ts - server_ts = offset_us + drift_ppm * dt` by anchoring on the
//! lower envelope (minimum observed raw one-way transit), which is immune to
//! asymmetric network congestion, AWDL stalls, and encoder jitter spikes.

/// Tracks relative clock offset and slow oscillator drift between host and client.
#[derive(Clone, Debug)]
pub struct ClockSyncTracker {
    initialized: bool,
    /// Estimated `client_ts - server_ts` at `anchor_server_us` (microseconds, includes physical min OWD).
    offset_us: f64,
    /// Reference server timestamp for linear drift tracking.
    anchor_server_us: u64,
    /// Estimated relative clock skew in ppm (typically within [-100, +100] ppm).
    drift_ppm: f64,
    /// Sliding window minimum over recent samples to detect slow positive drift.
    window_min_delta: f64,
    window_count: u32,
    window_size: u32,
}

impl Default for ClockSyncTracker {
    fn default() -> Self {
        Self::new(60)
    }
}

impl ClockSyncTracker {
    pub fn new(window_size: u32) -> Self {
        Self {
            initialized: false,
            offset_us: 0.0,
            anchor_server_us: 0,
            drift_ppm: 0.0,
            window_min_delta: f64::INFINITY,
            window_count: 0,
            window_size: window_size.max(10),
        }
    }

    /// Feed a pair of monotonic timestamps `(server_capture_us, client_ready_us)`.
    /// Returns the estimated **excess transit + processing jitter** above the minimum
    /// physical pipeline floor (always >= 0.0 microseconds).
    pub fn update(&mut self, server_ts_us: u64, client_ts_us: u64) -> f64 {
        let raw_delta = (client_ts_us as i128 - server_ts_us as i128) as f64;
        if !self.initialized {
            self.initialized = true;
            self.offset_us = raw_delta;
            self.anchor_server_us = server_ts_us;
            self.window_min_delta = raw_delta;
            self.window_count = 1;
            return 0.0;
        }

        let dt_s = (server_ts_us.saturating_sub(self.anchor_server_us)) as f64 * 1e-6;
        let predicted_floor = self.offset_us + self.drift_ppm * dt_s;
        let excess = raw_delta - predicted_floor;

        if excess < 0.0 {
            // New lower envelope found: pull floor down immediately (fast attack on true min).
            self.offset_us += excess;
            self.window_min_delta = raw_delta;
            self.window_count = 1;
            return 0.0;
        }

        if raw_delta < self.window_min_delta {
            self.window_min_delta = raw_delta;
        }
        self.window_count += 1;

        // Every `window_size` frames, gently absorb persistent floor rise (clock drift or path change).
        if self.window_count >= self.window_size {
            let floor_rise = self.window_min_delta - predicted_floor;
            if floor_rise > 0.0 && dt_s > 0.1 {
                // Absorb 25% of persistent floor rise into offset and update bounded drift estimate.
                self.offset_us += floor_rise * 0.25;
                let observed_ppm = (floor_rise / dt_s).clamp(-200.0, 200.0);
                self.drift_ppm = (self.drift_ppm * 0.9 + observed_ppm * 0.1).clamp(-150.0, 150.0);
                // Re-anchor periodically to avoid float drift.
                self.offset_us += self.drift_ppm * dt_s;
                self.anchor_server_us = server_ts_us;
            }
            self.window_min_delta = f64::INFINITY;
            self.window_count = 0;
        }

        excess.max(0.0)
    }

    pub fn drift_ppm(&self) -> f64 {
        self.drift_ppm
    }
}
