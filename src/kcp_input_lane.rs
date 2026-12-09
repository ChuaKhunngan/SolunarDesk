pub(crate) use soluna_transport::input_lane::{open, PendingLane};

pub(crate) fn is_input(msg: &base::message_proto::Message) -> bool {
    use base::message_proto::message::Union;
    matches!(
        msg.union.as_ref(),
        Some(Union::KeyEvent(_) | Union::MouseEvent(_) | Union::PointerDeviceEvent(_))
    )
}
