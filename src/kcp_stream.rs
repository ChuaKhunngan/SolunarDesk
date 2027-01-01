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
    ) -> ResultType<(Self, Stream)> {
        solunar_transport::kcp_stream::tune_udp_socket_buffers(&udp_socket);
        let local_addr = udp_socket.local_addr().ok();
        let init_slice = init_packet.as_deref();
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
        let udp_tx = udp_socket.clone();
        tokio::spawn(async move {
            let mut batch: Vec<hbb_common::bytes::Bytes> = Vec::with_capacity(32);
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
                if !first_tx_logged {
                    first_tx_logged = true;
                    log::debug!(
                        "kcp plugin udp_tx first datagram len={} peer={:?}",
                        first.len(),
                        udp_tx.peer_addr().ok()
                    );
                }
                batch.clear();
                let is_voice_pkt = |p: &[u8]| -> bool {
                    // Only apply per-packet AC_VO QoS toggling on low-rate LANE_INPUT (1)
                    // mouse/keyboard packets. High-rate LANE_AUDIO (2) stays unpaced in SLNP
                    // without thrashing shared-socket SO_NET_SERVICE_TYPE (which disrupts
                    // macOS Wi-Fi A-MPDU aggregation for bulk video).
                    p.len() >= 24 && &p[0..4] == b"SLNP" && p[6] == 1
                };
                if is_voice_pkt(&first) {
                    if solunar_transport::direct_p2p::send_udp_voice(&udp_tx, &first).is_err() {
                        if let Err(err) = udp_tx.send(&first).await {
                            if !tx_err_logged {
                                tx_err_logged = true;
                                log::warn!("kcp plugin udp_tx voice send failed: {err}");
                            }
                        }
                    }
                } else {
                    batch.push(first);
                }
                while batch.len() < 32 {
                    match tx_rx.try_recv() {
                        Ok(p) => {
                            if is_voice_pkt(&p) {
                                if solunar_transport::direct_p2p::send_udp_voice(&udp_tx, &p)
                                    .is_err()
                                {
                                    let _ = udp_tx.send(&p).await;
                                }
                            } else {
                                batch.push(p);
                            }
                        }
                        Err(_) => break,
                    }
                }
                if !batch.is_empty() {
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
                }
            }
        });

        // Host UDP RX pump: feeds inbound datagrams into the plugin's C-ABI session.
        let udp_rx = udp_socket;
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
                    Ok((n, _)) => {
                        if session_rx.feed_datagram(&buf[..n]).is_err() {
                            break;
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

        let stream = lane.into_framed_stream(runtime.clone(), local_addr);
        let kinfo = crate::net_kernel::get_net_kernel_info();
        if kinfo.mode == "plugin" {
            log::info!(
                "External net-kernel plugin `{}` v{} data plane active (abi=v{}, is_server={})",
                kinfo.name,
                kinfo.version,
                kinfo.abi_version,
                is_server
            );
        } else {
            log::info!(
                "Built-in `{}` v{} data plane active (abi=v{}, is_server={})",
                kinfo.name,
                kinfo.version,
                kinfo.abi_version,
                is_server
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
            return Self::establish_via_plugin(rt, udp_socket, true, timeout, init_packet, opts)
                .await;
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
            return Self::establish_via_plugin(rt, udp_socket, false, timeout, None, opts).await;
        }
        let (inner, stream) =
            solunar_transport::KcpStream::connect_with_options(udp_socket, timeout, opts).await?;
        Ok((Self::Builtin(inner), stream))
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
