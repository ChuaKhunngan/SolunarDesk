// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 SolunarDesk Contributors (ChuaKhunngan/SolunarDesk)

use hbb_common::{
    anyhow,
    bytes::{Bytes, BytesMut},
    bytes_codec::BytesCodec,
    config, log,
    tcp::{DynTcpStream, FramedStream},
    tokio::{self, net::UdpSocket, sync::mpsc, sync::oneshot},
    tokio_util, ResultType, Stream,
};
use kcp_sys::{
    endpoint::ConnId,
    packet_def::{KcpPacket, KcpPacketHeader},
    stream,
};
pub use kcp_sys::endpoint::KcpEndpoint;
use std::{
    collections::HashMap,
    net::SocketAddr,
    sync::{
        atomic::{AtomicBool, AtomicU64, Ordering},
        Arc, Mutex, RwLock,
    },
    time::Instant,
};

use crate::congestion::TokenBucketPacer;

/// Delta transport statistics sampled from the active KCP/UDP data plane.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct LinkStatsDelta {
    pub tx_packets: u64,
    pub tx_data_packets: u64,
    pub retransmit_packets: u64,
    pub send_errors: u64,
    pub tx_bytes: u64,
    pub rx_packets: u64,
    pub rx_bytes: u64,
    pub elapsed_ms: u32,
    pub loss_permille: u32,
    pub tx_kbps: u32,
}

static STAT_TX_PACKETS: AtomicU64 = AtomicU64::new(0);
static STAT_TX_DATA_PACKETS: AtomicU64 = AtomicU64::new(0);
static STAT_RETRANSMIT_PACKETS: AtomicU64 = AtomicU64::new(0);
static STAT_SEND_ERRORS: AtomicU64 = AtomicU64::new(0);
static STAT_TX_BYTES: AtomicU64 = AtomicU64::new(0);
static STAT_RX_PACKETS: AtomicU64 = AtomicU64::new(0);
static STAT_RX_BYTES: AtomicU64 = AtomicU64::new(0);
static STAT_LAST_SNAPSHOT: Mutex<Option<Instant>> = Mutex::new(None);

/// Reset live KCP link telemetry counters (called when a new streaming session opens).
pub fn reset_link_stats() {
    STAT_TX_PACKETS.store(0, Ordering::Relaxed);
    STAT_TX_DATA_PACKETS.store(0, Ordering::Relaxed);
    STAT_RETRANSMIT_PACKETS.store(0, Ordering::Relaxed);
    STAT_SEND_ERRORS.store(0, Ordering::Relaxed);
    STAT_TX_BYTES.store(0, Ordering::Relaxed);
    STAT_RX_PACKETS.store(0, Ordering::Relaxed);
    STAT_RX_BYTES.store(0, Ordering::Relaxed);
    if let Ok(mut guard) = STAT_LAST_SNAPSHOT.lock() {
        *guard = Some(Instant::now());
    }
}

/// Atomically drain KCP link telemetry since the previous sample and compute
/// real-time retransmit/loss permille and TX throughput (kbps).
pub fn take_link_stats_delta() -> LinkStatsDelta {
    let now = Instant::now();
    let elapsed_ms = STAT_LAST_SNAPSHOT
        .lock()
        .ok()
        .map(|mut guard| {
            let prev = guard.replace(now);
            prev.map(|t| t.elapsed().as_millis().min(u32::MAX as u128) as u32)
                .unwrap_or(1000)
        })
        .unwrap_or(1000)
        .max(1);

    let tx_packets = STAT_TX_PACKETS.swap(0, Ordering::Relaxed);
    let tx_data_packets = STAT_TX_DATA_PACKETS.swap(0, Ordering::Relaxed);
    let retransmit_packets = STAT_RETRANSMIT_PACKETS.swap(0, Ordering::Relaxed);
    let send_errors = STAT_SEND_ERRORS.swap(0, Ordering::Relaxed);
    let tx_bytes = STAT_TX_BYTES.swap(0, Ordering::Relaxed);
    let rx_packets = STAT_RX_PACKETS.swap(0, Ordering::Relaxed);
    let rx_bytes = STAT_RX_BYTES.swap(0, Ordering::Relaxed);

    let loss_events = retransmit_packets.saturating_add(send_errors);
    let denom = tx_data_packets.max(tx_packets);
    let loss_permille = if denom > 0 {
        ((loss_events.saturating_mul(1000)) / denom).min(1000) as u32
    } else {
        0
    };
    let tx_kbps = ((tx_bytes.saturating_mul(8)) / (elapsed_ms as u64)).min(u32::MAX as u64) as u32;

    LinkStatsDelta {
        tx_packets,
        tx_data_packets,
        retransmit_packets,
        send_errors,
        tx_bytes,
        rx_packets,
        rx_bytes,
        elapsed_ms,
        loss_permille,
        tx_kbps,
    }
}

/// Parse KCP `DATA` packet segments (`IKCP_CMD_PUSH = 81`) to count transmitted
/// data segments and real retransmissions (`sn <= max_sn` per `(conv, src_session_id)`).
fn inspect_kcp_tx_packet(pkt: &[u8], max_sn_by_stream: &mut HashMap<(u32, u32), u32>) -> (u64, u64) {
    const HDR_LEN: usize = 14; // KcpPacketHeader packed size
    const FLAG_DATA: u8 = 0b0000_1000;
    const KCP_SEG_HDR_LEN: usize = 24;
    const IKCP_CMD_PUSH: u8 = 81;

    if pkt.len() < HDR_LEN + KCP_SEG_HDR_LEN || (pkt[12] & FLAG_DATA) == 0 {
        return (0, 0);
    }
    let src_session_id = u32::from_le_bytes([pkt[4], pkt[5], pkt[6], pkt[7]]);
    let mut offset = HDR_LEN;
    let mut data_segs = 0u64;
    let mut retrans_segs = 0u64;

    while offset + KCP_SEG_HDR_LEN <= pkt.len() {
        let seg_conv = u32::from_le_bytes([
            pkt[offset],
            pkt[offset + 1],
            pkt[offset + 2],
            pkt[offset + 3],
        ]);
        let cmd = pkt[offset + 4];
        let sn = u32::from_le_bytes([
            pkt[offset + 12],
            pkt[offset + 13],
            pkt[offset + 14],
            pkt[offset + 15],
        ]);
        let seg_len = u32::from_le_bytes([
            pkt[offset + 20],
            pkt[offset + 21],
            pkt[offset + 22],
            pkt[offset + 23],
        ]) as usize;

        if cmd == IKCP_CMD_PUSH {
            data_segs += 1;
            let key = (seg_conv, src_session_id);
            match max_sn_by_stream.get_mut(&key) {
                Some(max_sn) => {
                    if (sn.wrapping_sub(*max_sn) as i32) <= 0 {
                        retrans_segs += 1;
                    } else {
                        *max_sn = sn;
                    }
                }
                None => {
                    if max_sn_by_stream.len() < 64 {
                        max_sn_by_stream.insert(key, sn);
                    }
                }
            }
        }

        let next = offset
            .saturating_add(KCP_SEG_HDR_LEN)
            .saturating_add(seg_len);
        if next <= offset || next > pkt.len() {
            break;
        }
        offset = next;
    }

    (data_segs, retrans_segs)
}

pub type PacingHook = Arc<dyn Fn() -> (u32, u32) + Send + Sync>;

static PACING_HOOK: RwLock<Option<PacingHook>> = RwLock::new(None);

/// Registers a callback returning `(pacing_rate_kbps, max_burst_bytes)` for
/// smoothing KCP/UDP video bursts. Returning `(0, _)` disables pacing.
pub fn set_pacing_hook(hook: Option<PacingHook>) {
    if let Ok(mut guard) = PACING_HOOK.write() {
        *guard = hook;
    }
}

fn current_pacing_params() -> (u32, u32) {
    PACING_HOOK
        .read()
        .ok()
        .and_then(|g| g.as_ref().map(|f| f()))
        .unwrap_or((0, 0))
}

/// Adaptive KCP scheduling profiles.
///
/// Built-in default (`KcpProfile::LanUltra`) preserves the exact v0.5.0
/// high-refresh LAN profile so the main desktop binary is unaffected unless
/// an external kernel explicitly selects another tier.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum KcpProfile {
    /// Low-RTT LAN / Wi-Fi 6/7 high-refresh (120/144Hz):
    /// 2ms flush interval, 1360B MTU, 2048/2048 window, fastresend=2.
    #[default]
    LanUltra,
    /// Metro / cross-ISP WAN (15-70ms RTT, 1-4% loss, moderate jitter):
    /// 5ms flush interval, 1280B MTU, 1024/1024 window, fastresend=4 (absorbs reordering).
    WanBalanced,
    /// High-latency / lossy WAN (>=70ms RTT or >=4% loss):
    /// 10ms flush interval, 1200B MTU, 512/512 window, fastresend=5, nc=0 (congestion window on).
    WeakNetResilient,
}

/// Runtime tuning options for a KCP endpoint.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct KcpOptions {
    /// Opt in to KCP's built-in congestion window (`nc=0`) instead of the
    /// pure turbo profile (`nc=1`). Sender-side only; no wire negotiation needed.
    pub congestion_control: bool,
    /// KCP wire/scheduler profile. Defaults to `LanUltra` (built-in v0.5.0).
    pub profile: KcpProfile,
}

impl KcpOptions {
    pub fn with_congestion_control(congestion_control: bool) -> Self {
        Self {
            congestion_control,
            profile: KcpProfile::LanUltra,
        }
    }

    pub fn with_profile(profile: KcpProfile, congestion_control: bool) -> Self {
        Self {
            congestion_control,
            profile,
        }
    }
}

pub struct KcpStream {
    endpoint: Arc<KcpEndpoint>,
    conn_id: ConnId,
    stop_sender: Option<oneshot::Sender<()>>,
    local_addr: Option<SocketAddr>,
    pacing_enabled: Arc<AtomicBool>,
}

#[derive(Clone)]
pub struct KcpSibling {
    endpoint: Arc<KcpEndpoint>,
    local_addr: Option<SocketAddr>,
    pacing_enabled: Arc<AtomicBool>,
}

impl KcpSibling {
    pub fn set_pacing_enabled(&self, enabled: bool) {
        self.pacing_enabled.store(enabled, Ordering::Relaxed);
    }

    pub async fn open(&self, timeout: std::time::Duration, dial: bool) -> ResultType<Stream> {
        let conn_id = if dial {
            self.endpoint.connect(timeout, 0, 0, Bytes::new()).await?
        } else {
            tokio::time::timeout(timeout, self.endpoint.accept()).await??
        };
        let stream = stream::KcpStream::new(&self.endpoint, conn_id)
            .ok_or_else(|| anyhow::anyhow!("Could not open sibling KCP stream"))?;
        Ok(KcpStream::create_framed(stream, self.local_addr))
    }
}

/// Enlarge OS UDP socket send/receive buffers (up to 4 MiB, stepping down gracefully
/// to respect platform caps such as macOS `kern.ipc.maxsockbuf`) so KCP/SLNP bursts during
/// high-bitrate streaming and LAN file transfers do not drop packets in the kernel.
pub fn tune_udp_socket_buffers(socket: &UdpSocket) {
    const CANDIDATES: [i32; 4] = [4 * 1024 * 1024, 2 * 1024 * 1024, 1024 * 1024, 512 * 1024];
    #[cfg(unix)]
    {
        use std::os::unix::io::AsRawFd;
        let fd = socket.as_raw_fd();
        for &opt in &[hbb_common::libc::SO_SNDBUF, hbb_common::libc::SO_RCVBUF] {
            for &sz in &CANDIDATES {
                let val = sz as hbb_common::libc::c_int;
                let rc = unsafe {
                    hbb_common::libc::setsockopt(
                        fd,
                        hbb_common::libc::SOL_SOCKET,
                        opt,
                        (&val as *const hbb_common::libc::c_int) as *const _,
                        std::mem::size_of::<hbb_common::libc::c_int>()
                            as hbb_common::libc::socklen_t,
                    )
                };
                if rc == 0 {
                    break;
                }
            }
        }
    }
    #[cfg(windows)]
    {
        use std::os::windows::io::AsRawSocket;
        #[link(name = "ws2_32")]
        extern "system" {
            fn setsockopt(
                s: usize,
                level: i32,
                optname: i32,
                optval: *const u8,
                optlen: i32,
            ) -> i32;
        }
        const SOL_SOCKET_WIN: i32 = 0xffff;
        const SO_SNDBUF_WIN: i32 = 0x1001;
        const SO_RCVBUF_WIN: i32 = 0x1002;
        let raw = socket.as_raw_socket() as usize;
        for &opt in &[SO_SNDBUF_WIN, SO_RCVBUF_WIN] {
            for &sz in &CANDIDATES {
                let rc = unsafe {
                    setsockopt(
                        raw,
                        SOL_SOCKET_WIN,
                        opt,
                        (&sz as *const i32) as *const u8,
                        std::mem::size_of::<i32>() as i32,
                    )
                };
                if rc == 0 {
                    break;
                }
            }
        }
    }
    #[cfg(not(any(unix, windows)))]
    {
        let _ = socket;
    }
}

const KCP_IO_ERR_LOG_INTERVAL: std::time::Duration = std::time::Duration::from_secs(5);
static KCP_SEND_ERR_LOG: hbb_common::log_throttle::LogThrottle =
    hbb_common::log_throttle::LogThrottle::new(KCP_IO_ERR_LOG_INTERVAL);
static KCP_RECV_ERR_LOG: hbb_common::log_throttle::LogThrottle =
    hbb_common::log_throttle::LogThrottle::new(KCP_IO_ERR_LOG_INTERVAL);

impl KcpStream {
    fn apply_kcp_config(endpoint: &mut KcpEndpoint, options: KcpOptions) {
        let cc = options.congestion_control;
        let profile = options.profile;
        endpoint.set_kcp_config_factory(Box::new(move |conv| {
            let mut config = kcp_sys::ffi_safe::KcpConfig::new_turbo(conv);
            match profile {
                KcpProfile::LanUltra => {
                    // High-refresh (120/144Hz) low-jitter KCP profile (built-in v0.5.0 default).
                    config.mtu = Some(1360);
                    config.sndwnd = Some(2048);
                    config.rcvwnd = Some(2048);
                    config.interval = Some(2);
                    config.nodelay = Some(1);
                    config.resend = Some(2);
                    config.nc = Some(if cc { 0 } else { 1 });
                }
                KcpProfile::WanBalanced => {
                    // Cross-ISP / metro WAN: wider fast-resend threshold absorbs jitter reordering
                    // while keeping nc=1 so video bitrate is controlled smoothly by SolunarCC, not cwnd collapse.
                    config.mtu = Some(1280);
                    config.sndwnd = Some(1024);
                    config.rcvwnd = Some(1024);
                    config.interval = Some(5);
                    config.nodelay = Some(1);
                    config.resend = Some(6);
                    config.nc = Some(if cc { 0 } else { 1 });
                }
                KcpProfile::WeakNetResilient => {
                    // High-RTT / high-loss / heavy-jitter WAN: disable spurious fast-resend (resend=0,
                    // rely on KCP's adaptive SRTT RTO) and keep nc=1 + 1024 window so cwnd never stalls to 0 fps.
                    config.mtu = Some(1200);
                    config.sndwnd = Some(1024);
                    config.rcvwnd = Some(1024);
                    config.interval = Some(10);
                    config.nodelay = Some(1);
                    config.resend = Some(0);
                    config.nc = Some(1);
                }
            }
            config
        }));
    }

    /// How long since a valid packet was last received from the peer, or `None` once the
    /// connection is gone. Answered by the KCP endpoint's own tasks, not by the session's read
    /// loop, so it stays meaningful while that loop is busy sending a large message; and the
    /// endpoint pings an idle peer often enough that silence here means the peer, not quiet.
    pub fn peer_silent_for(&self) -> Option<std::time::Duration> {
        self.endpoint.peer_silent_for(&self.conn_id)
    }

    pub fn set_pacing_enabled(&self, enabled: bool) {
        self.pacing_enabled.store(enabled, Ordering::Relaxed);
    }

    pub fn sibling(&self) -> KcpSibling {
        KcpSibling {
            endpoint: self.endpoint.clone(),
            local_addr: self.local_addr,
            pacing_enabled: self.pacing_enabled.clone(),
        }
    }

    fn create_framed(stream: stream::KcpStream, local_addr: Option<SocketAddr>) -> Stream {
        Stream::Tcp(FramedStream(
            tokio_util::codec::Framed::new(DynTcpStream(Box::new(stream)), BytesCodec::new()),
            local_addr.unwrap_or(config::Config::get_any_listen_addr(true)),
            None,
            0,
        ))
    }

    pub async fn accept(
        udp_socket: Arc<UdpSocket>,
        timeout: std::time::Duration,
        init_packet: Option<BytesMut>,
    ) -> ResultType<(Self, Stream)> {
        Self::accept_with_options(udp_socket, timeout, init_packet, KcpOptions::default()).await
    }

    pub async fn accept_with_options(
        udp_socket: Arc<UdpSocket>,
        timeout: std::time::Duration,
        init_packet: Option<BytesMut>,
        options: KcpOptions,
    ) -> ResultType<(Self, Stream)> {
        let mut endpoint = KcpEndpoint::new();
        Self::apply_kcp_config(&mut endpoint, options);
        endpoint.run().await;

        let (input, output) = (
            endpoint.input_sender(),
            endpoint
                .output_receiver()
                .ok_or_else(|| anyhow::anyhow!("Failed to get output receiver"))?,
        );
        let (stop_sender, stop_receiver) = oneshot::channel();
        let pacing_enabled = Arc::new(AtomicBool::new(true));
        if let Some(packet) = init_packet {
            if packet.len() >= std::mem::size_of::<KcpPacketHeader>() {
                input.send(packet.into()).await?;
            }
        }
        Self::kcp_io(
            udp_socket.clone(),
            input,
            output,
            stop_receiver,
            pacing_enabled.clone(),
        )
        .await;

        let conn_id = tokio::time::timeout(timeout, endpoint.accept()).await??;
        if let Some(stream) = stream::KcpStream::new(&endpoint, conn_id) {
            Ok((
                Self {
                    endpoint: Arc::new(endpoint),
                    conn_id,
                    stop_sender: Some(stop_sender),
                    local_addr: udp_socket.local_addr().ok(),
                    pacing_enabled,
                },
                Self::create_framed(stream, udp_socket.local_addr().ok()),
            ))
        } else {
            Err(anyhow::anyhow!("Failed to create KcpStream"))
        }
    }

    pub async fn connect(
        udp_socket: Arc<UdpSocket>,
        timeout: std::time::Duration,
    ) -> ResultType<(Self, Stream)> {
        Self::connect_with_options(udp_socket, timeout, KcpOptions::default()).await
    }

    pub async fn connect_with_options(
        udp_socket: Arc<UdpSocket>,
        timeout: std::time::Duration,
        options: KcpOptions,
    ) -> ResultType<(Self, Stream)> {
        let mut endpoint = KcpEndpoint::new();
        Self::apply_kcp_config(&mut endpoint, options);
        endpoint.run().await;

        let (input, output) = (
            endpoint.input_sender(),
            endpoint
                .output_receiver()
                .ok_or_else(|| anyhow::anyhow!("Failed to get output receiver"))?,
        );
        let (stop_sender, stop_receiver) = oneshot::channel();
        let pacing_enabled = Arc::new(AtomicBool::new(true));
        Self::kcp_io(
            udp_socket.clone(),
            input,
            output,
            stop_receiver,
            pacing_enabled.clone(),
        )
        .await;

        let conn_id = endpoint.connect(timeout, 0, 0, Bytes::new()).await?;
        if let Some(stream) = stream::KcpStream::new(&endpoint, conn_id) {
            Ok((
                Self {
                    endpoint: Arc::new(endpoint),
                    conn_id,
                    stop_sender: Some(stop_sender),
                    local_addr: udp_socket.local_addr().ok(),
                    pacing_enabled,
                },
                Self::create_framed(stream, udp_socket.local_addr().ok()),
            ))
        } else {
            Err(anyhow::anyhow!("Failed to create KcpStream"))
        }
    }

    /// Create an attached KCP endpoint over a custom datagram carrier (ABI v4 step 1).
    /// Returns immediately so the host can begin feeding inbound datagrams before
    /// calling [`KcpStream::complete_datagram_handshake`].
    pub async fn create_datagram_endpoint<F>(
        init_packet: Option<BytesMut>,
        options: KcpOptions,
        send_datagram: F,
    ) -> ResultType<(Arc<KcpEndpoint>, oneshot::Sender<()>, mpsc::UnboundedSender<Bytes>)>
    where
        F: Fn(&[u8]) -> bool + Send + Sync + 'static,
    {
        let mut endpoint = KcpEndpoint::new();
        Self::apply_kcp_config(&mut endpoint, options);
        endpoint.run().await;

        let (input, output) = (
            endpoint.input_sender(),
            endpoint
                .output_receiver()
                .ok_or_else(|| anyhow::anyhow!("Failed to get output receiver"))?,
        );
        let (stop_sender, stop_receiver) = oneshot::channel();
        if let Some(packet) = init_packet {
            if packet.len() >= std::mem::size_of::<KcpPacketHeader>() {
                input.send(packet.into()).await?;
            }
        }
        let (rx_tx, rx_rx) = mpsc::unbounded_channel::<Bytes>();
        Self::kcp_io_datagram(input, output, rx_rx, stop_receiver, send_datagram).await;
        Ok((Arc::new(endpoint), stop_sender, rx_tx))
    }

    /// Complete connect/accept handshake on an attached datagram endpoint (ABI v4 step 2).
    pub async fn complete_datagram_handshake(
        endpoint: Arc<KcpEndpoint>,
        stop_sender: oneshot::Sender<()>,
        is_server: bool,
        timeout: std::time::Duration,
    ) -> ResultType<(Self, Stream)> {
        let conn_id = if is_server {
            tokio::time::timeout(timeout, endpoint.accept()).await??
        } else {
            endpoint.connect(timeout, 0, 0, Bytes::new()).await?
        };
        if let Some(stream) = stream::KcpStream::new(&endpoint, conn_id) {
            Ok((
                Self {
                    endpoint,
                    conn_id,
                    stop_sender: Some(stop_sender),
                    local_addr: None,
                    pacing_enabled: Arc::new(AtomicBool::new(true)),
                },
                Self::create_framed(stream, None),
            ))
        } else {
            Err(anyhow::anyhow!("Failed to create attached KcpStream"))
        }
    }

    async fn kcp_io_datagram<F>(
        input: mpsc::Sender<KcpPacket>,
        mut output: mpsc::Receiver<KcpPacket>,
        mut rx_rx: mpsc::UnboundedReceiver<Bytes>,
        stop_receiver: oneshot::Receiver<()>,
        send_datagram: F,
    ) where
        F: Fn(&[u8]) -> bool + Send + Sync + 'static,
    {
        let (stop_tx, stop_rx_tx) = tokio::sync::watch::channel(false);
        let mut stop_rx_rx = stop_rx_tx.clone();
        let mut stop_rx_send = stop_rx_tx;

        tokio::spawn(async move {
            let _ = stop_receiver.await;
            let _ = stop_tx.send(true);
        });

        // Dedicated TX task (paced, with KCP retransmit telemetry)
        tokio::spawn(async move {
            let mut pacer = TokenBucketPacer::new();
            let mut max_sn_by_stream: HashMap<(u32, u32), u32> = HashMap::new();
            loop {
                let data = tokio::select! {
                    biased;
                    _ = stop_rx_send.changed() => break,
                    pkt = output.recv() => match pkt {
                        Some(d) => d,
                        None => break,
                    }
                };
                let pkt = data.inner();
                let (data_segs, retrans_segs) = inspect_kcp_tx_packet(&pkt, &mut max_sn_by_stream);
                STAT_TX_PACKETS.fetch_add(1, Ordering::Relaxed);
                STAT_TX_BYTES.fetch_add(pkt.len() as u64, Ordering::Relaxed);
                if data_segs > 0 {
                    STAT_TX_DATA_PACKETS.fetch_add(data_segs, Ordering::Relaxed);
                }
                if retrans_segs > 0 {
                    STAT_RETRANSMIT_PACKETS.fetch_add(retrans_segs, Ordering::Relaxed);
                }
                if data_segs > 0 && retrans_segs == 0 {
                    let (pacing_kbps, max_burst) = current_pacing_params();
                    let wait = pacer
                        .delay_for(pkt.len(), pacing_kbps, max_burst)
                        .min(std::time::Duration::from_millis(2));
                    if !wait.is_zero() {
                        tokio::select! {
                            biased;
                            _ = stop_rx_send.changed() => break,
                            _ = tokio::time::sleep(wait) => {}
                        }
                    }
                }
                if !send_datagram(&pkt) {
                    STAT_SEND_ERRORS.fetch_add(1, Ordering::Relaxed);
                    tokio::time::sleep(std::time::Duration::from_millis(5)).await;
                }
            }
        });

        // Dedicated RX task (receives host-fed datagrams, never blocked by TX pacing)
        tokio::spawn(async move {
            loop {
                let pkt = tokio::select! {
                    biased;
                    _ = stop_rx_rx.changed() => break,
                    p = rx_rx.recv() => match p {
                        Some(d) => d,
                        None => break,
                    }
                };
                if pkt.len() < std::mem::size_of::<KcpPacketHeader>() {
                    continue;
                }
                STAT_RX_PACKETS.fetch_add(1, Ordering::Relaxed);
                STAT_RX_BYTES.fetch_add(pkt.len() as u64, Ordering::Relaxed);
                if input.send(BytesMut::from(pkt.as_ref()).into()).await.is_err() {
                    break;
                }
            }
        });
    }

    async fn kcp_io(
        udp_socket: Arc<UdpSocket>,
        input: mpsc::Sender<KcpPacket>,
        mut output: mpsc::Receiver<KcpPacket>,
        stop_receiver: oneshot::Receiver<()>,
        pacing_enabled: Arc<AtomicBool>,
    ) {
        tune_udp_socket_buffers(&udp_socket);

        // Fan out the single stop signal to independent TX (paced) and RX tasks
        // so TokenBucketPacer sleeps NEVER stall incoming ACK/data reception.
        let (stop_tx, stop_rx_tx) = tokio::sync::watch::channel(false);
        let mut stop_rx_rx = stop_rx_tx.clone();
        let mut stop_rx_send = stop_rx_tx;

        tokio::spawn(async move {
            let _ = stop_receiver.await;
            let _ = stop_tx.send(true);
        });

        // Dedicated TX task (with TokenBucketPacer & live KCP retransmit telemetry).
        // When video pacing is bypassed (e.g. file transfer) or inactive (pacing_kbps == 0),
        // drain up to 32 queued datagrams per batch and transmit via `send_udp_batch`
        // (`sendmsg_x` on macOS / `sendmmsg` on Linux / `try_send` burst on Windows) to avoid
        // per-packet async syscall serialization.
        let udp_tx = udp_socket.clone();
        tokio::spawn(async move {
            let mut pacer = TokenBucketPacer::new();
            let mut max_sn_by_stream: HashMap<(u32, u32), u32> = HashMap::new();
            let mut batch: Vec<Bytes> = Vec::with_capacity(32);
            loop {
                let data = tokio::select! {
                    biased;
                    _ = stop_rx_send.changed() => {
                        log::debug!("KCP TX loop received stop signal");
                        break;
                    }
                    pkt = output.recv() => match pkt {
                        Some(d) => d,
                        None => {
                            log::debug!("KCP TX channel closed");
                            break;
                        }
                    }
                };
                let apply_pacing = pacing_enabled.load(Ordering::Relaxed);
                let (pacing_kbps, max_burst) = if apply_pacing {
                    current_pacing_params()
                } else {
                    (0, 0)
                };

                if pacing_kbps == 0 {
                    batch.clear();
                    let first = data.inner();
                    let (data_segs, retrans_segs) =
                        inspect_kcp_tx_packet(&first, &mut max_sn_by_stream);
                    STAT_TX_PACKETS.fetch_add(1, Ordering::Relaxed);
                    STAT_TX_BYTES.fetch_add(first.len() as u64, Ordering::Relaxed);
                    if data_segs > 0 {
                        STAT_TX_DATA_PACKETS.fetch_add(data_segs, Ordering::Relaxed);
                    }
                    if retrans_segs > 0 {
                        STAT_RETRANSMIT_PACKETS.fetch_add(retrans_segs, Ordering::Relaxed);
                    }
                    batch.push(first.freeze());
                    while batch.len() < 32 {
                        match output.try_recv() {
                            Ok(more) => {
                                let p = more.inner();
                                let (ds, rs) = inspect_kcp_tx_packet(&p, &mut max_sn_by_stream);
                                STAT_TX_PACKETS.fetch_add(1, Ordering::Relaxed);
                                STAT_TX_BYTES.fetch_add(p.len() as u64, Ordering::Relaxed);
                                if ds > 0 {
                                    STAT_TX_DATA_PACKETS.fetch_add(ds, Ordering::Relaxed);
                                }
                                if rs > 0 {
                                    STAT_RETRANSMIT_PACKETS.fetch_add(rs, Ordering::Relaxed);
                                }
                                batch.push(p.freeze());
                            }
                            Err(_) => break,
                        }
                    }
                    let sent = crate::direct_p2p::send_udp_batch(&udp_tx, &batch);
                    for rem in &batch[sent..] {
                        if let Err(e) = udp_tx.send(rem).await {
                            STAT_SEND_ERRORS.fetch_add(1, Ordering::Relaxed);
                            if let Some(n) = KCP_SEND_ERR_LOG.due() {
                                log::debug!("KCP send error x{n} (treated as loss), last: {e}");
                            }
                            tokio::time::sleep(std::time::Duration::from_millis(5)).await;
                            break;
                        }
                    }
                    continue;
                }

                let pkt = data.inner();
                let (data_segs, retrans_segs) = inspect_kcp_tx_packet(&pkt, &mut max_sn_by_stream);
                STAT_TX_PACKETS.fetch_add(1, Ordering::Relaxed);
                STAT_TX_BYTES.fetch_add(pkt.len() as u64, Ordering::Relaxed);
                if data_segs > 0 {
                    STAT_TX_DATA_PACKETS.fetch_add(data_segs, Ordering::Relaxed);
                }
                if retrans_segs > 0 {
                    STAT_RETRANSMIT_PACKETS.fetch_add(retrans_segs, Ordering::Relaxed);
                }
                if data_segs > 0 && retrans_segs == 0 {
                    let wait = pacer
                        .delay_for(pkt.len(), pacing_kbps, max_burst)
                        .min(std::time::Duration::from_millis(2));
                    if !wait.is_zero() {
                        tokio::select! {
                            biased;
                            _ = stop_rx_send.changed() => break,
                            _ = tokio::time::sleep(wait) => {}
                        }
                    }
                }
                if let Err(e) = udp_tx.send(&pkt).await {
                    STAT_SEND_ERRORS.fetch_add(1, Ordering::Relaxed);
                    if let Some(n) = KCP_SEND_ERR_LOG.due() {
                        log::debug!("KCP send error x{n} (treated as loss), last: {e}");
                    }
                    tokio::time::sleep(std::time::Duration::from_millis(10)).await;
                }
            }
        });

        // Dedicated RX task (never blocked by TX pacing sleeps)
        let udp_rx = udp_socket;
        tokio::spawn(async move {
            let mut buf = vec![0; 2048];
            loop {
                let result = tokio::select! {
                    biased;
                    _ = stop_rx_rx.changed() => {
                        log::debug!("KCP RX loop received stop signal");
                        break;
                    }
                    res = udp_rx.recv_from(&mut buf) => res,
                };
                match result {
                    Ok((size, _)) => {
                        if size < std::mem::size_of::<KcpPacketHeader>() {
                            continue;
                        }
                        STAT_RX_PACKETS.fetch_add(1, Ordering::Relaxed);
                        STAT_RX_BYTES.fetch_add(size as u64, Ordering::Relaxed);
                        if input
                            .send(BytesMut::from(&buf[..size]).into())
                            .await
                            .is_err()
                        {
                            log::debug!("KCP RX input channel closed");
                            break;
                        }
                    }
                    Err(e) => {
                        if let Some(n) = KCP_RECV_ERR_LOG.due() {
                            log::debug!("KCP recv error x{n} (treated as loss), last: {e}");
                        }
                        tokio::time::sleep(std::time::Duration::from_millis(10)).await;
                    }
                }
            }
        });
    }
}

impl Drop for KcpStream {
    fn drop(&mut self) {
        if let Some(sender) = self.stop_sender.take() {
            let _ = sender.send(());
        }
    }
}

#[cfg(any(test, feature = "test-utils"))]
pub mod test_support {
    use super::*;
    use std::time::Duration;

    pub async fn connected_pair() -> (Arc<UdpSocket>, Arc<UdpSocket>) {
        let a = UdpSocket::bind("127.0.0.1:0").await.unwrap();
        let b = UdpSocket::bind("127.0.0.1:0").await.unwrap();
        a.connect(b.local_addr().unwrap()).await.unwrap();
        b.connect(a.local_addr().unwrap()).await.unwrap();
        (Arc::new(a), Arc::new(b))
    }

    pub async fn establish() -> ((KcpStream, Stream), (KcpStream, Stream)) {
        establish_with_options(KcpOptions::default()).await
    }

    pub async fn establish_with_options(
        options: KcpOptions,
    ) -> ((KcpStream, Stream), (KcpStream, Stream)) {
        let (a, b) = connected_pair().await;
        let (accept_res, connect_res) = tokio::join!(
            KcpStream::accept_with_options(b, Duration::from_secs(5), None, options),
            KcpStream::connect_with_options(a, Duration::from_secs(5), options)
        );
        (
            connect_res.expect("connect over loopback"),
            accept_res.expect("accept over loopback"),
        )
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use super::test_support::establish;

    #[tokio::test]
    async fn test_kcp_stream_loopback_roundtrip_and_close() {
        let ((_guard_a, mut stream_a), (_guard_b, mut stream_b)) = establish().await;

        stream_a
            .send_bytes(Bytes::from_static(b"ping"))
            .await
            .unwrap();
        let got = stream_b.next_timeout(5000).await.unwrap().unwrap();
        assert_eq!(&got[..], b"ping");

        stream_b
            .send_bytes(Bytes::from_static(b"pong"))
            .await
            .unwrap();
        let got = stream_a.next_timeout(5000).await.unwrap().unwrap();
        assert_eq!(&got[..], b"pong");

        drop(stream_a);
        match stream_b.next_timeout(10_000).await {
            None | Some(Err(_)) => {}
            Some(Ok(data)) => panic!("unexpected data after close: {:?}", data),
        }
    }

    #[tokio::test]
    async fn test_kcp_stream_close_delivers_all_frames() {
        let ((_guard_a, mut tx), (_guard_b, mut rx)) = establish().await;

        const N: usize = 50;
        let payload = vec![7u8; 32 * 1024];
        for _ in 0..N {
            tx.send_bytes(Bytes::from(payload.clone())).await.unwrap();
        }
        drop(tx);

        let mut got = 0usize;
        loop {
            match rx.next_timeout(10_000).await {
                Some(Ok(data)) => {
                    assert_eq!(data.len(), payload.len(), "frame boundary broken");
                    assert!(data.iter().all(|&b| b == 7), "frame content corrupted");
                    got += 1;
                }
                None | Some(Err(_)) => break,
            }
        }
        assert_eq!(got, N, "graceful close lost frames");
    }

    #[test]
    fn inspect_kcp_tx_packet_detects_retransmissions() {
        fn build_pkt(conv: u32, src_sid: u32, sn: u32, payload_len: usize) -> Vec<u8> {
            let mut pkt = vec![0u8; 14 + 24 + payload_len];
            pkt[0..4].copy_from_slice(&conv.to_le_bytes());
            pkt[4..8].copy_from_slice(&src_sid.to_le_bytes());
            pkt[12] = 0b0000_1000; // DATA
            let seg = &mut pkt[14..38];
            seg[0..4].copy_from_slice(&conv.to_le_bytes());
            seg[4] = 81; // IKCP_CMD_PUSH
            seg[12..16].copy_from_slice(&sn.to_le_bytes());
            seg[20..24].copy_from_slice(&(payload_len as u32).to_le_bytes());
            pkt
        }
        let mut tracker = HashMap::new();
        assert_eq!(inspect_kcp_tx_packet(&build_pkt(1, 7, 10, 16), &mut tracker), (1, 0));
        assert_eq!(inspect_kcp_tx_packet(&build_pkt(1, 7, 11, 16), &mut tracker), (1, 0));
        // Retransmit sn=10 and sn=11
        assert_eq!(inspect_kcp_tx_packet(&build_pkt(1, 7, 10, 16), &mut tracker), (1, 1));
        assert_eq!(inspect_kcp_tx_packet(&build_pkt(1, 7, 11, 16), &mut tracker), (1, 1));
        // Next fresh segment sn=12
        assert_eq!(inspect_kcp_tx_packet(&build_pkt(1, 7, 12, 16), &mut tracker), (1, 0));
    }
}
