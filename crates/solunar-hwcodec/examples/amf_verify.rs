// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 SolunarDesk Contributors (ChuaKhunngan/SolunarDesk)

#[cfg(not(windows))]
fn main() {
    eprintln!("amf_verify is Windows-only.");
}

#[cfg(windows)]
fn main() {
    win_verify::run();
}

#[cfg(windows)]
mod win_verify {
    use env_logger::{init_from_env, Env, DEFAULT_FILTER_ENV};
    use hwcodec::common::{DataFormat, Driver, MAX_GOP};
    use hwcodec::vram::{
        decode::Decoder,
        encode::{available, Encoder},
        DecodeContext, DynamicContext, EncodeContext, EncoderControlParams, FeatureContext,
    };
    use std::ffi::c_void;
    use tool::Tool;

    extern "C" {
        fn tool_texture_write_bgra(
            texture: *mut c_void,
            pixels: *const u8,
            width: i32,
            height: i32,
        ) -> i32;
        fn tool_texture_read_bgra(
            texture: *mut c_void,
            pixels: *mut u8,
            width: i32,
            height: i32,
        ) -> i32;
    }

    struct ModeSpec {
        name: &'static str,
        fmt: DataFormat,
        hdr10: bool,
        sdr10: bool,
        optional: bool,
        expected_bits: i32,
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

    fn find_amd_luid() -> i64 {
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
            if f.vendor == Driver::AMF {
                println!(
                    "[discovery] Found AMD adapter: luid={}, fmt={:?}, driver={:?}",
                    f.luid, f.data_format, f.driver
                );
                return f.luid;
            }
        }
        panic!("No AMD GPU adapter found via vram::encode::available()");
    }

    fn run_functional_matrix(luid: i64) -> bool {
        println!("\n=== PART 1: Native AMF v1.5.3 Encode + Decode Matrix (1920x1080 @ 60fps) ===");
        std::env::remove_var("SOLUNAR_DISABLE_AMF_NATIVE");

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
            ModeSpec { name: "H265_SDR8_420",  fmt: DataFormat::H265, hdr10: false, sdr10: false, optional: false, expected_bits: 8,  expected_hdr10: false },
            ModeSpec { name: "H265_SDR10_420", fmt: DataFormat::H265, hdr10: false, sdr10: true,  optional: false, expected_bits: 10, expected_hdr10: false },
            ModeSpec { name: "H265_HDR10_420", fmt: DataFormat::H265, hdr10: true,  sdr10: false, optional: true,  expected_bits: 10, expected_hdr10: true  },
            ModeSpec { name: "H264_SDR8_420",  fmt: DataFormat::H264, hdr10: false, sdr10: false, optional: false, expected_bits: 8,  expected_hdr10: false },
            ModeSpec { name: "AV1_SDR8_420",   fmt: DataFormat::AV1,  hdr10: false, sdr10: false, optional: true,  expected_bits: 8,  expected_hdr10: false },
            ModeSpec { name: "AV1_SDR10_420",  fmt: DataFormat::AV1,  hdr10: false, sdr10: true,  optional: true,  expected_bits: 10, expected_hdr10: false },
        ];

        let mut all_ok = true;

        for m in modes {
            let ctx = EncodeContext {
                f: FeatureContext {
                    driver: Driver::FFMPEG,
                    vendor: Driver::AMF,
                    data_format: m.fmt,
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

            let mut enc = match Encoder::new_with_mode(ctx, false, m.hdr10, m.sdr10) {
                Ok(e) => e,
                Err(_) => {
                    if m.optional {
                        println!("  [SKIP] {:16} unsupported on this AMD GPU", m.name);
                        continue;
                    } else {
                        println!("  [FAIL] {:16} init failed!", m.name);
                        all_ok = false;
                        continue;
                    }
                }
            };

            if !enc.is_native_amf() {
                if m.optional {
                    println!("  [SKIP] {:16} fell back to FFmpeg (optional cap)", m.name);
                    continue;
                } else {
                    println!("  [FAIL] {:16} fell back to FFmpeg instead of amf_native!", m.name);
                    all_ok = false;
                    continue;
                }
            }

            let mut total_bytes = 0usize;
            let mut key_count = 0usize;
            let mut packets: Vec<Vec<u8>> = Vec::new();
            let mut encode_ok = true;

            for i in 0..20usize {
                let pat = &patterns[i % patterns.len()];
                let hr = unsafe { tool_texture_write_bgra(tex, pat.as_ptr(), w as i32, h as i32) };
                if hr != 0 {
                    println!("  [FAIL] {:16} texture upload hr=0x{:x}", m.name, hr);
                    encode_ok = false;
                    break;
                }
                match enc.encode(tex, (i as i64) * 16) {
                    Ok(frames) if !frames.is_empty() => {
                        for f in frames.iter() {
                            total_bytes += f.data.len();
                            if f.key != 0 {
                                key_count += 1;
                            }
                            packets.push(f.data.clone());
                        }
                    }
                    Ok(_) => {
                        println!("  [FAIL] {:16} frame {} returned 0 packets", m.name, i);
                        encode_ok = false;
                        break;
                    }
                    Err(e) => {
                        println!("  [FAIL] {:16} encode frame {} err={}", m.name, i, e);
                        encode_ok = false;
                        break;
                    }
                }
            }

            let repeat_bytes = match enc.encode_repeat(20 * 16) {
                Ok(frames) if !frames.is_empty() => frames[0].data.len(),
                _ => {
                    println!("  [FAIL] {:16} encode_repeat failed", m.name);
                    encode_ok = false;
                    0
                }
            };

            let enc_t = enc.telemetry();

            let mut decoded_frames = 0usize;
            let mut decode_ok = true;
            let mut decode_note = String::from("n/a");
            if encode_ok {
                let dec_ctx = DecodeContext {
                    device: Some(tool.device()),
                    driver: Driver::FFMPEG,
                    vendor: Driver::AMF,
                    data_format: m.fmt,
                    luid,
                };
                match Decoder::new(dec_ctx) {
                    Ok(mut dec) => {
                        let native_dec = dec.is_native_amf();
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
                        if let Some(e) = dec_err {
                            decode_note = format!("native_dec={}, dec_err={}", native_dec, e);
                            if !m.optional {
                                decode_ok = false;
                            }
                        } else if let Some(t) = dec.telemetry() {
                            decode_note = format!(
                                "native_dec={}, dec={}/{}, {}bit/hdr10={}/direct={}, dec_us={}, conv_us={}",
                                native_dec,
                                decoded_frames,
                                packets.len(),
                                t.bit_depth,
                                t.is_hdr10,
                                t.direct_interop,
                                t.last_decode_us,
                                t.last_convert_us
                            );
                            if !native_dec
                                || decoded_frames < packets.len()
                                || !dim_ok
                                || t.width != w as i32
                                || t.height != h as i32
                                || !t.direct_interop
                                || t.bit_depth != m.expected_bits
                                || t.is_hdr10 != m.expected_hdr10
                            {
                                if !m.optional {
                                    decode_ok = false;
                                }
                            }
                        } else {
                            decode_note = format!("native_dec={}, no telemetry", native_dec);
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

            let enc_meta = enc_t
                .map(|t| {
                    format!(
                        "enc_us={}, conv_us={}, qp={}, satd={}",
                        t.last_encode_us, t.last_convert_us, t.last_frame_qp, t.last_frame_satd
                    )
                })
                .unwrap_or_else(|| "no_telem".to_string());

            if encode_ok && decode_ok && key_count >= 1 && total_bytes > 0 && repeat_bytes > 0 {
                println!(
                    "  [PASS] {:16} avg_kb={:5.1}, rep={}B | {} | {}",
                    m.name,
                    (total_bytes as f64) / 20.0 / 1024.0,
                    repeat_bytes,
                    enc_meta,
                    decode_note,
                );
            } else {
                println!(
                    "  [FAIL] {:16} enc_ok={}, dec_ok={}, keys={}, bytes={}, rep={} | {} | {}",
                    m.name, encode_ok, decode_ok, key_count, total_bytes, repeat_bytes, enc_meta, decode_note
                );
                all_ok = false;
            }
        }

        all_ok
    }

    fn run_control_and_telemetry_test(luid: i64) -> bool {
        println!("\n=== PART 2: AMF v1.5.3 Runtime Control & Hardware Telemetry (SLNP Hooks) ===");
        std::env::remove_var("SOLUNAR_DISABLE_AMF_NATIVE");

        let w = 1920usize;
        let h = 1080usize;
        let mut tool = Tool::new(luid).expect("Tool::new failed");
        let tex = tool.get_texture(w as i32, h as i32);
        let mut pat = vec![0u8; w * h * 4];

        let enc_ctx = EncodeContext {
            f: FeatureContext {
                driver: Driver::FFMPEG,
                vendor: Driver::AMF,
                data_format: DataFormat::H265,
                luid,
            },
            d: DynamicContext {
                device: Some(tool.device()),
                width: w as i32,
                height: h as i32,
                kbitrate: 15_000,
                framerate: 60,
                gop: MAX_GOP as i32,
            },
        };
        let mut enc = Encoder::new_with_mode(enc_ctx, false, false, false).expect("enc init");
        assert!(enc.is_native_amf());

        let dec_ctx = DecodeContext {
            device: Some(tool.device()),
            driver: Driver::FFMPEG,
            vendor: Driver::AMF,
            data_format: DataFormat::H265,
            luid,
        };
        let mut dec = Decoder::new(dec_ctx).expect("dec init");
        assert!(dec.is_native_amf());

        let mut ok = true;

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
            "  [baseline] frames={}, idrs={}, enc_us={}, conv_us={}, qp={}, satd={}, bytes={}",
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

        // Force IDR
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

        // Atomic runtime reconfig
        let params = EncoderControlParams {
            kbitrate: Some(40_000),
            framerate: Some(120),
            vbv_window_ms: Some(12),
            max_frame_bytes: Some(Some(50_000)),
            min_qp: Some(Some(14)),
            max_qp: Some(Some(38)),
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
            || t2.current_bitrate_kbps != 40_000
            || t2.current_framerate != 120
            || t2.current_max_frame_bytes != 50_000
            || t2.current_min_qp != Some(14)
            || t2.current_max_qp != Some(38)
        {
            println!("  [FAIL] atomic set_runtime_params telemetry mismatch");
            ok = false;
        }

        // Decoder control
        dec.set_max_display_delay(2).expect("set_max_display_delay(2)");
        let dt_mid = dec.telemetry().expect("decoder telemetry");
        let _ = dec.flush().expect("decoder flush");
        dec.set_max_display_delay(0).expect("set_max_display_delay(0)");
        let dt = dec.telemetry().expect("decoder telemetry final");
        println!(
            "  [amf_dec_ctrl] frames={}, errors={}, mid_delay={}, final_delay={}, direct_interop={}, dec_us={}, conv_us={}, avg_us={}",
            dt.frames_decoded,
            dt.error_count,
            dt_mid.max_display_delay,
            dt.max_display_delay,
            dt.direct_interop,
            dt.last_decode_us,
            dt.last_convert_us,
            dt.avg_decode_us
        );
        if dt.frames_decoded < 12
            || dt.error_count != 0
            || dt_mid.max_display_delay != 2
            || dt.max_display_delay != 0
            || !dt.direct_interop
        {
            println!("  [FAIL] decoder control/telemetry check failed");
            ok = false;
        }

        ok
    }

    fn run_high_res_and_resize_test(luid: i64) -> bool {
        println!("\n=== PART 3: High-Res (>1080p) & Dynamic Resolution Change (3024x1964 -> 2560x1600) ===");
        std::env::remove_var("SOLUNAR_DISABLE_AMF_NATIVE");

        let mut tool = Tool::new(luid).expect("Tool::new failed");
        let dec_ctx = DecodeContext {
            device: Some(tool.device()),
            driver: Driver::FFMPEG,
            vendor: Driver::AMF,
            data_format: DataFormat::H265,
            luid,
        };
        let mut dec = Decoder::new(dec_ctx).expect("dec init");
        assert!(dec.is_native_amf());

        let stages = [(3024usize, 1964usize, true), (2560usize, 1600usize, false)];
        for (w, h, sdr10) in stages {
            let tex = tool.get_texture(w as i32, h as i32);
            assert!(!tex.is_null(), "tool.get_texture({w}x{h}) returned null");
            let mut pat = vec![0u8; w * h * 4];
            let enc_ctx = EncodeContext {
                f: FeatureContext {
                    driver: Driver::FFMPEG,
                    vendor: Driver::AMF,
                    data_format: DataFormat::H265,
                    luid,
                },
                d: DynamicContext {
                    device: Some(tool.device()),
                    width: w as i32,
                    height: h as i32,
                    kbitrate: 30_000,
                    framerate: 60,
                    gop: MAX_GOP as i32,
                },
            };
            let mut enc = Encoder::new_with_mode(enc_ctx, false, false, sdr10)
                .expect("high-res enc init failed");

            let mut decoded = 0usize;
            for i in 0..8usize {
                fill_animated_bgra(&mut pat, w, h, i * 5);
                unsafe {
                    tool_texture_write_bgra(tex, pat.as_ptr(), w as i32, h as i32);
                }
                let pkts = enc.encode(tex, (i as i64) * 16).expect("high-res encode failed");
                for p in pkts.iter() {
                    match dec.decode(&p.data) {
                        Ok(out) => {
                            for f in out.iter() {
                                if f.width != w as i32 || f.height != h as i32 {
                                    println!(
                                        "  [FAIL] {}x{} decoded unexpected dims {}x{}",
                                        w, h, f.width, f.height
                                    );
                                    return false;
                                }
                            }
                            decoded += out.len();
                        }
                        Err(e) => {
                            println!("  [FAIL] {}x{} decode err={}", w, h, e);
                            return false;
                        }
                    }
                }
            }
            if let Ok(flushed) = dec.flush() {
                decoded += flushed.len();
            }
            let t = dec.telemetry().expect("telemetry missing");
            println!(
                "  [PASS] {}x{} (sdr10={}) decoded={}/8, {}bit, reconfigs={}, dec_us={}, conv_us={}",
                w, h, sdr10, decoded, t.bit_depth, t.reconfig_count, t.last_decode_us, t.last_convert_us
            );
            if decoded < 8 || t.width != w as i32 || t.height != h as i32 {
                println!("  [FAIL] {}x{} decoded={} telemetry={}x{}", w, h, decoded, t.width, t.height);
                return false;
            }
        }
        true
    }

    fn fill_quadrant_colors_bgra(buf: &mut [u8], w: usize, h: usize) {
        // 4 solid quadrants in RGB:
        // TL: Red   (220, 40, 40)
        // TR: Green (40, 200, 40)
        // BL: Blue  (40, 80, 220)
        // BR: Gray  (210, 210, 210)
        for y in 0..h {
            let row = &mut buf[y * w * 4..(y + 1) * w * 4];
            let bottom = y >= h / 2;
            for x in 0..w {
                let right = x >= w / 2;
                let (r, g, b) = match (bottom, right) {
                    (false, false) => (220u8, 40u8, 40u8),
                    (false, true) => (40u8, 200u8, 40u8),
                    (true, false) => (40u8, 80u8, 220u8),
                    (true, true) => (210u8, 210u8, 210u8),
                };
                let off = x * 4;
                row[off] = b;
                row[off + 1] = g;
                row[off + 2] = r;
                row[off + 3] = 255;
            }
        }
    }

    fn sample_quadrant_avg_rgb(buf: &[u8], w: usize, h: usize, cx: usize, cy: usize) -> (i32, i32, i32) {
        let mut sr = 0i64;
        let mut sg = 0i64;
        let mut sb = 0i64;
        let mut n = 0i64;
        for dy in 0..16 {
            for dx in 0..16 {
                let x = (cx + dx).min(w - 1);
                let y = (cy + dy).min(h - 1);
                let off = (y * w + x) * 4;
                sb += buf[off] as i64;
                sg += buf[off + 1] as i64;
                sr += buf[off + 2] as i64;
                n += 1;
            }
        }
        ((sr / n) as i32, (sg / n) as i32, (sb / n) as i32)
    }

    fn run_pixel_color_accuracy_test(luid: i64) -> bool {
        println!("\n=== PART 4: Pixel Color Accuracy Verification (BGRA Readback) ===");
        std::env::remove_var("SOLUNAR_DISABLE_AMF_NATIVE");

        let cases = [
            ("1080p_SDR8",   1920usize, 1080usize, false),
            ("1080p_SDR10",  1920usize, 1080usize, true),
            ("1600p_SDR8",   2560usize, 1600usize, false),
            ("1600p_SDR10",  2560usize, 1600usize, true),
            ("Retina_SDR10", 3024usize, 1964usize, true),
        ];

        let expected = [
            ("TL_Red",   (220, 40, 40)),
            ("TR_Green", (40, 200, 40)),
            ("BL_Blue",  (40, 80, 220)),
            ("BR_White", (210, 210, 210)),
        ];

        let mut all_ok = true;
        for (name, w, h, sdr10) in cases {
            let mut tool = Tool::new(luid).expect("Tool::new failed");
            let tex = tool.get_texture(w as i32, h as i32);
            let mut src_buf = vec![0u8; w * h * 4];
            fill_quadrant_colors_bgra(&mut src_buf, w, h);

            let enc_ctx = EncodeContext {
                f: FeatureContext {
                    driver: Driver::FFMPEG,
                    vendor: Driver::AMF,
                    data_format: DataFormat::H265,
                    luid,
                },
                d: DynamicContext {
                    device: Some(tool.device()),
                    width: w as i32,
                    height: h as i32,
                    kbitrate: 30_000,
                    framerate: 60,
                    gop: MAX_GOP as i32,
                },
            };
            let mut enc = Encoder::new_with_mode(enc_ctx, false, false, sdr10)
                .expect("pixel test enc init");
            let dec_ctx = DecodeContext {
                device: Some(tool.device()),
                driver: Driver::FFMPEG,
                vendor: Driver::AMF,
                data_format: DataFormat::H265,
                luid,
            };
            let mut dec = Decoder::new(dec_ctx).expect("pixel test dec init");

            let mut readback = vec![0u8; w * h * 4];
            let mut got_frame = false;
            for i in 0..4usize {
                unsafe {
                    tool_texture_write_bgra(tex, src_buf.as_ptr(), w as i32, h as i32);
                }
                let pkts = enc.encode(tex, (i as i64) * 16).expect("pixel test encode");
                for p in pkts.iter() {
                    if let Ok(out) = dec.decode(&p.data) {
                        for f in out.iter() {
                            if !f.texture.is_null() && f.width == w as i32 && f.height == h as i32 {
                                let hr = unsafe {
                                    tool_texture_read_bgra(f.texture, readback.as_mut_ptr(), w as i32, h as i32)
                                };
                                if hr == 0 {
                                    got_frame = true;
                                }
                            }
                        }
                    }
                }
            }

            if !got_frame {
                println!("  [FAIL] {:14} no decoded frame read back", name);
                all_ok = false;
                continue;
            }

            let pts = [
                (w / 4, h / 4),
                (3 * w / 4, h / 4),
                (w / 4, 3 * h / 4),
                (3 * w / 4, 3 * h / 4),
            ];
            let mut max_err = 0i32;
            let mut detail = String::new();
            for idx in 0..4 {
                let (ar, ag, ab) = sample_quadrant_avg_rgb(&readback, w, h, pts[idx].0, pts[idx].1);
                let (er, eg, eb) = expected[idx].1;
                let err = (ar - er).abs().max((ag - eg).abs()).max((ab - eb).abs());
                max_err = max_err.max(err);
                detail.push_str(&format!(
                    "{}=({},{},{})[exp {},{},{}] ",
                    expected[idx].0, ar, ag, ab, er, eg, eb
                ));
            }
            let tol = if sdr10 { 12 } else { 35 };
            let pass = max_err <= tol;
            println!(
                "  [{}] {:14} max_err={:3} (tol={:2}) | {}",
                if pass { "PASS" } else { "FAIL" },
                name,
                max_err,
                tol,
                detail
            );
            if !pass {
                all_ok = false;
            }
        }
        all_ok
    }

    pub fn run() {
        init_from_env(Env::default().filter_or(DEFAULT_FILTER_ENV, "info"));
        let luid = find_amd_luid();

        let p1_ok = run_functional_matrix(luid);
        let p2_ok = run_control_and_telemetry_test(luid);
        let p3_ok = run_high_res_and_resize_test(luid);
        let p4_ok = run_pixel_color_accuracy_test(luid);

        println!("\n=== SUMMARY ===");
        println!("  Part 1 (AMF v1.5.3 Matrix):          {}", if p1_ok { "PASS" } else { "FAIL" });
        println!("  Part 2 (SLNP Control + Telemetry):   {}", if p2_ok { "PASS" } else { "FAIL" });
        println!("  Part 3 (High-Res 3024x1964 Resize):  {}", if p3_ok { "PASS" } else { "FAIL" });
        println!("  Part 4 (Pixel Color Accuracy):       {}", if p4_ok { "PASS" } else { "FAIL" });
        if !p1_ok || !p2_ok || !p3_ok || !p4_ok {
            std::process::exit(1);
        }
    }
}
