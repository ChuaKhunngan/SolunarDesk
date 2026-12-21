use hbb_common::{sodiumoxide::crypto::secretbox::Key, tokio, ResultType, Stream};
pub(crate) use solunar_transport::input_lane::PendingLane;

use crate::kcp_stream::KcpSibling;

pub(crate) async fn open(sibling: KcpSibling, key: Key, dial: bool) -> ResultType<Stream> {
    match sibling {
        KcpSibling::Builtin(inner) => solunar_transport::input_lane::open(inner, key, dial).await,
        KcpSibling::Plugin {
            session,
            runtime,
            local_addr,
        } => {
            let rt_c = runtime.clone();
            let key_bytes = key.0;
            let lane = tokio::task::spawn_blocking(move || {
                rt_c.open_input_lane(&session, &key_bytes, dial)
            })
            .await??;
            Ok(lane.into_framed_stream(runtime, local_addr))
        }
    }
}

pub(crate) async fn open_audio(sibling: KcpSibling, key: Key, dial: bool) -> ResultType<Stream> {
    match sibling {
        KcpSibling::Builtin(_) => {
            hbb_common::bail!("built-in legacy KCP does not expose independent audio lane")
        }
        KcpSibling::Plugin {
            session,
            runtime,
            local_addr,
        } => {
            let rt_c = runtime.clone();
            let key_bytes = key.0;
            let lane = tokio::task::spawn_blocking(move || {
                rt_c.open_audio_lane(&session, &key_bytes, dial)
            })
            .await??;
            Ok(lane.into_framed_stream(runtime, local_addr))
        }
    }
}

pub(crate) fn is_input(msg: &base::message_proto::Message) -> bool {
    use base::message_proto::message::Union;
    matches!(
        msg.union.as_ref(),
        Some(Union::KeyEvent(_) | Union::MouseEvent(_) | Union::PointerDeviceEvent(_))
    ) || msg
        .special_fields
        .unknown_fields()
        .iter()
        .any(|(field_num, _)| {
            matches!(
                field_num,
                solunar_transport::GAMEPAD_STATE_FIELD
                    | solunar_transport::GAMEPAD_RUMBLE_FIELD
                    | solunar_transport::GAMEPAD_GYRO_FIELD
            )
        })
}

pub(crate) fn is_audio(msg: &base::message_proto::Message) -> bool {
    use base::message_proto::message::Union;
    matches!(msg.union.as_ref(), Some(Union::AudioFrame(_)))
}
