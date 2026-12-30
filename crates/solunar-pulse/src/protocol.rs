// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 SolunarDesk Contributors (ChuaKhunngan/SolunarDesk)

//! `SLNP` — Solunar Pulse Protocol v1 wire framing.
//!
//! Compact 24-byte header, zero IP fragmentation (max 1320B payload),
//! explicit per-lane sequence numbers, message reassembly, and 64-bit SACK bitmap.

pub const SLNP_MAGIC: [u8; 4] = *b"SLNP";
pub const SLNP_VERSION: u8 = 1;
pub const SLNP_HEADER_LEN: usize = 24;
pub const SLNP_MAX_PAYLOAD: usize = 1320;

pub const LANE_PRIMARY: u8 = 0;
pub const LANE_INPUT: u8 = 1;
pub const LANE_AUDIO: u8 = 2;
pub const LANE_VIDEO: u8 = 3;

/// Capability flags carried in `PKT_HELLO` / `PKT_HELLO_ACK` header `flags` byte.
pub const HELLO_FLAG_EXT_SACK: u8 = 1 << 0;
pub const HELLO_FLAG_AUDIO_LANE: u8 = 1 << 1;
pub const HELLO_FLAG_VIDEO_LANE: u8 = 1 << 2;
pub const HELLO_FLAG_PHASE_FEEDBACK: u8 = 1 << 3;
pub const HELLO_FLAG_PQC_HYBRID: u8 = 1 << 4;
pub const HELLO_FLAGS_V15: u8 = HELLO_FLAG_EXT_SACK | HELLO_FLAG_AUDIO_LANE;
pub const HELLO_FLAGS_V20: u8 =
    HELLO_FLAGS_V15 | HELLO_FLAG_VIDEO_LANE | HELLO_FLAG_PHASE_FEEDBACK | HELLO_FLAG_PQC_HYBRID;

/// Flag on `PKT_ACK` indicating 1024-bit extended SACK bitmap (140 bytes instead of 44).
pub const ACK_FLAG_EXT_SACK: u8 = 1 << 0;

/// Flags on `PKT_DATA` for GOP-aware video lane & stateless explicit-nonce encryption.
pub const DATA_FLAG_KEYFRAME: u8 = 1 << 0;
pub const DATA_FLAG_DISCARDABLE: u8 = 1 << 1;
pub const DATA_FLAG_EXPLICIT_NONCE: u8 = 1 << 2;

/// Flag on `PKT_PONG` indicating a 22-byte `ClientPhaseFeedback` tail payload is attached.
pub const PONG_FLAG_PHASE_FEEDBACK: u8 = 1 << 0;
pub const PONG_PHASE_FEEDBACK_LEN: usize = 22;

pub const PKT_HELLO: u8 = 0x01;
pub const PKT_HELLO_ACK: u8 = 0x02;
pub const PKT_DATA: u8 = 0x10;
pub const PKT_FEC: u8 = 0x11;
pub const PKT_ACK: u8 = 0x20;
pub const PKT_NACK: u8 = 0x21;
pub const PKT_PING: u8 = 0x30;
pub const PKT_PONG: u8 = 0x31;
pub const PKT_LANE_OPEN: u8 = 0x40;
pub const PKT_LANE_OPEN_ACK: u8 = 0x41;
pub const PKT_PATH_CHALLENGE: u8 = 0x50;
pub const PKT_PATH_RESPONSE: u8 = 0x51;

/// Minimum payload size for `PKT_PATH_CHALLENGE` / `PKT_PATH_RESPONSE`:
/// `path_id (u32 LE)` + `nonce ([u8; 16])`.
pub const PATH_CHALLENGE_MIN_LEN: usize = 20;
/// Default padded payload size (~1200B) used to detect real-MTU blackholes
/// before migrating an active SLNP session onto a candidate direct path.
pub const PATH_PROBE_MTU_PAYLOAD: usize = 1200;

/// Encodes optional 22-byte `ClientPhaseFeedback` into a `PKT_PONG` header flag + payload.
/// Legacy peers that do not negotiate `HELLO_FLAG_PHASE_FEEDBACK` receive `(0, Vec::new())`.
#[inline]
pub fn encode_pong_phase_feedback(feedback: Option<&[u8; PONG_PHASE_FEEDBACK_LEN]>) -> (u8, Vec<u8>) {
    match feedback {
        Some(bytes) => (PONG_FLAG_PHASE_FEEDBACK, bytes.to_vec()),
        None => (0, Vec::new()),
    }
}

/// Decodes a 22-byte `ClientPhaseFeedback` from a `PKT_PONG` packet when `PONG_FLAG_PHASE_FEEDBACK` is set.
#[inline]
pub fn decode_pong_phase_feedback(flags: u8, payload: &[u8]) -> Option<[u8; PONG_PHASE_FEEDBACK_LEN]> {
    if (flags & PONG_FLAG_PHASE_FEEDBACK) == 0 || payload.len() < PONG_PHASE_FEEDBACK_LEN {
        return None;
    }
    let mut out = [0u8; PONG_PHASE_FEEDBACK_LEN];
    out.copy_from_slice(&payload[..PONG_PHASE_FEEDBACK_LEN]);
    Some(out)
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct SlnpHeader {
    pub pkt_type: u8,
    pub lane_id: u8,
    pub flags: u8,
    pub seq: u32,
    pub msg_id: u32,
    pub frag_idx: u16,
    pub frag_cnt: u16,
    pub ts_us: u32,
}

impl SlnpHeader {
    pub fn encode_with_payload(&self, payload: &[u8]) -> Vec<u8> {
        let mut buf = Vec::with_capacity(SLNP_HEADER_LEN + payload.len());
        buf.extend_from_slice(&SLNP_MAGIC);
        buf.push(SLNP_VERSION);
        buf.push(self.pkt_type);
        buf.push(self.lane_id);
        buf.push(self.flags);
        buf.extend_from_slice(&self.seq.to_le_bytes());
        buf.extend_from_slice(&self.msg_id.to_le_bytes());
        buf.extend_from_slice(&self.frag_idx.to_le_bytes());
        buf.extend_from_slice(&self.frag_cnt.to_le_bytes());
        buf.extend_from_slice(&self.ts_us.to_le_bytes());
        buf.extend_from_slice(payload);
        buf
    }

    pub fn decode(raw: &[u8]) -> Option<(Self, &[u8])> {
        if raw.len() < SLNP_HEADER_LEN || raw[0..4] != SLNP_MAGIC || raw[4] != SLNP_VERSION {
            return None;
        }
        let hdr = Self {
            pkt_type: raw[5],
            lane_id: raw[6],
            flags: raw[7],
            seq: u32::from_le_bytes([raw[8], raw[9], raw[10], raw[11]]),
            msg_id: u32::from_le_bytes([raw[12], raw[13], raw[14], raw[15]]),
            frag_idx: u16::from_le_bytes([raw[16], raw[17]]),
            frag_cnt: u16::from_le_bytes([raw[18], raw[19]]),
            ts_us: u32::from_le_bytes([raw[20], raw[21], raw[22], raw[23]]),
        };
        Some((hdr, &raw[SLNP_HEADER_LEN..]))
    }
}

/// Selective ACK payload: cumulative `ack_seq` + up to 1024-packet forward SACK bitmap
/// (`[u64; 16]`). Encodes compactly as 44 bytes (256-bit) for Wi-Fi/WAN and v0.6.0 peers,
/// or 140 bytes (1024-bit) when `ACK_FLAG_EXT_SACK` is set on Wired Gigabit links!
#[derive(Clone, Copy, Debug)]
pub struct SackPayload {
    pub ack_seq: u32,
    pub sack_mask: [u64; 16],
    pub echo_ts_us: u32,
    pub rx_kbps: u32,
}

impl SackPayload {
    /// Legacy 44-byte 256-bit SACK encoding (100% compatible with v0.6.0 peers).
    pub fn encode(&self) -> [u8; 44] {
        let mut out = [0u8; 44];
        out[0..4].copy_from_slice(&self.ack_seq.to_le_bytes());
        for i in 0..4 {
            let off = 4 + i * 8;
            out[off..off + 8].copy_from_slice(&self.sack_mask[i].to_le_bytes());
        }
        out[36..40].copy_from_slice(&self.echo_ts_us.to_le_bytes());
        out[40..44].copy_from_slice(&self.rx_kbps.to_le_bytes());
        out
    }

    /// Extended 140-byte 1024-bit SACK encoding for Wired Gigabit (500+ Mbps @ 120Hz).
    pub fn encode_ext(&self) -> [u8; 140] {
        let mut out = [0u8; 140];
        out[0..4].copy_from_slice(&self.ack_seq.to_le_bytes());
        for i in 0..16 {
            let off = 4 + i * 8;
            out[off..off + 8].copy_from_slice(&self.sack_mask[i].to_le_bytes());
        }
        out[132..136].copy_from_slice(&self.echo_ts_us.to_le_bytes());
        out[136..140].copy_from_slice(&self.rx_kbps.to_le_bytes());
        out
    }

    pub fn decode(raw: &[u8]) -> Option<Self> {
        if raw.len() >= 140 {
            let mut mask = [0u64; 16];
            for i in 0..16 {
                let off = 4 + i * 8;
                mask[i] = u64::from_le_bytes([
                    raw[off],
                    raw[off + 1],
                    raw[off + 2],
                    raw[off + 3],
                    raw[off + 4],
                    raw[off + 5],
                    raw[off + 6],
                    raw[off + 7],
                ]);
            }
            return Some(Self {
                ack_seq: u32::from_le_bytes([raw[0], raw[1], raw[2], raw[3]]),
                sack_mask: mask,
                echo_ts_us: u32::from_le_bytes([raw[132], raw[133], raw[134], raw[135]]),
                rx_kbps: u32::from_le_bytes([raw[136], raw[137], raw[138], raw[139]]),
            });
        }
        if raw.len() < 44 {
            return None;
        }
        let mut mask = [0u64; 16];
        for i in 0..4 {
            let off = 4 + i * 8;
            mask[i] = u64::from_le_bytes([
                raw[off],
                raw[off + 1],
                raw[off + 2],
                raw[off + 3],
                raw[off + 4],
                raw[off + 5],
                raw[off + 6],
                raw[off + 7],
            ]);
        }
        Some(Self {
            ack_seq: u32::from_le_bytes([raw[0], raw[1], raw[2], raw[3]]),
            sack_mask: mask,
            echo_ts_us: u32::from_le_bytes([raw[36], raw[37], raw[38], raw[39]]),
            rx_kbps: u32::from_le_bytes([raw[40], raw[41], raw[42], raw[43]]),
        })
    }
}

/// Payload for `PKT_PATH_CHALLENGE` / `PKT_PATH_RESPONSE`.
///
/// Carries a caller-assigned `path_id` and 128-bit `nonce`, optionally padded
/// up to `SLNP_MAX_PAYLOAD` (typically `PATH_PROBE_MTU_PAYLOAD` = 1200B) so a
/// candidate direct path is validated for full-MTU bidirectional delivery
/// before migrating an active session.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct PathChallenge {
    pub path_id: u32,
    pub nonce: [u8; 16],
}

impl PathChallenge {
    pub fn encode(&self, target_len: usize) -> Vec<u8> {
        let len = target_len.clamp(PATH_CHALLENGE_MIN_LEN, SLNP_MAX_PAYLOAD);
        let mut out = vec![0u8; len];
        out[0..4].copy_from_slice(&self.path_id.to_le_bytes());
        out[4..20].copy_from_slice(&self.nonce);
        out
    }

    pub fn decode(raw: &[u8]) -> Option<Self> {
        if raw.len() < PATH_CHALLENGE_MIN_LEN {
            return None;
        }
        let path_id = u32::from_le_bytes([raw[0], raw[1], raw[2], raw[3]]);
        let mut nonce = [0u8; 16];
        nonce.copy_from_slice(&raw[4..20]);
        Some(Self { path_id, nonce })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ext_sack_1024_bit_roundtrip_and_v060_compat() {
        let mut mask = [0u64; 16];
        mask[0] = 0x55AA_1234_5678_9ABC;
        mask[15] = 1u64 << 63; // bit 1024
        let s = SackPayload {
            ack_seq: 42_000,
            sack_mask: mask,
            echo_ts_us: 999_111,
            rx_kbps: 495_000,
        };
        let ext = s.encode_ext();
        let dec_ext = SackPayload::decode(&ext).unwrap();
        assert_eq!(dec_ext.ack_seq, 42_000);
        assert_eq!(dec_ext.sack_mask[0], mask[0]);
        assert_eq!(dec_ext.sack_mask[15], mask[15]);
        assert_eq!(dec_ext.rx_kbps, 495_000);

        let legacy = s.encode();
        let dec_leg = SackPayload::decode(&legacy).unwrap();
        assert_eq!(dec_leg.ack_seq, 42_000);
        assert_eq!(dec_leg.sack_mask[0], mask[0]);
        assert_eq!(dec_leg.sack_mask[15], 0);
        assert_eq!(dec_leg.rx_kbps, 495_000);
    }

    #[test]
    fn path_challenge_roundtrip_and_mtu_padding() {
        let challenge = PathChallenge {
            path_id: 7,
            nonce: [0xA5; 16],
        };
        let compact = challenge.encode(0);
        assert_eq!(compact.len(), PATH_CHALLENGE_MIN_LEN);
        assert_eq!(PathChallenge::decode(&compact), Some(challenge));

        let padded = challenge.encode(PATH_PROBE_MTU_PAYLOAD);
        assert_eq!(padded.len(), PATH_PROBE_MTU_PAYLOAD);
        assert_eq!(PathChallenge::decode(&padded), Some(challenge));
        assert_eq!(PathChallenge::decode(&[0u8; 10]), None);
    }

    #[test]
    fn pong_phase_feedback_22b_roundtrip_and_legacy_compat() {
        let mut fb = [0u8; PONG_PHASE_FEEDBACK_LEN];
        for (i, b) in fb.iter_mut().enumerate() {
            *b = (i as u8).wrapping_mul(11);
        }
        let (flags, payload) = encode_pong_phase_feedback(Some(&fb));
        assert_eq!(flags, PONG_FLAG_PHASE_FEEDBACK);
        assert_eq!(payload.len(), PONG_PHASE_FEEDBACK_LEN);
        assert_eq!(decode_pong_phase_feedback(flags, &payload), Some(fb));

        let (leg_flags, leg_payload) = encode_pong_phase_feedback(None);
        assert_eq!(leg_flags, 0);
        assert!(leg_payload.is_empty());
        assert_eq!(decode_pong_phase_feedback(leg_flags, &leg_payload), None);
        assert_eq!(decode_pong_phase_feedback(PONG_FLAG_PHASE_FEEDBACK, &[1, 2, 3]), None);
    }
}
