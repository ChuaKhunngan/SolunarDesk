// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 SolunarDesk Contributors (ChuaKhunngan/SolunarDesk)

//! Strictly independent server modules for SolunarDesk v2:
//! - [`signal_server`]: E2E blind-forwarding `Signal v2` router (zero access to payload or BYOR relay).
//! - [`relay_server`]: Standalone persistent Home-Relay (`BYOR Relay v2`), completely decoupled from signal.
//! - [`stun_server`]: Optional stateless RFC 5389 UDP STUN responder for private/air-gapped deployments.

pub mod relay_server;
pub mod signal_server;
pub mod stun_server;
pub(crate) mod ws;
