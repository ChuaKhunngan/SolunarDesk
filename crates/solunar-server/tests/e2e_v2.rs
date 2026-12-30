// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 SolunarDesk Contributors (ChuaKhunngan/SolunarDesk)

use std::net::SocketAddr;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use solunar_protocol::signal_v2::{RelayTicket, SigAlg, SignalEnvelope, SuiteId};
use solunar_server::relay_server::{
    sign_relay_token, start_relay, RELAY_CLIENT_PAIR, RELAY_ERR, RELAY_HOST_REGISTER, RELAY_OK,
};
use solunar_server::signal_server::{
    start_signal, FRAME_ENVELOPE, FRAME_OFFLINE, FRAME_REGISTER,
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

async fn send_register(s: &mut TcpStream, id: &str) {
    s.write_u8(FRAME_REGISTER).await.unwrap();
    s.write_u16(id.len() as u16).await.unwrap();
    s.write_all(id.as_bytes()).await.unwrap();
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

    // 1. Both host and controller connect to Signal v2 and register.
    let mut host_sig = TcpStream::connect(signal_addr).await.unwrap();
    let mut ctrl_sig = TcpStream::connect(signal_addr).await.unwrap();
    send_register(&mut host_sig, "host-01").await;
    send_register(&mut ctrl_sig, "ctrl-01").await;
    tokio::time::sleep(Duration::from_millis(20)).await;

    // 2. Host registers persistently on the independent BYOR Relay (no 5s timeout race).
    let exp_ms = now_ms() + 60_000;
    let host_tok = sign_relay_token(&relay_secret, "host-01", exp_ms);
    let mut host_rel = TcpStream::connect(relay_addr).await.unwrap();
    send_relay_auth(&mut host_rel, RELAY_HOST_REGISTER, "host-01", exp_ms, &host_tok).await;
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
        expires_at_ms: exp_ms,
        token: host_tok.to_vec(),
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
    send_relay_auth(&mut bad_rel, RELAY_CLIENT_PAIR, "host-01", exp_ms, &[0xFF; 32]).await;
    assert_eq!(bad_rel.read_u8().await.unwrap(), RELAY_ERR);

    // 6. Controller pairs with valid ticket immediately and pipes bidirectional bytes.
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
    assert_eq!(host_rel.read_u8().await.unwrap(), RELAY_OK);

    ctrl_rel.write_all(b"slnp-frame-from-ctrl").await.unwrap();
    let mut recv_buf = [0u8; 20];
    host_rel.read_exact(&mut recv_buf).await.unwrap();
    assert_eq!(&recv_buf, b"slnp-frame-from-ctrl");

    host_rel.write_all(b"slnp-ack-from-host").await.unwrap();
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
