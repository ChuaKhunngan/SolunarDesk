# Solunar Pulse (`solunar-pulse` v2.0.1 / SLNP v2.0)

**Solunar Pulse** is SolunarDesk's pure-Rust, zero-Head-of-Line-blocking UDP transport engine (**SLNP v2.0** — *Solunar Low-Latency Network Protocol*). Built as a hot-swappable C-ABI v4 network plugin (`cdylib` + `rlib`) with zero C/`libclang` dependencies, it combines **default Hybrid Post-Quantum E2E encryption (`X25519 + ML-KEM-768`, NIST FIPS 203)**, a **4-lane QoS wire protocol**, a **flight-control-inspired 4 Hz congestion controller**, and **GF(256) sliding-window systematic RLNC FEC** to deliver sub-millisecond input responsiveness and stall-free 120–480 Hz desktop streaming over Gigabit LAN, Dual-Wi-Fi, and WAN links.

![Solunar Pulse Engine](../../docs/screenshots/08-pulse-engine.png)

> **Related Modules & Reports:**
> - **Full Transport Benchmark Methodology & Charts**: [`docs/TRANSPORT_BENCHMARK.md`](../../docs/TRANSPORT_BENCHMARK.md)
> - **Live Dual-Wi-Fi End-to-End Pipeline Benchmark (`2.13 GPix/s` / `475.7 fps` over SLNP v2.0 PQC)**: [`crates/solunar-hwcodec/README.md`](../solunar-hwcodec/README.md)
> - **Frame Pacing & Phase-Lock Loop (`ClientPhaseFeedback` consumer)**: [`crates/solunar-phase/`](../solunar-phase/)

---

## 1. Real-World & Controlled Benchmarks

### 1.1 `2560×1600 @ 120 Hz` Transport Benchmark Summary (SLNP vs. Direct TCP)

| Network Scenario | Target Bitrate | SLNP Throughput / FPS | SLNP Frame Gap (p50 / p95) | SLNP Max Stall (vs. Direct TCP) | Retransmit / FEC |
| :--- | :--- | :--- | :--- | :--- | :--- |
| **Wired Gigabit LAN** | `500 Mbps` | `499.6 Mbps` / **`120.3 fps`** | `8.32 ms` / `8.55 ms` | **`11.0 ms`** (`-48%` vs. `20.9 ms`) | `0.00%` retx, `0` stalls |
| **Dual-Wi-Fi (Clean RF)** | `200 Mbps` Auto | `39.3–41.3 Mbps` / **`120.4 fps`** | `7.04 ms` / `16.95 ms` | Smooth paced delivery | `0.02%` retx, `0%` FEC |
| **Dual-Wi-Fi (Busy RF)** | `20 Mbps` | `15.4 Mbps` / **`91.2 fps`** (`+31%` vs. `69.5 fps`) | `8.01 ms` / `35.21 ms` | **`76.7 ms`** (`-48%` vs. `149.0 ms`) | `0.06%` retx |
| **Dual-Wi-Fi (Busy RF)** | `60 Mbps` | `21.3 Mbps` / **`42.2 fps`** (`+45%` vs. `29.2 fps`) | `22.23 ms` / `45.12 ms` | **`90.6 ms`** (`-68%` vs. `280.3 ms`) | `0.00%` retx |

> **Live End-to-End PQC Streaming (`v0.7.0`)**: In real-world Dual-Wi-Fi streaming (`RTX 4060 Laptop dGPU` host → `Apple M1 Pro` viewer) with `SLNP v2.0 PQC` (`X25519 + ML-KEM-768` + `AES-256-GCM`) active, the full pipeline sustains **`2560×1600 @ 475.7 fps`** (`arr_p50 = 1.81 ms`, `jit = 1.29 ms`) and **`3840×2400 @ 230.9 fps`** (**`2.13 GPix/s`**, `arr_p50 = 2.88 ms`). See [`crates/solunar-hwcodec/README.md`](../solunar-hwcodec/README.md) for the sanitized live capture log.

### 1.2 Visual Benchmark Charts

| Real-World Throughput & Stall Stability | Input Control Latency (p95) |
| :---: | :---: |
| ![Real-World Benchmark](../../docs/charts/benchmark-real-world.svg) | ![Input Latency Benchmark](../../docs/charts/benchmark-latency.svg) |

| Wire Retransmit & FEC Overhead | 3-Lane WMM AC_VO QoS & UDP Batch TX |
| :---: | :---: |
| ![Wire Overhead Benchmark](../../docs/charts/benchmark-overhead.svg) | ![QoS Lanes Benchmark](../../docs/charts/benchmark-qos-lanes.svg) |

For the complete multi-version matrix (`v1.5.0` vs. `v1.6.0`+, coexistence QoS, and synthetic loss sweeps), see [`docs/TRANSPORT_BENCHMARK.md`](../../docs/TRANSPORT_BENCHMARK.md).

---

## 2. SLNP v2.0 Wire Protocol & 4-Lane Architecture

Defined in [`src/protocol.rs`](src/protocol.rs), SLNP v2.0 uses a compact **24-byte fixed header** (`SLNP_HEADER_LEN = 24`) with **`SLNP_MAX_PAYLOAD = 1320` bytes** so every datagram fits cleanly inside a standard 1500-byte Ethernet/Wi-Fi/PPPoE MTU with zero IP fragmentation.

### 2.1 Wire Header Layout (24 Bytes)

```text
 0       4     5        6       7     8         12        16         18         20         24
+-------+-----+--------+-------+-----+---------+---------+----------+----------+-----------+
| magic | ver | pkt_tp | lane  | flg |   seq   |  msg_id | frag_idx | frag_cnt |   ts_us   |
| "SLNP"|  1  |  u8    |  u8   | u8  | u32 LE  |  u32 LE |  u16 LE  |  u16 LE  |  u32 LE   |
+-------+-----+--------+-------+-----+---------+---------+----------+----------+-----------+
```

- **Framing & Capability Negotiation**: `SLNP_MAGIC = b"SLNP"`, `SLNP_VERSION = 1` on the wire, with v2.0 capabilities negotiated in `PKT_HELLO` / `PKT_HELLO_ACK` via `HELLO_FLAGS_V20`:
  - `HELLO_FLAG_EXT_SACK (1 << 0)` — 1024-bit Extended SACK (`140 B`, `[u64; 16]`) vs. legacy 256-bit SACK (`44 B`, `240` pkts max span).
  - `HELLO_FLAG_AUDIO_LANE (1 << 1)` — Independent unpaced audio lane.
  - `HELLO_FLAG_VIDEO_LANE (1 << 2)` — Dedicated GOP-safe video lane.
  - `HELLO_FLAG_PHASE_FEEDBACK (1 << 3)` — Piggybacked `ClientPhaseFeedback` on `PKT_PONG`.
  - `HELLO_FLAG_PQC_HYBRID (1 << 4)` — Hybrid Post-Quantum `X25519 + ML-KEM-768` handshake and stateless AEAD.
- **Packet Types**: `PKT_HELLO (0x01)`, `PKT_HELLO_ACK (0x02)`, `PKT_DATA (0x10)`, `PKT_FEC (0x11)`, `PKT_ACK (0x20)`, `PKT_NACK (0x21)`, `PKT_PING (0x30)`, `PKT_PONG (0x31)`, `PKT_LANE_OPEN (0x40)`, `PKT_LANE_OPEN_ACK (0x41)`.
- **`DATA` Flags**: `DATA_FLAG_KEYFRAME (1 << 0)`, `DATA_FLAG_DISCARDABLE (1 << 1)`, `DATA_FLAG_EXPLICIT_NONCE (1 << 2)`.

### 2.2 4-Lane QoS Isolation

| Lane ID | Constant | Priority & Scheduling | Transport Behavior |
| :---: | :--- | :--- | :--- |
| `0` | `LANE_PRIMARY` | Standard paced stream | General control/video stream when single-lane or fallback mode is used |
| `1` | `LANE_INPUT` | **Priority-0 (Unpaced)** | Bypasses video pacing queue; optional **2× redundant duplication** (`+2 ms`) under loss/jitter/WAN |
| `2` | `LANE_AUDIO` | **Priority-1 (Independent, Unpaced)** | Isolated from video bursts; coalesced ACK every `2 pkts` or `10 ms` with 1-RTT NACK recovery |
| `3` | `LANE_VIDEO` | **Paced + GOP-Safe** | Supports IDR fast-forward and discardable-frame drops without stalling input or audio |

### 2.3 Zero-Overhead `Solunar-Phase 2.0` Telemetry (`PKT_PONG`)

When `HELLO_FLAG_PHASE_FEEDBACK` is negotiated, the receiver attaches a **22-byte `ClientPhaseFeedback`** structure directly onto `PKT_PONG` (`PONG_FLAG_PHASE_FEEDBACK = 1 << 0`) via `set_outgoing_client_phase_feedback()` / `take_latest_client_phase_feedback()`. This delivers real-time viewer decode/display phase telemetry to `solunar-phase` with **zero extra UDP packets**.

---

## 3. Default Hybrid Post-Quantum E2E Encryption (NIST FIPS 203)

Implemented in [`src/crypto.rs`](src/crypto.rs) using pure-Rust audited primitives (`x25519-dalek`, `fips203`, `hkdf`, `sha2`, `aes-gcm`):

- **Supported KEM Suites (`KemSuite`)**:
  - `0x01` — `X25519` (classical fallback)
  - **`0x02` — `X25519MlKem768` (Default, NIST FIPS 203)** — Hybrid post-quantum key establishment combining classical ECDH with ML-KEM-768.
  - `0x03` — `X25519Hqc192` (reserved wire codepoint for planned NIST FIPS 207).
- **Single-MTU 1-RTT Handshake**:
  - `PKT_HELLO` payload: **`1217 bytes`** (`suite(1) | x25519_pk(32) | ml_kem_768_ek(1184)`).
  - `PKT_HELLO_ACK` payload: **`1121 bytes`** (`suite(1) | x25519_pk(32) | ml_kem_768_ct(1088)`).
  - Both packets fit cleanly inside the `1320 B` SLNP MTU — zero handshake fragmentation and zero extra RTTs.
- **Hybrid Key Schedule & Per-Lane PSK Binding**:
  - `HKDF-SHA256` derives per-direction 256-bit `AES-256-GCM` keys and 32-bit nonce salts from the 64-byte hybrid IKM (`x25519_ss || mlkem_ss`) bound to the SHA-256 handshake transcript hash.
  - `rekey(next_epoch)` ratchets epoch keys without a new KEM round-trip.
  - `mix_lane_psk(lane_id, psk_32)` cryptographically mixes upper-layer session PSKs into each lane's PQC key schedule.
- **Zero-HoL Stateless AEAD (`StatelessExplicitCipher`)**:
  - **96-bit explicit nonce**: `salt(4) | dir_lane(1) | key_epoch(1) | msg_id_48(6 BE)`.
  - **10-byte AAD**: `[dir_lane, key_epoch, flags, 0x00, msg_id_48]`.
  - Because every datagram carries its own explicit nonce/epoch identity, packet drops, reordering, or GOP IDR fast-forwards never desynchronize decryption state.
  - **Fail-Closed PQC Enforcement**: Protocol v2 enforces hybrid post-quantum encryption (`X25519 + ML-KEM-768`) fail-closed and rejects silent downgrades to legacy or unauthenticated handshakes.

---

## 4. Flight-Control-Inspired 4 Hz Congestion Engine & Loss Recovery

Implemented across [`src/bbr.rs`](src/bbr.rs), [`src/engine.rs`](src/engine.rs), and [`src/gf256.rs`](src/gf256.rs), the congestion controller operates across **`1,500 kbps`** (`MIN_BITRATE_KBPS`, with `LAN_FLOOR_BITRATE_KBPS = 6,000`) up to **`1,000,000 kbps`** (`MAX_BITRATE_KBPS`, 1 Gbps) and **`1,300,000 kbps`** (`MAX_PACING_KBPS`, 1.3 Gbps).

### 4.1 Hysteresis `LinkClass` Classifier & Transport Parameters

| Link Class | Detection Criteria | Inflight Cap | SACK Span | ACK Cadence | RTO Floor | Cruise / Brake / Severe `Q` | Pacer / FEC Policy |
| :--- | :--- | :--- | :---: | :---: | :---: | :---: | :--- |
| **`Wired`** | `RTprop < 1.5 ms`, `loss ≤ 0.2%` | `4 MB` | `960 pkts` | `16 pkts / 2 ms` | `180 ms` | `10 / 30 / 120 ms` | Bypasses cross-thread pacer; `0%` FEC |
| **`WiFiStrong`** | `RTprop ≤ 6 ms`, median `≤ 12 ms`, `loss < 0.5%` | `2.5×BDP` (`512 KB–2 MB`) | `768 pkts` | `16 pkts / 3 ms` | `260 ms` | `9 / 22 / 85 ms` | Bypasses pacer at `≥ 250 Mbps` uncongested |
| **`WiFi`** *(Weak/Congested)* | `2–25 ms` or 20 s cooldown after `< 35 Mbps` congestion | `2.5×BDP` (`256 KB–768 KB`) | `240 pkts` | `16 pkts / 5 ms` | `260 ms` *(AWDL guard)* | `8 / 20 / 80 ms` | SACK burst blend at `+12 ms` (vs. `+25 ms` strong) |
| **`Wan`** | `RTprop ≥ 25 ms` (exit `< 20 ms`) | `2.5×BDP` (`256 KB–2 MB`) | `512 pkts` | `16 pkts / 6 ms` | `180 ms` | `9 / 24 / 110 ms` | Adaptive RLNC FEC enabled |

> **macOS AWDL Scan Immunity**: On `WiFi` and `WiFiStrong`, the `260 ms` RTO floor absorbs 200–250 ms macOS AirDrop/AWDL off-channel radio scans without triggering spurious retransmission storms.

### 4.2 De-Biased `PING/PONG` Probes & 3-Zone Continuous Controller

- **Pure Physical-Link Probes**: Dedicated `PING/PONG` probes (`100 ms` during warmup or weak Wi-Fi; `250 ms` steady state) measure de-biased queueing delay `Q` and queue velocity `dQ/dt`, completely immune to 3–6 ms delayed-ACK aggregation and self-inflicted pacer queueing.
- **3-Zone Continuous Control Loop (4 Hz)**:
  1. **Clean Acceleration**: Time-normalized 2nd-order S-curve ramp up to `1000 Mbps`, with a soft asymptotic approach as bitrate nears `congested_ceiling_kbps`.
  2. **Cruise Deadband**: Between `cruise_low` and `brake_low`, applies zero acceleration and zero brake to eliminate micro-oscillation and frame-pacing stutter.
  3. **Feedforward Pre-Damping, Proportional Braking & Snap-Anchor**: Applies `-6%` to `-8%/s` pre-damping on weak Wi-Fi when `dQ/dt` rises, `-5%` to `-14%/s` soft brake / `-12%` to `-25%/s` hard brake on queue growth, and **Snap-Anchor** to strip virtual bitrate headroom in 2 saturated ticks.

### 4.3 Multi-Layer Loss Recovery

- **GF(256) Sliding-Window Systematic RLNC FEC (`src/gf256.rs`)**:
  - Finite field `GF(256)` with primitive polynomial `0x11D` and deterministic Cauchy coding matrix `C[p][s] = inv(p ^ (32 + s))`, solving 1×1 or exact 2×2 linear systems at **0-RTT**.
  - Adaptive redundancy rates (`(K, P)`):
    - **LAN**: `loss < 2.5%` → `(12, 0)` (zero airtime overhead); `loss ≥ 2.5%` → `(10, 1)`.
    - **WAN**: `RTprop ≥ 30 ms` or `loss ≥ 0.5%` or NACK boost → `(10, 1)`; `loss ≥ 3.5%` → `(5, 2)`.
  - `6 ms` idle tail flush ensures the last packets of a frame never wait for the next frame to emit parity.
- **Surgical Retransmission**:
  - **4 ms NACK** with `1×SRTT` re-NACK cooldown.
  - **SACK Fast-Retransmit** on `skip ≥ 3`.
  - **RFC 8985 Tail Loss Probe (TLP)** at `clamp(2×SRTT, 45 ms..90 ms)` plus TLP-paced RTO (`≤ 2` probes per cooldown).
- **2× Redundant Input Duplication**: Automatically duplicates `LANE_INPUT` packets (`+2 ms` offset) whenever `loss ≥ 1%`, `rttvar ≥ 12 ms`, or `RTprop ≥ 25 ms`.

---

## 5. C-ABI v4 Hot-Swap Plugin Interface, Diagnostics & Benchmarking

### 5.1 C-ABI v4 Export (`src/lib.rs`)

`solunar-pulse` compiles to both a Rust library (`rlib`) and a dynamic plugin (`cdylib`) exporting `solunar_net_plugin_v1() -> *const SolunarNetPluginV1`. Its NAT hole-punching strategy (`abi_punch_strategy_flags()`) configures a **`2800 ms` TCP fallback delay** (`with_tcp_fallback_delay_ms(PUNCH_FLAGS_SOLUNAR_DEFAULT, 2800)`) so UDP P2P punching completes before falling back to TCP relay.

### 5.2 Live Congestion Telemetry (`SOLUNAR_TUNING_LOG`)

Set `SOLUNAR_TUNING_LOG=1` (or provide an explicit output file path) before launching the host or viewer to emit 1 Hz `[TUNE_PULSE]` snapshots containing:

`link`, `rtprop`, `srtt`, `q`, `pq`, `sl`, `btlbw`, `safe`, `tgt`, `ceil`, `pace`, `inflight`, `span`, `loss_pm`, `d_tx`, `d_nack`, `d_fast`, `d_rto`, `d_fec`.

### 5.3 Standalone Benchmark Binary (`pulse-bench`)

```bash
cargo run --release --manifest-path crates/solunar-pulse/Cargo.toml --bin pulse-bench
```

---

## 6. Copyright, License & Attribution

- **Original Crate & Protocol Implementation**: `crates/solunar-pulse` (`SLNP v2.0`, Hybrid PQC `X25519 + ML-KEM-768` transport layer, 4-lane QoS scheduler, 4 Hz flight-control congestion engine, and `GF(256)` RLNC FEC) is original work developed for SolunarDesk.
- **Copyright**: Copyright © 2026 SolunarDesk (`ChuaKhunngan/SolunarDesk`) Contributors.
- **License**: Distributed under the **GNU Affero General Public License v3.0 (`AGPL-3.0-only`)**. See [`../../LICENSE`](../../LICENSE) for the full license text.
- **Third-Party Rust Dependencies**: Built on open-source crates (`aes-gcm`, `bytes`, `fips203`, `hkdf`, `x25519-dalek`, `sha2`, `tokio`), each governed by its respective upstream license.
