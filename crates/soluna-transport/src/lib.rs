//! SolunaDesk standalone transport core.
//!
//! Designed so client and server/host peers share the exact same paired wire
//! protocol definitions, NAT punching strategy, multi-lane KCP transport, and
//! hot-swappable `libsoluna_net` dynamic plugin loader without recompiling the
//! full desktop application or UI.

pub mod direct_p2p;
pub mod input_lane;
pub mod kcp_stream;
pub mod plugin_loader;
pub mod punch_packet;
pub mod rendezvous_ports;

pub use kcp_stream::{KcpOptions, KcpSibling, KcpStream};
pub use plugin_loader::LoadedNetPlugin;
pub use soluna_protocol::{
    plugin_abi::{
        KcpTuningV1, RendezvousPortProbe, PUNCH_FLAGS_RUSTDESK_NATIVE, PUNCH_FLAGS_SOLUNAR_DEFAULT,
        PUNCH_FLAG_DIRECT_INPUT_LANE, PUNCH_FLAG_GATEWAY_MAPPING, PUNCH_FLAG_MULTI_PORT_PROBE,
        PUNCH_FLAG_SPRAY_CANDIDATES, PUNCH_FLAG_TURBO_KCP,
    },
    NET_PLUGIN_ABI_VERSION, TRANSPORT_PROTOCOL_VERSION,
};
