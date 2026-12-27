use base::message_proto::{Message, VoiceCallRequest, VoiceCallResponse};
use hbb_common::get_time;
use scrap::CodecFormat;
use std::collections::HashMap;

#[derive(Debug, Default)]
pub struct QualityStatus {
    pub speed: Option<String>,
    pub fps: HashMap<usize, i32>,
    pub delay: Option<i32>,
    pub target_bitrate: Option<i32>,
    pub codec_format: Option<CodecFormat>,
    pub chroma: Option<String>,
    /// Host screen capture + color prep EMA latency in microseconds.
    pub capture_us: Option<u32>,
    /// Host video encode + packetize EMA latency in microseconds.
    pub encode_us: Option<u32>,
    /// Client video decode EMA latency in microseconds.
    pub decode_us: Option<u32>,
    /// Client texture upload / render submit EMA latency in microseconds.
    pub render_us: Option<u32>,
    /// Actual host 10-bit PQ HDR10 active state (`Some(true)` = HDR10, `Some(false)` = SDR).
    pub hdr10: Option<bool>,
    /// Host HDR10 static metadata MaxCLL in nits (when HDR10 is active).
    pub hdr_max_cll: Option<u32>,
    /// Host HDR10 static metadata MaxFALL in nits (when HDR10 is active).
    pub hdr_max_fall: Option<u32>,
    /// Host net-kernel congestion level (`0` = normal, `1` = elevated, `2` = congested).
    pub congestion_level: Option<u8>,
    /// Host net-kernel congestion target bitrate in kbps.
    pub congestion_target_kbps: Option<u32>,
    /// Host link loss permille (10 = 1.0%).
    pub loss_permille: Option<u32>,
    /// Host session congestion video drop count.
    pub video_drop_count: Option<u32>,
    /// Actual host OS speaker mute state (`Some(true)` = muted, `Some(false)` = unmuted).
    pub host_speakers_muted: Option<bool>,
}

#[inline]
pub fn new_voice_call_request(is_connect: bool) -> Message {
    let mut req = VoiceCallRequest::new();
    req.is_connect = is_connect;
    req.req_timestamp = get_time();
    let mut msg = Message::new();
    msg.set_voice_call_request(req);
    msg
}

#[inline]
pub fn new_voice_call_response(request_timestamp: i64, accepted: bool) -> Message {
    let mut resp = VoiceCallResponse::new();
    resp.accepted = accepted;
    resp.req_timestamp = request_timestamp;
    resp.ack_timestamp = get_time();
    let mut msg = Message::new();
    msg.set_voice_call_response(resp);
    msg
}
