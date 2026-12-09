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
pub use soluna_protocol::{NET_PLUGIN_ABI_VERSION, TRANSPORT_PROTOCOL_VERSION};
