// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 SolunarDesk Contributors (ChuaKhunngan/SolunarDesk)

//! Live end-to-end verification of the complete v2 stack on loopback:
//! Signal v2 (FIPS 203 envelope) -> BYOR Relay v2 (persistent Home-Relay)
//! -> SLNP PulseSession (Path 1: Relay) -> 1200B MTU PKT_PATH_CHALLENGE over
//! real UDP (Path 2: Direct) -> atomic hot-switch -> simulated UDP blackhole
//! -> instant fallback to Relay without tearing down the session.

use std::net::IpAddr;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use bytes::Bytes;
use ring::rand::SystemRandom;
use ring::signature::{Ed25519KeyPair, KeyPair};
use solunar_protocol::signal_v2::{RelayTicket, SigAlg, SignalEnvelope, SuiteId};
use solunar_pulse::bbr::PulseBbrState;
use solunar_pulse::engine::{EngineCmd, PulseSession};
use solunar_pulse::protocol::{
    PathChallenge, SlnpHeader, LANE_PRIMARY, PATH_PROBE_MTU_PAYLOAD, PKT_PATH_CHALLENGE,
    PKT_PATH_RESPONSE,
};
use solunar_server::relay_server::{
    sign_relay_token, start_relay, RELAY_CLIENT_PAIR, RELAY_HOST_REGISTER, RELAY_OK,
};
use solunar_server::signal_server::{
    build_register_sig_payload, start_signal, FRAME_AUTH_CHALLENGE, FRAME_ENVELOPE, FRAME_REGISTER,
    FRAME_REGISTER_OK,
};
use solunar_transport::path_manager::{
    select_connect_route, ActivePath, ConnectRoute, PathDecision, PathManager, RouteContext,
};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpStream, UdpSocket};

fn now_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap()
        .as_millis() as u64
}

#[test]
fn full_v2_make_before_break_live_loopback() {
    let rt = tokio::runtime::Runtime::new().unwrap();
    let t0 = Instant::now();

    // 0. Confirm 3-tier routing picks SolunarSignalV2 when peer is online.
    let route = select_connect_route(RouteContext {
        is_rustdesk_native_profile: false,
        has_signal_v2_endpoint: true,
        signal_v2_peer_offline: false,
        has_legacy_hbbs_endpoint: true,
    });
    assert_eq!(route, Some(ConnectRoute::SolunarSignalV2));
    println!("[{:>4}ms] route={route:?}", t0.elapsed().as_millis());

    let (relay_addr, signal_addr) = rt.block_on(async {
        let secret = b"local-test-byor-secret".to_vec();
        let sig = start_signal("127.0.0.1:0".parse().unwrap()).await.unwrap();
        let rel = start_relay("127.0.0.1:0".parse().unwrap(), secret).await.unwrap();
        (rel, sig)
    });

    // 1. Exchange opaque FIPS 203-sized envelope carrying RelayTicket over Signal v2.
    let relay_secret = b"local-test-byor-secret".to_vec();
    let exp_ms = now_ms() + 60_000;
    let tok = sign_relay_token(&relay_secret, "host-demo", exp_ms);

    let (mut host_rel, mut ctrl_rel, got_ticket) = rt.block_on(async {
        let mut h_sig = TcpStream::connect(signal_addr).await.unwrap();
        let mut c_sig = TcpStream::connect(signal_addr).await.unwrap();
        let rng = SystemRandom::new();
        for (s, id) in [(&mut h_sig, "host-demo"), (&mut c_sig, "ctrl-demo")] {
            let pkcs8 = Ed25519KeyPair::generate_pkcs8(&rng).unwrap();
            let kp = Ed25519KeyPair::from_pkcs8(pkcs8.as_ref()).unwrap();
            s.write_u8(FRAME_AUTH_CHALLENGE).await.unwrap();
            assert_eq!(s.read_u8().await.unwrap(), FRAME_AUTH_CHALLENGE);
            let mut nonce = [0u8; 32];
            s.read_exact(&mut nonce).await.unwrap();
            let pk: [u8; 32] = kp.public_key().as_ref().try_into().unwrap();
            let payload = build_register_sig_payload(id, &nonce, &pk);
            let sig = kp.sign(&payload);
            s.write_u8(FRAME_REGISTER).await.unwrap();
            s.write_u16(id.len() as u16).await.unwrap();
            s.write_all(id.as_bytes()).await.unwrap();
            s.write_all(&pk).await.unwrap();
            s.write_all(sig.as_ref()).await.unwrap();
            assert_eq!(s.read_u8().await.unwrap(), FRAME_REGISTER_OK);
        }
        tokio::time::sleep(Duration::from_millis(15)).await;

        let ticket = RelayTicket {
            endpoint: format!("tcp://{relay_addr}"),
            expires_at_ms: exp_ms,
            token: tok.to_vec(),
        };
        let env = SignalEnvelope {
            to_id: "ctrl-demo".into(),
            from_id: "host-demo".into(),
            msg_id: 1,
            ts_ms: now_ms(),
            ttl_ms: 5_000,
            suite_id: SuiteId::X25519MlKem768,
            sig_alg: SigAlg::Ed25519,
            kem_blob: vec![0xAB; 1184],
            ciphertext: ticket.encode().unwrap(),
        };
        let raw = env.encode().unwrap();
        h_sig.write_u8(FRAME_ENVELOPE).await.unwrap();
        h_sig.write_u32(raw.len() as u32).await.unwrap();
        h_sig.write_all(&raw).await.unwrap();

        assert_eq!(c_sig.read_u8().await.unwrap(), FRAME_ENVELOPE);
        let len = c_sig.read_u32().await.unwrap() as usize;
        let mut buf = vec![0u8; len];
        c_sig.read_exact(&mut buf).await.unwrap();
        let got_env = SignalEnvelope::decode(&buf).unwrap();
        let got_ticket = RelayTicket::decode(&got_env.ciphertext).unwrap();

        // 2. Host parks on BYOR Relay, Controller pairs immediately.
        let mut h_rel = TcpStream::connect(relay_addr).await.unwrap();
        h_rel.write_u8(RELAY_HOST_REGISTER).await.unwrap();
        h_rel.write_u16("host-demo".len() as u16).await.unwrap();
        h_rel.write_all(b"host-demo").await.unwrap();
        h_rel.write_u64(exp_ms).await.unwrap();
        h_rel.write_all(&tok).await.unwrap();
        tokio::time::sleep(Duration::from_millis(15)).await;

        let mut c_rel = TcpStream::connect(relay_addr).await.unwrap();
        c_rel.write_u8(RELAY_CLIENT_PAIR).await.unwrap();
        c_rel.write_u16("host-demo".len() as u16).await.unwrap();
        c_rel.write_all(b"host-demo").await.unwrap();
        c_rel.write_u64(got_ticket.expires_at_ms).await.unwrap();
        c_rel.write_all(&got_ticket.token).await.unwrap();

        assert_eq!(c_rel.read_u8().await.unwrap(), RELAY_OK);
        assert_eq!(h_rel.read_u8().await.unwrap(), RELAY_OK);
        (h_rel, c_rel, got_ticket)
    });
    println!(
        "[{:>4}ms] signal v2 (FIPS 203) + BYOR relay paired: {}",
        t0.elapsed().as_millis(),
        got_ticket.endpoint
    );

    // 3. Spin up SLNP PulseSession on Path 1 (Relay) with PathSwitchSender.
    let relay_out = Arc::new(Mutex::new(Vec::<Vec<u8>>::new()));
    let direct_out = Arc::new(Mutex::new(Vec::<Vec<u8>>::new()));
    let r_cap = relay_out.clone();
    let d_cap = direct_out.clone();

    let (sess, switch, mut resp_rx) = PulseSession::spawn_switchable(
        &rt,
        None,
        Arc::new(Mutex::new(PulseBbrState::new(20_000))),
        1,
        move |pkt: &[u8]| {
            r_cap.lock().unwrap().push(pkt.to_vec());
            true
        },
    );

    // Confirm real Relay pipe carries bytes bidirectionally.
    rt.block_on(async {
        ctrl_rel.write_all(b"hello-relay").await.unwrap();
        let mut b = [0u8; 11];
        host_rel.read_exact(&mut b).await.unwrap();
        assert_eq!(&b, b"hello-relay");
    });

    // 4. Probe real loopback Direct UDP socket with 1200B padded PKT_PATH_CHALLENGE.
    let mut pm = PathManager::new_with_relay(1, Some(30));
    let direct_ip: IpAddr = "127.0.0.1".parse().unwrap();
    let nonce = [0x77u8; 16];
    pm.start_direct_probe(2, direct_ip, nonce);

    let (host_udp, ctrl_udp) = rt.block_on(async {
        let h = UdpSocket::bind("127.0.0.1:0").await.unwrap();
        let c = UdpSocket::bind("127.0.0.1:0").await.unwrap();
        (h, c)
    });
    let host_udp_addr = host_udp.local_addr().unwrap();

    let host_echo_task = rt.spawn(async move {
        let mut buf = [0u8; 1500];
        for _ in 0..2 {
            let (n, peer) = host_udp.recv_from(&mut buf).await.unwrap();
            let (hdr, payload) = SlnpHeader::decode(&buf[..n]).unwrap();
            assert_eq!(hdr.pkt_type, PKT_PATH_CHALLENGE);
            assert_eq!(payload.len(), PATH_PROBE_MTU_PAYLOAD);
            let ch = PathChallenge::decode(payload).unwrap();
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
            let resp = resp_hdr.encode_with_payload(&ch.encode(20));
            host_udp.send_to(&resp, peer).await.unwrap();
        }
    });

    let mut promoted = None;
    for attempt in 1..=2 {
        let sent = sess.send_path_challenge(2, nonce, PATH_PROBE_MTU_PAYLOAD, |pkt| {
            rt.block_on(async { ctrl_udp.send_to(pkt, host_udp_addr).await }).is_ok()
        });
        assert!(sent);

        let resp_raw = rt.block_on(async {
            let mut buf = [0u8; 512];
            let (n, _) = tokio::time::timeout(Duration::from_secs(2), ctrl_udp.recv_from(&mut buf))
                .await
                .unwrap()
                .unwrap();
            Bytes::copy_from_slice(&buf[..n])
        });
        let _ = sess.datagram_in.send(resp_raw);
        let ev = rt
            .block_on(async { tokio::time::timeout(Duration::from_secs(2), resp_rx.recv()).await })
            .unwrap()
            .unwrap();
        let dec = pm.on_path_response(ev.path_id, ev.nonce, (ev.rtt_us / 1000).max(1));
        println!(
            "[{:>4}ms] 1200B UDP probe #{attempt} ok (rtt={}ms) -> {dec:?}",
            t0.elapsed().as_millis(),
            (ev.rtt_us / 1000).max(1)
        );
        if matches!(dec, PathDecision::PromoteToDirect { .. }) {
            promoted = Some(dec);
        }
    }
    rt.block_on(host_echo_task).unwrap();
    assert!(promoted.is_some(), "expected promotion after 2 full-MTU ACKs");

    // 5. Hot-switch PathSwitchSender to Direct UDP (Path 2).
    switch.switch_to(2, move |pkt: &[u8]| {
        d_cap.lock().unwrap().push(pkt.to_vec());
        true
    });
    assert_eq!(switch.active_path_id(), 2);
    assert!(matches!(pm.active(), ActivePath::Direct { path_id: 2, .. }));

    // Trigger an echo and verify it exits on Path 2 (Direct), NOT Path 1 (Relay).
    let relay_before = relay_out.lock().unwrap().len();
    let ping_hdr = SlnpHeader {
        pkt_type: PKT_PATH_CHALLENGE,
        lane_id: LANE_PRIMARY,
        flags: 0,
        seq: 0,
        msg_id: 0,
        frag_idx: 0,
        frag_cnt: 0,
        ts_us: 42,
    };
    let _ = sess.datagram_in.send(Bytes::from(
        ping_hdr.encode_with_payload(&PathChallenge { path_id: 2, nonce: [1u8; 16] }.encode(20)),
    ));
    let mut saw_direct = false;
    for _ in 0..40 {
        if !direct_out.lock().unwrap().is_empty() {
            saw_direct = true;
            break;
        }
        std::thread::sleep(Duration::from_millis(10));
    }
    assert!(saw_direct);
    assert_eq!(relay_out.lock().unwrap().len(), relay_before);
    println!(
        "[{:>4}ms] hot-switched to Direct UDP (Path 2); session stayed alive",
        t0.elapsed().as_millis()
    );

    // 6. Simulate Direct UDP blackhole (>=1.5s silence) -> instant fallback to Relay (Path 1).
    let fb = pm.on_direct_silence(Duration::from_millis(1600), Instant::now());
    assert_eq!(
        fb,
        PathDecision::FallbackToRelay {
            relay_path_id: 1,
            demoted_ip: direct_ip
        }
    );
    let r_cap2 = relay_out.clone();
    switch.switch_to(1, move |pkt: &[u8]| {
        r_cap2.lock().unwrap().push(pkt.to_vec());
        true
    });
    assert_eq!(switch.active_path_id(), 1);
    assert_eq!(pm.next_healthy_candidate(&[direct_ip], Instant::now()), None);
    println!(
        "[{:>4}ms] simulated blackhole -> fell back to Relay (Path 1) & demoted {direct_ip}",
        t0.elapsed().as_millis()
    );

    let _ = sess.cmd_tx.send(EngineCmd::Shutdown);
}
