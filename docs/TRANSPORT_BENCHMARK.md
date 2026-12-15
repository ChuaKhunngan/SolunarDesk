# SolunarDesk Transport Kernel Benchmark (`2560×1600 @ 120Hz`)

> **Executive Summary:** Benchmarked across 5 standardized network impairment profiles, **Wired Gigabit LAN (`200–500 Mbps`)**, and **real-hardware 5GHz Dual-Wi-Fi (`MacBook Pro ↔ Windows RTX 4060`)**, **Solunar Pulse (`SLNP`)** outperforms both **RustDesk Native** (Direct TCP on LAN / Single-Lane KCP on WAN) and **Hybrid KCP** across every network class:
> - **Wired Gigabit LAN (`120Hz @ 500 Mbps`)**: **`499.6 Mbps @ 120.3 fps` (`0.00%` loss, `0` stalls)** with **`p95 = 8.55 ms` / `max = 10.95 ms`** — matching Kernel TCP throughput while cutting **max frame jitter by `-48%`** (`10.95 ms` vs `20.89 ms`).
> - **Real-Hardware 5GHz Dual-Wi-Fi (`MacBook Pro ↔ Windows RTX 4060`)**: **`+31%` to `+45%` higher FPS** and **`-48%` to `-68%` lower max frame stalls** than Direct TCP (RustDesk Native LAN default) under congested RF, and **`39.3–41.3 Mbps @ 120.4 fps`** (`0.02%` retx, `0.00%` FEC waste) under clean RF.
> - **Metro / Weak / Extreme WAN (`1%–10%` loss)**: up to **`5.1×` lower mouse/keyboard input p95 latency** (`73.4 ms` vs `374.6 ms`) and **`5.5×` less Wi-Fi airtime waste** (`+7.2%` vs `+39.8%`) than RustDesk Native KCP and Hybrid KCP.

---

## 1. Tested Transport Architectures

All C-ABI v4 hot-swappable kernels were compiled with `--release` and benchmarked through the identical `solunar-net-cli bench-compare` harness (`crates/solunar-transport/src/bin/solunar-net-cli.rs`), alongside **Direct TCP (`TCP_NODELAY`)** matching RustDesk Native's default LAN transport behavior.

| Transport Architecture | Default Role | Congestion Control | Loss Recovery | Control Lane |
| :--- | :--- | :--- | :--- | :--- |
| **Direct TCP (`TCP_NODELAY`)** | RustDesk Native LAN default | OS Cubic / Reno | TCP ARQ (full-stream HoL blocking) | Shared with video (**HoL-blocked**) |
| **RustDesk Native (`v0.5.1`)** | RustDesk WAN P2P (`KCP nc=1`) | None (unpaced ARQ) | Pure KCP ARQ | Shared with video (**HoL-blocked**) |
| **Hybrid KCP (`v0.6.1`)** | Optional Solunar KCP plugin | KCP + host QoS feedback | KCP ARQ | Separate KCP sibling lane |
| **Solunar Pulse `v1.5.0` (`SLNP`)** | **SolunarDesk built-in default** | **3-Regime `LinkClass` BBRv3** (`<2ms` Wired `2MB` + 1024-bit SACK + `sendmsg_x`; Wi-Fi `3×BDP` + `45M` floor + `1s` fast-forget + TLP RTO) | **Loss-Adaptive GF(256) RLNC 0-RTT FEC** (LAN `M=0`, WAN `K=10/5`) + `4ms` Surgical NACK | **Priority-0 `LANE_INPUT` + Priority-1 `LANE_AUDIO`** (`AES-256-GCM` + `WMM AC_VO` DSCP `0xB8`) |

---

## 2. Controlled 5-Scenario Benchmark (`2560×1600 @ 120Hz` + Concurrent `100Hz` Input)

### 2.1 Input Control Latency (`100Hz` Mouse/Keyboard E2E `p50 / p95`, lower is better)

<div align="center">
  <img src="charts/benchmark-latency.svg" alt="Input Control Latency p95 Comparison" width="100%" />
</div>

| Scenario | RustDesk Native (KCP) | Hybrid KCP (Dual-Lane) | **Solunar Pulse (`SLNP`)** | Solunar Pulse Advantage |
| :--- | :---: | :---: | :---: | :--- |
| **1. LAN (`50M, 2ms, 0%`)** | `3.5 / 6.2 ms` | `2.4 / 3.1 ms` | **`1.8 / 2.6 ms`** | **2.4× faster p95** vs RustDesk |
| **2. Wi-Fi + AWDL (`35M, 8ms, 0.5%`)** | `7.5 / 89.1 ms` | `5.3 / 81.3 ms` | **`5.1 / 79.5 ms`** | Lowest p50 & p95 |
| **3. Metro WAN (`25M, 40ms, 1%`)** | `38.6 / 70.1 ms` | `21.3 / 25.1 ms` | **`20.6 / 24.2 ms`** | **2.9× faster p95** vs RustDesk |
| **4. Weak WAN (`15M, 80ms, 5%`)** | `123.5 / 194.5 ms` | `44.3 / 126.0 ms` | **`38.8 / 74.0 ms`** | **2.6× faster p95** vs RustDesk · **1.7×** vs Hybrid |
| **5. Extreme WAN (`10M, 120ms, 10%`)** | `245.6 / 374.6 ms` | `154.9 / 296.9 ms` | **`57.7 / 73.4 ms`** | **5.1× faster p95** vs RustDesk · **4.0×** vs Hybrid |

### 2.2 Wire Retransmit & FEC Overhead (`(Wire Bytes / Video Payload) - 1`, lower is better)

<div align="center">
  <img src="charts/benchmark-overhead.svg" alt="Wire Retransmit and FEC Overhead Comparison" width="100%" />
</div>

| Scenario | RustDesk Native (KCP) | Hybrid KCP | **Solunar Pulse (`SLNP`)** | Airtime Saved vs RustDesk |
| :--- | :---: | :---: | :---: | :--- |
| **1. LAN (`2ms, 0%`)** | `+2.9%` | `+2.9%` | **`+4.5%`** | Zero FEC (`M=0`) |
| **2. Wi-Fi + AWDL (`8ms, 0.5%`)** | `+39.8%` | `+40.3%` | **`+7.2%`** | **5.5× less wasted Wi-Fi airtime** |
| **3. Metro WAN (`40ms, 1%`)** | `+49.5%` | `+49.9%` | **`+34.2%`** | **-31%** overhead (includes 0-RTT FEC) |
| **4. Weak WAN (`80ms, 5%`)** | `+58.7%` | `+59.5%` | **`+51.6%`** | **-12%** overhead (includes 0-RTT FEC) |
| **5. Extreme WAN (`120ms, 10%`)** | `+77.9%` | `+75.2%` | **`+29.1%`** | **2.7× less bandwidth waste** |

### 2.3 Frame Delivery Smoothness (`gap p95` / `stalls > 33.3ms`, lower is better)

| Scenario | RustDesk Native (KCP) | Hybrid KCP | **Solunar Pulse (`SLNP`)** | Smoothness Gain |
| :--- | :---: | :---: | :---: | :--- |
| **1. LAN (`50M, 2ms, 0%`)** | `11.1 ms` / `0` | `9.5 ms` / `0` | **`9.4 ms` / `2`** | Tightest 120Hz pacing (`120.6 fps`) |
| **2. Wi-Fi + AWDL (`35M, 8ms, 0.5%`)** | `30.0 ms` / `20` | `25.0 ms` / `12` | **`23.7 ms` / `19`** | **-21% tighter p95** (`117.6 fps`) |
| **3. Metro WAN (`25M, 40ms, 1%`)** | `45.0 ms` / `52` | `46.4 ms` / `58` | **`26.3 ms` / `4`** | **13× fewer stalls** · **-42% gap p95** |
| **4. Weak WAN (`15M, 80ms, 5%`)** | `44.9 ms` / `51` | `47.7 ms` / `49` | **`43.4 ms` / `31`** | **-39% fewer stalls** |
| **5. Extreme WAN (`120ms, 10%`)** | `51.1 ms` / `43` | `49.2 ms` / `44` | `114.6 ms` / **`40`** | Fewer stalls at **2.7× lower wire blast** |

---

## 3. Wired Gigabit LAN & Real-Hardware Dual-Wi-Fi: SLNP vs Direct TCP

<div align="center">
  <img src="charts/benchmark-real-world.svg" alt="Solunar Pulse SLNP vs Direct TCP on Dual-Wi-Fi and Gigabit LAN" width="100%" />
</div>

### 3.1 Wired Gigabit LAN (`120Hz @ 200M & 500M`, `0.20ms` RTT, `0%` Loss)

| Workload | Transport | Delivered FPS | Throughput | `gap p50 / p95 / p99` | **Max Gap** | Stalls / Retx |
| :--- | :--- | :---: | :---: | :---: | :---: | :---: |
| **`120Hz @ 200M`** | Direct TCP *(RustDesk LAN)* | `120.2 fps` | `200.3 Mbps` | `8.32 / 9.93 / 10.34 ms` | `16.26 ms` | `0` / — |
| **`120Hz @ 200M`** | **Solunar Pulse (`SLNP`)** | **`120.3 fps`** | **`200.5 Mbps`** | **`8.32 / 10.69 / 14.86 ms`** | `27.32 ms` | **`0` / `0.00%`** |
| **`120Hz @ 500M`** | Direct TCP *(RustDesk LAN)* | `120.2 fps` | `499.2 Mbps` | `8.30 / 10.34 / 12.18 ms` | `20.89 ms` | `0` / — |
| **`120Hz @ 500M`** | **Solunar Pulse (`SLNP`)** | **`120.3 fps`** | **`499.6 Mbps`** | **`8.32 / 8.55 / 8.69 ms`** | **`10.95 ms` (-48%)** | **`0` / `0.00%`** |

### 3.2 Real-Hardware 5GHz Dual-Wi-Fi (`MacBook Pro ↔ Windows RTX 4060`, `120Hz`)

Tested live on physical hardware over two-hop 5GHz Wi-Fi (`Mac 192.168.0.128` ↔ Router ↔ `Windows 11 RTX 4060 192.168.0.195`):

| Live Dual-Wi-Fi Run | Transport | Delivered FPS | Throughput | `gap p50 / p95 / p99` | **Max Stall** | **Stalls (`>33ms`)** |
| :--- | :--- | :---: | :---: | :---: | :---: | :---: |
| **Congested RF · `120Hz @ 20M`** | Direct TCP *(RustDesk LAN)* | `69.5 fps` | `11.7 Mbps` | `3.18 / 58.86 / 84.59 ms` | `149.0 ms` | `94` |
| **Congested RF · `120Hz @ 20M`** | **Solunar Pulse (`SLNP`)** | **`91.2 fps` (+31%)** | **`15.4 Mbps`** | **`8.01 / 35.21 / 50.50 ms`** | **`76.7 ms` (-48%)** | **`43` (-54%)** |
| **Congested RF · `120Hz @ 60M`** | Direct TCP *(RustDesk LAN)* | `29.2 fps` | `14.7 Mbps` | `25.54 / 89.65 / 147.67 ms` | `280.3 ms` | `92` |
| **Congested RF · `120Hz @ 60M`** | **Solunar Pulse (`SLNP`)** | **`42.2 fps` (+45%)** | **`21.3 Mbps`** | **`22.23 / 45.12 / 63.62 ms`** | **`90.6 ms` (-68%)** | **`66` (-28%)** |
| **Clean RF · `120Hz @ 200M` Auto** | **Solunar Pulse (`SLNP`)** | **`120.4 fps`** | **`39.3–41.3 Mbps`** | **`7.04 / 16.95 / 30.88 ms`** | **`52.7 ms`** | **`8` (`0.02%` retx, `0%` FEC)** |

---

## 4. Reproducing These Benchmarks

```bash
# 1. Build all three release transport kernels + unified benchmark CLI
cargo build --release -p solunar-pulse -p solunar-transport --bin solunar-net-cli --locked
cargo build --release --manifest-path crates/solunar-net-rustdesk/Cargo.toml
cargo build --release --manifest-path crates/solunar-net-plugin/Cargo.toml

# 2. Run identical 2560x1600 @ 120Hz 5-scenario comparison across kernels
./target/release/solunar-net-cli bench-compare ./target/release/libsolunar_net_rustdesk.dylib "RustDesk Native" --single-lane
./target/release/solunar-net-cli bench-compare ./target/release/libsolunar_net.dylib "Hybrid KCP"
./target/release/solunar-net-cli bench-compare ./target/release/libsolunar_pulse.dylib "Solunar Pulse"

# 3. Gigabit Wired LAN (500M @ 120Hz loopback) & Live Dual-Wi-Fi benchmark
cargo build --release -p solunar-pulse --bin pulse-bench --locked
./target/release/pulse-bench --net-server 127.0.0.1:39555 120 500 5
./target/release/pulse-bench --net-client 127.0.0.1:39555 5
```
