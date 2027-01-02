// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 SolunarDesk Contributors (ChuaKhunngan/SolunarDesk)

//! Full-duplex `PulseEngine` — pure-Rust transport core replacing KCP/TCP.
//!
//! Combines:
//! - Dual-lane zero-HoL multiplexing (`LANE_PRIMARY` video + `LANE_INPUT` AES-256-GCM control)
//! - Sliding-Window RLNC FEC over GF(256) (0-RTT recovery of 1-2 lost packets per window)
//! - BBRv3 explicit `RTprop` + `BtlBw` + Anti-Burst microsecond pacer + bounded BDP inflight cap
//! - 2× redundant input duplication on jittery/lossy links

use std::collections::{BTreeMap, VecDeque};
use std::sync::{
    atomic::{AtomicI64, AtomicU32, AtomicU64, AtomicU8, Ordering},
    Arc, Mutex as StdMutex,
};
use std::time::{Duration, Instant};

use aes_gcm::{
    aead::{Aead, KeyInit},
    Aes256Gcm, Nonce,
};
use bytes::Bytes;
use tokio::runtime::Runtime;
use tokio::sync::{mpsc, oneshot};

use crate::bbr::PulseBbrState;
use crate::crypto::{
    Direction, PqcClientHandshake, PqcServerHandshake, SessionKeyMaterial, StatelessExplicitCipher,
};
use crate::gf256::{FecParityPacket, RlncDecoder, RlncEncoder};
use crate::protocol::{
    decode_pong_phase_feedback, encode_pong_phase_feedback, SackPayload, SlnpHeader,
    ACK_FLAG_EXT_SACK, DATA_FLAG_DISCARDABLE, DATA_FLAG_EXPLICIT_NONCE, DATA_FLAG_KEYFRAME,
    HELLO_FLAGS_V20, HELLO_FLAG_AUDIO_LANE, HELLO_FLAG_EXT_SACK, HELLO_FLAG_PHASE_FEEDBACK,
    HELLO_FLAG_PQC_HYBRID, HELLO_FLAG_VIDEO_LANE, LANE_AUDIO, LANE_INPUT, LANE_PRIMARY,
    LANE_VIDEO, PKT_ACK, PKT_DATA, PKT_FEC, PKT_HELLO, PKT_HELLO_ACK, PKT_LANE_OPEN,
    PathChallenge, PKT_LANE_OPEN_ACK, PKT_NACK, PKT_PATH_CHALLENGE, PKT_PATH_RESPONSE,
    PKT_PING, PKT_PONG, PATH_CHALLENGE_MIN_LEN, SLNP_MAX_PAYLOAD,
};

#[derive(Clone, Copy, Debug, Default)]
pub struct PulseStatsSnapshot {
    pub tx_data_pkts: u64,
    pub tx_fec_pkts: u64,
    pub tx_retrans_pkts: u64,
    pub retx_nack: u64,
    pub retx_fast: u64,
    pub retx_rto: u64,
    pub rx_sacks: u64,
    pub inflight_pkts: u32,
    pub sack_span: u32,
    pub pacing_kbps: u32,
    pub rx_fec_recovered: u64,
    pub rtprop_us: u32,
    pub btlbw_kbps: u32,
    pub pqc_suite: u8,
}

#[derive(Default)]
pub struct PulseAtomicStats {
    pub tx_data_pkts: AtomicU64,
    pub tx_fec_pkts: AtomicU64,
    pub tx_retrans_pkts: AtomicU64,
    pub retx_nack: AtomicU64,
    pub retx_fast: AtomicU64,
    pub retx_rto: AtomicU64,
    pub rx_sacks: AtomicU64,
    pub inflight_pkts: AtomicU32,
    pub sack_span: AtomicU32,
    pub pacing_kbps: AtomicU32,
    pub rx_fec_recovered: AtomicU64,
    pub rtprop_us: AtomicU32,
    pub btlbw_kbps: AtomicU32,
    pub last_rx_ms: AtomicI64,
    pub pqc_suite: AtomicU8,
}

impl PulseAtomicStats {
    pub fn snapshot(&self) -> PulseStatsSnapshot {
        PulseStatsSnapshot {
            tx_data_pkts: self.tx_data_pkts.load(Ordering::Relaxed),
            tx_fec_pkts: self.tx_fec_pkts.load(Ordering::Relaxed),
            tx_retrans_pkts: self.tx_retrans_pkts.load(Ordering::Relaxed),
            retx_nack: self.retx_nack.load(Ordering::Relaxed),
            retx_fast: self.retx_fast.load(Ordering::Relaxed),
            retx_rto: self.retx_rto.load(Ordering::Relaxed),
            rx_sacks: self.rx_sacks.load(Ordering::Relaxed),
            inflight_pkts: self.inflight_pkts.load(Ordering::Relaxed),
            sack_span: self.sack_span.load(Ordering::Relaxed),
            pacing_kbps: self.pacing_kbps.load(Ordering::Relaxed),
            rx_fec_recovered: self.rx_fec_recovered.load(Ordering::Relaxed),
            rtprop_us: self.rtprop_us.load(Ordering::Relaxed),
            btlbw_kbps: self.btlbw_kbps.load(Ordering::Relaxed),
            pqc_suite: self.pqc_suite.load(Ordering::Relaxed),
        }
    }
}

struct InflightPkt {
    wire: Vec<u8>,
    sent_at: Instant,
    retrans_count: u8,
    sack_skip_count: u8,
}

struct PendingMsg {
    frag_cnt: usize,
    flags: u8,
    frags: Vec<Option<Vec<u8>>>,
    received: usize,
}

struct LaneRxState {
    /// Cumulative highest contiguous `seq` received (`next_expected_seq - 1`).
    next_expected_seq: u32,
    /// Out-of-order received `seq`s above `next_expected_seq`.
    ooo_seqs: BTreeMap<u32, ()>,
    /// Surgical NACK tracker: missing `seq` -> `(first_detected_at, last_nacked_at)`.
    missing_nacks: BTreeMap<u32, (Instant, Option<Instant>)>,
    /// Reassembly map: `msg_id -> PendingMsg`.
    assembling: BTreeMap<u32, PendingMsg>,
    /// Strictly ordered message delivery cursor (preserves host NaCl nonce ordering).
    next_deliver_msg_id: u32,
    /// Completed messages waiting for an earlier `msg_id`: `msg_id -> (flags, bytes)`.
    ready_msgs: BTreeMap<u32, (u8, Vec<u8>)>,
    /// Sliding-window RLNC FEC decoder (primary lane).
    fec_dec: RlncDecoder,
    /// Tracking ACK cadence.
    unacked_pkts: u32,
    last_ack_at: Instant,
    last_echo_ts_us: u32,
    /// Live receiver delivery throughput estimator.
    rx_bytes_window: u64,
    rx_window_start: Instant,
    last_rx_kbps: u32,
}

impl LaneRxState {
    fn new(now: Instant) -> Self {
        Self {
            next_expected_seq: 0,
            ooo_seqs: BTreeMap::new(),
            missing_nacks: BTreeMap::new(),
            assembling: BTreeMap::new(),
            next_deliver_msg_id: 0,
            ready_msgs: BTreeMap::new(),
            fec_dec: RlncDecoder::new(),
            unacked_pkts: 0,
            last_ack_at: now,
            last_echo_ts_us: 0,
            rx_bytes_window: 0,
            rx_window_start: now,
            last_rx_kbps: 0,
        }
    }

    fn record_seq(&mut self, seq: u32, bytes_len: usize, ts_us: u32, now: Instant) -> bool {
        self.last_echo_ts_us = ts_us;
        if self.rx_bytes_window == 0 && self.last_rx_kbps == 0 {
            // Anchor first delivery-rate window to the first actual data packet (not pre-handshake!).
            self.rx_window_start = now;
        }
        self.rx_bytes_window += bytes_len as u64;
        let elapsed_ms = now.duration_since(self.rx_window_start).as_millis() as u64;
        if elapsed_ms >= 200 {
            self.last_rx_kbps = ((self.rx_bytes_window * 8) / elapsed_ms.max(1)) as u32;
            self.rx_bytes_window = 0;
            self.rx_window_start = now;
        }
        let diff = seq.wrapping_sub(self.next_expected_seq) as i32;
        if diff < 0 {
            return false; // duplicate
        }
        if diff == 0 {
            self.missing_nacks.remove(&seq);
            self.next_expected_seq = self.next_expected_seq.wrapping_add(1);
            while self.ooo_seqs.remove(&self.next_expected_seq).is_some() {
                self.missing_nacks.remove(&self.next_expected_seq);
                self.next_expected_seq = self.next_expected_seq.wrapping_add(1);
            }
        } else {
            if self.ooo_seqs.contains_key(&seq) {
                return false; // duplicate
            }
            self.ooo_seqs.insert(seq, ());
            self.missing_nacks.remove(&seq);
            // Record any newly skipped sequence numbers for surgical 4ms NACK recovery.
            let gap = (diff as u32).min(64);
            for off in 0..gap {
                let s = self.next_expected_seq.wrapping_add(off);
                if !self.ooo_seqs.contains_key(&s) {
                    self.missing_nacks.entry(s).or_insert((now, None));
                }
            }
        }
        self.unacked_pkts += 1;
        true
    }

    /// Collect missing seqs that have waited >= 4ms (giving RLNC 0-RTT FEC first crack)
    /// and haven't been NACKed in the last `max(15ms, 1×SRTT)` (prevents duplicate WAN NACKs!).
    fn collect_due_nacks(&mut self, now: Instant, renack_cooldown: Duration) -> Vec<u32> {
        let next = self.next_expected_seq;
        self.missing_nacks
            .retain(|&s, _| (s.wrapping_sub(next) as i32) >= 0 && !self.ooo_seqs.contains_key(&s));
        let mut due = Vec::new();
        for (&seq, (first_seen, last_nack)) in self.missing_nacks.iter_mut() {
            if due.len() >= 16 {
                break;
            }
            if now.duration_since(*first_seen) < Duration::from_millis(4) {
                continue;
            }
            let ok = match last_nack {
                None => true,
                Some(t) => now.duration_since(*t) >= renack_cooldown,
            };
            if ok {
                *last_nack = Some(now);
                due.push(seq);
            }
        }
        due
    }

    fn build_sack(&self, ext_sack: bool) -> SackPayload {
        let ack_seq = self.next_expected_seq;
        let max_off = if ext_sack { 1024 } else { 256 };
        let mut mask = [0u64; 16];
        for &s in self.ooo_seqs.keys() {
            let off = s.wrapping_sub(ack_seq);
            if off >= 1 && off <= max_off {
                let bit_idx = (off - 1) as usize;
                mask[bit_idx / 64] |= 1u64 << (bit_idx % 64);
            }
        }
        SackPayload {
            ack_seq,
            sack_mask: mask,
            echo_ts_us: self.last_echo_ts_us,
            rx_kbps: self.last_rx_kbps,
        }
    }

    fn ingest_fragment(&mut self, hdr: SlnpHeader, payload: &[u8]) -> Vec<(u32, u8, Bytes)> {
        let msg_diff = hdr.msg_id.wrapping_sub(self.next_deliver_msg_id) as i32;
        if msg_diff < 0 || hdr.frag_cnt == 0 || hdr.frag_idx >= hdr.frag_cnt {
            return Vec::new();
        }
        let mut completed_msg_id: Option<u32> = None;
        if hdr.frag_cnt == 1 {
            self.ready_msgs
                .insert(hdr.msg_id, (hdr.flags, payload.to_vec()));
            completed_msg_id = Some(hdr.msg_id);
        } else {
            let entry = self.assembling.entry(hdr.msg_id).or_insert_with(|| PendingMsg {
                frag_cnt: hdr.frag_cnt as usize,
                flags: hdr.flags,
                frags: vec![None; hdr.frag_cnt as usize],
                received: 0,
            });
            let idx = hdr.frag_idx as usize;
            if idx < entry.frags.len() && entry.frags[idx].is_none() {
                entry.frags[idx] = Some(payload.to_vec());
                entry.received += 1;
            }
            if entry.received == entry.frag_cnt {
                if let Some(done) = self.assembling.remove(&hdr.msg_id) {
                    let total: usize = done.frags.iter().flatten().map(|v| v.len()).sum();
                    let mut full = Vec::with_capacity(total);
                    for f in done.frags.into_iter().flatten() {
                        full.extend_from_slice(&f);
                    }
                    self.ready_msgs.insert(hdr.msg_id, (done.flags, full));
                    completed_msg_id = Some(hdr.msg_id);
                }
            }
        }
        // GOP-safe IDR fast-forward on LANE_VIDEO: a completed keyframe immediately
        // clears any stalled older GOP fragments so lost P-frames never cause HoL stalls.
        if hdr.lane_id == LANE_VIDEO && (hdr.flags & DATA_FLAG_KEYFRAME) != 0 {
            if let Some(idr_id) = completed_msg_id {
                if (idr_id.wrapping_sub(self.next_deliver_msg_id) as i32) > 0 {
                    self.assembling
                        .retain(|&id, _| (id.wrapping_sub(idr_id) as i32) >= 0);
                    self.ready_msgs
                        .retain(|&id, _| (id.wrapping_sub(idr_id) as i32) >= 0);
                    self.next_deliver_msg_id = idr_id;
                }
            }
        }
        let mut out = Vec::new();
        while let Some((flags, msg)) = self.ready_msgs.remove(&self.next_deliver_msg_id) {
            let delivered_id = self.next_deliver_msg_id;
            self.next_deliver_msg_id = self.next_deliver_msg_id.wrapping_add(1);
            out.push((delivered_id, flags, Bytes::from(msg)));
        }
        out
    }
}

struct LaneTxState {
    next_seq: u32,
    next_msg_id: u32,
    inflight: BTreeMap<u32, InflightPkt>,
    inflight_bytes: usize,
    pending_frags: VecDeque<(SlnpHeader, Vec<u8>)>,
    fec_enc: RlncEncoder,
    /// Recent packets/retransmits for live loss_permille calculation.
    window_tx: u64,
    window_retrans: u64,
}

impl LaneTxState {
    fn new() -> Self {
        Self {
            next_seq: 0,
            next_msg_id: 0,
            inflight: BTreeMap::new(),
            inflight_bytes: 0,
            pending_frags: VecDeque::new(),
            fec_enc: RlncEncoder::new(),
            window_tx: 0,
            window_retrans: 0,
        }
    }

    fn enqueue_message(&mut self, lane_id: u8, payload: &[u8]) {
        self.enqueue_message_with_flags(lane_id, payload, 0);
    }

    fn enqueue_message_with_flags(&mut self, lane_id: u8, payload: &[u8], flags: u8) {
        let msg_id = self.next_msg_id;
        self.next_msg_id = self.next_msg_id.wrapping_add(1);
        if payload.is_empty() {
            let hdr = SlnpHeader {
                pkt_type: PKT_DATA,
                lane_id,
                flags,
                seq: 0,
                msg_id,
                frag_idx: 0,
                frag_cnt: 1,
                ts_us: 0,
            };
            self.pending_frags.push_back((hdr, Vec::new()));
            return;
        }
        let chunks: Vec<&[u8]> = payload.chunks(SLNP_MAX_PAYLOAD).collect();
        let frag_cnt = chunks.len() as u16;
        for (idx, chunk) in chunks.into_iter().enumerate() {
            let hdr = SlnpHeader {
                pkt_type: PKT_DATA,
                lane_id,
                flags,
                seq: 0,
                msg_id,
                frag_idx: idx as u16,
                frag_cnt,
                ts_us: 0,
            };
            self.pending_frags.push_back((hdr, chunk.to_vec()));
        }
    }

    /// GOP-safe video enqueue: a fresh IDR keyframe purges any unsent stale P-frame
    /// fragments so the new keyframe immediately jumps to the wire.
    #[allow(dead_code)]
    fn enqueue_video_frame(&mut self, payload: &[u8], is_keyframe: bool) {
        if is_keyframe {
            self.pending_frags.clear();
        }
        let flags = if is_keyframe {
            DATA_FLAG_KEYFRAME
        } else {
            DATA_FLAG_DISCARDABLE
        };
        self.enqueue_message_with_flags(LANE_VIDEO, payload, flags);
    }

    fn on_sack(&mut self, sack: SackPayload) -> u64 {
        let mut acked_bytes = 0u64;
        // Remove all packets strictly before cumulative ack_seq.
        let cum: Vec<u32> = self
            .inflight
            .keys()
            .copied()
            .take_while(|&s| (s.wrapping_sub(sack.ack_seq) as i32) < 0)
            .collect();
        for s in cum {
            if let Some(p) = self.inflight.remove(&s) {
                self.inflight_bytes = self.inflight_bytes.saturating_sub(p.wire.len());
                acked_bytes += p.wire.len() as u64;
            }
        }
        // Apply 256-bit SACK bitmap and increment skip counts for holes.
        if sack.sack_mask.iter().any(|&w| w != 0) {
            let mut max_sacked_off = 0u32;
            for (word_idx, &word) in sack.sack_mask.iter().enumerate() {
                if word == 0 {
                    continue;
                }
                for bit in 0..64u32 {
                    if (word & (1u64 << bit)) != 0 {
                        let off = (word_idx as u32) * 64 + bit + 1;
                        let s = sack.ack_seq.wrapping_add(off);
                        if let Some(p) = self.inflight.remove(&s) {
                            self.inflight_bytes = self.inflight_bytes.saturating_sub(p.wire.len());
                            acked_bytes += p.wire.len() as u64;
                        }
                        if off > max_sacked_off {
                            max_sacked_off = off;
                        }
                    }
                }
            }
            for (&s, pkt) in self.inflight.iter_mut() {
                let off = s.wrapping_sub(sack.ack_seq);
                if off < max_sacked_off {
                    pkt.sack_skip_count = pkt.sack_skip_count.saturating_add(1);
                }
            }
        }
        acked_bytes
    }
}

/// Pure-Rust AES-256-GCM cipher for `LANE_INPUT` (zero C / sodiumoxide dependency).
struct InputCipher {
    cipher: Aes256Gcm,
    tx_dir: u8,
    rx_dir: u8,
    tx_nonce: u64,
    rx_nonce: u64,
}

impl InputCipher {
    fn new(key_32: [u8; 32], dial: bool) -> Self {
        Self::with_domain(key_32, dial, 0)
    }

    fn with_domain(key_32: [u8; 32], dial: bool, domain_offset: u8) -> Self {
        Self {
            cipher: Aes256Gcm::new_from_slice(&key_32).expect("32-byte AES-256 key"),
            tx_dir: domain_offset + if dial { 1 } else { 2 },
            rx_dir: domain_offset + if dial { 2 } else { 1 },
            tx_nonce: 0,
            rx_nonce: 0,
        }
    }

    fn encrypt(&mut self, plaintext: &[u8]) -> Option<Vec<u8>> {
        let mut nonce_bytes = [0u8; 12];
        nonce_bytes[0] = self.tx_dir;
        nonce_bytes[4..12].copy_from_slice(&self.tx_nonce.to_le_bytes());
        self.tx_nonce = self.tx_nonce.wrapping_add(1);
        self.cipher.encrypt(Nonce::from_slice(&nonce_bytes), plaintext).ok()
    }

    fn decrypt(&mut self, ciphertext: &[u8]) -> Option<Vec<u8>> {
        let mut nonce_bytes = [0u8; 12];
        nonce_bytes[0] = self.rx_dir;
        nonce_bytes[4..12].copy_from_slice(&self.rx_nonce.to_le_bytes());
        self.rx_nonce = self.rx_nonce.wrapping_add(1);
        self.cipher.decrypt(Nonce::from_slice(&nonce_bytes), ciphertext).ok()
    }
}

/// Active lane cipher for `LANE_INPUT` and `LANE_AUDIO`:
/// - `Pqc`: FIPS 203 (`X25519 + ML-KEM-768`) + upper-layer PSK bound via HKDF-SHA256
///   into single-pass stateless explicit-nonce AES-256-GCM.
/// - `Legacy`: backward-compatible `InputCipher` when connected to a pre-PQC peer.
enum LaneCipher {
    Legacy(InputCipher),
    Pqc {
        tx: StatelessExplicitCipher,
        rx: StatelessExplicitCipher,
    },
}

impl LaneCipher {
    fn from_pqc(km: &SessionKeyMaterial, lane_id: u8, key_32: &[u8; 32], is_server: bool) -> Self {
        let lane_km = km.mix_lane_psk(lane_id, key_32);
        let (tx_dir, rx_dir) = if is_server {
            (Direction::ServerToClient, Direction::ClientToServer)
        } else {
            (Direction::ClientToServer, Direction::ServerToClient)
        };
        Self::Pqc {
            tx: lane_km.cipher_for(tx_dir),
            rx: lane_km.cipher_for(rx_dir),
        }
    }

    fn seal(&mut self, lane_id: u8, msg_id: u64, plaintext: &[u8]) -> Option<(u8, Vec<u8>)> {
        match self {
            Self::Legacy(c) => c.encrypt(plaintext).map(|ct| (0, ct)),
            Self::Pqc { tx, .. } => tx
                .seal(lane_id, msg_id, DATA_FLAG_EXPLICIT_NONCE, plaintext)
                .ok()
                .map(|ct| (DATA_FLAG_EXPLICIT_NONCE, ct)),
        }
    }

    fn open(&mut self, lane_id: u8, msg_id: u64, flags: u8, ciphertext: &[u8]) -> Option<Vec<u8>> {
        match self {
            Self::Legacy(c) => c.decrypt(ciphertext),
            Self::Pqc { rx, .. } => {
                if (flags & DATA_FLAG_EXPLICIT_NONCE) == 0 {
                    return None;
                }
                rx.open(lane_id, msg_id, flags, ciphertext).ok()
            }
        }
    }
}

pub enum EngineCmd {
    Handshake {
        is_server: bool,
        reply: oneshot::Sender<Result<PulseLaneHandle, ()>>,
    },
    OpenInputLane {
        key_32: [u8; 32],
        dial: bool,
        reply: oneshot::Sender<Result<PulseLaneHandle, ()>>,
    },
    OpenAudioLane {
        key_32: [u8; 32],
        dial: bool,
        reply: oneshot::Sender<Result<PulseLaneHandle, ()>>,
    },
    SendInput(Bytes),
    SendAudio(Bytes),
    Shutdown,
}

/// Thread-safe handle to `LANE_PRIMARY` (bounded backpressure), `LANE_INPUT` (priority 0),
/// or `LANE_AUDIO` (priority 1, independent of video HoL).
pub struct PulseLaneHandle {
    pub lane_id: u8,
    pub cmd_tx: mpsc::UnboundedSender<EngineCmd>,
    pub primary_tx: Option<mpsc::Sender<Bytes>>,
    pub rx: StdMutex<mpsc::Receiver<Option<Bytes>>>,
}

impl PulseLaneHandle {
    pub fn send(&self, data: Bytes) -> bool {
        if self.lane_id == LANE_INPUT {
            self.cmd_tx.send(EngineCmd::SendInput(data)).is_ok()
        } else if self.lane_id == LANE_AUDIO {
            self.cmd_tx.send(EngineCmd::SendAudio(data)).is_ok()
        } else if let Some(ref tx) = self.primary_tx {
            tx.blocking_send(data).is_ok()
        } else {
            false
        }
    }
}

/// Decoded `PKT_PATH_RESPONSE` observed on a `PulseSession`.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct PathResponseEvent {
    pub path_id: u32,
    pub nonce: [u8; 16],
    pub rtt_us: u32,
}

type OutboundSenderFn = Arc<dyn Fn(&[u8]) -> bool + Send + Sync + 'static>;

/// Thread-safe, hot-swappable outbound transport handle for Make-Before-Break
/// path migration (e.g. BYOR Relay <-> verified Direct UDP) without tearing
/// down PQC keys, BBR state, FEC, or active lanes.
#[derive(Clone)]
pub struct PathSwitchSender {
    active_path_id: Arc<std::sync::atomic::AtomicU32>,
    sender: Arc<StdMutex<OutboundSenderFn>>,
    path_resp_tx: mpsc::UnboundedSender<PathResponseEvent>,
}

impl PathSwitchSender {
    pub fn new<F>(
        initial_path_id: u32,
        initial_sender: F,
    ) -> (Self, mpsc::UnboundedReceiver<PathResponseEvent>)
    where
        F: Fn(&[u8]) -> bool + Send + Sync + 'static,
    {
        let (path_resp_tx, path_resp_rx) = mpsc::unbounded_channel();
        (
            Self {
                active_path_id: Arc::new(std::sync::atomic::AtomicU32::new(initial_path_id)),
                sender: Arc::new(StdMutex::new(Arc::new(initial_sender))),
                path_resp_tx,
            },
            path_resp_rx,
        )
    }

    pub fn active_path_id(&self) -> u32 {
        self.active_path_id.load(Ordering::Acquire)
    }

    /// Atomically switch outbound packets to a new verified transport path.
    pub fn switch_to<F>(&self, path_id: u32, new_sender: F)
    where
        F: Fn(&[u8]) -> bool + Send + Sync + 'static,
    {
        if let Ok(mut guard) = self.sender.lock() {
            *guard = Arc::new(new_sender);
        }
        self.active_path_id.store(path_id, Ordering::Release);
    }

    #[inline]
    pub fn send(&self, pkt: &[u8]) -> bool {
        let sender = match self.sender.lock() {
            Ok(guard) => guard.clone(),
            Err(_) => return false,
        };
        sender(pkt)
    }

    pub(crate) fn notify_path_response(&self, ev: PathResponseEvent) {
        let _ = self.path_resp_tx.send(ev);
    }
}

/// Handle to a running `PulseEngine` session.
pub struct PulseSession {
    pub datagram_in: mpsc::UnboundedSender<Bytes>,
    pub cmd_tx: mpsc::UnboundedSender<EngineCmd>,
    pub stats: Arc<PulseAtomicStats>,
    pub epoch: Instant,
}

#[cfg(windows)]
#[link(name = "winmm")]
extern "system" {
    fn timeBeginPeriod(uPeriod: u32) -> u32;
}

impl PulseSession {
    pub fn peer_silent_ms(&self) -> i64 {
        let last = self.stats.last_rx_ms.load(Ordering::Relaxed);
        if last < 0 {
            return -1;
        }
        let now = self.epoch.elapsed().as_millis() as i64;
        (now - last).max(0)
    }

    /// Spawn a `PulseSession` wired to a hot-swappable `PathSwitchSender`,
    /// returning the session handle, the switch handle, and a receiver for
    /// incoming `PKT_PATH_RESPONSE` events.
    pub fn spawn_switchable<F>(
        runtime: &Runtime,
        init_pkt: Option<Bytes>,
        bbr_shared: Arc<StdMutex<PulseBbrState>>,
        initial_path_id: u32,
        initial_sender: F,
    ) -> (Self, PathSwitchSender, mpsc::UnboundedReceiver<PathResponseEvent>)
    where
        F: Fn(&[u8]) -> bool + Send + Sync + 'static,
    {
        let (switch, resp_rx) = PathSwitchSender::new(initial_path_id, initial_sender);
        let switch_for_tx = switch.clone();
        let switch_for_rx = switch.clone();
        let session = Self::spawn_inner(
            runtime,
            init_pkt,
            bbr_shared,
            move |pkt: &[u8]| switch_for_tx.send(pkt),
            Some(switch_for_rx),
        );
        (session, switch, resp_rx)
    }

    /// Encode and send a `PKT_PATH_CHALLENGE` (optionally padded to `target_len`,
    /// e.g. 1200B for full-MTU validation) via the given sender callback.
    pub fn send_path_challenge<F>(
        &self,
        path_id: u32,
        nonce: [u8; 16],
        target_len: usize,
        send_fn: F,
    ) -> bool
    where
        F: Fn(&[u8]) -> bool,
    {
        let hdr = SlnpHeader {
            pkt_type: PKT_PATH_CHALLENGE,
            lane_id: LANE_PRIMARY,
            flags: 0,
            seq: 0,
            msg_id: 0,
            frag_idx: 0,
            frag_cnt: 0,
            ts_us: self.epoch.elapsed().as_micros() as u32,
        };
        let payload = PathChallenge { path_id, nonce }.encode(target_len);
        send_fn(&hdr.encode_with_payload(&payload))
    }

    pub fn spawn<F>(
        runtime: &Runtime,
        init_pkt: Option<Bytes>,
        bbr_shared: Arc<StdMutex<PulseBbrState>>,
        send_datagram: F,
    ) -> Self
    where
        F: Fn(&[u8]) -> bool + Send + Sync + 'static,
    {
        Self::spawn_inner(runtime, init_pkt, bbr_shared, send_datagram, None)
    }

    fn spawn_inner<F>(
        runtime: &Runtime,
        init_pkt: Option<Bytes>,
        bbr_shared: Arc<StdMutex<PulseBbrState>>,
        send_datagram: F,
        path_switch: Option<PathSwitchSender>,
    ) -> Self
    where
        F: Fn(&[u8]) -> bool + Send + Sync + 'static,
    {
        #[cfg(windows)]
        unsafe {
            let _ = timeBeginPeriod(1);
        }
        let (datagram_in, mut dg_rx) = mpsc::unbounded_channel::<Bytes>();
        let (cmd_tx, mut cmd_rx) = mpsc::unbounded_channel::<EngineCmd>();
        // Bounded to 4 frames (~33ms at 120Hz): absorbs NVENC jitter while preserving backpressure!
        let (primary_in_tx, mut primary_in_rx) = mpsc::channel::<Bytes>(4);
        let stats = Arc::new(PulseAtomicStats::default());
        stats.last_rx_ms.store(-1, Ordering::Relaxed);
        let epoch = Instant::now();

        if let Some(pkt) = init_pkt {
            let _ = datagram_in.send(pkt);
        }

        let send_datagram = Arc::new(send_datagram);
        // Dedicated hybrid microsecond TX pacer thread: achieves ±5µs packet spacing on
        // BOTH Windows and macOS. Keep channel depth small (24 pkts = <4.5ms at 60 Mbps) so
        // `sent_at` matches actual wire departure time, and use `pacer_ready` Notify so
        // `PulseEngine` refills the pacer immediately as packets leave (zero starvation!).
        let (pacer_tx, pacer_rx) = std::sync::mpsc::sync_channel::<(Vec<u8>, u32)>(24);
        let pacer_ready = Arc::new(tokio::sync::Notify::new());
        {
            let send_pacer = send_datagram.clone();
            let pacer_ready_tx = pacer_ready.clone();
            let _ = std::thread::Builder::new()
                .name("solunar-pacer".to_string())
                .spawn(move || {
                    let mut next_tx = Instant::now();
                    while let Ok((pkt, rate_kbps)) = pacer_rx.recv() {
                        pacer_ready_tx.notify_one();
                        let now = Instant::now();
                        if next_tx > now {
                            let wait = next_tx - now;
                            if wait > Duration::from_millis(2) {
                                std::thread::sleep(wait - Duration::from_millis(2));
                            }
                            while Instant::now() < next_tx {
                                std::hint::spin_loop();
                            }
                        }
                        for _ in 0..4 {
                            if send_pacer(&pkt) {
                                break;
                            }
                            std::thread::yield_now();
                        }
                        let spacing_ns =
                            ((pkt.len() as u64) * 8_000_000) / (rate_kbps.max(1_500) as u64);
                        let now2 = Instant::now();
                        next_tx = next_tx.max(now2) + Duration::from_nanos(spacing_ns);
                    }
                });
        }

        let stats_c = stats.clone();
        let cmd_tx_c = cmd_tx.clone();
        runtime.spawn(async move {
            let mut primary_tx = LaneTxState::new();
            let mut primary_rx = LaneRxState::new(epoch);
            let mut input_tx = LaneTxState::new();
            let mut input_rx = LaneRxState::new(epoch);
            let mut audio_tx = LaneTxState::new();
            let mut audio_rx = LaneRxState::new(epoch);

            let mut primary_out_tx: Option<mpsc::Sender<Option<Bytes>>> = None;
            let mut input_out_tx: Option<mpsc::Sender<Option<Bytes>>> = None;
            let mut input_cipher: Option<LaneCipher> = None;
            let mut audio_out_tx: Option<mpsc::Sender<Option<Bytes>>> = None;
            let mut audio_cipher: Option<LaneCipher> = None;

            // NIST FIPS 203 (X25519 + ML-KEM-768) hybrid handshake & data-plane state.
            // Falls back transparently to legacy mode when talking to pre-PQC peers.
            let mut pqc_client_hs: Option<PqcClientHandshake> = None;
            let mut pqc_server_cache: Option<(Vec<u8>, Vec<u8>)> = None;
            let mut pqc_session: Option<SessionKeyMaterial> = None;
            let mut primary_pqc_tx: Option<StatelessExplicitCipher> = None;
            let mut primary_pqc_rx: Option<StatelessExplicitCipher> = None;

            let mut handshake_done = false;
            let mut is_server_role = false;
            let mut pending_handshake: Option<oneshot::Sender<Result<PulseLaneHandle, ()>>> = None;
            let mut peer_input_open = false;
            let mut peer_audio_open = false;
            let mut peer_ext_sack = false;
            let mut peer_audio_cap = false;
            let mut _peer_video_cap = false;
            let mut peer_phase_feedback = false;

            let mut tick = tokio::time::interval(Duration::from_millis(1));
            tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
            let mut last_hello_at = epoch - Duration::from_secs(1);
            let mut last_ping_at = epoch;
            let mut last_fec_flush_at = epoch;
            let mut last_primary_rto_probe_at = epoch;
            let mut dup_input_queue: VecDeque<(Instant, Vec<u8>)> = VecDeque::new();
            let tune_log_path: Option<std::path::PathBuf> =
                std::env::var("SOLUNAR_TUNING_LOG").ok().and_then(|v| {
                    let t = v.trim();
                    if t.is_empty() || t == "0" || t.eq_ignore_ascii_case("false") {
                        None
                    } else if t == "1" || t.eq_ignore_ascii_case("true") {
                        Some(std::env::temp_dir().join("solunar_pulse_tune.log"))
                    } else {
                        Some(std::path::PathBuf::from(t))
                    }
                });
            let mut last_tune_log_at = epoch;
            let mut prev_tx_pkts = 0u64;
            let mut prev_retx_nack = 0u64;
            let mut prev_retx_fast = 0u64;
            let mut prev_retx_rto = 0u64;
            let mut prev_fec_tx = 0u64;
            let mut prev_fec_rec = 0u64;

            let now_us = |ep: Instant| -> u32 { (ep.elapsed().as_micros() & 0xFFFF_FFFF) as u32 };

            let make_primary_handle = |rx: mpsc::Receiver<Option<Bytes>>| PulseLaneHandle {
                lane_id: LANE_PRIMARY,
                cmd_tx: cmd_tx_c.clone(),
                primary_tx: Some(primary_in_tx.clone()),
                rx: StdMutex::new(rx),
            };

            let flush_primary_tx = |primary_tx: &mut LaneTxState,
                                    last_fec_flush_at: &mut Instant,
                                    peer_ext_sack: bool,
                                    now: Instant| {
                let (fec_k, fec_m, inflight_cap, pacing_kbps, bypass_pacer, max_sack_span) = {
                    let mut bbr = bbr_shared.lock().unwrap();
                    bbr.live_inflight_bytes = primary_tx.inflight_bytes;
                    let (fk, fm) = bbr.fec_params();
                    let (pk, _mb) = bbr.pacing_params();
                    (
                        fk,
                        fm,
                        bbr.inflight_cap_bytes(),
                        pk,
                        bbr.should_bypass_pacer(),
                        bbr.max_sack_span(peer_ext_sack),
                    )
                };
                stats_c.pacing_kbps.store(pacing_kbps, Ordering::Relaxed);
                stats_c.inflight_pkts.store(primary_tx.inflight.len() as u32, Ordering::Relaxed);
                if let Some(&oldest) = primary_tx.inflight.keys().next() {
                    stats_c.sack_span.store(primary_tx.next_seq.wrapping_sub(oldest), Ordering::Relaxed);
                } else {
                    stats_c.sack_span.store(0, Ordering::Relaxed);
                }
                let max_burst = if bypass_pacer { 128usize } else { 64usize };
                let mut burst_sent = 0usize;
                while primary_tx.inflight_bytes < inflight_cap && burst_sent < max_burst {
                    // SACK-window invariant: 240 pkts on Wi-Fi/WAN (fits 256-bit SACK bitmap
                    // cleanly); 1024 pkts on 0%-loss Wired Gigabit / Strong Wi-Fi LAN so 500+ Mbps @ 120Hz
                    // never stalls waiting on cumulative ACKs.
                    if let Some(&oldest) = primary_tx.inflight.keys().next() {
                        if primary_tx.next_seq.wrapping_sub(oldest) >= max_sack_span {
                            break;
                        }
                    }
                    let Some((mut hdr, pay)) = primary_tx.pending_frags.pop_front() else {
                        break;
                    };
                    hdr.seq = primary_tx.next_seq;
                    hdr.ts_us = now_us(epoch);
                    let wire = hdr.encode_with_payload(&pay);
                    if bypass_pacer {
                        // Direct zero-bounce TX on clean Wired Gigabit LAN or uncongested
                        // high-rate WiFiStrong: bypasses cross-thread 24-pkt pacer queue
                        // to sustain 500-1000 Mbps @ 120Hz!
                        if !send_datagram(&wire) {
                            primary_tx.pending_frags.push_front((hdr, pay));
                            break;
                        }
                    } else if pacer_tx.try_send((wire.clone(), pacing_kbps)).is_err() {
                        primary_tx.pending_frags.push_front((hdr, pay));
                        break;
                    }
                    primary_tx.next_seq = primary_tx.next_seq.wrapping_add(1);
                    primary_tx.window_tx += 1;
                    stats_c.tx_data_pkts.fetch_add(1, Ordering::Relaxed);
                    burst_sent += 1;

                    if fec_m > 0 {
                        let is_eof_frag = hdr.frag_idx + 1 == hdr.frag_cnt;
                        let mut parities = primary_tx.fec_enc.push(hdr.seq, &wire, fec_k, fec_m);
                        // End-of-frame 0ms RLNC parity flush (capped to 1 parity to avoid +50% overhead on small 120Hz frames).
                        if is_eof_frag && parities.is_empty() && hdr.frag_cnt >= 4 {
                            parities = primary_tx.fec_enc.flush(1);
                        }
                        for parity in parities {
                            let f_hdr = SlnpHeader {
                                pkt_type: PKT_FEC,
                                lane_id: LANE_PRIMARY,
                                flags: 0,
                                seq: parity.base_seq,
                                msg_id: 0,
                                frag_idx: parity.parity_idx as u16,
                                frag_cnt: parity.group_len as u16,
                                ts_us: now_us(epoch),
                            };
                            let _ = pacer_tx.try_send((f_hdr.encode_with_payload(&parity.encode()), pacing_kbps));
                            stats_c.tx_fec_pkts.fetch_add(1, Ordering::Relaxed);
                            *last_fec_flush_at = now;
                        }
                    }

                    primary_tx.inflight_bytes += wire.len();
                    primary_tx.inflight.insert(
                        hdr.seq,
                        InflightPkt {
                            wire,
                            sent_at: now,
                            retrans_count: 0,
                            sack_skip_count: 0,
                        },
                    );
                }
            };

            loop {
                tokio::select! {
                    biased;
                    cmd = cmd_rx.recv() => match cmd {
                        Some(EngineCmd::Shutdown) | None => break,
                        Some(EngineCmd::Handshake { is_server, reply }) => {
                            is_server_role = is_server;
                            if handshake_done {
                                let (tx, rx) = mpsc::channel(256);
                                primary_out_tx = Some(tx);
                                let _ = reply.send(Ok(make_primary_handle(rx)));
                            } else {
                                if !is_server {
                                    if pqc_client_hs.is_none() {
                                        match PqcClientHandshake::new() {
                                            Ok(hs) => pqc_client_hs = Some(hs),
                                            Err(()) => {
                                                log::error!("[solunar-pulse] SLNP PQC client handshake init failed; refusing legacy fallback");
                                                let _ = reply.send(Err(()));
                                                continue;
                                            }
                                        }
                                    }
                                    pending_handshake = Some(reply);
                                    let hello_payload = pqc_client_hs.as_ref().unwrap().client_hello();
                                    let hdr = SlnpHeader {
                                        pkt_type: PKT_HELLO,
                                        lane_id: LANE_PRIMARY,
                                        flags: HELLO_FLAGS_V20,
                                        seq: 0,
                                        msg_id: 0,
                                        frag_idx: 0,
                                        frag_cnt: 0,
                                        ts_us: now_us(epoch),
                                    };
                                    let _ = send_datagram(&hdr.encode_with_payload(hello_payload));
                                    last_hello_at = Instant::now();
                                } else {
                                    pending_handshake = Some(reply);
                                    last_hello_at = Instant::now();
                                }
                            }
                        }
                        Some(EngineCmd::OpenInputLane { key_32, dial, reply }) => {
                            input_cipher = Some(match pqc_session.as_ref() {
                                Some(km) => {
                                    LaneCipher::from_pqc(km, LANE_INPUT, &key_32, is_server_role)
                                }
                                None => LaneCipher::Legacy(InputCipher::new(key_32, dial)),
                            });
                            let hdr = SlnpHeader {
                                pkt_type: if peer_input_open { PKT_LANE_OPEN_ACK } else { PKT_LANE_OPEN },
                                lane_id: LANE_INPUT,
                                flags: 0,
                                seq: 0,
                                msg_id: 0,
                                frag_idx: 0,
                                frag_cnt: 0,
                                ts_us: now_us(epoch),
                            };
                            let _ = send_datagram(&hdr.encode_with_payload(&[]));
                            let (tx, rx) = mpsc::channel(256);
                            input_out_tx = Some(tx);
                            let _ = reply.send(Ok(PulseLaneHandle {
                                lane_id: LANE_INPUT,
                                cmd_tx: cmd_tx_c.clone(),
                                primary_tx: None,
                                rx: StdMutex::new(rx),
                            }));
                        }
                        Some(EngineCmd::OpenAudioLane { key_32, dial, reply }) => {
                            if !peer_audio_cap {
                                let _ = reply.send(Err(()));
                            } else {
                                // Domain offset 2 -> tx_dir/rx_dir = 3/4, strictly disjoint from LANE_INPUT (1/2).
                                audio_cipher = Some(match pqc_session.as_ref() {
                                    Some(km) => {
                                        LaneCipher::from_pqc(km, LANE_AUDIO, &key_32, is_server_role)
                                    }
                                    None => {
                                        LaneCipher::Legacy(InputCipher::with_domain(key_32, dial, 2))
                                    }
                                });
                                let hdr = SlnpHeader {
                                    pkt_type: if peer_audio_open { PKT_LANE_OPEN_ACK } else { PKT_LANE_OPEN },
                                    lane_id: LANE_AUDIO,
                                    flags: 0,
                                    seq: 0,
                                    msg_id: 0,
                                    frag_idx: 0,
                                    frag_cnt: 0,
                                    ts_us: now_us(epoch),
                                };
                                let _ = send_datagram(&hdr.encode_with_payload(&[]));
                                let (tx, rx) = mpsc::channel(256);
                                audio_out_tx = Some(tx);
                                let _ = reply.send(Ok(PulseLaneHandle {
                                    lane_id: LANE_AUDIO,
                                    cmd_tx: cmd_tx_c.clone(),
                                    primary_tx: None,
                                    rx: StdMutex::new(rx),
                                }));
                            }
                        }
                        Some(EngineCmd::SendAudio(data)) => {
                            let msg_id = audio_tx.next_msg_id as u64;
                            let (flags, enc) = match audio_cipher.as_mut() {
                                Some(c) => match c.seal(LANE_AUDIO, msg_id, &data) {
                                    Some(v) => v,
                                    None => continue,
                                },
                                None => (0, data.to_vec()),
                            };
                            audio_tx.enqueue_message_with_flags(LANE_AUDIO, &enc, flags);
                            // Priority-1 immediate unpaced flush for LANE_AUDIO (zero video HoL!).
                            let now = Instant::now();
                            while let Some((mut hdr, pay)) = audio_tx.pending_frags.pop_front() {
                                hdr.seq = audio_tx.next_seq;
                                audio_tx.next_seq = audio_tx.next_seq.wrapping_add(1);
                                hdr.ts_us = now_us(epoch);
                                let wire = hdr.encode_with_payload(&pay);
                                let _ = send_datagram(&wire);
                                audio_tx.inflight_bytes += wire.len();
                                audio_tx.inflight.insert(
                                    hdr.seq,
                                    InflightPkt {
                                        wire,
                                        sent_at: now,
                                        retrans_count: 0,
                                        sack_skip_count: 0,
                                    },
                                );
                            }
                        }
                        Some(EngineCmd::SendInput(data)) => {
                            let msg_id = input_tx.next_msg_id as u64;
                            let (flags, enc) = match input_cipher.as_mut() {
                                Some(c) => match c.seal(LANE_INPUT, msg_id, &data) {
                                    Some(v) => v,
                                    None => continue,
                                },
                                None => (0, data.to_vec()),
                            };
                            input_tx.enqueue_message_with_flags(LANE_INPUT, &enc, flags);
                            // Immediate zero-timer-wait flush for LANE_INPUT!
                            let now = Instant::now();
                            let dup_input = bbr_shared.lock().map(|b| b.should_duplicate_input()).unwrap_or(false);
                            while let Some((mut hdr, pay)) = input_tx.pending_frags.pop_front() {
                                hdr.seq = input_tx.next_seq;
                                input_tx.next_seq = input_tx.next_seq.wrapping_add(1);
                                hdr.ts_us = now_us(epoch);
                                let wire = hdr.encode_with_payload(&pay);
                                let _ = send_datagram(&wire);
                                if dup_input {
                                    dup_input_queue.push_back((now + Duration::from_millis(2), wire.clone()));
                                }
                                input_tx.inflight_bytes += wire.len();
                                input_tx.inflight.insert(
                                    hdr.seq,
                                    InflightPkt {
                                        wire,
                                        sent_at: now,
                                        retrans_count: 0,
                                        sack_skip_count: 0,
                                    },
                                );
                            }
                        }
                    },

                    // Bounded backpressure intake for LANE_PRIMARY:
                    // only accepts the next frame once pending_frags is drained, then IMMEDIATELY transmits!
                    maybe_frame = primary_in_rx.recv(), if handshake_done && primary_tx.pending_frags.is_empty() => {
                        if let Some(data) = maybe_frame {
                            if let Some(ref tx_cipher) = primary_pqc_tx {
                                let msg_id = primary_tx.next_msg_id as u64;
                                if let Ok(ct) = tx_cipher.seal(
                                    LANE_PRIMARY,
                                    msg_id,
                                    DATA_FLAG_EXPLICIT_NONCE,
                                    &data,
                                ) {
                                    primary_tx.enqueue_message_with_flags(
                                        LANE_PRIMARY,
                                        &ct,
                                        DATA_FLAG_EXPLICIT_NONCE,
                                    );
                                    flush_primary_tx(&mut primary_tx, &mut last_fec_flush_at, peer_ext_sack, Instant::now());
                                }
                            } else {
                                primary_tx.enqueue_message(LANE_PRIMARY, &data);
                                flush_primary_tx(&mut primary_tx, &mut last_fec_flush_at, peer_ext_sack, Instant::now());
                            }
                        }
                    },

                    // Instant wakeup as soon as `solunar-pacer` drains a slot (zero pacer starvation!).
                    _ = pacer_ready.notified(), if handshake_done && !primary_tx.pending_frags.is_empty() => {
                        flush_primary_tx(&mut primary_tx, &mut last_fec_flush_at, peer_ext_sack, Instant::now());
                    },

                    dg = dg_rx.recv() => {
                        let Some(raw) = dg else { break; };
                        let now = Instant::now();
                        let Some((hdr, payload)) = SlnpHeader::decode(&raw) else {
                            continue;
                        };
                        stats_c.last_rx_ms.store(epoch.elapsed().as_millis() as i64, Ordering::Relaxed);

                        match hdr.pkt_type {
                            PKT_HELLO => {
                                if (hdr.flags & HELLO_FLAG_PQC_HYBRID) == 0 || payload.is_empty() {
                                    log::warn!("[solunar-pulse] SLNP rejected non-PQC PKT_HELLO (possible PQ downgrade attempt)");
                                    continue;
                                }
                                let mut ack_payload: Vec<u8> = Vec::new();
                                if let Some((ref cached_cli, ref cached_srv)) = pqc_server_cache {
                                    if cached_cli.as_slice() == payload {
                                        ack_payload = cached_srv.clone();
                                    }
                                }
                                if ack_payload.is_empty() && pqc_session.is_none() {
                                    match PqcServerHandshake::respond(payload) {
                                        Ok((srv_hello, km)) => {
                                            stats_c.pqc_suite.store(km.suite.as_u8(), Ordering::Relaxed);
                                            log::info!(
                                                "[solunar-pulse] SLNP v2.0 PQC active: suite=X25519+ML-KEM-768 (NIST FIPS 203, 0x{:02x}) role=server",
                                                km.suite.as_u8()
                                            );
                                            primary_pqc_tx = Some(km.cipher_for(Direction::ServerToClient));
                                            primary_pqc_rx = Some(km.cipher_for(Direction::ClientToServer));
                                            pqc_session = Some(km);
                                            pqc_server_cache = Some((payload.to_vec(), srv_hello.clone()));
                                            ack_payload = srv_hello;
                                        }
                                        Err(()) => {
                                            log::warn!("[solunar-pulse] SLNP PQC server handshake failed; ignoring malformed PKT_HELLO");
                                            continue;
                                        }
                                    }
                                }
                                if ack_payload.is_empty() {
                                    log::warn!("[solunar-pulse] SLNP ignoring mismatched PKT_HELLO after PQC session established");
                                    continue;
                                }
                                peer_ext_sack = (hdr.flags & HELLO_FLAG_EXT_SACK) != 0;
                                peer_audio_cap = (hdr.flags & HELLO_FLAG_AUDIO_LANE) != 0;
                                _peer_video_cap = (hdr.flags & HELLO_FLAG_VIDEO_LANE) != 0;
                                peer_phase_feedback = (hdr.flags & HELLO_FLAG_PHASE_FEEDBACK) != 0;
                                let ack_flags = (hdr.flags & HELLO_FLAGS_V20) | HELLO_FLAG_PQC_HYBRID;
                                let ack = SlnpHeader {
                                    pkt_type: PKT_HELLO_ACK,
                                    lane_id: LANE_PRIMARY,
                                    flags: ack_flags,
                                    seq: 0,
                                    msg_id: 0,
                                    frag_idx: 0,
                                    frag_cnt: 0,
                                    ts_us: hdr.ts_us,
                                };
                                let _ = send_datagram(&ack.encode_with_payload(&ack_payload));
                                if !handshake_done {
                                    handshake_done = true;
                                    if let Some(reply) = pending_handshake.take() {
                                        let (tx, rx) = mpsc::channel(256);
                                        primary_out_tx = Some(tx);
                                        let _ = reply.send(Ok(make_primary_handle(rx)));
                                    }
                                }
                            }
                            PKT_HELLO_ACK => {
                                if !handshake_done {
                                    if (hdr.flags & HELLO_FLAG_PQC_HYBRID) == 0 || payload.is_empty() {
                                        log::warn!("[solunar-pulse] SLNP rejected non-PQC PKT_HELLO_ACK (possible PQ downgrade attempt)");
                                        continue;
                                    }
                                    let Some(ref hs) = pqc_client_hs else {
                                        continue;
                                    };
                                    match hs.finish(payload) {
                                        Ok(km) => {
                                            peer_ext_sack = (hdr.flags & HELLO_FLAG_EXT_SACK) != 0;
                                            peer_audio_cap = (hdr.flags & HELLO_FLAG_AUDIO_LANE) != 0;
                                            _peer_video_cap = (hdr.flags & HELLO_FLAG_VIDEO_LANE) != 0;
                                            peer_phase_feedback = (hdr.flags & HELLO_FLAG_PHASE_FEEDBACK) != 0;
                                            let rtt_us = now_us(epoch).wrapping_sub(hdr.ts_us);
                                            if let Ok(mut bbr) = bbr_shared.lock() {
                                                bbr.on_probe_rtt_us(rtt_us, now);
                                                stats_c.rtprop_us.store(bbr.rtprop_us, Ordering::Relaxed);
                                            }
                                            stats_c.pqc_suite.store(km.suite.as_u8(), Ordering::Relaxed);
                                            log::info!(
                                                "[solunar-pulse] SLNP v2.0 PQC active: suite=X25519+ML-KEM-768 (NIST FIPS 203, 0x{:02x}) role=client",
                                                km.suite.as_u8()
                                            );
                                            primary_pqc_tx = Some(km.cipher_for(Direction::ClientToServer));
                                            primary_pqc_rx = Some(km.cipher_for(Direction::ServerToClient));
                                            pqc_session = Some(km);
                                            pqc_client_hs = None;
                                            handshake_done = true;
                                            if let Some(reply) = pending_handshake.take() {
                                                let (tx, rx) = mpsc::channel(256);
                                                primary_out_tx = Some(tx);
                                                let _ = reply.send(Ok(make_primary_handle(rx)));
                                            }
                                        }
                                        Err(()) => {
                                            log::warn!("[solunar-pulse] SLNP PQC client decapsulation failed; ignoring malformed HELLO_ACK");
                                        }
                                    }
                                }
                            }
                            PKT_LANE_OPEN => {
                                if hdr.lane_id == LANE_AUDIO {
                                    peer_audio_open = true;
                                } else {
                                    peer_input_open = true;
                                }
                                let ack = SlnpHeader {
                                    pkt_type: PKT_LANE_OPEN_ACK,
                                    lane_id: hdr.lane_id,
                                    flags: 0,
                                    seq: 0,
                                    msg_id: 0,
                                    frag_idx: 0,
                                    frag_cnt: 0,
                                    ts_us: hdr.ts_us,
                                };
                                let _ = send_datagram(&ack.encode_with_payload(&[]));
                            }
                            PKT_LANE_OPEN_ACK => {
                                if hdr.lane_id == LANE_AUDIO {
                                    peer_audio_open = true;
                                } else {
                                    peer_input_open = true;
                                }
                            }
                            PKT_PING => {
                                let fb_opt = if peer_phase_feedback {
                                    bbr_shared
                                        .lock()
                                        .ok()
                                        .and_then(|b| b.outgoing_client_phase_feedback)
                                } else {
                                    None
                                };
                                let (pong_flags, pong_payload) =
                                    encode_pong_phase_feedback(fb_opt.as_ref());
                                let pong = SlnpHeader {
                                    pkt_type: PKT_PONG,
                                    lane_id: LANE_PRIMARY,
                                    flags: pong_flags,
                                    seq: 0,
                                    msg_id: 0,
                                    frag_idx: 0,
                                    frag_cnt: 0,
                                    ts_us: hdr.ts_us,
                                };
                                let _ = send_datagram(&pong.encode_with_payload(&pong_payload));
                            }
                            PKT_PONG => {
                                let rtt_us = now_us(epoch).wrapping_sub(hdr.ts_us);
                                let phase_fb = decode_pong_phase_feedback(hdr.flags, payload);
                                if let Ok(mut bbr) = bbr_shared.lock() {
                                    bbr.on_probe_rtt_us(rtt_us, now);
                                    if let Some(fb22) = phase_fb {
                                        bbr.latest_client_phase_feedback = Some(fb22);
                                    }
                                    stats_c.rtprop_us.store(bbr.rtprop_us, Ordering::Relaxed);
                                }
                            }
                            PKT_PATH_CHALLENGE => {
                                if let Some(ch) = PathChallenge::decode(payload) {
                                    let resp_hdr = SlnpHeader {
                                        pkt_type: PKT_PATH_RESPONSE,
                                        lane_id: LANE_PRIMARY,
                                        flags: 0,
                                        seq: 0,
                                        msg_id: 0,
                                        frag_idx: 0,
                                        frag_cnt: 0,
                                        ts_us: hdr.ts_us,
                                    };
                                    let resp_payload = ch.encode(PATH_CHALLENGE_MIN_LEN);
                                    let _ = send_datagram(&resp_hdr.encode_with_payload(&resp_payload));
                                }
                            }
                            PKT_PATH_RESPONSE => {
                                if let Some(ch) = PathChallenge::decode(payload) {
                                    let rtt_us = now_us(epoch).wrapping_sub(hdr.ts_us);
                                    if let Some(ref ps) = path_switch {
                                        ps.notify_path_response(PathResponseEvent {
                                            path_id: ch.path_id,
                                            nonce: ch.nonce,
                                            rtt_us,
                                        });
                                    }
                                }
                            }
                            PKT_NACK => {
                                if !handshake_done {
                                    continue;
                                }
                                // Surgical 1-RTT retransmit of ONLY the exact missing seqs requested by peer!
                                if hdr.lane_id == LANE_PRIMARY && !payload.is_empty() {
                                    if let Ok(mut bbr) = bbr_shared.lock() {
                                        bbr.on_nack_event(now);
                                    }
                                }
                                let tx_lane = match hdr.lane_id {
                                    LANE_INPUT => &mut input_tx,
                                    LANE_AUDIO => &mut audio_tx,
                                    _ => &mut primary_tx,
                                };
                                let nack_cooldown = Duration::from_micros(
                                    bbr_shared
                                        .lock()
                                        .map(|b| b.srtt_us.max(12_000))
                                        .unwrap_or(15_000) as u64,
                                );
                                for chunk in payload.chunks_exact(4) {
                                    let seq = u32::from_le_bytes([chunk[0], chunk[1], chunk[2], chunk[3]]);
                                    if let Some(pkt) = tx_lane.inflight.get_mut(&seq) {
                                        if now.duration_since(pkt.sent_at) >= nack_cooldown {
                                            let _ = send_datagram(&pkt.wire);
                                            if hdr.lane_id == LANE_PRIMARY {
                                                tx_lane.window_retrans += 1;
                                                stats_c.tx_retrans_pkts.fetch_add(1, Ordering::Relaxed);
                                                stats_c.retx_nack.fetch_add(1, Ordering::Relaxed);
                                            }
                                            pkt.sent_at = now;
                                            pkt.retrans_count = pkt.retrans_count.saturating_add(1);
                                            pkt.sack_skip_count = 0;
                                        }
                                    }
                                }
                            }
                            PKT_ACK => {
                                if !handshake_done {
                                    continue;
                                }
                                if let Some(sack) = SackPayload::decode(payload) {
                                    let rtt_us = now_us(epoch).wrapping_sub(sack.echo_ts_us);
                                    let tx_lane = match hdr.lane_id {
                                        LANE_INPUT => &mut input_tx,
                                        LANE_AUDIO => &mut audio_tx,
                                        _ => &mut primary_tx,
                                    };
                                    tx_lane.on_sack(sack);
                                    if hdr.lane_id == LANE_PRIMARY {
                                        stats_c.rx_sacks.fetch_add(1, Ordering::Relaxed);
                                        if let Ok(mut bbr) = bbr_shared.lock() {
                                            bbr.live_inflight_bytes = tx_lane.inflight_bytes;
                                            if sack.echo_ts_us != 0 {
                                                bbr.on_rtt_sample_us(rtt_us, now);
                                            }
                                            if sack.rx_kbps > 0 {
                                                bbr.on_delivery_rate_kbps(sack.rx_kbps, now);
                                            }
                                            stats_c.rtprop_us.store(bbr.rtprop_us, Ordering::Relaxed);
                                            stats_c.btlbw_kbps.store(bbr.btlbw_kbps, Ordering::Relaxed);
                                        }
                                        // Immediately transmit more fragments as soon as SACK frees inflight!
                                        flush_primary_tx(&mut primary_tx, &mut last_fec_flush_at, peer_ext_sack, now);
                                    }
                                }
                            }
                            PKT_DATA => {
                                if !handshake_done {
                                    continue;
                                }
                                let is_input = hdr.lane_id == LANE_INPUT;
                                let is_audio = hdr.lane_id == LANE_AUDIO;
                                let rx_lane = if is_input {
                                    &mut input_rx
                                } else if is_audio {
                                    &mut audio_rx
                                } else {
                                    &mut primary_rx
                                };
                                let fresh = rx_lane.record_seq(hdr.seq, raw.len(), hdr.ts_us, now);
                                let mut delivered = Vec::new();
                                if fresh {
                                    delivered.extend(rx_lane.ingest_fragment(hdr, payload));
                                    if !is_input && !is_audio {
                                        // Feed source packet to RLNC decoder in case a parity packet arrived early!
                                        let recovered = rx_lane.fec_dec.on_source(hdr.seq, &raw);
                                        for (_r_seq, r_wire) in recovered {
                                            if let Some((r_hdr, r_pay)) = SlnpHeader::decode(&r_wire) {
                                                if rx_lane.record_seq(r_hdr.seq, r_wire.len(), r_hdr.ts_us, now) {
                                                    stats_c.rx_fec_recovered.fetch_add(1, Ordering::Relaxed);
                                                    delivered.extend(rx_lane.ingest_fragment(r_hdr, r_pay));
                                                }
                                            }
                                        }
                                    }
                                }
                                // Adaptive ACK cadence partitioned by LinkClass:
                                // - LANE_INPUT: immediate ACK (low-rate cursor/key events)
                                // - LANE_AUDIO: coalesced every 4 pkts or 20ms (avoids 50/s Wi-Fi ACK collisions)
                                // - Wired Gigabit (<1.5ms sustained): every 16 pkts or 2ms (with 1024-bit SACK!)
                                // - Strong Wi-Fi / Wired+Wi-Fi (<=6ms RTprop): every 16 pkts or 3ms (with 1024-bit SACK!)
                                // - Weak Wi-Fi: every 16 pkts or 5ms
                                // - WAN: every 16 pkts or 6ms
                                let (ack_pkts, ack_delay, use_ext_sack) = bbr_shared
                                    .lock()
                                    .map(|b| {
                                        let (p, d) = b.ack_cadence();
                                        (p, d, peer_ext_sack && b.supports_ext_sack())
                                    })
                                    .unwrap_or((32, Duration::from_millis(8), false));
                                let send_ack = if is_input {
                                    true
                                } else if is_audio {
                                    rx_lane.unacked_pkts >= 2
                                        || now.duration_since(rx_lane.last_ack_at) >= Duration::from_millis(10)
                                } else {
                                    rx_lane.unacked_pkts >= ack_pkts
                                        || now.duration_since(rx_lane.last_ack_at) >= ack_delay
                                };
                                if send_ack {
                                    let ext = use_ext_sack && hdr.lane_id == LANE_PRIMARY;
                                    let sack = rx_lane.build_sack(ext);
                                    let ack_hdr = SlnpHeader {
                                        pkt_type: PKT_ACK,
                                        lane_id: hdr.lane_id,
                                        flags: if ext { ACK_FLAG_EXT_SACK } else { 0 },
                                        seq: 0,
                                        msg_id: 0,
                                        frag_idx: 0,
                                        frag_cnt: 0,
                                        ts_us: now_us(epoch),
                                    };
                                    if ext {
                                        let _ = send_datagram(&ack_hdr.encode_with_payload(&sack.encode_ext()));
                                    } else {
                                        let _ = send_datagram(&ack_hdr.encode_with_payload(&sack.encode()));
                                    }
                                    rx_lane.unacked_pkts = 0;
                                    rx_lane.last_ack_at = now;
                                }
                                if is_input {
                                    if let Some(ref tx) = input_out_tx {
                                        for (msg_id, flags, msg) in delivered {
                                            let plain = match input_cipher.as_mut() {
                                                Some(c) => match c.open(LANE_INPUT, msg_id as u64, flags, &msg) {
                                                    Some(pt) => Bytes::from(pt),
                                                    None => continue,
                                                },
                                                None => msg,
                                            };
                                            let _ = tx.try_send(Some(plain));
                                        }
                                    }
                                } else if is_audio {
                                    if let Some(ref tx) = audio_out_tx {
                                        for (msg_id, flags, msg) in delivered {
                                            let plain = match audio_cipher.as_mut() {
                                                Some(c) => match c.open(LANE_AUDIO, msg_id as u64, flags, &msg) {
                                                    Some(pt) => Bytes::from(pt),
                                                    None => continue,
                                                },
                                                None => msg,
                                            };
                                            let _ = tx.try_send(Some(plain));
                                        }
                                    }
                                } else if let Some(ref tx) = primary_out_tx {
                                    for (msg_id, flags, msg) in delivered {
                                        let plain = match primary_pqc_rx.as_ref() {
                                            Some(c) => {
                                                if (flags & DATA_FLAG_EXPLICIT_NONCE) == 0 {
                                                    continue;
                                                }
                                                match c.open(LANE_PRIMARY, msg_id as u64, flags, &msg) {
                                                    Ok(pt) => Bytes::from(pt),
                                                    Err(()) => continue,
                                                }
                                            }
                                            None => msg,
                                        };
                                        let _ = tx.send(Some(plain)).await;
                                    }
                                }
                            }
                            PKT_FEC => {
                                if !handshake_done {
                                    continue;
                                }
                                if hdr.lane_id == LANE_PRIMARY {
                                    primary_rx.rx_bytes_window += raw.len() as u64;
                                    if let Some(parity) = FecParityPacket::decode(payload) {
                                        let recovered = primary_rx.fec_dec.on_parity(parity);
                                        let mut delivered = Vec::new();
                                        for (_r_seq, r_wire) in recovered {
                                            if let Some((r_hdr, r_pay)) = SlnpHeader::decode(&r_wire) {
                                                if primary_rx.record_seq(r_hdr.seq, r_wire.len(), r_hdr.ts_us, now) {
                                                    stats_c.rx_fec_recovered.fetch_add(1, Ordering::Relaxed);
                                                    delivered.extend(primary_rx.ingest_fragment(r_hdr, r_pay));
                                                }
                                            }
                                        }
                                        if !delivered.is_empty() {
                                            let sack = primary_rx.build_sack(false);
                                            let ack_hdr = SlnpHeader {
                                                pkt_type: PKT_ACK,
                                                lane_id: LANE_PRIMARY,
                                                flags: 0,
                                                seq: 0,
                                                msg_id: 0,
                                                frag_idx: 0,
                                                frag_cnt: 0,
                                                ts_us: now_us(epoch),
                                            };
                                            let _ = send_datagram(&ack_hdr.encode_with_payload(&sack.encode()));
                                            primary_rx.unacked_pkts = 0;
                                            primary_rx.last_ack_at = now;
                                            if let Some(ref tx) = primary_out_tx {
                                                for (msg_id, flags, msg) in delivered {
                                                    let plain = match primary_pqc_rx.as_ref() {
                                                        Some(c) => {
                                                            if (flags & DATA_FLAG_EXPLICIT_NONCE) == 0 {
                                                                continue;
                                                            }
                                                            match c.open(LANE_PRIMARY, msg_id as u64, flags, &msg) {
                                                                Ok(pt) => Bytes::from(pt),
                                                                Err(()) => continue,
                                                            }
                                                        }
                                                        None => msg,
                                                    };
                                                    let _ = tx.send(Some(plain)).await;
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                            _ => {}
                        }
                    },

                    _ = tick.tick() => {
                        let now = Instant::now();
                        // Retry HELLO until handshake completes (client side), reusing cached ephemeral PQC keys.
                        if !handshake_done && !is_server_role && pending_handshake.is_some()
                            && now.duration_since(last_hello_at) >= Duration::from_millis(50)
                        {
                            if let Some(hs) = pqc_client_hs.as_ref() {
                                let hdr = SlnpHeader {
                                    pkt_type: PKT_HELLO,
                                    lane_id: LANE_PRIMARY,
                                    flags: HELLO_FLAGS_V20,
                                    seq: 0,
                                    msg_id: 0,
                                    frag_idx: 0,
                                    frag_cnt: 0,
                                    ts_us: now_us(epoch),
                                };
                                let _ = send_datagram(&hdr.encode_with_payload(hs.client_hello()));
                                last_hello_at = now;
                            }
                        }
                        if !handshake_done {
                            continue;
                        }

                        // Periodic keepalive + pure physical-link RTT probe:
                        // 100ms during initial 8-sample warmup or weak-Wi-Fi regime for rapid
                        // queue-gradient detection; 250ms steady-state on strong/wired/WAN links.
                        let ping_interval = if bbr_shared
                            .lock()
                            .map(|b| b.probe_rtt_samples_len() < 8 || b.is_weak_wifi_regime())
                            .unwrap_or(false)
                        {
                            Duration::from_millis(100)
                        } else {
                            Duration::from_millis(250)
                        };
                        if now.duration_since(last_ping_at) >= ping_interval {
                            let ping = SlnpHeader {
                                pkt_type: PKT_PING,
                                lane_id: LANE_PRIMARY,
                                flags: 0,
                                seq: 0,
                                msg_id: 0,
                                frag_idx: 0,
                                frag_cnt: 0,
                                ts_us: now_us(epoch),
                            };
                            let _ = send_datagram(&ping.encode_with_payload(&[]));
                            last_ping_at = now;
                            // Periodically update loss_permille into BBR state.
                            if primary_tx.window_tx >= 20 {
                                let lp = ((primary_tx.window_retrans * 1000) / primary_tx.window_tx.max(1))
                                    .min(1000) as u32;
                                if let Ok(mut bbr) = bbr_shared.lock() {
                                    bbr.on_loss_update(lp);
                                }
                                primary_tx.window_tx = 0;
                                primary_tx.window_retrans = 0;
                            }
                        }

                        if let Some(ref path) = tune_log_path {
                            if now.duration_since(last_tune_log_at) >= Duration::from_secs(1) {
                                last_tune_log_at = now;
                                let snap = stats_c.snapshot();
                                let d_tx = snap.tx_data_pkts.saturating_sub(prev_tx_pkts);
                                let d_nack = snap.retx_nack.saturating_sub(prev_retx_nack);
                                let d_fast = snap.retx_fast.saturating_sub(prev_retx_fast);
                                let d_rto = snap.retx_rto.saturating_sub(prev_retx_rto);
                                let d_fec_tx = snap.tx_fec_pkts.saturating_sub(prev_fec_tx);
                                let d_fec_rec = snap.rx_fec_recovered.saturating_sub(prev_fec_rec);
                                prev_tx_pkts = snap.tx_data_pkts;
                                prev_retx_nack = snap.retx_nack;
                                prev_retx_fast = snap.retx_fast;
                                prev_retx_rto = snap.retx_rto;
                                prev_fec_tx = snap.tx_fec_pkts;
                                prev_fec_rec = snap.rx_fec_recovered;
                                if let Ok(bbr) = bbr_shared.lock() {
                                    let queue_us = bbr.srtt_us.saturating_sub(bbr.rtprop_us);
                                    let (pace_kbps, _) = bbr.pacing_params();
                                    let line = format!(
                                        "[TUNE_PULSE] t={}ms role={} link={:?} rtprop={:.1}ms srtt={:.1}ms rttvar={:.1}ms q={:.1}ms pq={:.1}ms sl={:+.1} btlbw={} safe={} rx={} tgt={:.0} ceil={:?} pace={} inflight={}/{} span={} loss_pm={} d_tx={} d_nack={} d_fast={} d_rto={} d_fec={}/{} rx_local={}\n",
                                        epoch.elapsed().as_millis(),
                                        if is_server_role { "srv" } else { "cli" },
                                        bbr.link_class(),
                                        bbr.rtprop_us as f64 / 1000.0,
                                        bbr.srtt_us as f64 / 1000.0,
                                        bbr.rttvar_us as f64 / 1000.0,
                                        queue_us as f64 / 1000.0,
                                        bbr.queue_ewma_ms,
                                        bbr.queue_slope_ms,
                                        bbr.btlbw_kbps,
                                        bbr.safe_bw_kbps,
                                        bbr.last_rx_kbps,
                                        bbr.target_bitrate_kbps,
                                        bbr.congested_ceiling_kbps.map(|v| v.round() as u32),
                                        pace_kbps,
                                        primary_tx.inflight_bytes,
                                        bbr.inflight_cap_bytes(),
                                        snap.sack_span,
                                        bbr.loss_permille,
                                        d_tx,
                                        d_nack,
                                        d_fast,
                                        d_rto,
                                        d_fec_tx,
                                        d_fec_rec,
                                        primary_rx.last_rx_kbps,
                                    );
                                    if let Ok(mut f) = std::fs::OpenOptions::new()
                                        .create(true)
                                        .append(true)
                                        .open(path)
                                    {
                                        use std::io::Write;
                                        let _ = f.write_all(line.as_bytes());
                                    }
                                }
                            }
                        }

                        // Surgical 4ms NACK emitter: recovers any packet RLNC FEC couldn't fix in 1 RTT
                        // while respecting 1×SRTT re-NACK cooldown so WAN never sends duplicate NACK storms!
                        let renack_cooldown = Duration::from_micros(
                            bbr_shared
                                .lock()
                                .map(|b| b.srtt_us.max(15_000))
                                .unwrap_or(20_000) as u64,
                        );
                        let due_nacks = primary_rx.collect_due_nacks(now, renack_cooldown);
                        if !due_nacks.is_empty() {
                            let mut nack_pay = Vec::with_capacity(due_nacks.len() * 4);
                            for s in due_nacks {
                                nack_pay.extend_from_slice(&s.to_le_bytes());
                            }
                            let nack_hdr = SlnpHeader {
                                pkt_type: PKT_NACK,
                                lane_id: LANE_PRIMARY,
                                flags: 0,
                                seq: 0,
                                msg_id: 0,
                                frag_idx: 0,
                                frag_cnt: 0,
                                ts_us: now_us(epoch),
                            };
                            let _ = send_datagram(&nack_hdr.encode_with_payload(&nack_pay));
                        }
                        // Surgical 1-RTT NACK emitter for LANE_AUDIO so a single lost Wi-Fi audio
                        // datagram recovers in ~1 RTT instead of stalling in-order delivery for 60-200ms.
                        let audio_renack_cooldown = Duration::from_micros(
                            bbr_shared
                                .lock()
                                .map(|b| b.srtt_us.max(10_000))
                                .unwrap_or(15_000) as u64,
                        );
                        let due_audio_nacks = audio_rx.collect_due_nacks(now, audio_renack_cooldown);
                        if !due_audio_nacks.is_empty() {
                            let mut nack_pay = Vec::with_capacity(due_audio_nacks.len() * 4);
                            for s in due_audio_nacks {
                                nack_pay.extend_from_slice(&s.to_le_bytes());
                            }
                            let nack_hdr = SlnpHeader {
                                pkt_type: PKT_NACK,
                                lane_id: LANE_AUDIO,
                                flags: 0,
                                seq: 0,
                                msg_id: 0,
                                frag_idx: 0,
                                frag_cnt: 0,
                                ts_us: now_us(epoch),
                            };
                            let _ = send_datagram(&nack_hdr.encode_with_payload(&nack_pay));
                        }

                        // Flush delayed ACKs using LinkClass cadence (2ms Wired, 3ms WiFiStrong, 5ms WiFi, 6ms WAN).
                        let (max_ack_delay, use_ext_sack) = bbr_shared
                            .lock()
                            .map(|b| (b.ack_cadence().1, peer_ext_sack && b.supports_ext_sack()))
                            .unwrap_or((Duration::from_millis(6), false));
                        for (lane_id, rx_lane) in [
                            (LANE_PRIMARY, &mut primary_rx),
                            (LANE_INPUT, &mut input_rx),
                            (LANE_AUDIO, &mut audio_rx),
                        ] {
                            let delay_limit = if lane_id == LANE_PRIMARY {
                                max_ack_delay
                            } else if lane_id == LANE_AUDIO {
                                Duration::from_millis(10)
                            } else {
                                Duration::from_millis(2)
                            };
                            if rx_lane.unacked_pkts > 0 && now.duration_since(rx_lane.last_ack_at) >= delay_limit {
                                let ext = use_ext_sack && lane_id == LANE_PRIMARY;
                                let sack = rx_lane.build_sack(ext);
                                let ack_hdr = SlnpHeader {
                                    pkt_type: PKT_ACK,
                                    lane_id,
                                    flags: if ext { ACK_FLAG_EXT_SACK } else { 0 },
                                    seq: 0,
                                    msg_id: 0,
                                    frag_idx: 0,
                                    frag_cnt: 0,
                                    ts_us: now_us(epoch),
                                };
                                if ext {
                                    let _ = send_datagram(&ack_hdr.encode_with_payload(&sack.encode_ext()));
                                } else {
                                    let _ = send_datagram(&ack_hdr.encode_with_payload(&sack.encode()));
                                }
                                rx_lane.unacked_pkts = 0;
                                rx_lane.last_ack_at = now;
                            }
                        }

                        // Flush any scheduled 2× duplicate input packets.
                        while let Some((due, _)) = dup_input_queue.front() {
                            if *due <= now {
                                if let Some((_, wire)) = dup_input_queue.pop_front() {
                                    let _ = send_datagram(&wire);
                                }
                            } else {
                                break;
                            }
                        }

                        let (rto_us, srtt_us, fec_m, dup_input) = {
                            let bbr = bbr_shared.lock().unwrap();
                            let (_fk, fm) = bbr.fec_params();
                            (
                                bbr.rto_us(),
                                bbr.srtt_us,
                                fm,
                                bbr.should_duplicate_input(),
                            )
                        };

                        // PRIORITY 0: Flush LANE_INPUT immediately (ZERO pacing, optional 2× redundancy!).
                        while let Some((mut hdr, pay)) = input_tx.pending_frags.pop_front() {
                            hdr.seq = input_tx.next_seq;
                            input_tx.next_seq = input_tx.next_seq.wrapping_add(1);
                            hdr.ts_us = now_us(epoch);
                            let wire = hdr.encode_with_payload(&pay);
                            let _ = send_datagram(&wire);
                            if dup_input {
                                dup_input_queue.push_back((now + Duration::from_millis(2), wire.clone()));
                            }
                            input_tx.inflight_bytes += wire.len();
                            input_tx.inflight.insert(
                                hdr.seq,
                                InflightPkt {
                                    wire,
                                    sent_at: now,
                                    retrans_count: 0,
                                    sack_skip_count: 0,
                                },
                            );
                        }

                        // PRIORITY 1: Selective SACK fast-retransmit + RFC 8985 Tail Loss Probe (TLP) + paced RTO.
                        // - Fast-retransmit (SACK-confirmed gaps) runs immediately (up to 6/tick).
                        // - RFC 8985 TLP: when a single tail packet or ACK is lost on weak Wi-Fi and no
                        //   subsequent packets trigger SACK/NACK (`inflight <= 16` or `pending_frags` empty),
                        //   send 1 surgical TLP probe at `max(2*srtt, 45ms)..90ms` instead of stalling the
                        //   entire 120Hz video stream for 260ms waiting on full RTO!
                        // - Full RTO on LANE_PRIMARY stays TLP-paced (<= 2 probes per cooldown) so a
                        //   200ms macOS AWDL scan never triggers a 100-packet retransmit storm.
                        let rto_dur = Duration::from_micros(rto_us as u64);
                        let fast_retx_age =
                            Duration::from_micros(srtt_us.saturating_add(srtt_us / 2).max(20_000) as u64);
                        let tlp_dur = Duration::from_micros(
                            srtt_us.saturating_mul(2).clamp(45_000, 90_000) as u64,
                        );
                        let rto_probe_cooldown =
                            Duration::from_micros(srtt_us.max(25_000) as u64);
                        let retx_pace_kbps = bbr_shared
                            .lock()
                            .map(|b| b.pacing_params().0)
                            .unwrap_or(25_000);
                        for (is_primary, tx_lane) in [
                            (false, &mut input_tx),
                            (false, &mut audio_tx),
                            (true, &mut primary_tx),
                        ] {
                            let mut fast_budget = 6usize;
                            let mut rto_budget = if !is_primary {
                                6usize
                            } else if now.duration_since(last_primary_rto_probe_at) >= rto_probe_cooldown {
                                2usize
                            } else {
                                0usize
                            };
                            let allow_primary_tlp = is_primary
                                && rto_budget > 0
                                && tx_lane.pending_frags.is_empty()
                                && tx_lane.inflight.len() <= 24;
                            let mut tlp_sent = false;
                            let mut sent_primary_rto = false;
                            for pkt in tx_lane.inflight.values_mut() {
                                if fast_budget == 0 && rto_budget == 0 {
                                    break;
                                }
                                let age = now.duration_since(pkt.sent_at);
                                let backoff_rto = (rto_dur * (1u32 << pkt.retrans_count.min(2)))
                                    .min(Duration::from_millis(600));
                                let fast_skip_threshold = if is_primary { 3 } else { 2 };
                                let fast_trigger = pkt.sack_skip_count >= fast_skip_threshold && age >= fast_retx_age;
                                let tlp_trigger = allow_primary_tlp
                                    && !tlp_sent
                                    && pkt.retrans_count == 0
                                    && age >= tlp_dur;
                                let rto_trigger = age >= backoff_rto;
                                if fast_trigger && fast_budget > 0 {
                                    if is_primary {
                                        if pacer_tx.try_send((pkt.wire.clone(), retx_pace_kbps)).is_err() {
                                            break;
                                        }
                                        tx_lane.window_retrans += 1;
                                        stats_c.tx_retrans_pkts.fetch_add(1, Ordering::Relaxed);
                                        stats_c.retx_fast.fetch_add(1, Ordering::Relaxed);
                                    } else {
                                        let _ = send_datagram(&pkt.wire);
                                    }
                                    pkt.sent_at = now;
                                    pkt.retrans_count = pkt.retrans_count.saturating_add(1);
                                    pkt.sack_skip_count = 0;
                                    fast_budget -= 1;
                                } else if (rto_trigger || tlp_trigger) && rto_budget > 0 {
                                    if is_primary {
                                        if tlp_trigger {
                                            // Send 1 surgical tail-loss probe directly (unpaced) for lowest recovery latency.
                                            let _ = send_datagram(&pkt.wire);
                                            tlp_sent = true;
                                        } else if pacer_tx.try_send((pkt.wire.clone(), retx_pace_kbps)).is_err() {
                                            break;
                                        }
                                        // Only count confirmed repeat-RTOs in `window_retrans`; a single
                                        // TLP probe during a Wi-Fi AWDL pause is not real packet loss.
                                        if pkt.retrans_count >= 1 {
                                            tx_lane.window_retrans += 1;
                                        }
                                        stats_c.tx_retrans_pkts.fetch_add(1, Ordering::Relaxed);
                                        stats_c.retx_rto.fetch_add(1, Ordering::Relaxed);
                                        sent_primary_rto = true;
                                    } else {
                                        let _ = send_datagram(&pkt.wire);
                                    }
                                    pkt.sent_at = now;
                                    pkt.retrans_count = pkt.retrans_count.saturating_add(1);
                                    pkt.sack_skip_count = 0;
                                    rto_budget -= 1;
                                }
                            }
                            if sent_primary_rto {
                                last_primary_rto_probe_at = now;
                            }
                        }

                        // PRIORITY 2: BBRv3-paced LANE_PRIMARY fresh video fragments (bounded BDP cap!).
                        flush_primary_tx(&mut primary_tx, &mut last_fec_flush_at, peer_ext_sack, now);

                        // Flush partial FEC group after 6ms idle so the tail of every frame is also 0-RTT protected!
                        if fec_m > 0
                            && primary_tx.pending_frags.is_empty()
                            && now.duration_since(last_fec_flush_at) >= Duration::from_millis(6)
                        {
                            let parities = primary_tx.fec_enc.flush(fec_m);
                            for parity in parities {
                                let f_hdr = SlnpHeader {
                                    pkt_type: PKT_FEC,
                                    lane_id: LANE_PRIMARY,
                                    flags: 0,
                                    seq: parity.base_seq,
                                    msg_id: 0,
                                    frag_idx: parity.parity_idx as u16,
                                    frag_cnt: parity.group_len as u16,
                                    ts_us: now_us(epoch),
                                };
                                let _ = send_datagram(&f_hdr.encode_with_payload(&parity.encode()));
                                stats_c.tx_fec_pkts.fetch_add(1, Ordering::Relaxed);
                            }
                            last_fec_flush_at = now;
                        }
                    }
                }
            }
            if let Some(ref tx) = primary_out_tx {
                let _ = tx.try_send(None);
            }
            if let Some(ref tx) = input_out_tx {
                let _ = tx.try_send(None);
            }
        });

        Self {
            datagram_in,
            cmd_tx,
            stats,
            epoch,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn video_lane_idr_clears_hol_stall_immediately_while_primary_stays_ordered() {
        let now = Instant::now();
        let mut video_rx = LaneRxState::new(now);

        // Deliver msg 0 normally
        let out0 = video_rx.ingest_fragment(
            SlnpHeader {
                pkt_type: PKT_DATA,
                lane_id: LANE_VIDEO,
                flags: DATA_FLAG_KEYFRAME,
                seq: 0,
                msg_id: 0,
                frag_idx: 0,
                frag_cnt: 1,
                ts_us: 100,
            },
            b"idr-0",
        );
        assert_eq!(out0.len(), 1);
        assert_eq!(&out0[0].2[..], b"idr-0");

        // msg 1 (P-frame) loses frag 1 of 2 -> stalled in `assembling`
        let out1 = video_rx.ingest_fragment(
            SlnpHeader {
                pkt_type: PKT_DATA,
                lane_id: LANE_VIDEO,
                flags: DATA_FLAG_DISCARDABLE,
                seq: 1,
                msg_id: 1,
                frag_idx: 0,
                frag_cnt: 2,
                ts_us: 200,
            },
            b"p1-part0",
        );
        assert!(out1.is_empty());

        // msg 2 (new IDR keyframe) arrives complete -> MUST fast-forward and clear msg 1 HoL!
        let out2 = video_rx.ingest_fragment(
            SlnpHeader {
                pkt_type: PKT_DATA,
                lane_id: LANE_VIDEO,
                flags: DATA_FLAG_KEYFRAME,
                seq: 3,
                msg_id: 2,
                frag_idx: 0,
                frag_cnt: 1,
                ts_us: 300,
            },
            b"idr-2",
        );
        assert_eq!(out2.len(), 1);
        assert_eq!(&out2[0].2[..], b"idr-2");
        assert!(video_rx.assembling.is_empty());

        // Verify LANE_PRIMARY still enforces strict ordering (never skips for NaCl compat).
        let mut primary_rx = LaneRxState::new(now);
        let p_out = primary_rx.ingest_fragment(
            SlnpHeader {
                pkt_type: PKT_DATA,
                lane_id: LANE_PRIMARY,
                flags: DATA_FLAG_KEYFRAME,
                seq: 1,
                msg_id: 1,
                frag_idx: 0,
                frag_cnt: 1,
                ts_us: 100,
            },
            b"primary-1",
        );
        assert!(p_out.is_empty());
    }

    #[test]
    fn video_lane_tx_idr_purges_stale_pending_pframes() {
        let mut tx = LaneTxState::new();
        tx.enqueue_video_frame(&vec![0xAB; 3000], false); // 3 fragments of stale P-frame
        assert_eq!(tx.pending_frags.len(), 3);

        // Fresh IDR arrives before stale P-frame leaves -> purges pending_frags!
        tx.enqueue_video_frame(b"fresh-idr", true);
        assert_eq!(tx.pending_frags.len(), 1);
        assert_eq!(tx.pending_frags[0].0.flags, DATA_FLAG_KEYFRAME);
        assert_eq!(tx.pending_frags[0].0.lane_id, LANE_VIDEO);
    }

    #[test]
    fn fips203_pqc_session_negotiates_and_encrypts_all_lanes() {
        let rt = tokio::runtime::Builder::new_multi_thread()
            .worker_threads(2)
            .enable_all()
            .build()
            .unwrap();

        let captured_wire = Arc::new(StdMutex::new(Vec::<Vec<u8>>::new()));
        let srv_in_slot: Arc<StdMutex<Option<mpsc::UnboundedSender<Bytes>>>> =
            Arc::new(StdMutex::new(None));
        let cli_in_slot: Arc<StdMutex<Option<mpsc::UnboundedSender<Bytes>>>> =
            Arc::new(StdMutex::new(None));

        let srv_in_for_cli = srv_in_slot.clone();
        let wire_for_cli = captured_wire.clone();
        let cli_sess = PulseSession::spawn(
            &rt,
            None,
            Arc::new(StdMutex::new(PulseBbrState::new(25_000))),
            move |pkt| {
                wire_for_cli.lock().unwrap().push(pkt.to_vec());
                srv_in_for_cli
                    .lock()
                    .unwrap()
                    .as_ref()
                    .map(|tx| tx.send(Bytes::copy_from_slice(pkt)).is_ok())
                    .unwrap_or(false)
            },
        );
        *cli_in_slot.lock().unwrap() = Some(cli_sess.datagram_in.clone());

        let cli_in_for_srv = cli_in_slot.clone();
        let srv_sess = PulseSession::spawn(
            &rt,
            None,
            Arc::new(StdMutex::new(PulseBbrState::new(25_000))),
            move |pkt| {
                cli_in_for_srv
                    .lock()
                    .unwrap()
                    .as_ref()
                    .map(|tx| tx.send(Bytes::copy_from_slice(pkt)).is_ok())
                    .unwrap_or(false)
            },
        );
        *srv_in_slot.lock().unwrap() = Some(srv_sess.datagram_in.clone());

        let (srv_tx, srv_rx) = oneshot::channel();
        let (cli_tx, cli_rx) = oneshot::channel();
        srv_sess
            .cmd_tx
            .send(EngineCmd::Handshake {
                is_server: true,
                reply: srv_tx,
            })
            .unwrap();
        cli_sess
            .cmd_tx
            .send(EngineCmd::Handshake {
                is_server: false,
                reply: cli_tx,
            })
            .unwrap();

        let (cli_primary, srv_primary) = rt.block_on(async {
            let c = tokio::time::timeout(Duration::from_secs(3), cli_rx)
                .await
                .unwrap()
                .unwrap()
                .unwrap();
            let s = tokio::time::timeout(Duration::from_secs(3), srv_rx)
                .await
                .unwrap()
                .unwrap()
                .unwrap();
            (c, s)
        });

        // Both peers MUST negotiate NIST FIPS 203 (X25519 + ML-KEM-768 = 0x02).
        assert_eq!(cli_sess.stats.snapshot().pqc_suite, 0x02);
        assert_eq!(srv_sess.stats.snapshot().pqc_suite, 0x02);

        // Primary lane: verify plaintext is encrypted on the wire and decrypts cleanly.
        let secret_msg = b"TOP-SECRET-SOLUNAR-FRAME-PAYLOAD-1234567890";
        assert!(cli_primary.send(Bytes::from_static(secret_msg)));
        let got_primary = rt
            .block_on(async {
                tokio::time::timeout(Duration::from_secs(2), srv_primary.rx.lock().unwrap().recv())
                    .await
            })
            .unwrap()
            .unwrap()
            .unwrap();
        assert_eq!(&got_primary[..], secret_msg);
        assert!(
            !captured_wire
                .lock()
                .unwrap()
                .iter()
                .any(|pkt| pkt.windows(secret_msg.len()).any(|w| w == secret_msg)),
            "plaintext must never appear on the wire when FIPS 203 is active"
        );

        // Input & Audio lanes: open with shared PSK and verify PQC+PSK roundtrip.
        let psk = [0x42u8; 32];
        let (ci_tx, ci_rx) = oneshot::channel();
        let (si_tx, si_rx) = oneshot::channel();
        cli_sess
            .cmd_tx
            .send(EngineCmd::OpenInputLane {
                key_32: psk,
                dial: true,
                reply: ci_tx,
            })
            .unwrap();
        srv_sess
            .cmd_tx
            .send(EngineCmd::OpenInputLane {
                key_32: psk,
                dial: false,
                reply: si_tx,
            })
            .unwrap();
        let (cli_input, srv_input) = rt.block_on(async {
            (
                ci_rx.await.unwrap().unwrap(),
                si_rx.await.unwrap().unwrap(),
            )
        });
        assert!(cli_input.send(Bytes::from_static(b"mouse-move-pqc")));
        let got_input = rt
            .block_on(async {
                tokio::time::timeout(Duration::from_secs(2), srv_input.rx.lock().unwrap().recv())
                    .await
            })
            .unwrap()
            .unwrap()
            .unwrap();
        assert_eq!(&got_input[..], b"mouse-move-pqc");

        let (ca_tx, ca_rx) = oneshot::channel();
        let (sa_tx, sa_rx) = oneshot::channel();
        cli_sess
            .cmd_tx
            .send(EngineCmd::OpenAudioLane {
                key_32: psk,
                dial: true,
                reply: ca_tx,
            })
            .unwrap();
        srv_sess
            .cmd_tx
            .send(EngineCmd::OpenAudioLane {
                key_32: psk,
                dial: false,
                reply: sa_tx,
            })
            .unwrap();
        let (cli_audio, srv_audio) = rt.block_on(async {
            (
                ca_rx.await.unwrap().unwrap(),
                sa_rx.await.unwrap().unwrap(),
            )
        });
        assert!(srv_audio.send(Bytes::from_static(b"opus-frame-pqc")));
        let got_audio = rt
            .block_on(async {
                tokio::time::timeout(Duration::from_secs(2), cli_audio.rx.lock().unwrap().recv())
                    .await
            })
            .unwrap()
            .unwrap()
            .unwrap();
        assert_eq!(&got_audio[..], b"opus-frame-pqc");

        let _ = cli_sess.cmd_tx.send(EngineCmd::Shutdown);
        let _ = srv_sess.cmd_tx.send(EngineCmd::Shutdown);
    }

    #[test]
    fn pqc_client_rejects_legacy_downgrade_hello_ack() {
        let rt = tokio::runtime::Builder::new_multi_thread()
            .worker_threads(2)
            .enable_all()
            .build()
            .unwrap();

        let cli_in_slot: Arc<StdMutex<Option<mpsc::UnboundedSender<Bytes>>>> =
            Arc::new(StdMutex::new(None));
        let cli_in_for_mock = cli_in_slot.clone();

        // Simulate an attacker / legacy server replying with an empty PKT_HELLO_ACK
        // to try to force a PQ downgrade.
        let cli_sess = PulseSession::spawn(
            &rt,
            None,
            Arc::new(StdMutex::new(PulseBbrState::new(25_000))),
            move |pkt| {
                let Some((hdr, _pay)) = SlnpHeader::decode(pkt) else {
                    return true;
                };
                if hdr.pkt_type == PKT_HELLO {
                    let ack = SlnpHeader {
                        pkt_type: PKT_HELLO_ACK,
                        lane_id: LANE_PRIMARY,
                        flags: hdr.flags & !HELLO_FLAG_PQC_HYBRID,
                        seq: 0,
                        msg_id: 0,
                        frag_idx: 0,
                        frag_cnt: 0,
                        ts_us: hdr.ts_us,
                    };
                    if let Some(tx) = cli_in_for_mock.lock().unwrap().as_ref() {
                        let _ = tx.send(Bytes::from(ack.encode_with_payload(&[])));
                    }
                }
                true
            },
        );
        *cli_in_slot.lock().unwrap() = Some(cli_sess.datagram_in.clone());

        let (cli_tx, cli_rx) = oneshot::channel();
        cli_sess
            .cmd_tx
            .send(EngineCmd::Handshake {
                is_server: false,
                reply: cli_tx,
            })
            .unwrap();

        // Fail-closed: handshake must NOT complete on an empty/non-PQC HELLO_ACK.
        let res = rt.block_on(async { tokio::time::timeout(Duration::from_millis(300), cli_rx).await });
        assert!(res.is_err(), "client must refuse PQ downgrade HELLO_ACK");
        assert_eq!(cli_sess.stats.snapshot().pqc_suite, 0);
        let _ = cli_sess.cmd_tx.send(EngineCmd::Shutdown);
    }

    #[test]
    fn pqc_server_rejects_legacy_downgrade_hello() {
        let rt = tokio::runtime::Builder::new_multi_thread()
            .worker_threads(2)
            .enable_all()
            .build()
            .unwrap();

        let ack_sent = Arc::new(AtomicU8::new(0));
        let ack_sent_c = ack_sent.clone();
        let srv_sess = PulseSession::spawn(
            &rt,
            None,
            Arc::new(StdMutex::new(PulseBbrState::new(25_000))),
            move |pkt| {
                if let Some((hdr, _pay)) = SlnpHeader::decode(pkt) {
                    if hdr.pkt_type == PKT_HELLO_ACK {
                        ack_sent_c.store(1, Ordering::Relaxed);
                    }
                }
                true
            },
        );

        let (srv_tx, srv_rx) = oneshot::channel();
        srv_sess
            .cmd_tx
            .send(EngineCmd::Handshake {
                is_server: true,
                reply: srv_tx,
            })
            .unwrap();

        // Simulate an attacker / legacy client sending an empty PKT_HELLO.
        let hello = SlnpHeader {
            pkt_type: PKT_HELLO,
            lane_id: LANE_PRIMARY,
            flags: HELLO_FLAGS_V20,
            seq: 0,
            msg_id: 0,
            frag_idx: 0,
            frag_cnt: 0,
            ts_us: 42,
        };
        let _ = srv_sess
            .datagram_in
            .send(Bytes::from(hello.encode_with_payload(&[])));

        // Fail-closed: server must ignore non-PQC HELLO and send no HELLO_ACK.
        let res = rt.block_on(async { tokio::time::timeout(Duration::from_millis(300), srv_rx).await });
        assert!(res.is_err(), "server must refuse non-PQC HELLO");
        assert_eq!(ack_sent.load(Ordering::Relaxed), 0, "server must not send HELLO_ACK");
        assert_eq!(srv_sess.stats.snapshot().pqc_suite, 0);
        let _ = srv_sess.cmd_tx.send(EngineCmd::Shutdown);
    }

    #[test]
    fn path_challenge_echo_and_hot_switch_sender() {
        let rt = Runtime::new().unwrap();
        let path_a_pkts: Arc<StdMutex<Vec<Vec<u8>>>> = Arc::new(StdMutex::new(Vec::new()));
        let path_b_pkts: Arc<StdMutex<Vec<Vec<u8>>>> = Arc::new(StdMutex::new(Vec::new()));
        let a_tx = path_a_pkts.clone();
        let b_tx = path_b_pkts.clone();

        let (sess, switch, mut resp_rx) = PulseSession::spawn_switchable(
            &rt,
            None,
            Arc::new(StdMutex::new(PulseBbrState::new(20_000))),
            1,
            move |pkt: &[u8]| {
                a_tx.lock().unwrap().push(pkt.to_vec());
                true
            },
        );
        assert_eq!(switch.active_path_id(), 1);

        // Send a 1200B padded PKT_PATH_CHALLENGE into the session and verify it
        // echoes a compact PKT_PATH_RESPONSE on Path 1 (Relay).
        let nonce = [0x42u8; 16];
        let challenge_hdr = SlnpHeader {
            pkt_type: PKT_PATH_CHALLENGE,
            lane_id: LANE_PRIMARY,
            flags: 0,
            seq: 0,
            msg_id: 0,
            frag_idx: 0,
            frag_cnt: 0,
            ts_us: 123_456,
        };
        let challenge_raw = challenge_hdr.encode_with_payload(
            &PathChallenge { path_id: 2, nonce }.encode(crate::protocol::PATH_PROBE_MTU_PAYLOAD),
        );
        let _ = sess.datagram_in.send(Bytes::from(challenge_raw));

        // Wait briefly for the engine loop to emit the echo on Path 1.
        let mut echoed = None;
        for _ in 0..40 {
            if let Some(pkt) = path_a_pkts.lock().unwrap().iter().find(|raw| {
                SlnpHeader::decode(raw)
                    .map(|(h, _)| h.pkt_type == PKT_PATH_RESPONSE)
                    .unwrap_or(false)
            }) {
                echoed = Some(pkt.clone());
                break;
            }
            std::thread::sleep(Duration::from_millis(10));
        }
        let echoed = echoed.expect("expected PKT_PATH_RESPONSE echo on path 1");
        let (eh, ep) = SlnpHeader::decode(&echoed).unwrap();
        assert_eq!(eh.pkt_type, PKT_PATH_RESPONSE);
        assert_eq!(eh.ts_us, 123_456);
        assert_eq!(
            PathChallenge::decode(ep),
            Some(PathChallenge { path_id: 2, nonce })
        );

        // Hot-switch outbound path to Path 2 (Direct) without tearing down session.
        switch.switch_to(2, move |pkt: &[u8]| {
            b_tx.lock().unwrap().push(pkt.to_vec());
            true
        });
        assert_eq!(switch.active_path_id(), 2);

        // Feed the echoed PKT_PATH_RESPONSE back in and verify event delivery.
        let _ = sess.datagram_in.send(Bytes::from(echoed));
        let ev = rt
            .block_on(async { tokio::time::timeout(Duration::from_secs(2), resp_rx.recv()).await })
            .unwrap()
            .unwrap();
        assert_eq!(ev.path_id, 2);
        assert_eq!(ev.nonce, nonce);

        // Trigger another challenge echo — it must now leave on Path 2, not Path 1.
        let a_before = path_a_pkts.lock().unwrap().len();
        let challenge_raw_2 = challenge_hdr.encode_with_payload(
            &PathChallenge { path_id: 2, nonce: [0x99u8; 16] }.encode(PATH_CHALLENGE_MIN_LEN),
        );
        let _ = sess.datagram_in.send(Bytes::from(challenge_raw_2));
        let mut on_b = false;
        for _ in 0..40 {
            if !path_b_pkts.lock().unwrap().is_empty() {
                on_b = true;
                break;
            }
            std::thread::sleep(Duration::from_millis(10));
        }
        assert!(on_b, "expected echoed packet on switched path 2");
        assert_eq!(path_a_pkts.lock().unwrap().len(), a_before);

        let _ = sess.cmd_tx.send(EngineCmd::Shutdown);
    }

    #[test]
    fn client_handshake_does_not_immediately_duplicate_hello() {
        let rt = tokio::runtime::Builder::new_multi_thread()
            .worker_threads(2)
            .enable_all()
            .build()
            .unwrap();

        let hello_count = Arc::new(AtomicU32::new(0));
        let hello_count_c = hello_count.clone();
        let cli_sess = PulseSession::spawn(
            &rt,
            None,
            Arc::new(StdMutex::new(PulseBbrState::new(25_000))),
            move |pkt| {
                if let Some((hdr, _)) = SlnpHeader::decode(pkt) {
                    if hdr.pkt_type == PKT_HELLO {
                        hello_count_c.fetch_add(1, Ordering::Relaxed);
                    }
                }
                true
            },
        );

        let (cli_tx, _cli_rx) = oneshot::channel();
        cli_sess
            .cmd_tx
            .send(EngineCmd::Handshake {
                is_server: false,
                reply: cli_tx,
            })
            .unwrap();

        // Within 25ms (< 50ms retry interval), only the initial PKT_HELLO must be sent.
        std::thread::sleep(Duration::from_millis(25));
        assert_eq!(
            hello_count.load(Ordering::Relaxed),
            1,
            "client must not fire a duplicate PKT_HELLO on the 1ms tick immediately after Handshake"
        );

        // After > 50ms total without HELLO_ACK, the normal retry should fire.
        std::thread::sleep(Duration::from_millis(55));
        assert!(
            hello_count.load(Ordering::Relaxed) >= 2,
            "client should retry PKT_HELLO after 50ms when no HELLO_ACK is received"
        );

        let _ = cli_sess.cmd_tx.send(EngineCmd::Shutdown);
    }

    #[test]
    fn early_data_before_hello_ack_is_ignored_and_recovered_after_handshake() {
        let rt = tokio::runtime::Builder::new_multi_thread()
            .worker_threads(2)
            .enable_all()
            .build()
            .unwrap();

        let srv_in_slot: Arc<StdMutex<Option<mpsc::UnboundedSender<Bytes>>>> =
            Arc::new(StdMutex::new(None));
        let cli_in_slot: Arc<StdMutex<Option<mpsc::UnboundedSender<Bytes>>>> =
            Arc::new(StdMutex::new(None));
        let hello_acks_seen = Arc::new(AtomicU32::new(0));
        let early_client_acks = Arc::new(AtomicU32::new(0));

        let srv_in_for_cli = srv_in_slot.clone();
        let hello_acks_for_cli = hello_acks_seen.clone();
        let early_acks_for_cli = early_client_acks.clone();
        let cli_sess = PulseSession::spawn(
            &rt,
            None,
            Arc::new(StdMutex::new(PulseBbrState::new(25_000))),
            move |pkt| {
                if let Some((hdr, _)) = SlnpHeader::decode(pkt) {
                    if hdr.pkt_type == PKT_ACK && hello_acks_for_cli.load(Ordering::Acquire) < 2 {
                        early_acks_for_cli.fetch_add(1, Ordering::Relaxed);
                    }
                }
                srv_in_for_cli
                    .lock()
                    .unwrap()
                    .as_ref()
                    .map(|tx| tx.send(Bytes::copy_from_slice(pkt)).is_ok())
                    .unwrap_or(false)
            },
        );
        *cli_in_slot.lock().unwrap() = Some(cli_sess.datagram_in.clone());

        let cli_in_for_srv = cli_in_slot.clone();
        let hello_acks_for_srv = hello_acks_seen.clone();
        let srv_sess = PulseSession::spawn(
            &rt,
            None,
            Arc::new(StdMutex::new(PulseBbrState::new(25_000))),
            move |pkt| {
                if let Some((hdr, _)) = SlnpHeader::decode(pkt) {
                    if hdr.pkt_type == PKT_HELLO_ACK {
                        let n = hello_acks_for_srv.fetch_add(1, Ordering::AcqRel) + 1;
                        if n == 1 {
                            // Drop the first PKT_HELLO_ACK so the server's initial PKT_DATA
                            // ("SignedId") arrives at the client before handshake completes.
                            return true;
                        }
                    }
                }
                cli_in_for_srv
                    .lock()
                    .unwrap()
                    .as_ref()
                    .map(|tx| tx.send(Bytes::copy_from_slice(pkt)).is_ok())
                    .unwrap_or(false)
            },
        );
        *srv_in_slot.lock().unwrap() = Some(srv_sess.datagram_in.clone());

        let (srv_tx, srv_rx) = oneshot::channel();
        let (cli_tx, cli_rx) = oneshot::channel();
        srv_sess
            .cmd_tx
            .send(EngineCmd::Handshake {
                is_server: true,
                reply: srv_tx,
            })
            .unwrap();
        cli_sess
            .cmd_tx
            .send(EngineCmd::Handshake {
                is_server: false,
                reply: cli_tx,
            })
            .unwrap();

        // Server completes handshake on PKT_HELLO #1 and immediately sends SignedId.
        let srv_primary = rt
            .block_on(async { tokio::time::timeout(Duration::from_secs(2), srv_rx).await })
            .unwrap()
            .unwrap()
            .unwrap();
        let signed_id = b"SIGNED-ID-FIRST-HANDSHAKE-PAYLOAD";
        assert!(srv_primary.send(Bytes::from_static(signed_id)));

        // Client completes handshake on the 50ms retry (PKT_HELLO_ACK #2) and MUST still
        // receive the server's first message cleanly via server TLP/RTO retransmission.
        let cli_primary = rt
            .block_on(async { tokio::time::timeout(Duration::from_secs(2), cli_rx).await })
            .unwrap()
            .unwrap()
            .unwrap();
        assert_eq!(
            early_client_acks.load(Ordering::Relaxed),
            0,
            "client must not ACK pre-handshake PKT_DATA"
        );

        let got = rt
            .block_on(async {
                tokio::time::timeout(Duration::from_secs(2), cli_primary.rx.lock().unwrap().recv())
                    .await
            })
            .expect("client timed out waiting for SignedId after early-data race")
            .unwrap()
            .unwrap();
        assert_eq!(&got[..], signed_id);

        let _ = cli_sess.cmd_tx.send(EngineCmd::Shutdown);
        let _ = srv_sess.cmd_tx.send(EngineCmd::Shutdown);
    }
}
