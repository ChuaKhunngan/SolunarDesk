// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 SolunarDesk Contributors (ChuaKhunngan/SolunarDesk)

//! Zero-dependency paired wire protocol shared by:
//! - `solunar-transport` (client & host transport core)
//! - `solunar-net-plugin` (hot-swappable `cdylib` transport plugin)
//! - `server/rustdesk-server` (`hbbs` rendezvous signaling server)

/// Compile-time module version embedded inside `solunar-protocol`.
pub const MODULE_VERSION: &str = env!("CARGO_PKG_VERSION");

/// Paired transport wire protocol version shared by client, host, and server.
pub const TRANSPORT_PROTOCOL_VERSION: u32 = 1;

/// C-ABI version for `libsolunar_net` dynamic plugin loading.
/// v4 adds Mihomo-style host-datagram transport attachment (`transport_attach` /
/// `session_feed_datagram`) so external plugins own the full transport data plane.
pub const NET_PLUGIN_ABI_VERSION: u32 = 4;

pub mod plugin_abi;
pub mod signal_v2;

/// Protobuf unknown field numbers carried inside rendezvous/punch messages.
/// Client, host, and `hbbs` must agree on these exact field numbers.
pub mod fields {
    /// Direct LAN / gateway endpoint list carried in punch messages.
    pub const DIRECT_FIELD: u32 = 20;
    /// Observed egress IP returned by `hbbs` in NAT test responses.
    pub const EGRESS_FIELD: u32 = 21;
    /// Comma-separated public IPs `hbbs` has observed for the other peer.
    pub const IPS_FIELD: u32 = 22;
    /// Comma-separated relay ports this client can reach.
    pub const REACH_FIELD: u32 = 23;
    /// Peer id on a NAT test / punch request so `hbbs` files the source address under that id.
    pub const SENDER_FIELD: u32 = 24;
    /// Comma-separated Signal ports advertised by `solunar-signal` (dynamic port negotiation).
    pub const ADVERTISED_PORTS_FIELD: u32 = 25;
    /// Comma-separated Relay ports advertised by `solunar-signal` (dynamic port negotiation).
    pub const ADVERTISED_RELAY_PORTS_FIELD: u32 = 26;
    /// Viewer-requested frame pacing mode on `OptionMessage` (varint: 1 = VFR, 2 = CFR).
    pub const OPTION_FPS_MODE_FIELD: u32 = 40;
    /// Viewer-requested explicit bitrate ceiling on `OptionMessage` in kbps (varint, 0 = auto).
    pub const OPTION_MAX_BITRATE_KBPS_FIELD: u32 = 41;
    /// Custom varint unknown field on `OptionMessage`: `2` = mute host physical speakers, `1` = unmute.
    pub const OPTION_MUTE_REMOTE_SPEAKERS_FIELD: u32 = 42;
    /// Custom varint unknown field on `OptionMessage`: `2` = enable HDR10 / Filmic highlight roll-off, `1` = standard SDR clip.
    pub const OPTION_HDR10_FIELD: u32 = 43;
    /// Custom varint unknown field on `OptionMessage`: scene policy (`1` = Office, `2` = Balanced, `3` = Editing, `4` = Gaming).
    pub const OPTION_SCENE_POLICY_FIELD: u32 = 44;
    /// Length-delimited 16-byte XInput/DualSense gamepad state payload on `Message` (routed on Priority-0 `LANE_INPUT`).
    pub const GAMEPAD_STATE_FIELD: u32 = 45;
    /// Custom varint unknown field on `OptionMessage`: `2` = client natively supports Display P3 wide-gamut rendering, `1` = sRGB only.
    pub const OPTION_WIDE_GAMUT_P3_FIELD: u32 = 46;
    /// Custom varint unknown field on `OptionMessage`: file transfer speed mode (`1` = Eco/Relay ~4 MB/s, `2` = Smooth/WAN ~10 MB/s, `3` = Full/LAN Unlimited).
    pub const OPTION_FILE_TRANSFER_SPEED_MODE_FIELD: u32 = 47;
    /// Custom varint unknown field on `OptionMessage`: viewer display HDR/EDR capability (`1` = SDR-only, `2` = HDR10/EDR-capable).
    pub const OPTION_VIEWER_HDR_CAP_FIELD: u32 = 48;
    /// Custom varint unknown field on `OptionMessage`: viewer display peak luminance in nits (e.g. `1000`, `1600`; `0` = unknown).
    pub const OPTION_VIEWER_HDR_MAX_NITS_FIELD: u32 = 49;
    /// Custom varint unknown field on `TestDelay`: host screen capture + prep EMA latency in microseconds.
    pub const TEST_DELAY_CAPTURE_US_FIELD: u32 = 50;
    /// Custom varint unknown field on `TestDelay`: host video encode + packetize EMA latency in microseconds.
    pub const TEST_DELAY_ENCODE_US_FIELD: u32 = 51;
    /// Custom varint unknown field on `TestDelay`: actual host HDR10 passthrough state (`1` = SDR, `2` = HDR10 active).
    pub const TEST_DELAY_HDR10_ACTIVE_FIELD: u32 = 52;
    /// Custom varint unknown field on `TestDelay`: host net-kernel congestion level + 1 (`1` = normal, `2` = elevated, `3` = congested).
    pub const TEST_DELAY_CONGESTION_LEVEL_FIELD: u32 = 53;
    /// Custom varint unknown field on `TestDelay`: host net-kernel congestion target bitrate in kbps.
    pub const TEST_DELAY_CONGESTION_TARGET_KBPS_FIELD: u32 = 54;
    /// Custom varint unknown field on `TestDelay`: host link loss permille + 1 (`1` = 0.0%, `11` = 1.0%).
    pub const TEST_DELAY_LOSS_PERMILLE_FIELD: u32 = 55;
    /// Custom varint unknown field on `TestDelay`: host session congestion video drop count + 1 (`1` = 0 drops).
    pub const TEST_DELAY_VIDEO_DROP_COUNT_FIELD: u32 = 56;
    /// Custom varint unknown field on `TestDelay`: host HDR10 static metadata MaxCLL in nits (`0` = unknown).
    pub const TEST_DELAY_HDR_MAX_CLL_FIELD: u32 = 57;
    /// Custom varint unknown field on `TestDelay`: host HDR10 static metadata MaxFALL in nits (`0` = unknown).
    pub const TEST_DELAY_HDR_MAX_FALL_FIELD: u32 = 58;
    /// Custom varint unknown field on `OptionMessage`: viewer Adaptive Frame Pacing (`2` = ON / smooth cadence, `1` = OFF / lowest latency).
    pub const OPTION_FRAME_PACING_FIELD: u32 = 59;
    /// Custom varint unknown field on `OptionMessage`: audio quality / channel mode (`1` = Stereo Standard 96kbps, `2` = Stereo HD 192kbps, `3` = 5.1 Surround 384kbps, `4` = 7.1 Surround 512kbps).
    pub const OPTION_AUDIO_CHANNEL_MODE_FIELD: u32 = 60;
    /// Length-delimited 8-byte gamepad haptic rumble feedback payload sent Host -> Viewer over `LANE_INPUT`.
    pub const GAMEPAD_RUMBLE_FIELD: u32 = 62;
    /// Length-delimited 28-byte gamepad 6-axis gyro/accelerometer telemetry sent Viewer -> Host over `LANE_INPUT`.
    pub const GAMEPAD_GYRO_FIELD: u32 = 63;
    /// Custom varint unknown field on `OptionMessage`: `2` = allow automatic 10-bit SDR -> 8-bit NV12 downgrade under multi-display encoder pressure, `1` = preserve 10-bit SDR negotiation (default).
    pub const OPTION_ALLOW_8BIT_FALLBACK_FIELD: u32 = 64;
    /// Custom varint unknown field on `TestDelay`: actual host OS speaker mute state (`1` = unmuted, `2` = muted).
    pub const TEST_DELAY_HOST_SPEAKERS_MUTED_FIELD: u32 = 65;
}

/// Default rendezvous and relay port groups probed when no explicit port is configured.
/// Ordered 443-first for strict corporate/ISP firewalls, followed by STUN/HTTPS/dedicated ports.
pub mod ports {
    pub const RENDEZVOUS_CANDIDATES: &[u16] = &[443, 8443, 3478, 5349, 21116, 31116, 41116, 8080];
    pub const RELAY_CANDIDATES: &[u16] = &[443, 8443, 3479, 5350, 21117, 31117, 41117, 8081];
}

/// Paired UDP hole-punching probe/ack wire format.
pub mod punch {
    pub const PUNCH_PROBE: [u8; 4] = *b"RDP?";
    pub const PUNCH_ACK: [u8; 4] = *b"RDP!";
    pub const PUNCH_PACKET_LEN: usize = 12;

    pub fn punch_packet(tag: &[u8; 4], tid: u64) -> [u8; PUNCH_PACKET_LEN] {
        let mut packet = [0u8; PUNCH_PACKET_LEN];
        packet[..4].copy_from_slice(tag);
        packet[4..].copy_from_slice(&tid.to_le_bytes());
        packet
    }

    pub fn punch_tid(packet: &[u8], tag: &[u8; 4]) -> Option<u64> {
        if packet.len() != PUNCH_PACKET_LEN || packet[..4] != tag[..] {
            return None;
        }
        packet[4..].try_into().ok().map(u64::from_le_bytes)
    }
}

/// Paired NAT port-mapping classification and compact 32-bit `upnp_port` hint encoding.
pub mod port_hint {
    #[repr(u8)]
    #[derive(Clone, Copy, Debug, PartialEq, Eq)]
    pub enum MappingClass {
        /// One sample, or deltas that are not a single step. Spray a short window.
        Unknown = 0,
        /// Every sample mapped to the same port.
        Cone = 1,
        /// Each new destination (or socket) took the same positive step.
        Sequential = 2,
    }

    #[repr(C)]
    #[derive(Clone, Copy, Debug, PartialEq, Eq)]
    pub struct PortHint {
        pub port: u16,
        pub stride: u16,
        pub allocated_after: u16,
        pub class: MappingClass,
    }

    impl PortHint {
        pub const fn plain(port: u16) -> Self {
            Self {
                port,
                stride: 0,
                allocated_after: 0,
                class: MappingClass::Unknown,
            }
        }
    }

    impl Default for PortHint {
        fn default() -> Self {
            Self::plain(0)
        }
    }

    /// Low 16 bits are the port, so an older peer that truncates with `as u16` still
    /// aims at the right port and simply does not spray.
    ///
    /// ```text
    /// 15                         0  port
    /// 23                       16  stride (0–255)
    /// 28                     24  allocations after `port` (0–31)
    /// 30                     29  class (0 unknown, 1 cone, 2 sequential)
    /// ```
    pub fn pack_port_hint(hint: PortHint) -> i32 {
        let stride = (hint.stride as u32) & 0xff;
        let after = (hint.allocated_after as u32) & 0x1f;
        let class = (hint.class as u32) & 0x3;
        (hint.port as u32 | (stride << 16) | (after << 24) | (class << 29)) as i32
    }

    pub fn unpack_port_hint(raw: i32) -> PortHint {
        let u = raw as u32;
        let class = match (u >> 29) & 0x3 {
            1 => MappingClass::Cone,
            2 => MappingClass::Sequential,
            _ => MappingClass::Unknown,
        };
        PortHint {
            port: (u & 0xffff) as u16,
            stride: ((u >> 16) & 0xff) as u16,
            allocated_after: ((u >> 24) & 0x1f) as u16,
            class,
        }
    }

    /// `ports` is in allocation order. Two or more equal ports are cone. A single
    /// repeated positive step (1–32) is sequential. Anything else, including a
    /// single sample, is unknown.
    pub fn classify_mappings(ports: &[u16]) -> (MappingClass, u16) {
        let ports: Vec<u16> = ports.iter().copied().filter(|p| *p > 0).collect();
        if ports.len() < 2 {
            return (MappingClass::Unknown, 0);
        }
        if ports.windows(2).all(|w| w[0] == w[1]) {
            return (MappingClass::Cone, 0);
        }
        let mut stride = 0u16;
        for pair in ports.windows(2) {
            if pair[1] <= pair[0] {
                return (MappingClass::Unknown, 0);
            }
            let step = pair[1] - pair[0];
            if step == 0 || step > 32 {
                return (MappingClass::Unknown, 0);
            }
            if stride == 0 {
                stride = step;
            } else if step != stride {
                return (MappingClass::Unknown, 0);
            }
        }
        (MappingClass::Sequential, stride)
    }
}

/// Dedicated encrypted keyboard/mouse sibling lane handshake constants.
pub mod input_lane {
    pub const MAX_INPUT_RECORD: usize = 64 * 1024;
    pub const HELLO: &[u8] = b"rd-input-lane-v1";
    pub const READY: &[u8] = b"rd-input-ready-v1";
    pub const INITIATOR_PK: &[u8; 32] = b"rustdesk direct input client v1!";
    pub const RESPONDER_PK: &[u8; 32] = b"rustdesk direct input server v1!";
}

/// Compact 16-byte little-endian wire format for XInput / DualSense gamepad passthrough
/// carried over Priority-0 `LANE_INPUT`.
pub mod gamepad {
    pub const GAMEPAD_PACKET_LEN: usize = 16;
    pub const FLAG_CONNECTED: u8 = 0x01;
    pub const FLAG_DUALSENSE: u8 = 0x02;

    #[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
    pub struct GamepadState {
        pub index: u8,
        pub flags: u8,
        pub buttons: u16,
        pub left_trigger: u8,
        pub right_trigger: u8,
        pub thumb_lx: i16,
        pub thumb_ly: i16,
        pub thumb_rx: i16,
        pub thumb_ry: i16,
        pub reserved: u16,
    }

    impl GamepadState {
        pub fn encode(&self) -> [u8; GAMEPAD_PACKET_LEN] {
            let mut buf = [0u8; GAMEPAD_PACKET_LEN];
            buf[0] = self.index & 0x03;
            buf[1] = self.flags;
            buf[2..4].copy_from_slice(&self.buttons.to_le_bytes());
            buf[4] = self.left_trigger;
            buf[5] = self.right_trigger;
            buf[6..8].copy_from_slice(&self.thumb_lx.to_le_bytes());
            buf[8..10].copy_from_slice(&self.thumb_ly.to_le_bytes());
            buf[10..12].copy_from_slice(&self.thumb_rx.to_le_bytes());
            buf[12..14].copy_from_slice(&self.thumb_ry.to_le_bytes());
            buf[14..16].copy_from_slice(&self.reserved.to_le_bytes());
            buf
        }

        pub fn decode(bytes: &[u8]) -> Option<Self> {
            if bytes.len() != GAMEPAD_PACKET_LEN {
                return None;
            }
            Some(Self {
                index: bytes[0] & 0x03,
                flags: bytes[1],
                buttons: u16::from_le_bytes([bytes[2], bytes[3]]),
                left_trigger: bytes[4],
                right_trigger: bytes[5],
                thumb_lx: i16::from_le_bytes([bytes[6], bytes[7]]),
                thumb_ly: i16::from_le_bytes([bytes[8], bytes[9]]),
                thumb_rx: i16::from_le_bytes([bytes[10], bytes[11]]),
                thumb_ry: i16::from_le_bytes([bytes[12], bytes[13]]),
                reserved: u16::from_le_bytes([bytes[14], bytes[15]]),
            })
        }
    }

    pub const GAMEPAD_RUMBLE_LEN: usize = 8;

    /// Compact 8-byte Host -> Viewer haptic rumble payload.
    #[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
    pub struct GamepadRumble {
        pub index: u8,
        pub flags: u8,
        pub large_motor: u8,
        pub small_motor: u8,
        pub duration_ms: u16,
        pub reserved: u16,
    }

    impl GamepadRumble {
        pub fn encode(&self) -> [u8; GAMEPAD_RUMBLE_LEN] {
            let mut buf = [0u8; GAMEPAD_RUMBLE_LEN];
            buf[0] = self.index & 0x03;
            buf[1] = self.flags;
            buf[2] = self.large_motor;
            buf[3] = self.small_motor;
            buf[4..6].copy_from_slice(&self.duration_ms.to_le_bytes());
            buf[6..8].copy_from_slice(&self.reserved.to_le_bytes());
            buf
        }

        pub fn decode(bytes: &[u8]) -> Option<Self> {
            if bytes.len() != GAMEPAD_RUMBLE_LEN {
                return None;
            }
            Some(Self {
                index: bytes[0] & 0x03,
                flags: bytes[1],
                large_motor: bytes[2],
                small_motor: bytes[3],
                duration_ms: u16::from_le_bytes([bytes[4], bytes[5]]),
                reserved: u16::from_le_bytes([bytes[6], bytes[7]]),
            })
        }
    }

    pub const GAMEPAD_GYRO_LEN: usize = 28;

    /// Compact 28-byte Viewer -> Host 6-axis gyro (rad/s) & accelerometer (G) packet.
    #[derive(Clone, Copy, Debug, Default, PartialEq)]
    pub struct GamepadGyro {
        pub index: u8,
        pub flags: u8,
        pub reserved: u16,
        pub gyro_x: f32,
        pub gyro_y: f32,
        pub gyro_z: f32,
        pub accel_x: f32,
        pub accel_y: f32,
        pub accel_z: f32,
    }

    impl GamepadGyro {
        pub fn encode(&self) -> [u8; GAMEPAD_GYRO_LEN] {
            let mut buf = [0u8; GAMEPAD_GYRO_LEN];
            buf[0] = self.index & 0x03;
            buf[1] = self.flags;
            buf[2..4].copy_from_slice(&self.reserved.to_le_bytes());
            buf[4..8].copy_from_slice(&self.gyro_x.to_le_bytes());
            buf[8..12].copy_from_slice(&self.gyro_y.to_le_bytes());
            buf[12..16].copy_from_slice(&self.gyro_z.to_le_bytes());
            buf[16..20].copy_from_slice(&self.accel_x.to_le_bytes());
            buf[20..24].copy_from_slice(&self.accel_y.to_le_bytes());
            buf[24..28].copy_from_slice(&self.accel_z.to_le_bytes());
            buf
        }

        pub fn decode(bytes: &[u8]) -> Option<Self> {
            if bytes.len() != GAMEPAD_GYRO_LEN {
                return None;
            }
            Some(Self {
                index: bytes[0] & 0x03,
                flags: bytes[1],
                reserved: u16::from_le_bytes([bytes[2], bytes[3]]),
                gyro_x: f32::from_le_bytes([bytes[4], bytes[5], bytes[6], bytes[7]]),
                gyro_y: f32::from_le_bytes([bytes[8], bytes[9], bytes[10], bytes[11]]),
                gyro_z: f32::from_le_bytes([bytes[12], bytes[13], bytes[14], bytes[15]]),
                accel_x: f32::from_le_bytes([bytes[16], bytes[17], bytes[18], bytes[19]]),
                accel_y: f32::from_le_bytes([bytes[20], bytes[21], bytes[22], bytes[23]]),
                accel_z: f32::from_le_bytes([bytes[24], bytes[25], bytes[26], bytes[27]]),
            })
        }
    }
}

/// Audio quality & multi-channel surround mode negotiated via `OPTION_AUDIO_CHANNEL_MODE_FIELD`.
pub mod audio_mode {
    #[repr(u8)]
    #[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
    pub enum AudioChannelMode {
        #[default]
        StereoStandard = 1,
        StereoHd = 2,
        Surround51 = 3,
        Surround71 = 4,
    }

    impl AudioChannelMode {
        pub const fn to_wire(self) -> u64 {
            self as u64
        }

        pub const fn from_wire(v: u64) -> Self {
            match v {
                2 => Self::StereoHd,
                3 => Self::Surround51,
                4 => Self::Surround71,
                _ => Self::StereoStandard,
            }
        }

        pub fn from_str_key(s: &str) -> Self {
            match s.trim().to_ascii_lowercase().as_str() {
                "stereo-hd" | "hd" | "2" => Self::StereoHd,
                "surround-5.1" | "5.1" | "3" => Self::Surround51,
                "surround-7.1" | "7.1" | "4" => Self::Surround71,
                _ => Self::StereoStandard,
            }
        }

        pub const fn to_str_key(self) -> &'static str {
            match self {
                Self::StereoStandard => "stereo",
                Self::StereoHd => "stereo-hd",
                Self::Surround51 => "surround-5.1",
                Self::Surround71 => "surround-7.1",
            }
        }

        pub const fn channels(self) -> u16 {
            match self {
                Self::StereoStandard | Self::StereoHd => 2,
                Self::Surround51 => 6,
                Self::Surround71 => 8,
            }
        }

        pub const fn target_bitrate_bps(self) -> i32 {
            match self {
                Self::StereoStandard => 96_000,
                Self::StereoHd => 192_000,
                Self::Surround51 => 384_000,
                Self::Surround71 => 512_000,
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::port_hint::*;
    use super::punch::*;

    #[test]
    fn port_hint_pack_unpack_roundtrip() {
        let hint = PortHint {
            port: 51820,
            stride: 3,
            allocated_after: 5,
            class: MappingClass::Sequential,
        };
        let packed = pack_port_hint(hint);
        assert_eq!((packed as u16), 51820);
        assert_eq!(unpack_port_hint(packed), hint);
    }

    #[test]
    fn punch_packet_roundtrip() {
        let tid = 0x0102_0304_0506_0708;
        let pkt = punch_packet(&PUNCH_PROBE, tid);
        assert_eq!(punch_tid(&pkt, &PUNCH_PROBE), Some(tid));
        assert_eq!(punch_tid(&pkt, &PUNCH_ACK), None);
    }

    /// Guard against client/server protocol drift: verify that the vendored
    /// `hbbs` server declares the exact same protobuf extension field numbers
    /// as `solunar-protocol`.
    #[test]
    fn hbbs_extension_fields_match_protocol() {
        let manifest_dir = std::path::Path::new(env!("CARGO_MANIFEST_DIR"));
        let hbbs_src = manifest_dir.join("../../server/rustdesk-server/src/rendezvous_server.rs");
        let content = std::fs::read_to_string(&hbbs_src)
            .expect("vendored hbbs rendezvous_server.rs should exist");

        let expected = [
            ("DIRECT_FIELD", super::fields::DIRECT_FIELD),
            ("EGRESS_FIELD", super::fields::EGRESS_FIELD),
            ("IPS_FIELD", super::fields::IPS_FIELD),
            ("REACH_FIELD", super::fields::REACH_FIELD),
            ("SENDER_FIELD", super::fields::SENDER_FIELD),
        ];
        for (name, num) in expected {
            let needle = format!("const {name}: u32 = {num};");
            assert!(
                content.contains(&needle),
                "hbbs server field mismatch: expected `{needle}` in {}",
                hbbs_src.display()
            );
        }
    }

    #[test]
    fn gamepad_state_roundtrip() {
        let state = super::gamepad::GamepadState {
            index: 2,
            flags: super::gamepad::FLAG_CONNECTED | super::gamepad::FLAG_DUALSENSE,
            buttons: 0xF30F,
            left_trigger: 128,
            right_trigger: 255,
            thumb_lx: -16384,
            thumb_ly: 32767,
            thumb_rx: 0,
            thumb_ry: -32768,
            reserved: 0,
        };
        let encoded = state.encode();
        assert_eq!(encoded.len(), super::gamepad::GAMEPAD_PACKET_LEN);
        assert_eq!(super::gamepad::GamepadState::decode(&encoded), Some(state));
        assert_eq!(super::gamepad::GamepadState::decode(&encoded[..15]), None);
    }

    #[test]
    fn hdr_extension_fields_are_distinct() {
        let fields = [
            super::fields::OPTION_FPS_MODE_FIELD,
            super::fields::OPTION_MAX_BITRATE_KBPS_FIELD,
            super::fields::OPTION_MUTE_REMOTE_SPEAKERS_FIELD,
            super::fields::OPTION_HDR10_FIELD,
            super::fields::OPTION_SCENE_POLICY_FIELD,
            super::fields::GAMEPAD_STATE_FIELD,
            super::fields::OPTION_WIDE_GAMUT_P3_FIELD,
            super::fields::OPTION_FILE_TRANSFER_SPEED_MODE_FIELD,
            super::fields::OPTION_VIEWER_HDR_CAP_FIELD,
            super::fields::OPTION_VIEWER_HDR_MAX_NITS_FIELD,
            super::fields::TEST_DELAY_CAPTURE_US_FIELD,
            super::fields::TEST_DELAY_ENCODE_US_FIELD,
            super::fields::TEST_DELAY_HDR10_ACTIVE_FIELD,
            super::fields::TEST_DELAY_CONGESTION_LEVEL_FIELD,
            super::fields::TEST_DELAY_CONGESTION_TARGET_KBPS_FIELD,
            super::fields::TEST_DELAY_LOSS_PERMILLE_FIELD,
            super::fields::TEST_DELAY_VIDEO_DROP_COUNT_FIELD,
            super::fields::TEST_DELAY_HDR_MAX_CLL_FIELD,
            super::fields::TEST_DELAY_HDR_MAX_FALL_FIELD,
            super::fields::OPTION_FRAME_PACING_FIELD,
            super::fields::OPTION_AUDIO_CHANNEL_MODE_FIELD,
            super::fields::GAMEPAD_RUMBLE_FIELD,
            super::fields::GAMEPAD_GYRO_FIELD,
            super::fields::OPTION_ALLOW_8BIT_FALLBACK_FIELD,
            super::fields::TEST_DELAY_HOST_SPEAKERS_MUTED_FIELD,
        ];
        let unique: std::collections::HashSet<u32> = fields.iter().copied().collect();
        assert_eq!(unique.len(), fields.len(), "duplicate protocol field number");
    }
}
