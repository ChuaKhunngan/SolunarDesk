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

/// Selective ACK payload: cumulative `ack_seq` + 256-packet forward SACK bitmap
/// (covers ~340KB of high-BDP cross-border inflight!) + echoed `echo_ts_us` + `rx_kbps`.
#[derive(Clone, Copy, Debug)]
pub struct SackPayload {
    pub ack_seq: u32,
    pub sack_mask: [u64; 4],
    pub echo_ts_us: u32,
    pub rx_kbps: u32,
}

impl SackPayload {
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

    pub fn decode(raw: &[u8]) -> Option<Self> {
        if raw.len() < 44 {
            return None;
        }
        let mut mask = [0u64; 4];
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
