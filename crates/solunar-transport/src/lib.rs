// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 SolunarDesk Contributors (ChuaKhunngan/SolunarDesk)

//! SolunarDesk standalone transport core.
//!
//! Designed so client and server/host peers share the exact same paired wire
//! protocol definitions, NAT punching strategy, multi-lane KCP transport, and
//! hot-swappable `libsolunar_net` dynamic plugin loader without recompiling the
//! full desktop application or UI.

/// Compile-time module version embedded inside `solunar-transport`.
pub const MODULE_VERSION: &str = env!("CARGO_PKG_VERSION");

pub mod congestion;
pub mod direct_p2p;
pub mod input_lane;
pub mod kcp_stream;
pub mod path_manager;
pub mod plugin_loader;
pub mod punch_packet;
pub mod rendezvous_ports;
pub mod stun;

pub use congestion::{SolunarCongestionController, TokenBucketPacer};
pub use kcp_stream::{KcpOptions, KcpProfile, KcpSibling, KcpStream};
pub use plugin_loader::{LoadedNetPlugin, PluginCongestionController};
pub use solunar_protocol::{
    audio_mode,
    fields::{
        GAMEPAD_GYRO_FIELD, GAMEPAD_RUMBLE_FIELD, GAMEPAD_STATE_FIELD,
        OPTION_ALLOW_8BIT_FALLBACK_FIELD, OPTION_AUDIO_CHANNEL_MODE_FIELD,
        OPTION_FILE_TRANSFER_SPEED_MODE_FIELD, OPTION_FPS_MODE_FIELD, OPTION_FRAME_PACING_FIELD,
        OPTION_HDR10_FIELD, OPTION_MAX_BITRATE_KBPS_FIELD, OPTION_MUTE_REMOTE_SPEAKERS_FIELD,
        OPTION_SCENE_POLICY_FIELD, OPTION_VIEWER_HDR_CAP_FIELD, OPTION_VIEWER_HDR_MAX_NITS_FIELD,
        OPTION_WIDE_GAMUT_P3_FIELD, TEST_DELAY_CAPTURE_US_FIELD,
        TEST_DELAY_CONGESTION_LEVEL_FIELD, TEST_DELAY_CONGESTION_TARGET_KBPS_FIELD,
        TEST_DELAY_ENCODE_US_FIELD, TEST_DELAY_HDR10_ACTIVE_FIELD, TEST_DELAY_HDR_MAX_CLL_FIELD,
        TEST_DELAY_HDR_MAX_FALL_FIELD, TEST_DELAY_HOST_SPEAKERS_MUTED_FIELD,
        TEST_DELAY_LOSS_PERMILLE_FIELD, TEST_DELAY_VIDEO_DROP_COUNT_FIELD,
    },
    gamepad,
    plugin_abi::{
        CongestionFeedbackV1, CongestionSampleV1, KcpTuningV1, RendezvousPortProbe,
        CONGESTION_LEVEL_CONGESTED, CONGESTION_LEVEL_ELEVATED, CONGESTION_LEVEL_NORMAL,
        PUNCH_FLAGS_RUSTDESK_NATIVE, PUNCH_FLAGS_SOLUNAR_DEFAULT, PUNCH_FLAG_DIRECT_INPUT_LANE,
        PUNCH_FLAG_GATEWAY_MAPPING, PUNCH_FLAG_MULTI_PORT_PROBE, PUNCH_FLAG_PREFER_UDP,
        PUNCH_FLAG_SPRAY_CANDIDATES, PUNCH_FLAG_TURBO_KCP,
    },
    NET_PLUGIN_ABI_VERSION, TRANSPORT_PROTOCOL_VERSION,
};
