use std::{net::SocketAddr, sync::Arc};

use hbb_common::{
    bytes::BytesMut,
    log,
    tokio::{self, net::UdpSocket, sync::watch},
    ResultType, Stream,
};
pub use solunar_transport::{KcpOptions, KcpProfile};
use solunar_transport::plugin_loader::{PluginKcpSession, PluginRuntime};

/// Sibling lane opener supporting both built-in `solunar-transport` and external
/// Mihomo-style C-ABI v4 `libsolunar_net` plugins.
#[derive(Clone)]
pub(crate) enum KcpSibling {
    Builtin(solunar_transport::KcpSibling),
    Plugin {
        session: Arc<PluginKcpSession>,
        runtime: Arc<PluginRuntime>,
        local_addr: Option<SocketAddr>,
    },
}

impl KcpSibling {
    pub fn set_pacing_enabled(&self, enabled: bool) {
        if let Self::Builtin(inner) = self {
            inner.set_pacing_enabled(enabled);
        }
    }
}

/// Host transport session adapter supporting both built-in `solunar-transport` and
/// full data-plane execution inside an external C-ABI v4 `libsolunar_net` plugin.
pub enum KcpStream {
    Builtin(solunar_transport::KcpStream),
    Plugin {
        session: Arc<PluginKcpSession>,
        runtime: Arc<PluginRuntime>,
        local_addr: Option<SocketAddr>,
        stop_udp: watch::Sender<bool>,
    },
}

impl Drop for KcpStream {
    fn drop(&mut self) {
        if let Self::Plugin { stop_udp, .. } = self {
            let _ = stop_udp.send(true);
        }
    }
}

impl KcpStream {
    fn options() -> KcpOptions {
        let tuning = crate::net_kernel::kcp_tuning(crate::get_kcp_cc_enabled());
        KcpOptions::with_congestion_control(tuning.congestion_control != 0)
    }

    pub fn set_pacing_enabled(&self, enabled: bool) {
        if let Self::Builtin(inner) = self {
            inner.set_pacing_enabled(enabled);
        }
    }

    pub fn peer_silent_for(&self) -> Option<std::time::Duration> {
        match self {
            Self::Builtin(inner) => inner.peer_silent_for(),
            Self::Plugin { session, .. } => {
                session.peer_silent_ms().map(std::time::Duration::from_millis)
            }
        }
    }

    pub(crate) fn sibling(&self) -> KcpSibling {
        match self {
            Self::Builtin(inner) => KcpSibling::Builtin(inner.sibling()),
            Self::Plugin {
                session,
                runtime,
                local_addr,
                ..
            } => KcpSibling::Plugin {
                session: session.clone(),
                runtime: runtime.clone(),
                local_addr: *local_addr,
            },
        }
    }

    async fn establish_via_plugin(
        runtime: Arc<PluginRuntime>,
        udp_socket: Arc<UdpSocket>,
        is_server: bool,
        timeout: std::time::Duration,
        init_packet: Option<BytesMut>,
        options: KcpOptions,
        initial_peer: Option<SocketAddr>,
    ) -> ResultType<(Self, Stream)> {
        solunar_transport::kcp_stream::tune_udp_socket_buffers(&udp_socket);
        let local_addr = udp_socket.local_addr().ok();
        let already_connected = udp_socket.peer_addr().is_ok();
        let peer_addr = udp_socket.peer_addr().ok().or(initial_peer);
        let use_dtls_wan = dtls_carrier::is_wan_peer(peer_addr);
        let active_peer = Arc::new(std::sync::Mutex::new(peer_addr));
        let peer_connected = Arc::new(std::sync::atomic::AtomicBool::new(already_connected));
        let mut carrier_rx = dtls_carrier::DtlsCarrierRx::new();
        let init_unwrapped: Option<Vec<u8>> = init_packet
            .as_deref()
            .and_then(|pkt| carrier_rx.unwrap(pkt).map(|s| s.to_vec()));
        let init_slice = init_unwrapped.as_deref();
        let (session, mut tx_rx) =
            runtime.transport_create_datagram(options.congestion_control, init_slice)?;
        let session = Arc::new(session);
        let (stop_udp, stop_rx_tx) = watch::channel(false);
        let mut stop_rx_rx = stop_rx_tx.clone();
        let mut stop_rx_send = stop_rx_tx;

        // Host UDP TX pump:
        // - Priority-0/1 SLNP `LANE_INPUT` (1) & `LANE_AUDIO` (2) packets are sent with
        //   per-packet WMM `AC_VO` (DSCP EF 0xB8) marking on the exact NAT-punched 5-tuple!
        // - Bulk `LANE_PRIMARY` (0) video packets stay strictly `AC_BE` (`0x00`) and are
        //   drained in batches of up to 32 packets via `sendmsg_x` (macOS) / `sendmmsg` (Linux).
        // - On WAN links, outgoing SLNP datagrams are framed inside standard RFC 6347
        //   DTLS 1.2 records (with <= 625B handshake fragmentation for PQC ClientHello/ServerHello).
        // - While unconnected during WAN handshake, sends via `send_to(active_peer)` so
        //   peer-reflexive multi-egress NAT IP drift can migrate cleanly before pinning.
        let udp_tx = udp_socket.clone();
        let tx_peer = active_peer.clone();
        let tx_connected = peer_connected.clone();
        tokio::spawn(async move {
            let mut carrier_tx = dtls_carrier::DtlsCarrierTx::new(use_dtls_wan);
            let mut batch: Vec<hbb_common::bytes::Bytes> = Vec::with_capacity(36);
            let mut voice_scratch: Vec<hbb_common::bytes::Bytes> = Vec::with_capacity(4);
            let mut first_tx_logged = false;
            let mut tx_err_logged = false;
            loop {
                let first = tokio::select! {
                    biased;
                    _ = stop_rx_send.changed() => break,
                    p = tx_rx.recv() => match p {
                        Some(d) => d,
                        None => break,
                    }
                };
                let is_conn = tx_connected.load(std::sync::atomic::Ordering::Acquire);
                let current_peer = if is_conn {
                    None
                } else {
                    *tx_peer.lock().unwrap()
                };
                batch.clear();
                let is_voice_pkt = |p: &[u8]| -> bool {
                    // Only apply per-packet AC_VO QoS toggling on low-rate LANE_INPUT (1)
                    // mouse/keyboard packets. High-rate LANE_AUDIO (2) stays unpaced in SLNP
                    // without thrashing shared-socket SO_NET_SERVICE_TYPE (which disrupts
                    // macOS Wi-Fi A-MPDU aggregation for bulk video).
                    p.len() >= 24 && &p[0..4] == b"SLNP" && p[6] == 1
                };
                let first_inner_len = first.len();
                let first_is_voice = is_voice_pkt(&first);
                if first_is_voice {
                    voice_scratch.clear();
                    carrier_tx.wrap_into(first, &mut voice_scratch);
                    if !first_tx_logged {
                        first_tx_logged = true;
                        log::info!(
                            "kcp plugin udp_tx first datagram dtls_wan={} inner_len={} wire_pkts={} first_wire_len={} peer={:?}",
                            use_dtls_wan,
                            first_inner_len,
                            voice_scratch.len(),
                            voice_scratch.first().map(|b| b.len()).unwrap_or(0),
                            udp_tx.peer_addr().ok().or(current_peer)
                        );
                    }
                    for pkt in voice_scratch.drain(..) {
                        if is_conn {
                            if solunar_transport::direct_p2p::send_udp_voice(&udp_tx, &pkt).is_err()
                            {
                                if let Err(err) = udp_tx.send(&pkt).await {
                                    if !tx_err_logged {
                                        tx_err_logged = true;
                                        log::warn!("kcp plugin udp_tx voice send failed: {err}");
                                    }
                                }
                            }
                        } else if let Some(target) = current_peer {
                            if let Err(err) = udp_tx.send_to(&pkt, target).await {
                                if !tx_err_logged {
                                    tx_err_logged = true;
                                    log::warn!(
                                        "kcp plugin udp_tx voice send_to({target}) failed: {err}"
                                    );
                                }
                            }
                        }
                    }
                } else {
                    carrier_tx.wrap_into(first, &mut batch);
                    if !first_tx_logged {
                        first_tx_logged = true;
                        log::info!(
                            "kcp plugin udp_tx first datagram dtls_wan={} inner_len={} wire_pkts={} first_wire_len={} peer={:?}",
                            use_dtls_wan,
                            first_inner_len,
                            batch.len(),
                            batch.first().map(|b| b.len()).unwrap_or(0),
                            udp_tx.peer_addr().ok().or(current_peer)
                        );
                    }
                }
                while batch.len() < 32 {
                    match tx_rx.try_recv() {
                        Ok(p) => {
                            if is_voice_pkt(&p) {
                                voice_scratch.clear();
                                carrier_tx.wrap_into(p, &mut voice_scratch);
                                for pkt in voice_scratch.drain(..) {
                                    if is_conn {
                                        if solunar_transport::direct_p2p::send_udp_voice(
                                            &udp_tx, &pkt,
                                        )
                                        .is_err()
                                        {
                                            let _ = udp_tx.send(&pkt).await;
                                        }
                                    } else if let Some(target) = current_peer {
                                        let _ = udp_tx.send_to(&pkt, target).await;
                                    }
                                }
                            } else {
                                carrier_tx.wrap_into(p, &mut batch);
                            }
                        }
                        Err(_) => break,
                    }
                }
                if !batch.is_empty() {
                    if is_conn {
                        let sent = solunar_transport::direct_p2p::send_udp_batch(&udp_tx, &batch);
                        for rem in &batch[sent..] {
                            if let Err(err) = udp_tx.send(rem).await {
                                if !tx_err_logged {
                                    tx_err_logged = true;
                                    log::warn!(
                                        "kcp plugin udp_tx send failed (len={}, peer={:?}): {err}",
                                        rem.len(),
                                        udp_tx.peer_addr().ok()
                                    );
                                }
                                tokio::time::sleep(std::time::Duration::from_millis(5)).await;
                                break;
                            }
                        }
                    } else if let Some(target) = current_peer {
                        for pkt in &batch {
                            if let Err(err) = udp_tx.send_to(pkt, target).await {
                                if !tx_err_logged {
                                    tx_err_logged = true;
                                    log::warn!(
                                        "kcp plugin udp_tx send_to({target}) failed (len={}): {err}",
                                        pkt.len()
                                    );
                                }
                                tokio::time::sleep(std::time::Duration::from_millis(5)).await;
                                break;
                            }
                        }
                    }
                }
            }
        });

        // Host UDP RX pump: unwraps optional RFC 6347 DTLS 1.2 framing (or passes raw
        // SLNP datagrams through unchanged) and feeds into the plugin's C-ABI session.
        // Before handshake completes on an unconnected WAN socket, accepts valid DTLS/SLNP
        // datagrams from peer-reflexive multi-egress NAT addresses and updates `active_peer`.
        let udp_rx = udp_socket.clone();
        let rx_peer = active_peer.clone();
        let rx_connected = peer_connected.clone();
        let session_rx = session.clone();
        tokio::spawn(async move {
            let mut buf = vec![0u8; 2048];
            loop {
                let res = tokio::select! {
                    biased;
                    _ = stop_rx_rx.changed() => break,
                    r = udp_rx.recv_from(&mut buf) => r,
                };
                match res {
                    Ok((n, raw_from)) => {
                        if !rx_connected.load(std::sync::atomic::Ordering::Acquire) {
                            if !dtls_carrier::is_valid_dtls_or_slnp_packet(&buf[..n]) {
                                continue;
                            }
                            if dtls_carrier::is_wan_peer(Some(raw_from)) {
                                let mut guard = rx_peer.lock().unwrap();
                                if *guard != Some(raw_from) {
                                    log::info!(
                                        "kcp plugin: peer-reflexive WAN migration {:?} -> {}",
                                        *guard,
                                        raw_from
                                    );
                                    *guard = Some(raw_from);
                                }
                            }
                        }
                        if let Some(inner) = carrier_rx.unwrap(&buf[..n]) {
                            if session_rx.feed_datagram(inner).is_err() {
                                break;
                            }
                        }
                    }
                    Err(_) => {
                        tokio::time::sleep(std::time::Duration::from_millis(5)).await;
                    }
                }
            }
        });

        // Complete handshake on blocking pool so host async workers stay responsive.
        let rt_hs = runtime.clone();
        let sess_hs = session.clone();
        let timeout_ms = timeout.as_millis().min(u64::MAX as u128) as u64;
        let lane = tokio::task::spawn_blocking(move || {
            rt_hs.session_handshake(&sess_hs, is_server, timeout_ms)
        })
        .await??;

        // Pin socket to the verified handshake peer so data-plane TX switches to
        // zero-overhead `sendmsg_x` / `sendmmsg` batching and `AC_VO` voice marking.
        if !already_connected {
            let final_peer = *active_peer.lock().unwrap();
            if let Some(final_peer) = final_peer {
                match udp_socket.connect(final_peer).await {
                    Ok(()) => {
                        peer_connected.store(true, std::sync::atomic::Ordering::Release);
                    }
                    Err(err) => {
                        log::warn!(
                            "kcp plugin: post-handshake udp connect({final_peer}) failed ({err}); continuing via send_to"
                        );
                    }
                }
            }
        }

        let stream = lane.into_framed_stream(runtime.clone(), local_addr);
        let kinfo = crate::net_kernel::get_net_kernel_info();
        if kinfo.mode == "plugin" {
            log::info!(
                "External net-kernel plugin `{}` v{} data plane active (abi=v{}, is_server={}, dtls_wan={})",
                kinfo.name,
                kinfo.version,
                kinfo.abi_version,
                is_server,
                use_dtls_wan
            );
        } else {
            log::info!(
                "Built-in `{}` v{} data plane active (abi=v{}, is_server={}, dtls_wan={})",
                kinfo.name,
                kinfo.version,
                kinfo.abi_version,
                is_server,
                use_dtls_wan
            );
        }
        Ok((
            Self::Plugin {
                session,
                runtime,
                local_addr,
                stop_udp,
            },
            stream,
        ))
    }

    pub async fn accept(
        udp_socket: Arc<UdpSocket>,
        timeout: std::time::Duration,
        init_packet: Option<BytesMut>,
    ) -> ResultType<(Self, Stream)> {
        Self::accept_with_options(udp_socket, timeout, init_packet, Self::options()).await
    }

    pub async fn accept_with_options(
        udp_socket: Arc<UdpSocket>,
        timeout: std::time::Duration,
        init_packet: Option<BytesMut>,
        opts: KcpOptions,
    ) -> ResultType<(Self, Stream)> {
        if let Some(rt) = crate::net_kernel::active_plugin_runtime() {
            return Self::establish_via_plugin(
                rt,
                udp_socket,
                true,
                timeout,
                init_packet,
                opts,
                None,
            )
            .await;
        }
        let (inner, stream) =
            solunar_transport::KcpStream::accept_with_options(udp_socket, timeout, init_packet, opts)
                .await?;
        Ok((Self::Builtin(inner), stream))
    }

    pub async fn accept_with_options_peer(
        udp_socket: Arc<UdpSocket>,
        peer_addr: SocketAddr,
        timeout: std::time::Duration,
        init_packet: Option<BytesMut>,
        opts: KcpOptions,
    ) -> ResultType<(Self, Stream)> {
        if let Some(rt) = crate::net_kernel::active_plugin_runtime() {
            return Self::establish_via_plugin(
                rt,
                udp_socket,
                true,
                timeout,
                init_packet,
                opts,
                Some(peer_addr),
            )
            .await;
        }
        if udp_socket.peer_addr().is_err() {
            udp_socket.connect(peer_addr).await?;
        }
        let (inner, stream) =
            solunar_transport::KcpStream::accept_with_options(udp_socket, timeout, init_packet, opts)
                .await?;
        Ok((Self::Builtin(inner), stream))
    }

    pub async fn connect(
        udp_socket: Arc<UdpSocket>,
        timeout: std::time::Duration,
    ) -> ResultType<(Self, Stream)> {
        Self::connect_with_options(udp_socket, timeout, Self::options()).await
    }

    pub async fn connect_with_options(
        udp_socket: Arc<UdpSocket>,
        timeout: std::time::Duration,
        opts: KcpOptions,
    ) -> ResultType<(Self, Stream)> {
        if let Some(rt) = crate::net_kernel::active_plugin_runtime() {
            return Self::establish_via_plugin(rt, udp_socket, false, timeout, None, opts, None)
                .await;
        }
        let (inner, stream) =
            solunar_transport::KcpStream::connect_with_options(udp_socket, timeout, opts).await?;
        Ok((Self::Builtin(inner), stream))
    }

    pub async fn connect_with_options_peer(
        udp_socket: Arc<UdpSocket>,
        peer_addr: SocketAddr,
        timeout: std::time::Duration,
        opts: KcpOptions,
    ) -> ResultType<(Self, Stream)> {
        if let Some(rt) = crate::net_kernel::active_plugin_runtime() {
            return Self::establish_via_plugin(
                rt,
                udp_socket,
                false,
                timeout,
                None,
                opts,
                Some(peer_addr),
            )
            .await;
        }
        if udp_socket.peer_addr().is_err() {
            udp_socket.connect(peer_addr).await?;
        }
        let (inner, stream) =
            solunar_transport::KcpStream::connect_with_options(udp_socket, timeout, opts).await?;
        Ok((Self::Builtin(inner), stream))
    }
}

/// Standard RFC 6347 DTLS 1.2 record framing + handshake fragmentation for WAN SLNP datagrams.
///
/// - Preserves inner SLNP encryption (X25519+ML-KEM-768), BBR, FEC, and multi-lane QoS untouched.
/// - Activates only on WAN peers; LAN/loopback stays raw SLNP with zero overhead.
/// - RX auto-detects both raw SLNP and DTLS 1.2 framed records for full backward compatibility.
mod dtls_carrier {
    use std::net::{IpAddr, Ipv4Addr, SocketAddr};

    use hbb_common::bytes::{BufMut, Bytes, BytesMut};

    const DTLS_CONTENT_HANDSHAKE: u8 = 0x16;
    const DTLS_CONTENT_APP_DATA: u8 = 0x17;
    const DTLS_VERSION_1_2: [u8; 2] = [0xfe, 0xfd];
    const DTLS_RECORD_HEADER_LEN: usize = 13;
    const DTLS_HANDSHAKE_HEADER_LEN: usize = 12;
    const DTLS_HANDSHAKE_FRAG_MAX: usize = 600;
    const DTLS_MAX_HANDSHAKE_LEN: usize = 2048;

    const SLNP_MAGIC: [u8; 4] = *b"SLNP";
    const SLNP_HEADER_LEN: usize = 24;
    const SLNP_PKT_HELLO: u8 = 0x01;
    const SLNP_PKT_HELLO_ACK: u8 = 0x02;

    fn is_lan_v4(v4: Ipv4Addr) -> bool {
        v4.is_private()
            || v4.is_loopback()
            || v4.is_link_local()
            || v4.is_unspecified()
            || v4.is_broadcast()
            || v4.is_multicast()
    }

    pub(super) fn is_wan_peer(peer: Option<SocketAddr>) -> bool {
        let Some(addr) = peer else {
            return false;
        };
        match addr.ip() {
            IpAddr::V4(v4) => !is_lan_v4(v4),
            IpAddr::V6(v6) => {
                if let Some(v4) = v6.to_ipv4_mapped() {
                    return !is_lan_v4(v4);
                }
                let segs = v6.segments();
                let is_ula = (segs[0] & 0xfe00) == 0xfc00;
                let is_link_local = (segs[0] & 0xffc0) == 0xfe80;
                !(v6.is_loopback()
                    || v6.is_unspecified()
                    || v6.is_multicast()
                    || is_ula
                    || is_link_local)
            }
        }
    }

    pub(super) fn is_valid_dtls_or_slnp_packet(pkt: &[u8]) -> bool {
        if pkt.len() >= 4 && pkt[0..4] == SLNP_MAGIC {
            return true;
        }
        if pkt.len() < DTLS_RECORD_HEADER_LEN || pkt[1..3] != DTLS_VERSION_1_2 {
            return false;
        }
        if pkt[0] != DTLS_CONTENT_HANDSHAKE && pkt[0] != DTLS_CONTENT_APP_DATA {
            return false;
        }
        let record_len = u16::from_be_bytes([pkt[11], pkt[12]]) as usize;
        record_len == pkt.len() - DTLS_RECORD_HEADER_LEN
    }

    pub(super) struct DtlsCarrierTx {
        enabled: bool,
        hs_record_seq: u64,
        hs_msg_seq: u16,
        app_record_seq: u64,
    }

    impl DtlsCarrierTx {
        pub(super) fn new(enabled: bool) -> Self {
            Self {
                enabled,
                hs_record_seq: 0,
                hs_msg_seq: 0,
                app_record_seq: 0,
            }
        }

        #[inline]
        fn put_record_header(
            buf: &mut BytesMut,
            content_type: u8,
            epoch: u16,
            seq: u64,
            payload_len: u16,
        ) {
            buf.put_u8(content_type);
            buf.put_slice(&DTLS_VERSION_1_2);
            buf.put_u16(epoch);
            let seq_bytes = seq.to_be_bytes();
            buf.put_slice(&seq_bytes[2..8]); // 48-bit sequence number
            buf.put_u16(payload_len);
        }

        #[inline]
        fn put_u24(buf: &mut BytesMut, v: usize) {
            buf.put_u8(((v >> 16) & 0xff) as u8);
            buf.put_u8(((v >> 8) & 0xff) as u8);
            buf.put_u8((v & 0xff) as u8);
        }

        pub(super) fn wrap_into(&mut self, pkt: Bytes, out: &mut Vec<Bytes>) {
            if !self.enabled {
                out.push(pkt);
                return;
            }
            // Fragment large PQC handshake datagrams (PKT_HELLO / PKT_HELLO_ACK) into
            // standard RFC 6347 DTLS 1.2 Handshake records (<= 625 bytes on the wire).
            if pkt.len() >= SLNP_HEADER_LEN
                && pkt[0..4] == SLNP_MAGIC
                && (pkt[5] == SLNP_PKT_HELLO || pkt[5] == SLNP_PKT_HELLO_ACK)
                && pkt.len() <= DTLS_MAX_HANDSHAKE_LEN
            {
                let msg_type = if pkt[5] == SLNP_PKT_HELLO { 0x01 } else { 0x02 };
                let msg_seq = self.hs_msg_seq;
                self.hs_msg_seq = self.hs_msg_seq.wrapping_add(1);
                let total_len = pkt.len();
                let mut offset = 0usize;
                while offset < total_len {
                    let frag_len = (total_len - offset).min(DTLS_HANDSHAKE_FRAG_MAX);
                    let record_payload_len = (DTLS_HANDSHAKE_HEADER_LEN + frag_len) as u16;
                    let mut rec =
                        BytesMut::with_capacity(DTLS_RECORD_HEADER_LEN + record_payload_len as usize);
                    let seq = self.hs_record_seq;
                    self.hs_record_seq = (self.hs_record_seq + 1) & 0x0000_ffff_ffff_ffff;
                    Self::put_record_header(
                        &mut rec,
                        DTLS_CONTENT_HANDSHAKE,
                        0,
                        seq,
                        record_payload_len,
                    );
                    rec.put_u8(msg_type);
                    Self::put_u24(&mut rec, total_len);
                    rec.put_u16(msg_seq);
                    Self::put_u24(&mut rec, offset);
                    Self::put_u24(&mut rec, frag_len);
                    rec.put_slice(&pkt[offset..offset + frag_len]);
                    out.push(rec.freeze());
                    offset += frag_len;
                }
                return;
            }

            // Wrap all other SLNP datagrams in a 13-byte DTLS 1.2 Application Data record.
            if pkt.len() <= u16::MAX as usize {
                let mut rec = BytesMut::with_capacity(DTLS_RECORD_HEADER_LEN + pkt.len());
                let seq = self.app_record_seq;
                self.app_record_seq = (self.app_record_seq + 1) & 0x0000_ffff_ffff_ffff;
                Self::put_record_header(
                    &mut rec,
                    DTLS_CONTENT_APP_DATA,
                    1,
                    seq,
                    pkt.len() as u16,
                );
                rec.put_slice(&pkt);
                out.push(rec.freeze());
            } else {
                out.push(pkt);
            }
        }
    }

    pub(super) struct DtlsCarrierRx {
        hs_active: bool,
        hs_completed: bool,
        hs_msg_seq: u16,
        hs_total_len: usize,
        hs_buf: Vec<u8>,
        hs_mask: [u64; DTLS_MAX_HANDSHAKE_LEN / 64],
        hs_received_bytes: usize,
    }

    impl DtlsCarrierRx {
        pub(super) fn new() -> Self {
            Self {
                hs_active: false,
                hs_completed: false,
                hs_msg_seq: 0,
                hs_total_len: 0,
                hs_buf: Vec::new(),
                hs_mask: [0u64; DTLS_MAX_HANDSHAKE_LEN / 64],
                hs_received_bytes: 0,
            }
        }

        #[inline]
        fn read_u24(b: &[u8]) -> usize {
            ((b[0] as usize) << 16) | ((b[1] as usize) << 8) | (b[2] as usize)
        }

        /// Unwraps a received UDP datagram.
        /// - Raw `SLNP` datagrams pass through with zero copy.
        /// - DTLS 1.2 Application Data (`0x17 0xfe 0xfd`) strips the 13-byte header with zero copy.
        /// - DTLS 1.2 Handshake (`0x16 0xfe 0xfd`) reassembles fragments up to 2048B and returns
        ///   the complete inner `SLNP` datagram once all bytes have arrived.
        pub(super) fn unwrap<'a>(&'a mut self, pkt: &'a [u8]) -> Option<&'a [u8]> {
            if pkt.len() >= 4 && pkt[0..4] == SLNP_MAGIC {
                return Some(pkt);
            }
            if pkt.len() < DTLS_RECORD_HEADER_LEN || pkt[1..3] != DTLS_VERSION_1_2 {
                return Some(pkt);
            }
            let record_len = u16::from_be_bytes([pkt[11], pkt[12]]) as usize;
            if record_len != pkt.len() - DTLS_RECORD_HEADER_LEN {
                return None;
            }
            let payload = &pkt[DTLS_RECORD_HEADER_LEN..];
            match pkt[0] {
                DTLS_CONTENT_APP_DATA => Some(payload),
                DTLS_CONTENT_HANDSHAKE => {
                    if payload.len() < DTLS_HANDSHAKE_HEADER_LEN {
                        return None;
                    }
                    let total_len = Self::read_u24(&payload[1..4]);
                    let msg_seq = u16::from_be_bytes([payload[4], payload[5]]);
                    let frag_offset = Self::read_u24(&payload[6..9]);
                    let frag_len = Self::read_u24(&payload[9..12]);
                    if total_len == 0
                        || total_len > DTLS_MAX_HANDSHAKE_LEN
                        || frag_len != payload.len() - DTLS_HANDSHAKE_HEADER_LEN
                        || frag_offset.saturating_add(frag_len) > total_len
                    {
                        return None;
                    }

                    if !self.hs_active || msg_seq != self.hs_msg_seq {
                        // Ignore stale fragments from an older handshake message sequence.
                        if self.hs_active && msg_seq.wrapping_sub(self.hs_msg_seq) >= 0x8000 {
                            return None;
                        }
                        self.hs_active = true;
                        self.hs_completed = false;
                        self.hs_msg_seq = msg_seq;
                        self.hs_total_len = total_len;
                        self.hs_buf.resize(total_len, 0);
                        self.hs_mask.fill(0);
                        self.hs_received_bytes = 0;
                    } else if self.hs_completed || total_len != self.hs_total_len {
                        return None;
                    }

                    let frag_data = &payload[DTLS_HANDSHAKE_HEADER_LEN..];
                    self.hs_buf[frag_offset..frag_offset + frag_len].copy_from_slice(frag_data);
                    for idx in frag_offset..frag_offset + frag_len {
                        let word = &mut self.hs_mask[idx >> 6];
                        let bit = 1u64 << (idx & 63);
                        if (*word & bit) == 0 {
                            *word |= bit;
                            self.hs_received_bytes += 1;
                        }
                    }

                    if self.hs_received_bytes == self.hs_total_len {
                        self.hs_completed = true;
                        Some(&self.hs_buf[..self.hs_total_len])
                    } else {
                        None
                    }
                }
                _ => Some(pkt),
            }
        }
    }

    #[cfg(test)]
    mod tests {
        use super::*;

        fn make_slnp_pkt(pkt_type: u8, total_len: usize) -> Bytes {
            let mut v = vec![0xABu8; total_len];
            v[0..4].copy_from_slice(&SLNP_MAGIC);
            v[4] = 1;
            v[5] = pkt_type;
            v[6] = 0;
            for (i, b) in v.iter_mut().enumerate().skip(SLNP_HEADER_LEN) {
                *b = ((i * 37 + 13) & 0xff) as u8;
            }
            Bytes::from(v)
        }

        #[test]
        fn wan_detection_classifies_lan_and_public_ips() {
            assert!(!is_wan_peer(None));
            assert!(!is_wan_peer(Some("127.0.0.1:21118".parse().unwrap())));
            assert!(!is_wan_peer(Some("192.168.1.50:55555".parse().unwrap())));
            assert!(!is_wan_peer(Some("172.28.23.193:55555".parse().unwrap())));
            assert!(!is_wan_peer(Some("10.0.0.8:55555".parse().unwrap())));
            assert!(!is_wan_peer(Some("[::1]:55555".parse().unwrap())));
            assert!(!is_wan_peer(Some("[fe80::1]:55555".parse().unwrap())));
            assert!(!is_wan_peer(Some("[fd12:3456::1]:55555".parse().unwrap())));
            assert!(!is_wan_peer(Some(
                "[::ffff:192.168.1.10]:55555".parse().unwrap()
            )));
            assert!(is_wan_peer(Some("202.86.179.122:55555".parse().unwrap())));
            assert!(is_wan_peer(Some("27.42.91.86:55555".parse().unwrap())));
            assert!(is_wan_peer(Some(
                "[::ffff:202.86.179.122]:55555".parse().unwrap()
            )));
            assert!(is_wan_peer(Some(
                "[240e:3b4:1234::1]:55555".parse().unwrap()
            )));
        }

        #[test]
        fn handshake_1241b_fragments_and_reassembles_out_of_order() {
            let mut tx = DtlsCarrierTx::new(true);
            let mut rx = DtlsCarrierRx::new();
            let hello = make_slnp_pkt(SLNP_PKT_HELLO, 1241);
            let mut wire = Vec::new();
            tx.wrap_into(hello.clone(), &mut wire);

            assert_eq!(wire.len(), 3);
            assert_eq!(wire[0].len(), 625);
            assert_eq!(wire[1].len(), 625);
            assert_eq!(wire[2].len(), 66);
            assert_eq!(&wire[0][0..3], &[0x16, 0xfe, 0xfd]);

            // Deliver out of order + duplicate fragment 2.
            assert!(rx.unwrap(&wire[2]).is_none());
            assert!(rx.unwrap(&wire[2]).is_none());
            assert!(rx.unwrap(&wire[0]).is_none());
            let reassembled = rx.unwrap(&wire[1]).expect("should reassemble on 3rd frag");
            assert_eq!(reassembled, &hello[..]);
            // Duplicate after completion should be ignored.
            assert!(rx.unwrap(&wire[1]).is_none());
        }

        #[test]
        fn handshake_1145b_server_hello_and_retransmit_msg_seq() {
            let mut tx = DtlsCarrierTx::new(true);
            let mut rx = DtlsCarrierRx::new();
            let hello_ack = make_slnp_pkt(SLNP_PKT_HELLO_ACK, 1145);

            // First attempt loses fragment 1; second attempt completes cleanly.
            let mut wire1 = Vec::new();
            tx.wrap_into(hello_ack.clone(), &mut wire1);
            assert_eq!(wire1.len(), 2);
            assert_eq!(wire1[0].len(), 625);
            assert_eq!(wire1[1].len(), 570);
            assert!(rx.unwrap(&wire1[0]).is_none());

            let mut wire2 = Vec::new();
            tx.wrap_into(hello_ack.clone(), &mut wire2);
            assert!(rx.unwrap(&wire2[0]).is_none());
            // Stale fragment from msg_seq=0 must not corrupt msg_seq=1.
            assert!(rx.unwrap(&wire1[1]).is_none());
            let done = rx.unwrap(&wire2[1]).expect("msg_seq=1 should complete");
            assert_eq!(done, &hello_ack[..]);
        }

        #[test]
        fn app_data_and_raw_slnp_passthrough() {
            let mut tx = DtlsCarrierTx::new(true);
            let mut rx = DtlsCarrierRx::new();
            let data = make_slnp_pkt(0x03, 1200);
            let mut wire = Vec::new();
            tx.wrap_into(data.clone(), &mut wire);
            assert_eq!(wire.len(), 1);
            assert_eq!(wire[0].len(), 1213);
            assert_eq!(&wire[0][0..3], &[0x17, 0xfe, 0xfd]);
            assert_eq!(rx.unwrap(&wire[0]).unwrap(), &data[..]);

            // Raw SLNP (LAN or older peer) passes through directly.
            assert_eq!(rx.unwrap(&data).unwrap(), &data[..]);
        }
    }
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;

    pub(crate) async fn establish() -> ((KcpStream, Stream), (KcpStream, Stream)) {
        let ((a, sa), (b, sb)) =
            solunar_transport::kcp_stream::test_support::establish_with_options(KcpStream::options())
                .await;
        ((KcpStream::Builtin(a), sa), (KcpStream::Builtin(b), sb))
    }
}
