// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 SolunarDesk Contributors (ChuaKhunngan/SolunarDesk)

//! Pure-Rust GF(256) arithmetic (`x^8 + x^4 + x^3 + x^2 + 1`, primitive poly `0x11D`)
//! and Sliding-Window Systematic RLNC (Random Linear Network Coding) FEC.
//!
//! Recovers 1 or 2 lost packets per coding window with **0-RTT** via Cauchy linear
//! combinations over GF(256) — zero waiting for retransmission on Wi-Fi or WAN loss!

use std::collections::BTreeMap;
use std::sync::OnceLock;

struct GfTables {
    exp: [u8; 512],
    log: [u8; 256],
}

fn tables() -> &'static GfTables {
    static TABLES: OnceLock<GfTables> = OnceLock::new();
    TABLES.get_or_init(|| {
        let mut exp = [0u8; 512];
        let mut log = [0u8; 256];
        let mut x: u16 = 1;
        for i in 0..255usize {
            exp[i] = x as u8;
            exp[i + 255] = x as u8;
            log[x as usize] = i as u8;
            x <<= 1;
            if (x & 0x100) != 0 {
                x ^= 0x11D;
            }
        }
        exp[510] = exp[0];
        exp[511] = exp[1];
        GfTables { exp, log }
    })
}

#[inline]
pub fn gf_mul(a: u8, b: u8) -> u8 {
    if a == 0 || b == 0 {
        return 0;
    }
    let t = tables();
    t.exp[t.log[a as usize] as usize + t.log[b as usize] as usize]
}

#[inline]
pub fn gf_inv(a: u8) -> u8 {
    debug_assert!(a != 0);
    if a == 0 {
        return 0;
    }
    let t = tables();
    t.exp[255 - t.log[a as usize] as usize]
}

/// Deterministic Cauchy matrix coefficient `C[parity_idx][src_idx]` over GF(256).
/// Every square submatrix of a Cauchy matrix over GF(256) is guaranteed invertible!
#[inline]
pub fn cauchy_coeff(parity_idx: u8, src_idx: u8) -> u8 {
    // Disjoint X = {0..31} for parity rows, Y = {32..255} for source columns.
    let x = parity_idx;
    let y = 32u8.wrapping_add(src_idx);
    gf_inv(x ^ y)
}

/// `dst[i] ^= gf_mul(src[i], coeff)` for all `i`.
#[inline]
pub fn gf_mul_add_slice(dst: &mut [u8], src: &[u8], coeff: u8) {
    if coeff == 0 {
        return;
    }
    let n = dst.len().min(src.len());
    if coeff == 1 {
        for i in 0..n {
            dst[i] ^= src[i];
        }
        return;
    }
    let t = tables();
    let log_c = t.log[coeff as usize] as usize;
    for i in 0..n {
        let s = src[i];
        if s != 0 {
            dst[i] ^= t.exp[t.log[s as usize] as usize + log_c];
        }
    }
}

/// `dst[i] = gf_mul(dst[i], coeff)`.
#[inline]
pub fn gf_scale_slice(dst: &mut [u8], coeff: u8) {
    if coeff == 1 {
        return;
    }
    if coeff == 0 {
        dst.fill(0);
        return;
    }
    let t = tables();
    let log_c = t.log[coeff as usize] as usize;
    for b in dst.iter_mut() {
        let v = *b;
        if v != 0 {
            *b = t.exp[t.log[v as usize] as usize + log_c];
        }
    }
}

/// A serialized RLNC FEC parity packet payload.
#[derive(Clone, Debug)]
pub struct FecParityPacket {
    pub base_seq: u32,
    pub group_len: u8,
    pub parity_idx: u8,
    pub max_pkt_len: u16,
    /// Linear combination of `[len_lo, len_hi, payload...]` for all `group_len` source packets.
    pub coded: Vec<u8>,
}

impl FecParityPacket {
    pub fn encode(&self) -> Vec<u8> {
        let mut out = Vec::with_capacity(8 + self.coded.len());
        out.extend_from_slice(&self.base_seq.to_le_bytes());
        out.push(self.group_len);
        out.push(self.parity_idx);
        out.extend_from_slice(&self.max_pkt_len.to_le_bytes());
        out.extend_from_slice(&self.coded);
        out
    }

    pub fn decode(raw: &[u8]) -> Option<Self> {
        if raw.len() < 10 {
            return None;
        }
        let base_seq = u32::from_le_bytes([raw[0], raw[1], raw[2], raw[3]]);
        let group_len = raw[4];
        let parity_idx = raw[5];
        let max_pkt_len = u16::from_le_bytes([raw[6], raw[7]]);
        if group_len == 0 || group_len > 32 || raw.len() < 8 + 2 {
            return None;
        }
        Some(Self {
            base_seq,
            group_len,
            parity_idx,
            max_pkt_len,
            coded: raw[8..].to_vec(),
        })
    }
}

/// Systematic RLNC encoder: buffers up to `group_k` source packets and emits
/// `parity_m` (1 or 2) Cauchy-coded parity packets when the group completes or flushes.
pub struct RlncEncoder {
    base_seq: Option<u32>,
    buf: Vec<Vec<u8>>,
}

impl RlncEncoder {
    pub fn new() -> Self {
        Self {
            base_seq: None,
            buf: Vec::with_capacity(16),
        }
    }

    /// Push a source packet (serialized wire packet body) at `seq`.
    /// Returns `parity_m` FEC packets once `group_k` packets accumulate.
    pub fn push(&mut self, seq: u32, pkt: &[u8], group_k: u8, parity_m: u8) -> Vec<FecParityPacket> {
        let k = group_k.clamp(2, 24) as usize;
        let m = parity_m.clamp(0, 2);
        if m == 0 {
            self.buf.clear();
            self.base_seq = None;
            return Vec::new();
        }
        if let Some(base) = self.base_seq {
            if seq != base.wrapping_add(self.buf.len() as u32) {
                self.buf.clear();
                self.base_seq = Some(seq);
            }
        } else {
            self.base_seq = Some(seq);
        }
        // Prefix each source packet with its 2-byte exact length so variable-size
        // packets recover with exact byte length!
        let mut framed = Vec::with_capacity(2 + pkt.len());
        framed.extend_from_slice(&(pkt.len() as u16).to_le_bytes());
        framed.extend_from_slice(pkt);
        self.buf.push(framed);

        if self.buf.len() >= k {
            self.flush(m)
        } else {
            Vec::new()
        }
    }

    pub fn flush(&mut self, parity_m: u8) -> Vec<FecParityPacket> {
        let Some(base_seq) = self.base_seq.take() else {
            return Vec::new();
        };
        let count = self.buf.len();
        if count < 2 || parity_m == 0 {
            self.buf.clear();
            return Vec::new();
        }
        let max_len = self.buf.iter().map(|v| v.len()).max().unwrap_or(0);
        let mut out = Vec::with_capacity(parity_m as usize);
        for p_idx in 0..parity_m.min(2) {
            let mut coded = vec![0u8; max_len];
            for (s_idx, src) in self.buf.iter().enumerate() {
                let c = cauchy_coeff(p_idx, s_idx as u8);
                gf_mul_add_slice(&mut coded, src, c);
            }
            out.push(FecParityPacket {
                base_seq,
                group_len: count as u8,
                parity_idx: p_idx,
                max_pkt_len: max_len.saturating_sub(2) as u16,
                coded,
            });
        }
        self.buf.clear();
        out
    }
}

struct FecGroupState {
    group_len: usize,
    sources: Vec<Option<Vec<u8>>>,
    parities: Vec<(u8, Vec<u8>)>,
    recovered: bool,
}

/// Sliding-window RLNC decoder: recovers 1 or 2 missing packets per group in GF(256) at 0-RTT.
pub struct RlncDecoder {
    /// Recent source packets indexed by `seq` (framed with 2-byte length prefix).
    recent_sources: BTreeMap<u32, Vec<u8>>,
    /// Active FEC groups indexed by `base_seq`.
    groups: BTreeMap<u32, FecGroupState>,
}

impl RlncDecoder {
    pub fn new() -> Self {
        Self {
            recent_sources: BTreeMap::new(),
            groups: BTreeMap::new(),
        }
    }

    /// Record a received source packet and attempt to solve any waiting FEC group that contains it.
    pub fn on_source(&mut self, seq: u32, pkt: &[u8]) -> Vec<(u32, Vec<u8>)> {
        let mut framed = Vec::with_capacity(2 + pkt.len());
        framed.extend_from_slice(&(pkt.len() as u16).to_le_bytes());
        framed.extend_from_slice(pkt);
        self.recent_sources.insert(seq, framed.clone());
        while self.recent_sources.len() > 256 {
            if let Some(first) = self.recent_sources.keys().next().copied() {
                self.recent_sources.remove(&first);
            }
        }

        let mut recovered = Vec::new();
        let matching_bases: Vec<u32> = self
            .groups
            .iter()
            .filter(|(&base, g)| {
                !g.recovered
                    && seq.wrapping_sub(base) < g.group_len as u32
            })
            .map(|(&base, _)| base)
            .collect();

        for base in matching_bases {
            if let Some(g) = self.groups.get_mut(&base) {
                let idx = seq.wrapping_sub(base) as usize;
                if idx < g.group_len && g.sources[idx].is_none() {
                    g.sources[idx] = Some(framed.clone());
                    recovered.extend(Self::try_solve(base, g));
                }
            }
        }
        for (r_seq, r_pkt) in &recovered {
            let mut rf = Vec::with_capacity(2 + r_pkt.len());
            rf.extend_from_slice(&(r_pkt.len() as u16).to_le_bytes());
            rf.extend_from_slice(r_pkt);
            self.recent_sources.insert(*r_seq, rf);
        }
        recovered
    }

    /// Feed a received RLNC parity packet and return any immediately recovered `(seq, pkt)` pairs!
    pub fn on_parity(&mut self, parity: FecParityPacket) -> Vec<(u32, Vec<u8>)> {
        let base = parity.base_seq;
        let k = parity.group_len as usize;
        if k < 2 || k > 32 {
            return Vec::new();
        }
        let g = self.groups.entry(base).or_insert_with(|| {
            let mut sources = vec![None; k];
            for i in 0..k {
                let s = base.wrapping_add(i as u32);
                if let Some(found) = self.recent_sources.get(&s) {
                    sources[i] = Some(found.clone());
                }
            }
            FecGroupState {
                group_len: k,
                sources,
                parities: Vec::new(),
                recovered: false,
            }
        });
        if g.recovered {
            return Vec::new();
        }
        if !g.parities.iter().any(|(idx, _)| *idx == parity.parity_idx) {
            g.parities.push((parity.parity_idx, parity.coded));
        }
        let recovered = Self::try_solve(base, g);
        for (r_seq, r_pkt) in &recovered {
            let mut rf = Vec::with_capacity(2 + r_pkt.len());
            rf.extend_from_slice(&(r_pkt.len() as u16).to_le_bytes());
            rf.extend_from_slice(r_pkt);
            self.recent_sources.insert(*r_seq, rf);
        }
        while self.groups.len() > 64 {
            if let Some(first) = self.groups.keys().next().copied() {
                self.groups.remove(&first);
            }
        }
        recovered
    }

    fn try_solve(base: u32, g: &mut FecGroupState) -> Vec<(u32, Vec<u8>)> {
        let missing: Vec<usize> = g
            .sources
            .iter()
            .enumerate()
            .filter_map(|(i, s)| s.is_none().then_some(i))
            .collect();
        if missing.is_empty() {
            g.recovered = true;
            return Vec::new();
        }
        if missing.len() > g.parities.len() || missing.len() > 2 {
            return Vec::new();
        }

        let mut out = Vec::new();
        if missing.len() == 1 {
            let m0 = missing[0];
            let (p_idx, ref p_data) = g.parities[0];
            let mut rhs = p_data.clone();
            for (i, src) in g.sources.iter().enumerate() {
                if let Some(buf) = src {
                    let c = cauchy_coeff(p_idx, i as u8);
                    gf_mul_add_slice(&mut rhs, buf, c);
                }
            }
            let c0 = cauchy_coeff(p_idx, m0 as u8);
            gf_scale_slice(&mut rhs, gf_inv(c0));
            if let Some(pkt) = Self::unframe(&rhs) {
                g.sources[m0] = Some(rhs);
                g.recovered = true;
                out.push((base.wrapping_add(m0 as u32), pkt));
            }
        } else if missing.len() == 2 && g.parities.len() >= 2 {
            // Exact 2x2 linear system over GF(256):
            //   a11 * X0 + a12 * X1 = R0
            //   a21 * X0 + a22 * X1 = R1
            let (m0, m1) = (missing[0], missing[1]);
            let (p0_idx, ref p0_data) = g.parities[0];
            let (p1_idx, ref p1_data) = g.parities[1];
            let max_len = p0_data.len().max(p1_data.len());
            let mut r0 = p0_data.clone();
            r0.resize(max_len, 0);
            let mut r1 = p1_data.clone();
            r1.resize(max_len, 0);

            for (i, src) in g.sources.iter().enumerate() {
                if let Some(buf) = src {
                    gf_mul_add_slice(&mut r0, buf, cauchy_coeff(p0_idx, i as u8));
                    gf_mul_add_slice(&mut r1, buf, cauchy_coeff(p1_idx, i as u8));
                }
            }

            let a11 = cauchy_coeff(p0_idx, m0 as u8);
            let a12 = cauchy_coeff(p0_idx, m1 as u8);
            let a21 = cauchy_coeff(p1_idx, m0 as u8);
            let a22 = cauchy_coeff(p1_idx, m1 as u8);
            let det = gf_mul(a11, a22) ^ gf_mul(a12, a21);
            if det == 0 {
                return Vec::new();
            }
            let inv_det = gf_inv(det);

            let mut x0 = vec![0u8; max_len];
            let mut x1 = vec![0u8; max_len];
            // X0 = inv_det * (a22 * R0 ^ a12 * R1)
            gf_mul_add_slice(&mut x0, &r0, gf_mul(inv_det, a22));
            gf_mul_add_slice(&mut x0, &r1, gf_mul(inv_det, a12));
            // X1 = inv_det * (a21 * R0 ^ a11 * R1)
            gf_mul_add_slice(&mut x1, &r0, gf_mul(inv_det, a21));
            gf_mul_add_slice(&mut x1, &r1, gf_mul(inv_det, a11));

            if let (Some(pkt0), Some(pkt1)) = (Self::unframe(&x0), Self::unframe(&x1)) {
                g.sources[m0] = Some(x0);
                g.sources[m1] = Some(x1);
                g.recovered = true;
                out.push((base.wrapping_add(m0 as u32), pkt0));
                out.push((base.wrapping_add(m1 as u32), pkt1));
            }
        }
        out
    }

    fn unframe(buf: &[u8]) -> Option<Vec<u8>> {
        if buf.len() < 2 {
            return None;
        }
        let len = u16::from_le_bytes([buf[0], buf[1]]) as usize;
        if len + 2 > buf.len() {
            return None;
        }
        Some(buf[2..2 + len].to_vec())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn rlnc_recovers_single_and_double_packet_loss_zero_rtt() {
        let mut enc = RlncEncoder::new();
        let pkts: Vec<Vec<u8>> = (0..6u8)
            .map(|i| vec![i.wrapping_mul(37).wrapping_add(11); 100 + (i as usize) * 19])
            .collect();
        let mut parities = Vec::new();
        for (i, p) in pkts.iter().enumerate() {
            parities.extend(enc.push(100 + i as u32, p, 6, 2));
        }
        assert_eq!(parities.len(), 2);

        // Drop packets #1 and #4 simultaneously (2 out of 6 lost = 33% burst loss!)
        let mut dec = RlncDecoder::new();
        for (i, p) in pkts.iter().enumerate() {
            if i == 1 || i == 4 {
                continue;
            }
            assert!(dec.on_source(100 + i as u32, p).is_empty());
        }
        assert!(dec.on_parity(parities[0].clone()).is_empty());
        let mut rec = dec.on_parity(parities[1].clone());
        rec.sort_by_key(|(seq, _)| *seq);
        assert_eq!(rec.len(), 2);
        assert_eq!(rec[0], (101, pkts[1].clone()));
        assert_eq!(rec[1], (104, pkts[4].clone()));
    }
}
