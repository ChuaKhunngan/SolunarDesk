// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 SolunarDesk Contributors (ChuaKhunngan/SolunarDesk)

//! Standalone diagnostic, loopback benchmark, and dynamic plugin verifier for `solunar-transport`.
//!
//! Run independently of the main desktop app and Flutter UI:
//!   cargo run -p solunar-transport --bin solunar-net-cli -- info
//!   cargo run -p solunar-transport --bin solunar-net-cli -- loopback
//!   cargo run -p solunar-transport --bin solunar-net-cli -- plugin-test target/debug/libsolunar_net.dylib

use std::{
    net::UdpSocket as StdUdpSocket,
    path::Path,
    sync::Arc,
    time::{Duration, Instant},
};

use hbb_common::{
    bytes::Bytes,
    sodiumoxide::crypto::secretbox,
    tokio::{self, net::UdpSocket},
    ResultType,
};
use solunar_protocol::port_hint::{MappingClass, PortHint};
use solunar_transport::{
    input_lane, KcpOptions, KcpProfile, KcpStream, LoadedNetPlugin, NET_PLUGIN_ABI_VERSION,
    TRANSPORT_PROTOCOL_VERSION,
};

#[tokio::main]
async fn main() -> ResultType<()> {
    let cmd = std::env::args().nth(1).unwrap_or_else(|| "info".to_string());
    match cmd.as_str() {
        "info" => {
            println!("solunar-transport v{}", env!("CARGO_PKG_VERSION"));
            println!("paired protocol version: {}", TRANSPORT_PROTOCOL_VERSION);
            println!("plugin C-ABI version: {}", NET_PLUGIN_ABI_VERSION);
            println!(
                "rendezvous candidates: {:?}",
                solunar_transport::rendezvous_ports::CANDIDATES
            );
            println!(
                "relay candidates: {:?}",
                solunar_transport::rendezvous_ports::RELAY_CANDIDATES
            );
            println!(
                "max spray ports: {}",
                solunar_transport::direct_p2p::MAX_SPRAY_PORTS
            );
            Ok(())
        }
        "loopback" => run_loopback().await,
        "plugin-test" => {
            let path = std::env::args().nth(2);
            run_plugin_test(path.as_deref())
        }
        "bench-server" => {
            let bind_addr = std::env::args()
                .nth(2)
                .unwrap_or_else(|| "0.0.0.0:39120".to_string());
            let fps: u64 = std::env::args()
                .nth(3)
                .and_then(|s| s.parse().ok())
                .unwrap_or(120);
            let mbps: u64 = std::env::args()
                .nth(4)
                .and_then(|s| s.parse().ok())
                .unwrap_or(60);
            let secs: u64 = std::env::args()
                .nth(5)
                .and_then(|s| s.parse().ok())
                .unwrap_or(8);
            let profile = parse_profile(std::env::args().nth(6).as_deref());
            run_bench_server(&bind_addr, fps, mbps, secs, profile).await
        }
        "bench-client" => {
            let peer_addr = std::env::args()
                .nth(2)
                .unwrap_or_else(|| "127.0.0.1:39120".to_string());
            let secs: u64 = std::env::args()
                .nth(3)
                .and_then(|s| s.parse().ok())
                .unwrap_or(8);
            let profile = parse_profile(std::env::args().nth(4).as_deref());
            run_bench_client(&peer_addr, secs, profile).await
        }
        "bench-compare" => {
            let path = std::env::args().nth(2).expect("usage: bench-compare <plugin_path> <label> [--single-lane]");
            let label = std::env::args().nth(3).unwrap_or_else(|| "plugin".to_string());
            let single_lane = std::env::args().any(|a| a == "--single-lane");
            run_bench_compare(&path, &label, single_lane).await
        }
        other => {
            eprintln!("Usage: solunar-net-cli [info|loopback|plugin-test [path]|bench-server <bind> <fps> <mbps> <secs>|bench-client <peer> <secs>]");
            eprintln!("Unknown subcommand: {other}");
            std::process::exit(2);
        }
    }
}

async fn run_loopback() -> ResultType<()> {
    let a = UdpSocket::bind("127.0.0.1:0").await?;
    let b = UdpSocket::bind("127.0.0.1:0").await?;
    a.connect(b.local_addr()?).await?;
    b.connect(a.local_addr()?).await?;
    let (a, b) = (Arc::new(a), Arc::new(b));

    let t0 = Instant::now();
    let opts = KcpOptions::default();
    let (accept_res, connect_res) = tokio::join!(
        KcpStream::accept_with_options(b, Duration::from_secs(5), None, opts),
        KcpStream::connect_with_options(a, Duration::from_secs(5), opts),
    );
    let (dialer, mut video_tx) = connect_res?;
    let (listener, mut video_rx) = accept_res?;
    println!("primary KCP lane connected in {:?}", t0.elapsed());

    let key = secretbox::gen_key();
    let t1 = Instant::now();
    let (input_tx, input_rx) = tokio::join!(
        input_lane::open(dialer.sibling(), key.clone(), true),
        input_lane::open(listener.sibling(), key, false),
    );
    let mut input_tx = input_tx?;
    let mut input_rx = input_rx?;
    println!("encrypted input sibling lane attached in {:?}", t1.elapsed());

    let t2 = Instant::now();
    video_tx.send_bytes(Bytes::from(vec![0xAB; 64 * 1024])).await?;
    input_tx.send_raw(b"key-down:Space".to_vec()).await?;

    let got_input = input_rx.next_timeout(2000).await.expect("input timeout")?;
    let got_video = video_rx.next_timeout(2000).await.expect("video timeout")?;
    println!(
        "roundtrip ok in {:?}: video={}B, input={}B",
        t2.elapsed(),
        got_video.len(),
        got_input.len()
    );
    Ok(())
}

fn free_loopback_addr() -> ResultType<String> {
    let s = StdUdpSocket::bind("127.0.0.1:0")?;
    Ok(s.local_addr()?.to_string())
}

fn run_plugin_test(path: Option<&str>) -> ResultType<()> {
    let plugin = match path {
        Some(p) => LoadedNetPlugin::load(Path::new(p))?,
        None => LoadedNetPlugin::load_default()?,
    };
    println!(
        "loaded plugin `{}` v{} (abi={}, proto={}) from {}",
        plugin.name(),
        plugin.version(),
        plugin.abi_version(),
        plugin.protocol_version(),
        plugin.path().display()
    );

    // 1. Verify paired protocol codecs across C-ABI boundary
    let hint = PortHint {
        port: 41234,
        stride: 2,
        allocated_after: 3,
        class: MappingClass::Sequential,
    };
    let packed = plugin.pack_port_hint(hint);
    assert_eq!(plugin.unpack_port_hint(packed), hint);
    let pkt = plugin.make_punch_packet(false, 0xCAFE_BABE_1234_5678)?;
    assert_eq!(plugin.parse_punch_tid(false, &pkt), Some(0xCAFE_BABE_1234_5678));

    // 2. Verify full dual-lane KCP + encrypted input lane over dlopen plugin
    let rt = Arc::new(plugin.create_runtime()?);
    let addr_a = free_loopback_addr()?;
    let addr_b = free_loopback_addr()?;

    let rt_accept = rt.clone();
    let (a_for_accept, b_for_accept) = (addr_a.clone(), addr_b.clone());
    let t0 = Instant::now();
    let accept_thread = std::thread::spawn(move || {
        rt_accept.kcp_accept(&b_for_accept, &a_for_accept, 5000, false)
    });
    let (dialer_sess, video_tx) = rt.kcp_connect(&addr_a, &addr_b, 5000, false)?;
    let (listener_sess, mut video_rx) = accept_thread.join().expect("accept thread panicked")?;
    println!("plugin primary KCP lane connected in {:?}", t0.elapsed());

    let key = secretbox::gen_key().0;
    let rt_input = rt.clone();
    let t1 = Instant::now();
    let input_accept_thread = std::thread::spawn(move || {
        let lane = rt_input.open_input_lane(&listener_sess, &key, false)?;
        Ok::<_, hbb_common::anyhow::Error>((listener_sess, lane))
    });
    let input_tx = rt.open_input_lane(&dialer_sess, &key, true)?;
    let (_listener_sess, mut input_rx) = input_accept_thread
        .join()
        .expect("input accept thread panicked")?;
    println!("plugin encrypted input lane attached in {:?}", t1.elapsed());

    let t2 = Instant::now();
    rt.send_bytes(&video_tx, &vec![0xCD; 64 * 1024])?;
    rt.send_raw(&input_tx, b"mouse-move:120,240")?;

    let got_input = rt.recv(&mut input_rx, 2000, 4096)?;
    let got_video = rt.recv(&mut video_rx, 2000, 128 * 1024)?;
    assert_eq!(got_input, b"mouse-move:120,240");
    assert_eq!(got_video.len(), 64 * 1024);
    println!(
        "plugin dual-lane roundtrip ok in {:?}: video={}B, input={}B, peer_silent_ms={:?}",
        t2.elapsed(),
        got_video.len(),
        got_input.len(),
        dialer_sess.peer_silent_ms()
    );
    Ok(())
}

fn parse_profile(arg: Option<&str>) -> KcpProfile {
    match arg.unwrap_or("lan") {
        "wan" | "balanced" => KcpProfile::WanBalanced,
        "weak" | "resilient" => KcpProfile::WeakNetResilient,
        _ => KcpProfile::LanUltra,
    }
}

/// Real-network high-bitrate video frame sender over KCP (emulates Host -> Viewer).
async fn run_bench_server(
    bind_addr: &str,
    fps: u64,
    mbps: u64,
    secs: u64,
    profile: KcpProfile,
) -> ResultType<()> {
    let pacing_kbps: u32 = match profile {
        KcpProfile::LanUltra => (mbps * 1500) as u32,
        KcpProfile::WanBalanced => (mbps * 1400) as u32,
        KcpProfile::WeakNetResilient => (mbps * 1300) as u32,
    };
    let max_burst: u32 = match profile {
        KcpProfile::LanUltra => 64 * 1024,
        KcpProfile::WanBalanced => 32 * 1024,
        KcpProfile::WeakNetResilient => 24 * 1024,
    };
    solunar_transport::kcp_stream::set_pacing_hook(Some(Arc::new(move || (pacing_kbps, max_burst))));

    let sock = UdpSocket::bind(bind_addr).await?;
    println!(
        "bench-server listening on {bind_addr} ({fps} fps, {mbps} Mbps, {secs}s, profile={profile:?})..."
    );
    let mut init_buf = vec![0u8; 2048];
    let (n, peer) = sock.recv_from(&mut init_buf).await?;
    sock.connect(peer).await?;
    let init_pkt = hbb_common::bytes::BytesMut::from(&init_buf[..n]);
    let (_kcp, mut stream) = KcpStream::accept_with_options(
        Arc::new(sock),
        Duration::from_secs(5),
        Some(init_pkt),
        KcpOptions::with_profile(profile, false),
    )
    .await?;
    println!("bench-server accepted KCP peer {peer}");
    solunar_transport::kcp_stream::reset_link_stats();

    let total_frames = fps * secs;
    let avg_frame_bytes = ((mbps * 1_000_000 / 8) / fps.max(1)).max(1024) as usize;
    let idr_bytes = (avg_frame_bytes * 3).min(256 * 1024);
    let interval = Duration::from_nanos(1_000_000_000 / fps.max(1));
    let start = Instant::now();

    for i in 0..total_frames {
        let target_t = start + interval * (i as u32);
        let now = Instant::now();
        if target_t > now {
            tokio::time::sleep(target_t - now).await;
        }
        let sz = if i % (fps * 2) == 0 {
            idr_bytes
        } else {
            avg_frame_bytes
        };
        let mut payload = vec![0x5Au8; sz];
        let ts_us = start.elapsed().as_micros() as u64;
        payload[0..8].copy_from_slice(&(i as u64).to_le_bytes());
        payload[8..16].copy_from_slice(&ts_us.to_le_bytes());
        if stream.send_bytes(Bytes::from(payload)).await.is_err() {
            break;
        }
    }
    let delta = solunar_transport::kcp_stream::take_link_stats_delta();
    println!(
        "bench-server done: sent={} frames in {:.2}s | tx_mbps={:.1} | retrans={} / {} segs ({:.2}%)",
        total_frames,
        start.elapsed().as_secs_f64(),
        delta.tx_kbps as f64 / 1000.0,
        delta.retransmit_packets,
        delta.tx_data_packets,
        delta.loss_permille as f64 / 10.0,
    );
    tokio::time::sleep(Duration::from_millis(300)).await;
    Ok(())
}

/// Real-network frame receiver measuring inter-frame jitter & stalls (>33ms).
async fn run_bench_client(peer_addr: &str, secs: u64, profile: KcpProfile) -> ResultType<()> {
    let sock = UdpSocket::bind("0.0.0.0:0").await?;
    sock.connect(peer_addr).await?;
    let (_kcp, mut stream) = KcpStream::connect_with_options(
        Arc::new(sock),
        Duration::from_secs(5),
        KcpOptions::with_profile(profile, false),
    )
    .await?;
    println!("bench-client connected to {peer_addr}");
    let start = Instant::now();
    let mut last_rx = Instant::now();
    let mut gaps_ms: Vec<f64> = Vec::new();
    let mut stalls_33ms = 0u64;
    let mut total_bytes = 0u64;
    let mut frames = 0u64;
    let deadline = start + Duration::from_secs(secs + 2);

    while Instant::now() < deadline {
        match stream.next_timeout(1000).await {
            Some(Ok(data)) => {
                let now = Instant::now();
                if frames > 0 {
                    let gap = now.duration_since(last_rx).as_secs_f64() * 1000.0;
                    if gap > 33.3 {
                        stalls_33ms += 1;
                    }
                    gaps_ms.push(gap);
                }
                last_rx = now;
                total_bytes += data.len() as u64;
                frames += 1;
            }
            _ => break,
        }
    }
    gaps_ms.sort_by(|a, b| a.partial_cmp(b).unwrap_or(std::cmp::Ordering::Equal));
    let pct = |p: f64| -> f64 {
        if gaps_ms.is_empty() {
            0.0
        } else {
            let idx = ((gaps_ms.len() as f64 - 1.0) * p).round() as usize;
            gaps_ms[idx.min(gaps_ms.len() - 1)]
        }
    };
    let elapsed = start.elapsed().as_secs_f64().max(0.001);
    println!(
        "bench-client summary: frames={} ({:.1} fps) | rx={:.1} Mbps | gap p50={:.2}ms p95={:.2}ms p99={:.2}ms max={:.2}ms | stalls(>33ms)={}",
        frames,
        frames as f64 / elapsed,
        (total_bytes as f64 * 8.0) / (elapsed * 1_000_000.0),
        pct(0.50),
        pct(0.95),
        pct(0.99),
        pct(1.0),
        stalls_33ms,
    );
    Ok(())
}

struct ImpairmentSpec {
    name: &'static str,
    one_way_ms: f64,
    jitter_ms: f64,
    loss_pct: f64,
    awdl: bool,
    fps: u64,
    mbps: u64,
    secs: u64,
}

struct XorRng(u64);
impl XorRng {
    fn next_f64(&mut self) -> f64 {
        let mut x = self.0;
        x ^= x << 13;
        x ^= x >> 7;
        x ^= x << 17;
        self.0 = x;
        (x as f64) / (u64::MAX as f64)
    }
}

struct ScheduledPkt {
    deliver_at: Instant,
    data: Vec<u8>,
}
impl PartialEq for ScheduledPkt {
    fn eq(&self, other: &Self) -> bool { self.deliver_at == other.deliver_at }
}
impl Eq for ScheduledPkt {}
impl PartialOrd for ScheduledPkt {
    fn partial_cmp(&self, other: &Self) -> Option<std::cmp::Ordering> {
        Some(self.cmp(other))
    }
}
impl Ord for ScheduledPkt {
    fn cmp(&self, other: &Self) -> std::cmp::Ordering {
        other.deliver_at.cmp(&self.deliver_at)
    }
}

/// Transparent bidirectional UDP packet-impairment proxy between two real C-ABI plugin endpoints.
async fn spawn_udp_impairment_proxy(
    client_addr: String,
    server_addr: String,
    one_way_ms: f64,
    jitter_ms: f64,
    loss_pct: f64,
    awdl: bool,
    stop: Arc<std::sync::atomic::AtomicBool>,
    wire_bytes_s2c: Arc<std::sync::atomic::AtomicU64>,
) -> ResultType<(String, String)> {
    // proxy_for_server receives packets from server_addr and forwards (impaired) to client_addr
    // proxy_for_client receives packets from client_addr and forwards (impaired) to server_addr
    let sock_c = Arc::new(UdpSocket::bind("127.0.0.1:0").await?);
    let sock_s = Arc::new(UdpSocket::bind("127.0.0.1:0").await?);
    let proxy_c_addr = sock_c.local_addr()?.to_string();
    let proxy_s_addr = sock_s.local_addr()?.to_string();

    let spawn_dir = |rx_sock: Arc<UdpSocket>,
                     tx_sock: Arc<UdpSocket>,
                     dst_addr: String,
                     seed: u64,
                     stop_flag: Arc<std::sync::atomic::AtomicBool>,
                     bytes_counter: Option<Arc<std::sync::atomic::AtomicU64>>| {
        let (q_tx, mut q_rx) = tokio::sync::mpsc::unbounded_channel::<Vec<u8>>();
        let stop_r = stop_flag.clone();
        tokio::spawn(async move {
            let mut buf = [0u8; 4096];
            while !stop_r.load(std::sync::atomic::Ordering::Relaxed) {
                match tokio::time::timeout(Duration::from_millis(50), rx_sock.recv(&mut buf)).await {
                    Ok(Ok(n)) => {
                        if let Some(ref c) = bytes_counter {
                            c.fetch_add(n as u64, std::sync::atomic::Ordering::Relaxed);
                        }
                        if q_tx.send(buf[..n].to_vec()).is_err() {
                            break;
                        }
                    }
                    Ok(Err(_)) => break,
                    Err(_) => continue,
                }
            }
        });
        tokio::spawn(async move {
            let mut rng = XorRng(seed);
            let mut heap: std::collections::BinaryHeap<ScheduledPkt> = std::collections::BinaryHeap::new();
            let epoch = Instant::now();
            while !stop_flag.load(std::sync::atomic::Ordering::Relaxed) {
                let next_due = heap.peek().map(|p| p.deliver_at);
                tokio::select! {
                    maybe = q_rx.recv() => {
                        let Some(data) = maybe else { break; };
                        let now = Instant::now();
                        // Never drop the very first 200ms handshake packets so all plugins connect cleanly.
                        let elapsed_ms = now.duration_since(epoch).as_millis() as u64;
                        if elapsed_ms > 200 && loss_pct > 0.0 && rng.next_f64() * 100.0 < loss_pct {
                            continue;
                        }
                        let mut delay_ms = (one_way_ms + (rng.next_f64() * 2.0 - 1.0) * jitter_ms).max(0.2);
                        if awdl && elapsed_ms > 200 {
                            let phase = elapsed_ms % 500;
                            if phase < 100 {
                                delay_ms += (100 - phase) as f64;
                            }
                        }
                        let deliver_at = now + Duration::from_secs_f64(delay_ms / 1000.0);
                        heap.push(ScheduledPkt { deliver_at, data });
                    }
                    _ = async {
                        if let Some(due) = next_due {
                            tokio::time::sleep_until(tokio::time::Instant::from_std(due)).await;
                        } else {
                            tokio::time::sleep(Duration::from_millis(50)).await;
                        }
                    } => {
                        let now = Instant::now();
                        while let Some(top) = heap.peek() {
                            if top.deliver_at <= now {
                                let p = heap.pop().unwrap();
                                let _ = tx_sock.send_to(&p.data, &dst_addr).await;
                            } else {
                                break;
                            }
                        }
                    }
                }
            }
        });
    };

    // Packets from server -> sock_s -> impaired -> sent from sock_c to client_addr
    spawn_dir(
        sock_s.clone(),
        sock_c.clone(),
        client_addr,
        0xCAFE_BABE_1111_2222,
        stop.clone(),
        Some(wire_bytes_s2c),
    );
    // Packets from client -> sock_c -> impaired -> sent from sock_s to server_addr
    spawn_dir(
        sock_c,
        sock_s,
        server_addr,
        0xDEAD_BEEF_3333_4444,
        stop,
        None,
    );
    Ok((proxy_c_addr, proxy_s_addr))
}

async fn run_bench_compare(plugin_path: &str, label: &str, single_lane: bool) -> ResultType<()> {
    let plugin = LoadedNetPlugin::load(Path::new(plugin_path))?;
    println!(
        "=== 2560x1600 @ 120Hz Multi-Network Benchmark: {} (`{}` v{}, single_lane={}) ===",
        label,
        plugin.name(),
        plugin.version(),
        single_lane
    );
    let specs = [
        ImpairmentSpec { name: "1_LAN_50M_2ms_0pct",         one_way_ms: 1.0,  jitter_ms: 0.25, loss_pct: 0.0,  awdl: false, fps: 120, mbps: 50, secs: 5 },
        ImpairmentSpec { name: "2_WiFi_AWDL_35M_8ms_0.5pct", one_way_ms: 4.0,  jitter_ms: 1.0,  loss_pct: 0.5,  awdl: true,  fps: 120, mbps: 35, secs: 5 },
        ImpairmentSpec { name: "3_Metro_25M_40ms_1pct",      one_way_ms: 20.0, jitter_ms: 4.0,  loss_pct: 1.0,  awdl: false, fps: 120, mbps: 25, secs: 5 },
        ImpairmentSpec { name: "4_WeakWAN_15M_80ms_5pct",    one_way_ms: 40.0, jitter_ms: 10.0, loss_pct: 5.0,  awdl: false, fps: 120, mbps: 15, secs: 5 },
        ImpairmentSpec { name: "5_Extreme_10M_120ms_10pct",  one_way_ms: 60.0, jitter_ms: 15.0, loss_pct: 10.0, awdl: false, fps: 120, mbps: 10, secs: 5 },
    ];

    for spec in specs {
        let rt = Arc::new(plugin.create_runtime()?);
        let client_addr = free_loopback_addr()?;
        let server_addr = free_loopback_addr()?;
        let stop = Arc::new(std::sync::atomic::AtomicBool::new(false));
        let wire_bytes_s2c = Arc::new(std::sync::atomic::AtomicU64::new(0));
        let (proxy_c_addr, proxy_s_addr) = spawn_udp_impairment_proxy(
            client_addr.clone(),
            server_addr.clone(),
            spec.one_way_ms,
            spec.jitter_ms,
            spec.loss_pct,
            spec.awdl,
            stop.clone(),
            wire_bytes_s2c.clone(),
        )
        .await?;

        let rt_srv = rt.clone();
        let (sa, ps) = (server_addr.clone(), proxy_s_addr.clone());
        let accept_handle = std::thread::spawn(move || rt_srv.kcp_accept(&sa, &ps, 6000, false));
        let (client_sess, client_primary) = rt.kcp_connect(&client_addr, &proxy_c_addr, 6000, false)?;
        let (server_sess, server_primary) = accept_handle.join().expect("accept panicked")?;

        // Open dual-lane input channel unless testing single-lane (HoL-coupled) mode
        let key = secretbox::gen_key().0;
        let (_keep_server_sess, input_tx_opt, input_rx_opt) = if !single_lane {
            let rt_in = rt.clone();
            let in_accept = std::thread::spawn(move || {
                let l = rt_in.open_input_lane(&server_sess, &key, false);
                (server_sess, l)
            });
            let c_in = rt.open_input_lane(&client_sess, &key, true);
            let (s_sess, s_in) = in_accept.join().expect("input accept panicked");
            match (c_in, s_in) {
                (Ok(tx), Ok(rx)) => (s_sess, Some(tx), Some(rx)),
                _ => (s_sess, None, None),
            }
        } else {
            (server_sess, None, None)
        };

        let start = Instant::now();
        let total_frames = spec.fps * spec.secs;
        let avg_bytes = ((spec.mbps * 1_000_000 / 8) / spec.fps).max(1024) as usize;
        let idr_bytes = (avg_bytes * 3).min(220 * 1024);
        let interval = Duration::from_nanos(1_000_000_000 / spec.fps);
        let send_deadline = start + Duration::from_secs(spec.secs);

        // Concurrent 100Hz mouse/keyboard input probe (client -> server)
        let input_e2e_ms = Arc::new(std::sync::Mutex::new(Vec::<f64>::new()));
        let input_done = Arc::new(std::sync::atomic::AtomicBool::new(false));
        let input_rx_handle = if let (Some(in_tx), Some(mut in_rx)) = (input_tx_opt, input_rx_opt) {
            let e2e_c = input_e2e_ms.clone();
            let done_c = input_done.clone();
            let rt_in_rx = rt.clone();
            let rx_t = std::thread::spawn(move || {
                while !done_c.load(std::sync::atomic::Ordering::Relaxed) {
                    match rt_in_rx.recv(&mut in_rx, 100, 4096) {
                        Ok(buf) if buf.len() >= 16 => {
                            let sent_us = u64::from_le_bytes(buf[8..16].try_into().unwrap());
                            let now_us = start.elapsed().as_micros() as u64;
                            let lat = now_us.saturating_sub(sent_us) as f64 / 1000.0;
                            e2e_c.lock().unwrap().push(lat);
                        }
                        _ => {}
                    }
                }
            });
            let rt_in_tx = rt.clone();
            let tx_t = std::thread::spawn(move || {
                let mut seq = 0u64;
                while Instant::now() < send_deadline {
                    let mut pkt = vec![0x49u8; 32];
                    pkt[0..8].copy_from_slice(&seq.to_le_bytes());
                    let ts_us = start.elapsed().as_micros() as u64;
                    pkt[8..16].copy_from_slice(&ts_us.to_le_bytes());
                    let _ = rt_in_tx.send_raw(&in_tx, &pkt);
                    seq += 1;
                    std::thread::sleep(Duration::from_millis(10));
                }
            });
            Some((tx_t, rx_t))
        } else {
            None
        };

        // Video sender (server -> client, 2560x1600 @ 120Hz)
        let rt_v_tx = rt.clone();
        let v_tx = std::thread::spawn(move || {
            for i in 0..total_frames {
                if Instant::now() >= send_deadline {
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
                let sz = if i % (spec.fps * 2) == 0 { idr_bytes } else { avg_bytes };
                let mut payload = vec![0x5Au8; sz];
                let ts_us = start.elapsed().as_micros() as u64;
                payload[0..8].copy_from_slice(&ts_us.to_le_bytes());
                if rt_v_tx.send_bytes(&server_primary, &payload).is_err() {
                    break;
                }
            }
            // Keep sender alive briefly so tail packets flush
            std::thread::sleep(Duration::from_millis(300));
        });

        // Video receiver (client)
        let mut v_rx = client_primary;
        let mut frames = 0u64;
        let mut rx_bytes = 0u64;
        let mut first_rx: Option<Instant> = None;
        let mut last_rx = start;
        let mut gaps_ms = Vec::new();
        let mut video_e2e_ms = Vec::new();
        let mut stalls = 0u64;
        let rx_deadline = start + Duration::from_secs(spec.secs) + Duration::from_millis(600);
        while Instant::now() < rx_deadline {
            match rt.recv(&mut v_rx, 200, 512 * 1024) {
                Ok(data) if !data.is_empty() => {
                    let now = Instant::now();
                    if first_rx.is_none() {
                        first_rx = Some(now);
                    }
                    if data.len() >= 8 {
                        let sent_us = u64::from_le_bytes(data[0..8].try_into().unwrap());
                        let now_us = now.duration_since(start).as_micros() as u64;
                        video_e2e_ms.push(now_us.saturating_sub(sent_us) as f64 / 1000.0);
                    }
                    if frames > 0 {
                        let gap = now.duration_since(last_rx).as_secs_f64() * 1000.0;
                        if gap > 33.3 {
                            stalls += 1;
                        }
                        gaps_ms.push(gap);
                    }
                    last_rx = now;
                    rx_bytes += data.len() as u64;
                    frames += 1;
                }
                Ok(_) => break,
                Err(_) => {
                    if Instant::now() >= send_deadline + Duration::from_millis(250) {
                        break;
                    }
                }
            }
        }

        input_done.store(true, std::sync::atomic::Ordering::Relaxed);
        stop.store(true, std::sync::atomic::Ordering::Relaxed);
        let _ = v_tx.join();
        if let Some((tx_t, rx_t)) = input_rx_handle {
            let _ = tx_t.join();
            let _ = rx_t.join();
        }

        let pct = |v: &mut Vec<f64>, p: f64| -> f64 {
            if v.is_empty() {
                return 0.0;
            }
            v.sort_by(|a, b| a.partial_cmp(b).unwrap_or(std::cmp::Ordering::Equal));
            v[((v.len() - 1) as f64 * p).round() as usize]
        };
        let elapsed = first_rx
            .map(|f| last_rx.duration_since(f).as_secs_f64())
            .unwrap_or(spec.secs as f64)
            .max(0.001);
        let wire_b = wire_bytes_s2c.load(std::sync::atomic::Ordering::Relaxed);
        let overhead_pct = if rx_bytes > 0 {
            ((wire_b as f64 / rx_bytes as f64) - 1.0) * 100.0
        } else {
            0.0
        };
        let mut in_v = input_e2e_ms.lock().unwrap().clone();
        // In single-lane mode, input suffers the exact same HoL video E2E latency!
        let (in_p50, in_p95) = if single_lane || in_v.is_empty() {
            (pct(&mut video_e2e_ms, 0.50), pct(&mut video_e2e_ms, 0.95))
        } else {
            (pct(&mut in_v, 0.50), pct(&mut in_v, 0.95))
        };
        println!(
            "[{:<26}] fps={:5.1} ({:3}/{:3}) | rx={:4.1}Mbps | vid_e2e p50={:5.1}ms p95={:5.1}ms max={:5.1}ms | gap_p95={:5.1}ms stalls={:3} | in_e2e p50={:5.1}ms p95={:5.1}ms | wire_ovh={:+.1}%",
            spec.name,
            frames as f64 / elapsed,
            frames,
            total_frames,
            (rx_bytes as f64 * 8.0) / (elapsed * 1_000_000.0),
            pct(&mut video_e2e_ms, 0.50),
            pct(&mut video_e2e_ms, 0.95),
            pct(&mut video_e2e_ms, 1.0),
            pct(&mut gaps_ms, 0.95),
            stalls,
            in_p50,
            in_p95,
            overhead_pct,
        );
    }
    Ok(())
}
