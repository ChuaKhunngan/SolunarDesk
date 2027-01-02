use super::*;
use scrap::codec::{Quality, BR_BALANCED, BR_BEST, BR_SPEED};
use std::{
    collections::VecDeque,
    time::{Duration, Instant},
};

/*
FPS adjust:
a. new user connected => set to INIT_FPS
b. TestDelay reply => update the user's fps from the excess delay, the reply's delay
   above the baseline this connection has shown so far:
     startup: two consecutive replies with excess < 50 ms permit doubling toward
       the viewer's cap; a higher excess or a brake ends this acceleration;
     excess < DELAY_THRESHOLD_150MS: a good reply; grows the fps, and after a
       reduction returns to the level held before it after two good replies;
     excess >= DELAY_THRESHOLD_150MS: a bad reply; nothing happens until three in a
       row confirm congestion, including after each reduction. FPS drops by a
       fifth at most; a second of excess cannot wait and halves it immediately.
       A recent fast restore also permits halving at 600 ms of excess.
   While the bitrate can still be reduced (ABR) it is reduced first and the fps keeps
   a floor: bitrate-targeted encoders do not send fewer bytes at fewer frames.
c. probe outstanding for more than two seconds => halve the fps for every further
   second, down to MIN_AUTO_FPS and never above the target it found; the late
   reply does not reduce again. Automatic reductions respect this floor unless
   the viewer requested a lower FPS cap.
d. second timeout / TestDelay reply => real fps is the minimum over all users;
   every user starts at INIT_FPS, adapts from its own target and is capped by its
   own limit, never by that minimum or by another user's limit

ratio adjust:
a. user set image quality => update to the maximum ratio of the latest quality
b. 3 seconds timeout => update ratio according to network delay
    When network delay < DELAY_THRESHOLD_150MS, increase ratio, max 150kbps;
    When a user calls for a reduction (two bad replies in a row, or a probe still
    out at the second tick past two seconds), decrease ratio by the step that user's
    own delay and confirmation call for, the most conservative step over all users;
    one slow reply or one short stall does not, and one user's spike is never paired
    with another user's confirmation.
c. confirmed congestion => decrease ratio at once, when the 3 seconds cooldown allows

delay:
    TestDelay shares the video stream, so it measures the queue in front of it rather
    than the path RTT. The baseline starts at the first reply and follows lower
    delays immediately. Old minima expire after 20 fresh replies; a higher window
    minimum is learned gradually only when the recent floor is no longer rising.
    Outstanding-probe checks and their late replies do not age this window.
*/

// Constants
pub const FPS: u32 = 30;
pub const MIN_FPS: u32 = 1;
pub const MAX_FPS: u32 = 480;
pub const INIT_FPS: u32 = 15;
const MIN_AUTO_FPS: u32 = 5;

/// Global feature gate for Solunar-Phase 2.0 Host convex controller.
/// Enabled by default; set `SOLUNAR_PHASE_V2=0` to force legacy QoS for A/B comparison.
pub fn is_phase_v2_enabled() -> bool {
    match std::env::var("SOLUNAR_PHASE_V2") {
        Ok(v) => {
            let t = v.trim();
            !(t == "0" || t.eq_ignore_ascii_case("false"))
        }
        Err(_) => true,
    }
}

/// Frame pacing strategy for a viewer session:
/// - `Vfr`: Variable frame rate (bandwidth-saving RustDesk style).
/// - `Cfr`: Constant frame rate (Moonlight-style steady high-FPS cap).
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum FpsMode {
    #[default]
    Vfr,
    Cfr,
}

impl FpsMode {
    pub fn from_str_opt(raw: &str) -> Self {
        match raw.trim().to_ascii_lowercase().as_str() {
            "cfr" | "constant" => Self::Cfr,
            _ => Self::Vfr,
        }
    }
}

/// End-to-end streaming scene policy coordinating AoI deadlines, degradation priority,
/// and bitrate/FPS tradeoffs across hardware + network.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum ScenePolicy {
    Office,
    #[default]
    Balanced,
    Editing,
    Gaming,
}

#[allow(dead_code)]
impl ScenePolicy {
    pub fn from_varint(v: u64) -> Self {
        match v {
            1 => Self::Office,
            3 => Self::Editing,
            4 => Self::Gaming,
            _ => Self::Balanced,
        }
    }

    pub fn from_str_opt(raw: &str) -> Self {
        match raw.trim().to_ascii_lowercase().as_str() {
            "office" => Self::Office,
            "editing" => Self::Editing,
            "gaming" => Self::Gaming,
            "cinema" | "balanced" => Self::Balanced,
            _ => Self::Balanced,
        }
    }

    pub fn to_varint(self) -> u64 {
        match self {
            Self::Office => 1,
            Self::Balanced => 2,
            Self::Editing => 3,
            Self::Gaming => 4,
        }
    }

    /// Scene-specific video send stall timeout `(min_ms, max_ms)`:
    /// Must stay safely above 350-500ms competing-traffic Wi-Fi bursts so transient
    /// airtime pauses NEVER trigger `conn.refresh_video_display()` -> `SWITCH` encoder
    /// teardown (which causes a 700-1000ms freeze!). Slow sends >= 80ms instead feed
    /// immediate backpressure into `VideoQoS::record_video_send_stall()`.
    pub fn video_drop_deadline_bounds_ms(self) -> (u32, u32) {
        match self {
            Self::Gaming => (1200, 1800),
            Self::Editing => (2000, 3000),
            Self::Office | Self::Balanced => (1500, 2200),
        }
    }
}

// Bitrate ratio constants for different quality levels
const BR_MAX: f32 = 320.0; // Unlocks ~1000 Mbps on 2.5K/4K (was 100.0 -> 333.8 Mbps cap)
const BR_MIN: f32 = 0.2;
const BR_MIN_HIGH_RESOLUTION: f32 = 0.1; // For high resolution, BR_MIN is still too high, so we set a lower limit
const MAX_BR_MULTIPLE: f32 = 1.0;

const HISTORY_DELAY_LEN: usize = 2;
const ADJUST_RATIO_INTERVAL: usize = 3; // Adjust quality ratio every 3 seconds
const DYNAMIC_SCREEN_THRESHOLD: usize = 2; // Allow increase quality ratio if encode more than 2 times in one second
const DELAY_THRESHOLD_150MS: u32 = 150; // 150ms is the threshold for good network condition
const RESTORE_GUARD_SAMPLES: u8 = 5; // A restored level that congests this soon is lowered

#[derive(Default, Debug, Clone)]
struct UserDelay {
    stall_ticks: u8, // timer ticks the outstanding probe has been out beyond two seconds
    delay_history: VecDeque<u32>,
    last_delay_instant: Option<Instant>,
    fps: Option<u32>,
    rtt_calculator: RttCalculator,
    quick_increase_fps_count: usize,
    increase_fps_count: usize,
    consecutive_bad_samples: usize,
    fps_bad_samples: u8, // fresh bad replies since the last FPS reduction
    good_samples: usize, // since the last reduction, capped at 3
    replies_after_bitrate_reduction: Option<u8>,
    fps_before_congestion: Option<u32>, // level to return to once replies are good again
    samples_since_restore: Option<u8>,  // set by a restore, cleared once it proved stable
    stall_reference_fps: Option<u32>,   // fps when the outstanding probe passed two seconds
    startup_good_samples: u8,           // u8::MAX permanently ends startup acceleration
}

impl UserDelay {
    fn add_delay(&mut self, delay: u32) {
        if self.delay_history.len() >= HISTORY_DELAY_LEN {
            self.delay_history.pop_front();
        }
        self.delay_history.push_back(delay);
    }

    fn limit_fps_change(
        &mut self,
        current_fps: u32,
        fps: u32,
        delay: u32,
        bitrate_first: bool,
        braked: bool,
    ) -> u32 {
        // A spike stays in the average for several samples; confirm congestion with fresh samples.
        let delay = delay.saturating_sub(self.rtt_calculator.get_rtt().unwrap_or_default());
        if let Some(samples) = self.samples_since_restore.as_mut() {
            *samples = samples.saturating_add(1);
        }
        if delay < DELAY_THRESHOLD_150MS {
            self.consecutive_bad_samples = 0;
            self.fps_bad_samples = 0;
            self.replies_after_bitrate_reduction = None;
            self.good_samples = (self.good_samples + 1).min(3);
            return self.recover(current_fps, fps);
        }
        self.consecutive_bad_samples = (self.consecutive_bad_samples + 1).min(3);
        self.fps_bad_samples = (self.fps_bad_samples + 1).min(3);
        if let Some(replies) = self.replies_after_bitrate_reduction.as_mut() {
            *replies = (*replies + 1).min(2);
        }
        let failed_restore = delay >= 600
            && self
                .samples_since_restore
                .is_some_and(|samples| samples <= RESTORE_GUARD_SAMPLES);
        // A level that congests right after being restored is not the level to return to.
        if self
            .samples_since_restore
            .is_some_and(|samples| samples <= RESTORE_GUARD_SAMPLES)
            && (failed_restore || self.consecutive_bad_samples >= 3)
        {
            self.fps_before_congestion = Some(current_fps - current_fps / 4);
            self.samples_since_restore = None;
        }
        // The timeout brake already reduced for the probe this reply answers.
        if fps >= current_fps || braked {
            return current_fps;
        }
        // An extra second of delay cannot wait for another confirmation.
        if !failed_restore
            && delay < 1000
            && (self.fps_bad_samples < 3
                || (bitrate_first && self.replies_after_bitrate_reduction.unwrap_or_default() < 2))
        {
            return current_fps;
        }
        // A fast restore probes capacity. Roll it back promptly if the queue grows
        // again, rather than waiting through another ordinary confirmation window.
        let divisor = if delay >= 1000 || failed_restore {
            2
        } else {
            5
        };
        self.on_reduction(current_fps);
        fps.max(current_fps.saturating_sub((current_fps / divisor).max(1)))
    }

    // Fresh low-delay replies permit recovery even while the average contains a spike:
    // a little at first, then back to the level held before congestion.
    fn recover(&mut self, current_fps: u32, fps: u32) -> u32 {
        let gradual = current_fps + (current_fps / 10).max(1);
        let level = self
            .fps_before_congestion
            .filter(|level| *level > current_fps);
        match (self.good_samples, level) {
            (2 | 3, Some(level)) => {
                self.fps_before_congestion = None;
                self.samples_since_restore = Some(0);
                fps.max(level)
            }
            (3, None) => {
                self.fps_before_congestion = None;
                fps.max(current_fps + (current_fps / 5).max(2))
            }
            _ => gradual,
        }
    }

    fn accelerate_startup(
        &mut self,
        current_fps: u32,
        fps: u32,
        cap: u32,
        delay: u32,
        braked: bool,
    ) -> u32 {
        if self.startup_good_samples == u8::MAX {
            return fps;
        }
        let excess = delay.saturating_sub(self.rtt_calculator.get_rtt().unwrap_or_default());
        // A low-load sample does not establish capacity: require two clean replies
        // per step and abandon startup probing on the first sign of queue growth.
        if braked || excess >= 50 || current_fps >= cap {
            self.startup_good_samples = u8::MAX;
            return fps;
        }
        self.startup_good_samples += 1;
        if self.startup_good_samples < 2 {
            return fps;
        }
        self.startup_good_samples = 0;
        let accelerated = fps.max(current_fps.saturating_mul(2)).min(cap);
        if accelerated >= cap {
            self.startup_good_samples = u8::MAX;
        }
        accelerated
    }

    // The first reduction of an episode remembers the level to return to.
    fn on_reduction(&mut self, current_fps: u32) {
        self.startup_good_samples = u8::MAX;
        self.good_samples = 0;
        self.fps_bad_samples = 0;
        if self.fps_before_congestion.is_none() {
            self.fps_before_congestion = Some(current_fps);
        }
    }

    // Bitrate is cut on confirmation only: two bad replies in a row, or a probe still
    // outstanding at the second tick past two seconds.  One slow reply or one short
    // stall is jitter, and a static screen would never earn the cut back.
    fn needs_bitrate_reduction(&self) -> bool {
        self.consecutive_bad_samples >= 2 || self.stall_ticks >= 2
    }

    // The bitrate step this viewer's own evidence calls for, None when it calls for
    // none.  Severity and confirmation come from the same viewer; the controller
    // never pairs one viewer's spike with another viewer's confirmation.
    fn ratio_reduction(&self) -> Option<f32> {
        if !self.needs_bitrate_reduction() {
            return None;
        }
        let excess = self.avg_delay();
        let confirmed = self.consecutive_bad_samples >= 3;
        Some(if excess < 200 {
            0.95
        } else if excess < 300 {
            0.9
        } else if excess < 500 {
            if confirmed {
                0.7
            } else {
                0.85
            }
        } else if confirmed {
            0.5
        } else {
            0.8
        })
    }

    // Average delay above the baseline: what the queue adds on top of the path itself.
    fn avg_delay(&self) -> u32 {
        if self.delay_history.is_empty() {
            return DELAY_THRESHOLD_150MS;
        }
        let avg_delay = self.delay_history.iter().sum::<u32>() / self.delay_history.len() as u32;
        avg_delay.saturating_sub(self.rtt_calculator.get_rtt().unwrap_or_default())
    }
}

// User session data structure
#[derive(Default, Debug, Clone)]
struct UserData {
    auto_adjust_fps: Option<u32>, // reserve for compatibility
    custom_fps: Option<u32>,
    fps_mode: FpsMode,
    scene_policy: ScenePolicy,
    phase_v2_enabled: Option<bool>,
    max_bitrate_kbps: Option<u32>,
    quality: Option<(i64, Quality)>, // (time, quality)
    delay: UserDelay,
    record: bool,
    joined_at: Option<Instant>, // set by on_connection_open; the start-up guard's clock
}

impl UserData {
    // The frame rate this viewer asked for, from its custom or auto-adjust limit.
    fn fps_cap(&self) -> u32 {
        let mut fps = self.custom_fps.unwrap_or(FPS);
        if let Some(auto_adjust_fps) = self.auto_adjust_fps {
            if fps == 0 || auto_adjust_fps < fps {
                fps = auto_adjust_fps;
            }
        }
        fps.clamp(MIN_FPS, MAX_FPS)
    }
}

#[derive(Default, Debug, Clone)]
struct DisplayData {
    send_counter: usize, // Number of times encode during period
    support_changing_quality: bool,
}

// Main QoS controller structure
pub struct VideoQoS {
    fps: u32,
    ratio: f32,
    users: HashMap<i32, UserData>,
    displays: HashMap<String, DisplayData>,
    bitrate_store: u32,
    bitrate_store_ratio: f32,
    adjust_ratio_instant: Instant,
    last_pulse_adjust_instant: Instant,
    last_congestion_sample_instant: Option<Instant>,
    last_backpressure_cut_instant: Option<Instant>,
    transport_backpressure_until: Option<Instant>,
    last_send_stall_instant: Option<Instant>,
    last_send_stall_ms: u32,
    encode_ewma_ms: f32,
    encode_overload_streak: u8,
    hw_fps_cap: Option<u32>,
    abr_config: bool,
    first_reply_adjusts_ratio: bool, // false on Linux, where it can create vaapi twice
    phase_ctrl: Option<solunar_phase::HostPhaseController>,
    phase_last_decision: Option<solunar_phase::HostCodecDecision>,
    phase_active_override: Option<bool>,
    #[cfg(test)]
    test_now: Option<Instant>,
}

impl Default for VideoQoS {
    fn default() -> Self {
        VideoQoS {
            fps: FPS,
            ratio: BR_BALANCED,
            users: Default::default(),
            displays: Default::default(),
            bitrate_store: 0,
            bitrate_store_ratio: BR_BALANCED,
            adjust_ratio_instant: Instant::now(),
            last_pulse_adjust_instant: Instant::now(),
            last_congestion_sample_instant: None,
            last_backpressure_cut_instant: None,
            transport_backpressure_until: None,
            last_send_stall_instant: None,
            last_send_stall_ms: 0,
            encode_ewma_ms: 0.0,
            encode_overload_streak: 0,
            hw_fps_cap: None,
            abr_config: true,
            first_reply_adjusts_ratio: !cfg!(target_os = "linux"),
            phase_ctrl: None,
            phase_last_decision: None,
            phase_active_override: None,
            #[cfg(test)]
            test_now: None,
        }
    }
}

// Clock; tests drive a virtual clock so timing is deterministic.
impl VideoQoS {
    fn now(&self) -> Instant {
        #[cfg(test)]
        if let Some(now) = self.test_now {
            return now;
        }
        Instant::now()
    }

    fn since(&self, instant: Instant) -> Duration {
        self.now().saturating_duration_since(instant)
    }

    #[cfg(test)]
    fn advance_ms(&mut self, ms: u64) {
        self.test_now = Some(self.now() + Duration::from_millis(ms));
    }
}

// Basic functionality
impl VideoQoS {
    // Calculate seconds per frame based on current FPS
    pub fn spf(&self) -> Duration {
        Duration::from_secs_f32(1. / (self.fps() as f32))
    }

    // Get current FPS within valid range
    pub fn fps(&self) -> u32 {
        let fps = self.fps;
        if fps >= MIN_FPS && fps <= MAX_FPS {
            fps
        } else {
            FPS
        }
    }

    // Store bitrate for later use alongside the ratio that produced it so
    // kbps -> ratio conversions remain strictly idempotent even when called
    // multiple times between encoder bitrate refreshes.
    pub fn store_bitrate(&mut self, bitrate: u32) {
        let was_uninitialized = self.bitrate_store == 0;
        self.bitrate_store = bitrate;
        if bitrate > 0 && self.ratio > 0.0 {
            self.bitrate_store_ratio = self.ratio;
        }
        if was_uninitialized && bitrate > 0 && self.ratio > 0.0 {
            #[cfg(test)]
            let is_virtual_test = self.test_now.is_some();
            #[cfg(not(test))]
            let is_virtual_test = false;
            let safe_start_kbps = if is_virtual_test {
                u32::MAX
            } else {
                crate::net_kernel::congestion_target_bitrate_kbps()
                    .unwrap_or(16_000)
                    .clamp(10_000, 1_000_000)
            };
            let desired_kbps = match self.effective_max_bitrate_kbps() {
                Some(cap_kbps) => cap_kbps.min(safe_start_kbps),
                None => safe_start_kbps,
            };
            if desired_kbps < bitrate {
                if let Some(cap_ratio) = self.ratio_for_kbps(desired_kbps) {
                    self.ratio = cap_ratio;
                }
            }
        }
    }

    /// Idempotent conversion from target bitrate (kbps) to quality ratio using
    /// the `(bitrate_store, bitrate_store_ratio)` pair captured at the last
    /// encoder refresh. Never compounds when invoked repeatedly between refreshes!
    fn ratio_for_kbps(&self, kbps: u32) -> Option<f32> {
        if self.bitrate_store == 0 || self.bitrate_store_ratio <= 0.0 {
            return None;
        }
        Some(
            ((kbps as f32 / self.bitrate_store as f32) * self.bitrate_store_ratio)
                .clamp(BR_MIN_HIGH_RESOLUTION, BR_MAX),
        )
    }

    // Get stored bitrate
    pub fn bitrate(&self) -> u32 {
        self.bitrate_store
    }

    // Get current bitrate ratio with bounds checking
    pub fn ratio(&mut self) -> f32 {
        if self.ratio < BR_MIN_HIGH_RESOLUTION || self.ratio > BR_MAX {
            self.ratio = BR_BALANCED;
        }
        self.ratio
    }

    // Check if any user is in recording mode
    pub fn record(&self) -> bool {
        self.users.iter().any(|u| u.1.record)
    }

    pub fn set_support_changing_quality(&mut self, video_service_name: &str, support: bool) {
        if let Some(display) = self.displays.get_mut(video_service_name) {
            display.support_changing_quality = support;
        }
    }

    // Check if variable bitrate encoding is supported and enabled
    pub fn in_vbr_state(&self) -> bool {
        self.abr_config && self.displays.iter().all(|e| e.1.support_changing_quality)
    }
}

// User session management
impl VideoQoS {
    // Initialize new user session
    pub fn on_connection_open(&mut self, id: i32) {
        if self.users.is_empty() {
            crate::net_kernel::reset_congestion_session();
        }
        let user = UserData {
            joined_at: Some(self.now()),
            ..Default::default()
        };
        self.users.insert(id, user);
        self.abr_config = Config::get_option("enable-abr") != "N";
    }

    // Clean up user session
    pub fn on_connection_close(&mut self, id: i32) {
        self.users.remove(&id);
        if self.users.is_empty() {
            *self = Default::default();
            return;
        }
        // The stream follows the remaining viewers at once; a departed viewer's
        // start-up guard left with its entry.
        self.adjust_fps();
    }

    pub fn user_custom_fps(&mut self, id: i32, fps: u32) {
        if fps < MIN_FPS || fps > MAX_FPS {
            return;
        }
        if let Some(user) = self.users.get_mut(&id) {
            user.custom_fps = Some(fps);
            user.delay.fps = Some(user.fps_cap());
            self.hw_fps_cap = None;
            self.encode_overload_streak = 0;
            self.adjust_fps();
        }
    }

    pub fn user_fps_mode(&mut self, id: i32, mode: FpsMode) {
        if let Some(user) = self.users.get_mut(&id) {
            user.fps_mode = mode;
            if mode == FpsMode::Cfr {
                user.delay.fps = Some(user.fps_cap());
                self.hw_fps_cap = None;
                self.encode_overload_streak = 0;
            }
            self.adjust_fps();
        }
    }

    pub fn user_scene_policy(&mut self, id: i32, policy: ScenePolicy) {
        if let Some(user) = self.users.get_mut(&id) {
            user.scene_policy = policy;
        }
    }

    pub fn user_phase_v2_enabled(&mut self, id: i32, enabled: bool) {
        if let Some(user) = self.users.get_mut(&id) {
            user.phase_v2_enabled = Some(enabled);
        }
        if !self.phase_v2_active() {
            self.phase_last_decision = None;
        }
    }

    pub fn effective_scene_policy(&self) -> ScenePolicy {
        if self.users.values().any(|u| u.scene_policy == ScenePolicy::Gaming) {
            ScenePolicy::Gaming
        } else if self.users.values().any(|u| u.scene_policy == ScenePolicy::Editing) {
            ScenePolicy::Editing
        } else if self.users.values().any(|u| u.scene_policy == ScenePolicy::Office) {
            ScenePolicy::Office
        } else {
            ScenePolicy::Balanced
        }
    }

    /// Hardware encode-time safety guard: only engages if the host encoder is
    /// genuinely overloaded (>=28ms sustained EWMA, e.g. slow software fallback),
    /// never on normal 6-18ms 120Hz hardware variation.
    pub fn record_encode_time_ms(&mut self, encode_ms: u32) {
        let sample = encode_ms.min(250) as f32;
        if self.encode_ewma_ms <= 0.01 {
            self.encode_ewma_ms = sample;
        } else {
            self.encode_ewma_ms = self.encode_ewma_ms * 0.85 + sample * 0.15;
        }
        let target_fps = self.fps().max(1);
        let budget_ms = 1000.0 / (target_fps as f32);
        if self.encode_ewma_ms >= 28.0 && self.encode_ewma_ms > budget_ms * 0.85 {
            self.encode_overload_streak = self.encode_overload_streak.saturating_add(1);
            if self.encode_overload_streak >= 15 {
                let safe_fps = ((850.0 / self.encode_ewma_ms).floor() as u32).clamp(15, MAX_FPS);
                if self.hw_fps_cap.map_or(true, |cur| safe_fps < cur) {
                    self.hw_fps_cap = Some(safe_fps);
                    self.adjust_fps();
                }
            }
        } else {
            self.encode_overload_streak = 0;
            if let Some(cur) = self.hw_fps_cap {
                if self.encode_ewma_ms < 24.0 {
                    let step = if self.encode_ewma_ms < 20.0 { 15 } else { 5 };
                    let lifted = cur.saturating_add(step);
                    if lifted >= self.highest_fps() {
                        self.hw_fps_cap = None;
                    } else {
                        self.hw_fps_cap = Some(lifted);
                    }
                    self.adjust_fps();
                }
            }
        }
    }

    /// Immediate transport backpressure signal from `connection.rs` when `stream.send()`
    /// takes >= 80ms (e.g. weak Dual-Wi-Fi competing traffic saturating the send channel
    /// even while PulseEngine's bounded inflight keeps wire queue < 28ms).
    pub fn record_video_send_stall(&mut self, send_ms: u32) {
        if !self.in_vbr_state() || self.bitrate_store == 0 || self.ratio <= 0.0 {
            return;
        }
        let now = self.now();
        self.transport_backpressure_until = Some(now + Duration::from_secs(3));
        self.last_send_stall_instant = Some(now);
        self.last_send_stall_ms = send_ms;
        // When Solunar-Phase 2.0 is active, feed the decaying stall impulse via
        // `phase_v2_network_timing_us()` without mutating `self.ratio` behind its back.
        if self.phase_v2_active() && self.phase_last_decision.is_some() {
            return;
        }
        // Rate-limit trims to at most once per 900ms so a multi-frame burst never compounds.
        if self
            .last_backpressure_cut_instant
            .is_some_and(|t| now.saturating_duration_since(t) < Duration::from_millis(900))
        {
            return;
        }
        self.last_backpressure_cut_instant = Some(now);
        let factor = if send_ms >= 200 { 0.82 } else { 0.88 };
        let floor_ratio = self
            .ratio_for_kbps(6_000)
            .unwrap_or(self.min_ratio())
            .max(self.min_ratio());
        let next = (self.ratio * factor).max(floor_ratio);
        if next < self.ratio {
            self.ratio = next;
        }
    }

    pub fn user_max_bitrate_kbps(&mut self, id: i32, kbps: Option<u32>) {
        if let Some(user) = self.users.get_mut(&id) {
            user.max_bitrate_kbps = kbps.filter(|&v| v >= 400);
        }
        if let Some(cap_kbps) = self.effective_max_bitrate_kbps() {
            // Never slam NVENC straight to 60M/500M on a preset or slider change before
            // Pulse BBR confirms the link can carry it; start at min(cap, live_target_or_25M).
            let safe_start_kbps = crate::net_kernel::congestion_target_bitrate_kbps()
                .unwrap_or(25_000)
                .max(12_000);
            let desired_kbps = cap_kbps.min(safe_start_kbps);
            if let Some(desired_ratio) = self.ratio_for_kbps(desired_kbps) {
                self.ratio = desired_ratio;
            }
        } else {
            self.ratio = self.latest_quality().ratio();
        }
    }

    pub fn effective_fps_mode(&self) -> FpsMode {
        if self.users.values().any(|u| u.fps_mode == FpsMode::Cfr) {
            FpsMode::Cfr
        } else {
            FpsMode::Vfr
        }
    }

    pub fn effective_max_bitrate_kbps(&self) -> Option<u32> {
        self.users
            .values()
            .filter_map(|u| u.max_bitrate_kbps)
            .min()
    }

    pub fn target_fps_cap(&self) -> u32 {
        self.users
            .values()
            .map(|u| u.fps_cap())
            .min()
            .unwrap_or(self.fps.max(FPS))
            .clamp(MIN_FPS, MAX_FPS)
    }

    pub fn user_auto_adjust_fps(&mut self, id: i32, fps: u32) {
        if fps < MIN_FPS || fps > MAX_FPS {
            return;
        }
        if let Some(user) = self.users.get_mut(&id) {
            user.auto_adjust_fps = Some(fps);
        }
    }

    pub fn user_image_quality(&mut self, id: i32, image_quality: i32) {
        let convert_quality = |q: i32| -> Quality {
            if q == ImageQuality::Balanced.value() {
                Quality::Balanced
            } else if q == ImageQuality::Low.value() {
                Quality::Low
            } else if q == ImageQuality::Best.value() {
                Quality::Best
            } else {
                let b = ((q >> 8 & 0xFFF) * 2) as f32 / 100.0;
                Quality::Custom(b.clamp(BR_MIN, BR_MAX))
            }
        };

        let quality = Some((hbb_common::get_time(), convert_quality(image_quality)));
        if let Some(user) = self.users.get_mut(&id) {
            user.quality = quality;
            // update ratio directly
            self.ratio = self.latest_quality().ratio();
        }
    }

    pub fn user_record(&mut self, id: i32, v: bool) {
        if let Some(user) = self.users.get_mut(&id) {
            user.record = v;
        }
    }

    pub fn user_network_delay(&mut self, id: i32, delay: u32) {
        let target_ratio = self.latest_quality().ratio();
        // Fewer frames only save bytes with encoders that size frames for a fixed rate;
        // bitrate-targeted encoders keep the bitrate, so the bitrate has to come down first.
        let bitrate_first = self.can_reduce_bitrate();

        // For bad network, small fps means quick reaction and high quality
        let (min_fps, normal_fps) = if target_ratio >= BR_BEST {
            (8, 16)
        } else if target_ratio >= BR_BALANCED {
            (10, 20)
        } else {
            (12, 24)
        };

        // Calculate minimum acceptable delay-fps product
        let dividend_ms = DELAY_THRESHOLD_150MS * min_fps;

        let mut adjust_ratio = false;
        let mut reduce_bitrate = false;
        let now_sample = self.now();
        if let Some(user) = self.users.get_mut(&id) {
            let delay = delay.max(10);
            // The reply closes the outstanding probe, braked or not.
            user.delay.stall_ticks = 0;
            let braked = user.delay.stall_reference_fps.take().is_some();
            let old_avg_delay = user.delay.avg_delay();
            if !braked {
                user.delay.rtt_calculator.update(delay);
            }
            user.delay.add_delay(delay);
            user.delay.last_delay_instant = Some(now_sample);
            let mut avg_delay = user.delay.avg_delay();
            avg_delay = avg_delay.max(10);
            let min_rtt_ms = user.delay.rtt_calculator.get_rtt().unwrap_or(0);
            let owd_gradient_ms = if old_avg_delay > 0 {
                (delay as i32).saturating_sub(old_avg_delay as i32)
            } else {
                0
            };
            let current_bitrate_kbps = self.bitrate_store;
            let link_delta = solunar_transport::kcp_stream::take_link_stats_delta();
            let elapsed_ms = self
                .last_congestion_sample_instant
                .map(|prev| now_sample.saturating_duration_since(prev).as_millis() as u32)
                .unwrap_or_else(|| link_delta.elapsed_ms.max(250))
                .clamp(150, 2000);
            self.last_congestion_sample_instant = Some(now_sample);
            crate::net_kernel::record_link_telemetry(link_delta.loss_permille, link_delta.tx_kbps);
            if let Some(fb) = crate::net_kernel::record_congestion_sample(
                solunar_transport::CongestionSampleV1 {
                    rtt_ms: delay,
                    min_rtt_ms,
                    owd_gradient_ms,
                    loss_permille: link_delta.loss_permille,
                    inflight_bytes: 0,
                    acked_bytes: link_delta.tx_bytes.min(u32::MAX as u64) as u32,
                    elapsed_ms,
                    current_bitrate_kbps,
                },
            ) {
                if fb.congestion_level >= solunar_transport::CONGESTION_LEVEL_CONGESTED {
                    reduce_bitrate = true;
                }
            }
            // Each viewer adapts from its own target, starts at INIT_FPS and is capped
            // by its own limit.  The stream follows the slowest viewer in adjust_fps;
            // neither that minimum nor another viewer's limit feeds back into it.
            let user_cap = user.fps_cap();
            let current_fps = user.delay.fps.unwrap_or(if user.fps_mode == FpsMode::Cfr {
                user_cap
            } else {
                INIT_FPS.min(user_cap)
            });
            let mut fps = current_fps;

            if user.fps_mode == FpsMode::Cfr {
                // Moonlight-style CFR: hold steady at the requested FPS cap unless
                // severe sustained queueing delay (>= 600ms) forces temporary relief.
                let excess = delay.saturating_sub(min_rtt_ms);
                fps = if excess >= 600 {
                    (user_cap / 2).max(MIN_AUTO_FPS)
                } else {
                    user_cap
                };
            } else {
                // Adaptive VFR FPS adjustment based on network delay:
                if avg_delay < 50 {
                    user.delay.quick_increase_fps_count += 1;
                    let mut step = if fps < normal_fps { 1 } else { 0 };
                    if user.delay.quick_increase_fps_count >= 3 {
                        // After 3 consecutive good samples, increase more aggressively
                        user.delay.quick_increase_fps_count = 0;
                        step = 5;
                    }
                    fps = min_fps.max(fps + step);
                } else if avg_delay < 100 {
                    let step = if avg_delay < old_avg_delay {
                        if fps < normal_fps {
                            1
                        } else {
                            0
                        }
                    } else {
                        0
                    };
                    fps = min_fps.max(fps + step);
                } else if avg_delay < DELAY_THRESHOLD_150MS {
                    fps = min_fps.max(fps);
                } else {
                    let devide_fps =
                        ((fps as f32) / (avg_delay as f32 / DELAY_THRESHOLD_150MS as f32))
                            .ceil() as u32;
                    if avg_delay < 200 {
                        fps = min_fps.max(devide_fps);
                    } else if avg_delay < 300 {
                        fps = min_fps.min(devide_fps);
                    } else if avg_delay < 600 {
                        fps = dividend_ms / avg_delay;
                    } else {
                        fps = (dividend_ms / avg_delay).min(devide_fps);
                    }
                }

                if avg_delay < DELAY_THRESHOLD_150MS {
                    user.delay.increase_fps_count += 1;
                } else {
                    user.delay.increase_fps_count = 0;
                }
                if user.delay.increase_fps_count >= 3 {
                    // After 3 stable samples, try increasing FPS
                    user.delay.increase_fps_count = 0;
                    fps += 1;
                }
            }

            // Reset quick increase counter if network condition worsens
            if avg_delay > 50 {
                user.delay.quick_increase_fps_count = 0;
            }

            if bitrate_first {
                // While the bitrate can still come down, the frame rate keeps its floor.
                fps = fps.max(min_fps);
            }
            fps = fps.max(MIN_AUTO_FPS.min(user_cap));
            fps = user
                .delay
                .limit_fps_change(current_fps, fps, delay, bitrate_first, braked);
            fps = user
                .delay
                .accelerate_startup(current_fps, fps, user_cap, delay, braked);
            reduce_bitrate = bitrate_first
                && user.delay.needs_bitrate_reduction()
                && user.delay.replies_after_bitrate_reduction.is_none();
            fps = fps.clamp(MIN_FPS, user_cap);
            // first network delay message
            adjust_ratio = user.delay.fps.is_none();
            user.delay.fps = Some(fps);
            let base = user.delay.rtt_calculator.get_rtt().unwrap_or_default();
            log::trace!(
                "qos_trace t={} id={id} delay={delay} base={base} excess={} avg={avg_delay} bad={} good={} braked={braked} fps={fps} ratio={:.3} reduce_bitrate={reduce_bitrate}",
                hbb_common::get_time(),
                delay.saturating_sub(base),
                user.delay.consecutive_bad_samples,
                user.delay.good_samples,
                self.ratio,
            );
        }
        self.adjust_fps();
        // A viewer's first reply is one more trigger of the periodic adjustment and
        // keeps its cooldown: a viewer joining right after a cut must not spend the
        // other viewers' evidence a second time.
        if adjust_ratio
            && self.first_reply_adjusts_ratio
            && self.since(self.adjust_ratio_instant).as_secs() >= ADJUST_RATIO_INTERVAL as u64
        {
            self.adjust_ratio(false);
        }
        if reduce_bitrate
            && self.since(self.adjust_ratio_instant).as_secs() >= ADJUST_RATIO_INTERVAL as u64
        {
            self.adjust_ratio(false);
        }
    }

    pub fn user_delay_response_elapsed(&mut self, id: i32, elapsed: u128) {
        let Some(user) = self.users.get_mut(&id) else {
            return;
        };
        if elapsed <= 2000 {
            return;
        }
        user.delay.stall_ticks = user.delay.stall_ticks.saturating_add(1);
        user.delay.add_delay(elapsed as u32);
        // Halve for every second the probe stays out beyond the first: two seconds
        // halve, three quarter, and so on down to the floor.
        let reference = match user.delay.stall_reference_fps {
            Some(reference) => reference,
            None => {
                let reference = user.delay.fps.unwrap_or(INIT_FPS.min(user.fps_cap()));
                user.delay.stall_reference_fps = Some(reference);
                user.delay.on_reduction(reference);
                reference
            }
        };
        let divisor = 1u32 << ((elapsed / 1000) as u32).saturating_sub(1).min(5);
        let user_cap = user.fps_cap();
        // The floor is a floor, not a lift: a target already below it stays.
        let current = user.delay.fps.unwrap_or(reference);
        let fps = (reference / divisor)
            .clamp(MIN_AUTO_FPS.min(user_cap), user_cap)
            .min(current);
        user.delay.fps = Some(fps);
        log::trace!(
            "qos_trace t={} id={id} timeout={elapsed} fps={fps}",
            hbb_common::get_time()
        );
        self.adjust_fps();
    }
}

// Common adjust functions
impl VideoQoS {
    pub fn active_display_count(&self) -> usize {
        self.displays.len().max(1)
    }

    pub fn new_display(&mut self, video_service_name: String) {
        self.displays
            .insert(video_service_name, DisplayData::default());
        self.hw_fps_cap = None;
        self.encode_overload_streak = 0;
        self.adjust_fps();
    }

    pub fn remove_display(&mut self, video_service_name: &str) {
        self.displays.remove(video_service_name);
        self.hw_fps_cap = None;
        self.encode_overload_streak = 0;
        self.adjust_fps();
    }

    pub fn update_display_data(&mut self, video_service_name: &str, send_counter: usize) {
        if let Some(display) = self.displays.get_mut(video_service_name) {
            display.send_counter += send_counter;
        }
        self.adjust_fps();
        let abr_enabled = self.in_vbr_state();
        if abr_enabled {
            // Detect send-channel backpressure ahead of PulseEngine when GPU encode is fast
            // (`enc_ms < 14ms`) but either CFR `send_fps` is throttled below 85% of target
            // or `TestDelay` excess delay has climbed >= 80ms.
            let max_excess_delay = self
                .users
                .values()
                .map(|u| u.delay.avg_delay())
                .max()
                .unwrap_or(0);
            let cfr_stalled = self.effective_fps_mode() == FpsMode::Cfr
                && self.fps() >= 30
                && send_counter > 0
                && send_counter < (self.fps() as usize * 85 / 100);
            let delay_building = max_excess_delay >= 60;
            if self.encode_ewma_ms < 14.0 && (cfr_stalled || delay_building) && self.bitrate_store > 6_000 {
                let severe = max_excess_delay >= 120
                    || (cfr_stalled && send_counter < (self.fps() as usize * 70 / 100));
                self.record_video_send_stall(if severe { 220 } else { 100 });
            }
            // Fast 250ms (4 Hz) Pulse congestion closed-loop: track `solunar-pulse` BBRv3
            // target bitrate & predictive early-warning in real time.
            if self.since(self.last_pulse_adjust_instant) >= Duration::from_millis(250) {
                self.apply_pulse_bitrate_feedback();
            }
            if self.since(self.adjust_ratio_instant).as_secs() >= ADJUST_RATIO_INTERVAL as u64 {
                let dynamic_screen = self
                    .displays
                    .iter()
                    .any(|d| d.1.send_counter >= ADJUST_RATIO_INTERVAL * DYNAMIC_SCREEN_THRESHOLD);
                self.adjust_ratio(dynamic_screen);
            }
        } else {
            self.ratio = self.latest_quality().ratio();
        }
        if std::env::var("SOLUNAR_TUNING_LOG")
            .map(|v| {
                let t = v.trim();
                !t.is_empty() && t != "0" && !t.eq_ignore_ascii_case("false")
            })
            .unwrap_or(false)
        {
            let max_delay = self
                .users
                .values()
                .map(|u| u.delay.avg_delay())
                .max()
                .unwrap_or(0);
            let min_base = self
                .users
                .values()
                .filter_map(|u| u.delay.rtt_calculator.get_rtt())
                .min()
                .unwrap_or(0);
            let info = crate::net_kernel::get_net_kernel_info();
            log::info!(
                "[TUNE_QOS] disp={} policy={:?} mode={:?} fps={}/{} send_fps={} enc_ms={:.1} br_store={} ratio={:.2} user_max={:?} pulse_tgt={} lvl={} tx_kbps={} drops={} delay={} base={}",
                video_service_name,
                self.effective_scene_policy(),
                self.effective_fps_mode(),
                self.fps(),
                self.target_fps_cap(),
                send_counter,
                self.encode_ewma_ms,
                self.bitrate_store,
                self.ratio,
                self.effective_max_bitrate_kbps(),
                info.congestion_target_kbps,
                info.congestion_level,
                info.tx_kbps,
                info.video_drop_count,
                max_delay,
                min_base,
            );
        }
    }

    #[inline]
    fn highest_fps(&self) -> u32 {
        self.users
            .values()
            .map(|u| u.fps_cap())
            .min()
            .unwrap_or(FPS)
            .clamp(MIN_FPS, MAX_FPS)
    }

    // Get latest quality settings from all users
    pub fn latest_quality(&self) -> Quality {
        self.users
            .iter()
            .map(|(_, u)| u.quality)
            .filter(|q| *q != None)
            .max_by(|a, b| a.unwrap_or_default().0.cmp(&b.unwrap_or_default().0))
            .flatten()
            .unwrap_or((0, Quality::Balanced))
            .1
    }

    // Lowest ratio the latest quality allows: keeps about 1Mbps at high resolutions.
    fn min_ratio(&self) -> f32 {
        let current_bitrate = self.bitrate();
        let ratio_1mbps = if current_bitrate > 0 {
            Some((self.ratio * 1000.0 / current_bitrate as f32).max(BR_MIN_HIGH_RESOLUTION))
        } else {
            None
        };
        let base_min = match self.latest_quality() {
            Quality::Best => {
                let mut min = BR_BEST / 2.5;
                if let Some(ratio_1mbps) = ratio_1mbps {
                    if min > ratio_1mbps {
                        min = ratio_1mbps;
                    }
                }
                min.max(BR_MIN)
            }
            Quality::Balanced => {
                let mut min = (BR_BALANCED / 2.0).min(0.4);
                if let Some(ratio_1mbps) = ratio_1mbps {
                    if min > ratio_1mbps {
                        min = ratio_1mbps;
                    }
                }
                min.max(BR_MIN_HIGH_RESOLUTION)
            }
            Quality::Low | Quality::Custom(_) => BR_MIN_HIGH_RESOLUTION,
        };
        match self.effective_scene_policy() {
            // Editing protects 4:4:4 sharpness floor unless user explicitly caps bitrate below 20 Mbps;
            // Gaming lets bitrate yield first to hold 120fps.
            ScenePolicy::Editing => {
                if self
                    .effective_max_bitrate_kbps()
                    .is_some_and(|cap| cap < 20_000)
                {
                    base_min
                } else {
                    base_min.max(BR_BALANCED * 0.75)
                }
            }
            ScenePolicy::Gaming => BR_MIN_HIGH_RESOLUTION,
            ScenePolicy::Office | ScenePolicy::Balanced => base_min,
        }
    }

    // Whether congestion can still be answered with a lower bitrate.  Within two
    // percent of the floor another step is not worth waiting a cooldown for.
    fn can_reduce_bitrate(&self) -> bool {
        self.in_vbr_state() && !self.displays.is_empty() && self.ratio > self.min_ratio() * 1.02
    }

    // Every ratio adjustment starts a new window for the dynamic screen counters.
    fn reset_send_counters(&mut self) {
        self.displays.values_mut().for_each(|d| d.send_counter = 0);
    }

    /// Drives the 4 Hz (250ms) Pulse closed-loop from `video_service::check_qos`
    /// so bitrate reacts to predictive early-warning and strong-link ramps without
    /// waiting for the 1 Hz `update_display_data` heartbeat.
    pub fn tick_pulse_feedback(&mut self) {
        if !self.in_vbr_state() {
            return;
        }
        #[cfg(test)]
        if self.test_now.is_some() {
            return;
        }
        if self.since(self.last_pulse_adjust_instant) >= Duration::from_millis(250) {
            self.apply_pulse_bitrate_feedback();
        }
    }

    /// Fast 250ms (4 Hz) closed-loop bitrate tracker driven by `solunar-pulse` BBRv3 feedback.
    /// Allows predictive micro-trim on early queue rise, immediate drain on Wi-Fi congestion,
    /// and smooth, fast recovery on strong links without waiting for the 3-second staircase.
    fn apply_pulse_bitrate_feedback(&mut self) {
        let now = self.now();
        self.last_pulse_adjust_instant = now;
        // Deterministic virtual-clock unit tests do not drive the global `net_kernel`
        // singleton; skip so parallel `net_kernel` tests cannot pollute QoS simulations.
        #[cfg(test)]
        if self.test_now.is_some() {
            return;
        }
        let current_bitrate = self.bitrate();
        if current_bitrate == 0 || self.ratio <= 0.0 {
            return;
        }
        // Drive the net-kernel congestion controller at true 4 Hz (250ms) instead of
        // waiting for the 1 Hz `TestDelay` heartbeat so weak-Wi-Fi predictive early-warning
        // and soft-braking react within 250-500ms.
        if !self.users.is_empty()
            && self
                .last_congestion_sample_instant
                .map_or(true, |prev| now.saturating_duration_since(prev) >= Duration::from_millis(200))
        {
            let elapsed_ms = self
                .last_congestion_sample_instant
                .map(|prev| now.saturating_duration_since(prev).as_millis() as u32)
                .unwrap_or(250)
                .clamp(150, 2000);
            self.last_congestion_sample_instant = Some(now);
            let rtt_ms = self
                .users
                .values()
                .filter_map(|u| u.delay.delay_history.back().copied())
                .max()
                .unwrap_or(0);
            let min_rtt_ms = self
                .users
                .values()
                .filter_map(|u| u.delay.rtt_calculator.get_rtt())
                .min()
                .unwrap_or(0);
            let link_delta = solunar_transport::kcp_stream::take_link_stats_delta();
            if link_delta.tx_bytes > 0 || link_delta.loss_permille > 0 {
                crate::net_kernel::record_link_telemetry(
                    link_delta.loss_permille,
                    link_delta.tx_kbps,
                );
            }
            let _ = crate::net_kernel::record_congestion_sample(
                solunar_transport::CongestionSampleV1 {
                    rtt_ms,
                    min_rtt_ms,
                    owd_gradient_ms: 0,
                    loss_permille: link_delta.loss_permille,
                    inflight_bytes: 0,
                    acked_bytes: link_delta.tx_bytes.min(u32::MAX as u64) as u32,
                    elapsed_ms,
                    current_bitrate_kbps: current_bitrate,
                },
            );
        }
        // When Solunar-Phase 2.0 HostPhaseController is actively driving bitrate + VBV + QP,
        // keep feeding SLNP 4Hz samples above, but do NOT let the legacy static 80%/88%
        // discount overwrite `self.ratio`.
        if self.phase_v2_active() && self.phase_last_decision.is_some() {
            return;
        }
        let Some(plugin_target_kbps) = crate::net_kernel::congestion_target_bitrate_kbps() else {
            return;
        };
        let level = crate::net_kernel::congestion_level();
        let min = self.min_ratio();
        let mut max = self.latest_quality().ratio() * MAX_BR_MULTIPLE;
        if let Some(user_cap_kbps) = self.effective_max_bitrate_kbps() {
            if let Some(cap_ratio) = self.ratio_for_kbps(user_cap_kbps) {
                max = max.max(cap_ratio);
            }
        }
        let policy = self.effective_scene_policy();
        let is_gaming = policy == ScenePolicy::Gaming;
        let is_high_hz = self.fps() >= 90;
        let effective_plugin_kbps = if is_gaming {
            // Gaming mode prioritizes rock-solid 120Hz frame pacing over bitrate:
            // reserve 20% link headroom so weak Wi-Fi never saturates TX queues.
            (plugin_target_kbps as u64 * 80 / 100).max(2_000) as u32
        } else if is_high_hz || plugin_target_kbps < 120_000 {
            // Non-Gaming high-Hz (120Hz+) and Wi-Fi/WAN 30/60Hz (where each frame is
            // 2-4x larger than at 120Hz): reserve 12% link headroom against bounded
            // inflight caps. Wired Gigabit/2.5G (>= 120 Mbps) stays at 100%.
            (plugin_target_kbps as u64 * 88 / 100).max(2_000) as u32
        } else {
            // Wired Gigabit / 2.5G LAN 60Hz: use full uncapped BBR target.
            plugin_target_kbps
        };
        let desired_kbps = match self.effective_max_bitrate_kbps() {
            Some(cap) => effective_plugin_kbps.min(cap),
            None => effective_plugin_kbps,
        };
        let Some(target_ratio) = self.ratio_for_kbps(desired_kbps) else {
            return;
        };
        let in_backpressure_hold = self
            .transport_backpressure_until
            .is_some_and(|u| self.now() < u);
        if is_gaming {
            if level >= solunar_transport::CONGESTION_LEVEL_CONGESTED {
                // Pull down toward 85% of BBR target, NEVER compounding below it to 500 kbps!
                let floor_ratio = target_ratio * 0.85;
                if self.ratio > floor_ratio {
                    let shed = (self.ratio * 0.75).max(floor_ratio);
                    self.ratio = shed.clamp(min, max);
                }
            } else if level >= solunar_transport::CONGESTION_LEVEL_ELEVATED {
                if self.ratio > target_ratio {
                    let shed = (self.ratio * 0.88).max(target_ratio);
                    self.ratio = shed.clamp(min, max);
                } else if self.ratio > target_ratio * 0.92 {
                    // Predictive early-warning: micro-trim up to -8% below target before queue wall builds
                    self.ratio = (self.ratio * 0.96).max(target_ratio * 0.92).clamp(min, max);
                }
            } else if target_ratio < self.ratio {
                // Proactively pull bitrate down to stay inside 80% of live BBR bandwidth
                // even before congestion triggers, preventing 60M/500M overshoots on weak Wi-Fi.
                self.ratio = target_ratio.clamp(min, max);
            } else if !in_backpressure_hold && target_ratio > self.ratio && self.ratio < max {
                // Trust PulseEngine's live NORMAL signal to recover briskly once
                // send-channel backpressure has cleared; ramp faster when far below target.
                let ramp_mul = if target_ratio > self.ratio * 1.5 {
                    1.15
                } else {
                    1.08
                };
                let step = (self.ratio * ramp_mul).min(target_ratio);
                self.ratio = step.clamp(min, max);
            }
        } else if level >= solunar_transport::CONGESTION_LEVEL_ELEVATED {
            if target_ratio < self.ratio {
                self.ratio = target_ratio.clamp(min, max);
            } else if self.ratio > target_ratio * 0.92 {
                // Predictive early-warning: micro-trim up to -8% below target before queue wall builds
                self.ratio = (self.ratio * 0.96).max(target_ratio * 0.92).clamp(min, max);
            }
        } else if target_ratio < self.ratio {
            // Proactively converge toward BBR's live Wi-Fi ceiling before queue buildup.
            let stepped = (self.ratio * 0.90).max(target_ratio);
            self.ratio = stepped.clamp(min, max);
        } else if !in_backpressure_hold
            && level == solunar_transport::CONGESTION_LEVEL_NORMAL
            && target_ratio > self.ratio
            && self.ratio < max
        {
            let ramp_mul = if target_ratio > self.ratio * 1.5 {
                1.15
            } else {
                1.08
            };
            let stepped = target_ratio.min(self.ratio * ramp_mul);
            self.ratio = stepped.clamp(min, max);
        }
    }

    // Adjust quality ratio based on network delay and screen changes
    fn adjust_ratio(&mut self, dynamic_screen: bool) {
        if !self.in_vbr_state() {
            return;
        }
        // When Solunar-Phase 2.0 is active, bypass the legacy 3s +150kbps staircase.
        if self.phase_v2_active() && self.phase_last_decision.is_some() {
            self.reset_send_counters();
            self.adjust_ratio_instant = self.now();
            return;
        }
        // Get maximum delay from all users
        let max_delay = self.users.iter().map(|u| u.1.delay.avg_delay()).max();
        let Some(max_delay) = max_delay else {
            return;
        };
        // Each viewer judges its own delay; the stream takes the most conservative
        // step any viewer asks for.
        let reduction = self
            .users
            .values()
            .filter_map(|u| u.delay.ratio_reduction())
            .reduce(f32::min);
        if reduction.is_none() && max_delay >= DELAY_THRESHOLD_150MS {
            // Elevated but unconfirmed: no change, and no cooldown either, so a
            // confirmation on the next reply is acted on at once.
            self.reset_send_counters();
            return;
        }

        let target_ratio = self.latest_quality().ratio();
        let current_ratio = self.ratio;
        let current_bitrate = self.bitrate();

        // Calculate ratio for adding 150kbps bandwidth
        let ratio_add_150kbps = if current_bitrate > 0 {
            Some((current_bitrate + 150) as f32 * current_ratio / current_bitrate as f32)
        } else {
            None
        };

        let min = self.min_ratio();
        let mut max = target_ratio * MAX_BR_MULTIPLE;
        if current_bitrate > 0 {
            if let Some(user_cap_kbps) = self.effective_max_bitrate_kbps() {
                let cap_ratio = ((user_cap_kbps as f32 / current_bitrate as f32) * current_ratio)
                    .clamp(BR_MIN_HIGH_RESOLUTION, BR_MAX);
                max = max.max(cap_ratio);
            }
        }

        let mut v = current_ratio;

        // Three bad replies in a row confirm congestion; with a bitrate-targeted
        // encoder the bitrate is then the only thing that drains the queue, so it
        // comes down hard.  Increases need every viewer below the threshold.
        if let Some(factor) = reduction {
            v = current_ratio * factor;
        } else if max_delay < 50 {
            if dynamic_screen {
                v = current_ratio * 1.15;
            }
        } else if max_delay < 100 {
            if dynamic_screen {
                v = current_ratio * 1.1;
            }
        } else if dynamic_screen {
            v = current_ratio * 1.05;
        }

        // Limit quality increase rate for better stability
        if let Some(ratio_add_150kbps) = ratio_add_150kbps {
            if v > ratio_add_150kbps
                && ratio_add_150kbps > current_ratio
                && current_ratio >= BR_SPEED
            {
                v = ratio_add_150kbps;
            }
        }

        // Enforce explicit user-configured max bitrate ceiling (Mbps slider) in both VFR and CFR.
        if let Some(user_cap_kbps) = self.effective_max_bitrate_kbps() {
            if let Some(cap_ratio) = self.ratio_for_kbps(user_cap_kbps) {
                if cap_ratio < v {
                    v = cap_ratio;
                }
            }
        }

        // Apply active net-kernel (built-in or hot-loaded `libsolunar_net` plugin)
        // target bitrate ceiling when congestion is detected so the encoder drains
        // router queues smoothly without waiting for the 3-second legacy staircase.
        if let Some(plugin_target_kbps) = crate::net_kernel::congestion_target_bitrate_kbps() {
            if crate::net_kernel::congestion_level()
                >= solunar_transport::CONGESTION_LEVEL_ELEVATED
            {
                if let Some(plugin_ratio) = self.ratio_for_kbps(plugin_target_kbps) {
                    if plugin_ratio < v {
                        v = plugin_ratio;
                    }
                }
            }
        }

        if reduction.is_some() {
            for user in self.users.values_mut() {
                if user.delay.needs_bitrate_reduction()
                    && user.delay.replies_after_bitrate_reduction.is_none()
                {
                    // One outstanding probe may have started before the bitrate change.
                    user.delay.replies_after_bitrate_reduction =
                        Some(if v.clamp(min, max) < current_ratio {
                            0
                        } else {
                            2
                        });
                }
            }
        }
        self.ratio = v.clamp(min, max);
        self.reset_send_counters();
        self.adjust_ratio_instant = self.now();
    }

    /// Returns true when Solunar-Phase 2.0 Host convex controller is active.
    pub fn phase_v2_active(&self) -> bool {
        if let Some(ov) = self.phase_active_override {
            return ov;
        }
        #[cfg(test)]
        if self.test_now.is_some() {
            return false;
        }
        if !is_phase_v2_enabled() {
            return false;
        }
        self.users.is_empty()
            || self.users.values().any(|u| u.phase_v2_enabled.unwrap_or(true))
    }

    fn map_scene_policy(p: ScenePolicy) -> solunar_phase::ScenePolicy {
        match p {
            ScenePolicy::Office => solunar_phase::ScenePolicy::Office,
            ScenePolicy::Balanced => solunar_phase::ScenePolicy::Balanced,
            ScenePolicy::Editing => solunar_phase::ScenePolicy::Editing,
            ScenePolicy::Gaming => solunar_phase::ScenePolicy::Gaming,
        }
    }

    fn map_fps_mode(m: FpsMode) -> solunar_phase::FpsMode {
        match m {
            FpsMode::Vfr => solunar_phase::FpsMode::Vfr,
            FpsMode::Cfr => solunar_phase::FpsMode::Cfr,
        }
    }

    fn build_phase_constraints(
        &self,
        width: u32,
        height: u32,
        is_10bit: bool,
    ) -> solunar_phase::PipelineConstraints {
        let scene = self.effective_scene_policy();
        let target_fps = self.target_fps_cap().clamp(15, MAX_FPS) as f32;
        let raw_max_kbps = self
            .effective_max_bitrate_kbps()
            .unwrap_or(if scene == ScenePolicy::Office { 4_000 } else { 800_000 })
            .clamp(2_000, 1_000_000);
        let max_bitrate_kbps = if scene == ScenePolicy::Office {
            raw_max_kbps.min(5_000)
        } else {
            raw_max_kbps
        };
        let max_pacing_buffer_us = match scene {
            ScenePolicy::Balanced => 65_000,
            ScenePolicy::Gaming => 18_000,
            ScenePolicy::Office | ScenePolicy::Editing => 45_000,
        };
        solunar_phase::PipelineConstraints {
            min_bitrate_kbps: 2_000,
            max_bitrate_kbps,
            target_fps,
            min_fps: (target_fps * 0.25).clamp(15.0, 60.0),
            fps_mode: Self::map_fps_mode(self.effective_fps_mode()),
            max_pacing_buffer_us,
            width: width.max(640),
            height: height.max(360),
            is_10bit,
        }
    }

    /// Ingests a 22-byte `ClientPhaseFeedback` packet received from SLNP `PKT_PONG`.
    pub fn phase_v2_on_client_feedback(&mut self, raw_22: [u8; 22], host_now_us: u64) {
        if !self.phase_v2_active() {
            return;
        }
        let fb = solunar_phase::ClientPhaseFeedback::from_bytes(&raw_22);
        if let Some(ctrl) = self.phase_ctrl.as_mut() {
            ctrl.on_client_feedback(fb, host_now_us);
        }
    }

    /// Runs one Solunar-Phase 2.0 Host convex optimization step from live encoder
    /// telemetry and SLNP network state, syncing `self.ratio` directly.
    pub fn phase_v2_step(
        &mut self,
        width: u32,
        height: u32,
        is_10bit: bool,
        obs: solunar_phase::HostFrameObservation,
    ) -> Option<solunar_phase::HostCodecDecision> {
        if !self.phase_v2_active() {
            return None;
        }
        let scene = Self::map_scene_policy(self.effective_scene_policy());
        let constraints = self.build_phase_constraints(width, height, is_10bit);
        let ctrl = self
            .phase_ctrl
            .get_or_insert_with(|| solunar_phase::HostPhaseController::new(scene, constraints));
        ctrl.update_constraints(scene, constraints);
        let decision = ctrl.step(&obs);
        self.phase_last_decision = Some(decision);
        if self.in_vbr_state() {
            if let Some(target_ratio) = self.ratio_for_kbps(decision.target_bitrate_kbps) {
                let min = self.min_ratio();
                self.ratio = target_ratio.clamp(min, BR_MAX);
            }
        }
        Some(decision)
    }

    /// Returns the latest `HostCodecDecision` emitted by Solunar-Phase 2.0, if any.
    pub fn phase_v2_last_decision(&self) -> Option<solunar_phase::HostCodecDecision> {
        self.phase_last_decision
    }

    /// Returns live `(net_rtt_us, net_queue_us)` derived from active viewers' RTT
    /// baselines, exponentially decayed 1Hz TestDelay excess queue, and exponentially
    /// decayed send-stall impulses (zero-order 1-3s square-wave stretching removed so
    /// isolated ~200ms AWDL scans preserve their true physical duration).
    pub fn phase_v2_network_timing_us(&self) -> (u32, u32) {
        let mut min_rtt_ms: Option<u32> = None;
        let mut max_queue_ms: f32 = 0.0;
        for user in self.users.values() {
            let base = user.delay.rtt_calculator.get_rtt();
            let latest = user.delay.delay_history.back().copied();
            if let Some(rtt) = base.or(latest) {
                min_rtt_ms = Some(min_rtt_ms.map_or(rtt, |cur| cur.min(rtt)));
            }
            if let (Some(latest_ms), Some(base_ms)) = (latest, base) {
                let raw_excess_ms = latest_ms.saturating_sub(base_ms) as f32;
                let age_s = user
                    .delay
                    .last_delay_instant
                    .map(|t| self.since(t).as_secs_f32())
                    .unwrap_or(0.0);
                // Cap unrefreshed 1Hz snapshot above solver saturation (35ms) and decay
                // continuously (tau = 0.12s) so a single 200ms AWDL hit never stretches
                // into a 1.0s flat-top congestion square wave.
                let decayed_ms = raw_excess_ms.min(35.0) * (-age_s / 0.12).exp();
                max_queue_ms = max_queue_ms.max(decayed_ms);
            }
        }
        if let Some(stall_at) = self.last_send_stall_instant {
            let age_s = self.since(stall_at).as_secs_f32();
            let peak_ms = (self.last_send_stall_ms as f32 * 0.10).clamp(8.0, 25.0);
            let decayed_stall_ms = peak_ms * (-age_s / 0.18).exp();
            max_queue_ms = max_queue_ms.max(decayed_stall_ms);
        }
        let rtt_us = min_rtt_ms.unwrap_or(0).saturating_mul(1_000);
        let queue_us = (max_queue_ms * 1_000.0).round() as u32;
        (rtt_us, queue_us)
    }

    // Adjust fps based on network delay and user response time
    fn adjust_fps(&mut self) {
        let highest_fps = self.highest_fps();
        let phase_v2 = self.phase_v2_active();
        // Get minimum fps from all users; Phase 2.0 bypasses the legacy 15fps cold-start floor.
        let mut fps = self
            .users
            .iter()
            .map(|u| {
                u.1.delay
                    .fps
                    .unwrap_or(if phase_v2 { u.1.fps_cap() } else { INIT_FPS })
            })
            .min()
            .unwrap_or(if phase_v2 { highest_fps } else { INIT_FPS });

        // Legacy QoS holds viewers at INIT_FPS=15 for the first second; Phase 2.0 starts immediately.
        if !phase_v2
            && self.users.values().any(|u| {
                u.joined_at
                    .is_some_and(|joined| self.since(joined).as_secs() < 1)
            })
        {
            fps = fps.min(INIT_FPS);
        }

        // Respect hardware encode-time ceiling when the host GPU/CPU encoder is overloaded.
        if let Some(hw_cap) = self.hw_fps_cap {
            fps = fps.min(hw_cap);
        }

        // Ensure fps stays within valid range
        self.fps = fps.clamp(MIN_FPS, highest_fps);
    }
}

#[derive(Default, Debug, Clone)]
struct RttCalculator {
    baseline: Option<u32>,
    samples: VecDeque<u32>,
}

impl RttCalculator {
    const WINDOW_SAMPLES: usize = 20;
    const MAX_INCREASE_MS: u32 = 50;

    pub fn update(&mut self, delay: u32) {
        if self.samples.len() >= Self::WINDOW_SAMPLES {
            self.samples.pop_front();
        }
        self.samples.push_back(delay);
        let baseline = self.baseline.unwrap_or(delay).min(delay);
        self.baseline = Some(baseline);

        if self.samples.len() < Self::WINDOW_SAMPLES {
            return;
        }
        let half = Self::WINDOW_SAMPLES / 2;
        let older_min = self.samples.iter().take(half).min().copied();
        let recent_min = self.samples.iter().skip(half).min().copied();
        let (Some(older_min), Some(recent_min)) = (older_min, recent_min) else {
            return;
        };
        // A rising floor can be a growing queue. Allow 10 ms of probe granularity,
        // but wait for it to settle before forgetting the old baseline.
        if recent_min > older_min.saturating_add(10) {
            return;
        }
        let rise = older_min.min(recent_min).saturating_sub(baseline);
        if rise > 0 {
            self.baseline = Some(baseline + (rise / 2).clamp(1, Self::MAX_INCREASE_MS));
        }
    }

    pub fn get_rtt(&self) -> Option<u32> {
        self.baseline
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn stable_qos() -> VideoQoS {
        let mut qos = VideoQoS::default();
        qos.advance_ms(2000);
        qos.users.insert(1, UserData::default());
        for _ in 0..12 {
            qos.user_network_delay(1, 10);
        }
        assert_eq!(qos.fps(), FPS);
        qos
    }

    #[test]
    fn occasional_spikes_do_not_accumulate_congestion() {
        let mut qos = stable_qos();
        for delay in [800, 10, 10].repeat(20) {
            qos.user_network_delay(1, delay);
            assert_eq!(qos.fps(), FPS);
        }
    }

    #[test]
    fn delay_history_keeps_two_samples() {
        let mut delay = UserDelay::default();
        for sample in [1, 2, 3] {
            delay.add_delay(sample);
        }
        assert_eq!(delay.delay_history.len(), HISTORY_DELAY_LEN);
    }

    #[test]
    fn response_timeout_recovers_in_two_good_replies() {
        let mut qos = stable_qos();
        qos.user_delay_response_elapsed(1, 3000);
        assert_eq!(qos.fps(), 7);
        qos.user_network_delay(1, 3200);
        assert_eq!(
            qos.fps(),
            7,
            "the late reply belongs to the stall that was braked"
        );
        qos.user_delay_response_elapsed(1, 0);
        qos.user_network_delay(1, 10);
        assert_eq!(
            qos.fps(),
            8,
            "one good reply must not restore the full frame rate"
        );
        qos.user_network_delay(1, 10);
        assert_eq!(
            qos.fps(),
            FPS,
            "the second good reply restores the frame rate"
        );
        qos.user_network_delay(1, 10);
        assert_eq!(qos.fps(), FPS, "the third keeps the restored frame rate");
    }

    #[test]
    fn restore_aims_lower_after_a_restore_that_congested() {
        let mut qos = stable_qos();
        for _ in 0..2 {
            qos.user_network_delay(1, 1200);
        }
        assert_eq!(qos.fps(), 8);
        qos.user_network_delay(1, 10);
        qos.user_network_delay(1, 10);
        assert_eq!(qos.fps(), FPS);
        // The restored level congests at once, so the next restore aims lower.
        for _ in 0..3 {
            qos.user_network_delay(1, 400);
        }
        assert!(qos.fps() < FPS);
        qos.user_network_delay(1, 10);
        qos.user_network_delay(1, 10);
        assert!(
            qos.fps() < FPS,
            "no return to the level that failed: {}",
            qos.fps()
        );
        qos.user_network_delay(1, 10);
        assert_eq!(qos.fps(), FPS, "ordinary recovery can still reach the cap");
    }

    #[test]
    fn scene_policy_deadlines_and_hw_encode_cap() {
        let mut qos = stable_qos();
        qos.user_custom_fps(1, 120);
        qos.user_fps_mode(1, FpsMode::Cfr);
        qos.user_scene_policy(1, ScenePolicy::Gaming);
        assert_eq!(qos.effective_scene_policy().video_drop_deadline_bounds_ms(), (1200, 1800));
        assert_eq!(qos.fps(), 120);

        // Normal 12ms hardware variation must NEVER throttle 120fps.
        for _ in 0..15 {
            qos.record_encode_time_ms(12);
        }
        assert_eq!(qos.fps(), 120);

        // Catastrophic 30ms sustained SW-encoder overload should cap FPS near ~28fps.
        for _ in 0..30 {
            qos.record_encode_time_ms(30);
        }
        assert!(
            qos.fps() <= 40 && qos.fps() >= 20,
            "overloaded 30ms encoder should cap FPS near ~28fps, got {}",
            qos.fps()
        );

        // Switching custom_fps immediately clears stale hw_fps_cap.
        qos.user_custom_fps(1, 90);
        assert_eq!(qos.fps(), 90, "user_custom_fps should clear stale hw_fps_cap");
        qos.user_custom_fps(1, 120);
        for _ in 0..30 {
            qos.record_encode_time_ms(32);
        }
        assert!(qos.fps() <= 30);
        // Cooling down into 22ms (below 28ms overload) must lift out of the cap instead of stalling.
        for _ in 0..35 {
            qos.record_encode_time_ms(22);
        }
        assert!(qos.fps() > 40, "22ms encode time should recover above 40fps, got {}", qos.fps());

        // Once encoder recovers to 2ms, FPS cap lifts back to 120fps.
        for _ in 0..30 {
            qos.record_encode_time_ms(2);
        }
        assert_eq!(qos.fps(), 120, "recovered encoder should restore 120fps");

        qos.user_scene_policy(1, ScenePolicy::Editing);
        assert_eq!(qos.effective_scene_policy().video_drop_deadline_bounds_ms(), (2000, 3000));
        assert!(qos.min_ratio() >= BR_BALANCED * 0.75);

        // Regression test: repeated kbps -> ratio conversions between encoder refreshes
        // must be strictly idempotent and never compound down to 1 Mbps blur.
        qos.ratio = 13.34;
        qos.store_bitrate(44_959);
        let first = qos.ratio_for_kbps(20_000).unwrap();
        qos.ratio = first;
        let second = qos.ratio_for_kbps(20_000).unwrap();
        assert!(
            (first - second).abs() < 0.001 && first > 5.0,
            "ratio_for_kbps must be idempotent: first={first}, second={second}"
        );
    }

    #[test]
    fn phase_v2_skips_15fps_startup_lock_and_drives_convex_codec_decision() {
        let mut qos = VideoQoS::default();
        qos.phase_active_override = Some(true);
        qos.on_connection_open(1);
        qos.new_display("d0".to_string());
        qos.set_support_changing_quality("d0", true);
        qos.user_custom_fps(1, 120);
        qos.user_fps_mode(1, FpsMode::Cfr);
        qos.user_max_bitrate_kbps(1, Some(800_000));
        // Must start immediately at 120fps without the legacy 1-second INIT_FPS=15 clamp.
        assert_eq!(qos.fps(), 120);

        qos.store_bitrate(40_000);
        let mut last_br = 0u32;
        for i in 0..30u64 {
            let obs = solunar_phase::HostFrameObservation {
                frame_id: i + 1,
                capture_ts_us: (i + 1) * 16_667,
                encode_us: 2_000,
                host_convert_us: 300,
                frame_bytes: 20_000,
                frame_qp: 24,
                frame_satd: 40_000,
                is_key: i == 0,
                net_rtt_us: 1_000,
                link_bw_kbps: 2_000_000,
                slnp_target_kbps: 800_000,
                loss_permille: 0,
                net_queue_us: 0,
                input: solunar_phase::InputActivity::default(),
            };
            let dec = qos.phase_v2_step(3840, 2160, true, obs).unwrap();
            last_br = dec.target_bitrate_kbps;
        }
        assert!(
            last_br > 100_000,
            "Phase 2.0 on clean 2.5GbE LAN must ramp cleanly past legacy +150kbps staircase, got {last_br} kbps"
        );

        // Ingest 22-byte ClientPhaseFeedback and verify no panic & valid phase lock update.
        let fb = solunar_phase::ClientPhaseFeedback {
            feedback_seq: 1,
            smoothed_phase_err_us: 1_200,
            cvar_jitter_us: 800,
            decode_render_us: 1_900,
            vsync_period_us: 8_333,
            pacing_buffer_us: 1_200,
            interact_prob_q8: 200,
            missed_vsync_count: 0,
        };
        qos.phase_v2_on_client_feedback(fb.to_bytes(), 600_000);
        let dec2 = qos
            .phase_v2_step(
                3840,
                2160,
                true,
                solunar_phase::HostFrameObservation {
                    frame_id: 31,
                    capture_ts_us: 616_667,
                    encode_us: 2_000,
                    host_convert_us: 300,
                    frame_bytes: 20_000,
                    frame_qp: 24,
                    frame_satd: 40_000,
                    is_key: false,
                    net_rtt_us: 1_000,
                    link_bw_kbps: 2_000_000,
                    slnp_target_kbps: 800_000,
                    loss_permille: 0,
                    net_queue_us: 0,
                    input: solunar_phase::InputActivity::default(),
                },
            )
            .unwrap();
        assert_ne!(
            dec2.capture_phase_shift_us, 0,
            "Smith-Predictor PLL should emit non-zero capture phase nudge on 1200us phase error"
        );
    }

    #[test]
    fn phase_v2_network_timing_decays_isolated_awdl_spike_without_3s_square_wave() {
        let mut qos = VideoQoS::default();
        qos.phase_active_override = Some(true);
        qos.advance_ms(2_000);
        qos.on_connection_open(1);
        qos.new_display("d0".to_string());
        qos.set_support_changing_quality("d0", true);
        qos.user_custom_fps(1, 120);
        qos.user_fps_mode(1, FpsMode::Cfr);
        qos.user_max_bitrate_kbps(1, Some(800_000));
        qos.store_bitrate(400_000);

        // Establish clean 10ms baseline RTT.
        for _ in 0..5 {
            qos.user_network_delay(1, 10);
            qos.advance_ms(200);
        }

        // Inject an isolated 190ms AWDL scan hitting both TestDelay (200ms) and send_stall (200ms).
        qos.user_network_delay(1, 200);
        qos.record_video_send_stall(200);
        let (_, q0) = qos.phase_v2_network_timing_us();
        assert!(q0 >= 20_000, "immediate spike must be visible to 60Hz fast loop, got {q0}us");

        // After 350ms with no new stall, the impulse must have decayed below 5ms (q_sev = 0)
        // instead of holding a 12ms/190ms flat-top square wave for 1-3 seconds.
        qos.advance_ms(350);
        let (_, q350) = qos.phase_v2_network_timing_us();
        assert!(
            q350 < 4_500,
            "isolated AWDL spike must decay below 4.5ms by 350ms, got {q350}us"
        );

        // Feeding 120Hz Phase v2 steps across a 1-second window after an isolated 200ms AWDL
        // spike must NOT latch SessionLinkLearner into a weak-link lock.
        qos.user_network_delay(1, 200);
        qos.record_video_send_stall(200);
        for i in 1..=120u64 {
            let (rtt_us, queue_us) = qos.phase_v2_network_timing_us();
            let _ = qos.phase_v2_step(
                2560,
                1600,
                true,
                solunar_phase::HostFrameObservation {
                    frame_id: i,
                    capture_ts_us: i * 8_333,
                    encode_us: 1_200,
                    host_convert_us: 200,
                    frame_bytes: 300_000,
                    frame_qp: 20,
                    frame_satd: 0,
                    is_key: i == 1,
                    net_rtt_us: rtt_us,
                    link_bw_kbps: 950_000,
                    slnp_target_kbps: 800_000,
                    loss_permille: 0,
                    net_queue_us: queue_us,
                    input: solunar_phase::InputActivity::default(),
                },
            );
            qos.advance_ms(8);
        }
        let final_br = qos.phase_v2_last_decision().unwrap().target_bitrate_kbps;
        let wall_conf = qos
            .phase_ctrl
            .as_ref()
            .unwrap()
            .link_learner()
            .wall_confidence();
        assert!(
            wall_conf < 0.05 && final_br >= 300_000,
            "isolated AWDL spike must not latch learner or crush strong-Wi-Fi bitrate: wall_conf={wall_conf:.3}, br={final_br}kbps"
        );
    }

    mod adaptation;
    mod baseline;
    mod jitter;
    mod recovery;
    mod sim;
    mod smoke;
    mod startup;
}
