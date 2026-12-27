// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 SolunarDesk Contributors (ChuaKhunngan/SolunarDesk)

//! Multi-scenario benchmark suite for **Solunar Pulse** (`solunar-pulse`).
//!
//! Simulates:
//! 1. LAN 120Hz @ 60 Mbps with 180KB IDR capture bursts
//! 2. Wi-Fi + macOS AWDL periodic 100ms off-channel pause
//! 3. Metro WAN (RTT 40ms ± 8ms, 1% loss, 60Hz @ 25 Mbps)
//! 4. Weak WAN (RTT 80ms ± 20ms, 5% loss, 60Hz @ 15 Mbps)
//! 5. Extreme WAN (RTT 150ms ± 30ms, 10% loss, 60Hz @ 10 Mbps)

use std::cmp::Ordering;
use std::collections::BinaryHeap;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use bytes::Bytes;
use solunar_pulse::{
    bbr::PulseBbrState,
    engine::{EngineCmd, PulseSession},
};
use tokio::sync::{mpsc, oneshot};

struct DelayedPkt {
    deliver_at: Instant,
    data: Bytes,
}
impl Eq for DelayedPkt {}
impl PartialEq for DelayedPkt {
    fn eq(&self, other: &Self) -> bool {
        self.deliver_at == other.deliver_at
    }
}
impl Ord for DelayedPkt {
    fn cmp(&self, other: &Self) -> Ordering {
        other.deliver_at.cmp(&self.deliver_at)
    }
}
impl PartialOrd for DelayedPkt {
    fn partial_cmp(&self, other: &Self) -> Option<Ordering> {
        Some(self.cmp(other))
    }
}

struct Rng(u64);
impl Rng {
    fn next_f64(&mut self) -> f64 {
        let mut x = self.0;
        x ^= x << 13;
        x ^= x >> 7;
        x ^= x << 17;
        self.0 = x;
        (x as f64) / (u64::MAX as f64)
    }
}

fn spawn_impairment_link(
    rt: &tokio::runtime::Runtime,
    dst: mpsc::UnboundedSender<Bytes>,
    one_way_ms: f64,
    jitter_ms: f64,
    loss_pct: f64,
    awdl_pause: bool,
    seed: u64,
) -> mpsc::UnboundedSender<Bytes> {
    let (tx, mut rx) = mpsc::unbounded_channel::<Bytes>();
    rt.spawn(async move {
        let mut rng = Rng(seed);
        let mut heap: BinaryHeap<DelayedPkt> = BinaryHeap::new();
        let start = Instant::now();
        let mut tick = tokio::time::interval(Duration::from_micros(500));
        loop {
            tokio::select! {
                pkt = rx.recv() => {
                    let Some(data) = pkt else { break; };
                    if loss_pct > 0.0 && rng.next_f64() * 100.0 < loss_pct {
                        continue;
                    }
                    let jit = (rng.next_f64() * 2.0 - 1.0) * jitter_ms;
                    let mut delay_ms = (one_way_ms + jit).max(0.0);
                    // Simulate macOS AWDL 95ms off-channel pause every 450ms!
                    if awdl_pause {
                        let phase = start.elapsed().as_millis() % 450;
                        if phase < 95 {
                            delay_ms += (95 - phase) as f64;
                        }
                    }
                    heap.push(DelayedPkt {
                        deliver_at: Instant::now() + Duration::from_secs_f64(delay_ms / 1000.0),
                        data,
                    });
                }
                _ = tick.tick() => {
                    let now = Instant::now();
                    while let Some(top) = heap.peek() {
                        if top.deliver_at <= now {
                            let pkt = heap.pop().unwrap();
                            let _ = dst.send(pkt.data);
                        } else {
                            break;
                        }
                    }
                }
            }
        }
    });
    tx
}

fn run_scenario(
    name: &str,
    rtt_ms: f64,
    jitter_ms: f64,
    loss_pct: f64,
    awdl_pause: bool,
    fps: u64,
    mbps: u64,
    secs: u64,
) {
    let rt = tokio::runtime::Builder::new_multi_thread()
        .worker_threads(4)
        .enable_all()
        .build()
        .unwrap();

    let bbr_s = Arc::new(Mutex::new(PulseBbrState::new((mbps * 1000) as u32)));
    let bbr_c = Arc::new(Mutex::new(PulseBbrState::new((mbps * 1000) as u32)));

    let c_in_holder: Arc<Mutex<Option<mpsc::UnboundedSender<Bytes>>>> = Arc::new(Mutex::new(None));
    let s_in_holder: Arc<Mutex<Option<mpsc::UnboundedSender<Bytes>>>> = Arc::new(Mutex::new(None));

    let c_in_for_s = c_in_holder.clone();
    let server = PulseSession::spawn(&rt, None, bbr_s, move |pkt: &[u8]| {
        c_in_for_s
            .lock()
            .unwrap()
            .as_ref()
            .map(|tx| tx.send(Bytes::copy_from_slice(pkt)).is_ok())
            .unwrap_or(false)
    });
    let s_in_for_c = s_in_holder.clone();
    let client = PulseSession::spawn(&rt, None, bbr_c, move |pkt: &[u8]| {
        s_in_for_c
            .lock()
            .unwrap()
            .as_ref()
            .map(|tx| tx.send(Bytes::copy_from_slice(pkt)).is_ok())
            .unwrap_or(false)
    });

    *c_in_holder.lock().unwrap() = Some(spawn_impairment_link(
        &rt,
        client.datagram_in.clone(),
        rtt_ms / 2.0,
        jitter_ms / 2.0,
        loss_pct,
        awdl_pause,
        0x9E3779B97F4A7C15,
    ));
    *s_in_holder.lock().unwrap() = Some(spawn_impairment_link(
        &rt,
        server.datagram_in.clone(),
        rtt_ms / 2.0,
        jitter_ms / 2.0,
        loss_pct,
        false,
        0xD1B54A32D192ED03,
    ));

    let (hs_s_tx, hs_s_rx) = oneshot::channel();
    let (hs_c_tx, hs_c_rx) = oneshot::channel();
    let _ = server.cmd_tx.send(EngineCmd::Handshake {
        is_server: true,
        reply: hs_s_tx,
    });
    let _ = client.cmd_tx.send(EngineCmd::Handshake {
        is_server: false,
        reply: hs_c_tx,
    });

    let (s_lane, c_lane) = rt.block_on(async {
        let s = tokio::time::timeout(Duration::from_secs(3), hs_s_rx)
            .await
            .unwrap()
            .unwrap()
            .unwrap();
        let c = tokio::time::timeout(Duration::from_secs(3), hs_c_rx)
            .await
            .unwrap()
            .unwrap()
            .unwrap();
        (s, c)
    });

    let total_frames = fps * secs;
    let avg_bytes = ((mbps * 1_000_000 / 8) / fps.max(1)).max(1024) as usize;
    let idr_bytes = (avg_bytes * 3).min(200 * 1024);
    let interval = Duration::from_nanos(1_000_000_000 / fps.max(1));

    let start = Instant::now();
    let sender = std::thread::spawn(move || {
        for i in 0..total_frames {
            let target = start + interval * (i as u32);
            let now = Instant::now();
            if target > now {
                std::thread::sleep(target - now);
            }
            let sz = if i % (fps * 2) == 0 { idr_bytes } else { avg_bytes };
            let mut payload = vec![0x5Au8; sz];
            let ts_us = start.elapsed().as_micros() as u64;
            payload[0..8].copy_from_slice(&ts_us.to_le_bytes());
            s_lane.send(Bytes::from(payload));
        }
    });

    let mut gaps = Vec::new();
    let mut e2e_ms = Vec::new();
    let mut stalls = 0u64;
    let mut frames = 0u64;
    let mut rx_bytes = 0u64;
    let mut last_rx = Instant::now();
    let deadline = Instant::now() + Duration::from_secs(secs + 2);

    rt.block_on(async {
        let mut rx = c_lane.rx.lock().unwrap();
        while frames < total_frames && Instant::now() < deadline {
            match tokio::time::timeout(Duration::from_millis(800), rx.recv()).await {
                Ok(Some(Some(data))) => {
                    let now = Instant::now();
                    if frames > 0 {
                        let gap = now.duration_since(last_rx).as_secs_f64() * 1000.0;
                        if gap > 33.3 {
                            stalls += 1;
                        }
                        gaps.push(gap);
                    }
                    if data.len() >= 8 {
                        let sent_us = u64::from_le_bytes(data[0..8].try_into().unwrap());
                        let now_us = start.elapsed().as_micros() as u64;
                        e2e_ms.push(now_us.saturating_sub(sent_us) as f64 / 1000.0);
                    }
                    last_rx = now;
                    rx_bytes += data.len() as u64;
                    frames += 1;
                }
                _ => break,
            }
        }
    });
    let _ = sender.join();

    gaps.sort_by(|a, b| a.partial_cmp(b).unwrap_or(Ordering::Equal));
    e2e_ms.sort_by(|a, b| a.partial_cmp(b).unwrap_or(Ordering::Equal));
    let pct = |v: &[f64], p: f64| -> f64 {
        if v.is_empty() {
            0.0
        } else {
            v[((v.len() - 1) as f64 * p).round() as usize]
        }
    };
    let s_stat = server.stats.snapshot();
    let c_stat = client.stats.snapshot();
    let elapsed = start.elapsed().as_secs_f64().max(0.001);
    let retx_pct = if s_stat.tx_data_pkts > 0 {
        (s_stat.tx_retrans_pkts as f64 * 100.0) / (s_stat.tx_data_pkts as f64)
    } else {
        0.0
    };
    println!(
        "[{name}] frames={frames}/{total_frames} ({:.1} fps) rx={:.1}Mbps | e2e p50={:.1}ms p95={:.1}ms max={:.1}ms | gap p95={:.1}ms stalls(>33ms)={stalls} | retx={:.2}% fec_0rtt_recovered={}",
        frames as f64 / elapsed,
        (rx_bytes as f64 * 8.0) / (elapsed * 1_000_000.0),
        pct(&e2e_ms, 0.50),
        pct(&e2e_ms, 0.95),
        pct(&e2e_ms, 1.0),
        pct(&gaps, 0.95),
        retx_pct,
        c_stat.rx_fec_recovered,
    );
    let _ = server.cmd_tx.send(EngineCmd::Shutdown);
    let _ = client.cmd_tx.send(EngineCmd::Shutdown);
}

fn run_net_server(bind_addr: &str, fps: u64, mbps: u64, secs: u64, adaptive: bool) {
    let rt = tokio::runtime::Builder::new_multi_thread()
        .worker_threads(4)
        .enable_all()
        .build()
        .unwrap();
    let sock = rt.block_on(async {
        let s = tokio::net::UdpSocket::bind(bind_addr).await.unwrap();
        let mut buf = [0u8; 2048];
        let (n, peer) = s.recv_from(&mut buf).await.unwrap();
        s.connect(peer).await.unwrap();
        (Arc::new(s), Bytes::copy_from_slice(&buf[..n]), peer)
    });
    println!(
        "net-server accepted {peer} ({fps} fps, {mbps} Mbps, {secs}s, adaptive={adaptive})",
        peer = sock.2
    );
    let bbr = Arc::new(Mutex::new(PulseBbrState::new((mbps * 1000) as u32)));
    let bbr_ctrl = bbr.clone();
    let (udp_tx_in, mut udp_tx_rx) = mpsc::unbounded_channel::<Vec<u8>>();
    let s_tx = sock.0.clone();
    let send_err = Arc::new(std::sync::atomic::AtomicU64::new(0));
    let send_err_c = send_err.clone();
    rt.spawn(async move {
        while let Some(pkt) = udp_tx_rx.recv().await {
            if s_tx.send(&pkt).await.is_err() {
                send_err_c.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
            }
        }
    });
    let session = PulseSession::spawn(&rt, Some(sock.1), bbr, move |pkt: &[u8]| {
        udp_tx_in.send(pkt.to_vec()).is_ok()
    });
    let dg_in = session.datagram_in.clone();
    let s_rx = sock.0;
    rt.spawn(async move {
        let mut buf = [0u8; 4096];
        while let Ok(n) = s_rx.recv(&mut buf).await {
            if dg_in.send(Bytes::copy_from_slice(&buf[..n])).is_err() {
                break;
            }
        }
    });
    let (tx, rx) = oneshot::channel();
    let _ = session.cmd_tx.send(EngineCmd::Handshake { is_server: true, reply: tx });
    let lane = rt.block_on(async { tokio::time::timeout(Duration::from_secs(5), rx).await.unwrap().unwrap().unwrap() });

    let total_frames = fps * secs;
    let interval = Duration::from_nanos(1_000_000_000 / fps.max(1));
    let start = Instant::now();
    let stats_mon = session.stats.clone();
    let mon = std::thread::spawn(move || {
        for sec in 1..=5 {
            std::thread::sleep(Duration::from_secs(1));
            let st = stats_mon.snapshot();
            eprintln!(
                "[win-server {sec}s] tx={} fec={} retx={}(nack:{} fast:{} rto:{}) sacks={} infl={} span={} pace={:.0}M rtprop={:.1}ms btlbw={:.1}M",
                st.tx_data_pkts,
                st.tx_fec_pkts,
                st.tx_retrans_pkts,
                st.retx_nack,
                st.retx_fast,
                st.retx_rto,
                st.rx_sacks,
                st.inflight_pkts,
                st.sack_span,
                st.pacing_kbps as f64 / 1000.0,
                st.rtprop_us as f64 / 1000.0,
                st.btlbw_kbps as f64 / 1000.0
            );
        }
    });
    let deadline = start + Duration::from_secs(secs);
    let mut cur_kbps = if adaptive {
        ((mbps * 1000) as u32).min(25_000)
    } else {
        (mbps * 1000) as u32
    };
    let mut last_qos_at = start;
    for i in 0..total_frames {
        if Instant::now() >= deadline {
            break;
        }
        let target = start + interval * (i as u32);
        let now = Instant::now();
        if target > now {
            let wait = target - now;
            if wait > Duration::from_millis(2) {
                std::thread::sleep(wait - Duration::from_millis(2));
            }
            while Instant::now() < target {
                std::hint::spin_loop();
            }
        }
        if adaptive && last_qos_at.elapsed() >= Duration::from_millis(200) {
            let st = session.stats.snapshot();
            let fb = {
                let mut b = bbr_ctrl.lock().unwrap();
                let rtt_ms = (b.srtt_us / 1000).max(1);
                let min_rtt_ms = (b.rtprop_us / 1000).max(1);
                let loss_permille = b.loss_permille;
                b.on_host_sample(solunar_protocol::plugin_abi::CongestionSampleV1 {
                    rtt_ms,
                    min_rtt_ms,
                    owd_gradient_ms: 0,
                    loss_permille,
                    inflight_bytes: st.inflight_pkts.saturating_mul(1344),
                    acked_bytes: 0,
                    elapsed_ms: 200,
                    current_bitrate_kbps: cur_kbps,
                })
            };
            cur_kbps = fb.target_bitrate_kbps.min((mbps * 1000) as u32);
            last_qos_at = Instant::now();
        }
        let eff_avg = ((cur_kbps as u64 * 1_000 / 8) / fps.max(1)).max(1024) as usize;
        let eff_idr = (eff_avg * 3).min(200 * 1024);
        let sz = if i % (fps * 2) == 0 { eff_idr } else { eff_avg };
        let mut payload = vec![0x5Au8; sz];
        let ts_us = start.elapsed().as_micros() as u64;
        payload[0..8].copy_from_slice(&ts_us.to_le_bytes());
        // Use timed send so server exits cleanly when client finishes!
        let sent_ok = rt.block_on(async {
            if let Some(ref ptx) = lane.primary_tx {
                tokio::time::timeout(Duration::from_millis(500), ptx.send(Bytes::from(payload))).await.is_ok()
            } else {
                false
            }
        });
        if !sent_ok {
            break;
        }
    }
    std::thread::sleep(Duration::from_millis(200));
    let st = session.stats.snapshot();
    let retx = if st.tx_data_pkts > 0 { (st.tx_retrans_pkts as f64 * 100.0) / st.tx_data_pkts as f64 } else { 0.0 };
    println!(
        "net-server done: sent={total_frames} in {:.2}s | data_pkts={} fec_pkts={} retx={} ({:.2}%) rtprop={:.2}ms btlbw={:.1}Mbps",
        start.elapsed().as_secs_f64(),
        st.tx_data_pkts,
        st.tx_fec_pkts,
        st.tx_retrans_pkts,
        retx,
        st.rtprop_us as f64 / 1000.0,
        st.btlbw_kbps as f64 / 1000.0,
    );
    let _ = mon.join();
    let _ = session.cmd_tx.send(EngineCmd::Shutdown);
}

fn run_net_client(peer_addr: &str, secs: u64) {
    let rt = tokio::runtime::Builder::new_multi_thread()
        .worker_threads(4)
        .enable_all()
        .build()
        .unwrap();
    let sock = rt.block_on(async {
        let s = tokio::net::UdpSocket::bind("0.0.0.0:0").await.unwrap();
        s.connect(peer_addr).await.unwrap();
        Arc::new(s)
    });
    let bbr = Arc::new(Mutex::new(PulseBbrState::new(60_000)));
    let (udp_tx_in, mut udp_tx_rx) = mpsc::unbounded_channel::<Vec<u8>>();
    let s_tx = sock.clone();
    rt.spawn(async move {
        while let Some(pkt) = udp_tx_rx.recv().await {
            let _ = s_tx.send(&pkt).await;
        }
    });
    let session = PulseSession::spawn(&rt, None, bbr, move |pkt: &[u8]| {
        udp_tx_in.send(pkt.to_vec()).is_ok()
    });
    let rx_raw_pkts = Arc::new(std::sync::atomic::AtomicU64::new(0));
    let rx_raw_c = rx_raw_pkts.clone();
    let dg_in = session.datagram_in.clone();
    let s_rx = sock;
    rt.spawn(async move {
        let mut buf = [0u8; 4096];
        while let Ok(n) = s_rx.recv(&mut buf).await {
            rx_raw_c.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
            if dg_in.send(Bytes::copy_from_slice(&buf[..n])).is_err() {
                break;
            }
        }
    });
    let (tx, rx) = oneshot::channel();
    let _ = session.cmd_tx.send(EngineCmd::Handshake { is_server: false, reply: tx });
    let lane = rt.block_on(async { tokio::time::timeout(Duration::from_secs(5), rx).await.unwrap().unwrap().unwrap() });
    println!("net-client connected to {peer_addr}");

    let start = Instant::now();
    let mut first_rx: Option<Instant> = None;
    let mut last_rx = Instant::now();
    let mut gaps = Vec::new();
    let mut stalls = 0u64;
    let mut frames = 0u64;
    let mut rx_bytes = 0u64;
    let deadline = start + Duration::from_secs(secs + 2);
    rt.block_on(async {
        let mut r = lane.rx.lock().unwrap();
        while Instant::now() < deadline {
            match tokio::time::timeout(Duration::from_millis(800), r.recv()).await {
                Ok(Some(Some(data))) => {
                    let now = Instant::now();
                    if first_rx.is_none() {
                        first_rx = Some(now);
                    }
                    if frames > 0 {
                        let gap = now.duration_since(last_rx).as_secs_f64() * 1000.0;
                        if gap > 33.3 {
                            stalls += 1;
                        }
                        gaps.push(gap);
                    }
                    last_rx = now;
                    rx_bytes += data.len() as u64;
                    frames += 1;
                }
                _ => break,
            }
        }
    });
    gaps.sort_by(|a, b| a.partial_cmp(b).unwrap_or(Ordering::Equal));
    let pct = |p: f64| if gaps.is_empty() { 0.0 } else { gaps[((gaps.len() - 1) as f64 * p).round() as usize] };
    let elapsed = first_rx
        .map(|f| last_rx.duration_since(f).as_secs_f64())
        .unwrap_or_else(|| start.elapsed().as_secs_f64())
        .max(0.001);
    let st = session.stats.snapshot();
    println!(
        "net-client summary: frames={frames} ({:.1} fps) rx={:.1}Mbps | raw_rx_pkts={} | gap p50={:.2}ms p95={:.2}ms p99={:.2}ms max={:.2}ms | stalls(>33ms)={stalls} | fec_0rtt_recovered={}",
        frames as f64 / elapsed,
        (rx_bytes as f64 * 8.0) / (elapsed * 1_000_000.0),
        rx_raw_pkts.load(std::sync::atomic::Ordering::Relaxed),
        pct(0.50),
        pct(0.95),
        pct(0.99),
        pct(1.0),
        st.rx_fec_recovered,
    );
    let _ = session.cmd_tx.send(EngineCmd::Shutdown);
}

fn main() {
    let args: Vec<String> = std::env::args().collect();
    if args.get(1).map(|s| s.as_str()) == Some("--net-server") {
        let bind = args.get(2).map(|s| s.as_str()).unwrap_or("0.0.0.0:39555");
        let fps: u64 = args.get(3).and_then(|s| s.parse().ok()).unwrap_or(120);
        let mbps: u64 = args.get(4).and_then(|s| s.parse().ok()).unwrap_or(60);
        let secs: u64 = args.get(5).and_then(|s| s.parse().ok()).unwrap_or(5);
        let adaptive = args.get(6).map(|s| s.as_str()) == Some("adaptive");
        run_net_server(bind, fps, mbps, secs, adaptive);
        return;
    }
    if args.get(1).map(|s| s.as_str()) == Some("--net-client") {
        let peer = args.get(2).map(|s| s.as_str()).unwrap_or("192.168.0.195:39555");
        let secs: u64 = args.get(3).and_then(|s| s.parse().ok()).unwrap_or(5);
        run_net_client(peer, secs);
        return;
    }
    println!("=== Solunar Pulse v1.3.0 Multi-Scenario Benchmark ===");
    run_scenario("1_LAN_120Hz_60M", 2.0, 0.5, 0.0, false, 120, 60, 4);
    run_scenario("2_WiFi_AWDL_120Hz_40M", 4.0, 2.0, 0.5, true, 120, 40, 4);
    run_scenario("3_Metro_40ms_1pct_25M", 40.0, 8.0, 1.0, false, 60, 25, 4);
    run_scenario("4_WeakWAN_80ms_5pct_15M", 80.0, 20.0, 5.0, false, 60, 15, 4);
    run_scenario("5_Extreme_150ms_10pct_10M", 150.0, 30.0, 10.0, false, 60, 10, 4);
}
