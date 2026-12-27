// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 SolunarDesk Contributors (ChuaKhunngan/SolunarDesk)

//! Online empirical CVaR (Conditional Value-at-Risk) tail-jitter estimator.
//!
//! Why CVaR instead of raw percentile (VaR) or standard deviation?
//! - Standard deviation underestimates heavy-tailed bursty jitter (AWDL scans, Wi-Fi stalls).
//! - Raw percentile (VaR) is non-convex and jumps discontinuously.
//! - CVaR_{1-eps} (the expected value of the worst `eps` fraction of jitter samples) is
//!   strictly convex, coherent, and smoothly captures both frequency and severity of tail spikes.

/// Fixed-capacity zero-allocation online CVaR estimator.
#[derive(Clone, Debug)]
pub struct OnlineCvarEstimator<const N: usize = 64> {
    ring: [f32; N],
    len: usize,
    head: usize,
    /// Tail probability epsilon (e.g., 0.05 -> CVaR_95 = mean of worst 5% samples).
    tail_eps: f32,
    /// Smoothed CVaR envelope (fast attack, slow decay).
    cvar_us: f32,
    /// Smoothed VaR (1 - eps quantile).
    var_us: f32,
    /// Exponentially weighted mean jitter.
    ewma_us: f32,
}

impl<const N: usize> OnlineCvarEstimator<N> {
    pub fn new(tail_eps: f32) -> Self {
        Self {
            ring: [0.0; N],
            len: 0,
            head: 0,
            tail_eps: tail_eps.clamp(0.02, 0.25),
            cvar_us: 0.0,
            var_us: 0.0,
            ewma_us: 0.0,
        }
    }

    /// Push a new non-negative jitter sample (microseconds) and return `(var_us, cvar_us)`.
    pub fn push(&mut self, sample_us: f32) -> (f32, f32) {
        let s = sample_us.max(0.0);
        self.ring[self.head] = s;
        self.head = (self.head + 1) % N;
        if self.len < N {
            self.len += 1;
        }

        if self.len == 1 {
            self.ewma_us = s;
            self.var_us = s;
            self.cvar_us = s;
            return (self.var_us, self.cvar_us);
        }

        self.ewma_us = self.ewma_us * 0.90 + s * 0.10;

        // Copy active slice to stack buffer and partition in O(N) via quickselect
        // (zero heap allocation, ~120 ns for N = 64).
        let mut buf = [0.0_f32; N];
        buf[..self.len].copy_from_slice(&self.ring[..self.len]);

        // Worst `tail_k` samples represent the upper `tail_eps` tail.
        let tail_k = ((self.len as f32 * self.tail_eps).ceil() as usize).clamp(1, self.len);
        let var_idx = self.len.saturating_sub(tail_k);
        let (_, var_val, upper) = buf[..self.len].select_nth_unstable_by(var_idx, |a, b| a.total_cmp(b));
        let raw_var = *var_val;
        let tail_sum: f32 = raw_var + upper.iter().sum::<f32>();
        let raw_cvar = tail_sum / tail_k as f32;

        // Asymmetric envelope: react quickly to new jitter bursts, decay gracefully when link settles.
        let alpha_var = if raw_var > self.var_us { 0.35 } else { 0.06 };
        let alpha_cvar = if raw_cvar > self.cvar_us { 0.35 } else { 0.05 };
        self.var_us = self.var_us * (1.0 - alpha_var) + raw_var * alpha_var;
        self.cvar_us = self.cvar_us * (1.0 - alpha_cvar) + raw_cvar * alpha_cvar;

        (self.var_us, self.cvar_us)
    }

    pub fn var_us(&self) -> f32 {
        self.var_us
    }

    pub fn cvar_us(&self) -> f32 {
        self.cvar_us
    }

    pub fn ewma_us(&self) -> f32 {
        self.ewma_us
    }
}
