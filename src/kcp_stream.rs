use std::{net::SocketAddr, sync::Arc};

use hbb_common::{
    bytes::BytesMut,
    log,
    tokio::{self, net::UdpSocket, sync::watch},
    ResultType, Stream,
};
use solunar_transport::{
    plugin_loader::{PluginKcpSession, PluginRuntime},
    KcpOptions,
};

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
        let local_addr = udp_socket.local_addr().ok();
        let init_slice = init_packet.as_deref();
        let (session, mut tx_rx) =
            runtime.transport_create_datagram(options.congestion_control, init_slice)?;
        let session = Arc::new(session);
        let (stop_udp, stop_rx_tx) = watch::channel(false);
        let mut stop_rx_rx = stop_rx_tx.clone();
        let mut stop_rx_send = stop_rx_tx;

        // Host UDP TX pump: forwards plugin-emitted datagrams onto the NAT-punched socket.
        let udp_tx = udp_socket.clone();
        tokio::spawn(async move {
            loop {
                let pkt = tokio::select! {
                    biased;
                    _ = stop_rx_send.changed() => break,
                    p = tx_rx.recv() => match p {
                        Some(d) => d,
                        None => break,
                    }
                };
                if udp_tx.send(&pkt).await.is_err() {
                    tokio::time::sleep(std::time::Duration::from_millis(5)).await;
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
        log::info!(
            "Mihomo C-ABI v4 external plugin data plane active (is_server={})",
            is_server
        );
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
        let opts = Self::options();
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
        let opts = Self::options();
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
