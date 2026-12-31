// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 SolunarDesk Contributors (ChuaKhunngan/SolunarDesk)

use std::net::SocketAddr;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use ring::rand::SystemRandom;
use ring::signature::{Ed25519KeyPair, KeyPair};
use solunar_protocol::signal_v2::{RelayTicket, SigAlg, SignalEnvelope, SuiteId};
use solunar_server::relay_server::{
    sign_relay_token, start_relay, RELAY_CLIENT_PAIR, RELAY_ERR, RELAY_HOST_REGISTER, RELAY_OK,
};
use solunar_server::signal_server::{
    build_register_sig_payload, start_signal, FRAME_AUTH_CHALLENGE, FRAME_ENVELOPE, FRAME_OFFLINE,
    FRAME_REGISTER, FRAME_REGISTER_ERR, FRAME_REGISTER_OK,
};
use solunar_server::stun_server::start_stun;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpStream, UdpSocket};

fn now_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap()
        .as_millis() as u64
}

fn gen_keypair() -> Ed25519KeyPair {
    let rng = SystemRandom::new();
    let pkcs8 = Ed25519KeyPair::generate_pkcs8(&rng).unwrap();
    Ed25519KeyPair::from_pkcs8(pkcs8.as_ref()).unwrap()
}

async fn send_register(s: &mut TcpStream, id: &str, kp: &Ed25519KeyPair) -> u8 {
    s.write_u8(FRAME_AUTH_CHALLENGE).await.unwrap();
    assert_eq!(s.read_u8().await.unwrap(), FRAME_AUTH_CHALLENGE);
    let mut nonce = [0u8; 32];
    s.read_exact(&mut nonce).await.unwrap();

    let pk_bytes: [u8; 32] = kp.public_key().as_ref().try_into().unwrap();
    let payload = build_register_sig_payload(id, &nonce, &pk_bytes);
    let sig = kp.sign(&payload);

    s.write_u8(FRAME_REGISTER).await.unwrap();
    s.write_u16(id.len() as u16).await.unwrap();
    s.write_all(id.as_bytes()).await.unwrap();
    s.write_all(&pk_bytes).await.unwrap();
    s.write_all(sig.as_ref()).await.unwrap();
    s.read_u8().await.unwrap()
}

async fn send_envelope(s: &mut TcpStream, env: &SignalEnvelope) {
    let raw = env.encode().unwrap();
    s.write_u8(FRAME_ENVELOPE).await.unwrap();
    s.write_u32(raw.len() as u32).await.unwrap();
    s.write_all(&raw).await.unwrap();
}

async fn send_relay_auth(s: &mut TcpStream, role: u8, id: &str, exp_ms: u64, token: &[u8; 32]) {
    s.write_u8(role).await.unwrap();
    s.write_u16(id.len() as u16).await.unwrap();
    s.write_all(id.as_bytes()).await.unwrap();
    s.write_u64(exp_ms).await.unwrap();
    s.write_all(token).await.unwrap();
}

#[tokio::test]
async fn e2e_signal_v2_byor_relay_and_stun_loopback() {
    let relay_secret = b"test-only-byor-secret-key".to_vec();
    let signal_addr = start_signal("127.0.0.1:0".parse().unwrap()).await.unwrap();
    let relay_addr = start_relay("127.0.0.1:0".parse().unwrap(), relay_secret.clone())
        .await
        .unwrap();
    let stun_addr = start_stun("127.0.0.1:0".parse().unwrap()).await.unwrap();

    let host_kp = gen_keypair();
    let ctrl_kp = gen_keypair();
    let attacker_kp = gen_keypair();

    // 1. Both host and controller connect to Signal v2 and perform authenticated registration.
    let mut host_sig = TcpStream::connect(signal_addr).await.unwrap();
    let mut ctrl_sig = TcpStream::connect(signal_addr).await.unwrap();
    assert_eq!(send_register(&mut host_sig, "host-01", &host_kp).await, FRAME_REGISTER_OK);
    assert_eq!(send_register(&mut ctrl_sig, "ctrl-01", &ctrl_kp).await, FRAME_REGISTER_OK);

    // 1b. Attacker with a different keypair CANNOT hijack "host-01" or register "host-01:c:evil".
    let mut hijack_sig = TcpStream::connect(signal_addr).await.unwrap();
    assert_eq!(
        send_register(&mut hijack_sig, "host-01", &attacker_kp).await,
        FRAME_REGISTER_ERR
    );
    let mut hijack_eph = TcpStream::connect(signal_addr).await.unwrap();
    assert_eq!(
        send_register(&mut hijack_eph, "host-01:c:evil", &attacker_kp).await,
        FRAME_REGISTER_ERR
    );
    // Legitimate owner CAN register an ephemeral controller ID for its own base ID.
    let mut owner_eph = TcpStream::connect(signal_addr).await.unwrap();
    assert_eq!(
        send_register(&mut owner_eph, "host-01:c:ok", &host_kp).await,
        FRAME_REGISTER_OK
    );

    // 1c. Spoofing `from_id` in FRAME_ENVELOPE closes the sender connection.
    let mut spoof_sig = TcpStream::connect(signal_addr).await.unwrap();
    assert_eq!(
        send_register(&mut spoof_sig, "attacker-01", &attacker_kp).await,
        FRAME_REGISTER_OK
    );
    let spoof_env = SignalEnvelope {
        to_id: "host-01".into(),
        from_id: "ctrl-01".into(), // does not match registered "attacker-01"
        msg_id: 99,
        ts_ms: now_ms(),
        ttl_ms: 5_000,
        suite_id: SuiteId::X25519MlKem768,
        sig_alg: SigAlg::Ed25519,
        kem_blob: vec![0x11; 32],
        ciphertext: b"spoof".to_vec(),
    };
    send_envelope(&mut spoof_sig, &spoof_env).await;
    let mut eof_buf = [0u8; 1];
    assert_eq!(spoof_sig.read(&mut eof_buf).await.unwrap(), 0);

    // 2. Host parks TWO slots with distinct tokens on BYOR Relay (multi-slot anti-DoS).
    let exp_ms_1 = now_ms() + 60_000;
    let exp_ms_2 = exp_ms_1 + 1;
    let host_tok_1 = sign_relay_token(&relay_secret, "host-01", exp_ms_1);
    let host_tok_2 = sign_relay_token(&relay_secret, "host-01", exp_ms_2);
    let mut host_rel_1 = TcpStream::connect(relay_addr).await.unwrap();
    send_relay_auth(&mut host_rel_1, RELAY_HOST_REGISTER, "host-01", exp_ms_1, &host_tok_1).await;
    let mut host_rel_2 = TcpStream::connect(relay_addr).await.unwrap();
    send_relay_auth(&mut host_rel_2, RELAY_HOST_REGISTER, "host-01", exp_ms_2, &host_tok_2).await;
    tokio::time::sleep(Duration::from_millis(20)).await;

    // 3. Unknown peer on Signal returns FRAME_OFFLINE cleanly.
    let miss_env = SignalEnvelope {
        to_id: "nobody".into(),
        from_id: "ctrl-01".into(),
        msg_id: 1,
        ts_ms: now_ms(),
        ttl_ms: 5_000,
        suite_id: SuiteId::X25519MlKem768,
        sig_alg: SigAlg::Ed25519,
        kem_blob: vec![0x11; 32],
        ciphertext: b"ping".to_vec(),
    };
    send_envelope(&mut ctrl_sig, &miss_env).await;
    assert_eq!(ctrl_sig.read_u8().await.unwrap(), FRAME_OFFLINE);
    let miss_len = ctrl_sig.read_u16().await.unwrap() as usize;
    let mut miss_id = vec![0u8; miss_len];
    ctrl_sig.read_exact(&mut miss_id).await.unwrap();
    assert_eq!(&miss_id, b"nobody");

    // 4. Host sends opaque encrypted envelope carrying a RelayTicket through Signal v2.
    let ticket = RelayTicket {
        endpoint: format!("tcp://{relay_addr}"),
        expires_at_ms: exp_ms_1,
        token: host_tok_1.to_vec(),
    };
    let fwd_env = SignalEnvelope {
        to_id: "ctrl-01".into(),
        from_id: "host-01".into(),
        msg_id: 2,
        ts_ms: now_ms(),
        ttl_ms: 5_000,
        suite_id: SuiteId::X25519MlKem768,
        sig_alg: SigAlg::Ed25519,
        kem_blob: vec![0xAB; 1184], // ML-KEM-768 size
        ciphertext: ticket.encode().unwrap(),
    };
    send_envelope(&mut host_sig, &fwd_env).await;

    assert_eq!(ctrl_sig.read_u8().await.unwrap(), FRAME_ENVELOPE);
    let env_len = ctrl_sig.read_u32().await.unwrap() as usize;
    let mut raw_env = vec![0u8; env_len];
    ctrl_sig.read_exact(&mut raw_env).await.unwrap();
    let got_env = SignalEnvelope::decode(&raw_env).unwrap();
    assert_eq!(got_env.suite_id, SuiteId::X25519MlKem768);
    let got_ticket = RelayTicket::decode(&got_env.ciphertext).unwrap();

    // 5. Invalid token on BYOR Relay is rejected immediately.
    let mut bad_rel = TcpStream::connect(relay_addr).await.unwrap();
    send_relay_auth(&mut bad_rel, RELAY_CLIENT_PAIR, "host-01", exp_ms_1, &[0xFF; 32]).await;
    assert_eq!(bad_rel.read_u8().await.unwrap(), RELAY_ERR);

    // 6. Controller pairs with valid ticket #1 even though slot #2 was registered after it.
    let mut tok_arr = [0u8; 32];
    tok_arr.copy_from_slice(&got_ticket.token);
    let mut ctrl_rel = TcpStream::connect(relay_addr).await.unwrap();
    send_relay_auth(
        &mut ctrl_rel,
        RELAY_CLIENT_PAIR,
        "host-01",
        got_ticket.expires_at_ms,
        &tok_arr,
    )
    .await;
    assert_eq!(ctrl_rel.read_u8().await.unwrap(), RELAY_OK);
    assert_eq!(host_rel_1.read_u8().await.unwrap(), RELAY_OK);

    ctrl_rel.write_all(b"slnp-frame-from-ctrl").await.unwrap();
    let mut recv_buf = [0u8; 20];
    host_rel_1.read_exact(&mut recv_buf).await.unwrap();
    assert_eq!(&recv_buf, b"slnp-frame-from-ctrl");

    host_rel_1.write_all(b"slnp-ack-from-host").await.unwrap();
    let mut ack_buf = [0u8; 18];
    ctrl_rel.read_exact(&mut ack_buf).await.unwrap();
    assert_eq!(&ack_buf, b"slnp-ack-from-host");

    // 7. Optional stateless RFC 5389 STUN server answers a Binding Request.
    let client_udp = UdpSocket::bind("127.0.0.1:0").await.unwrap();
    let mut req = [0u8; 20];
    req[0..2].copy_from_slice(&0x0001u16.to_be_bytes());
    req[4..8].copy_from_slice(&0x2112_A442u32.to_be_bytes());
    req[8..20].copy_from_slice(&[7u8; 12]);
    client_udp.send_to(&req, stun_addr).await.unwrap();
    let mut stun_buf = [0u8; 64];
    let (n, from) = tokio::time::timeout(Duration::from_secs(2), client_udp.recv_from(&mut stun_buf))
        .await
        .unwrap()
        .unwrap();
    assert_eq!(from, stun_addr);
    assert!(n >= 28);
    assert_eq!(u16::from_be_bytes([stun_buf[0], stun_buf[1]]), 0x0101);
    let _: SocketAddr = client_udp.local_addr().unwrap();
}
