// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 SolunarDesk Contributors (ChuaKhunngan/SolunarDesk)

//! Zero-dependency wire format for `Signal v2` E2E blind-forwarded envelopes
//! and private BYOR relay tickets.
//!
//! Designed for:
//! - Platform-agnostic deployment (Cloudflare Workers + DO or standalone `solunar-server`).
//! - Crypto-agility across FIPS 203 (`ML-KEM-768`) today and planned FIPS 207 (`HQC-KEM`)
//!   without inflating UDP hole-punch packets (5–15 KB KEM blobs stay on WSS/TCP).
//! - Strict anti-abuse size caps enforced before routing or touching Durable Object state.

pub const SIGNAL_V2_MAGIC: [u8; 4] = *b"SSV2";
pub const SIGNAL_V2_VERSION: u8 = 1;

/// Maximum UTF-8 byte length of a device identifier.
pub const MAX_ID_BYTES: usize = 64;
/// Maximum size of a variable-length KEM public key / ciphertext blob.
/// Comfortably accommodates FIPS 203 ML-KEM-768 (~1.1 KB) and planned
/// FIPS 207 HQC-KEM (5–15 KB) over WSS/TCP.
pub const MAX_KEM_BLOB_BYTES: usize = 16 * 1024;
/// Hard cap on an entire encoded `SignalEnvelope` frame to block giant-frame spam.
pub const MAX_ENVELOPE_BYTES: usize = 24 * 1024;
/// Maximum UTF-8 length of a BYOR relay endpoint URI (e.g. `wss://host:443`).
pub const MAX_RELAY_ENDPOINT_BYTES: usize = 256;
/// Maximum opaque BYOR relay ticket token length.
pub const MAX_RELAY_TOKEN_BYTES: usize = 512;

/// Key-exchange cipher suite identifier carried in every E2E envelope.
#[repr(u8)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SuiteId {
    /// Classical X25519 fallback.
    X25519 = 0x01,
    /// Hybrid X25519 + ML-KEM-768 (NIST FIPS 203) — current default.
    X25519MlKem768 = 0x02,
    /// Reserved: Hybrid X25519 + HQC-KEM (planned NIST FIPS 207).
    X25519HqcReserved = 0x03,
    /// Reserved: Dual PQ hybrid ML-KEM-768 + HQC-KEM.
    MlKem768HqcReserved = 0x04,
}

impl SuiteId {
    pub fn from_u8(v: u8) -> Option<Self> {
        match v {
            0x01 => Some(Self::X25519),
            0x02 => Some(Self::X25519MlKem768),
            0x03 => Some(Self::X25519HqcReserved),
            0x04 => Some(Self::MlKem768HqcReserved),
            _ => None,
        }
    }

    /// Returns true if this suite is currently implemented and active for production use.
    pub fn is_production_ready(self) -> bool {
        matches!(self, Self::X25519 | Self::X25519MlKem768)
    }
}

/// Identity signature algorithm identifier reserved for future PQ signature migration.
#[repr(u8)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SigAlg {
    /// Ed25519 — current default.
    Ed25519 = 0x01,
    /// Reserved: ML-DSA (NIST FIPS 204).
    MlDsaReserved = 0x02,
}

impl SigAlg {
    pub fn from_u8(v: u8) -> Option<Self> {
        match v {
            0x01 => Some(Self::Ed25519),
            0x02 => Some(Self::MlDsaReserved),
            _ => None,
        }
    }
}

/// Blind-forwarded Signal v2 envelope.
///
/// The Signal server inspects ONLY the outer routing header (`to_id`, `from_id`,
/// `msg_id`, `ts_ms`, `ttl_ms`) and forwards `suite_id`, `kem_blob`, and `ciphertext`
/// verbatim without decryption or knowledge of any private BYOR relay address.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SignalEnvelope {
    pub to_id: String,
    pub from_id: String,
    pub msg_id: u64,
    pub ts_ms: u64,
    pub ttl_ms: u32,
    pub suite_id: SuiteId,
    pub sig_alg: SigAlg,
    pub kem_blob: Vec<u8>,
    pub ciphertext: Vec<u8>,
}

impl SignalEnvelope {
    pub fn encode(&self) -> Result<Vec<u8>, &'static str> {
        if self.to_id.is_empty() || self.to_id.len() > MAX_ID_BYTES {
            return Err("invalid to_id length");
        }
        if self.from_id.is_empty() || self.from_id.len() > MAX_ID_BYTES {
            return Err("invalid from_id length");
        }
        if self.kem_blob.len() > MAX_KEM_BLOB_BYTES {
            return Err("kem_blob exceeds MAX_KEM_BLOB_BYTES");
        }
        let est = 4 + 1 + 1 + 1
            + 2 + self.to_id.len()
            + 2 + self.from_id.len()
            + 8 + 8 + 4
            + 2 + self.kem_blob.len()
            + 4 + self.ciphertext.len();
        if est > MAX_ENVELOPE_BYTES {
            return Err("envelope exceeds MAX_ENVELOPE_BYTES");
        }
        let mut out = Vec::with_capacity(est);
        out.extend_from_slice(&SIGNAL_V2_MAGIC);
        out.push(SIGNAL_V2_VERSION);
        out.push(self.suite_id as u8);
        out.push(self.sig_alg as u8);
        put_u16_bytes(&mut out, self.to_id.as_bytes());
        put_u16_bytes(&mut out, self.from_id.as_bytes());
        out.extend_from_slice(&self.msg_id.to_le_bytes());
        out.extend_from_slice(&self.ts_ms.to_le_bytes());
        out.extend_from_slice(&self.ttl_ms.to_le_bytes());
        put_u16_bytes(&mut out, &self.kem_blob);
        out.extend_from_slice(&(self.ciphertext.len() as u32).to_le_bytes());
        out.extend_from_slice(&self.ciphertext);
        Ok(out)
    }

    pub fn decode(raw: &[u8]) -> Result<Self, &'static str> {
        if raw.len() > MAX_ENVELOPE_BYTES {
            return Err("envelope exceeds MAX_ENVELOPE_BYTES");
        }
        if raw.len() < 7 || raw[0..4] != SIGNAL_V2_MAGIC || raw[4] != SIGNAL_V2_VERSION {
            return Err("invalid signal v2 magic or version");
        }
        let suite_id = SuiteId::from_u8(raw[5]).ok_or("unknown suite_id")?;
        let sig_alg = SigAlg::from_u8(raw[6]).ok_or("unknown sig_alg")?;
        let mut cur = 7;

        let to_bytes = take_u16_bytes(raw, &mut cur)?;
        if to_bytes.is_empty() || to_bytes.len() > MAX_ID_BYTES {
            return Err("invalid to_id length");
        }
        let to_id = std::str::from_utf8(to_bytes)
            .map_err(|_| "to_id is not utf-8")?
            .to_owned();

        let from_bytes = take_u16_bytes(raw, &mut cur)?;
        if from_bytes.is_empty() || from_bytes.len() > MAX_ID_BYTES {
            return Err("invalid from_id length");
        }
        let from_id = std::str::from_utf8(from_bytes)
            .map_err(|_| "from_id is not utf-8")?
            .to_owned();

        let msg_id = take_u64(raw, &mut cur)?;
        let ts_ms = take_u64(raw, &mut cur)?;
        let ttl_ms = take_u32(raw, &mut cur)?;

        let kem_blob = take_u16_bytes(raw, &mut cur)?;
        if kem_blob.len() > MAX_KEM_BLOB_BYTES {
            return Err("kem_blob exceeds MAX_KEM_BLOB_BYTES");
        }
        let ct_len = take_u32(raw, &mut cur)? as usize;
        if cur + ct_len != raw.len() {
            return Err("invalid ciphertext length");
        }
        Ok(Self {
            to_id,
            from_id,
            msg_id,
            ts_ms,
            ttl_ms,
            suite_id,
            sig_alg,
            kem_blob: kem_blob.to_vec(),
            ciphertext: raw[cur..].to_vec(),
        })
    }
}

/// Private BYOR relay ticket carried *inside* the encrypted Signal v2 envelope.
/// The public Signal server never observes `endpoint` or `token`.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct RelayTicket {
    /// Explicit endpoint with scheme and port (e.g. `wss://<user-host>:443`).
    pub endpoint: String,
    /// Unix expiration timestamp in milliseconds.
    pub expires_at_ms: u64,
    /// Short-lived opaque authentication token verified by the standalone relay.
    pub token: Vec<u8>,
}

impl RelayTicket {
    pub fn encode(&self) -> Result<Vec<u8>, &'static str> {
        if self.endpoint.is_empty() || self.endpoint.len() > MAX_RELAY_ENDPOINT_BYTES {
            return Err("invalid relay endpoint length");
        }
        if self.token.len() > MAX_RELAY_TOKEN_BYTES {
            return Err("relay token exceeds MAX_RELAY_TOKEN_BYTES");
        }
        let mut out = Vec::with_capacity(2 + self.endpoint.len() + 8 + 2 + self.token.len());
        put_u16_bytes(&mut out, self.endpoint.as_bytes());
        out.extend_from_slice(&self.expires_at_ms.to_le_bytes());
        put_u16_bytes(&mut out, &self.token);
        Ok(out)
    }

    pub fn decode(raw: &[u8]) -> Result<Self, &'static str> {
        let mut cur = 0;
        let ep_bytes = take_u16_bytes(raw, &mut cur)?;
        if ep_bytes.is_empty() || ep_bytes.len() > MAX_RELAY_ENDPOINT_BYTES {
            return Err("invalid relay endpoint length");
        }
        let endpoint = std::str::from_utf8(ep_bytes)
            .map_err(|_| "relay endpoint is not utf-8")?
            .to_owned();
        let expires_at_ms = take_u64(raw, &mut cur)?;
        let token = take_u16_bytes(raw, &mut cur)?;
        if token.len() > MAX_RELAY_TOKEN_BYTES || cur != raw.len() {
            return Err("invalid relay token length");
        }
        Ok(Self {
            endpoint,
            expires_at_ms,
            token: token.to_vec(),
        })
    }
}

fn put_u16_bytes(out: &mut Vec<u8>, data: &[u8]) {
    out.extend_from_slice(&(data.len() as u16).to_le_bytes());
    out.extend_from_slice(data);
}

fn take_u16_bytes<'a>(raw: &'a [u8], cur: &mut usize) -> Result<&'a [u8], &'static str> {
    if *cur + 2 > raw.len() {
        return Err("truncated u16 length");
    }
    let len = u16::from_le_bytes([raw[*cur], raw[*cur + 1]]) as usize;
    *cur += 2;
    if *cur + len > raw.len() {
        return Err("truncated byte slice");
    }
    let slice = &raw[*cur..*cur + len];
    *cur += len;
    Ok(slice)
}

fn take_u32(raw: &[u8], cur: &mut usize) -> Result<u32, &'static str> {
    if *cur + 4 > raw.len() {
        return Err("truncated u32");
    }
    let v = u32::from_le_bytes([raw[*cur], raw[*cur + 1], raw[*cur + 2], raw[*cur + 3]]);
    *cur += 4;
    Ok(v)
}

fn take_u64(raw: &[u8], cur: &mut usize) -> Result<u64, &'static str> {
    if *cur + 8 > raw.len() {
        return Err("truncated u64");
    }
    let mut bytes = [0u8; 8];
    bytes.copy_from_slice(&raw[*cur..*cur + 8]);
    *cur += 8;
    Ok(u64::from_le_bytes(bytes))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn envelope_roundtrip_fips203_and_reserved_fips207_size() {
        let env = SignalEnvelope {
            to_id: "peer-target-01".to_string(),
            from_id: "peer-ctrl-01".to_string(),
            msg_id: 99,
            ts_ms: 1_798_534_000_000,
            ttl_ms: 10_000,
            suite_id: SuiteId::X25519MlKem768,
            sig_alg: SigAlg::Ed25519,
            kem_blob: vec![0xAB; 1184], // ML-KEM-768 public key size
            ciphertext: b"opaque-e2e-payload".to_vec(),
        };
        let enc = env.encode().unwrap();
        let dec = SignalEnvelope::decode(&enc).unwrap();
        assert_eq!(dec, env);
        assert!(dec.suite_id.is_production_ready());

        // Reserved FIPS 207 HQC-sized blob (12 KB) must roundtrip cleanly.
        let hqc_env = SignalEnvelope {
            suite_id: SuiteId::X25519HqcReserved,
            kem_blob: vec![0xCD; 12 * 1024],
            ..env
        };
        assert!(!hqc_env.suite_id.is_production_ready());
        let hqc_enc = hqc_env.encode().unwrap();
        assert_eq!(SignalEnvelope::decode(&hqc_enc).unwrap(), hqc_env);
    }

    #[test]
    fn envelope_rejects_oversized_anti_abuse_payload() {
        let env = SignalEnvelope {
            to_id: "a".to_string(),
            from_id: "b".to_string(),
            msg_id: 1,
            ts_ms: 1,
            ttl_ms: 1,
            suite_id: SuiteId::X25519MlKem768,
            sig_alg: SigAlg::Ed25519,
            kem_blob: vec![0; MAX_KEM_BLOB_BYTES + 1],
            ciphertext: vec![],
        };
        assert!(env.encode().is_err());
    }

    #[test]
    fn relay_ticket_roundtrip() {
        let ticket = RelayTicket {
            endpoint: "wss://relay.example.invalid:443".to_string(),
            expires_at_ms: 1_800_000_000_000,
            token: b"signed-short-lived-token".to_vec(),
        };
        let raw = ticket.encode().unwrap();
        assert_eq!(RelayTicket::decode(&raw).unwrap(), ticket);
    }
}
