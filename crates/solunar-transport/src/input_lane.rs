// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 SolunarDesk Contributors (ChuaKhunngan/SolunarDesk)

//! Dedicated encrypted KCP sibling lane for low-latency keyboard/mouse input.
//!
//! Both client (`dial = true`) and host (`dial = false`) open this sibling
//! stream over the same punched UDP path and authenticate it with the session
//! secretbox key so input traffic never contends with video frames.

use std::{future::Future, pin::Pin, time::Duration};

use hbb_common::{
    anyhow::Context,
    bail,
    sodiumoxide::crypto::secretbox::Key,
    tcp::KxTranscript,
    tokio::time::timeout,
    ResultType, Stream,
};

use crate::kcp_stream::KcpSibling;

use solunar_protocol::input_lane::{
    HELLO, INITIATOR_PK, MAX_INPUT_RECORD, READY, RESPONDER_PK,
};

const ATTACH_TIMEOUT: Duration = Duration::from_secs(3);

pub type PendingLane = Pin<Box<dyn Future<Output = ResultType<Stream>> + Send>>;

pub fn open(sibling: KcpSibling, key: Key, dial: bool) -> PendingLane {
    Box::pin(async move {
        timeout(ATTACH_TIMEOUT, async move {
            let mut stream = sibling.open(ATTACH_TIMEOUT, dial).await?;
            stream.set_max_packet_length(MAX_INPUT_RECORD);
            stream.set_send_timeout(ATTACH_TIMEOUT.as_millis() as u64);
            stream.set_negotiated_key(
                key,
                dial,
                &KxTranscript {
                    initiator_pk: INITIATOR_PK,
                    responder_pk: RESPONDER_PK,
                    advertised: 1,
                    picked: 1,
                },
            )?;
            // As on the primary connection, the acceptor talks first so a dialer cannot send
            // application data before the remote endpoint has installed the accepted stream.
            if dial {
                verify(&mut stream, READY)
                    .await
                    .context("Input acceptor did not confirm binding")?;
                stream.send_raw(HELLO.to_vec()).await?;
            } else {
                stream.send_raw(READY.to_vec()).await?;
                verify(&mut stream, HELLO)
                    .await
                    .context("Input dialer did not confirm binding")?;
            }
            Ok(stream)
        })
        .await?
    })
}

async fn verify(stream: &mut Stream, expected: &[u8]) -> ResultType<()> {
    if let Some(record) = stream.next().await {
        if record?.as_ref() == expected {
            return Ok(());
        }
    }
    bail!("Input stream attachment did not authenticate")
}

#[cfg(test)]
mod tests {
    use super::*;
    use hbb_common::{sodiumoxide::crypto::secretbox, tokio};

    #[tokio::test]
    async fn sibling_uses_the_same_udp_path_and_requires_the_session_key() -> ResultType<()> {
        let ((dialer, mut primary), (listener, mut peer)) =
            crate::kcp_stream::test_support::establish().await;
        let key = secretbox::gen_key();
        let (input, accepted) = tokio::join!(
            open(dialer.sibling(), key.clone(), true),
            open(listener.sibling(), key, false)
        );
        let mut input = input.context("Dialer's authenticated input stream")?;
        let mut accepted = accepted.context("Listener's authenticated input stream")?;
        input
            .send_raw(b"input test".to_vec())
            .await
            .context("Write to sibling")?;
        verify(&mut accepted, b"input test")
            .await
            .context("Read from sibling")?;
        primary
            .send_raw(b"video test".to_vec())
            .await
            .context("Write to the original stream")?;
        verify(&mut peer, b"video test")
            .await
            .context("Read from the original stream")?;

        let (_, rejected) = tokio::join!(
            open(dialer.sibling(), secretbox::gen_key(), true),
            open(listener.sibling(), secretbox::gen_key(), false)
        );
        assert!(rejected.is_err());
        Ok(())
    }
}
