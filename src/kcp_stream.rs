use std::sync::Arc;

use hbb_common::{bytes::BytesMut, tokio::net::UdpSocket, ResultType, Stream};
use soluna_transport::KcpOptions;

pub(crate) use soluna_transport::KcpSibling;

/// Thin adapter over [`soluna_transport::KcpStream`] that injects the desktop
/// app's runtime KCP congestion-control preference.
pub struct KcpStream(soluna_transport::KcpStream);

impl KcpStream {
    fn options() -> KcpOptions {
        let tuning = crate::net_kernel::kcp_tuning(crate::get_kcp_cc_enabled());
        KcpOptions::with_congestion_control(tuning.congestion_control != 0)
    }

    pub fn peer_silent_for(&self) -> Option<std::time::Duration> {
        self.0.peer_silent_for()
    }

    pub(crate) fn sibling(&self) -> KcpSibling {
        self.0.sibling()
    }

    pub async fn accept(
        udp_socket: Arc<UdpSocket>,
        timeout: std::time::Duration,
        init_packet: Option<BytesMut>,
    ) -> ResultType<(Self, Stream)> {
        let (inner, stream) = soluna_transport::KcpStream::accept_with_options(
            udp_socket,
            timeout,
            init_packet,
            Self::options(),
        )
        .await?;
        Ok((Self(inner), stream))
    }

    pub async fn connect(
        udp_socket: Arc<UdpSocket>,
        timeout: std::time::Duration,
    ) -> ResultType<(Self, Stream)> {
        let (inner, stream) = soluna_transport::KcpStream::connect_with_options(
            udp_socket,
            timeout,
            Self::options(),
        )
        .await?;
        Ok((Self(inner), stream))
    }
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;

    pub(crate) async fn establish() -> ((KcpStream, Stream), (KcpStream, Stream)) {
        let ((a, sa), (b, sb)) =
            soluna_transport::kcp_stream::test_support::establish_with_options(KcpStream::options())
                .await;
        ((KcpStream(a), sa), (KcpStream(b), sb))
    }
}
