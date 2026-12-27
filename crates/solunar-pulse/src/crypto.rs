// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 SolunarDesk Contributors (ChuaKhunngan/SolunarDesk)

//! PQC-ready Key Schedule (HKDF-SHA256) and Stateless Explicit-Nonce AES-256-GCM
//! data-plane cipher for Solunar Pulse (SLNP v2.0).
//!
//! Architecture:
//! - **Control plane (KEM-agnostic)**: `KemSuite` + `SessionKeyMaterial::derive`
//!   accepts arbitrary-length IKM (32B X25519, 64B X25519+ML-KEM-768 [FIPS 203],
//!   or 64–96B X25519+HQC-192 [planned FIPS 207]) and binds the handshake
//!   transcript hash via HKDF-SHA256 to produce per-direction 256-bit AES keys
//!   and 32-bit explicit-nonce salts.
//! - **Data plane (Zero-HoL stateless AEAD)**: Every frame/packet is sealed with
//!   an explicit 96-bit nonce derived deterministically from `(salt, direction,
//!   lane_id, key_epoch, msg_id[0..48])`, with `(dir_lane, key_epoch, flags,
//!   msg_id)` authenticated as AAD. Arbitrary frame drops, out-of-order
//!   delivery, and IDR-based GOP skips never desynchronize decryption state.

use aes_gcm::{
    aead::{Aead, KeyInit, Payload},
    Aes256Gcm, Nonce,
};
use fips203::ml_kem_768;
use fips203::traits::{Decaps, Encaps, KeyGen, SerDes};
use hkdf::Hkdf;
use rand_core::OsRng;
use sha2::{Digest, Sha256};
use x25519_dalek::{PublicKey as X25519PublicKey, StaticSecret as X25519Secret};

/// Wire length of `PKT_HELLO` hybrid PQC payload:
/// `[suite(1) | x25519_pk(32) | ml_kem_768_ek(1184)] = 1217 bytes` (fits in 1320B SLNP MTU).
pub const PQC_CLIENT_HELLO_MLKEM768_LEN: usize = 1 + 32 + ml_kem_768::EK_LEN;

/// Wire length of `PKT_HELLO_ACK` hybrid PQC payload:
/// `[suite(1) | x25519_pk(32) | ml_kem_768_ct(1088)] = 1121 bytes` (fits in 1320B SLNP MTU).
pub const PQC_SERVER_HELLO_MLKEM768_LEN: usize = 1 + 32 + ml_kem_768::CT_LEN;

/// Negotiated Key Encapsulation Mechanism suite for SLNP handshakes.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[repr(u8)]
pub enum KemSuite {
    /// Classical X25519 ECDH (default v1.x/v2.0 baseline).
    X25519 = 0x01,
    /// Hybrid X25519 + ML-KEM-768 (NIST FIPS 203).
    X25519MlKem768 = 0x02,
    /// Hybrid X25519 + HQC-192 (NIST planned FIPS 207).
    X25519Hqc192 = 0x03,
}

impl KemSuite {
    #[inline]
    pub const fn as_u8(self) -> u8 {
        self as u8
    }

    #[inline]
    pub const fn from_u8(v: u8) -> Option<Self> {
        match v {
            0x01 => Some(Self::X25519),
            0x02 => Some(Self::X25519MlKem768),
            0x03 => Some(Self::X25519Hqc192),
            _ => None,
        }
    }

    #[inline]
    pub const fn label(self) -> &'static [u8] {
        match self {
            Self::X25519 => b"SLNP-v2-X25519",
            Self::X25519MlKem768 => b"SLNP-v2-X25519-MLKEM768",
            Self::X25519Hqc192 => b"SLNP-v2-X25519-HQC192",
        }
    }
}

/// Traffic direction bit baked into the 96-bit explicit nonce so client->server
/// and server->client packets can never collide even with identical `msg_id`s.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[repr(u8)]
pub enum Direction {
    ClientToServer = 0,
    ServerToClient = 1,
}

/// Derived symmetric key material for an SLNP session epoch.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SessionKeyMaterial {
    pub suite: KemSuite,
    pub epoch: u8,
    pub c2s_key: [u8; 32],
    pub c2s_salt: [u8; 4],
    pub s2c_key: [u8; 32],
    pub s2c_salt: [u8; 4],
}

impl SessionKeyMaterial {
    /// Derives per-direction AES-256-GCM keys and 32-bit explicit-nonce salts
    /// from arbitrary-length KEM shared secret `ikm` and a 32-byte handshake
    /// transcript hash using HKDF-SHA256.
    pub fn derive(suite: KemSuite, ikm: &[u8], transcript_hash: &[u8; 32]) -> Self {
        let hk = Hkdf::<Sha256>::new(Some(transcript_hash), ikm);
        let mut okm = [0u8; 72]; // 32 + 4 + 32 + 4
        let mut info = Vec::with_capacity(suite.label().len() + 16);
        info.extend_from_slice(suite.label());
        info.extend_from_slice(b"|epoch-0|keys");
        hk.expand(&info, &mut okm)
            .expect("HKDF-SHA256 72-byte expand cannot fail");

        let mut c2s_key = [0u8; 32];
        let mut c2s_salt = [0u8; 4];
        let mut s2c_key = [0u8; 32];
        let mut s2c_salt = [0u8; 4];
        c2s_key.copy_from_slice(&okm[0..32]);
        c2s_salt.copy_from_slice(&okm[32..36]);
        s2c_key.copy_from_slice(&okm[36..68]);
        s2c_salt.copy_from_slice(&okm[68..72]);

        Self {
            suite,
            epoch: 0,
            c2s_key,
            c2s_salt,
            s2c_key,
            s2c_salt,
        }
    }

    /// Ratchets the current session key material forward to `next_epoch`
    /// without requiring a new KEM round-trip.
    pub fn rekey(&self, next_epoch: u8) -> Self {
        let mut hasher = Sha256::new();
        hasher.update(self.suite.label());
        hasher.update([self.epoch, next_epoch]);
        hasher.update(self.c2s_key);
        hasher.update(self.s2c_key);
        let salt = hasher.finalize();

        let mut ikm = [0u8; 64];
        ikm[..32].copy_from_slice(&self.c2s_key);
        ikm[32..].copy_from_slice(&self.s2c_key);

        let hk = Hkdf::<Sha256>::new(Some(&salt), &ikm);
        let mut okm = [0u8; 72];
        let info = [b"SLNP-v2-rekey|".as_slice(), &[next_epoch]].concat();
        hk.expand(&info, &mut okm)
            .expect("HKDF-SHA256 72-byte rekey expand cannot fail");

        let mut c2s_key = [0u8; 32];
        let mut c2s_salt = [0u8; 4];
        let mut s2c_key = [0u8; 32];
        let mut s2c_salt = [0u8; 4];
        c2s_key.copy_from_slice(&okm[0..32]);
        c2s_salt.copy_from_slice(&okm[32..36]);
        s2c_key.copy_from_slice(&okm[36..68]);
        s2c_salt.copy_from_slice(&okm[68..72]);

        Self {
            suite: self.suite,
            epoch: next_epoch,
            c2s_key,
            c2s_salt,
            s2c_key,
            s2c_salt,
        }
    }

    /// Builds a `StatelessExplicitCipher` for the requested traffic direction.
    pub fn cipher_for(&self, direction: Direction) -> StatelessExplicitCipher {
        match direction {
            Direction::ClientToServer => {
                StatelessExplicitCipher::new(&self.c2s_key, self.c2s_salt, direction, self.epoch)
            }
            Direction::ServerToClient => {
                StatelessExplicitCipher::new(&self.s2c_key, self.s2c_salt, direction, self.epoch)
            }
        }
    }

    /// Derives a lane-isolated `SessionKeyMaterial` that cryptographically binds
    /// both this PQC hybrid session secret and an authenticated upper-layer 32-byte
    /// pre-shared key (`key_32` from the session auth handshake) in a single HKDF pass.
    pub fn mix_lane_psk(&self, lane_id: u8, psk_32: &[u8; 32]) -> Self {
        let mut salt_hasher = Sha256::new();
        salt_hasher.update(b"SLNP-v2-lane-psk");
        salt_hasher.update(self.suite.label());
        salt_hasher.update([self.epoch, lane_id]);
        salt_hasher.update(psk_32);
        let salt = salt_hasher.finalize();

        let mut ikm = [0u8; 96];
        ikm[0..32].copy_from_slice(&self.c2s_key);
        ikm[32..64].copy_from_slice(&self.s2c_key);
        ikm[64..96].copy_from_slice(psk_32);

        let hk = Hkdf::<Sha256>::new(Some(&salt), &ikm);
        let mut okm = [0u8; 72];
        let info = [b"SLNP-v2-lane|".as_slice(), &[lane_id, self.epoch]].concat();
        hk.expand(&info, &mut okm)
            .expect("HKDF-SHA256 72-byte lane expand cannot fail");

        let mut c2s_key = [0u8; 32];
        let mut c2s_salt = [0u8; 4];
        let mut s2c_key = [0u8; 32];
        let mut s2c_salt = [0u8; 4];
        c2s_key.copy_from_slice(&okm[0..32]);
        c2s_salt.copy_from_slice(&okm[32..36]);
        s2c_key.copy_from_slice(&okm[36..68]);
        s2c_salt.copy_from_slice(&okm[68..72]);

        Self {
            suite: self.suite,
            epoch: self.epoch,
            c2s_key,
            c2s_salt,
            s2c_key,
            s2c_salt,
        }
    }
}

#[inline]
fn compute_handshake_transcript(client_hello: &[u8], server_hello: &[u8]) -> [u8; 32] {
    let mut hasher = Sha256::new();
    hasher.update(b"SLNP-v2-PQC-HANDSHAKE");
    hasher.update((client_hello.len() as u32).to_le_bytes());
    hasher.update(client_hello);
    hasher.update((server_hello.len() as u32).to_le_bytes());
    hasher.update(server_hello);
    let digest = hasher.finalize();
    let mut out = [0u8; 32];
    out.copy_from_slice(&digest);
    out
}

/// Client-side ephemeral hybrid handshake state (`X25519 + ML-KEM-768`, NIST FIPS 203).
///
/// Generated once per SLNP session so UDP `PKT_HELLO` retries reuse the exact same
/// ephemeral public keys and remain idempotent.
pub struct PqcClientHandshake {
    x25519_sk: X25519Secret,
    mlkem_dk: ml_kem_768::DecapsKey,
    client_hello_bytes: Vec<u8>,
}

impl PqcClientHandshake {
    pub fn new() -> Result<Self, ()> {
        let x25519_sk = X25519Secret::random_from_rng(OsRng);
        let x25519_pk = X25519PublicKey::from(&x25519_sk);
        let (mlkem_ek, mlkem_dk) = ml_kem_768::KG::try_keygen().map_err(|_| ())?;
        let mlkem_ek_bytes = mlkem_ek.into_bytes();

        let mut client_hello_bytes = Vec::with_capacity(PQC_CLIENT_HELLO_MLKEM768_LEN);
        client_hello_bytes.push(KemSuite::X25519MlKem768.as_u8());
        client_hello_bytes.extend_from_slice(x25519_pk.as_bytes());
        client_hello_bytes.extend_from_slice(&mlkem_ek_bytes);

        Ok(Self {
            x25519_sk,
            mlkem_dk,
            client_hello_bytes,
        })
    }

    /// Cached 1217-byte payload to embed in `PKT_HELLO`.
    #[inline]
    pub fn client_hello(&self) -> &[u8] {
        &self.client_hello_bytes
    }

    /// Completes the hybrid key exchange using the server's 1121-byte `PKT_HELLO_ACK` payload.
    pub fn finish(&self, server_hello: &[u8]) -> Result<SessionKeyMaterial, ()> {
        if server_hello.len() != PQC_SERVER_HELLO_MLKEM768_LEN {
            return Err(());
        }
        if server_hello[0] != KemSuite::X25519MlKem768.as_u8() {
            return Err(());
        }

        let mut peer_x25519_bytes = [0u8; 32];
        peer_x25519_bytes.copy_from_slice(&server_hello[1..33]);
        let peer_x25519_pk = X25519PublicKey::from(peer_x25519_bytes);
        let x25519_ss = self.x25519_sk.diffie_hellman(&peer_x25519_pk);
        if !x25519_ss.was_contributory() {
            return Err(());
        }

        let mut ct_bytes = [0u8; ml_kem_768::CT_LEN];
        ct_bytes.copy_from_slice(&server_hello[33..PQC_SERVER_HELLO_MLKEM768_LEN]);
        let ct = ml_kem_768::CipherText::try_from_bytes(ct_bytes).map_err(|_| ())?;
        let mlkem_ss = self.mlkem_dk.try_decaps(&ct).map_err(|_| ())?;
        let mlkem_ss_bytes = mlkem_ss.into_bytes();

        let mut ikm = [0u8; 64];
        ikm[0..32].copy_from_slice(x25519_ss.as_bytes());
        ikm[32..64].copy_from_slice(&mlkem_ss_bytes);

        let transcript = compute_handshake_transcript(&self.client_hello_bytes, server_hello);
        Ok(SessionKeyMaterial::derive(
            KemSuite::X25519MlKem768,
            &ikm,
            &transcript,
        ))
    }
}

/// Server-side hybrid handshake responder (`X25519 + ML-KEM-768`, NIST FIPS 203).
pub struct PqcServerHandshake;

impl PqcServerHandshake {
    /// Parses the client's 1217-byte `PKT_HELLO` payload, performs ephemeral X25519 +
    /// ML-KEM-768 encapsulation, and returns `(server_hello_bytes_1121B, SessionKeyMaterial)`.
    pub fn respond(client_hello: &[u8]) -> Result<(Vec<u8>, SessionKeyMaterial), ()> {
        if client_hello.len() != PQC_CLIENT_HELLO_MLKEM768_LEN {
            return Err(());
        }
        if client_hello[0] != KemSuite::X25519MlKem768.as_u8() {
            return Err(());
        }

        let mut peer_x25519_bytes = [0u8; 32];
        peer_x25519_bytes.copy_from_slice(&client_hello[1..33]);
        let peer_x25519_pk = X25519PublicKey::from(peer_x25519_bytes);

        let mut ek_bytes = [0u8; ml_kem_768::EK_LEN];
        ek_bytes.copy_from_slice(&client_hello[33..PQC_CLIENT_HELLO_MLKEM768_LEN]);
        let ek = ml_kem_768::EncapsKey::try_from_bytes(ek_bytes).map_err(|_| ())?;

        let server_x25519_sk = X25519Secret::random_from_rng(OsRng);
        let server_x25519_pk = X25519PublicKey::from(&server_x25519_sk);
        let x25519_ss = server_x25519_sk.diffie_hellman(&peer_x25519_pk);
        if !x25519_ss.was_contributory() {
            return Err(());
        }

        let (mlkem_ss, ct) = ek.try_encaps().map_err(|_| ())?;
        let mlkem_ss_bytes = mlkem_ss.into_bytes();
        let ct_bytes = ct.into_bytes();

        let mut server_hello = Vec::with_capacity(PQC_SERVER_HELLO_MLKEM768_LEN);
        server_hello.push(KemSuite::X25519MlKem768.as_u8());
        server_hello.extend_from_slice(server_x25519_pk.as_bytes());
        server_hello.extend_from_slice(&ct_bytes);

        let mut ikm = [0u8; 64];
        ikm[0..32].copy_from_slice(x25519_ss.as_bytes());
        ikm[32..64].copy_from_slice(&mlkem_ss_bytes);

        let transcript = compute_handshake_transcript(client_hello, &server_hello);
        let km = SessionKeyMaterial::derive(KemSuite::X25519MlKem768, &ikm, &transcript);
        Ok((server_hello, km))
    }
}

/// Stateless AES-256-GCM AEAD cipher using deterministic 96-bit explicit nonces.
///
/// Nonce layout (12 bytes / 96 bits):
/// - `bytes[0..4]`: 32-bit per-direction random salt from HKDF
/// - `bytes[4]`: `(direction << 7) | (lane_id & 0x7F)`
/// - `bytes[5]`: `key_epoch`
/// - `bytes[6..12]`: lower 48 bits of `msg_id` (big-endian)
///
/// AAD layout (10 bytes):
/// - `[dir_lane, key_epoch, flags, 0x00, msg_id_48 (6B)]`
pub struct StatelessExplicitCipher {
    cipher: Aes256Gcm,
    salt: [u8; 4],
    direction: Direction,
    key_epoch: u8,
}

impl StatelessExplicitCipher {
    pub fn new(key: &[u8; 32], salt: [u8; 4], direction: Direction, key_epoch: u8) -> Self {
        let cipher = Aes256Gcm::new_from_slice(key).expect("AES-256-GCM 32-byte key is valid");
        Self {
            cipher,
            salt,
            direction,
            key_epoch,
        }
    }

    /// Convenience constructor for legacy 32-byte shared lane keys when no
    /// transcript hash is present (derives a deterministic 4-byte salt).
    pub fn from_legacy_key(key: &[u8; 32], direction: Direction) -> Self {
        let digest = Sha256::digest(key);
        let mut salt = [0u8; 4];
        salt.copy_from_slice(&digest[..4]);
        Self::new(key, salt, direction, 0)
    }

    #[inline]
    fn build_nonce_and_aad(&self, lane_id: u8, msg_id: u64, flags: u8) -> ([u8; 12], [u8; 10]) {
        let dir_lane = ((self.direction as u8) << 7) | (lane_id & 0x7F);
        let msg_be = msg_id.to_be_bytes();

        let mut nonce = [0u8; 12];
        nonce[0..4].copy_from_slice(&self.salt);
        nonce[4] = dir_lane;
        nonce[5] = self.key_epoch;
        nonce[6..12].copy_from_slice(&msg_be[2..8]);

        let mut aad = [0u8; 10];
        aad[0] = dir_lane;
        aad[1] = self.key_epoch;
        aad[2] = flags;
        aad[3] = 0;
        aad[4..10].copy_from_slice(&msg_be[2..8]);

        (nonce, aad)
    }

    pub fn seal(
        &self,
        lane_id: u8,
        msg_id: u64,
        flags: u8,
        plaintext: &[u8],
    ) -> Result<Vec<u8>, ()> {
        let (nonce_bytes, aad) = self.build_nonce_and_aad(lane_id, msg_id, flags);
        let nonce = Nonce::from_slice(&nonce_bytes);
        self.cipher
            .encrypt(
                nonce,
                Payload {
                    msg: plaintext,
                    aad: &aad,
                },
            )
            .map_err(|_| ())
    }

    pub fn open(
        &self,
        lane_id: u8,
        msg_id: u64,
        flags: u8,
        ciphertext: &[u8],
    ) -> Result<Vec<u8>, ()> {
        let (nonce_bytes, aad) = self.build_nonce_and_aad(lane_id, msg_id, flags);
        let nonce = Nonce::from_slice(&nonce_bytes);
        self.cipher
            .decrypt(
                nonce,
                Payload {
                    msg: ciphertext,
                    aad: &aad,
                },
            )
            .map_err(|_| ())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn explicit_nonce_survives_drops_and_reordering() {
        let transcript = [0xA5u8; 32];
        let ikm = [0x11u8; 64]; // Hybrid X25519 + ML-KEM-768 length
        let km = SessionKeyMaterial::derive(KemSuite::X25519MlKem768, &ikm, &transcript);
        let tx = km.cipher_for(Direction::ServerToClient);
        let rx = km.cipher_for(Direction::ServerToClient);

        // Encrypt frames 1..=10 on LANE_VIDEO (3)
        let mut sealed = Vec::new();
        for msg_id in 1u64..=10 {
            let flags = if msg_id == 1 || msg_id == 8 { 0x05 } else { 0x06 };
            let pt = format!("video-frame-{msg_id}").into_bytes();
            let ct = tx.seal(3, msg_id, flags, &pt).unwrap();
            sealed.push((msg_id, flags, pt, ct));
        }

        // Simulate aggressive IDR drop (drop frames 2..=7) and out-of-order arrival (10, 8, 1, 9)
        for &idx in &[9usize, 7, 0, 8] {
            let (msg_id, flags, ref pt, ref ct) = sealed[idx];
            let dec = rx.open(3, msg_id, flags, ct).unwrap();
            assert_eq!(&dec, pt);
        }
    }

    #[test]
    fn aad_tamper_is_rejected() {
        let transcript = [0x3Cu8; 32];
        let km = SessionKeyMaterial::derive(KemSuite::X25519, &[0x22u8; 32], &transcript);
        let tx = km.cipher_for(Direction::ClientToServer);
        let rx = km.cipher_for(Direction::ClientToServer);

        let ct = tx.seal(3, 42, 0x05, b"keyframe-payload").unwrap();
        // Flipping flags (e.g. tampering keyframe bit) must fail authentication
        assert!(rx.open(3, 42, 0x04, &ct).is_err());
        // Wrong lane_id must fail
        assert!(rx.open(0, 42, 0x05, &ct).is_err());
        // Wrong msg_id must fail
        assert!(rx.open(3, 43, 0x05, &ct).is_err());
        // Wrong direction must fail
        let wrong_dir = km.cipher_for(Direction::ServerToClient);
        assert!(wrong_dir.open(3, 42, 0x05, &ct).is_err());
    }

    #[test]
    fn hkdf_supports_arbitrary_pqc_ikm_lengths() {
        let transcript = [0x77u8; 32];
        let k_x25519 = SessionKeyMaterial::derive(KemSuite::X25519, &[1u8; 32], &transcript);
        let k_mlkem =
            SessionKeyMaterial::derive(KemSuite::X25519MlKem768, &[2u8; 64], &transcript);
        let k_hqc = SessionKeyMaterial::derive(KemSuite::X25519Hqc192, &[3u8; 96], &transcript);

        assert_ne!(k_x25519.c2s_key, k_mlkem.c2s_key);
        assert_ne!(k_mlkem.c2s_key, k_hqc.c2s_key);
        assert_ne!(k_hqc.c2s_key, k_hqc.s2c_key);
        assert_eq!(KemSuite::from_u8(0x03), Some(KemSuite::X25519Hqc192));
    }

    #[test]
    fn rekey_changes_key_material_and_isolates_epochs() {
        let transcript = [0x99u8; 32];
        let e0 = SessionKeyMaterial::derive(KemSuite::X25519Hqc192, &[0x44u8; 64], &transcript);
        let e1 = e0.rekey(1);
        assert_eq!(e1.epoch, 1);
        assert_ne!(e0.c2s_key, e1.c2s_key);

        let c0 = e0.cipher_for(Direction::ServerToClient);
        let c1 = e1.cipher_for(Direction::ServerToClient);
        let ct0 = c0.seal(3, 1, 0x05, b"epoch-0").unwrap();
        assert!(c1.open(3, 1, 0x05, &ct0).is_err());
        assert_eq!(c0.open(3, 1, 0x05, &ct0).unwrap(), b"epoch-0");
    }

    #[test]
    fn fips203_hybrid_handshake_roundtrip_and_tamper_rejection() {
        assert_eq!(PQC_CLIENT_HELLO_MLKEM768_LEN, 1217);
        assert_eq!(PQC_SERVER_HELLO_MLKEM768_LEN, 1121);

        let cli = PqcClientHandshake::new().expect("client keygen");
        let (srv_hello, srv_km) =
            PqcServerHandshake::respond(cli.client_hello()).expect("server encaps");
        let cli_km = cli.finish(&srv_hello).expect("client decaps");

        assert_eq!(cli_km, srv_km);
        assert_eq!(cli_km.suite, KemSuite::X25519MlKem768);

        // Verify data-plane roundtrip both directions
        let c2s_tx = cli_km.cipher_for(Direction::ClientToServer);
        let c2s_rx = srv_km.cipher_for(Direction::ClientToServer);
        let ct = c2s_tx.seal(0, 7, 0x04, b"solunar-pqc-frame").unwrap();
        assert_eq!(c2s_rx.open(0, 7, 0x04, &ct).unwrap(), b"solunar-pqc-frame");

        // Tampered server ciphertext must derive a different shared secret (implicit rejection)
        // and therefore fail AEAD decryption.
        let mut tampered = srv_hello.clone();
        tampered[40] ^= 0x55;
        let bad_cli_km = cli.finish(&tampered).expect("implicit rejection decaps");
        assert_ne!(bad_cli_km.c2s_key, srv_km.c2s_key);
        let bad_rx = bad_cli_km.cipher_for(Direction::ClientToServer);
        assert!(bad_rx.open(0, 7, 0x04, &ct).is_err());

        // Lane PSK mixing isolates input vs audio lanes while remaining deterministic
        let psk = [0xABu8; 32];
        let input_cli = cli_km.mix_lane_psk(1, &psk);
        let input_srv = srv_km.mix_lane_psk(1, &psk);
        let audio_cli = cli_km.mix_lane_psk(2, &psk);
        assert_eq!(input_cli, input_srv);
        assert_ne!(input_cli.c2s_key, audio_cli.c2s_key);
        assert_ne!(input_cli.c2s_key, cli_km.c2s_key);
    }
}
