// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 SolunarDesk Contributors (ChuaKhunngan/SolunarDesk)

//! Opt-in desktop bridge for `Solunar Signal v2` + standalone `Solunar Relay v2`
//! + Make-Before-Break direct UDP probing (`PathManager` + `PKT_PATH_CHALLENGE`)
//! + public RFC 5389 STUN reflexive candidate discovery.
//!
//! Configuration (environment variables; zero hardcoded relay servers/secrets):
//! - `SOLUNAR_SIGNAL_V2_ADDR`: e.g. `wss://solunardesk.chuakhunngan.uk` or `127.0.0.1:21126`
//! - `SOLUNAR_SIGNAL_V2`: set to `1`/`Y`/`true` to activate the compiled-in default
//!   `DEFAULT_SIGNAL_V2_URL` (`wss://solunardesk.chuakhunngan.uk`) when `SOLUNAR_SIGNAL_V2_ADDR`
//!   is unset.
//! - `SOLUNAR_RELAY_V2_ADDR`: optional private `Solunar Relay v2` endpoint (empty by default)
//! - `SOLUNAR_RELAY_V2_KEY`: optional 32-byte Ed25519 **public key** of the relay (hex or base64)
//! - `SOLUNAR_RELAY_V2_SECRET`: optional legacy shared secret for local dev/tests
//!
//! Transport:
//! - `wss://` / `ws://` URLs use `hbb_common::websocket::WsFramedStream` (port 443 WSS),
//!   directly compatible with Cloudflare Workers + Durable Objects and VPS reverse proxies.
//! - Bare `host:port` or `tcp://host:port` uses raw length-prefixed TCP for local/LAN testing.

use std::collections::{HashMap, HashSet, VecDeque};
use std::net::{IpAddr, SocketAddr};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use base::message_proto::{message, Message, PublicKey};
use hbb_common::anyhow::{anyhow, bail, Context};
use hbb_common::bytes::Bytes;
use hbb_common::config::{Config, PeerConfig};
use hbb_common::futures::future::join_all;
use hbb_common::protobuf::Message as _;
use hbb_common::sodiumoxide::crypto::{box_, sign};
use hbb_common::sodiumoxide::randombytes;
use hbb_common::tcp::{kx_version_for, KxTranscript};
use hbb_common::tokio::io::{AsyncReadExt, AsyncWriteExt};
use hbb_common::tokio::net::tcp::{OwnedReadHalf, OwnedWriteHalf};
use hbb_common::tokio::net::{TcpListener, TcpStream, UdpSocket};
use hbb_common::tokio::sync::{mpsc, oneshot, Semaphore};
use hbb_common::tokio::{self, time::timeout};
use hbb_common::websocket::{
    is_ws_endpoint, WsFramedReadHalf, WsFramedStream, WsFramedWriteHalf,
};
use hbb_common::{log, ResultType, Stream};
use sha2::{Digest, Sha256};
use solunar_protocol::signal_v2::{RelayTicket, SigAlg, SignalEnvelope, SuiteId, MAX_ENVELOPE_BYTES};
use solunar_pulse::crypto::{
    Direction, PqcClientHandshake, PqcServerHandshake, PQC_SERVER_HELLO_MLKEM768_LEN,
};
use solunar_pulse::protocol::{
    PathChallenge, SlnpHeader, LANE_PRIMARY, PATH_PROBE_MTU_PAYLOAD, PKT_PATH_CHALLENGE,
    PKT_PATH_RESPONSE,
};
use solunar_transport::direct_p2p::{
    advertise_udp, bind_udp_to_physical_nic, bind_udp_to_physical_nic_for,
    connect_tcp_to_physical_nic, egress_varies, is_fake_tun_ip, is_lan_ip,
    is_strict_bypass_active, is_tun_active, local_global_ipv6_addrs, normalize_socket_addr,
    note_egress, our_direct_info, outbound_lan_ip, punch_candidates, require_udp_physical_nic,
    spawn_birthday_sockets, warm_gateway, PortHint, PunchPlan,
};
use solunar_transport::path_manager::{
    select_connect_route, ConnectRoute, PathDecision, PathManager, RouteContext,
};
use solunar_transport::stun::{
    probe_socket_reflexive_addrs, resolve_host_ech_bypass_fake_ip,
    resolve_host_v4_bypass_fake_ip, resolve_stun_servers_bypass_fake_ip,
    DEFAULT_PUBLIC_STUN_SERVERS,
};

use crate::common::{create_symmetric_key_msg, decode_id_pk_dtls};
use crate::kcp_stream::{KcpOptions, KcpProfile, KcpStream};
use crate::net_kernel::{current_profile, NetProfile};
use crate::server::{ConnectionMeta, ServerPtr};

/// Default reserved `Solunar Signal v2` WSS (443) authenticated endpoint compiled into the kernel.
/// Activated by setting `SOLUNAR_SIGNAL_V2=1` (or overridden via `SOLUNAR_SIGNAL_V2_ADDR`).
pub const DEFAULT_SIGNAL_V2_URL: &str = "wss://solunardesk.chuakhunngan.uk/v2";

pub const FRAME_REGISTER: u8 = 0x01;
pub const FRAME_ENVELOPE: u8 = 0x02;
pub const FRAME_OFFLINE: u8 = 0x03;
pub const FRAME_PING: u8 = 0x04;
pub const FRAME_PONG: u8 = 0x05;
pub const FRAME_QUERY_ONLINE: u8 = 0x06;
pub const FRAME_ONLINE_RESULT: u8 = 0x07;
pub const FRAME_AUTH_CHALLENGE: u8 = 0x08;
pub const FRAME_REGISTER_OK: u8 = 0x09;
pub const FRAME_REGISTER_ERR: u8 = 0x0a;
pub const FRAME_REGISTER_AUTH: u8 = 0x0b;
const REG_SIG_DOMAIN: &[u8] = b"SOLUNAR_SIG_V2_REG:";
const REG_ACCESS_DOMAIN: &[u8] = b"SOLUNAR_SIG_V2_ACCESS:";
const MAX_QUERY_ONLINE_IDS: usize = 64;

// Anti-oracle / anti-DoS bounds on incoming host signaling requests.
const HOST_REQ_MAX_CONCURRENT: usize = 4;
const HOST_REQ_RATE_WINDOW: Duration = Duration::from_secs(30);
const HOST_REQ_MAX_PER_PEER: usize = 8;
const HOST_REQ_REPLAY_TTL: Duration = Duration::from_secs(60);
const HOST_REQ_MAX_CLOCK_SKEW_MS: u64 = 60_000;
const HOST_REQ_MAX_TTL_MS: u64 = 30_000;
const HOST_REQ_MAX_TRACKED_MSGS: usize = 1024;

pub const RELAY_HOST_REGISTER: u8 = 0x10;
pub const RELAY_CLIENT_PAIR: u8 = 0x11;
pub const RELAY_OK: u8 = 0x00;

const SIGNAL_CONNECT_TIMEOUT: Duration = Duration::from_secs(12);
const SIGNAL_DIRECT_DNS_TIMEOUT: Duration = Duration::from_millis(1200);
const SIGNAL_DIRECT_TCP_TIMEOUT: Duration = Duration::from_millis(2500);
const SIGNAL_DIRECT_WS_TIMEOUT: Duration = Duration::from_millis(6000);
const RELAY_DIRECT_TCP_TIMEOUT: Duration = Duration::from_secs(3);
const HOST_RELAY_PARK_TIMEOUT: Duration = Duration::from_millis(2200);
pub(crate) const SIGNAL_PERSISTENT_REPLY_TIMEOUT: Duration = Duration::from_secs(8);
const SIGNAL_REPLY_TIMEOUT: Duration = Duration::from_secs(10);
const ECH_FAIL_COOLDOWN_MS: u64 = 10 * 60 * 1000;
static LAST_ECH_FAIL_MS: AtomicU64 = AtomicU64::new(0);
const SIGNAL_REQ_TTL_MS: u32 = 15_000;
const STUN_PROBE_TIMEOUT: Duration = Duration::from_millis(1200);
const RELAY_TOKEN_TTL_MS: u64 = 60_000;

const SIGNAL_KEEPALIVE_INTERVAL: Duration = Duration::from_secs(25);
const SIGNAL_KEEPALIVE_TIMEOUT: Duration = Duration::from_secs(12);
const SIGNAL_SELF_CHECK_INTERVAL: Duration = Duration::from_secs(300);
const EGRESS_WARM_SOCKETS: usize = 4;
const RECONNECT_GRACE_WINDOW: Duration = Duration::from_secs(10);
const ONLINE_QUERY_CACHE_TTL: Duration = Duration::from_secs(20);
const ONLINE_QUERY_OFFLINE_CACHE_TTL: Duration = Duration::from_secs(5);
const DIRECT_TCP_HEADSTART_DELAY: Duration = Duration::from_millis(250);
const DIRECT_TCP_CONNECT_TIMEOUT: Duration = Duration::from_millis(2000);
const DIRECT_KCP_HANDSHAKE_TIMEOUT: Duration = Duration::from_millis(5000);
const WAN_DIRECT_WITH_RELAY_BUDGET: Duration = Duration::from_secs(4);
const STUN_SAMPLE_EXTRA_SOCKETS: usize = 7;
const HARD_NAT_EXTRA_BIRTHDAY_SOCKETS: usize = 24;
const DIRECT_ACCEPT_TTL: Duration = Duration::from_secs(10);
const DIRECT_PROBE_PATH_ID: u32 = 2;
const DIRECT_PROBE_TIMEOUT: Duration = Duration::from_secs(2);
const DIRECT_RESPONDER_TTL: Duration = Duration::from_secs(30);
const DIRECT_RESPONDER_MAX_PROBES: usize = 8;

const REPLY_SIG_DOMAIN: &[u8] = b"SOLUNAR_SIG_V2_REPLY:";
const REPLY_SIG_DOMAIN_AGILE: &[u8] = b"SOLUNAR_SIG_V2_REPLY_AGILE:";
const REPLY_KEM_MAGIC: [u8; 4] = *b"SRPY";
const REPLY_KEM_BLOB_LEN: usize = box_::PUBLICKEYBYTES + sign::PUBLICKEYBYTES + sign::SIGNATUREBYTES;
const V2_REPLY_PLAIN_MAGIC: [u8; 4] = *b"SVR2";

/// Default signaling KEM suite: Hybrid X25519 + ML-KEM-768 (NIST FIPS 203).
/// Reserved upgrade slots (`SuiteId::X25519HqcReserved`, `SuiteId::MlKem768HqcReserved`)
/// are wired into the same crypto-agile dispatcher for planned NIST FIPS 207 (HQC-KEM).
const DEFAULT_SIGNAL_SUITE: SuiteId = SuiteId::X25519MlKem768;

/// Distinguish a host reply envelope from an incoming controller request across all
/// KEM suites (classical X25519, FIPS 203 ML-KEM-768, and future FIPS 207 HQC-KEM).
/// Note: ML-KEM-768 client hello is 1217 bytes and `server_hello(1121) + pk(32) + sig(64)`
/// is also 1217 bytes, so agile replies carry the explicit `SRPY` 4-byte prefix.
fn is_reply_envelope(env: &SignalEnvelope) -> bool {
    env.kem_blob.starts_with(&REPLY_KEM_MAGIC)
        || (env.suite_id == SuiteId::X25519 && env.kem_blob.len() == REPLY_KEM_BLOB_LEN)
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SignalV2Config {
    pub signal_addr: String,
    pub signal_secret: Vec<u8>,
    pub relay_addr: String,
    pub relay_secret: Vec<u8>,
}

static SIGNAL_V2_CONNECTED: AtomicBool = AtomicBool::new(false);

struct OnlineQueryReq {
    ids: Vec<String>,
    reply: oneshot::Sender<ResultType<Vec<String>>>,
}

struct SessionSignalReq {
    peer_id: String,
    env: SignalEnvelope,
    reply: oneshot::Sender<ResultType<Option<SignalEnvelope>>>,
}

struct OnlineQueryCache {
    ids: Vec<String>,
    onlines: Vec<String>,
    offlines: Vec<String>,
    fetched_at: Instant,
}

static ONLINE_QUERY_TX: OnceLock<Mutex<Option<mpsc::Sender<OnlineQueryReq>>>> = OnceLock::new();
static SESSION_SIGNAL_TX: OnceLock<Mutex<Option<mpsc::Sender<SessionSignalReq>>>> = OnceLock::new();
static FORCE_SELF_CHECK_TX: OnceLock<Mutex<Option<mpsc::Sender<()>>>> = OnceLock::new();
static ONLINE_QUERY_CACHE: OnceLock<Mutex<Option<OnlineQueryCache>>> = OnceLock::new();
static LAST_CONNECTED_AT: OnceLock<Mutex<Option<Instant>>> = OnceLock::new();

fn online_query_slot() -> &'static Mutex<Option<mpsc::Sender<OnlineQueryReq>>> {
    ONLINE_QUERY_TX.get_or_init(|| Mutex::new(None))
}

fn session_signal_slot() -> &'static Mutex<Option<mpsc::Sender<SessionSignalReq>>> {
    SESSION_SIGNAL_TX.get_or_init(|| Mutex::new(None))
}

fn force_self_check_slot() -> &'static Mutex<Option<mpsc::Sender<()>>> {
    FORCE_SELF_CHECK_TX.get_or_init(|| Mutex::new(None))
}

fn trigger_host_self_check() {
    if let Some(tx) = force_self_check_slot().lock().unwrap().as_ref() {
        let _ = tx.try_send(());
    }
}

fn online_query_cache() -> &'static Mutex<Option<OnlineQueryCache>> {
    ONLINE_QUERY_CACHE.get_or_init(|| Mutex::new(None))
}

fn last_connected_at() -> &'static Mutex<Option<Instant>> {
    LAST_CONNECTED_AT.get_or_init(|| Mutex::new(None))
}

struct ConnectedGuard;

impl Drop for ConnectedGuard {
    fn drop(&mut self) {
        SIGNAL_V2_CONNECTED.store(false, Ordering::Relaxed);
        *last_connected_at().lock().unwrap() = Some(Instant::now());
        *online_query_slot().lock().unwrap() = None;
        *session_signal_slot().lock().unwrap() = None;
        *force_self_check_slot().lock().unwrap() = None;
        *online_query_cache().lock().unwrap() = None;
    }
}

fn is_socket_live() -> bool {
    SIGNAL_V2_CONNECTED.load(Ordering::Relaxed)
}

pub fn is_connected() -> bool {
    if SIGNAL_V2_CONNECTED.load(Ordering::Relaxed) {
        return true;
    }
    if !is_enabled() {
        return false;
    }
    last_connected_at()
        .lock()
        .unwrap()
        .is_some_and(|t| t.elapsed() < RECONNECT_GRACE_WINDOW)
}

fn is_falsy_val(val: &str) -> bool {
    matches!(
        val.trim(),
        "0" | "N" | "n" | "false" | "FALSE" | "no" | "NO"
    )
}

fn resolve_signal_addr(
    env_flag: Option<&str>,
    opt_flag: &str,
    env_addr: Option<&str>,
    opt_addr: Option<&str>,
) -> Option<String> {
    if env_flag.is_some_and(is_falsy_val) || is_falsy_val(opt_flag) {
        return None;
    }
    env_addr
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .or_else(|| opt_addr.map(str::trim).filter(|s| !s.is_empty()))
        .map(str::to_owned)
        .or_else(|| Some(DEFAULT_SIGNAL_V2_URL.to_owned()))
}

fn normalize_v2_endpoint(raw: &str, default_port: u16) -> String {
    let s = raw.trim();
    if s.is_empty() || s.starts_with("wss://") || s.starts_with("ws://") {
        return s.to_owned();
    }
    let body = s.strip_prefix("tcp://").unwrap_or(s);
    if body.contains(':') {
        s.to_owned()
    } else {
        format!("{s}:{default_port}")
    }
}

pub const OPTION_WAN_MODE: &str = "solunar-wan-mode";

static WAN_MODE_NOTIFY: OnceLock<Arc<tokio::sync::Notify>> = OnceLock::new();

fn wan_mode_notify() -> &'static Arc<tokio::sync::Notify> {
    WAN_MODE_NOTIFY.get_or_init(|| Arc::new(tokio::sync::Notify::new()))
}

/// Wake the background host signal listener immediately when the user toggles
/// between LAN mode (default OFF) and WAN mode (ON).
pub fn notify_mode_changed() {
    wan_mode_notify().notify_waiters();
}

/// Returns true when WAN mode is active; false means pure LAN mode (default).
pub fn is_wan_mode_enabled() -> bool {
    if let Ok(v) = std::env::var("SOLUNAR_WAN_MODE") {
        let t = v.trim();
        if !t.is_empty() {
            return !matches!(
                t.to_ascii_lowercase().as_str(),
                "0" | "false" | "no" | "off" | "n"
            );
        }
    }
    if let Ok(v) = std::env::var("SOLUNAR_SIGNAL_V2") {
        let t = v.trim();
        if !t.is_empty()
            && !matches!(
                t.to_ascii_lowercase().as_str(),
                "0" | "false" | "no" | "off" | "n"
            )
        {
            return true;
        }
    }
    let opt = Config::get_option(OPTION_WAN_MODE);
    matches!(
        opt.trim().to_ascii_uppercase().as_str(),
        "Y" | "1" | "TRUE" | "ON"
    )
}

fn kcp_options_for_peer(peer_addr: SocketAddr) -> KcpOptions {
    if is_lan_ip(peer_addr.ip()) || peer_addr.ip().is_loopback() {
        KcpOptions::default()
    } else {
        KcpOptions::with_profile(KcpProfile::WeakNetResilient, true)
    }
}

impl SignalV2Config {
    pub fn from_env() -> Option<Self> {
        if !is_wan_mode_enabled() || current_profile() == NetProfile::RustDeskNative {
            return None;
        }
        let opt = |k: &str| {
            let v = Config::get_option(k);
            let t = v.trim();
            if t.is_empty() { None } else { Some(t.to_owned()) }
        };
        let env_flag = std::env::var("SOLUNAR_SIGNAL_V2").ok();
        let opt_flag = Config::get_option("solunar-signal-v2");
        let env_addr = std::env::var("SOLUNAR_SIGNAL_V2_ADDR").ok();
        let opt_addr = opt("solunar-signal-v2-addr").or_else(|| opt("custom-rendezvous-server"));
        let signal_addr = normalize_v2_endpoint(
            &resolve_signal_addr(
                env_flag.as_deref(),
                &opt_flag,
                env_addr.as_deref(),
                opt_addr.as_deref(),
            )?,
            21126,
        );
        let relay_addr = std::env::var("SOLUNAR_RELAY_V2_ADDR")
            .ok()
            .map(|s| s.trim().to_owned())
            .filter(|s| !s.is_empty())
            .or_else(|| opt("solunar-relay-v2-addr"))
            .or_else(|| opt("relay-server"))
            .map(|s| normalize_v2_endpoint(&s, 21127))
            .unwrap_or_default();
        let signal_secret = std::env::var("SOLUNAR_SIGNAL_V2_SECRET")
            .ok()
            .filter(|s| !s.trim().is_empty())
            .or_else(|| {
                std::env::var("SOLUNAR_SIGNAL_V2_KEY")
                    .ok()
                    .filter(|s| !s.trim().is_empty())
            })
            .or_else(|| opt("solunar-signal-v2-key"))
            .or_else(|| opt("signal-key"))
            .or_else(|| opt("key"))
            .map(|s| s.into_bytes())
            .unwrap_or_default();
        let relay_secret = std::env::var("SOLUNAR_RELAY_V2_SECRET")
            .ok()
            .filter(|s| !s.trim().is_empty())
            .or_else(|| {
                std::env::var("SOLUNAR_RELAY_V2_KEY")
                    .ok()
                    .filter(|s| !s.trim().is_empty())
            })
            .or_else(|| opt("solunar-relay-v2-key"))
            .or_else(|| opt("relay-key"))
            .map(|s| s.into_bytes())
            .unwrap_or_else(|| signal_secret.clone());
        Some(Self {
            signal_addr,
            signal_secret,
            relay_addr,
            relay_secret,
        })
    }

    pub fn has_relay_auth(&self) -> bool {
        !self.relay_addr.is_empty() && !self.relay_secret.is_empty()
    }
}

pub fn is_enabled() -> bool {
    SignalV2Config::from_env().is_some()
}

pub fn has_configured_relay() -> bool {
    SignalV2Config::from_env().is_some_and(|c| c.has_relay_auth())
}

fn encode_query_online_frame(ids: &[String]) -> Vec<u8> {
    let capped: Vec<&str> = ids
        .iter()
        .map(|s| s.trim())
        .filter(|s| !s.is_empty() && s.len() <= 64)
        .take(MAX_QUERY_ONLINE_IDS)
        .collect();
    let mut out = Vec::with_capacity(3 + capped.len() * 16);
    out.push(FRAME_QUERY_ONLINE);
    out.extend_from_slice(&(capped.len() as u16).to_be_bytes());
    for id in capped {
        out.extend_from_slice(&(id.len() as u16).to_be_bytes());
        out.extend_from_slice(id.as_bytes());
    }
    out
}

fn decode_online_result_frame(data: &[u8]) -> ResultType<Vec<String>> {
    if data.len() < 3 || data[0] != FRAME_ONLINE_RESULT {
        bail!("signal_v2 invalid online result frame");
    }
    let count = u16::from_be_bytes([data[1], data[2]]) as usize;
    if count > MAX_QUERY_ONLINE_IDS {
        bail!("signal_v2 invalid online result count: {count}");
    }
    let mut out = Vec::with_capacity(count);
    let mut off = 3;
    for _ in 0..count {
        if off + 2 > data.len() {
            bail!("signal_v2 truncated online id length");
        }
        let len = u16::from_be_bytes([data[off], data[off + 1]]) as usize;
        off += 2;
        if len == 0 || len > 64 || off + len > data.len() {
            bail!("signal_v2 invalid online id in result frame");
        }
        let id = std::str::from_utf8(&data[off..off + len])?.to_owned();
        off += len;
        out.push(id);
    }
    Ok(out)
}

/// Query real-time peer online status strictly over this process's local
/// persistent `Solunar Signal v2` WSS connection (used directly in portable/single-process
/// mode and by the `--server` IPC handler in split-process installed mode).
pub(crate) async fn query_online_states_local(
    ids: &[String],
    query_timeout: Duration,
) -> ResultType<(Vec<String>, Vec<String>)> {
    if !is_enabled() {
        bail!("signal_v2 disabled");
    }
    let unique: Vec<String> = ids
        .iter()
        .map(|s| s.trim().to_owned())
        .filter(|s| !s.is_empty() && s.len() <= 64)
        .take(MAX_QUERY_ONLINE_IDS)
        .collect();
    if unique.is_empty() {
        return Ok((Vec::new(), Vec::new()));
    }
    // Avoid waking the Cloudflare Durable Object on rapid UI poll ticks when the
    // persistent WSS is healthy and we already queried the exact same ID set recently.
    // Use a shorter TTL when any peer was offline so reconnected peers recover quickly.
    if is_socket_live() {
        let guard = online_query_cache().lock().unwrap();
        if let Some(c) = guard.as_ref() {
            let ttl = if c.offlines.is_empty() {
                ONLINE_QUERY_CACHE_TTL
            } else {
                ONLINE_QUERY_OFFLINE_CACHE_TTL
            };
            if c.ids == unique && c.fetched_at.elapsed() < ttl {
                return Ok((c.onlines.clone(), c.offlines.clone()));
            }
        }
    }
    let tx = online_query_slot()
        .lock()
        .unwrap()
        .clone()
        .ok_or_else(|| anyhow!("signal_v2 host not connected"))?;
    let (reply_tx, reply_rx) = oneshot::channel();
    tx.send(OnlineQueryReq {
        ids: unique.clone(),
        reply: reply_tx,
    })
    .await
    .map_err(|_| anyhow!("signal_v2 online query channel closed"))?;
    let onlines = timeout(query_timeout, reply_rx)
        .await
        .context("signal_v2 query online timeout")?
        .map_err(|_| anyhow!("signal_v2 online query dropped"))??;
    let offlines: Vec<String> = unique
        .iter()
        .filter(|id| !onlines.contains(id))
        .cloned()
        .collect();
    *online_query_cache().lock().unwrap() = Some(OnlineQueryCache {
        ids: unique,
        onlines: onlines.clone(),
        offlines: offlines.clone(),
        fetched_at: Instant::now(),
    });
    Ok((onlines, offlines))
}

/// Send a `Solunar Signal v2` session request strictly over this process's local
/// persistent host WSS connection (used by `--server` IPC handler in split-process
/// installed mode so GUI clicks reuse the already-authenticated WSS without a cold
/// TLS/WSS handshake + auth registration).
pub(crate) async fn send_session_request_local(
    peer_id: &str,
    req_bytes: &[u8],
    reply_timeout: Duration,
) -> ResultType<Option<Vec<u8>>> {
    if !is_enabled() {
        bail!("signal_v2 disabled");
    }
    let env = SignalEnvelope::decode(req_bytes)
        .map_err(|e| anyhow!("signal_v2 decode: {e:?}"))?;
    let my_id = Config::get_id();
    if env.from_id != my_id {
        bail!(
            "signal_v2 local session request from_id mismatch (got {}, server {})",
            env.from_id,
            my_id
        );
    }
    let tx = session_signal_slot()
        .lock()
        .unwrap()
        .clone()
        .ok_or_else(|| anyhow!("signal_v2 host not connected"))?;
    let (reply_tx, reply_rx) = oneshot::channel();
    tx.send(SessionSignalReq {
        peer_id: peer_id.to_owned(),
        env,
        reply: reply_tx,
    })
    .await
    .map_err(|_| anyhow!("signal_v2 persistent session channel closed"))?;
    match timeout(reply_timeout, reply_rx).await {
        Ok(Ok(Ok(Some(reply_env)))) => {
            let raw = reply_env
                .encode()
                .map_err(|e| anyhow!("signal_v2 reply encode: {e:?}"))?;
            Ok(Some(raw))
        }
        Ok(Ok(Ok(None))) => Ok(None),
        Ok(Ok(Err(err))) => Err(err),
        Ok(Err(_)) => bail!("signal_v2 persistent session channel dropped"),
        Err(_) => {
            trigger_host_self_check();
            bail!(
                "signal_v2 persistent reply timeout ({}s)",
                reply_timeout.as_secs()
            );
        }
    }
}

async fn query_online_states_oneshot(
    signal_addr: &str,
    ids: &[String],
    query_timeout: Duration,
) -> ResultType<(Vec<String>, Vec<String>)> {
    let mut sig = timeout(query_timeout, SignalConn::connect(signal_addr))
        .await
        .context("signal_v2 oneshot query connect timeout")??;
    sig.write_query_online(ids).await?;
    let onlines = timeout(query_timeout, sig.read_online_result())
        .await
        .context("signal_v2 oneshot query read timeout")??;
    let offlines: Vec<String> = ids
        .iter()
        .filter(|id| !onlines.contains(id))
        .cloned()
        .collect();
    Ok((onlines, offlines))
}

/// Query real-time peer online status over `Solunar Signal v2`.
/// - Single-process / portable / `--server`: uses the local persistent WSS.
/// - Split-process installed GUI (Windows/Linux): forwards to `--server` via IPC
///   (zero extra TLS handshakes), with a one-shot WSS fallback if `--server` is restarting.
pub async fn query_online_states(
    ids: &[String],
    query_timeout: Duration,
) -> ResultType<(Vec<String>, Vec<String>)> {
    let Some(cfg) = SignalV2Config::from_env() else {
        bail!("signal_v2 disabled");
    };
    let unique: Vec<String> = ids
        .iter()
        .map(|s| s.trim().to_owned())
        .filter(|s| !s.is_empty() && s.len() <= 64)
        .take(MAX_QUERY_ONLINE_IDS)
        .collect();
    if unique.is_empty() {
        return Ok((Vec::new(), Vec::new()));
    }
    if online_query_slot().lock().unwrap().is_some() {
        return query_online_states_local(&unique, query_timeout).await;
    }
    // Split-process GUI cache to avoid redundant IPC/WSS bursts on rapid UI ticks.
    {
        let guard = online_query_cache().lock().unwrap();
        if let Some(c) = guard.as_ref() {
            let ttl = if c.offlines.is_empty() {
                ONLINE_QUERY_CACHE_TTL
            } else {
                ONLINE_QUERY_OFFLINE_CACHE_TTL
            };
            if c.ids == unique && c.fetched_at.elapsed() < ttl {
                return Ok((c.onlines.clone(), c.offlines.clone()));
            }
        }
    }
    #[cfg(not(any(target_os = "android", target_os = "ios")))]
    {
        let ipc_timeout_ms = query_timeout.as_millis().clamp(1_000, 5_000) as u64;
        if let Ok((onlines, offlines)) = crate::ipc::query_signal_v2_online(unique.clone(), ipc_timeout_ms).await {
            *online_query_cache().lock().unwrap() = Some(OnlineQueryCache {
                ids: unique,
                onlines: onlines.clone(),
                offlines: offlines.clone(),
                fetched_at: Instant::now(),
            });
            return Ok((onlines, offlines));
        }
    }
    let (onlines, offlines) = query_online_states_oneshot(&cfg.signal_addr, &unique, query_timeout).await?;
    *online_query_cache().lock().unwrap() = Some(OnlineQueryCache {
        ids: unique,
        onlines: onlines.clone(),
        offlines: offlines.clone(),
        fetched_at: Instant::now(),
    });
    Ok((onlines, offlines))
}

/// Compute the 32-byte keyed SHA-256 token matching `solunar-server::relay_server`.
pub fn sign_relay_token(secret: &[u8], device_id: &str, expires_at_ms: u64) -> [u8; 32] {
    let mut h = Sha256::new();
    h.update(b"SOLUNAR_BYOR_V2:");
    h.update((secret.len() as u32).to_le_bytes());
    h.update(secret);
    h.update((device_id.len() as u16).to_le_bytes());
    h.update(device_id.as_bytes());
    h.update(expires_at_ms.to_le_bytes());
    h.finalize().into()
}

/// Compute the 32-byte keyed SHA-256 Signal access proof matching `solunar-server::signal_server`.
pub fn sign_signal_access_token(
    secret: &[u8],
    device_id: &str,
    nonce: &[u8; 32],
    pk: &[u8; 32],
) -> [u8; 32] {
    let mut h = Sha256::new();
    h.update(REG_ACCESS_DOMAIN);
    h.update((secret.len() as u32).to_le_bytes());
    h.update(secret);
    h.update((device_id.len() as u16).to_le_bytes());
    h.update(device_id.as_bytes());
    h.update(nonce);
    h.update(pk);
    h.finalize().into()
}


/// Unified transport for `Solunar Signal v2`:
/// - `Ws`: standard `wss://` / `ws://` (443, Cloudflare Workers + DO & reverse proxy compatible)
/// - `Tcp`: length-prefixed raw TCP (local dev / LAN tests)
enum HostFrame {
    Pong,
    OnlineResult(Vec<String>),
    Offline(String),
    Envelope(SignalEnvelope),
}

fn decode_offline_id(data: &[u8]) -> String {
    if data.len() >= 3 && data[0] == FRAME_OFFLINE {
        let len = u16::from_be_bytes([data[1], data[2]]) as usize;
        if 3 + len <= data.len() {
            if let Ok(s) = std::str::from_utf8(&data[3..3 + len]) {
                return s.to_owned();
            }
        }
    }
    String::new()
}

enum SignalConn {
    Tcp(TcpStream),
    Ws(WsFramedStream),
}

enum SignalReader {
    Tcp(OwnedReadHalf),
    Ws(WsFramedReadHalf),
}

enum SignalWriter {
    Tcp(OwnedWriteHalf),
    Ws(WsFramedWriteHalf),
}

enum OutFrame {
    Ping,
    QueryOnline(Vec<String>),
    Envelope(SignalEnvelope),
}

enum PendingQuery {
    Client(oneshot::Sender<ResultType<Vec<String>>>),
    SelfCheck,
}

fn build_register_sig_payload(id: &str, nonce: &[u8; 32], pk: &[u8; 32]) -> Vec<u8> {
    let mut out = Vec::with_capacity(REG_SIG_DOMAIN.len() + 2 + id.len() + 32 + 32);
    out.extend_from_slice(REG_SIG_DOMAIN);
    out.extend_from_slice(&(id.len() as u16).to_le_bytes());
    out.extend_from_slice(id.as_bytes());
    out.extend_from_slice(nonce);
    out.extend_from_slice(pk);
    out
}

fn ct_eq_32(a: &[u8; 32], b: &[u8; 32]) -> bool {
    let mut diff = 0u8;
    for i in 0..32 {
        diff |= a[i] ^ b[i];
    }
    diff == 0
}

fn verify_or_pin_host_pk(peer: &str, host_sign_pk: &sign::PublicKey) -> ResultType<()> {
    if let Some(pinned) = PeerConfig::get_pinned_pk(peer) {
        if !ct_eq_32(&pinned, &host_sign_pk.0) {
            bail!(
                "signal_v2: HOST PUBLIC KEY MISMATCH for peer {peer} (possible MITM or ID hijack; refusing connection). If the host was legitimately reinstalled, remove and re-add the peer to reset its pinned key."
            );
        }
        return Ok(());
    }
    PeerConfig::set_pinned_pk(peer, &host_sign_pk.0).with_context(|| {
        format!(
            "signal_v2: failed to persist TOFU pinned key for peer {peer}; refusing unpinned connection"
        )
    })?;
    log::info!("signal_v2: TOFU-pinned Ed25519 public key for peer {peer}");
    Ok(())
}

#[derive(Default)]
struct HostRequestLimiter {
    per_peer: HashMap<String, VecDeque<Instant>>,
    seen_msgs: HashMap<(String, u64), Instant>,
}

impl HostRequestLimiter {
    fn check_and_record(
        &mut self,
        from_id: &str,
        msg_id: u64,
        created_ms: u64,
        expires_ms: u64,
        now: Instant,
        now_ms: u64,
    ) -> Result<(), &'static str> {
        if expires_ms <= created_ms {
            return Err("invalid envelope lifetime");
        }
        if expires_ms.saturating_sub(created_ms) > HOST_REQ_MAX_TTL_MS {
            return Err("envelope ttl exceeds limit");
        }
        if now_ms > expires_ms.saturating_add(HOST_REQ_MAX_CLOCK_SKEW_MS) {
            return Err("envelope expired");
        }
        if created_ms > now_ms.saturating_add(HOST_REQ_MAX_CLOCK_SKEW_MS) {
            return Err("envelope timestamp too far in future");
        }

        self.seen_msgs
            .retain(|_, ts| now.saturating_duration_since(*ts) <= HOST_REQ_REPLAY_TTL);
        let msg_key = (from_id.to_owned(), msg_id);
        if self.seen_msgs.contains_key(&msg_key) {
            return Err("duplicate msg_id replay");
        }

        let rate_key = from_id.split(":c:").next().unwrap_or(from_id).to_owned();
        self.per_peer.retain(|_, q| {
            while let Some(front) = q.front() {
                if now.saturating_duration_since(*front) > HOST_REQ_RATE_WINDOW {
                    q.pop_front();
                } else {
                    break;
                }
            }
            !q.is_empty()
        });
        let bucket = self.per_peer.entry(rate_key).or_default();
        if bucket.len() >= HOST_REQ_MAX_PER_PEER {
            return Err("per-peer rate limit exceeded");
        }
        bucket.push_back(now);

        if self.seen_msgs.len() >= HOST_REQ_MAX_TRACKED_MSGS {
            if let Some(oldest_key) = self
                .seen_msgs
                .iter()
                .min_by_key(|(_, ts)| *ts)
                .map(|(k, _)| k.clone())
            {
                self.seen_msgs.remove(&oldest_key);
            }
        }
        self.seen_msgs.insert(msg_key, now);
        Ok(())
    }
}

fn host_request_limiter() -> &'static Mutex<HostRequestLimiter> {
    static LIMITER: OnceLock<Mutex<HostRequestLimiter>> = OnceLock::new();
    LIMITER.get_or_init(|| Mutex::new(HostRequestLimiter::default()))
}

fn host_request_semaphore() -> &'static Semaphore {
    static SEM: OnceLock<Semaphore> = OnceLock::new();
    SEM.get_or_init(|| Semaphore::new(HOST_REQ_MAX_CONCURRENT))
}

impl SignalWriter {

    async fn write_envelope(&mut self, env: &SignalEnvelope) -> ResultType<()> {
        let raw = env.encode().map_err(|e| anyhow!("signal_v2 encode: {e:?}"))?;
        match self {
            Self::Tcp(stream) => {
                stream.write_u8(FRAME_ENVELOPE).await?;
                stream.write_u32(raw.len() as u32).await?;
                stream.write_all(&raw).await?;
                Ok(())
            }
            Self::Ws(ws) => {
                let mut frame = Vec::with_capacity(5 + raw.len());
                frame.push(FRAME_ENVELOPE);
                frame.extend_from_slice(&(raw.len() as u32).to_be_bytes());
                frame.extend_from_slice(&raw);
                ws.send_bytes(Bytes::from(frame)).await
            }
        }
    }

    async fn write_ping(&mut self) -> ResultType<()> {
        match self {
            Self::Tcp(stream) => {
                stream.write_u8(FRAME_PING).await?;
                Ok(())
            }
            // Send text "ping" on WSS so Cloudflare Durable Objects' WebSocket
            // Hibernation auto-response ("ping" -> "pong") answers at the edge
            // with zero DO wakeup and zero compute/request billing.
            Self::Ws(ws) => ws.send_text("ping").await,
        }
    }

    async fn write_query_online(&mut self, ids: &[String]) -> ResultType<()> {
        let frame = encode_query_online_frame(ids);
        match self {
            Self::Tcp(stream) => {
                stream.write_all(&frame).await?;
                Ok(())
            }
            Self::Ws(ws) => ws.send_bytes(Bytes::from(frame)).await,
        }
    }
}

impl SignalReader {
    async fn read_host_frame(&mut self) -> ResultType<HostFrame> {
        loop {
            match self {
                Self::Tcp(stream) => {
                    let tag = stream.read_u8().await?;
                    match tag {
                        FRAME_PONG => return Ok(HostFrame::Pong),
                        FRAME_ENVELOPE => {
                            let len = stream.read_u32().await? as usize;
                            if len == 0 || len > MAX_ENVELOPE_BYTES {
                                bail!("signal_v2 invalid envelope length: {len}");
                            }
                            let mut buf = vec![0u8; len];
                            stream.read_exact(&mut buf).await?;
                            let env = SignalEnvelope::decode(&buf)
                                .map_err(|e| anyhow!("signal_v2 decode: {e:?}"))?;
                            return Ok(HostFrame::Envelope(env));
                        }
                        FRAME_OFFLINE => {
                            let len = stream.read_u16().await? as usize;
                            let mut buf = vec![0u8; len];
                            stream.read_exact(&mut buf).await?;
                            let id = String::from_utf8(buf).unwrap_or_default();
                            return Ok(HostFrame::Offline(id));
                        }
                        FRAME_ONLINE_RESULT => {
                            let count = stream.read_u16().await? as usize;
                            if count > MAX_QUERY_ONLINE_IDS {
                                bail!("signal_v2 invalid online result count: {count}");
                            }
                            let mut out = Vec::with_capacity(count);
                            for _ in 0..count {
                                let len = stream.read_u16().await? as usize;
                                if len == 0 || len > 64 {
                                    bail!("signal_v2 invalid online id length: {len}");
                                }
                                let mut buf = vec![0u8; len];
                                stream.read_exact(&mut buf).await?;
                                out.push(String::from_utf8(buf)?);
                            }
                            return Ok(HostFrame::OnlineResult(out));
                        }
                        other => bail!("signal_v2 unexpected host frame tag: {other:#x}"),
                    }
                }
                Self::Ws(ws) => {
                    let data = ws
                        .next()
                        .await
                        .ok_or_else(|| anyhow!("signal_v2 WSS closed"))??;
                    if data.is_empty() {
                        continue;
                    }
                    if data.as_ref() == b"pong" {
                        return Ok(HostFrame::Pong);
                    }
                    match data[0] {
                        FRAME_PONG => return Ok(HostFrame::Pong),
                        FRAME_OFFLINE => return Ok(HostFrame::Offline(decode_offline_id(&data))),
                        FRAME_ENVELOPE => {
                            if data.len() < 5 {
                                bail!("signal_v2 WSS truncated envelope header");
                            }
                            let len =
                                u32::from_be_bytes([data[1], data[2], data[3], data[4]]) as usize;
                            if len == 0 || len > MAX_ENVELOPE_BYTES || 5 + len != data.len() {
                                bail!("signal_v2 WSS invalid envelope length: {len}");
                            }
                            let env = SignalEnvelope::decode(&data[5..])
                                .map_err(|e| anyhow!("signal_v2 decode: {e:?}"))?;
                            return Ok(HostFrame::Envelope(env));
                        }
                        FRAME_ONLINE_RESULT => {
                            return Ok(HostFrame::OnlineResult(decode_online_result_frame(&data)?));
                        }
                        other => bail!("signal_v2 WSS unexpected host frame tag: {other:#x}"),
                    }
                }
            }
        }
    }
}

fn parse_ws_host_port(url: &str) -> Option<(String, u16)> {
    let (rest, default_port) = if let Some(r) = url.strip_prefix("wss://") {
        (r, 443u16)
    } else if let Some(r) = url.strip_prefix("ws://") {
        (r, 80u16)
    } else {
        return None;
    };
    let authority = rest.split(['/', '?', '#']).next().unwrap_or("").trim();
    if authority.is_empty() {
        return None;
    }
    if let Some(after_bracket) = authority.strip_prefix('[') {
        let (host, tail) = after_bracket.split_once(']')?;
        if host.is_empty() {
            return None;
        }
        if tail.is_empty() {
            return Some((host.to_owned(), default_port));
        }
        let port = tail.strip_prefix(':')?.parse::<u16>().ok()?;
        return Some((host.to_owned(), port));
    }
    if let Some((host, port_str)) = authority.rsplit_once(':') {
        if !host.is_empty() {
            if let Ok(port) = port_str.parse::<u16>() {
                return Some((host.to_owned(), port));
            }
        }
    }
    Some((authority.to_owned(), default_port))
}

fn should_try_direct_bypass_tun_wss(addr: &str) -> bool {
    if Config::get_socks().is_some() {
        return false;
    }
    if is_tun_active() && Config::get_option("solunar-bypass-tun").eq_ignore_ascii_case("N") {
        return false;
    }
    !is_local_signal_addr(addr)
}

/// Dial TCP to the resolved Signal v2 IP:
/// - When a proxy TUN is active, bind to the physical NIC to bypass TUN.
/// - When no TUN is active, dial via the normal OS route so TLS 1.3 ECH still
///   protects the handshake against enterprise/ISP SNI resets.
async fn connect_direct_signal_tcp(
    target: SocketAddr,
    wait: Duration,
) -> ResultType<(TcpStream, String)> {
    match connect_tcp_to_physical_nic(target, wait).await {
        Ok((tcp, nic)) => Ok((tcp, format!("physical NIC {nic} (bypassing TUN)"))),
        Err(phys_err) => {
            if is_tun_active() {
                return Err(phys_err);
            }
            let tcp = timeout(wait, TcpStream::connect(target))
                .await
                .context("direct OS-route TCP connect timeout")?
                .with_context(|| format!("direct OS-route TCP connect failed ({target})"))?;
            let _ = tcp.set_nodelay(true);
            Ok((tcp, "direct OS route".to_owned()))
        }
    }
}

/// Connect Signal v2 WSS directly (binding to the physical NIC when a proxy TUN
/// is active, or using the OS default route when TUN is off) with native TLS 1.3
/// ECH first so enterprise/ISP SNI filters never reset the handshake.
async fn connect_ws_bypass_tun(addr: &str) -> ResultType<WsFramedStream> {
    let (host, port) = parse_ws_host_port(addr)
        .ok_or_else(|| anyhow!("invalid WSS URL for direct/ECH WSS: {addr}"))?;
    let is_wss = addr.starts_with("wss://");
    let last_ech_fail = LAST_ECH_FAIL_MS.load(Ordering::Relaxed);
    let ech_in_cooldown = last_ech_fail > 0 && now_ms().saturating_sub(last_ech_fail) < ECH_FAIL_COOLDOWN_MS;
    let (targets, ech_config): (Vec<SocketAddr>, Option<Vec<u8>>) = if let Ok(ip) = host.parse::<IpAddr>() {
        (vec![SocketAddr::new(ip, port)], None)
    } else if is_wss && !ech_in_cooldown {
        let (ips, ech) = tokio::join!(
            resolve_host_v4_bypass_fake_ip(&host, SIGNAL_DIRECT_DNS_TIMEOUT),
            resolve_host_ech_bypass_fake_ip(&host, SIGNAL_DIRECT_DNS_TIMEOUT),
        );
        if ips.is_empty() {
            bail!("direct DNS returned no IPv4 for {host}");
        }
        (
            ips.into_iter()
                .take(3)
                .map(|ip| SocketAddr::new(IpAddr::V4(ip), port))
                .collect(),
            ech,
        )
    } else {
        let ips = resolve_host_v4_bypass_fake_ip(&host, SIGNAL_DIRECT_DNS_TIMEOUT).await;
        if ips.is_empty() {
            bail!("direct DNS returned no IPv4 for {host}");
        }
        (
            ips.into_iter()
                .take(3)
                .map(|ip| SocketAddr::new(IpAddr::V4(ip), port))
                .collect(),
            None,
        )
    };
    let ws_timeout_ms = SIGNAL_DIRECT_WS_TIMEOUT.as_millis() as u64;
    let mut last_err = anyhow!("no direct target for {addr}");
    for target in targets {
        // 1) Try TLS 1.3 ECH first when DNS HTTPS RR published an ECHConfigList
        //    (unless ECH recently timed out on this ISP or an earlier target in this loop,
        //    in which case skip straight to standard TLS).
        let ech_in_cooldown = {
            let last = LAST_ECH_FAIL_MS.load(Ordering::Relaxed);
            last > 0 && now_ms().saturating_sub(last) < ECH_FAIL_COOLDOWN_MS
        };
        if !ech_in_cooldown {
            if let Some(ref ech) = ech_config {
                let ech_timeout_ms = ws_timeout_ms.min(1500);
                match connect_direct_signal_tcp(target, SIGNAL_DIRECT_TCP_TIMEOUT).await {
                    Ok((tcp, route_desc)) => {
                        match WsFramedStream::new_with_tcp_ech(addr, tcp, Some(ech), ech_timeout_ms).await {
                            Ok(ws) => {
                                LAST_ECH_FAIL_MS.store(0, Ordering::Relaxed);
                                log::info!(
                                    "signal_v2: WSS connected directly via {route_desc} -> {target} (TLS ECH enabled)"
                                );
                                return Ok(ws);
                            }
                            Err(err) => {
                                LAST_ECH_FAIL_MS.store(now_ms(), Ordering::Relaxed);
                                log::info!(
                                    "signal_v2: direct ECH WSS failed via {route_desc} -> {target}: {err:#}; trying standard TLS (ECH cooldown 10m)"
                                );
                                last_err = anyhow!(
                                    "direct ECH WSS failed via {route_desc} -> {target}: {err:#}"
                                );
                            }
                        }
                    }
                    Err(err) => {
                        last_err = err;
                        continue;
                    }
                }
            }
        }
        // 2) Standard TLS over the direct socket (handles networks without ECH or ECH-stripping firewalls).
        match connect_direct_signal_tcp(target, SIGNAL_DIRECT_TCP_TIMEOUT).await {
            Ok((tcp, route_desc)) => {
                match WsFramedStream::new_with_tcp(addr, tcp, ws_timeout_ms).await {
                    Ok(ws) => {
                        log::info!(
                            "signal_v2: WSS connected directly via {route_desc} -> {target}"
                        );
                        return Ok(ws);
                    }
                    Err(err) => {
                        last_err = anyhow!(
                            "direct WSS/TLS handshake failed via {route_desc} -> {target}: {err:#}"
                        );
                    }
                }
            }
            Err(err) => {
                last_err = err;
            }
        }
    }
    Err(last_err)
}

fn parse_tcp_host_port(target: &str) -> Option<(String, u16)> {
    let s = target.trim();
    if s.is_empty() {
        return None;
    }
    if let Some(after_bracket) = s.strip_prefix('[') {
        let (host, tail) = after_bracket.split_once(']')?;
        if host.is_empty() {
            return None;
        }
        let port = tail.strip_prefix(':')?.parse::<u16>().ok()?;
        return Some((host.to_owned(), port));
    }
    let (host, port_str) = s.rsplit_once(':')?;
    if host.is_empty() || host.contains(':') {
        return None;
    }
    let port = port_str.parse::<u16>().ok()?;
    Some((host.to_owned(), port))
}

/// Connect a raw TCP endpoint (Solunar Relay v2 or raw-TCP Signal v2):
/// - When a proxy TUN is active and `solunar-bypass-tun` is enabled (default), resolve
///   the real IP bypassing Fake-IP DNS and dial over the physical NIC first.
/// - If physical-NIC bypass fails (e.g. relay only reachable via proxy), or when
///   bypass is disabled / manual SOCKS proxy is set / target is LAN, fall back to the
///   OS/TUN route.
async fn connect_tcp_bypass_tun_with_fallback(target: &str, label: &str) -> ResultType<TcpStream> {
    if is_tun_active()
        && Config::get_socks().is_none()
        && !Config::get_option("solunar-bypass-tun").eq_ignore_ascii_case("N")
        && !is_local_signal_addr(target)
    {
        if let Some((host, port)) = parse_tcp_host_port(target) {
            let targets: Vec<SocketAddr> = if let Ok(ip) = host.parse::<IpAddr>() {
                if ip.is_loopback() || is_lan_ip(ip) || is_fake_tun_ip(ip) {
                    Vec::new()
                } else {
                    vec![SocketAddr::new(ip, port)]
                }
            } else {
                resolve_host_v4_bypass_fake_ip(&host, SIGNAL_DIRECT_DNS_TIMEOUT)
                    .await
                    .into_iter()
                    .take(3)
                    .map(|ip| SocketAddr::new(IpAddr::V4(ip), port))
                    .collect()
            };
            if !targets.is_empty() {
                let mut last_err = anyhow!("no physical-NIC target for {target}");
                for sa in targets {
                    match connect_tcp_to_physical_nic(sa, RELAY_DIRECT_TCP_TIMEOUT).await {
                        Ok((tcp, nic)) => {
                            let _ = tcp.set_nodelay(true);
                            log::info!(
                                "signal_v2: {label} connected via physical NIC {nic} -> {sa} (bypassing TUN)"
                            );
                            return Ok(tcp);
                        }
                        Err(err) => {
                            last_err = err;
                        }
                    }
                }
                bail!(
                    "signal_v2: {label} strict physical-NIC bypass failed ({target}): {last_err:#} (TUN fallback disabled while Bypass TUN is ON)"
                );
            } else if host.parse::<IpAddr>().is_err() {
                bail!(
                    "signal_v2: {label} strict physical-NIC DNS returned no IPv4 for {host} (TUN fallback disabled while Bypass TUN is ON)"
                );
            } else {
                bail!(
                    "signal_v2: {label} target {target} is not a routable physical-NIC address while strict Bypass TUN is ON"
                );
            }
        }
    }
    let tcp = timeout(SIGNAL_CONNECT_TIMEOUT, TcpStream::connect(target))
        .await
        .with_context(|| format!("{label} connect timeout"))?
        .with_context(|| format!("{label} connect failed ({target})"))?;
    let _ = tcp.set_nodelay(true);
    Ok(tcp)
}

impl SignalConn {
    async fn connect(addr: &str) -> ResultType<Self> {
        if is_ws_endpoint(addr) {
            if should_try_direct_bypass_tun_wss(addr) {
                return connect_ws_bypass_tun(addr)
                    .await
                    .map(Self::Ws)
                    .map_err(|err| {
                        anyhow!(
                            "signal_v2: strict physical-NIC WSS failed ({addr}): {err:#} (TUN fallback disabled while Bypass TUN is ON)"
                        )
                    });
            }
            let ws = WsFramedStream::new(addr, None, SIGNAL_CONNECT_TIMEOUT.as_millis() as u64)
                .await
                .map_err(|e| anyhow!("signal_v2 WSS connect failed ({addr}): {e:#}"))?;
            Ok(Self::Ws(ws))
        } else {
            let target = addr.strip_prefix("tcp://").unwrap_or(addr);
            let tcp = connect_tcp_bypass_tun_with_fallback(target, "signal_v2 tcp").await?;
            Ok(Self::Tcp(tcp))
        }
    }

    fn into_split(self) -> (SignalReader, SignalWriter) {
        match self {
            Self::Tcp(stream) => {
                let (rd, wr) = stream.into_split();
                (SignalReader::Tcp(rd), SignalWriter::Tcp(wr))
            }
            Self::Ws(ws) => {
                let (rd, wr) = ws.into_split();
                (SignalReader::Ws(rd), SignalWriter::Ws(wr))
            }
        }
    }

    async fn write_register(&mut self, id: &str, signal_secret: &[u8]) -> ResultType<()> {
        let (sk_bytes, pk_bytes) = Config::get_key_pair();
        let (Some(sk), Some(pk)) = (
            sign::SecretKey::from_slice(&sk_bytes),
            sign::PublicKey::from_slice(&pk_bytes),
        ) else {
            bail!("signal_v2: local Ed25519 key pair missing/invalid; cannot authenticate registration");
        };

        // 1) Request a fresh 32-byte challenge nonce from the signaling server.
        match self {
            Self::Tcp(stream) => {
                stream.write_u8(FRAME_AUTH_CHALLENGE).await?;
            }
            Self::Ws(ws) => {
                ws.send_bytes(Bytes::from_static(&[FRAME_AUTH_CHALLENGE]))
                    .await?;
            }
        }

        // 2) Read [FRAME_AUTH_CHALLENGE][32B nonce], skipping keepalive pongs.
        let nonce: [u8; 32] = timeout(SIGNAL_REPLY_TIMEOUT, async {
            loop {
                match self {
                    Self::Tcp(stream) => {
                        let tag = stream.read_u8().await?;
                        match tag {
                            FRAME_PONG => continue,
                            FRAME_AUTH_CHALLENGE => {
                                let mut n = [0u8; 32];
                                stream.read_exact(&mut n).await?;
                                return Ok(n);
                            }
                            other => bail!("signal_v2 unexpected auth challenge tag: {other:#x}"),
                        }
                    }
                    Self::Ws(ws) => {
                        let data = ws
                            .next()
                            .await
                            .ok_or_else(|| anyhow!("signal_v2 WSS closed during auth challenge"))??;
                        if data.is_empty() || data.as_ref() == b"pong" {
                            continue;
                        }
                        match data[0] {
                            FRAME_PONG => continue,
                            FRAME_AUTH_CHALLENGE => {
                                if data.len() != 33 {
                                    bail!("signal_v2 malformed auth challenge frame len={}", data.len());
                                }
                                let mut n = [0u8; 32];
                                n.copy_from_slice(&data[1..33]);
                                return Ok(n);
                            }
                            other => bail!("signal_v2 WSS unexpected auth challenge tag: {other:#x}"),
                        }
                    }
                }
            }
        })
        .await
        .map_err(|_| anyhow!("signal_v2 auth challenge timed out"))??;

        // 3) Sign (domain || id_len_le || id || nonce || pk) with local Ed25519 key.
        let sig_payload = build_register_sig_payload(id, &nonce, &pk.0);
        let sig = sign::sign_detached(&sig_payload, &sk);

        // 4) Send authenticated register frame (0x01 open, or 0x0b + 32B access_mac when Signal Key is configured).
        let access_mac = (!signal_secret.is_empty())
            .then(|| sign_signal_access_token(signal_secret, id, &nonce, &pk.0));
        let reg_tag = if access_mac.is_some() {
            FRAME_REGISTER_AUTH
        } else {
            FRAME_REGISTER
        };
        match self {
            Self::Tcp(stream) => {
                stream.write_u8(reg_tag).await?;
                stream.write_u16(id.len() as u16).await?;
                stream.write_all(id.as_bytes()).await?;
                stream.write_all(&pk.0).await?;
                stream.write_all(sig.as_ref()).await?;
                if let Some(mac) = access_mac {
                    stream.write_all(&mac).await?;
                }
            }
            Self::Ws(ws) => {
                let mut frame = Vec::with_capacity(3 + id.len() + 32 + 64 + if access_mac.is_some() { 32 } else { 0 });
                frame.push(reg_tag);
                frame.extend_from_slice(&(id.len() as u16).to_be_bytes());
                frame.extend_from_slice(id.as_bytes());
                frame.extend_from_slice(&pk.0);
                frame.extend_from_slice(sig.as_ref());
                if let Some(mac) = access_mac {
                    frame.extend_from_slice(&mac);
                }
                ws.send_bytes(Bytes::from(frame)).await?;
            }
        }

        // 5) Wait for explicit server confirmation (FRAME_REGISTER_OK / FRAME_REGISTER_ERR).
        timeout(SIGNAL_REPLY_TIMEOUT, async {
            loop {
                match self {
                    Self::Tcp(stream) => {
                        let tag = stream.read_u8().await?;
                        match tag {
                            FRAME_PONG => continue,
                            FRAME_REGISTER_OK => return Ok(()),
                            FRAME_REGISTER_ERR => bail!(
                                "signal_v2: server rejected registration for '{id}' (invalid Signal Key, ID owned by another key, or invalid signature)"
                            ),
                            other => bail!("signal_v2 unexpected register status tag: {other:#x}"),
                        }
                    }
                    Self::Ws(ws) => {
                        let data = ws
                            .next()
                            .await
                            .ok_or_else(|| anyhow!("signal_v2 WSS closed during register ack"))??;
                        if data.is_empty() || data.as_ref() == b"pong" {
                            continue;
                        }
                        match data[0] {
                            FRAME_PONG => continue,
                            FRAME_REGISTER_OK => return Ok(()),
                            FRAME_REGISTER_ERR => bail!(
                                "signal_v2: server rejected registration for '{id}' (ID owned by another key or invalid signature)"
                            ),
                            other => bail!("signal_v2 WSS unexpected register status tag: {other:#x}"),
                        }
                    }
                }
            }
        })
        .await
        .map_err(|_| anyhow!("signal_v2 register ack timed out"))??;

        Ok(())
    }

    async fn write_query_online(&mut self, ids: &[String]) -> ResultType<()> {
        let frame = encode_query_online_frame(ids);
        match self {
            Self::Tcp(stream) => {
                stream.write_all(&frame).await?;
                Ok(())
            }
            Self::Ws(ws) => ws.send_bytes(Bytes::from(frame)).await,
        }
    }

    async fn read_online_result(&mut self) -> ResultType<Vec<String>> {
        loop {
            match self {
                Self::Tcp(stream) => {
                    let tag = stream.read_u8().await?;
                    match tag {
                        FRAME_PONG => continue,
                        FRAME_ONLINE_RESULT => {
                            let count = stream.read_u16().await? as usize;
                            if count > MAX_QUERY_ONLINE_IDS {
                                bail!("signal_v2 invalid online result count: {count}");
                            }
                            let mut out = Vec::with_capacity(count);
                            for _ in 0..count {
                                let len = stream.read_u16().await? as usize;
                                if len == 0 || len > 64 {
                                    bail!("signal_v2 invalid online id length: {len}");
                                }
                                let mut buf = vec![0u8; len];
                                stream.read_exact(&mut buf).await?;
                                out.push(String::from_utf8(buf)?);
                            }
                            return Ok(out);
                        }
                        other => bail!("signal_v2 unexpected query response tag: {other:#x}"),
                    }
                }
                Self::Ws(ws) => {
                    let data = ws
                        .next()
                        .await
                        .ok_or_else(|| anyhow!("signal_v2 WSS closed"))??;
                    if data.is_empty() || data.as_ref() == b"pong" {
                        continue;
                    }
                    match data[0] {
                        FRAME_PONG => continue,
                        FRAME_ONLINE_RESULT => return decode_online_result_frame(&data),
                        other => bail!("signal_v2 WSS unexpected query response tag: {other:#x}"),
                    }
                }
            }
        }
    }

    async fn write_envelope(&mut self, env: &SignalEnvelope) -> ResultType<()> {
        let raw = env.encode().map_err(|e| anyhow!("signal_v2 encode: {e:?}"))?;
        match self {
            Self::Tcp(stream) => {
                stream.write_u8(FRAME_ENVELOPE).await?;
                stream.write_u32(raw.len() as u32).await?;
                stream.write_all(&raw).await?;
                Ok(())
            }
            Self::Ws(ws) => {
                let mut frame = Vec::with_capacity(5 + raw.len());
                frame.push(FRAME_ENVELOPE);
                frame.extend_from_slice(&(raw.len() as u32).to_be_bytes());
                frame.extend_from_slice(&raw);
                ws.send_bytes(Bytes::from(frame)).await
            }
        }
    }

    async fn read_envelope_or_offline(&mut self) -> ResultType<Option<SignalEnvelope>> {
        loop {
            match self {
                Self::Tcp(stream) => {
                    let tag = stream.read_u8().await?;
                    match tag {
                        FRAME_PONG => continue,
                        FRAME_ONLINE_RESULT => {
                            let count = stream.read_u16().await? as usize;
                            if count > MAX_QUERY_ONLINE_IDS {
                                bail!("signal_v2 invalid online result count: {count}");
                            }
                            for _ in 0..count {
                                let len = stream.read_u16().await? as usize;
                                if len == 0 || len > 64 {
                                    bail!("signal_v2 invalid online id length: {len}");
                                }
                                let mut buf = vec![0u8; len];
                                stream.read_exact(&mut buf).await?;
                            }
                            continue;
                        }
                        FRAME_ENVELOPE => {
                            let len = stream.read_u32().await? as usize;
                            if len == 0 || len > MAX_ENVELOPE_BYTES {
                                bail!("signal_v2 invalid envelope length: {len}");
                            }
                            let mut buf = vec![0u8; len];
                            stream.read_exact(&mut buf).await?;
                            let env = SignalEnvelope::decode(&buf)
                                .map_err(|e| anyhow!("signal_v2 decode: {e:?}"))?;
                            return Ok(Some(env));
                        }
                        FRAME_OFFLINE => {
                            let len = stream.read_u16().await? as usize;
                            let mut buf = vec![0u8; len];
                            stream.read_exact(&mut buf).await?;
                            return Ok(None);
                        }
                        other => bail!("signal_v2 unexpected frame tag: {other:#x}"),
                    }
                }
                Self::Ws(ws) => {
                    let data = ws
                        .next()
                        .await
                        .ok_or_else(|| anyhow!("signal_v2 WSS closed"))??;
                    if data.is_empty() || data.as_ref() == b"pong" {
                        continue;
                    }
                    match data[0] {
                        FRAME_PONG | FRAME_ONLINE_RESULT => continue,
                        FRAME_ENVELOPE => {
                            if data.len() < 5 {
                                bail!("signal_v2 WSS truncated envelope header");
                            }
                            let len =
                                u32::from_be_bytes([data[1], data[2], data[3], data[4]]) as usize;
                            if len == 0 || len > MAX_ENVELOPE_BYTES || 5 + len != data.len() {
                                bail!("signal_v2 WSS invalid envelope length: {len}");
                            }
                            let env = SignalEnvelope::decode(&data[5..])
                                .map_err(|e| anyhow!("signal_v2 decode: {e:?}"))?;
                            return Ok(Some(env));
                        }
                        FRAME_OFFLINE => return Ok(None),
                        other => bail!("signal_v2 WSS unexpected frame tag: {other:#x}"),
                    }
                }
            }
        }
    }
}

/// Encoded plaintext inside the E2E-encrypted `Solunar Signal v2` reply envelope.
///
/// `direct_endpoints` are encoded as comma-separated entries inside the `SVR2`
/// direct-candidate slot so it stays compact and backward-compatible.
#[derive(Clone, Debug, PartialEq, Eq)]
struct V2ReplyPayload {
    ticket: Option<RelayTicket>,
    direct_endpoints: Vec<String>,
}

impl V2ReplyPayload {
    fn encode(&self) -> ResultType<Vec<u8>> {
        let ticket_bytes = match &self.ticket {
            Some(t) => t
                .encode()
                .map_err(|e| anyhow!("RelayTicket encode: {e:?}"))?,
            None => Vec::new(),
        };
        let joined = self.direct_endpoints.join(",");
        let direct_bytes = joined.as_bytes();
        let mut out = Vec::with_capacity(4 + 2 + ticket_bytes.len() + 2 + direct_bytes.len());
        out.extend_from_slice(&V2_REPLY_PLAIN_MAGIC);
        out.extend_from_slice(&(ticket_bytes.len() as u16).to_le_bytes());
        out.extend_from_slice(&ticket_bytes);
        out.extend_from_slice(&(direct_bytes.len() as u16).to_le_bytes());
        out.extend_from_slice(direct_bytes);
        Ok(out)
    }

    fn decode(raw: &[u8]) -> ResultType<Self> {
        if raw.len() >= 6 && raw[0..4] == V2_REPLY_PLAIN_MAGIC {
            let mut cur = 4;
            let t_len = u16::from_le_bytes([raw[cur], raw[cur + 1]]) as usize;
            cur += 2;
            if cur + t_len + 2 > raw.len() {
                bail!("signal_v2: truncated V2ReplyPayload ticket");
            }
            let ticket = if t_len == 0 {
                None
            } else {
                Some(
                    RelayTicket::decode(&raw[cur..cur + t_len])
                        .map_err(|e| anyhow!("signal_v2 invalid RelayTicket: {e:?}"))?,
                )
            };
            cur += t_len;
            let d_len = u16::from_le_bytes([raw[cur], raw[cur + 1]]) as usize;
            cur += 2;
            if cur + d_len != raw.len() {
                bail!("signal_v2: invalid V2ReplyPayload direct_endpoints length");
            }
            let direct_endpoints = if d_len == 0 {
                Vec::new()
            } else {
                std::str::from_utf8(&raw[cur..cur + d_len])
                    .map_err(|_| anyhow!("signal_v2: direct_endpoints is not utf-8"))?
                    .split(',')
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(ToOwned::to_owned)
                    .collect()
            };
            return Ok(Self {
                ticket,
                direct_endpoints,
            });
        }
        // Backward compatibility with plain RelayTicket payloads.
        let ticket =
            RelayTicket::decode(raw).map_err(|e| anyhow!("signal_v2 invalid RelayTicket: {e:?}"))?;
        Ok(Self {
            ticket: Some(ticket),
            direct_endpoints: Vec::new(),
        })
    }
}

/// Extract `host:port` from a `ws://`, `wss://`, `tcp://`, or raw `host:port` string.
fn extract_host_port(addr: &str) -> String {
    let stripped = addr
        .strip_prefix("wss://")
        .or_else(|| addr.strip_prefix("ws://"))
        .or_else(|| addr.strip_prefix("tcp://"))
        .unwrap_or(addr);
    let host_port = stripped.split('/').next().unwrap_or(stripped);
    if host_port.contains(':') {
        host_port.to_owned()
    } else if addr.starts_with("wss://") {
        format!("{host_port}:443")
    } else if addr.starts_with("ws://") {
        format!("{host_port}:80")
    } else {
        host_port.to_owned()
    }
}

/// Discover the local interface IP used to reach `remote_addr` via the OS routing table.
/// Skips unspecified and Clash/Mihomo/Surge Fake-IP addresses (`198.18.0.0/15`).
fn discover_local_ip_for(remote_addr: &str) -> Option<IpAddr> {
    if !is_local_signal_addr(remote_addr) {
        if let Some(ip) = outbound_lan_ip() {
            return Some(ip);
        }
    }
    let target = extract_host_port(remote_addr);
    if let Ok(sock) = std::net::UdpSocket::bind("0.0.0.0:0") {
        if sock.connect(&target).is_ok() {
            if let Ok(addr) = sock.local_addr() {
                let ip = addr.ip();
                if !ip.is_unspecified() && !is_fake_tun_ip(ip) {
                    return Some(ip);
                }
            }
        }
    }
    outbound_lan_ip()
}

struct PreparedUdpPunch {
    primary: Arc<UdpSocket>,
    extras: Vec<Arc<UdpSocket>>,
    candidates: Vec<SocketAddr>,
    primary_v6: Option<Arc<UdpSocket>>,
    candidates_v6: Vec<SocketAddr>,
    port_symmetric: bool,
}

impl PreparedUdpPunch {
    fn all_candidates(&self) -> Vec<SocketAddr> {
        let mut out = Vec::with_capacity(self.candidates.len() + self.candidates_v6.len());
        for &addr in &self.candidates {
            push_unique_candidate(&mut out, addr);
        }
        for &addr in &self.candidates_v6 {
            push_unique_candidate(&mut out, addr);
        }
        out
    }
}

fn push_unique_candidate(out: &mut Vec<SocketAddr>, addr: SocketAddr) {
    let addr = normalize_socket_addr(addr);
    if addr.port() == 0 || addr.ip().is_unspecified() || is_fake_tun_ip(addr.ip()) {
        return;
    }
    if !out.contains(&addr) {
        out.push(addr);
    }
}

fn split_udp_v4_v6(addrs: &[SocketAddr]) -> (Vec<SocketAddr>, Vec<SocketAddr>) {
    let mut v4 = Vec::new();
    let mut v6 = Vec::new();
    for &raw_addr in addrs {
        let addr = normalize_socket_addr(raw_addr);
        if addr.port() == 0 || addr.ip().is_unspecified() || is_fake_tun_ip(addr.ip()) {
            continue;
        }
        if addr.is_ipv4() {
            if !v4.contains(&addr) {
                v4.push(addr);
            }
        } else if !v6.contains(&addr) {
            v6.push(addr);
        }
    }
    (v4, v6)
}

/// Lightweight background multi-egress STUN pre-warming for passive hosts.
/// Keeps `direct_p2p::note_egress` warm (10-min TTL, auto-invalidated on gateway/LAN
/// change) so multi-IP corporate/ISP NATs avoid cold-start probe blackholes.
async fn warm_egress_pool(signal_addr: String) {
    if is_local_signal_addr(&signal_addr) {
        return;
    }
    warm_gateway();
    let sockets = spawn_birthday_sockets(EGRESS_WARM_SOCKETS).await;
    if sockets.is_empty() {
        return;
    }
    let stun_servers = resolve_stun_servers_bypass_fake_ip(DEFAULT_PUBLIC_STUN_SERVERS).await;
    if stun_servers.is_empty() {
        return;
    }
    let probe_results = join_all(sockets.iter().map(|sock| {
        let servers = &stun_servers;
        async move { probe_socket_reflexive_addrs(sock, servers, STUN_PROBE_TIMEOUT).await }
    }))
    .await;
    let mut public_ips = Vec::new();
    for addrs in probe_results {
        for addr in addrs {
            note_egress(addr.ip(), addr.port());
            if !is_lan_ip(addr.ip()) && !public_ips.contains(&addr.ip()) {
                public_ips.push(addr.ip());
            }
        }
    }
    if !public_ips.is_empty() {
        log::info!(
            "signal_v2: background multi-egress STUN warm discovered {} public IP(s): {:?} (egress_varies={})",
            public_ips.len(),
            public_ips,
            egress_varies()
        );
    }
}

/// Bind primary IPv4 (+ optional global IPv6) UDP sockets and multi-egress sample
/// sockets, run Fake-IP-proof multi-server STUN + UPnP/NAT-PMP/PCP advertisement,
/// and return all deduplicated LAN + public reflexive/pool + IPv6 candidates.
async fn prepare_direct_udp_punch(
    signal_addr: &str,
    local_ip: Option<IpAddr>,
    role: &'static str,
) -> Option<PreparedUdpPunch> {
    let mut primary = match UdpSocket::bind("0.0.0.0:0").await {
        Ok(sock) => {
            match require_udp_physical_nic(&sock) {
                Ok(Some(nic)) => {
                    log::info!("signal_v2: bound {role} direct UDP/KCP to physical NIC {nic}");
                }
                Ok(None) => {}
                Err(err) => {
                    log::warn!("signal_v2: {role} {err}");
                    return None;
                }
            }
            Arc::new(sock)
        }
        Err(err) => {
            log::warn!("signal_v2: failed to bind {role} direct UDP/KCP socket: {err}");
            return None;
        }
    };
    let mut local_port = primary.local_addr().ok()?.port();
    let mut candidates = Vec::new();
    if let Some(ip) = local_ip {
        if ip.is_ipv4() {
            push_unique_candidate(&mut candidates, SocketAddr::new(ip, local_port));
        }
    }
    for lan in our_direct_info(local_port).lan {
        push_unique_candidate(&mut candidates, lan);
    }

    let mut primary_v6 = None;
    let mut candidates_v6 = Vec::new();
    let mut extras = Vec::new();
    let mut port_symmetric = false;
    if !is_local_signal_addr(signal_addr) {
        let global_v6 = local_global_ipv6_addrs();
        if !global_v6.is_empty() {
            match UdpSocket::bind("[::]:0").await {
                Ok(sock_v6) => {
                    let v6_ok = match require_udp_physical_nic(&sock_v6) {
                        Ok(Some(nic)) => {
                            log::info!("signal_v2: bound {role} direct IPv6 UDP/KCP to physical NIC {nic}");
                            true
                        }
                        Ok(None) => true,
                        Err(err) => {
                            log::warn!("signal_v2: {role} IPv6 {err}");
                            false
                        }
                    };
                    if !v6_ok {
                        // Skip IPv6 direct candidate rather than leaking over TUN.
                    } else
                    if let Ok(v6_local) = sock_v6.local_addr() {
                        let v6_port = v6_local.port();
                        for ip in global_v6 {
                            push_unique_candidate(
                                &mut candidates_v6,
                                SocketAddr::new(IpAddr::V6(ip), v6_port),
                            );
                        }
                        if !candidates_v6.is_empty() {
                            primary_v6 = Some(Arc::new(sock_v6));
                        }
                    }
                }
                Err(err) => {
                    log::debug!("signal_v2: failed to bind {role} direct IPv6 UDP socket: {err}");
                }
            }
        }

        extras = spawn_birthday_sockets(STUN_SAMPLE_EXTRA_SOCKETS).await;
        let stun_servers = resolve_stun_servers_bypass_fake_ip(DEFAULT_PUBLIC_STUN_SERVERS).await;
        let all_sockets: Vec<Arc<UdpSocket>> = std::iter::once(primary.clone())
            .chain(extras.iter().cloned())
            .collect();
        // Stagger extra sampling sockets slightly (15ms * idx) so CGNAT/router UDP
        // burst limiters never drop the primary socket's STUN probe.
        let probe_results = join_all(all_sockets.iter().enumerate().map(|(idx, sock)| {
            let servers = &stun_servers;
            async move {
                if idx > 0 {
                    tokio::time::sleep(Duration::from_millis((idx as u64) * 15)).await;
                }
                probe_socket_reflexive_addrs(sock, servers, STUN_PROBE_TIMEOUT).await
            }
        }))
        .await;

        let mut primary_ports = HashSet::new();
        let mut public_ips = Vec::new();
        let mut primary_mapped_port = 0u16;
        let mut fallback_extra: Option<(usize, Vec<SocketAddr>)> = None;
        for (idx, addrs) in probe_results.into_iter().enumerate() {
            for &addr in &addrs {
                note_egress(addr.ip(), addr.port());
                if !is_lan_ip(addr.ip()) && !public_ips.contains(&addr.ip()) {
                    public_ips.push(addr.ip());
                }
                if idx == 0 {
                    if primary_mapped_port == 0 {
                        primary_mapped_port = addr.port();
                    }
                    primary_ports.insert(addr.port());
                    push_unique_candidate(&mut candidates, addr);
                }
            }
            if idx > 0 && fallback_extra.is_none() && addrs.iter().any(|a| !is_lan_ip(a.ip()) && a.port() > 0) {
                fallback_extra = Some((idx - 1, addrs));
            }
        }
        // If primary lost its STUN replies under CGNAT jitter while an extra socket
        // succeeded, promote that working extra socket to primary so we never advertise port=0.
        if primary_mapped_port == 0 {
            if let Some((extra_idx, addrs)) = fallback_extra {
                if extra_idx < extras.len() {
                    std::mem::swap(&mut primary, &mut extras[extra_idx]);
                    if let Ok(a) = primary.local_addr() {
                        local_port = a.port();
                    }
                    for addr in addrs {
                        if primary_mapped_port == 0 && !is_lan_ip(addr.ip()) {
                            primary_mapped_port = addr.port();
                        }
                        primary_ports.insert(addr.port());
                        push_unique_candidate(&mut candidates, addr);
                    }
                    log::info!(
                        "signal_v2: {role} promoted extra UDP socket #{extra_idx} to primary after STUN recovery (mapped_port={primary_mapped_port})"
                    );
                }
            }
        }
        port_symmetric = primary_ports.len() > 1;

        let adv = advertise_udp(&primary, primary_mapped_port, Duration::from_millis(350)).await;
        if adv.local_symmetric {
            port_symmetric = true;
        }
        if adv.upnp_port > 0 {
            let upnp_port = adv.upnp_port as u16;
            for &ip in &public_ips {
                push_unique_candidate(&mut candidates, SocketAddr::new(ip, upnp_port));
            }
        }

        let preserved_port = if primary_mapped_port > 0 {
            primary_mapped_port
        } else {
            local_port
        };
        for egress in our_direct_info(preserved_port).egress {
            push_unique_candidate(&mut candidates, egress);
        }

        // Only spawn Birthday-Paradox extra sockets for truly port-symmetric NATs.
        // Multi-egress cone NATs (egress_varies=true, port_symmetric=false) preserve ports
        // across egresses and do not need 32 sockets (which causes ~1600 pkt/s UDP floods
        // that can trigger firewall/CGNAT rate-limiting right before KCP handshake).
        if port_symmetric {
            let more = spawn_birthday_sockets(HARD_NAT_EXTRA_BIRTHDAY_SOCKETS).await;
            extras.extend(more);
        }

        log::info!(
            "signal_v2: {role} direct UDP candidates v4={candidates:?} v6={candidates_v6:?} (egress_varies={}, port_symmetric={port_symmetric}, sockets={})",
            egress_varies(),
            1 + extras.len() + usize::from(primary_v6.is_some())
        );
    }

    Some(PreparedUdpPunch {
        primary,
        extras,
        candidates,
        primary_v6,
        candidates_v6,
        port_symmetric,
    })
}

/// Build an IPv4 `PunchPlan` from peer UDP candidates, wiring LAN head-start,
/// multi-egress exact targets, extra birthday sockets, and bounded birthday spray.
fn build_signal_v2_punch_plan(
    peer_candidates: &[SocketAddr],
    port_symmetric: bool,
    extras: Vec<Arc<UdpSocket>>,
) -> Option<PunchPlan> {
    let v4_candidates: Vec<SocketAddr> = peer_candidates
        .iter()
        .copied()
        .filter(|a| a.is_ipv4())
        .collect();
    if v4_candidates.is_empty() {
        return None;
    }
    let primary_peer = v4_candidates
        .iter()
        .copied()
        .find(|a| !is_lan_ip(a.ip()) && !a.ip().is_loopback())
        .unwrap_or(v4_candidates[0]);
    let mut plan = PunchPlan::v4(
        primary_peer,
        0,
        PortHint::plain(primary_peer.port()),
        !port_symmetric,
    )
    .with_peer_targets(v4_candidates.clone())
    .with_extras(extras);

    let public_ip_count = v4_candidates
        .iter()
        .map(|a| a.ip())
        .filter(|ip| !is_lan_ip(*ip) && !ip.is_loopback())
        .collect::<HashSet<_>>()
        .len();
    if !port_symmetric && public_ip_count > 1 {
        plan = plan.with_birthday_spray(16);
    }
    Some(plan)
}

/// Build an IPv6 `PunchPlan` from peer global/loopback IPv6 UDP candidates.
/// Global IPv6 has no NAT port remapping, so exact target punching is sufficient.
fn build_signal_v2_punch_plan_v6(peer_candidates: &[SocketAddr]) -> Option<PunchPlan> {
    let mut exact = Vec::new();
    let mut lan = Vec::new();
    for &addr in peer_candidates {
        if !addr.is_ipv6() || addr.port() == 0 {
            continue;
        }
        if is_lan_ip(addr.ip()) || addr.ip().is_loopback() {
            if !lan.contains(&addr) {
                lan.push(addr);
            }
        } else if !exact.contains(&addr) {
            exact.push(addr);
        }
    }
    if exact.is_empty() && lan.is_empty() {
        return None;
    }
    let advertised_port = exact
        .first()
        .or_else(|| lan.first())
        .map(|a| a.port())
        .unwrap_or(0);
    Some(PunchPlan {
        exact,
        predicted: Vec::new(),
        lan,
        advertised_port,
        upnp_port: 0,
        extras: Vec::new(),
    })
}

fn encode_path_challenge_packet(path_id: u32, nonce: [u8; 16], ts_us: u32, target_len: usize) -> Vec<u8> {
    let hdr = SlnpHeader {
        pkt_type: PKT_PATH_CHALLENGE,
        lane_id: LANE_PRIMARY,
        flags: 0,
        seq: 0,
        msg_id: 0,
        frag_idx: 0,
        frag_cnt: 0,
        ts_us,
    };
    let payload = PathChallenge { path_id, nonce }.encode(target_len);
    hdr.encode_with_payload(&payload)
}

fn encode_path_response_packet(path_id: u32, nonce: [u8; 16], ts_us: u32) -> Vec<u8> {
    let hdr = SlnpHeader {
        pkt_type: PKT_PATH_RESPONSE,
        lane_id: LANE_PRIMARY,
        flags: 0,
        seq: 0,
        msg_id: 0,
        frag_idx: 0,
        frag_cnt: 0,
        ts_us,
    };
    let payload = PathChallenge { path_id, nonce }.encode(20);
    hdr.encode_with_payload(&payload)
}

fn spawn_host_direct_probe_responder(sock: UdpSocket, peer_id: String) {
    tokio::spawn(async move {
        let mut buf = [0u8; 1500];
        let deadline = Instant::now() + DIRECT_RESPONDER_TTL;
        let mut answered = 0usize;
        while answered < DIRECT_RESPONDER_MAX_PROBES {
            let Some(remaining) = deadline.checked_duration_since(Instant::now()) else {
                break;
            };
            let Ok(Ok((n, src))) = timeout(remaining, sock.recv_from(&mut buf)).await else {
                break;
            };
            let Some((hdr, payload)) = SlnpHeader::decode(&buf[..n]) else {
                continue;
            };
            if hdr.pkt_type != PKT_PATH_CHALLENGE {
                continue;
            }
            let Some(ch) = PathChallenge::decode(payload) else {
                continue;
            };
            let resp = encode_path_response_packet(ch.path_id, ch.nonce, hdr.ts_us);
            if sock.send_to(&resp, src).await.is_ok() {
                answered += 1;
                log::info!(
                    "signal_v2: mbb answered {}B PKT_PATH_CHALLENGE #{} from {} (peer={})",
                    payload.len(),
                    answered,
                    src,
                    peer_id
                );
            }
        }
    });
}

fn spawn_controller_mbb_probe(
    peer_id: String,
    direct_endpoints: Vec<String>,
    relay_rtt_ms: Option<u32>,
) {
    tokio::spawn(async move {
        for direct_endpoint in direct_endpoints {
            let Ok(target): Result<SocketAddr, _> = direct_endpoint.parse() else {
                log::warn!("signal_v2: mbb invalid direct candidate '{direct_endpoint}'");
                continue;
            };
            let Ok(sock) = UdpSocket::bind("0.0.0.0:0").await else {
                log::warn!("signal_v2: mbb failed to bind UDP probe socket");
                return;
            };
            if !is_fake_tun_ip(target.ip()) {
                match require_udp_physical_nic(&sock) {
                    Ok(Some(nic)) => {
                        log::info!("signal_v2: mbb bound controller probe UDP to physical NIC {nic}");
                    }
                    Ok(None) => {}
                    Err(err) => {
                        log::warn!("signal_v2: mbb controller {err}");
                        continue;
                    }
                }
            }
            let mut nonce = [0u8; 16];
            randombytes::randombytes_into(&mut nonce);

            let mut pm = PathManager::new_with_relay(1, relay_rtt_ms);
            pm.start_direct_probe(DIRECT_PROBE_PATH_ID, target.ip(), nonce);

            let mut buf = [0u8; 1500];
            let mut promoted = false;
            for attempt in 1..=PathManager::DEFAULT_REQUIRED_ACKS {
                let sent_at = Instant::now();
                let ts_us = sent_at.elapsed().as_micros() as u32;
                let pkt = encode_path_challenge_packet(
                    DIRECT_PROBE_PATH_ID,
                    nonce,
                    ts_us,
                    PATH_PROBE_MTU_PAYLOAD,
                );
                if let Err(err) = sock.send_to(&pkt, target).await {
                    log::warn!("signal_v2: mbb probe #{attempt} send failed to {target}: {err}");
                    break;
                }
                match timeout(DIRECT_PROBE_TIMEOUT, sock.recv_from(&mut buf)).await {
                    Ok(Ok((n, _from))) => {
                        let rtt_ms = sent_at.elapsed().as_millis().max(1) as u32;
                        let Some((hdr, payload)) = SlnpHeader::decode(&buf[..n]) else {
                            log::warn!("signal_v2: mbb probe #{attempt} invalid SLNP response");
                            break;
                        };
                        if hdr.pkt_type != PKT_PATH_RESPONSE {
                            continue;
                        }
                        let Some(ch) = PathChallenge::decode(payload) else {
                            continue;
                        };
                        let dec = pm.on_path_response(ch.path_id, ch.nonce, rtt_ms);
                        log::info!(
                            "signal_v2: mbb {}B UDP probe #{attempt} ok peer={} target={} rtt={}ms decision={:?}",
                            PATH_PROBE_MTU_PAYLOAD,
                            peer_id,
                            target,
                            rtt_ms,
                            dec
                        );
                        if let PathDecision::PromoteToDirect {
                            path_id,
                            peer_ip,
                            rtt_ms,
                        } = dec
                        {
                            log::info!(
                                "signal_v2: mbb PathManager promoted path={} direct={}:{} rtt={}ms (make-before-break ready)",
                                path_id,
                                peer_ip,
                                target.port(),
                                rtt_ms
                            );
                            promoted = true;
                        }
                    }
                    Ok(Err(err)) => {
                        log::warn!("signal_v2: mbb probe #{attempt} recv error from {target}: {err}");
                        break;
                    }
                    Err(_) => {
                        log::info!(
                            "signal_v2: mbb probe #{attempt} timed out for {} (trying next candidate / staying on Solunar Relay v2)",
                            target
                        );
                        break;
                    }
                }
            }
            if promoted {
                return;
            }
        }
    });
}

fn build_reply_signature_payload(
    from_id: &str,
    host_id: &str,
    msg_id: u64,
    ctrl_ephem_pk: &[u8],
    host_ephem_pk: &[u8],
    ciphertext: &[u8],
) -> Vec<u8> {
    let mut out = Vec::with_capacity(
        REPLY_SIG_DOMAIN.len()
            + 2 + from_id.len()
            + 2 + host_id.len()
            + 8
            + ctrl_ephem_pk.len()
            + host_ephem_pk.len()
            + 4 + ciphertext.len(),
    );
    out.extend_from_slice(REPLY_SIG_DOMAIN);
    out.extend_from_slice(&(from_id.len() as u16).to_le_bytes());
    out.extend_from_slice(from_id.as_bytes());
    out.extend_from_slice(&(host_id.len() as u16).to_le_bytes());
    out.extend_from_slice(host_id.as_bytes());
    out.extend_from_slice(&msg_id.to_le_bytes());
    out.extend_from_slice(ctrl_ephem_pk);
    out.extend_from_slice(host_ephem_pk);
    out.extend_from_slice(&(ciphertext.len() as u32).to_le_bytes());
    out.extend_from_slice(ciphertext);
    out
}

/// Crypto-agile controller ephemeral KEM state for `Solunar Signal v2`.
///
/// Defaults to `SuiteId::X25519MlKem768` (NIST FIPS 203 hybrid PQ) and leaves explicit
/// dispatch slots for planned NIST FIPS 207 (`HQC-KEM`) without changing wire framing
/// or server/Worker code.
enum ControllerSignalKem {
    /// Hybrid X25519 + ML-KEM-768 (NIST FIPS 203).
    X25519MlKem768(PqcClientHandshake),
    /// Classical X25519 compatibility mode.
    X25519 {
        pk: box_::PublicKey,
        sk: box_::SecretKey,
    },
}

impl ControllerSignalKem {
    fn new_default() -> ResultType<Self> {
        match DEFAULT_SIGNAL_SUITE {
            SuiteId::X25519MlKem768 => {
                let hs = PqcClientHandshake::new()
                    .map_err(|_| anyhow!("signal_v2: FIPS 203 ML-KEM-768 keygen failed"))?;
                Ok(Self::X25519MlKem768(hs))
            }
            SuiteId::X25519 => Ok(Self::new_classical()),
            other => bail!("signal_v2: default suite {:?} is not yet active", other),
        }
    }

    fn new_classical() -> Self {
        let (pk, sk) = box_::gen_keypair();
        Self::X25519 { pk, sk }
    }

    fn suite_id(&self) -> SuiteId {
        match self {
            Self::X25519MlKem768(_) => SuiteId::X25519MlKem768,
            Self::X25519 { .. } => SuiteId::X25519,
        }
    }

    fn request_kem_blob(&self) -> Vec<u8> {
        match self {
            Self::X25519MlKem768(hs) => hs.client_hello().to_vec(),
            Self::X25519 { pk, .. } => pk.0.to_vec(),
        }
    }
}

/// Domain-separated transcript signed by the host for crypto-agile suites
/// (FIPS 203 `X25519MlKem768` today; planned FIPS 207 `HQC-KEM` tomorrow).
/// Binds `suite_id`, peer IDs, `msg_id`, both KEM blobs, and ciphertext to prevent
/// suite downgrade or relay-ticket tampering.
fn build_agile_reply_signature_payload(
    suite_id: SuiteId,
    from_id: &str,
    host_id: &str,
    msg_id: u64,
    req_kem_blob: &[u8],
    resp_kem_blob: &[u8],
    ciphertext: &[u8],
) -> Vec<u8> {
    let mut out = Vec::with_capacity(
        REPLY_SIG_DOMAIN_AGILE.len()
            + 1
            + 2 + from_id.len()
            + 2 + host_id.len()
            + 8
            + 4 + req_kem_blob.len()
            + 4 + resp_kem_blob.len()
            + 4 + ciphertext.len(),
    );
    out.extend_from_slice(REPLY_SIG_DOMAIN_AGILE);
    out.push(suite_id as u8);
    out.extend_from_slice(&(from_id.len() as u16).to_le_bytes());
    out.extend_from_slice(from_id.as_bytes());
    out.extend_from_slice(&(host_id.len() as u16).to_le_bytes());
    out.extend_from_slice(host_id.as_bytes());
    out.extend_from_slice(&msg_id.to_le_bytes());
    out.extend_from_slice(&(req_kem_blob.len() as u32).to_le_bytes());
    out.extend_from_slice(req_kem_blob);
    out.extend_from_slice(&(resp_kem_blob.len() as u32).to_le_bytes());
    out.extend_from_slice(resp_kem_blob);
    out.extend_from_slice(&(ciphertext.len() as u32).to_le_bytes());
    out.extend_from_slice(ciphertext);
    out
}

/// Crypto-agile host reply sealer supporting FIPS 203 (`X25519 + ML-KEM-768` + AES-256-GCM),
/// classical `X25519` fallback, and reserved FIPS 207 (`HQC-KEM`) slots.
fn seal_host_reply_for_suite(
    suite_id: SuiteId,
    req_from_id: &str,
    host_id: &str,
    req_msg_id: u64,
    req_kem_blob: &[u8],
    host_sk: &sign::SecretKey,
    host_pk: &sign::PublicKey,
    reply_payload: &V2ReplyPayload,
) -> ResultType<(Vec<u8>, Vec<u8>)> {
    match suite_id {
        SuiteId::X25519MlKem768 => {
            let (server_hello, km) = PqcServerHandshake::respond(req_kem_blob).map_err(|_| {
                anyhow!(
                    "signal_v2: invalid FIPS 203 X25519+ML-KEM-768 client hello (len={})",
                    req_kem_blob.len()
                )
            })?;
            let plain_bytes = reply_payload.encode()?;
            let cipher = km.cipher_for(Direction::ServerToClient);
            let ciphertext = cipher
                .seal(0, req_msg_id, suite_id as u8, &plain_bytes)
                .map_err(|_| anyhow!("signal_v2: FIPS 203 AES-256-GCM seal failed"))?;

            let transcript = build_agile_reply_signature_payload(
                suite_id,
                req_from_id,
                host_id,
                req_msg_id,
                req_kem_blob,
                &server_hello,
                &ciphertext,
            );
            let sig = sign::sign_detached(&transcript, host_sk);

            let mut kem_blob = Vec::with_capacity(
                REPLY_KEM_MAGIC.len() + server_hello.len() + sign::PUBLICKEYBYTES + sign::SIGNATUREBYTES,
            );
            kem_blob.extend_from_slice(&REPLY_KEM_MAGIC);
            kem_blob.extend_from_slice(&server_hello);
            kem_blob.extend_from_slice(&host_pk.0);
            kem_blob.extend_from_slice(&sig.to_bytes());
            Ok((kem_blob, ciphertext))
        }
        SuiteId::X25519 => seal_host_reply(
            req_from_id,
            host_id,
            req_msg_id,
            req_kem_blob,
            host_sk,
            host_pk,
            reply_payload,
        ),
        SuiteId::X25519HqcReserved | SuiteId::MlKem768HqcReserved => {
            bail!(
                "signal_v2: suite {:?} (NIST FIPS 207 HQC-KEM) is reserved for future activation",
                suite_id
            )
        }
    }
}

/// Crypto-agile controller reply opener matching `seal_host_reply_for_suite`.
fn open_host_reply_for_suite(
    req_from_id: &str,
    expected_host_id: &str,
    req_msg_id: u64,
    ctrl_kem: &ControllerSignalKem,
    reply: &SignalEnvelope,
) -> ResultType<(V2ReplyPayload, sign::PublicKey)> {
    if reply.from_id != expected_host_id || reply.to_id != req_from_id {
        bail!(
            "signal_v2: reply routing mismatch (from={}, to={})",
            reply.from_id,
            reply.to_id
        );
    }
    if reply.suite_id != ctrl_kem.suite_id() {
        bail!(
            "signal_v2: reply suite mismatch (requested {:?}, got {:?})",
            ctrl_kem.suite_id(),
            reply.suite_id
        );
    }
    match (ctrl_kem, reply.suite_id) {
        (ControllerSignalKem::X25519MlKem768(cli), SuiteId::X25519MlKem768) => {
            let expected_len = REPLY_KEM_MAGIC.len()
                + PQC_SERVER_HELLO_MLKEM768_LEN
                + sign::PUBLICKEYBYTES
                + sign::SIGNATUREBYTES;
            if !reply.kem_blob.starts_with(&REPLY_KEM_MAGIC) || reply.kem_blob.len() != expected_len {
                bail!(
                    "signal_v2: invalid FIPS 203 reply kem_blob (len={}, expected {})",
                    reply.kem_blob.len(),
                    expected_len
                );
            }
            let sh_start = REPLY_KEM_MAGIC.len();
            let sh_end = sh_start + PQC_SERVER_HELLO_MLKEM768_LEN;
            let pk_end = sh_end + sign::PUBLICKEYBYTES;
            let server_hello = &reply.kem_blob[sh_start..sh_end];
            let host_sign_pk = sign::PublicKey::from_slice(&reply.kem_blob[sh_end..pk_end])
                .ok_or_else(|| anyhow!("signal_v2: invalid host signing key"))?;
            let sig = sign::Signature::from_bytes(&reply.kem_blob[pk_end..])
                .map_err(|_| anyhow!("signal_v2: invalid host signature"))?;

            let transcript = build_agile_reply_signature_payload(
                SuiteId::X25519MlKem768,
                req_from_id,
                expected_host_id,
                req_msg_id,
                cli.client_hello(),
                server_hello,
                &reply.ciphertext,
            );
            if !sign::verify_detached(&sig, &transcript, &host_sign_pk) {
                bail!("signal_v2: host reply signature verification failed");
            }
            let km = cli
                .finish(server_hello)
                .map_err(|_| anyhow!("signal_v2: FIPS 203 ML-KEM-768 decapsulation failed"))?;
            let cipher = km.cipher_for(Direction::ServerToClient);
            let plain = cipher
                .open(0, req_msg_id, reply.suite_id as u8, &reply.ciphertext)
                .map_err(|_| anyhow!("signal_v2: FIPS 203 AES-256-GCM decrypt failed"))?;
            let decoded = V2ReplyPayload::decode(&plain)?;
            Ok((decoded, host_sign_pk))
        }
        (ControllerSignalKem::X25519 { pk, sk }, SuiteId::X25519) => {
            open_host_reply(req_from_id, expected_host_id, req_msg_id, pk, sk, reply)
        }
        (_, SuiteId::X25519HqcReserved | SuiteId::MlKem768HqcReserved) => {
            bail!(
                "signal_v2: suite {:?} (NIST FIPS 207 HQC-KEM) is reserved for future activation",
                reply.suite_id
            )
        }
        _ => bail!(
            "signal_v2: reply suite mismatch (requested {:?}, got {:?})",
            ctrl_kem.suite_id(),
            reply.suite_id
        ),
    }
}

/// Encrypt a `V2ReplyPayload` (`RelayTicket` + direct UDP candidates) to the
/// controller's ephemeral Curve25519 key and sign the transcript with Ed25519.
fn seal_host_reply(
    req_from_id: &str,
    host_id: &str,
    req_msg_id: u64,
    req_kem_blob: &[u8],
    host_sk: &sign::SecretKey,
    host_pk: &sign::PublicKey,
    reply_payload: &V2ReplyPayload,
) -> ResultType<(Vec<u8>, Vec<u8>)> {
    let ctrl_ephem_pk = box_::PublicKey::from_slice(req_kem_blob).ok_or_else(|| {
        anyhow!(
            "signal_v2: invalid controller ephemeral key length ({})",
            req_kem_blob.len()
        )
    })?;
    let (host_ephem_pk, host_ephem_sk) = box_::gen_keypair();
    let nonce = box_::gen_nonce();
    let plain_bytes = reply_payload.encode()?;
    let sealed = box_::seal(&plain_bytes, &nonce, &ctrl_ephem_pk, &host_ephem_sk);

    let mut ciphertext = Vec::with_capacity(box_::NONCEBYTES + sealed.len());
    ciphertext.extend_from_slice(&nonce.0);
    ciphertext.extend_from_slice(&sealed);

    let payload = build_reply_signature_payload(
        req_from_id,
        host_id,
        req_msg_id,
        &ctrl_ephem_pk.0,
        &host_ephem_pk.0,
        &ciphertext,
    );
    let sig = sign::sign_detached(&payload, host_sk);

    let mut kem_blob = Vec::with_capacity(REPLY_KEM_BLOB_LEN);
    kem_blob.extend_from_slice(&host_ephem_pk.0);
    kem_blob.extend_from_slice(&host_pk.0);
    kem_blob.extend_from_slice(&sig.to_bytes());
    Ok((kem_blob, ciphertext))
}

/// Verify the host's Ed25519 signature over the `Solunar Signal v2` reply transcript
/// and decrypt the `V2ReplyPayload` with the controller's ephemeral secret key.
fn open_host_reply(
    req_from_id: &str,
    expected_host_id: &str,
    req_msg_id: u64,
    ctrl_ephem_pk: &box_::PublicKey,
    ctrl_ephem_sk: &box_::SecretKey,
    reply: &SignalEnvelope,
) -> ResultType<(V2ReplyPayload, sign::PublicKey)> {
    if reply.from_id != expected_host_id || reply.to_id != req_from_id {
        bail!(
            "signal_v2: reply routing mismatch (from={}, to={})",
            reply.from_id,
            reply.to_id
        );
    }
    if reply.kem_blob.len() != REPLY_KEM_BLOB_LEN {
        bail!(
            "signal_v2: invalid reply kem_blob length ({}, expected {})",
            reply.kem_blob.len(),
            REPLY_KEM_BLOB_LEN
        );
    }
    let pk_end = box_::PUBLICKEYBYTES;
    let sign_end = pk_end + sign::PUBLICKEYBYTES;
    let host_ephem_pk = box_::PublicKey::from_slice(&reply.kem_blob[..pk_end])
        .ok_or_else(|| anyhow!("signal_v2: invalid host ephemeral key"))?;
    let host_sign_pk = sign::PublicKey::from_slice(&reply.kem_blob[pk_end..sign_end])
        .ok_or_else(|| anyhow!("signal_v2: invalid host signing key"))?;
    let sig = sign::Signature::from_bytes(&reply.kem_blob[sign_end..])
        .map_err(|_| anyhow!("signal_v2: invalid host signature"))?;

    let payload = build_reply_signature_payload(
        req_from_id,
        expected_host_id,
        req_msg_id,
        &ctrl_ephem_pk.0,
        &host_ephem_pk.0,
        &reply.ciphertext,
    );
    if !sign::verify_detached(&sig, &payload, &host_sign_pk) {
        bail!("signal_v2: host reply signature verification failed");
    }
    if reply.ciphertext.len() <= box_::NONCEBYTES {
        bail!("signal_v2: reply ciphertext too short");
    }
    let nonce = box_::Nonce::from_slice(&reply.ciphertext[..box_::NONCEBYTES])
        .ok_or_else(|| anyhow!("signal_v2: invalid nonce"))?;
    let plain = box_::open(
        &reply.ciphertext[box_::NONCEBYTES..],
        &nonce,
        &host_ephem_pk,
        ctrl_ephem_sk,
    )
    .map_err(|_| anyhow!("signal_v2: failed to decrypt RelayTicket"))?;
    let decoded = V2ReplyPayload::decode(&plain)?;
    Ok((decoded, host_sign_pk))
}

/// Complete the standard `SignedId` -> `PublicKey` stream-key handshake on the
/// `Solunar Relay v2` stream so both endpoints run encrypted and `conn.is_secured()` is true.
async fn complete_secure_handshake(
    peer_id: &str,
    host_sign_pk: &sign::PublicKey,
    conn: &mut Stream,
) -> ResultType<()> {
    let bytes = timeout(SIGNAL_REPLY_TIMEOUT, conn.next())
        .await
        .context("signal_v2: SignedId read timeout")?
        .ok_or_else(|| anyhow!("signal_v2: stream closed before SignedId"))??;
    let msg_in = Message::parse_from_bytes(&bytes)
        .context("signal_v2: invalid SignedId protobuf frame")?;
    let Some(message::Union::SignedId(si)) = msg_in.union else {
        bail!("signal_v2: expected SignedId from host");
    };
    let (id, their_pk_b, _signed_fp, kx_version) = decode_id_pk_dtls(&si.id, host_sign_pk)
        .map_err(|_| anyhow!("signal_v2: SignedId verification failed"))?;
    if id != peer_id {
        bail!("signal_v2: SignedId peer mismatch (got {id}, expected {peer_id})");
    }
    let (asymmetric_value, symmetric_value, key) = create_symmetric_key_msg(their_pk_b);
    let picked = kx_version_for(kx_version);
    let mut msg_out = Message::new();
    msg_out.set_public_key(PublicKey {
        asymmetric_value: asymmetric_value.clone(),
        symmetric_value,
        kx_version: picked,
        ..Default::default()
    });
    timeout(SIGNAL_CONNECT_TIMEOUT, conn.send(&msg_out))
        .await
        .context("signal_v2: PublicKey send timeout")??;
    conn.set_negotiated_key(
        key,
        true,
        &KxTranscript {
            initiator_pk: &asymmetric_value,
            responder_pk: &their_pk_b,
            advertised: kx_version,
            picked,
        },
    )?;
    Ok(())
}

fn now_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0)
}

const RELAY_ERR_PREFIX: &str = "relay_err:";
const CTRL_RELAY_HINT_PREFIX: &str = "relay_hint=";

fn extract_relay_err_marker(endpoints: &[String]) -> Option<String> {
    endpoints
        .iter()
        .find_map(|ep| ep.strip_prefix(RELAY_ERR_PREFIX))
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_owned)
}

fn encode_ctrl_relay_hint(cfg: &SignalV2Config, peer: &str) -> Option<String> {
    if !cfg.has_relay_auth() {
        return None;
    }
    let exp_ms = now_ms() + RELAY_TOKEN_TTL_MS;
    let tok = sign_relay_token(&cfg.relay_secret, peer, exp_ms);
    let ticket = RelayTicket {
        endpoint: if cfg.relay_addr.contains("://") {
            cfg.relay_addr.clone()
        } else {
            format!("tcp://{}", cfg.relay_addr)
        },
        expires_at_ms: exp_ms,
        token: tok.to_vec(),
    };
    let raw = ticket.encode().ok()?;
    Some(format!("{CTRL_RELAY_HINT_PREFIX}{}", crate::encode64(raw)))
}

fn parse_ctrl_relay_hint(raw: &[u8]) -> Option<RelayTicket> {
    let s = std::str::from_utf8(raw).ok()?;
    for part in s.split(',') {
        let t = part.trim();
        if let Some(b64) = t.strip_prefix(CTRL_RELAY_HINT_PREFIX) {
            let bytes = crate::decode64(b64.trim()).ok()?;
            let ticket = RelayTicket::decode(&bytes).ok()?;
            if !ticket.endpoint.trim().is_empty()
                && !ticket.token.is_empty()
                && ticket.expires_at_ms > now_ms()
            {
                return Some(ticket);
            }
        }
    }
    None
}

fn build_request_ciphertext(ctrl_udp_candidates: &[String], relay_hint: Option<&str>) -> Vec<u8> {
    let mut parts: Vec<&str> = ctrl_udp_candidates.iter().map(String::as_str).collect();
    if let Some(h) = relay_hint {
        if !h.is_empty() {
            parts.push(h);
        }
    }
    parts.join(",").into_bytes()
}

fn split_direct_candidates(endpoints: &[String]) -> (Vec<String>, Vec<SocketAddr>, Vec<String>) {
    let mut tcp = Vec::new();
    let mut udp_kcp = Vec::new();
    let mut mbb = Vec::new();
    for ep in endpoints {
        if ep.starts_with(RELAY_ERR_PREFIX) {
            continue;
        } else if let Some(addr) = ep.strip_prefix("tcp://") {
            if !addr.is_empty() {
                tcp.push(addr.to_owned());
            }
        } else if let Some(addr) = ep.strip_prefix("udp://") {
            if let Ok(sa) = addr.parse::<SocketAddr>() {
                let sa = normalize_socket_addr(sa);
                if !udp_kcp.contains(&sa) {
                    udp_kcp.push(sa);
                }
            }
        } else if !ep.is_empty() {
            mbb.push(ep.to_owned());
        }
    }
    (tcp, udp_kcp, mbb)
}

fn parse_csv_socket_addrs(raw: &[u8]) -> Vec<SocketAddr> {
    let Ok(s) = std::str::from_utf8(raw) else {
        return Vec::new();
    };
    let mut out = Vec::new();
    for part in s.split(',') {
        let t = part.trim().strip_prefix("udp://").unwrap_or(part.trim());
        if let Ok(sa) = t.parse::<SocketAddr>() {
            let sa = normalize_socket_addr(sa);
            if !out.contains(&sa) {
                out.push(sa);
            }
        }
    }
    out
}

fn is_local_signal_addr(addr: &str) -> bool {
    let host_port = extract_host_port(addr);
    host_port.starts_with("127.")
        || host_port.starts_with("192.168.")
        || host_port.starts_with("10.")
        || host_port.starts_with("localhost:")
}

async fn finish_controller_udp_punch(
    peer: &str,
    sock: Arc<UdpSocket>,
    plan: PunchPlan,
    family: &'static str,
    host_sign_pk: &sign::PublicKey,
) -> Option<(Stream, KcpStream, SocketAddr)> {
    let win = match punch_candidates(sock, &plan, false).await {
        Ok(v) => v,
        Err(err) => {
            log::info!("signal_v2: direct {family} UDP punch failed for {peer}: {err}");
            return None;
        }
    };
    let peer_addr = win.peer;
    let sock = win.socket;
    log::info!(
        "signal_v2: controller {family} UDP punch won {peer_addr} (path={}, probes={})",
        win.path,
        win.probes_sent
    );
    let is_wan = !is_lan_ip(peer_addr.ip()) && !peer_addr.ip().is_loopback();
    let kcp_opts = kcp_options_for_peer(peer_addr);
    let kcp_res = if is_wan {
        KcpStream::connect_with_options_peer(
            sock.clone(),
            peer_addr,
            DIRECT_KCP_HANDSHAKE_TIMEOUT,
            kcp_opts,
        )
        .await
    } else {
        if let Err(err) = sock.connect(peer_addr).await {
            log::warn!("signal_v2: direct {family} UDP connect({peer_addr}) failed: {err}");
            return None;
        }
        KcpStream::connect_with_options(sock.clone(), DIRECT_KCP_HANDSHAKE_TIMEOUT, kcp_opts).await
    };
    let (kcp, mut conn) = match kcp_res {
        Ok(v) => v,
        Err(err) => {
            log::warn!("signal_v2: direct {family} KCP connect({peer_addr}) failed: {err}");
            if is_wan {
                crate::client::record_stalled_direct_ip(peer, peer_addr.ip());
            }
            return None;
        }
    };
    let final_peer = sock.peer_addr().unwrap_or(peer_addr);
    match complete_secure_handshake(peer, host_sign_pk, &mut conn).await {
        Ok(()) => Some((conn, kcp, final_peer)),
        Err(err) => {
            log::warn!("signal_v2: direct {family} UDP/KCP handshake failed on {final_peer}: {err}");
            None
        }
    }
}

async fn try_connect_direct_udp(
    peer: &str,
    prepared: PreparedUdpPunch,
    udp_candidates: Vec<SocketAddr>,
    host_sign_pk: &sign::PublicKey,
) -> Option<(Stream, KcpStream, SocketAddr)> {
    let (v4_targets, v6_targets) = split_udp_v4_v6(&udp_candidates);
    let plan_v4 = build_signal_v2_punch_plan(&v4_targets, prepared.port_symmetric, prepared.extras);
    let plan_v6 = prepared
        .primary_v6
        .as_ref()
        .and_then(|_| build_signal_v2_punch_plan_v6(&v6_targets));

    match (plan_v4, prepared.primary_v6, plan_v6) {
        (Some(p4), Some(sock_v6), Some(p6)) => {
            let v4_fut = finish_controller_udp_punch(peer, prepared.primary, p4, "IPv4", host_sign_pk);
            let v6_fut = finish_controller_udp_punch(peer, sock_v6, p6, "IPv6", host_sign_pk);
            tokio::pin!(v4_fut);
            tokio::pin!(v6_fut);
            let mut v4_done = false;
            let mut v6_done = false;
            while !v4_done || !v6_done {
                tokio::select! {
                    res = &mut v4_fut, if !v4_done => {
                        v4_done = true;
                        if let Some(ok) = res {
                            return Some(ok);
                        }
                    }
                    res = &mut v6_fut, if !v6_done => {
                        v6_done = true;
                        if let Some(ok) = res {
                            return Some(ok);
                        }
                    }
                }
            }
            None
        }
        (Some(p4), _, _) => {
            finish_controller_udp_punch(peer, prepared.primary, p4, "IPv4", host_sign_pk).await
        }
        (None, Some(sock_v6), Some(p6)) => {
            finish_controller_udp_punch(peer, sock_v6, p6, "IPv6", host_sign_pk).await
        }
        _ => None,
    }
}

async fn connect_one_direct_tcp(
    peer: &str,
    target: String,
    host_sign_pk: &sign::PublicKey,
) -> Option<(Stream, String)> {
    let stream = if let Ok(sa) = target.parse::<SocketAddr>() {
        if !sa.ip().is_loopback() {
            match connect_tcp_to_physical_nic(sa, DIRECT_TCP_CONNECT_TIMEOUT).await {
                Ok((s, _nic)) => s,
                Err(phys_err) => {
                    if is_strict_bypass_active() && !is_lan_ip(sa.ip()) {
                        log::info!(
                            "signal_v2: direct TCP candidate {target} physical-NIC bypass failed for {peer} ({phys_err:#}); refusing TUN fallback"
                        );
                        return None;
                    }
                    match timeout(DIRECT_TCP_CONNECT_TIMEOUT, TcpStream::connect(sa)).await {
                        Ok(Ok(s)) => s,
                        _ => {
                            log::info!("signal_v2: direct TCP candidate {target} unreachable for {peer}");
                            return None;
                        }
                    }
                }
            }
        } else {
            match timeout(DIRECT_TCP_CONNECT_TIMEOUT, TcpStream::connect(sa)).await {
                Ok(Ok(s)) => s,
                _ => {
                    log::info!("signal_v2: direct TCP candidate {target} unreachable for {peer}");
                    return None;
                }
            }
        }
    } else {
        if is_strict_bypass_active() {
            log::info!("signal_v2: skipping unresolved direct TCP candidate {target} while strict Bypass TUN is ON");
            return None;
        }
        match timeout(DIRECT_TCP_CONNECT_TIMEOUT, TcpStream::connect(&target)).await {
            Ok(Ok(s)) => s,
            _ => {
                log::info!("signal_v2: direct TCP candidate {target} unreachable for {peer}");
                return None;
            }
        }
    };
    let _ = stream.set_nodelay(true);
    let local_addr = stream
        .local_addr()
        .unwrap_or_else(|_| "0.0.0.0:0".parse().unwrap());
    let mut conn = Stream::from(stream, local_addr);
    match complete_secure_handshake(peer, host_sign_pk, &mut conn).await {
        Ok(()) => Some((conn, target)),
        Err(err) => {
            log::warn!("signal_v2: direct TCP handshake failed on {target}: {err}");
            None
        }
    }
}

async fn try_connect_direct_tcp(
    peer: &str,
    tcp_candidates: &[String],
    host_sign_pk: &sign::PublicKey,
) -> Option<(Stream, String)> {
    use hbb_common::futures::stream::{FuturesUnordered, StreamExt};
    if tcp_candidates.is_empty() {
        return None;
    }
    let mut pending = FuturesUnordered::new();
    for target in tcp_candidates {
        let t = target.clone();
        pending.push(connect_one_direct_tcp(peer, t, host_sign_pk));
    }
    while let Some(res) = pending.next().await {
        if let Some(ok) = res {
            return Some(ok);
        }
    }
    None
}

fn parse_relay_endpoint(endpoint: &str) -> String {
    endpoint
        .strip_prefix("tcp://")
        .unwrap_or(endpoint)
        .to_owned()
}

/// Unified transport for `Solunar Relay v2`:
/// - `Ws`: standard `wss://` / `ws://` (443 behind Caddy/Nginx/Cloudflare)
/// - `Tcp`: raw TCP (direct port 21127 / LAN / legacy configs)
enum RelayConn {
    Tcp(TcpStream),
    Ws(WsFramedStream),
}

impl RelayConn {
    async fn connect(addr: &str, label: &str) -> ResultType<Self> {
        if is_ws_endpoint(addr) {
            if should_try_direct_bypass_tun_wss(addr) {
                let ws = connect_ws_bypass_tun(addr).await?;
                return Ok(Self::Ws(ws));
            }
            let ws = WsFramedStream::new(addr, None, SIGNAL_CONNECT_TIMEOUT.as_millis() as u64)
                .await
                .with_context(|| format!("failed to connect to {label} over WebSocket ({addr})"))?;
            return Ok(Self::Ws(ws));
        }
        let target = parse_relay_endpoint(addr);
        let tcp = connect_tcp_bypass_tun_with_fallback(&target, label).await?;
        Ok(Self::Tcp(tcp))
    }

    async fn send_handshake(
        &mut self,
        role: u8,
        device_id: &str,
        exp_ms: u64,
        token: &[u8],
    ) -> ResultType<()> {
        match self {
            Self::Tcp(s) => {
                s.write_u8(role).await?;
                s.write_u16(device_id.len() as u16).await?;
                s.write_all(device_id.as_bytes()).await?;
                s.write_u64(exp_ms).await?;
                s.write_all(token).await?;
                Ok(())
            }
            Self::Ws(ws) => {
                let mut frame = Vec::with_capacity(1 + 2 + device_id.len() + 8 + token.len());
                frame.push(role);
                frame.extend_from_slice(&(device_id.len() as u16).to_be_bytes());
                frame.extend_from_slice(device_id.as_bytes());
                frame.extend_from_slice(&exp_ms.to_be_bytes());
                frame.extend_from_slice(token);
                ws.send_bytes(Bytes::from(frame)).await
            }
        }
    }

    async fn read_status(&mut self, wait: Duration) -> ResultType<u8> {
        match self {
            Self::Tcp(s) => Ok(timeout(wait, s.read_u8())
                .await
                .context("solunar relay v2 status timeout")??),
            Self::Ws(ws) => {
                let deadline = Instant::now() + wait;
                loop {
                    let rem = deadline.saturating_duration_since(Instant::now());
                    if rem.is_zero() {
                        bail!("solunar relay v2 status timeout");
                    }
                    match timeout(rem, ws.next()).await {
                        Ok(Some(Ok(data))) => {
                            if let Some(&status) = data.first() {
                                return Ok(status);
                            }
                        }
                        Ok(Some(Err(err))) => return Err(err.into()),
                        Ok(None) => bail!("solunar relay v2 closed before status"),
                        Err(_) => bail!("solunar relay v2 status timeout"),
                    }
                }
            }
        }
    }

    fn into_stream(self) -> (Stream, SocketAddr) {
        match self {
            Self::Tcp(s) => {
                let local_addr = s
                    .local_addr()
                    .unwrap_or_else(|_| "0.0.0.0:0".parse().unwrap());
                let peer_addr = s
                    .peer_addr()
                    .unwrap_or_else(|_| "127.0.0.1:0".parse().unwrap());
                (Stream::from(s, local_addr), peer_addr)
            }
            Self::Ws(ws) => (Stream::WebSocket(ws), "0.0.0.0:0".parse().unwrap()),
        }
    }
}

/// Controller-side opt-in connect path (direct UDP/KCP + direct TCP first; optional Relay fallback).
/// Set `allow_relay = false` for background direct-only P2P probes (e.g. one-shot Relay -> Direct
/// upgrade) so probes never dial the Relay server.
pub async fn try_connect_controller(
    peer: &str,
    force_relay: bool,
    allow_relay: bool,
) -> ResultType<Option<(Stream, String, &'static str, Option<Vec<u8>>, Option<KcpStream>, Option<IpAddr>)>> {
    let outer_start = Instant::now();
    match try_connect_controller_once(peer, force_relay, allow_relay).await {
        Ok(v) => Ok(v),
        Err(first_err) => {
            // If a direct-only WAN punch/handshake failed transiently (e.g. multi-egress NAT
            // race or packet loss causing `code -3`), retry once immediately with fresh signaling.
            // The failed egress IP has already been marked stalled, so the retry prioritizes
            // another healthy egress IP from the remaining candidates.
            let can_fast_retry = !force_relay
                && outer_start.elapsed() < Duration::from_secs(7)
                && first_err.to_string().contains("direct connection failed");
            if can_fast_retry {
                log::info!(
                    "signal_v2: direct WAN attempt for {} failed after {}ms ({}); retrying once immediately",
                    peer,
                    outer_start.elapsed().as_millis(),
                    first_err
                );
                return try_connect_controller_once(peer, force_relay, allow_relay).await;
            }
            Err(first_err)
        }
    }
}

async fn try_connect_controller_once(
    peer: &str,
    force_relay: bool,
    allow_relay: bool,
) -> ResultType<Option<(Stream, String, &'static str, Option<Vec<u8>>, Option<KcpStream>, Option<IpAddr>)>> {
    let force_relay = force_relay && allow_relay;
    let Some(cfg) = SignalV2Config::from_env() else {
        return Ok(None);
    };
    let ctrl_relay_hint = if allow_relay {
        encode_ctrl_relay_hint(&cfg, peer)
    } else {
        None
    };
    let route = select_connect_route(RouteContext {
        is_rustdesk_native_profile: current_profile() == NetProfile::RustDeskNative,
        has_signal_v2_endpoint: true,
        signal_v2_peer_offline: false,
        has_legacy_hbbs_endpoint: true,
    });
    if route != Some(ConnectRoute::SolunarSignalV2) {
        return Ok(None);
    }

    let t_start = Instant::now();
    let my_id = Config::get_id();
    let mut msg_id = now_ms();
    // Use a distinct controller registration ID so opening a session (including
    // same-machine loopback or multi-tab control) never evicts our host listener.
    let client_id = format!("{my_id}:c:{:x}", msg_id & 0xFFFF_FFFF);

    // Pre-bind controller UDP sockets + Fake-IP-proof multi-egress STUN + UPnP for zero-relay P2P.
    // Skip when force_relay / session_relay_fallback is active to avoid wasted STUN probes and punch storms.
    let mut ctrl_udp = if force_relay {
        None
    } else {
        prepare_direct_udp_punch(
            &cfg.signal_addr,
            discover_local_ip_for(&cfg.signal_addr),
            "controller",
        )
        .await
    };
    let mut ctrl_udp_candidates: Vec<String> = ctrl_udp
        .as_ref()
        .map(|p| {
            p.all_candidates()
                .into_iter()
                .filter(|a| !is_lan_ip(a.ip()) || a.ip().is_loopback())
                .map(|a| a.to_string())
                .collect()
        })
        .unwrap_or_default();

    // Reuse the existing persistent host WSS connection whenever possible (peer != my_id)
    // to avoid opening a fresh TLS+WebSocket handshake and extra Worker fetch on every click.
    // If the persistent WSS times out, drops, or sees a transient offline (e.g. peer
    // reconnecting across Cloudflare Anycast jitter), fall back once to a fresh WSS.
    let ctrl_kem = ControllerSignalKem::new_default()?;
    let req_suite_id = ctrl_kem.suite_id();
    let req_kem_blob = ctrl_kem.request_kem_blob();
    let shared_tx = if peer != my_id {
        session_signal_slot().lock().unwrap().clone()
    } else {
        None
    };
    let mut used_client_id = client_id.clone();
    let mut reply_opt: Option<SignalEnvelope> = None;
    let mut need_fresh_retry = true;

    if let Some(tx) = shared_tx {
        let req = SignalEnvelope {
            to_id: peer.to_owned(),
            from_id: my_id.clone(),
            msg_id,
            ts_ms: msg_id,
            ttl_ms: SIGNAL_REQ_TTL_MS,
            suite_id: req_suite_id,
            sig_alg: SigAlg::Ed25519,
            kem_blob: req_kem_blob.clone(),
            ciphertext: build_request_ciphertext(&ctrl_udp_candidates, ctrl_relay_hint.as_deref()),
        };
        let (reply_tx, reply_rx) = oneshot::channel();
        if tx
            .send(SessionSignalReq {
                peer_id: peer.to_owned(),
                env: req,
                reply: reply_tx,
            })
            .await
            .is_ok()
        {
            log::info!(
                "signal_v2: sent session request to {} via persistent {} (suite={:?}, ctrl_udp_candidates={:?})",
                peer,
                cfg.signal_addr,
                req_suite_id,
                ctrl_udp_candidates
            );
            match timeout(SIGNAL_PERSISTENT_REPLY_TIMEOUT, reply_rx).await {
                Ok(Ok(Ok(Some(env)))) => {
                    used_client_id = my_id.clone();
                    reply_opt = Some(env);
                    need_fresh_retry = false;
                }
                Ok(Ok(Ok(None))) => {
                    log::info!(
                        "signal_v2: peer {} reported offline via persistent WSS; retrying once on fresh WSS after 600ms",
                        peer
                    );
                    tokio::time::sleep(Duration::from_millis(600)).await;
                }
                Ok(Ok(Err(err))) => {
                    log::warn!(
                        "signal_v2: persistent WSS session request error for {} ({err}); retrying on fresh WSS",
                        peer
                    );
                }
                Ok(Err(_)) => {
                    log::warn!(
                        "signal_v2: persistent WSS channel dropped for {}; retrying on fresh WSS",
                        peer
                    );
                }
                Err(_) => {
                    log::warn!(
                        "signal_v2: persistent WSS reply timeout ({}s) for {}; triggering host self-check & retrying on fresh WSS",
                        SIGNAL_PERSISTENT_REPLY_TIMEOUT.as_secs(),
                        peer
                    );
                    trigger_host_self_check();
                }
            }
        }
    } else if peer != my_id {
        #[cfg(not(any(target_os = "android", target_os = "ios")))]
        {
            let req = SignalEnvelope {
                to_id: peer.to_owned(),
                from_id: my_id.clone(),
                msg_id,
                ts_ms: msg_id,
                ttl_ms: SIGNAL_REQ_TTL_MS,
                suite_id: req_suite_id,
                sig_alg: SigAlg::Ed25519,
                kem_blob: req_kem_blob.clone(),
                ciphertext: build_request_ciphertext(&ctrl_udp_candidates, ctrl_relay_hint.as_deref()),
            };
            if let Ok(req_bytes) = req.encode() {
                let ipc_timeout_ms = SIGNAL_PERSISTENT_REPLY_TIMEOUT.as_millis() as u64 + 1_500;
                match crate::ipc::send_signal_v2_session_req(
                    peer.to_owned(),
                    req_bytes,
                    ipc_timeout_ms,
                )
                .await
                {
                    Ok(Some(reply_bytes)) => match SignalEnvelope::decode(&reply_bytes) {
                        Ok(env) => {
                            log::info!(
                                "signal_v2: sent session request to {} via --server IPC persistent {} (suite={:?}, ctrl_udp_candidates={:?})",
                                peer,
                                cfg.signal_addr,
                                req_suite_id,
                                ctrl_udp_candidates
                            );
                            used_client_id = my_id.clone();
                            reply_opt = Some(env);
                            need_fresh_retry = false;
                        }
                        Err(err) => {
                            log::warn!(
                                "signal_v2: --server IPC persistent WSS reply decode error for {} ({err:?}); retrying on fresh WSS",
                                peer
                            );
                        }
                    },
                    Ok(None) => {
                        log::info!(
                            "signal_v2: peer {} reported offline via --server IPC persistent WSS; retrying once on fresh WSS after 600ms",
                            peer
                        );
                        tokio::time::sleep(Duration::from_millis(600)).await;
                    }
                    Err(err) => {
                        log::info!(
                            "signal_v2: --server IPC persistent WSS session request unavailable/failed for {} ({err}); retrying on fresh WSS",
                            peer
                        );
                    }
                }
            }
        }
    }

    if need_fresh_retry {
        let mut sig = match SignalConn::connect(&cfg.signal_addr).await {
            Ok(s) => s,
            Err(first_err) => {
                log::warn!(
                    "signal_v2: fresh WSS connect failed ({first_err}); retrying once after 300ms"
                );
                tokio::time::sleep(Duration::from_millis(300)).await;
                SignalConn::connect(&cfg.signal_addr).await?
            }
        };
        sig.write_register(&client_id, &cfg.signal_secret).await?;
        // Refresh envelope timestamp (within SIGNAL_REQ_TTL_MS) and, if the retry
        // took >5s, refresh local UDP sockets + STUN candidates so short-lived
        // CGNAT mappings have not expired before punching begins.
        msg_id = now_ms();
        if !force_relay && t_start.elapsed() >= Duration::from_secs(5) {
            log::info!(
                "signal_v2: refreshing controller UDP STUN candidates before fresh-WSS retry (elapsed={}ms)",
                t_start.elapsed().as_millis()
            );
            ctrl_udp = prepare_direct_udp_punch(
                &cfg.signal_addr,
                discover_local_ip_for(&cfg.signal_addr),
                "controller",
            )
            .await;
            ctrl_udp_candidates = ctrl_udp
                .as_ref()
                .map(|p| {
                    p.all_candidates()
                        .into_iter()
                        .filter(|a| !is_lan_ip(a.ip()) || a.ip().is_loopback())
                        .map(|a| a.to_string())
                        .collect()
                })
                .unwrap_or_default();
        }
        let req = SignalEnvelope {
            to_id: peer.to_owned(),
            from_id: client_id.clone(),
            msg_id,
            ts_ms: msg_id,
            ttl_ms: SIGNAL_REQ_TTL_MS,
            suite_id: req_suite_id,
            sig_alg: SigAlg::Ed25519,
            kem_blob: req_kem_blob,
            ciphertext: build_request_ciphertext(&ctrl_udp_candidates, ctrl_relay_hint.as_deref()),
        };
        sig.write_envelope(&req).await?;
        used_client_id = client_id.clone();
        log::info!(
            "signal_v2: sent session request to {} via fresh {} (suite={:?}, ctrl_udp_candidates={:?})",
            peer,
            cfg.signal_addr,
            req_suite_id,
            ctrl_udp_candidates
        );
        reply_opt = match timeout(SIGNAL_REPLY_TIMEOUT, sig.read_envelope_or_offline()).await {
            Ok(Ok(v)) => v,
            Ok(Err(err)) => return Err(err),
            Err(_) => bail!("signal_v2 reply timeout from peer {peer}"),
        };
    }
    let Some(reply) = reply_opt else {
        log::info!(
            "signal_v2: peer {} offline on v2; falling back to legacy route",
            peer
        );
        return Ok(None);
    };
    let client_id = used_client_id;

    let (reply_payload, host_sign_pk) =
        open_host_reply_for_suite(&client_id, peer, msg_id, &ctrl_kem, &reply)?;
    verify_or_pin_host_pk(peer, &host_sign_pk)?;
    let relay_err_marker = extract_relay_err_marker(&reply_payload.direct_endpoints);
    let (mut tcp_candidates, mut udp_kcp_candidates, mut mbb_candidates) =
        split_direct_candidates(&reply_payload.direct_endpoints);
    // WAN mode is strictly decoupled from LAN RFC1918 addresses (loopback is
    // preserved for local unit tests).
    udp_kcp_candidates.retain(|a| !is_lan_ip(a.ip()) || a.ip().is_loopback());
    tcp_candidates.retain(|s| {
        s.parse::<SocketAddr>()
            .map(|a| !is_lan_ip(a.ip()) || a.ip().is_loopback())
            .unwrap_or(true)
    });
    mbb_candidates.retain(|s| {
        s.parse::<SocketAddr>()
            .map(|a| !is_lan_ip(a.ip()) || a.ip().is_loopback())
            .unwrap_or(true)
    });
    let has_relay = allow_relay
        && reply_payload
            .ticket
            .as_ref()
            .is_some_and(|t| !t.endpoint.trim().is_empty());
    log::info!(
        "signal_v2: peer {} advertised WAN direct candidates udp={:?} tcp={:?} has_relay={} force_relay={} allow_relay={} relay_err={:?}",
        peer,
        udp_kcp_candidates,
        tcp_candidates,
        has_relay,
        force_relay,
        allow_relay,
        relay_err_marker
    );

    let mut skip_direct = force_relay && has_relay;
    if !skip_direct {
        let orig_udp = udp_kcp_candidates.clone();
        let orig_tcp = tcp_candidates.clone();
        let before_udp = udp_kcp_candidates.len();
        let before_tcp = tcp_candidates.len();
        udp_kcp_candidates.retain(|a| !crate::client::is_stalled_direct_ip(peer, a.ip()));
        tcp_candidates.retain(|s| {
            s.parse::<SocketAddr>()
                .map(|a| !crate::client::is_stalled_direct_ip(peer, a.ip()))
                .unwrap_or(true)
        });
        let filtered = (before_udp - udp_kcp_candidates.len()) + (before_tcp - tcp_candidates.len());
        if filtered > 0 {
            if udp_kcp_candidates.is_empty() && tcp_candidates.is_empty() && !has_relay {
                log::info!(
                    "signal_v2: all {} WAN direct candidate(s) for peer {} were recently stalled and no relay is available; retaining candidates for retry",
                    filtered,
                    peer
                );
                udp_kcp_candidates = orig_udp;
                tcp_candidates = orig_tcp;
            } else {
                log::info!(
                    "signal_v2: filtered {} recently stalled WAN direct candidate(s) for peer {}",
                    filtered,
                    peer
                );
                if udp_kcp_candidates.is_empty() && tcp_candidates.is_empty() && has_relay {
                    skip_direct = true;
                }
            }
        }
        // Prioritize the last verified-working WAN egress IP for this peer.
        if let Some(verified_ip) = crate::client::get_verified_direct_ip(peer) {
            udp_kcp_candidates.sort_by_key(|a| if a.ip() == verified_ip { 0u8 } else { 1u8 });
        }
    }
    if skip_direct {
        log::info!(
            "signal_v2: bypassing direct race for {} (force_relay={}, has_relay={}); using Solunar Relay v2",
            peer,
            force_relay,
            has_relay
        );
    }

    // Direct-first + Make-Before-Abort Relay race:
    // - Direct UDP/KCP and direct TCP get an exclusive 4s head-start.
    // - If a private BYOR Relay v2 is advertised, start dialing it in parallel at t=4s
    //   WITHOUT cancelling an in-flight direct punch/handshake. If the Relay is healthy,
    //   it wins cleanly right after 4s; if the Relay is unreachable, direct P2P keeps
    //   running for its full budget instead of being aborted.
    let relay_ticket = if allow_relay {
        reply_payload
            .ticket
            .filter(|t| !t.endpoint.trim().is_empty())
    } else {
        None
    };
    let has_udp_race = !skip_direct && ctrl_udp.is_some() && !udp_kcp_candidates.is_empty();
    let has_tcp_race = !skip_direct && !tcp_candidates.is_empty();

    let udp_fut = async {
        if !has_udp_race {
            return None;
        }
        match ctrl_udp {
            Some(prepared) => {
                try_connect_direct_udp(peer, prepared, udp_kcp_candidates, &host_sign_pk).await
            }
            None => None,
        }
    };
    let tcp_fut = async {
        if !has_tcp_race {
            return None;
        }
        if has_udp_race {
            tokio::time::sleep(DIRECT_TCP_HEADSTART_DELAY).await;
        }
        try_connect_direct_tcp(peer, &tcp_candidates, &host_sign_pk).await
    };
    let relay_delay = if !skip_direct && (has_udp_race || has_tcp_race) {
        WAN_DIRECT_WITH_RELAY_BUDGET
    } else {
        Duration::ZERO
    };
    let ctrl_has_relay = cfg.has_relay_auth();
    let relay_fut = async {
        let Some(ticket) = relay_ticket else {
            if !allow_relay {
                return Err(anyhow!(
                    "signal_v2: direct-only probe failed for {peer}"
                ));
            }
            let msg = match relay_err_marker.as_deref() {
                Some("unreachable") => format!(
                    "signal_v2: direct connection failed for {peer}; Solunar Relay v2 was unreachable/timed out from host"
                ),
                Some("auth") => format!(
                    "signal_v2: direct connection failed for {peer}; Solunar Relay v2 registration/auth failed on host"
                ),
                Some(other) => format!(
                    "signal_v2: direct connection failed for {peer}; Solunar Relay v2 failed on host ({other})"
                ),
                None if ctrl_has_relay => format!(
                    "signal_v2: direct connection failed for {peer}; peer has no Solunar Relay v2 configured (update peer to enable controller relay fallback)"
                ),
                None => format!(
                    "signal_v2: direct connection failed for {peer} and no Solunar Relay v2 is configured"
                ),
            };
            return Err(anyhow!(msg));
        };
        if !relay_delay.is_zero() {
            tokio::time::sleep(relay_delay).await;
            log::info!(
                "signal_v2: direct WAN attempt for {} exceeded {}s head-start; racing configured Solunar Relay v2 in parallel",
                peer,
                relay_delay.as_secs()
            );
        }
        let mut rel =
            RelayConn::connect(&ticket.endpoint, "Solunar Relay v2 (controller)").await?;
        rel.send_handshake(RELAY_CLIENT_PAIR, peer, ticket.expires_at_ms, &ticket.token)
            .await?;

        let status = rel
            .read_status(SIGNAL_REPLY_TIMEOUT)
            .await
            .context("solunar relay v2 pair timeout")?;
        if status != RELAY_OK {
            bail!("solunar relay v2 rejected pair request (status={status})");
        }

        let (mut conn, _) = rel.into_stream();
        complete_secure_handshake(peer, &host_sign_pk, &mut conn).await?;
        Ok((conn, ticket.endpoint))
    };

    tokio::pin!(udp_fut);
    tokio::pin!(tcp_fut);
    tokio::pin!(relay_fut);

    let mut udp_done = !has_udp_race;
    let mut tcp_done = !has_tcp_race;
    let mut relay_done = false;
    let mut relay_err: Option<hbb_common::anyhow::Error> = None;

    while !udp_done || !tcp_done || !relay_done {
        tokio::select! {
            res = &mut udp_fut, if !udp_done => {
                udp_done = true;
                if let Some((conn, kcp, peer_addr)) = res {
                    let setup_ms = t_start.elapsed().as_millis().max(1) as u32;
                    log::info!(
                        "signal_v2: connected directly (E2E secured, zero-relay) to {} via udp://{} (setup={}ms)",
                        peer,
                        peer_addr,
                        setup_ms
                    );
                    let path_label = if is_lan_ip(peer_addr.ip()) {
                        "Solunar-Direct-UDP-LAN"
                    } else if peer_addr.is_ipv6() {
                        "Solunar-Direct-UDP-IPv6"
                    } else {
                        "Solunar-Direct-UDP"
                    };
                    return Ok(Some((
                        conn,
                        cfg.signal_addr,
                        path_label,
                        Some(host_sign_pk.0.to_vec()),
                        Some(kcp),
                        Some(peer_addr.ip()),
                    )));
                }
            }
            res = &mut tcp_fut, if !tcp_done => {
                tcp_done = true;
                if let Some((conn, target)) = res {
                    let setup_ms = t_start.elapsed().as_millis().max(1) as u32;
                    log::info!(
                        "signal_v2: connected directly (E2E secured, zero-relay) to {} via tcp://{} (setup={}ms)",
                        peer,
                        target,
                        setup_ms
                    );
                    if !mbb_candidates.is_empty() {
                        spawn_controller_mbb_probe(peer.to_owned(), mbb_candidates, Some(setup_ms));
                    }
                    let parsed_target = target.parse::<SocketAddr>().ok();
                    let path_label = if parsed_target
                        .map(|a| is_lan_ip(a.ip()))
                        .unwrap_or(false)
                    {
                        "Solunar-Direct-TCP-LAN"
                    } else if parsed_target.map(|a| a.is_ipv6()).unwrap_or(false) {
                        "Solunar-Direct-TCP-IPv6"
                    } else {
                        "Solunar-Direct-TCP"
                    };
                    return Ok(Some((
                        conn,
                        cfg.signal_addr,
                        path_label,
                        Some(host_sign_pk.0.to_vec()),
                        None,
                        parsed_target.map(|a| a.ip()),
                    )));
                }
            }
            res = &mut relay_fut, if !relay_done => {
                relay_done = true;
                match res {
                    Ok((conn, endpoint)) => {
                        let relay_rtt_ms = t_start.elapsed().as_millis().max(1) as u32;
                        log::info!(
                            "signal_v2: paired (E2E secured) with {} over Solunar Relay v2 ({}, setup={}ms)",
                            peer,
                            endpoint,
                            relay_rtt_ms
                        );
                        if !mbb_candidates.is_empty() {
                            spawn_controller_mbb_probe(peer.to_owned(), mbb_candidates, Some(relay_rtt_ms));
                        }
                        return Ok(Some((
                            conn,
                            cfg.signal_addr,
                            "Solunar-Relay-v2",
                            Some(host_sign_pk.0.to_vec()),
                            None,
                            None,
                        )));
                    }
                    Err(err) => {
                        if !udp_done || !tcp_done {
                            log::warn!(
                                "signal_v2: Solunar Relay v2 fallback failed for {} ({err:#}); keeping direct WAN punch alive",
                                peer
                            );
                        }
                        relay_err = Some(err);
                    }
                }
            }
        }
    }

    Err(relay_err.unwrap_or_else(|| {
        anyhow!("signal_v2: direct connection failed for {peer} and no Solunar Relay v2 is configured")
    }))
}

struct TaskAbortGuard(tokio::task::JoinHandle<()>);

impl Drop for TaskAbortGuard {
    fn drop(&mut self) {
        self.0.abort();
    }
}

/// Host-side listener spawned alongside `RendezvousMediator`.
/// Re-reads `SignalV2Config::from_env()` on every iteration so live Settings edits
/// (switching Signal server, adding BYOR Relay, or toggling `rustdesk-native`) take
/// effect automatically without restarting the app.
pub fn spawn_host_listener(server: ServerPtr) {
    tokio::spawn(async move {
        const INITIAL_BACKOFF: Duration = Duration::from_secs(1);
        const MAX_BACKOFF: Duration = Duration::from_secs(30);
        const HEALTHY_RESET_SECS: u64 = 30;
        let mut backoff = INITIAL_BACKOFF;
        let mut gateway_warmed = false;
        loop {
            let Some(cfg) = SignalV2Config::from_env() else {
                gateway_warmed = false;
                tokio::select! {
                    _ = tokio::time::sleep(Duration::from_secs(2)) => {}
                    _ = wan_mode_notify().notified() => {}
                }
                backoff = INITIAL_BACKOFF;
                continue;
            };
            if !gateway_warmed {
                warm_gateway();
                gateway_warmed = true;
            }
            let started_at = Instant::now();
            if let Err(err) = run_host_once(&server, &cfg).await {
                if started_at.elapsed() >= Duration::from_secs(HEALTHY_RESET_SECS) {
                    backoff = INITIAL_BACKOFF;
                }
                // Apply +/-20% jitter so multiple devices never thundering-herd the same DO.
                let rand_bytes = randombytes::randombytes(2);
                let r = u16::from_le_bytes([rand_bytes[0], rand_bytes[1]]) as u64;
                let base_ms = backoff.as_millis() as u64;
                let jitter_span = (base_ms / 5).max(1);
                let jittered_ms = base_ms
                    .saturating_sub(jitter_span)
                    .saturating_add(r % (jitter_span * 2 + 1));
                let sleep_dur = Duration::from_millis(jittered_ms.max(500));
                log::warn!(
                    "signal_v2 host listener error: {err}; reconnecting in {}ms",
                    sleep_dur.as_millis()
                );
                tokio::select! {
                    _ = tokio::time::sleep(sleep_dur) => {
                        backoff = (backoff * 2).min(MAX_BACKOFF);
                    }
                    _ = wan_mode_notify().notified() => {
                        log::info!("signal_v2: config/mode changed during backoff; reconnecting immediately");
                        backoff = INITIAL_BACKOFF;
                    }
                }
            } else {
                backoff = INITIAL_BACKOFF;
                continue;
            }
        }
    });
}

async fn run_host_once(server: &ServerPtr, cfg: &SignalV2Config) -> ResultType<()> {
    let my_id = Config::get_id();
    let mut sig = SignalConn::connect(&cfg.signal_addr).await?;
    sig.write_register(&my_id, &cfg.signal_secret).await?;
    let (mut reader, mut writer) = sig.into_split();

    let (frame_tx, mut frame_rx) = mpsc::channel::<ResultType<HostFrame>>(32);
    let (out_tx, mut out_rx) = mpsc::channel::<OutFrame>(32);

    // Dedicated reader task so `ws.next()` is NEVER cancelled by `tokio::select!`.
    let _reader_guard = TaskAbortGuard(tokio::spawn(async move {
        loop {
            let res = reader.read_host_frame().await;
            let is_err = res.is_err();
            if frame_tx.send(res).await.is_err() || is_err {
                break;
            }
        }
    }));

    // Dedicated writer task so outbound frames serialize cleanly without racing reads.
    let _writer_guard = TaskAbortGuard(tokio::spawn(async move {
        while let Some(frame) = out_rx.recv().await {
            let res = match frame {
                OutFrame::Ping => writer.write_ping().await,
                OutFrame::QueryOnline(ids) => writer.write_query_online(&ids).await,
                OutFrame::Envelope(env) => writer.write_envelope(&env).await,
            };
            if let Err(err) = res {
                log::warn!("signal_v2: WSS writer error: {err}");
                break;
            }
        }
    }));

    let (query_tx, mut query_rx) = mpsc::channel::<OnlineQueryReq>(8);
    let (session_tx, mut session_rx) = mpsc::channel::<SessionSignalReq>(8);
    let (self_check_tx, mut self_check_rx) = mpsc::channel::<()>(4);
    *online_query_slot().lock().unwrap() = Some(query_tx);
    *session_signal_slot().lock().unwrap() = Some(session_tx);
    *force_self_check_slot().lock().unwrap() = Some(self_check_tx);
    SIGNAL_V2_CONNECTED.store(true, Ordering::Relaxed);
    let _connected_guard = ConnectedGuard;
    let relay_mode = if !cfg.has_relay_auth() {
        "none (direct-only)"
    } else {
        "secret"
    };
    log::info!(
        "signal_v2: host {} registered on {} (Solunar Relay v2={}, auth={})",
        my_id,
        cfg.signal_addr,
        if cfg.relay_addr.is_empty() { "<empty>" } else { cfg.relay_addr.as_str() },
        relay_mode
    );

    // Background multi-egress STUN pre-warming keeps the passive host's NAT egress
    // pool warm so multi-IP corporate/ISP networks avoid cold-start probe blackholes.
    tokio::spawn(warm_egress_pool(cfg.signal_addr.clone()));

    let mut keepalive = tokio::time::interval(SIGNAL_KEEPALIVE_INTERVAL);
    keepalive.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
    keepalive.tick().await;
    // Periodic low-frequency self-check wakes the DO once every 5 minutes to heal
    // ghost-online states where edge "ping"->"pong" succeeds even after DO state eviction.
    let mut periodic_self_check = tokio::time::interval(SIGNAL_SELF_CHECK_INTERVAL);
    periodic_self_check.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
    periodic_self_check.tick().await;
    let mut pending_queries: VecDeque<PendingQuery> = VecDeque::new();
    let mut pending_sessions: VecDeque<(String, oneshot::Sender<ResultType<Option<SignalEnvelope>>>)> =
        VecDeque::new();
    let mut awaiting_reply_since: Option<Instant> = None;
    // Single post-register self-check at +10s detects & heals silent registry evictions
    // (e.g. during Windows portable -> installed service handoff) without amplifying DO
    // request counts on flaky short-lived reconnects.
    let now = Instant::now();
    let mut self_check_deadlines: VecDeque<Instant> = VecDeque::from([
        now + Duration::from_secs(10),
    ]);

    loop {
        let watchdog_deadline = awaiting_reply_since
            .map(|t| t + SIGNAL_KEEPALIVE_TIMEOUT)
            .unwrap_or_else(|| Instant::now() + Duration::from_secs(3600));
        let next_self_check = self_check_deadlines
            .front()
            .copied()
            .unwrap_or_else(|| Instant::now() + Duration::from_secs(3600));
        tokio::select! {
            _ = wan_mode_notify().notified() => {
                match SignalV2Config::from_env() {
                    None => {
                        log::info!("signal_v2: WAN mode disabled or switched; closing host signal connection");
                        return Ok(());
                    }
                    Some(latest) if latest != *cfg => {
                        log::info!("signal_v2: server or key config changed; reconnecting host signal immediately");
                        return Ok(());
                    }
                    _ => {}
                }
            }
            _ = tokio::time::sleep_until(watchdog_deadline.into()), if awaiting_reply_since.is_some() => {
                bail!(
                    "signal_v2 WSS keepalive/response timeout after {}s",
                    SIGNAL_KEEPALIVE_TIMEOUT.as_secs()
                );
            }
            _ = tokio::time::sleep_until(next_self_check.into()), if !self_check_deadlines.is_empty() => {
                self_check_deadlines.pop_front();
                out_tx
                    .send(OutFrame::QueryOnline(vec![my_id.clone()]))
                    .await
                    .map_err(|_| anyhow!("signal_v2 WSS writer closed"))?;
                pending_queries.push_back(PendingQuery::SelfCheck);
                if pending_queries.len() > 8 {
                    pending_queries.pop_front();
                }
            }
            _ = periodic_self_check.tick() => {
                tokio::spawn(warm_egress_pool(cfg.signal_addr.clone()));
                out_tx
                    .send(OutFrame::QueryOnline(vec![my_id.clone()]))
                    .await
                    .map_err(|_| anyhow!("signal_v2 WSS writer closed"))?;
                pending_queries.push_back(PendingQuery::SelfCheck);
                if pending_queries.len() > 8 {
                    pending_queries.pop_front();
                }
            }
            Some(()) = self_check_rx.recv() => {
                log::info!("signal_v2: running immediate self-check for host {}", my_id);
                out_tx
                    .send(OutFrame::QueryOnline(vec![my_id.clone()]))
                    .await
                    .map_err(|_| anyhow!("signal_v2 WSS writer closed"))?;
                pending_queries.push_back(PendingQuery::SelfCheck);
                if pending_queries.len() > 8 {
                    pending_queries.pop_front();
                }
            }
            _ = keepalive.tick() => {
                match SignalV2Config::from_env() {
                    None => {
                        log::info!("signal_v2: disabled or switched to rustdesk-native; closing host listener");
                        return Ok(());
                    }
                    Some(latest) if latest != *cfg => {
                        log::info!(
                            "signal_v2: server or key config changed ({} -> {}); reconnecting immediately",
                            cfg.signal_addr,
                            latest.signal_addr
                        );
                        return Ok(());
                    }
                    _ => {}
                }
                out_tx
                    .send(OutFrame::Ping)
                    .await
                    .map_err(|_| anyhow!("signal_v2 WSS writer closed"))?;
                if awaiting_reply_since.is_none() {
                    awaiting_reply_since = Some(Instant::now());
                }
            }
            Some(q) = query_rx.recv() => {
                if q.reply.is_closed() {
                    continue;
                }
                // Do NOT arm `awaiting_reply_since` on online queries: a slow DO wakeup
                // or brief cross-border jitter must not tear down a recoverable host WSS.
                out_tx
                    .send(OutFrame::QueryOnline(q.ids))
                    .await
                    .map_err(|_| anyhow!("signal_v2 WSS writer closed"))?;
                pending_queries.push_back(PendingQuery::Client(q.reply));
                if pending_queries.len() > 8 {
                    pending_queries.pop_front();
                }
            }
            Some(s) = session_rx.recv() => {
                if s.reply.is_closed() {
                    continue;
                }
                // Do NOT arm `awaiting_reply_since` on peer session envelopes: an unresponsive
                // remote peer must never tear down our healthy host WSS.
                out_tx
                    .send(OutFrame::Envelope(s.env))
                    .await
                    .map_err(|_| anyhow!("signal_v2 WSS writer closed"))?;
                pending_sessions.push_back((s.peer_id, s.reply));
                if pending_sessions.len() > 8 {
                    pending_sessions.pop_front();
                }
            }
            frame_opt = frame_rx.recv() => {
                let res = frame_opt.ok_or_else(|| anyhow!("signal_v2 WSS reader closed"))?;
                awaiting_reply_since = None;
                match res? {
                    HostFrame::Pong => {}
                    HostFrame::OnlineResult(onlines) => {
                        while let Some(pending) = pending_queries.pop_front() {
                            match pending {
                                PendingQuery::SelfCheck => {
                                    if onlines.iter().any(|id| id == &my_id) {
                                        log::info!(
                                            "signal_v2: self-check verified host {} is online on {}",
                                            my_id,
                                            cfg.signal_addr
                                        );
                                    } else {
                                        bail!(
                                            "signal_v2: self-check detected host {} missing from {} registry; reconnecting to re-authenticate",
                                            my_id,
                                            cfg.signal_addr
                                        );
                                    }
                                    break;
                                }
                                PendingQuery::Client(tx) => {
                                    if !tx.is_closed() {
                                        let _ = tx.send(Ok(onlines));
                                        break;
                                    }
                                }
                            }
                        }
                    }
                    HostFrame::Offline(offline_id) => {
                        let idx = if !offline_id.is_empty() {
                            pending_sessions
                                .iter()
                                .position(|(id, tx)| id == &offline_id && !tx.is_closed())
                        } else {
                            None
                        };
                        if let Some(i) = idx {
                            if let Some((_, tx)) = pending_sessions.remove(i) {
                                let _ = tx.send(Ok(None));
                            }
                        } else {
                            while let Some((_, tx)) = pending_sessions.pop_front() {
                                if !tx.is_closed() {
                                    let _ = tx.send(Ok(None));
                                    break;
                                }
                            }
                        }
                    }
                    HostFrame::Envelope(env) => {
                        // Agile PQC replies carry the `SRPY` prefix; classical X25519 replies
                        // have `REPLY_KEM_BLOB_LEN`. Never let a late/timed-out reply fall
                        // through to the incoming host handler.
                        if is_reply_envelope(&env) {
                            let idx = pending_sessions
                                .iter()
                                .position(|(id, tx)| id == &env.from_id && !tx.is_closed());
                            if let Some(i) = idx {
                                if let Some((_, tx)) = pending_sessions.remove(i) {
                                    let _ = tx.send(Ok(Some(env)));
                                }
                            } else {
                                log::debug!(
                                    "signal_v2: discarding late reply from {} (msg_id={})",
                                    env.from_id,
                                    env.msg_id
                                );
                            }
                            continue;
                        }
                        // Spawn incoming host request handling with the latest live config so
                        // newly saved BYOR Relay server/key settings take effect immediately.
                        let server_req = server.clone();
                        let cfg_req = SignalV2Config::from_env().unwrap_or_else(|| cfg.clone());
                        let my_id_req = my_id.clone();
                        let out_tx_req = out_tx.clone();
                        tokio::spawn(async move {
                            handle_incoming_host_request(server_req, cfg_req, my_id_req, out_tx_req, env).await;
                        });
                    }
                }
            }
        }
    }
}

async fn handle_incoming_host_request(
    server: ServerPtr,
    cfg: SignalV2Config,
    my_id: String,
    out_tx: mpsc::Sender<OutFrame>,
    req: SignalEnvelope,
) {
        log::info!(
            "signal_v2: host received request from {} (msg_id={}, suite={:?})",
            req.from_id,
            req.msg_id,
            req.suite_id
        );
        if Config::get_option("solunar-allow-control") == "N" {
            log::info!("signal_v2: ignored incoming request (solunar-allow-control=N)");
            return;
        }
        if req.from_id == my_id {
            log::warn!("signal_v2: rejected incoming request with spoofed self from_id={}", req.from_id);
            return;
        }
        let _permit = match host_request_semaphore().try_acquire() {
            Ok(p) => p,
            Err(_) => {
                log::warn!(
                    "signal_v2: dropped incoming request from {} (concurrency cap={} reached)",
                    req.from_id,
                    HOST_REQ_MAX_CONCURRENT
                );
                return;
            }
        };
        if let Err(reason) = host_request_limiter().lock().unwrap().check_and_record(
            &req.from_id,
            req.msg_id,
            req.ts_ms,
            req.ts_ms.saturating_add(req.ttl_ms as u64),
            Instant::now(),
            now_ms(),
        ) {
            log::warn!(
                "signal_v2: rejected incoming request from {} (msg_id={}): {}",
                req.from_id,
                req.msg_id,
                reason
            );
            return;
        }
        let (sk_bytes, pk_bytes) = Config::get_key_pair();
        let (Some(host_sk), Some(host_pk)) = (
            sign::SecretKey::from_slice(&sk_bytes),
            sign::PublicKey::from_slice(&pk_bytes),
        ) else {
            log::warn!("signal_v2: host Ed25519 key pair missing/invalid; cannot accept v2 request");
            return;
        };

        let local_ip = discover_local_ip_for(&cfg.signal_addr);
        let mut direct_endpoints = Vec::new();

        // 1) Ephemeral direct TCP listeners (IPv4 + optional global IPv6) for zero-Relay direct sessions.
        let direct_tcp_listener = match TcpListener::bind("0.0.0.0:0").await {
            Ok(listener) => {
                if let (Some(ip), Ok(addr)) = (local_ip, listener.local_addr()) {
                    if ip.is_ipv4() {
                        direct_endpoints.push(format!("tcp://{ip}:{}", addr.port()));
                    }
                }
                Some(listener)
            }
            Err(err) => {
                log::warn!("signal_v2: failed to bind direct TCP listener: {err}");
                None
            }
        };
        let direct_tcp_listener_v6 = if !is_local_signal_addr(&cfg.signal_addr) {
            let global_v6 = local_global_ipv6_addrs();
            if !global_v6.is_empty() {
                match TcpListener::bind("[::]:0").await {
                    Ok(listener) => {
                        if let Ok(addr) = listener.local_addr() {
                            for ip in global_v6 {
                                let ep = format!("tcp://[{ip}]:{}", addr.port());
                                if !direct_endpoints.contains(&ep) {
                                    direct_endpoints.push(ep);
                                }
                            }
                        }
                        Some(listener)
                    }
                    Err(err) => {
                        log::debug!("signal_v2: failed to bind direct IPv6 TCP listener: {err}");
                        None
                    }
                }
            } else {
                None
            }
        } else {
            None
        };

        let ctrl_udp_candidates = parse_csv_socket_addrs(&req.ciphertext);
        let ctrl_relay_hint = parse_ctrl_relay_hint(&req.ciphertext);

        // 2a + 3) Run UDP STUN/UPnP candidate preparation AND optional Relay v2 parking
        // CONCURRENTLY (with Relay capped at 2.2s) so an unreachable/slow Relay NEVER
        // blocks the host's signaling reply or causes controller reply timeouts.
        // If the host has no local relay configured, fall back to a signed short-lived
        // `RelayTicket` hint provided by the controller (never transmitting `relay_secret`).
        let exp_ms = now_ms() + RELAY_TOKEN_TTL_MS;
        let udp_prep_fut = prepare_direct_udp_punch(&cfg.signal_addr, local_ip, "host");
        let relay_park_fut = async {
            let (relay_endpoint, park_exp_ms, park_token, from_ctrl_hint) = if cfg.has_relay_auth() {
                let ep = if cfg.relay_addr.contains("://") {
                    cfg.relay_addr.clone()
                } else {
                    format!("tcp://{}", cfg.relay_addr)
                };
                let tok = sign_relay_token(&cfg.relay_secret, &my_id, exp_ms).to_vec();
                (ep, exp_ms, tok, false)
            } else if let Some(hint) = ctrl_relay_hint {
                log::info!(
                    "signal_v2: host has no local relay configured; using controller-supplied Relay v2 hint ({})",
                    hint.endpoint
                );
                (hint.endpoint, hint.expires_at_ms, hint.token, true)
            } else {
                return (None, None, None);
            };
            let connect_res = timeout(
                HOST_RELAY_PARK_TIMEOUT,
                RelayConn::connect(&relay_endpoint, "Solunar Relay v2 (host)"),
            )
            .await;
            let Ok(Ok(mut host_rel)) = connect_res else {
                log::warn!(
                    "signal_v2: Solunar Relay v2 unreachable/slow ({}, ctrl_hint={}, budget={}ms); continuing direct-only",
                    relay_endpoint,
                    from_ctrl_hint,
                    HOST_RELAY_PARK_TIMEOUT.as_millis()
                );
                return (None, None, Some("unreachable"));
            };
            match host_rel
                .send_handshake(RELAY_HOST_REGISTER, &my_id, park_exp_ms, &park_token)
                .await
            {
                Ok(()) => {
                    let ticket = RelayTicket {
                        endpoint: relay_endpoint,
                        expires_at_ms: park_exp_ms,
                        token: park_token,
                    };
                    (Some(host_rel), Some(ticket), None)
                }
                Err(err) => {
                    log::warn!("signal_v2: Solunar Relay v2 registration failed ({err}); continuing direct-only");
                    (None, None, Some("auth"))
                }
            }
        };
        let (direct_kcp_udp, (parked_relay, ticket, relay_err_reason)) =
            tokio::join!(udp_prep_fut, relay_park_fut);

        if let Some(reason) = relay_err_reason {
            direct_endpoints.push(format!("{RELAY_ERR_PREFIX}{reason}"));
        }

        if let Some(prepared) = direct_kcp_udp.as_ref() {
            for addr in prepared.all_candidates() {
                let s = format!("udp://{addr}");
                if !direct_endpoints.contains(&s) {
                    direct_endpoints.push(s);
                }
            }
        }

        // 2b) Optional MBB probe responder socket (only needed when Relay fallback is active).
        let direct_udp = if ticket.is_some() {
            match UdpSocket::bind("0.0.0.0:0").await {
                Ok(sock) => match require_udp_physical_nic(&sock) {
                    Ok(nic) => {
                        if let Some(nic) = nic {
                            log::info!("signal_v2: mbb bound host probe UDP to physical NIC {nic}");
                        }
                        if let (Some(ip), Ok(addr)) = (local_ip, sock.local_addr()) {
                            direct_endpoints.push(SocketAddr::new(ip, addr.port()).to_string());
                        }
                        Some(sock)
                    }
                    Err(err) => {
                        log::warn!("signal_v2: mbb host {err}");
                        None
                    }
                },
                Err(_) => None,
            }
        } else {
            None
        };

        let reply_payload = V2ReplyPayload {
            ticket,
            direct_endpoints: direct_endpoints.clone(),
        };
        let (kem_blob, ciphertext) = match seal_host_reply_for_suite(
            req.suite_id,
            &req.from_id,
            &my_id,
            req.msg_id,
            &req.kem_blob,
            &host_sk,
            &host_pk,
            &reply_payload,
        ) {
            Ok(v) => v,
            Err(err) => {
                log::warn!("signal_v2: rejected incoming request from {}: {err}", req.from_id);
                return;
            }
        };

        if let Some(sock) = direct_udp {
            log::info!(
                "signal_v2: mbb listening for direct UDP probe candidates={:?} (peer={})",
                direct_endpoints,
                req.from_id
            );
            spawn_host_direct_probe_responder(sock, req.from_id.clone());
        }

        let reply = SignalEnvelope {
            to_id: req.from_id.clone(),
            from_id: my_id.clone(),
            msg_id: now_ms(),
            ts_ms: now_ms(),
            ttl_ms: 5_000,
            suite_id: req.suite_id,
            sig_alg: SigAlg::Ed25519,
            kem_blob,
            ciphertext,
        };
        if out_tx.send(OutFrame::Envelope(reply)).await.is_err() {
            log::warn!(
                "signal_v2: failed to queue host reply to {} (WSS writer closed)",
                req.from_id
            );
            return;
        }

        let accepted = Arc::new(AtomicBool::new(false));
        let (ctrl_v4_candidates, ctrl_v6_candidates) = split_udp_v4_v6(&ctrl_udp_candidates);
        if let Some(prepared) = direct_kcp_udp {
            let PreparedUdpPunch {
                primary,
                extras,
                primary_v6,
                port_symmetric,
                ..
            } = prepared;
            if let Some(plan_v4) = build_signal_v2_punch_plan(&ctrl_v4_candidates, port_symmetric, extras) {
                let server_udp = server.clone();
                let peer_id_udp = req.from_id.clone();
                let accepted_udp = accepted.clone();
                tokio::spawn(async move {
                    let win = match punch_candidates(primary, &plan_v4, true).await {
                        Ok(v) => v,
                        Err(err) => {
                            if !accepted_udp.load(Ordering::SeqCst) {
                                log::info!("signal_v2: host direct IPv4 UDP punch ended for {peer_id_udp}: {err}");
                            }
                            return;
                        }
                    };
                    if accepted_udp.load(Ordering::SeqCst) {
                        return;
                    }
                    let peer_addr = win.peer;
                    let kcp_udp = win.socket;
                    log::info!(
                        "signal_v2: host IPv4 UDP punch won {peer_addr} (path={}, probes={})",
                        win.path,
                        win.probes_sent
                    );
                    let is_wan = !is_lan_ip(peer_addr.ip()) && !peer_addr.ip().is_loopback();
                    let accept_res = if is_wan {
                        KcpStream::accept_with_options_peer(
                            kcp_udp.clone(),
                            peer_addr,
                            DIRECT_KCP_HANDSHAKE_TIMEOUT,
                            win.init,
                            kcp_options_for_peer(peer_addr),
                        )
                        .await
                    } else {
                        if let Err(err) = kcp_udp.connect(peer_addr).await {
                            log::warn!("signal_v2: host IPv4 UDP connect({peer_addr}) failed: {err}");
                            return;
                        }
                        KcpStream::accept_with_options(
                            kcp_udp.clone(),
                            DIRECT_KCP_HANDSHAKE_TIMEOUT,
                            win.init,
                            kcp_options_for_peer(peer_addr),
                        )
                        .await
                    };
                    let stream = match accept_res {
                        Ok(v) => v,
                        Err(err) => {
                            log::warn!("signal_v2: host IPv4 KCP accept({peer_addr}) failed: {err}");
                            return;
                        }
                    };
                    let final_peer = kcp_udp.peer_addr().unwrap_or(peer_addr);
                    if accepted_udp.swap(true, Ordering::SeqCst) {
                        return;
                    }
                    let mut meta = ConnectionMeta {
                        is_relay: false,
                        is_kcp: true,
                        is_lan: is_lan_ip(final_peer.ip()),
                        ..Default::default()
                    };
                    if cfg!(feature = "direct-input-lane") {
                        meta.kcp_input = Some(stream.0.sibling());
                    }
                    log::info!(
                        "signal_v2: accepting direct IPv4 UDP/KCP (E2E secured, zero-relay) session from {peer_id_udp} ({final_peer})"
                    );
                    if let Err(err) = crate::server::create_tcp_connection(
                        server_udp,
                        stream.1,
                        final_peer,
                        true,
                        meta,
                    )
                    .await
                    {
                        log::warn!("signal_v2: direct IPv4 UDP/KCP create_tcp_connection failed: {err}");
                    }
                });
            }
            if let (Some(sock_v6), Some(plan_v6)) = (primary_v6, build_signal_v2_punch_plan_v6(&ctrl_v6_candidates)) {
                let server_udp = server.clone();
                let peer_id_udp = req.from_id.clone();
                let accepted_udp = accepted.clone();
                tokio::spawn(async move {
                    let win = match punch_candidates(sock_v6, &plan_v6, true).await {
                        Ok(v) => v,
                        Err(err) => {
                            if !accepted_udp.load(Ordering::SeqCst) {
                                log::info!("signal_v2: host direct IPv6 UDP punch ended for {peer_id_udp}: {err}");
                            }
                            return;
                        }
                    };
                    if accepted_udp.load(Ordering::SeqCst) {
                        return;
                    }
                    let peer_addr = win.peer;
                    let kcp_udp = win.socket;
                    log::info!(
                        "signal_v2: host IPv6 UDP punch won {peer_addr} (path={}, probes={})",
                        win.path,
                        win.probes_sent
                    );
                    let is_wan = !is_lan_ip(peer_addr.ip()) && !peer_addr.ip().is_loopback();
                    let accept_res = if is_wan {
                        KcpStream::accept_with_options_peer(
                            kcp_udp.clone(),
                            peer_addr,
                            DIRECT_KCP_HANDSHAKE_TIMEOUT,
                            win.init,
                            kcp_options_for_peer(peer_addr),
                        )
                        .await
                    } else {
                        if let Err(err) = kcp_udp.connect(peer_addr).await {
                            log::warn!("signal_v2: host IPv6 UDP connect({peer_addr}) failed: {err}");
                            return;
                        }
                        KcpStream::accept_with_options(
                            kcp_udp.clone(),
                            DIRECT_KCP_HANDSHAKE_TIMEOUT,
                            win.init,
                            kcp_options_for_peer(peer_addr),
                        )
                        .await
                    };
                    let stream = match accept_res {
                        Ok(v) => v,
                        Err(err) => {
                            log::warn!("signal_v2: host IPv6 KCP accept({peer_addr}) failed: {err}");
                            return;
                        }
                    };
                    let final_peer = kcp_udp.peer_addr().unwrap_or(peer_addr);
                    if accepted_udp.swap(true, Ordering::SeqCst) {
                        return;
                    }
                    let mut meta = ConnectionMeta {
                        is_relay: false,
                        is_kcp: true,
                        is_lan: is_lan_ip(final_peer.ip()),
                        ..Default::default()
                    };
                    if cfg!(feature = "direct-input-lane") {
                        meta.kcp_input = Some(stream.0.sibling());
                    }
                    log::info!(
                        "signal_v2: accepting direct IPv6 UDP/KCP (E2E secured, zero-relay) session from {peer_id_udp} ({final_peer})"
                    );
                    if let Err(err) = crate::server::create_tcp_connection(
                        server_udp,
                        stream.1,
                        final_peer,
                        true,
                        meta,
                    )
                    .await
                    {
                        log::warn!("signal_v2: direct IPv6 UDP/KCP create_tcp_connection failed: {err}");
                    }
                });
            }
        }
        for listener in [direct_tcp_listener, direct_tcp_listener_v6].into_iter().flatten() {
            let server_direct = server.clone();
            let peer_id_direct = req.from_id.clone();
            let accepted_direct = accepted.clone();
            tokio::spawn(async move {
                let Ok(Ok((stream, peer_addr))) = timeout(DIRECT_ACCEPT_TTL, listener.accept()).await
                else {
                    return;
                };
                if accepted_direct.swap(true, Ordering::SeqCst) {
                    return;
                }
                let _ = stream.set_nodelay(true);
                let local_addr: SocketAddr = stream
                    .local_addr()
                    .unwrap_or_else(|_| "0.0.0.0:0".parse().unwrap());
                let meta = ConnectionMeta {
                    is_relay: false,
                    ..Default::default()
                };
                log::info!(
                    "signal_v2: accepting direct (E2E secured, zero-relay) desktop session from {peer_id_direct} ({peer_addr})"
                );
                if let Err(err) = crate::server::create_tcp_connection(
                    server_direct,
                    Stream::from(stream, local_addr),
                    peer_addr,
                    true,
                    meta,
                )
                .await
                {
                    log::warn!("signal_v2: direct create_tcp_connection failed: {err}");
                }
            });
        }

        if let Some(mut host_rel) = parked_relay {
            let server_cloned = server.clone();
            let peer_id = req.from_id;
            let accepted_relay = accepted;
            tokio::spawn(async move {
                let status = match host_rel.read_status(DIRECT_ACCEPT_TTL).await {
                    Ok(s) => s,
                    Err(_) => {
                        if !accepted_relay.load(Ordering::SeqCst) {
                            log::warn!("signal_v2: host relay wait timed out for {peer_id}");
                        }
                        return;
                    }
                };
                if status != RELAY_OK {
                    log::warn!("signal_v2: host relay rejected for {peer_id} (status={status})");
                    return;
                }
                if accepted_relay.swap(true, Ordering::SeqCst) {
                    return;
                }
                let (stream, peer_addr) = host_rel.into_stream();
                let meta = ConnectionMeta {
                    is_relay: true,
                    ..Default::default()
                };
                log::info!(
                    "signal_v2: accepting E2E-secured desktop session from {peer_id} via Solunar Relay v2"
                );
                if let Err(err) = crate::server::create_tcp_connection(
                    server_cloned,
                    stream,
                    peer_addr,
                    true,
                    meta,
                )
                .await
                {
                    log::warn!("signal_v2: create_tcp_connection failed: {err}");
                }
            });
        }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sample_payload(direct_endpoints: &[&str]) -> V2ReplyPayload {
        V2ReplyPayload {
            ticket: Some(RelayTicket {
                endpoint: "tcp://127.0.0.1:21127".to_owned(),
                expires_at_ms: 1_800_000_000_000,
                token: vec![0x42; 32],
            }),
            direct_endpoints: direct_endpoints.iter().map(|s| (*s).to_owned()).collect(),
        }
    }

    fn make_reply(
        from_id: &str,
        host_id: &str,
        msg_id: u64,
        ctrl_pk: &box_::PublicKey,
        host_sk: &sign::SecretKey,
        host_pk: &sign::PublicKey,
        payload: &V2ReplyPayload,
    ) -> SignalEnvelope {
        let (kem_blob, ciphertext) =
            seal_host_reply(from_id, host_id, msg_id, &ctrl_pk.0, host_sk, host_pk, payload)
                .unwrap();
        SignalEnvelope {
            to_id: from_id.to_owned(),
            from_id: host_id.to_owned(),
            msg_id: msg_id + 1,
            ts_ms: msg_id + 1,
            ttl_ms: 5_000,
            suite_id: SuiteId::X25519,
            sig_alg: SigAlg::Ed25519,
            kem_blob,
            ciphertext,
        }
    }

    #[test]
    fn query_online_and_result_frames_roundtrip() {
        let ids = vec!["196496137".to_owned(), "173551113".to_owned()];
        let q = encode_query_online_frame(&ids);
        assert_eq!(q[0], FRAME_QUERY_ONLINE);
        assert_eq!(u16::from_be_bytes([q[1], q[2]]), 2);
        let mut r = q.clone();
        r[0] = FRAME_ONLINE_RESULT;
        assert_eq!(decode_online_result_frame(&r).unwrap(), ids);
    }

    #[test]
    fn signal_v2_defaults_on_and_respects_opt_out() {
        assert_eq!(
            resolve_signal_addr(None, "", None, None).as_deref(),
            Some(DEFAULT_SIGNAL_V2_URL),
        );
        assert_eq!(resolve_signal_addr(Some("0"), "", None, None), None);
        assert_eq!(resolve_signal_addr(Some("false"), "", None, None), None);
        assert_eq!(resolve_signal_addr(None, "N", None, None), None);
        assert_eq!(
            resolve_signal_addr(None, "", Some("127.0.0.1:21126"), None).as_deref(),
            Some("127.0.0.1:21126"),
        );
    }

    #[test]
    fn relay_token_is_deterministic_and_sensitive_to_inputs() {
        let secret = b"test-secret";
        let t1 = sign_relay_token(secret, "peer-a", 12345);
        let t2 = sign_relay_token(secret, "peer-a", 12345);
        let t3 = sign_relay_token(secret, "peer-b", 12345);
        let t4 = sign_relay_token(secret, "peer-a", 12346);
        assert_eq!(t1, t2);
        assert_ne!(t1, t3);
        assert_ne!(t1, t4);
    }

    #[test]
    fn signal_access_token_is_deterministic_and_sensitive_to_inputs() {
        let secret = b"signal-secret";
        let nonce = [0x11u8; 32];
        let pk = [0x22u8; 32];
        let t1 = sign_signal_access_token(secret, "peer-a", &nonce, &pk);
        let t2 = sign_signal_access_token(secret, "peer-a", &nonce, &pk);
        let t3 = sign_signal_access_token(b"other-secret", "peer-a", &nonce, &pk);
        let t4 = sign_signal_access_token(secret, "peer-b", &nonce, &pk);
        let t5 = sign_signal_access_token(secret, "peer-a", &[0x33u8; 32], &pk);
        assert_eq!(t1, t2);
        assert_ne!(t1, t3);
        assert_ne!(t1, t4);
        assert_ne!(t1, t5);
    }

    #[test]
    fn normalize_v2_endpoint_preserves_wss_ws_and_defaults_tcp_port() {
        assert_eq!(
            normalize_v2_endpoint("wss://localhost/relay", 21127),
            "wss://localhost/relay"
        );
        assert_eq!(
            normalize_v2_endpoint("ws://127.0.0.1:21127/relay", 21127),
            "ws://127.0.0.1:21127/relay"
        );
        assert_eq!(
            normalize_v2_endpoint("127.0.0.1", 21127),
            "127.0.0.1:21127"
        );
        assert_eq!(
            normalize_v2_endpoint("127.0.0.1:21127", 21127),
            "127.0.0.1:21127"
        );
    }

    #[test]
    fn extract_host_port_handles_wss_ws_tcp_and_bare() {
        assert_eq!(
            extract_host_port("wss://solunardesk.chuakhunngan.uk"),
            "solunardesk.chuakhunngan.uk:443"
        );
        assert_eq!(
            extract_host_port("wss://solunardesk.chuakhunngan.uk/signal"),
            "solunardesk.chuakhunngan.uk:443"
        );
        assert_eq!(extract_host_port("tcp://127.0.0.1:21126"), "127.0.0.1:21126");
        assert_eq!(extract_host_port("192.168.0.148:21126"), "192.168.0.148:21126");
    }

    #[test]
    fn v2_reply_payload_roundtrip_multiple_candidates_and_legacy_decode() {
        let multi = sample_payload(&["192.168.0.195:50000", "203.0.113.10:54321"]);
        let enc = multi.encode().unwrap();
        assert_eq!(V2ReplyPayload::decode(&enc).unwrap(), multi);

        let none = sample_payload(&[]);
        assert_eq!(V2ReplyPayload::decode(&none.encode().unwrap()).unwrap(), none);

        let legacy_raw = multi.ticket.as_ref().unwrap().encode().unwrap();
        assert_eq!(
            V2ReplyPayload::decode(&legacy_raw).unwrap(),
            V2ReplyPayload {
                ticket: multi.ticket,
                direct_endpoints: Vec::new()
            }
        );
    }

    #[test]
    fn e2e_reply_seal_open_roundtrip() {
        let (ctrl_pk, ctrl_sk) = box_::gen_keypair();
        let (host_pk, host_sk) = sign::gen_keypair();
        let payload = sample_payload(&["127.0.0.1:45678"]);
        let reply = make_reply("ctrl-1:c:1", "host-1", 1001, &ctrl_pk, &host_sk, &host_pk, &payload);
        let (opened, verified_pk) =
            open_host_reply("ctrl-1:c:1", "host-1", 1001, &ctrl_pk, &ctrl_sk, &reply).unwrap();
        assert_eq!(opened, payload);
        assert_eq!(verified_pk, host_pk);
    }

    #[test]
    fn e2e_reply_rejects_tampered_signature_ciphertext_key_and_binding() {
        let (ctrl_pk, ctrl_sk) = box_::gen_keypair();
        let (_other_pk, other_sk) = box_::gen_keypair();
        let (host_pk, host_sk) = sign::gen_keypair();
        let reply = make_reply(
            "ctrl-1:c:1",
            "host-1",
            1001,
            &ctrl_pk,
            &host_sk,
            &host_pk,
            &sample_payload(&[]),
        );

        let mut bad_sig = reply.clone();
        let last = bad_sig.kem_blob.len() - 1;
        bad_sig.kem_blob[last] ^= 0xFF;
        assert!(open_host_reply("ctrl-1:c:1", "host-1", 1001, &ctrl_pk, &ctrl_sk, &bad_sig).is_err());

        let mut bad_ct = reply.clone();
        let last_ct = bad_ct.ciphertext.len() - 1;
        bad_ct.ciphertext[last_ct] ^= 0x01;
        assert!(open_host_reply("ctrl-1:c:1", "host-1", 1001, &ctrl_pk, &ctrl_sk, &bad_ct).is_err());

        assert!(open_host_reply("ctrl-1:c:1", "host-1", 1001, &ctrl_pk, &other_sk, &reply).is_err());
        assert!(open_host_reply("ctrl-1:c:1", "host-2", 1001, &ctrl_pk, &ctrl_sk, &reply).is_err());
        assert!(open_host_reply("ctrl-2:c:1", "host-1", 1001, &ctrl_pk, &ctrl_sk, &reply).is_err());
        assert!(open_host_reply("ctrl-1:c:1", "host-1", 9999, &ctrl_pk, &ctrl_sk, &reply).is_err());
    }

    #[test]
    fn split_direct_candidates_separates_tcp_udp_and_mbb() {
        let input = vec![
            "tcp://192.168.0.195:51234".to_owned(),
            "udp://192.168.0.195:51235".to_owned(),
            "udp://203.0.113.10:54321".to_owned(),
            "192.168.0.195:51236".to_owned(),
        ];
        let (tcp, udp_kcp, mbb) = split_direct_candidates(&input);
        assert_eq!(tcp, vec!["192.168.0.195:51234"]);
        assert_eq!(
            udp_kcp,
            vec![
                "192.168.0.195:51235".parse::<SocketAddr>().unwrap(),
                "203.0.113.10:54321".parse::<SocketAddr>().unwrap(),
            ]
        );
        assert_eq!(mbb, vec!["192.168.0.195:51236"]);
    }

    #[test]
    fn udp_kcp_direct_punch_and_stream_roundtrip_over_loopback() {
        let rt = tokio::runtime::Runtime::new().unwrap();
        rt.block_on(async {
            let host_sock = Arc::new(UdpSocket::bind("127.0.0.1:0").await.unwrap());
            let ctrl_sock = Arc::new(UdpSocket::bind("127.0.0.1:0").await.unwrap());
            let host_addr = host_sock.local_addr().unwrap();
            let ctrl_addr = ctrl_sock.local_addr().unwrap();

            let host_task = tokio::spawn(async move {
                let plan = build_signal_v2_punch_plan(&[ctrl_addr], false, Vec::new()).unwrap();
                let win = punch_candidates(host_sock, &plan, true).await.unwrap();
                let sock = win.socket;
                sock.connect(win.peer).await.unwrap();
                let (_kcp, _stream) = KcpStream::accept(sock, Duration::from_secs(3), win.init)
                    .await
                    .unwrap();
                win.peer
            });

            let plan = build_signal_v2_punch_plan(&[host_addr], false, Vec::new()).unwrap();
            let win = punch_candidates(ctrl_sock, &plan, false).await.unwrap();
            assert_eq!(win.peer, host_addr);
            let sock = win.socket;
            sock.connect(win.peer).await.unwrap();
            let (_kcp, _stream) = KcpStream::connect(sock, Duration::from_secs(3))
                .await
                .unwrap();
            let seen_ctrl = host_task.await.unwrap();
            assert_eq!(seen_ctrl, ctrl_addr);
        });
    }

    #[test]
    fn multi_egress_punch_plan_includes_lan_pool_ips_and_birthday_spray() {
        let lan: SocketAddr = "192.168.0.195:50000".parse().unwrap();
        let pub1: SocketAddr = "198.51.100.10:50953".parse().unwrap();
        let pub2: SocketAddr = "203.0.113.20:50953".parse().unwrap();
        let plan = build_signal_v2_punch_plan(&[lan, pub1, pub2], false, Vec::new()).unwrap();
        assert_eq!(plan.lan, vec![lan]);
        assert!(plan.exact.contains(&pub1));
        assert!(plan.exact.contains(&pub2));
        assert!(plan.predicted.len() >= 16);

        // Port-symmetric local NAT must suppress port spray on peer destinations.
        let sym_plan = build_signal_v2_punch_plan(&[lan, pub1, pub2], true, Vec::new()).unwrap();
        assert!(sym_plan.predicted.is_empty());
        assert!(sym_plan.exact.contains(&pub1));
        assert!(sym_plan.exact.contains(&pub2));
    }

    #[test]
    fn zero_relay_reply_payload_roundtrip() {
        let payload = V2ReplyPayload {
            ticket: None,
            direct_endpoints: vec!["tcp://192.168.0.195:51234".to_owned()],
        };
        let encoded = payload.encode().unwrap();
        assert_eq!(V2ReplyPayload::decode(&encoded).unwrap(), payload);
    }

    #[test]
    fn pqc_fips203_reply_seal_open_roundtrip_and_reply_detection() {
        let ctrl_kem = ControllerSignalKem::new_default().unwrap();
        assert_eq!(ctrl_kem.suite_id(), SuiteId::X25519MlKem768);
        let req_env = SignalEnvelope {
            to_id: "host-pqc".to_owned(),
            from_id: "ctrl-pqc".to_owned(),
            msg_id: 2026,
            ts_ms: 2026,
            ttl_ms: 5_000,
            suite_id: ctrl_kem.suite_id(),
            sig_alg: SigAlg::Ed25519,
            kem_blob: ctrl_kem.request_kem_blob(),
            ciphertext: b"192.168.1.10:50000".to_vec(),
        };
        assert!(!is_reply_envelope(&req_env));

        let (host_pk, host_sk) = sign::gen_keypair();
        let payload = sample_payload(&["udp://192.168.1.20:51000", "tcp://192.168.1.20:51001"]);
        let (kem_blob, ciphertext) = seal_host_reply_for_suite(
            req_env.suite_id,
            &req_env.from_id,
            &req_env.to_id,
            req_env.msg_id,
            &req_env.kem_blob,
            &host_sk,
            &host_pk,
            &payload,
        )
        .unwrap();
        let reply_env = SignalEnvelope {
            to_id: req_env.from_id.clone(),
            from_id: req_env.to_id.clone(),
            msg_id: 2027,
            ts_ms: 2027,
            ttl_ms: 5_000,
            suite_id: req_env.suite_id,
            sig_alg: SigAlg::Ed25519,
            kem_blob,
            ciphertext,
        };
        assert!(is_reply_envelope(&reply_env));
        let wire = reply_env.encode().unwrap();
        let decoded_env = SignalEnvelope::decode(&wire).unwrap();
        assert!(is_reply_envelope(&decoded_env));

        let (opened, verified_pk) = open_host_reply_for_suite(
            &req_env.from_id,
            &req_env.to_id,
            req_env.msg_id,
            &ctrl_kem,
            &decoded_env,
        )
        .unwrap();
        assert_eq!(opened, payload);
        assert_eq!(verified_pk, host_pk);
    }

    #[test]
    fn pqc_fips203_reply_rejects_tamper_downgrade_and_wrong_key() {
        let ctrl_kem = ControllerSignalKem::new_default().unwrap();
        let other_ctrl_kem = ControllerSignalKem::new_default().unwrap();
        let (host_pk, host_sk) = sign::gen_keypair();
        let payload = sample_payload(&["udp://10.0.0.5:40000"]);
        let (kem_blob, ciphertext) = seal_host_reply_for_suite(
            SuiteId::X25519MlKem768,
            "ctrl-1",
            "host-1",
            777,
            &ctrl_kem.request_kem_blob(),
            &host_sk,
            &host_pk,
            &payload,
        )
        .unwrap();
        let reply = SignalEnvelope {
            to_id: "ctrl-1".to_owned(),
            from_id: "host-1".to_owned(),
            msg_id: 778,
            ts_ms: 778,
            ttl_ms: 5_000,
            suite_id: SuiteId::X25519MlKem768,
            sig_alg: SigAlg::Ed25519,
            kem_blob,
            ciphertext,
        };

        // Tampered Ed25519 signature
        let mut bad_sig = reply.clone();
        let last = bad_sig.kem_blob.len() - 1;
        bad_sig.kem_blob[last] ^= 0xAA;
        assert!(open_host_reply_for_suite("ctrl-1", "host-1", 777, &ctrl_kem, &bad_sig).is_err());

        // Tampered ML-KEM-768 ciphertext inside server_hello
        let mut bad_kem = reply.clone();
        bad_kem.kem_blob[40] ^= 0x55;
        assert!(open_host_reply_for_suite("ctrl-1", "host-1", 777, &ctrl_kem, &bad_kem).is_err());

        // Tampered AES-256-GCM ciphertext
        let mut bad_ct = reply.clone();
        let last_ct = bad_ct.ciphertext.len() - 1;
        bad_ct.ciphertext[last_ct] ^= 0x01;
        assert!(open_host_reply_for_suite("ctrl-1", "host-1", 777, &ctrl_kem, &bad_ct).is_err());

        // Suite downgrade attempt
        let mut downgrade = reply.clone();
        downgrade.suite_id = SuiteId::X25519;
        assert!(open_host_reply_for_suite("ctrl-1", "host-1", 777, &ctrl_kem, &downgrade).is_err());

        // Wrong controller key / wrong msg_id / wrong host_id
        assert!(open_host_reply_for_suite("ctrl-1", "host-1", 777, &other_ctrl_kem, &reply).is_err());
        assert!(open_host_reply_for_suite("ctrl-1", "host-1", 999, &ctrl_kem, &reply).is_err());
        assert!(open_host_reply_for_suite("ctrl-1", "host-2", 777, &ctrl_kem, &reply).is_err());
    }

    #[test]
    fn fips207_reserved_suites_dispatch_cleanly() {
        let (host_pk, host_sk) = sign::gen_keypair();
        let payload = sample_payload(&[]);
        for suite in [SuiteId::X25519HqcReserved, SuiteId::MlKem768HqcReserved] {
            let err = seal_host_reply_for_suite(
                suite,
                "ctrl-207",
                "host-207",
                1,
                &[0u8; 64],
                &host_sk,
                &host_pk,
                &payload,
            )
            .unwrap_err();
            assert!(err.to_string().contains("FIPS 207"));

            let mut hqc_reply_blob = REPLY_KEM_MAGIC.to_vec();
            hqc_reply_blob.extend_from_slice(&[0xCD; 8192]);
            let hqc_reply = SignalEnvelope {
                to_id: "ctrl-207".to_owned(),
                from_id: "host-207".to_owned(),
                msg_id: 2,
                ts_ms: 2,
                ttl_ms: 5_000,
                suite_id: suite,
                sig_alg: SigAlg::Ed25519,
                kem_blob: hqc_reply_blob,
                ciphertext: vec![0xEF; 64],
            };
            assert!(is_reply_envelope(&hqc_reply));
            let wire = hqc_reply.encode().unwrap();
            assert_eq!(SignalEnvelope::decode(&wire).unwrap(), hqc_reply);
        }
    }

    #[test]
    fn mbb_path_challenge_response_promotes_over_loopback_udp() {
        let rt = tokio::runtime::Runtime::new().unwrap();
        rt.block_on(async {
            let host_sock = UdpSocket::bind("127.0.0.1:0").await.unwrap();
            let target = host_sock.local_addr().unwrap();
            spawn_host_direct_probe_responder(host_sock, "ctrl-loop".to_owned());

            let ctrl_sock = UdpSocket::bind("127.0.0.1:0").await.unwrap();
            let nonce = [0x33u8; 16];
            let mut pm = PathManager::new_with_relay(1, Some(30));
            pm.start_direct_probe(DIRECT_PROBE_PATH_ID, target.ip(), nonce);

            let mut buf = [0u8; 1500];
            let mut promoted = false;
            for _ in 0..PathManager::DEFAULT_REQUIRED_ACKS {
                let pkt = encode_path_challenge_packet(
                    DIRECT_PROBE_PATH_ID,
                    nonce,
                    123,
                    PATH_PROBE_MTU_PAYLOAD,
                );
                ctrl_sock.send_to(&pkt, target).await.unwrap();
                let (n, _) = timeout(Duration::from_secs(2), ctrl_sock.recv_from(&mut buf))
                    .await
                    .unwrap()
                    .unwrap();
                let (hdr, payload) = SlnpHeader::decode(&buf[..n]).unwrap();
                assert_eq!(hdr.pkt_type, PKT_PATH_RESPONSE);
                let ch = PathChallenge::decode(payload).unwrap();
                if matches!(
                    pm.on_path_response(ch.path_id, ch.nonce, 1),
                    PathDecision::PromoteToDirect { .. }
                ) {
                    promoted = true;
                }
            }
            assert!(promoted);
        });
    }

    #[test]
    fn parse_ws_host_port_handles_wss_ws_and_custom_ports() {
        assert_eq!(
            parse_ws_host_port(DEFAULT_SIGNAL_V2_URL),
            Some(("solunardesk.chuakhunngan.uk".to_owned(), 443))
        );
        let custom = "wss://solunardesk.chuakhunngan.uk:8443/v2?token=1".to_owned();
        assert_eq!(
            parse_ws_host_port(&custom),
            Some(("solunardesk.chuakhunngan.uk".to_owned(), 8443))
        );
        let ws_plain = format!("{}://{}:{}/ws", "ws", "127.0.0.1", 21126);
        assert_eq!(
            parse_ws_host_port(&ws_plain),
            Some(("127.0.0.1".to_owned(), 21126))
        );
        let v6_custom = format!("{}://[2001:db8::1]:9443/ws", "wss");
        assert_eq!(
            parse_ws_host_port(&v6_custom),
            Some(("2001:db8::1".to_owned(), 9443))
        );
        let v6_default = format!("{}://[2001:db8::1]/ws", "wss");
        assert_eq!(
            parse_ws_host_port(&v6_default),
            Some(("2001:db8::1".to_owned(), 443))
        );
        let tcp_url = format!("{}://127.0.0.1:21126", "tcp");
        assert_eq!(parse_ws_host_port(&tcp_url), None);
    }

    #[test]
    fn split_direct_candidates_and_v4_v6_separation_handles_ipv6() {
        let input = vec![
            format!("{}://192.168.0.195:51234", "tcp"),
            format!("{}://[240e:1234::1]:51235", "tcp"),
            format!("{}://203.0.113.10:54321", "udp"),
            format!("{}://[240e:1234::1]:54322", "udp"),
            format!("{}://198.18.0.9:54323", "udp"),
        ];
        let (tcp, udp, _) = split_direct_candidates(&input);
        assert_eq!(tcp, vec!["192.168.0.195:51234", "[240e:1234::1]:51235"]);
        let (v4, v6) = split_udp_v4_v6(&udp);
        assert_eq!(v4, vec!["203.0.113.10:54321".parse::<SocketAddr>().unwrap()]);
        assert_eq!(v6, vec!["[240e:1234::1]:54322".parse::<SocketAddr>().unwrap()]);
        let plan_v6 = build_signal_v2_punch_plan_v6(&v6).unwrap();
        assert_eq!(plan_v6.exact, v6);
        assert!(plan_v6.lan.is_empty());
    }

    #[test]
    fn ipv6_udp_kcp_direct_punch_roundtrip_over_loopback() {
        let rt = tokio::runtime::Runtime::new().unwrap();
        rt.block_on(async {
            let Ok(host_sock) = UdpSocket::bind("[::1]:0").await else {
                return;
            };
            let Ok(ctrl_sock) = UdpSocket::bind("[::1]:0").await else {
                return;
            };
            let host_sock = Arc::new(host_sock);
            let ctrl_sock = Arc::new(ctrl_sock);
            let host_addr = host_sock.local_addr().unwrap();
            let ctrl_addr = ctrl_sock.local_addr().unwrap();

            let host_plan = build_signal_v2_punch_plan_v6(&[ctrl_addr]).unwrap();
            let ctrl_plan = build_signal_v2_punch_plan_v6(&[host_addr]).unwrap();

            let host_task = tokio::spawn(async move {
                let win = punch_candidates(host_sock, &host_plan, true).await.unwrap();
                assert_eq!(win.peer, ctrl_addr);
                win.socket.connect(win.peer).await.unwrap();
                let (_kcp, mut stream) = KcpStream::accept(win.socket, Duration::from_secs(3), win.init)
                    .await
                    .unwrap();
                let msg = stream.next().await.unwrap().unwrap();
                assert_eq!(&msg[..], b"hello-v6-kcp");
            });

            let ctrl_win = punch_candidates(ctrl_sock, &ctrl_plan, false).await.unwrap();
            assert_eq!(ctrl_win.peer, host_addr);
            ctrl_win.socket.connect(ctrl_win.peer).await.unwrap();
            let (_kcp, mut stream) = KcpStream::connect(ctrl_win.socket, Duration::from_secs(3))
                .await
                .unwrap();
            stream.send_raw(b"hello-v6-kcp".to_vec()).await.unwrap();
            host_task.await.unwrap();
        });
    }

    #[test]
    #[ignore = "live network check against Cloudflare Signal v2 over physical NIC with TLS ECH"]
    fn live_bypass_tun_ech_connects_to_default_signal_v2() {
        let rt = tokio::runtime::Runtime::new().unwrap();
        rt.block_on(async {
            let t0 = Instant::now();
            let (host, port) = parse_ws_host_port(DEFAULT_SIGNAL_V2_URL).unwrap();
            let (ips, ech) = tokio::join!(
                resolve_host_v4_bypass_fake_ip(&host, Duration::from_secs(3)),
                resolve_host_ech_bypass_fake_ip(&host, Duration::from_secs(3)),
            );
            assert!(!ips.is_empty(), "bypass-TUN DNS returned no IPv4");
            let ech = ech.expect("bypass-TUN DNS HTTPS(65) returned no ECH config");
            let target = SocketAddr::new(IpAddr::V4(ips[0]), port);
            let (tcp, nic) = connect_tcp_to_physical_nic(target, Duration::from_secs(3))
                .await
                .expect("physical-NIC TCP connect failed");
            let ws = WsFramedStream::new_with_tcp_ech(
                DEFAULT_SIGNAL_V2_URL,
                tcp,
                Some(&ech),
                4000,
            )
            .await
            .expect("physical-NIC TLS ECH WSS handshake failed");
            let mut conn = SignalConn::Ws(ws);
            conn.write_register("ech-live-smoke-test", &[])
                .await
                .expect("Signal v2 register frame failed over ECH WSS");
            eprintln!(
                "LIVE ECH SUCCESS: physical NIC {nic} -> {target} (ech={} bytes) ready in {}ms",
                ech.len(),
                t0.elapsed().as_millis()
            );
        });
    }

    #[test]
    fn parse_tcp_host_port_handles_domain_v4_v6_and_invalid() {
        assert_eq!(
            parse_tcp_host_port("relay.example.test:443"),
            Some(("relay.example.test".to_owned(), 443))
        );
        assert_eq!(
            parse_tcp_host_port("198.51.100.10:21127"),
            Some(("198.51.100.10".to_owned(), 21127))
        );
        assert_eq!(
            parse_tcp_host_port("[2001:db8::1]:443"),
            Some(("2001:db8::1".to_owned(), 443))
        );
        assert_eq!(parse_tcp_host_port("198.51.100.10"), None);
        assert_eq!(parse_tcp_host_port("2001:db8::1:443"), None);
        assert_eq!(parse_tcp_host_port(""), None);
    }

    #[test]
    fn register_sig_payload_matches_spec() {
        let nonce = [0x11u8; 32];
        let pk = [0x22u8; 32];
        let p = build_register_sig_payload("123456789", &nonce, &pk);
        assert!(p.starts_with(b"SOLUNAR_SIG_V2_REG:"));
        let off = b"SOLUNAR_SIG_V2_REG:".len();
        assert_eq!(&p[off..off + 2], &(9u16).to_le_bytes());
        assert_eq!(&p[off + 2..off + 11], b"123456789");
        assert_eq!(&p[off + 11..off + 43], &nonce);
        assert_eq!(&p[off + 43..off + 75], &pk);
        assert_eq!(p.len(), off + 2 + 9 + 32 + 32);
    }

    #[test]
    fn host_request_limiter_blocks_replay_expiry_and_rate_flood() {
        let mut lim = HostRequestLimiter::default();
        let t0 = Instant::now();
        let now_ms = 1_700_000_000_000u64;

        // Expired envelope rejected.
        assert!(lim
            .check_and_record("peer-a:c:1", 1, now_ms - 120_000, now_ms - 100_000, t0, now_ms)
            .is_err());
        // Overlong TTL rejected.
        assert!(lim
            .check_and_record("peer-a:c:1", 2, now_ms, now_ms + 120_000, t0, now_ms)
            .is_err());
        // Valid request accepted.
        assert!(lim
            .check_and_record("peer-a:c:1", 10, now_ms, now_ms + 15_000, t0, now_ms)
            .is_ok());
        // Replay of same (from_id, msg_id) rejected.
        assert!(lim
            .check_and_record("peer-a:c:1", 10, now_ms, now_ms + 15_000, t0, now_ms)
            .is_err());
        // Rotating ephemeral suffixes under same base ID shares the rate bucket.
        for i in 2..=HOST_REQ_MAX_PER_PEER {
            assert!(lim
                .check_and_record(
                    &format!("peer-a:c:{i}"),
                    10 + i as u64,
                    now_ms,
                    now_ms + 15_000,
                    t0,
                    now_ms
                )
                .is_ok());
        }
        // Request exceeding HOST_REQ_MAX_PER_PEER within 30s window is blocked.
        let overflow_id = format!("peer-a:c:{}", HOST_REQ_MAX_PER_PEER + 1);
        let overflow_msg = 10 + (HOST_REQ_MAX_PER_PEER + 1) as u64;
        assert!(lim
            .check_and_record(&overflow_id, overflow_msg, now_ms, now_ms + 15_000, t0, now_ms)
            .is_err());
        // After window expires, allowed again.
        assert!(lim
            .check_and_record(
                &overflow_id,
                overflow_msg,
                now_ms,
                now_ms + 15_000,
                t0 + Duration::from_secs(31),
                now_ms
            )
            .is_ok());
    }

    #[test]
    fn verify_or_pin_host_pk_tofu_and_mismatch_rejection() {
        let peer_id = format!("solunar-pin-test-{}", now_ms());
        let (pk1, _sk1) = sign::gen_keypair();
        let (pk2, _sk2) = sign::gen_keypair();

        let _ = PeerConfig::clear_pinned_pk(&peer_id);
        // First contact pins pk1 (TOFU).
        assert!(verify_or_pin_host_pk(&peer_id, &pk1).is_ok());
        // Subsequent contact with same pk1 succeeds.
        assert!(verify_or_pin_host_pk(&peer_id, &pk1).is_ok());
        // Different key pk2 is rejected as possible MITM / ID hijack.
        assert!(verify_or_pin_host_pk(&peer_id, &pk2).is_err());
        // Cleanup test peer config file.
        PeerConfig::remove(&peer_id);
    }

    #[test]
    fn ctrl_relay_hint_roundtrip_and_csv_backward_compat() {
        let cfg = SignalV2Config {
            signal_addr: DEFAULT_SIGNAL_V2_URL.to_owned(),
            signal_secret: Vec::new(),
            relay_addr: "127.0.0.1:21127".to_owned(),
            relay_secret: b"unit-test-relay-key".to_vec(),
        };
        let hint = encode_ctrl_relay_hint(&cfg, "866473352").expect("hint should encode");
        assert!(hint.starts_with(CTRL_RELAY_HINT_PREFIX));
        assert!(!hint.contains("unit-test-relay-key"));

        let cands = vec!["27.42.89.31:1655".to_owned(), "27.42.89.31:53738".to_owned()];
        let wire = build_request_ciphertext(&cands, Some(&hint));
        // Older hosts only call `parse_csv_socket_addrs` and must cleanly ignore `relay_hint=`.
        let parsed_addrs = parse_csv_socket_addrs(&wire);
        assert_eq!(parsed_addrs.len(), 2);

        let parsed_hint = parse_ctrl_relay_hint(&wire).expect("hint should decode");
        assert_eq!(parsed_hint.endpoint, "tcp://127.0.0.1:21127");
        assert_eq!(parsed_hint.token.len(), 32);
        assert!(parsed_hint.expires_at_ms > now_ms());
    }

    #[test]
    fn relay_err_marker_is_extracted_and_excluded_from_mbb_candidates() {
        let eps = vec![
            "udp://202.86.172.227:58218".to_owned(),
            "relay_err:unreachable".to_owned(),
            "192.168.0.10:51234".to_owned(),
        ];
        assert_eq!(
            extract_relay_err_marker(&eps).as_deref(),
            Some("unreachable")
        );
        let (tcp, udp, mbb) = split_direct_candidates(&eps);
        assert!(tcp.is_empty());
        assert_eq!(udp.len(), 1);
        assert_eq!(mbb, vec!["192.168.0.10:51234"]);
    }
}
