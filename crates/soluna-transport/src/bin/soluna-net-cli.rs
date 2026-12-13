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
    input_lane, KcpOptions, KcpStream, LoadedNetPlugin, NET_PLUGIN_ABI_VERSION,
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
        other => {
            eprintln!("Usage: soluna-net-cli [info|loopback|plugin-test [path]]");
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
