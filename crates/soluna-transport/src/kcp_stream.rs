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
    endpoint::{ConnId, KcpEndpoint},
    packet_def::{KcpPacket, KcpPacketHeader},
    stream,
};
use std::{
    net::SocketAddr,
    sync::{Arc, RwLock},
};

use crate::congestion::TokenBucketPacer;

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

/// Runtime tuning options for a KCP endpoint.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct KcpOptions {
    /// Opt in to KCP's built-in congestion window (`nc=0`) instead of the
    /// pure turbo profile (`nc=1`). Sender-side only; no wire negotiation needed.
    pub congestion_control: bool,
}

impl KcpOptions {
    pub fn with_congestion_control(congestion_control: bool) -> Self {
        Self { congestion_control }
    }
}

pub struct KcpStream {
    endpoint: Arc<KcpEndpoint>,
    conn_id: ConnId,
    stop_sender: Option<oneshot::Sender<()>>,
    local_addr: Option<SocketAddr>,
}

#[derive(Clone)]
pub struct KcpSibling {
    endpoint: Arc<KcpEndpoint>,
    local_addr: Option<SocketAddr>,
}

impl KcpSibling {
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

const KCP_IO_ERR_LOG_INTERVAL: std::time::Duration = std::time::Duration::from_secs(5);
static KCP_SEND_ERR_LOG: hbb_common::log_throttle::LogThrottle =
    hbb_common::log_throttle::LogThrottle::new(KCP_IO_ERR_LOG_INTERVAL);
static KCP_RECV_ERR_LOG: hbb_common::log_throttle::LogThrottle =
    hbb_common::log_throttle::LogThrottle::new(KCP_IO_ERR_LOG_INTERVAL);

impl KcpStream {
    fn apply_kcp_config(endpoint: &mut KcpEndpoint, options: KcpOptions) {
        if options.congestion_control {
            endpoint.set_kcp_config_factory(Box::new(|conv| {
                let mut config = kcp_sys::ffi_safe::KcpConfig::new_turbo(conv);
                config.nc = Some(0);
                config
            }));
        }
    }

    /// How long since a valid packet was last received from the peer, or `None` once the
    /// connection is gone. Answered by the KCP endpoint's own tasks, not by the session's read
    /// loop, so it stays meaningful while that loop is busy sending a large message; and the
    /// endpoint pings an idle peer often enough that silence here means the peer, not quiet.
    pub fn peer_silent_for(&self) -> Option<std::time::Duration> {
        self.endpoint.peer_silent_for(&self.conn_id)
    }

    pub fn sibling(&self) -> KcpSibling {
        KcpSibling {
            endpoint: self.endpoint.clone(),
            local_addr: self.local_addr,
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
        if let Some(packet) = init_packet {
            if packet.len() >= std::mem::size_of::<KcpPacketHeader>() {
                input.send(packet.into()).await?;
            }
        }
        Self::kcp_io(udp_socket.clone(), input, output, stop_receiver).await;

        let conn_id = tokio::time::timeout(timeout, endpoint.accept()).await??;
        if let Some(stream) = stream::KcpStream::new(&endpoint, conn_id) {
            Ok((
                Self {
                    endpoint: Arc::new(endpoint),
                    conn_id,
                    stop_sender: Some(stop_sender),
                    local_addr: udp_socket.local_addr().ok(),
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
        Self::kcp_io(udp_socket.clone(), input, output, stop_receiver).await;

        let conn_id = endpoint.connect(timeout, 0, 0, Bytes::new()).await?;
        if let Some(stream) = stream::KcpStream::new(&endpoint, conn_id) {
            Ok((
                Self {
                    endpoint: Arc::new(endpoint),
                    conn_id,
                    stop_sender: Some(stop_sender),
                    local_addr: udp_socket.local_addr().ok(),
                },
                Self::create_framed(stream, udp_socket.local_addr().ok()),
            ))
        } else {
            Err(anyhow::anyhow!("Failed to create KcpStream"))
        }
    }

    async fn kcp_io(
        udp_socket: Arc<UdpSocket>,
        input: mpsc::Sender<KcpPacket>,
        mut output: mpsc::Receiver<KcpPacket>,
        stop_receiver: oneshot::Receiver<()>,
    ) {
        // Fan out the single stop signal to independent TX (paced) and RX tasks
        // so TokenBucketPacer sleeps NEVER stall incoming ACK/data reception.
        let (stop_tx, stop_rx_tx) = tokio::sync::watch::channel(false);
        let mut stop_rx_rx = stop_rx_tx.clone();
        let mut stop_rx_send = stop_rx_tx;

        tokio::spawn(async move {
            let _ = stop_receiver.await;
            let _ = stop_tx.send(true);
        });

        // Dedicated TX task (with TokenBucketPacer)
        let udp_tx = udp_socket.clone();
        tokio::spawn(async move {
            let mut pacer = TokenBucketPacer::new();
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
                let pkt = data.inner();
                let (pacing_kbps, max_burst) = current_pacing_params();
                let wait = pacer.delay_for(pkt.len(), pacing_kbps, max_burst);
                if !wait.is_zero() {
                    tokio::select! {
                        biased;
                        _ = stop_rx_send.changed() => break,
                        _ = tokio::time::sleep(wait) => {}
                    }
                }
                if let Err(e) = udp_tx.send(&pkt).await {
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
            let mut buf = vec![0; 1500];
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
}
