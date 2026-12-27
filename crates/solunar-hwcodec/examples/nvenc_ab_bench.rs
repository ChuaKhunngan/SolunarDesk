// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 SolunarDesk Contributors (ChuaKhunngan/SolunarDesk)

#[cfg(not(windows))]
fn main() {
    eprintln!("nvenc_ab_bench is Windows-only.");
}

#[cfg(windows)]
fn main() {
    win_bench::run();
}

#[cfg(windows)]
mod win_bench {
    use env_logger::{init_from_env, Env, DEFAULT_FILTER_ENV};
    use hwcodec::common::{DataFormat, Driver, MAX_GOP};
    use hwcodec::vram::{
        decode::Decoder,
        encode::{available, Encoder},
        DecodeContext, DynamicContext, EncodeContext, EncoderControlParams, FeatureContext,
    };
    use std::ffi::c_void;
    use std::time::Instant;
    use tool::Tool;

    extern "C" {
        fn tool_texture_write_bgra(
            texture: *mut c_void,
            pixels: *const u8,
            width: i32,
            height: i32,
        ) -> i32;
    }

    struct ModeSpec {
        name: &'static str,
        fmt: DataFormat,
        i444: bool,
        hdr10: bool,
        sdr10: bool,
        optional: bool,
        expected_bits: i32,
        expected_chroma: i32,
        expected_hdr10: bool,
    }

    fn fill_animated_bgra(buf: &mut [u8], w: usize, h: usize, frame_idx: usize) {
        let shift = (frame_idx * 17) & 0xFF;
        let bar_x = (frame_idx * 23) % w;
        for y in 0..h {
            let row = &mut buf[y * w * 4..(y + 1) * w * 4];
            let gy = ((y * 255) / h) as u8;
            let tile_y = (y >> 4) & 1;
            for x in 0..w {
                let off = x * 4;
                let gx = ((x * 255) / w) as u8;
                let tile = ((x >> 4) & 1) ^ tile_y;
                let in_bar = x >= bar_x && x < (bar_x + 96).min(w);
                if in_bar {
                    row[off] = (gx.wrapping_add(shift as u8)) ^ 0xAA;
                    row[off + 1] = gy.wrapping_add((shift as u8).wrapping_mul(3));
                    row[off + 2] = 240u8.wrapping_sub(gx);
                    row[off + 3] = 255;
                } else {
                    let boost = if tile == 1 { 32u8 } else { 0u8 };
                    row[off] = gx.wrapping_add(shift as u8).saturating_add(boost);
                    row[off + 1] = gy.wrapping_add((frame_idx * 7) as u8);
                    row[off + 2] = (gx ^ gy).wrapping_add(boost);
                    row[off + 3] = 255;
                }
            }
        }
    }

    fn inspect_hevc_nals(data: &[u8]) -> Vec<u8> {
        let mut nals = Vec::new();
        let mut i = 0;
        while i + 4 < data.len() {
            if data[i] == 0 && data[i + 1] == 0 {
                if data[i + 2] == 1 {
                    let nal_type = (data[i + 3] >> 1) & 0x3F;
                    nals.push(nal_type);
                    i += 3;
                    continue;
                } else if i + 5 < data.len() && data[i + 2] == 0 && data[i + 3] == 1 {
                    let nal_type = (data[i + 4] >> 1) & 0x3F;
                    nals.push(nal_type);
                    i += 4;
                    continue;
                }
            }
            i += 1;
        }
        nals
    }

    fn inspect_h264_nals(data: &[u8]) -> Vec<u8> {
        let mut nals = Vec::new();
        let mut i = 0;
        while i + 4 < data.len() {
            if data[i] == 0 && data[i + 1] == 0 {
                if data[i + 2] == 1 {
                    let nal_type = data[i + 3] & 0x1F;
                    nals.push(nal_type);
                    i += 3;
                    continue;
                } else if i + 5 < data.len() && data[i + 2] == 0 && data[i + 3] == 1 {
                    let nal_type = data[i + 4] & 0x1F;
                    nals.push(nal_type);
                    i += 4;
                    continue;
                }
            }
            i += 1;
        }
        nals
    }

    fn percentile(sorted: &[f64], p: f64) -> f64 {
        if sorted.is_empty() {
            return 0.0;
        }
        let idx = ((sorted.len() as f64 - 1.0) * p).round() as usize;
        sorted[idx.min(sorted.len() - 1)]
    }

    fn find_nvidia_luid() -> i64 {
        let args: Vec<String> = std::env::args().collect();
        for i in 0..args.len().saturating_sub(1) {
            if args[i] == "--luid" {
                if let Ok(v) = args[i + 1].parse::<i64>() {
                    return v;
                }
            }
        }
        let feats = available(DynamicContext {
            device: None,
            width: 1920,
            height: 1080,
            kbitrate: 5000,
            framerate: 60,
            gop: MAX_GOP as i32,
        });
        for f in &feats {
            if f.vendor == Driver::NV {
                println!(
                    "[discovery] Found NVIDIA adapter: luid={}, fmt={:?}, driver={:?}",
                    f.luid, f.data_format, f.driver
                );
                return f.luid;
            }
        }
        panic!("No NVIDIA GPU adapter found via vram::encode::available()");
    }

    fn run_functional_matrix(luid: i64) -> bool {
        println!("\n=== PART 1: Native NVENC + NVDEC Round-Trip Matrix (1920x1080 @ 60fps) ===");
        std::env::remove_var("SOLUNAR_DISABLE_NVENC_NATIVE");
        std::env::remove_var("SOLUNAR_DISABLE_NVDEC_NATIVE");

        let w = 1920usize;
        let h = 1080usize;
        let mut tool = Tool::new(luid).expect("Tool::new(luid) failed");
        let tex = tool.get_texture(w as i32, h as i32);
        assert!(!tex.is_null(), "tool.get_texture returned null");

        let patterns: Vec<Vec<u8>> = (0..6)
            .map(|i| {
                let mut b = vec![0u8; w * h * 4];
                fill_animated_bgra(&mut b, w, h, i * 5);
                b
            })
            .collect();

        let modes = vec![
            ModeSpec { name: "H265_SDR10_420", fmt: DataFormat::H265, i444: false, hdr10: false, sdr10: true,  optional: false, expected_bits: 10, expected_chroma: 1, expected_hdr10: false },
            ModeSpec { name: "H265_SDR8_420",  fmt: DataFormat::H265, i444: false, hdr10: false, sdr10: false, optional: false, expected_bits: 8,  expected_chroma: 1, expected_hdr10: false },
            ModeSpec { name: "H265_HDR10_420", fmt: DataFormat::H265, i444: false, hdr10: true,  sdr10: false, optional: false, expected_bits: 10, expected_chroma: 1, expected_hdr10: true  },
            ModeSpec { name: "H265_444_10BIT", fmt: DataFormat::H265, i444: true,  hdr10: false, sdr10: true,  optional: true,  expected_bits: 10, expected_chroma: 3, expected_hdr10: false },
            ModeSpec { name: "H265_444_8BIT",  fmt: DataFormat::H265, i444: true,  hdr10: false, sdr10: false, optional: true,  expected_bits: 8,  expected_chroma: 3, expected_hdr10: false },
            ModeSpec { name: "H264_SDR8_420",  fmt: DataFormat::H264, i444: false, hdr10: false, sdr10: false, optional: false, expected_bits: 8,  expected_chroma: 1, expected_hdr10: false },
            ModeSpec { name: "H264_444_8BIT",  fmt: DataFormat::H264, i444: true,  hdr10: false, sdr10: false, optional: true,  expected_bits: 8,  expected_chroma: 3, expected_hdr10: false },
            ModeSpec { name: "AV1_SDR10_420",  fmt: DataFormat::AV1,  i444: false, hdr10: false, sdr10: true,  optional: true,  expected_bits: 10, expected_chroma: 1, expected_hdr10: false },
            ModeSpec { name: "AV1_SDR8_420",   fmt: DataFormat::AV1,  i444: false, hdr10: false, sdr10: false, optional: true,  expected_bits: 8,  expected_chroma: 1, expected_hdr10: false },
        ];

        let mut all_ok = true;

        for m in modes {
            let ctx = EncodeContext {
                f: FeatureContext {
                    driver: Driver::FFMPEG,
                    vendor: Driver::NV,
                    data_format: m.fmt,
                    luid,
                },
                d: DynamicContext {
                    device: Some(tool.device()),
                    width: w as i32,
                    height: h as i32,
                    kbitrate: 25_000,
                    framerate: 60,
                    gop: MAX_GOP as i32,
                },
            };

            let mut enc = match Encoder::new_with_mode(ctx, m.i444, m.hdr10, m.sdr10) {
                Ok(e) => e,
                Err(_) => {
                    if m.optional {
                        println!("  [SKIP] {:16} unsupported on this GPU", m.name);
                        continue;
                    } else {
                        println!("  [FAIL] {:16} init failed!", m.name);
                        all_ok = false;
                        continue;
                    }
                }
            };

            if !enc.is_native_nvenc() {
                if m.optional {
                    println!("  [SKIP] {:16} fell back to FFmpeg (optional cap)", m.name);
                    continue;
                } else {
                    println!("  [FAIL] {:16} fell back to FFmpeg instead of nvenc_native!", m.name);
                    all_ok = false;
                    continue;
                }
            }

            let mut total_bytes: usize = 0;
            let mut key_count = 0usize;
            let mut first_nals = Vec::new();
            let mut packets: Vec<Vec<u8>> = Vec::new();
            let mut encode_ok = true;

            for i in 0..30usize {
                let pat = &patterns[i % patterns.len()];
                let hr = unsafe { tool_texture_write_bgra(tex, pat.as_ptr(), w as i32, h as i32) };
                if hr != 0 {
                    println!("  [FAIL] {:16} texture upload hr=0x{:x}", m.name, hr);
                    encode_ok = false;
                    break;
                }
                match enc.encode(tex, (i as i64) * 16) {
                    Ok(frames) => {
                        if frames.is_empty() {
                            println!("  [FAIL] {:16} frame {} returned 0 packets", m.name, i);
                            encode_ok = false;
                            break;
                        }
                        for f in frames.iter() {
                            total_bytes += f.data.len();
                            if f.key != 0 {
                                key_count += 1;
                            }
                            if i == 0 && first_nals.is_empty() {
                                first_nals = match m.fmt {
                                    DataFormat::H265 => inspect_hevc_nals(&f.data),
                                    DataFormat::H264 => inspect_h264_nals(&f.data),
                                    _ => vec![],
                                };
                            }
                            packets.push(f.data.clone());
                        }
                    }
                    Err(e) => {
                        println!("  [FAIL] {:16} encode frame {} err={}", m.name, i, e);
                        encode_ok = false;
                        break;
                    }
                }
            }

            // Test encode_repeat
            let repeat_bytes = match enc.encode_repeat(30 * 16) {
                Ok(frames) if !frames.is_empty() => frames[0].data.len(),
                Ok(_) => {
                    println!("  [FAIL] {:16} encode_repeat returned 0 packets", m.name);
                    encode_ok = false;
                    0
                }
                Err(e) => {
                    println!("  [FAIL] {:16} encode_repeat err={}", m.name, e);
                    encode_ok = false;
                    0
                }
            };

            // Verify native NVDEC round-trip decode on the same GPU
            let mut decoded_frames = 0usize;
            let mut decode_ok = true;
            let mut decode_note = String::from("n/a");
            if encode_ok {
                let dec_ctx = DecodeContext {
                    device: Some(tool.device()),
                    driver: Driver::FFMPEG,
                    vendor: Driver::NV,
                    data_format: m.fmt,
                    luid,
                };
                match Decoder::new(dec_ctx) {
                    Ok(mut dec) => {
                        let native_dec = dec.is_native_nvdec();
                        let mut dec_err = None;
                        let mut dim_ok = true;
                        for pkt in &packets {
                            match dec.decode(pkt) {
                                Ok(out) => {
                                    for f in out.iter() {
                                        if f.texture.is_null() || f.width != w as i32 || f.height != h as i32 {
                                            dim_ok = false;
                                        }
                                    }
                                    decoded_frames += out.len();
                                }
                                Err(e) => {
                                    dec_err = Some(e);
                                    break;
                                }
                            }
                        }
                        if dec_err.is_none() {
                            if let Ok(flushed) = dec.flush() {
                                decoded_frames += flushed.len();
                            }
                        }
                        let telem = dec.telemetry();
                        if let Some(e) = dec_err {
                            decode_note = format!("native_dec={}, dec_err={}", native_dec, e);
                            if !m.optional {
                                decode_ok = false;
                            }
                        } else if let Some(t) = telem {
                            let meta_ok = t.width == w as i32
                                && t.height == h as i32
                                && t.bit_depth == m.expected_bits
                                && t.chroma_format == m.expected_chroma
                                && t.is_hdr10 == m.expected_hdr10;
                            decode_note = format!(
                                "native_dec={}, dec={}/{}, {}bit/c{}/hdr10={}/direct={}, avg_us={}",
                                native_dec,
                                decoded_frames,
                                packets.len(),
                                t.bit_depth,
                                t.chroma_format,
                                t.is_hdr10,
                                t.direct_interop,
                                t.avg_decode_us
                            );
                            if !native_dec || decoded_frames < packets.len() || !dim_ok || !meta_ok {
                                if !m.optional {
                                    decode_ok = false;
                                }
                            }
                        } else {
                            decode_note = format!(
                                "native_dec={}, dec={}/{}",
                                native_dec,
                                decoded_frames,
                                packets.len()
                            );
                            if !m.optional {
                                decode_ok = false;
                            }
                        }
                    }
                    Err(_) => {
                        decode_note = "dec_init_err".to_string();
                        if !m.optional {
                            decode_ok = false;
                        }
                    }
                }
            }

            if encode_ok && decode_ok && key_count >= 1 && total_bytes > 0 && repeat_bytes > 0 {
                println!(
                    "  [PASS] {:16} avg_kb={:5.1}, rep={}B, nals={:?} | {}",
                    m.name,
                    (total_bytes as f64) / 30.0 / 1024.0,
                    repeat_bytes,
                    first_nals,
                    decode_note,
                );
            } else {
                println!(
                    "  [FAIL] {:16} enc_ok={}, dec_ok={}, keys={}, bytes={}, rep={} | {}",
                    m.name, encode_ok, decode_ok, key_count, total_bytes, repeat_bytes, decode_note
                );
                all_ok = false;
            }
        }

        all_ok
    }

    struct BenchStats {
        backend: &'static str,
        p50_ms: f64,
        p95_ms: f64,
        p99_ms: f64,
        max_ms: f64,
        mean_ms: f64,
        jitter_p99_ms: f64,
        actual_mbps: f64,
        keys: usize,
    }

    fn run_encode_latency_bench(
        luid: i64,
        use_native: bool,
        sdr10: bool,
        w: usize,
        h: usize,
        fps: i32,
        kbitrate: i32,
        num_frames: usize,
    ) -> BenchStats {
        if use_native {
            std::env::remove_var("SOLUNAR_DISABLE_NVENC_NATIVE");
        } else {
            std::env::set_var("SOLUNAR_DISABLE_NVENC_NATIVE", "1");
        }

        let mut tool = Tool::new(luid).expect("Tool::new failed");
        let tex = tool.get_texture(w as i32, h as i32);

        let patterns: Vec<Vec<u8>> = (0..4)
            .map(|i| {
                let mut b = vec![0u8; w * h * 4];
                fill_animated_bgra(&mut b, w, h, i * 11);
                b
            })
            .collect();

        let ctx = EncodeContext {
            f: FeatureContext {
                driver: Driver::FFMPEG,
                vendor: Driver::NV,
                data_format: DataFormat::H265,
                luid,
            },
            d: DynamicContext {
                device: Some(tool.device()),
                width: w as i32,
                height: h as i32,
                kbitrate,
                framerate: fps,
                gop: MAX_GOP as i32,
            },
        };

        let mut enc =
            Encoder::new_with_mode(ctx, false, false, sdr10).expect("Encoder init failed");
        assert_eq!(enc.is_native_nvenc(), use_native);

        let warmup = 30usize;
        let mut latencies_ms = Vec::with_capacity(num_frames);
        let mut total_bytes = 0usize;
        let mut keys = 0usize;

        for i in 0..(warmup + num_frames) {
            let pat = &patterns[i % patterns.len()];
            unsafe {
                tool_texture_write_bgra(tex, pat.as_ptr(), w as i32, h as i32);
            }
            let pts_ms = ((i as i64) * 1000) / (fps as i64);
            let t0 = Instant::now();
            let frames = enc.encode(tex, pts_ms).expect("encode failed");
            let dt_ms = t0.elapsed().as_secs_f64() * 1000.0;

            if i >= warmup {
                latencies_ms.push(dt_ms);
                for f in frames.iter() {
                    total_bytes += f.data.len();
                    if f.key != 0 {
                        keys += 1;
                    }
                }
            }
        }

        let mut jitter: Vec<f64> = latencies_ms
            .windows(2)
            .map(|w| (w[1] - w[0]).abs())
            .collect();
        jitter.sort_by(|a, b| a.partial_cmp(b).unwrap());

        let mean_ms = latencies_ms.iter().sum::<f64>() / (latencies_ms.len() as f64);
        let mut sorted = latencies_ms.clone();
        sorted.sort_by(|a, b| a.partial_cmp(b).unwrap());

        let duration_sec = (num_frames as f64) / (fps as f64);
        let actual_mbps = (total_bytes as f64 * 8.0) / duration_sec / 1_000_000.0;

        BenchStats {
            backend: if use_native { "nvenc_native" } else { "ffmpeg_vram " },
            p50_ms: percentile(&sorted, 0.50),
            p95_ms: percentile(&sorted, 0.95),
            p99_ms: percentile(&sorted, 0.99),
            max_ms: *sorted.last().unwrap_or(&0.0),
            mean_ms,
            jitter_p99_ms: percentile(&jitter, 0.99),
            actual_mbps,
            keys,
        }
    }

    fn run_decode_latency_bench(
        luid: i64,
        sdr10: bool,
        w: usize,
        h: usize,
        fps: i32,
        kbitrate: i32,
        num_frames: usize,
    ) -> (BenchStats, BenchStats) {
        std::env::remove_var("SOLUNAR_DISABLE_NVENC_NATIVE");
        let mut tool = Tool::new(luid).expect("Tool::new failed");
        let tex = tool.get_texture(w as i32, h as i32);

        let patterns: Vec<Vec<u8>> = (0..4)
            .map(|i| {
                let mut b = vec![0u8; w * h * 4];
                fill_animated_bgra(&mut b, w, h, i * 13);
                b
            })
            .collect();

        let enc_ctx = EncodeContext {
            f: FeatureContext {
                driver: Driver::FFMPEG,
                vendor: Driver::NV,
                data_format: DataFormat::H265,
                luid,
            },
            d: DynamicContext {
                device: Some(tool.device()),
                width: w as i32,
                height: h as i32,
                kbitrate,
                framerate: fps,
                gop: MAX_GOP as i32,
            },
        };
        let mut enc = Encoder::new_with_mode(enc_ctx, false, false, sdr10).expect("Encoder init");
        let warmup = 30usize;
        let mut packets: Vec<Vec<u8>> = Vec::with_capacity(warmup + num_frames);
        let mut total_bytes = 0usize;
        for i in 0..(warmup + num_frames) {
            let pat = &patterns[i % patterns.len()];
            unsafe {
                tool_texture_write_bgra(tex, pat.as_ptr(), w as i32, h as i32);
            }
            let frames = enc.encode(tex, ((i as i64) * 1000) / (fps as i64)).expect("encode");
            for f in frames.iter() {
                if i >= warmup {
                    total_bytes += f.data.len();
                }
                packets.push(f.data.clone());
            }
        }
        drop(enc);

        let mut bench_one = |use_native: bool| -> BenchStats {
            if use_native {
                std::env::remove_var("SOLUNAR_DISABLE_NVDEC_NATIVE");
            } else {
                std::env::set_var("SOLUNAR_DISABLE_NVDEC_NATIVE", "1");
            }
            let dec_ctx = DecodeContext {
                device: Some(tool.device()),
                driver: Driver::FFMPEG,
                vendor: Driver::NV,
                data_format: DataFormat::H265,
                luid,
            };
            let mut dec = Decoder::new(dec_ctx).expect("Decoder init failed");
            assert_eq!(dec.is_native_nvdec(), use_native);

            let mut latencies_ms = Vec::with_capacity(num_frames);
            let mut decoded_count = 0usize;
            for (i, pkt) in packets.iter().enumerate() {
                let t0 = Instant::now();
                let frames = dec.decode(pkt).expect("decode failed");
                let dt_ms = t0.elapsed().as_secs_f64() * 1000.0;
                if i >= warmup {
                    latencies_ms.push(dt_ms);
                    decoded_count += frames.len();
                }
            }
            let mut jitter: Vec<f64> = latencies_ms
                .windows(2)
                .map(|w| (w[1] - w[0]).abs())
                .collect();
            jitter.sort_by(|a, b| a.partial_cmp(b).unwrap());
            let mean_ms = latencies_ms.iter().sum::<f64>() / (latencies_ms.len() as f64);
            let mut sorted = latencies_ms.clone();
            sorted.sort_by(|a, b| a.partial_cmp(b).unwrap());
            let duration_sec = (num_frames as f64) / (fps as f64);
            let actual_mbps = (total_bytes as f64 * 8.0) / duration_sec / 1_000_000.0;
            BenchStats {
                backend: if use_native { "nvdec_native" } else { "ffmpeg_vram " },
                p50_ms: percentile(&sorted, 0.50),
                p95_ms: percentile(&sorted, 0.95),
                p99_ms: percentile(&sorted, 0.99),
                max_ms: *sorted.last().unwrap_or(&0.0),
                mean_ms,
                jitter_p99_ms: percentile(&jitter, 0.99),
                actual_mbps,
                keys: decoded_count,
            }
        };

        let native = bench_one(true);
        let ffmpeg = bench_one(false);
        std::env::remove_var("SOLUNAR_DISABLE_NVDEC_NATIVE");
        (native, ffmpeg)
    }

    fn run_dynamic_reconfig_test(luid: i64, use_native: bool) -> bool {
        if use_native {
            std::env::remove_var("SOLUNAR_DISABLE_NVENC_NATIVE");
        } else {
            std::env::set_var("SOLUNAR_DISABLE_NVENC_NATIVE", "1");
        }
        let label = if use_native { "nvenc_native" } else { "ffmpeg_vram " };
        let w = 2560usize;
        let h = 1600usize;

        let mut tool = Tool::new(luid).expect("Tool::new failed");
        let tex = tool.get_texture(w as i32, h as i32);
        let patterns: Vec<Vec<u8>> = (0..4)
            .map(|i| {
                let mut b = vec![0u8; w * h * 4];
                fill_animated_bgra(&mut b, w, h, i * 19);
                b
            })
            .collect();

        let ctx = EncodeContext {
            f: FeatureContext {
                driver: Driver::FFMPEG,
                vendor: Driver::NV,
                data_format: DataFormat::H265,
                luid,
            },
            d: DynamicContext {
                device: Some(tool.device()),
                width: w as i32,
                height: h as i32,
                kbitrate: 10_000,
                framerate: 60,
                gop: MAX_GOP as i32,
            },
        };

        let mut enc =
            Encoder::new_with_mode(ctx, false, false, true).expect("Encoder init failed");
        assert_eq!(enc.is_native_nvenc(), use_native);

        let phases: &[(i32, i32, usize)] = &[
            (10_000, 60, 120),
            (50_000, 60, 120),
            (100_000, 120, 180),
            (300_000, 120, 180),
            (20_000, 60, 120),
        ];

        println!("\n  [{} dynamic bitrate + fps ramp (2560x1600 H265 SDR10)]", label);
        let mut pts_ms: i64 = 0;
        let mut ok = true;
        let mut cur_kbps = 10_000;
        let mut cur_fps = 60;
        let mut global_frame = 0usize;

        for (pi, &(kbps, fps, nframes)) in phases.iter().enumerate() {
            let mut reconfig_ms = 0.0f64;
            if fps != cur_fps {
                let t0 = Instant::now();
                if let Err(e) = enc.set_framerate(fps) {
                    println!("    [FAIL] phase {}: set_framerate({}) err={}", pi, fps, e);
                    ok = false;
                }
                reconfig_ms += t0.elapsed().as_secs_f64() * 1000.0;
                cur_fps = fps;
            }
            if kbps != cur_kbps {
                let t0 = Instant::now();
                if let Err(e) = enc.set_bitrate(kbps) {
                    println!("    [FAIL] phase {}: set_bitrate({}) err={}", pi, kbps, e);
                    ok = false;
                }
                reconfig_ms += t0.elapsed().as_secs_f64() * 1000.0;
                cur_kbps = kbps;
            }

            let mut first_frame_ms = 0.0f64;
            let mut unwanted_idrs = 0usize;
            let mut steady_bytes = 0usize;
            let steady_start = nframes / 2;

            for i in 0..nframes {
                let pat = &patterns[(global_frame) % patterns.len()];
                unsafe {
                    tool_texture_write_bgra(tex, pat.as_ptr(), w as i32, h as i32);
                }
                let t0 = Instant::now();
                let frames = enc.encode(tex, pts_ms).expect("encode failed in ramp");
                let dt_ms = t0.elapsed().as_secs_f64() * 1000.0;
                if i == 0 {
                    first_frame_ms = dt_ms;
                }
                for f in frames.iter() {
                    if global_frame > 0 && f.key != 0 {
                        unwanted_idrs += 1;
                    }
                    if i >= steady_start {
                        steady_bytes += f.data.len();
                    }
                }
                pts_ms += 1000 / (cur_fps as i64);
                global_frame += 1;
            }

            let steady_sec = ((nframes - steady_start) as f64) / (cur_fps as f64);
            let actual_mbps = (steady_bytes as f64 * 8.0) / steady_sec / 1_000_000.0;
            println!(
                "    phase {}: target={:3} Mbps @ {:3} fps -> actual={:6.2} Mbps | reconfig={:.3}ms | 1st_enc={:.2}ms | extra_IDR={}",
                pi + 1,
                kbps / 1000,
                fps,
                actual_mbps,
                reconfig_ms,
                first_frame_ms,
                unwanted_idrs,
            );
            if unwanted_idrs > 0 {
                ok = false;
            }
        }

        ok
    }

    fn run_control_and_telemetry_test(luid: i64) -> bool {
        println!("\n=== PART 5: Runtime Control & Hardware Telemetry (SLNP / Pacing Hooks) ===");
        std::env::remove_var("SOLUNAR_DISABLE_NVENC_NATIVE");
        std::env::remove_var("SOLUNAR_DISABLE_NVDEC_NATIVE");

        let w = 1920usize;
        let h = 1080usize;
        let mut tool = Tool::new(luid).expect("Tool::new failed");
        let tex = tool.get_texture(w as i32, h as i32);
        let mut pat = vec![0u8; w * h * 4];

        let enc_ctx = EncodeContext {
            f: FeatureContext {
                driver: Driver::FFMPEG,
                vendor: Driver::NV,
                data_format: DataFormat::H265,
                luid,
            },
            d: DynamicContext {
                device: Some(tool.device()),
                width: w as i32,
                height: h as i32,
                kbitrate: 20_000,
                framerate: 60,
                gop: MAX_GOP as i32,
            },
        };
        let mut enc = Encoder::new_with_mode(enc_ctx, false, false, true).expect("enc init");
        assert!(enc.is_native_nvenc());

        let dec_ctx = DecodeContext {
            device: Some(tool.device()),
            driver: Driver::FFMPEG,
            vendor: Driver::NV,
            data_format: DataFormat::H265,
            luid,
        };
        let mut dec = Decoder::new(dec_ctx).expect("dec init");
        assert!(dec.is_native_nvdec());

        let mut ok = true;

        // 1. Encode 5 baseline frames + decode
        for i in 0..5usize {
            fill_animated_bgra(&mut pat, w, h, i * 3);
            unsafe {
                tool_texture_write_bgra(tex, pat.as_ptr(), w as i32, h as i32);
            }
            let pkts = enc.encode(tex, (i as i64) * 16).expect("baseline encode");
            for p in pkts.iter() {
                let _ = dec.decode(&p.data).expect("baseline decode");
            }
        }
        let t0 = enc.telemetry().expect("encoder telemetry missing");
        println!(
            "  [baseline] frames={}, idrs={}, last_enc={}us, conv={}us, qp={}, satd={}, bytes={}",
            t0.frames_encoded,
            t0.idr_count,
            t0.last_encode_us,
            t0.last_convert_us,
            t0.last_frame_qp,
            t0.last_frame_satd,
            t0.last_frame_bytes
        );
        if t0.frames_encoded != 5 || t0.idr_count != 1 || t0.last_encode_us == 0 || t0.last_frame_bytes == 0 {
            println!("  [FAIL] baseline encoder telemetry check failed");
            ok = false;
        }

        // 2. Test force_idr()
        enc.force_idr().expect("force_idr failed");
        fill_animated_bgra(&mut pat, w, h, 20);
        unsafe {
            tool_texture_write_bgra(tex, pat.as_ptr(), w as i32, h as i32);
        }
        let idr_pkts = enc.encode(tex, 5 * 16).expect("encode after force_idr");
        let got_idr = idr_pkts.iter().any(|p| p.key != 0);
        for p in idr_pkts.iter() {
            let _ = dec.decode(&p.data).expect("decode forced IDR");
        }
        let t1 = enc.telemetry().expect("telemetry after force_idr");
        println!(
            "  [force_idr] got_idr={}, idr_count={} (expected 2), last_is_key={}",
            got_idr, t1.idr_count, t1.last_frame_is_key
        );
        if !got_idr || t1.idr_count != 2 || !t1.last_frame_is_key {
            println!("  [FAIL] force_idr check failed");
            ok = false;
        }

        // 3. Test atomic set_runtime_params (bitrate + fps + vbv_window_ms + max_frame_bytes + QP bounds)
        let params = EncoderControlParams {
            kbitrate: Some(45_000),
            framerate: Some(120),
            vbv_window_ms: Some(12),
            max_frame_bytes: Some(Some(60_000)),
            min_qp: Some(Some(14)),
            max_qp: Some(Some(36)),
            force_idr: false,
        };
        enc.set_runtime_params(&params).expect("set_runtime_params failed");
        for i in 6..12usize {
            fill_animated_bgra(&mut pat, w, h, i * 7);
            unsafe {
                tool_texture_write_bgra(tex, pat.as_ptr(), w as i32, h as i32);
            }
            let pkts = enc.encode(tex, (i as i64) * 8).expect("encode after reconfig");
            for p in pkts.iter() {
                let _ = dec.decode(&p.data).expect("decode after reconfig");
            }
        }
        let t2 = enc.telemetry().expect("telemetry after reconfig");
        println!(
            "  [reconfig] reconfig_count={}, bitrate={}kbps, fps={}, vbv_bits={}, max_bytes={}, qp_bounds=({:?},{:?})",
            t2.reconfig_count,
            t2.current_bitrate_kbps,
            t2.current_framerate,
            t2.current_vbv_bits,
            t2.current_max_frame_bytes,
            t2.current_min_qp,
            t2.current_max_qp
        );
        if t2.reconfig_count < 1
            || t2.current_bitrate_kbps != 45_000
            || t2.current_framerate != 120
            || t2.current_max_frame_bytes != 60_000
            || t2.current_min_qp != Some(14)
            || t2.current_max_qp != Some(36)
        {
            println!("  [FAIL] atomic set_runtime_params telemetry mismatch");
            ok = false;
        }

        // 4. Test decoder control (set_max_display_delay + flush + telemetry)
        dec.set_max_display_delay(2).expect("set_max_display_delay(2)");
        let dt_mid = dec.telemetry().expect("decoder telemetry");
        let _ = dec.flush().expect("decoder flush");
        dec.set_max_display_delay(0).expect("set_max_display_delay(0)");
        let dt = dec.telemetry().expect("decoder telemetry final");
        println!(
            "  [nvdec_ctrl] frames={}, errors={}, mid_delay={}, final_delay={}, direct_interop={}, last_dec={}us, conv={}us, avg={}us",
            dt.frames_decoded,
            dt.error_count,
            dt_mid.max_display_delay,
            dt.max_display_delay,
            dt.direct_interop,
            dt.last_decode_us,
            dt.last_convert_us,
            dt.avg_decode_us
        );
        if dt.frames_decoded < 12 || dt.error_count != 0 || dt_mid.max_display_delay != 2 || dt.max_display_delay != 0 {
            println!("  [FAIL] decoder control/telemetry check failed");
            ok = false;
        }

        ok
    }

    pub fn run() {
        init_from_env(Env::default().filter_or(DEFAULT_FILTER_ENV, "info"));
        let luid = find_nvidia_luid();

        let p1_ok = run_functional_matrix(luid);

        println!("\n=== PART 2: Encode A/B Latency & Jitter (2560x1600 @ 120fps, 600 frames, 80 Mbps) ===");
        for (mode_name, sdr10) in [("H265_SDR10", true), ("H265_SDR8", false)] {
            let native = run_encode_latency_bench(luid, true, sdr10, 2560, 1600, 120, 80_000, 600);
            let ffmpeg = run_encode_latency_bench(luid, false, sdr10, 2560, 1600, 120, 80_000, 600);
            println!("  Mode: {}", mode_name);
            for s in [&native, &ffmpeg] {
                println!(
                    "    {} | mean={:.2}ms  p50={:.2}ms  p95={:.2}ms  p99={:.2}ms  max={:.2}ms | jitter_p99={:.2}ms | bitrate={:.1} Mbps | keys={}",
                    s.backend, s.mean_ms, s.p50_ms, s.p95_ms, s.p99_ms, s.max_ms, s.jitter_p99_ms, s.actual_mbps, s.keys
                );
            }
        }

        println!("\n=== PART 3: Dynamic Bitrate & Framerate Reconfiguration ===");
        let p3_native = run_dynamic_reconfig_test(luid, true);
        let p3_ffmpeg = run_dynamic_reconfig_test(luid, false);

        println!("\n=== PART 4: Decode A/B Latency & Jitter (2560x1600 @ 120fps, 600 frames, 80 Mbps) ===");
        for (mode_name, sdr10) in [("H265_SDR10", true), ("H265_SDR8", false)] {
            let (native, ffmpeg) = run_decode_latency_bench(luid, sdr10, 2560, 1600, 120, 80_000, 600);
            println!("  Mode: {}", mode_name);
            for s in [&native, &ffmpeg] {
                println!(
                    "    {} | mean={:.2}ms  p50={:.2}ms  p95={:.2}ms  p99={:.2}ms  max={:.2}ms | jitter_p99={:.2}ms | bitrate={:.1} Mbps | decoded={}",
                    s.backend, s.mean_ms, s.p50_ms, s.p95_ms, s.p99_ms, s.max_ms, s.jitter_p99_ms, s.actual_mbps, s.keys
                );
            }
        }

        let p5_ok = run_control_and_telemetry_test(luid);

        println!("\n=== SUMMARY ===");
        println!(
            "  Part 1 (NVENC+NVDEC Matrix): {}",
            if p1_ok { "PASS" } else { "FAIL" }
        );
        println!(
            "  Part 3 (Dynamic Reconfig):   native={}  ffmpeg={}",
            if p3_native { "PASS" } else { "FAIL" },
            if p3_ffmpeg { "PASS" } else { "FAIL" }
        );
        println!(
            "  Part 5 (Control+Telemetry):  {}",
            if p5_ok { "PASS" } else { "FAIL" }
        );
        if !p1_ok || !p3_native || !p5_ok {
            std::process::exit(1);
        }
    }
}
