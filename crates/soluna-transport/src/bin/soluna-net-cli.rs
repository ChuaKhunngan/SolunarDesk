//! Standalone diagnostic, loopback benchmark, and dynamic plugin verifier for `soluna-transport`.
//!
//! Run independently of the main desktop app and Flutter UI:
//!   cargo run -p soluna-transport --bin soluna-net-cli -- info
//!   cargo run -p soluna-transport --bin soluna-net-cli -- loopback
//!   cargo run -p soluna-transport --bin soluna-net-cli -- plugin-test target/debug/libsoluna_net.dylib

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
use soluna_protocol::port_hint::{MappingClass, PortHint};
use soluna_transport::{
    input_lane, KcpOptions, KcpProfile, KcpStream, LoadedNetPlugin, NET_PLUGIN_ABI_VERSION,
    TRANSPORT_PROTOCOL_VERSION,
};

#[tokio::main]
async fn main() -> ResultType<()> {
    let cmd = std::env::args().nth(1).unwrap_or_else(|| "info".to_string());
    match cmd.as_str() {
        "info" => {
            println!("soluna-transport v{}", env!("CARGO_PKG_VERSION"));
            println!("paired protocol version: {}", TRANSPORT_PROTOCOL_VERSION);
            println!("plugin C-ABI version: {}", NET_PLUGIN_ABI_VERSION);
            println!(
                "rendezvous candidates: {:?}",
                soluna_transport::rendezvous_ports::CANDIDATES
            );
            println!(
                "relay candidates: {:?}",
                soluna_transport::rendezvous_ports::RELAY_CANDIDATES
            );
            println!(
                "max spray ports: {}",
                soluna_transport::direct_p2p::MAX_SPRAY_PORTS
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
        other => {
            eprintln!("Usage: soluna-net-cli [info|loopback|plugin-test [path]|bench-server <bind> <fps> <mbps> <secs>|bench-client <peer> <secs>]");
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
    soluna_transport::kcp_stream::set_pacing_hook(Some(Arc::new(move || (pacing_kbps, max_burst))));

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
    soluna_transport::kcp_stream::reset_link_stats();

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
    let delta = soluna_transport::kcp_stream::take_link_stats_delta();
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
