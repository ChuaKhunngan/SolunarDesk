// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 SolunarDesk Contributors (ChuaKhunngan/SolunarDesk)

//! Thin launcher allowing independent deployment (`--mode signal|relay|signal+relay|stun`)
//! or single-host All-in-One (`--mode all`) without coupling the modules.

use std::net::SocketAddr;

use solunar_server::{relay_server, signal_server, stun_server};

fn print_help() {
    println!(
        "solunar-server {} — Solunar Signal v2 / BYOR Relay v2 / RFC 5389 STUN\n\
         \n\
         USAGE:\n\
           solunar-server [OPTIONS]\n\
         \n\
         OPTIONS:\n\
           --mode <signal|relay|signal+relay|stun|all>  Deployment role (default: all)\n\
           --signal-bind <IP:PORT>                      Signal v2 bind address (default: 0.0.0.0:21126)\n\
           --relay-bind <IP:PORT>                       Relay v2 bind address (default: 0.0.0.0:21127)\n\
           --stun-bind <IP:PORT>                        STUN bind address (default: 0.0.0.0:3478)\n\
           --signal-secret <SECRET>                     Optional Signal access key (or env SOLUNAR_SIGNAL_SECRET)\n\
           --relay-secret <SECRET>                      Relay HMAC secret (or env SOLUNAR_RELAY_SECRET)\n\
           -h, --help                                   Show this help message\n\
           -V, --version                                Show version\n\
         \n\
         ENVIRONMENT:\n\
           SOLUNAR_SIGNAL_SECRET       Optional access key required for Signal v2 registration\n\
           SOLUNAR_RELAY_SECRET        HMAC secret for BYOR Relay v2\n\
           SOLUNAR_RELAY_MAX_SESSIONS  Max concurrent relay sessions (default: 256)\n\
           SOLUNAR_SIGNAL_OWNERS_PATH  Persistent TSV path for Signal ID Ed25519 owners",
        env!("CARGO_PKG_VERSION")
    );
}

#[tokio::main]
async fn main() -> std::io::Result<()> {
    let mut mode = "all".to_string();
    let mut signal_addr: SocketAddr = "0.0.0.0:21126".parse().unwrap();
    let mut relay_addr: SocketAddr = "0.0.0.0:21127".parse().unwrap();
    let mut stun_addr: SocketAddr = "0.0.0.0:3478".parse().unwrap();
    let mut signal_secret = std::env::var("SOLUNAR_SIGNAL_SECRET").unwrap_or_default();
    let mut relay_secret = std::env::var("SOLUNAR_RELAY_SECRET").unwrap_or_default();

    let mut args = std::env::args().skip(1);
    while let Some(arg) = args.next() {
        match arg.as_str() {
            "-h" | "--help" => {
                print_help();
                return Ok(());
            }
            "-V" | "--version" => {
                println!("solunar-server {}", env!("CARGO_PKG_VERSION"));
                return Ok(());
            }
            "--mode" => {
                if let Some(v) = args.next() {
                    mode = v;
                }
            }
            "--signal-bind" => {
                if let Some(v) = args.next() {
                    signal_addr = v.parse().expect("invalid --signal-bind");
                }
            }
            "--relay-bind" => {
                if let Some(v) = args.next() {
                    relay_addr = v.parse().expect("invalid --relay-bind");
                }
            }
            "--stun-bind" => {
                if let Some(v) = args.next() {
                    stun_addr = v.parse().expect("invalid --stun-bind");
                }
            }
            "--signal-secret" => {
                if let Some(v) = args.next() {
                    signal_secret = v;
                }
            }
            "--relay-secret" => {
                if let Some(v) = args.next() {
                    relay_secret = v;
                }
            }
            other => {
                eprintln!("unknown option: {other}\n");
                print_help();
                std::process::exit(2);
            }
        }
    }

    let signal_auth_label = if signal_secret.is_empty() { "open" } else { "key-gated" };
    match mode.as_str() {
        "signal" => {
            let bound =
                signal_server::start_signal_with_secret(signal_addr, signal_secret.into_bytes())
                    .await?;
            println!("solunar-signal v2 listening on {bound} (WS + TCP auto-detect, auth={signal_auth_label})");
        }
        "relay" => {
            assert!(
                !relay_secret.is_empty(),
                "set SOLUNAR_RELAY_SECRET or --relay-secret when running relay"
            );
            let bound = relay_server::start_relay(relay_addr, relay_secret.into_bytes()).await?;
            println!("solunar-relay v2 listening on {bound} (WS + TCP auto-detect)");
        }
        "signal+relay" => {
            assert!(
                !relay_secret.is_empty(),
                "set SOLUNAR_RELAY_SECRET or --relay-secret when running signal+relay"
            );
            let s =
                signal_server::start_signal_with_secret(signal_addr, signal_secret.into_bytes())
                    .await?;
            let r = relay_server::start_relay(relay_addr, relay_secret.into_bytes()).await?;
            println!("solunar-server signal+relay: signal={s} (auth={signal_auth_label}) relay={r} (WS + TCP auto-detect)");
        }
        "stun" => {
            let bound = stun_server::start_stun(stun_addr).await?;
            println!("solunar-stun (RFC 5389) listening on {bound}");
        }
        "all" => {
            assert!(
                !relay_secret.is_empty(),
                "set SOLUNAR_RELAY_SECRET or --relay-secret when running all-in-one"
            );
            let s =
                signal_server::start_signal_with_secret(signal_addr, signal_secret.into_bytes())
                    .await?;
            let r = relay_server::start_relay(relay_addr, relay_secret.into_bytes()).await?;
            let u = stun_server::start_stun(stun_addr).await?;
            println!("solunar-server all-in-one: signal={s} (auth={signal_auth_label}) relay={r} stun={u}");
        }
        other => {
            eprintln!("unknown --mode {other} (expected signal|relay|signal+relay|stun|all)");
            std::process::exit(2);
        }
    }

    tokio::signal::ctrl_c().await?;
    Ok(())
}
