// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 SolunarDesk Contributors (ChuaKhunngan/SolunarDesk)

#[cfg(not(windows))]
fn main() {
    eprintln!("qsv_verify is Windows-only.");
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
        encode::Encoder,
        DecodeContext, DynamicContext, EncodeContext, EncoderControlParams, FeatureContext,
    };
    use std::ffi::{c_char, c_void, CStr};
    use std::fs::File;
    use std::io::Write;
    use std::path::PathBuf;
    use tool::Tool;

    extern "C" {
        fn tool_texture_write_bgra(
            texture: *mut c_void,
            pixels: *const u8,
            width: i32,
            height: i32,
        ) -> i32;
        fn qsv_find_intel_adapter_luid(desc_buf: *mut c_char, desc_buf_len: i32) -> i64;
        fn mfx_driver_support() -> i32;
    }

    struct Reporter {
        path: PathBuf,
        file: Option<File>,
    }

    impl Reporter {
        fn new() -> Self {
            let dir = std::env::current_exe()
                .ok()
                .and_then(|p| p.parent().map(|d| d.to_path_buf()))
                .unwrap_or_else(|| PathBuf::from("."));
            let path = dir.join("qsv_verify_report.txt");
            let file = File::create(&path).ok();
            Self { path, file }
        }

        fn log(&mut self, line: &str) {
            println!("{}", line);
            if let Some(f) = self.file.as_mut() {
                let _ = writeln!(f, "{}", line);
                let _ = f.flush();
            }
        }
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

    fn find_intel_adapter_only(rep: &mut Reporter) -> Option<(i64, String)> {
        let args: Vec<String> = std::env::args().collect();
        for i in 0..args.len().saturating_sub(1) {
            if args[i] == "--luid" {
                if let Ok(v) = args[i + 1].parse::<i64>() {
                    rep.log(&format!("[discovery] Using CLI-specified LUID: {}", v));
                    return Some((v, String::from("(CLI --luid)")));
                }
            }
        }

        // Pure read-only DXGI metadata enumeration (VendorId == 0x8086 only).
        // Never initializes D3D11/CUDA/NVENC/NVDEC/AMF on NVIDIA or AMD GPUs.
        let mut buf = [0i8; 256];
        let luid = unsafe { qsv_find_intel_adapter_luid(buf.as_mut_ptr(), buf.len() as i32) };
        if luid != 0 {
            let desc = unsafe { CStr::from_ptr(buf.as_ptr()) }
                .to_string_lossy()
                .into_owned();
            rep.log(&format!(
                "[discovery] Found Intel adapter (DXGI read-only): '{}' (luid={})",
                desc, luid
            ));
            Some((luid, desc))
        } else {
            None
        }
    }

    fn run_no_intel_safety_check(rep: &mut Reporter) -> bool {
        rep.log("\n=== NON-INTEL HOST SAFETY CHECK (libvpl v2.18.0) ===");
        rep.log("  [info] No Intel GPU adapter (VendorId=0x8086) detected via DXGI.");
        rep.log("  [info] NVIDIA / AMD GPUs were NOT touched.");

        let drv_ok = unsafe { mfx_driver_support() };
        rep.log(&format!(
            "  [check] mfx_driver_support() returned {} (expected != 0 on non-Intel host)",
            drv_ok
        ));
        drv_ok != 0
    }

    fn run_functional_matrix(rep: &mut Reporter, luid: i64) -> bool {
        rep.log("\n=== PART 1: Native Intel oneVPL v2.18.0 Encode + Decode Matrix (1920x1080 @ 60fps) ===");
        std::env::remove_var("SOLUNAR_DISABLE_QSV_NATIVE");

        let w = 1920usize;
        let h = 1080usize;
        let mut tool = match Tool::new(luid) {
            Ok(t) => t,
            Err(_) => {
                rep.log(&format!("  [FAIL] Tool::new(luid={}) failed on Intel adapter", luid));
                return false;
            }
        };
        let tex = tool.get_texture(w as i32, h as i32);
        if tex.is_null() {
            rep.log("  [FAIL] tool.get_texture returned null");
            return false;
        }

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
            rep.log(&format!("  [run ] {:16} ...", m.name));
            let ctx = EncodeContext {
                f: FeatureContext {
                    driver: Driver::FFMPEG,
                    vendor: Driver::MFX,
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
                        rep.log(&format!("  [SKIP] {:16} unsupported on this Intel GPU", m.name));
                        continue;
                    } else {
                        rep.log(&format!("  [FAIL] {:16} init failed!", m.name));
                        all_ok = false;
                        continue;
                    }
                }
            };

            if !enc.is_native_qsv() {
                if m.optional {
                    rep.log(&format!("  [SKIP] {:16} fell back to FFmpeg (optional cap)", m.name));
                    continue;
                } else {
                    rep.log(&format!("  [FAIL] {:16} fell back to FFmpeg instead of qsv_native!", m.name));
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
                    rep.log(&format!("  [FAIL] {:16} texture upload hr=0x{:x}", m.name, hr));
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
                        rep.log(&format!("  [FAIL] {:16} frame {} returned 0 packets", m.name, i));
                        encode_ok = false;
                        break;
                    }
                    Err(e) => {
                        rep.log(&format!("  [FAIL] {:16} encode frame {} err={}", m.name, i, e));
                        encode_ok = false;
                        break;
                    }
                }
            }

            let repeat_bytes = match enc.encode_repeat(20 * 16) {
                Ok(frames) if !frames.is_empty() => frames[0].data.len(),
                _ => {
                    rep.log(&format!("  [FAIL] {:16} encode_repeat failed", m.name));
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
                    vendor: Driver::MFX,
                    data_format: m.fmt,
                    luid,
                };
                match Decoder::new(dec_ctx) {
                    Ok(mut dec) => {
                        let native_dec = dec.is_native_qsv();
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
                        "enc_us={}, conv_us={}, avg_us={}, qp={}, satd={}",
                        t.last_encode_us, t.last_convert_us, t.avg_encode_us, t.last_frame_qp, t.last_frame_satd
                    )
                })
                .unwrap_or_else(|| "no_telem".to_string());

            if encode_ok && decode_ok && key_count >= 1 && total_bytes > 0 && repeat_bytes > 0 {
                rep.log(&format!(
                    "  [PASS] {:16} avg_kb={:5.1}, rep={}B | {} | {}",
                    m.name,
                    (total_bytes as f64) / 20.0 / 1024.0,
                    repeat_bytes,
                    enc_meta,
                    decode_note,
                ));
            } else {
                rep.log(&format!(
                    "  [FAIL] {:16} enc_ok={}, dec_ok={}, keys={}, bytes={}, rep={} | {} | {}",
                    m.name, encode_ok, decode_ok, key_count, total_bytes, repeat_bytes, enc_meta, decode_note
                ));
                all_ok = false;
            }
        }

        all_ok
    }

    fn run_control_and_telemetry_test(rep: &mut Reporter, luid: i64) -> bool {
        rep.log("\n=== PART 2: Intel oneVPL v2.18.0 Runtime Control & Hardware Telemetry (SLNP Hooks) ===");
        std::env::remove_var("SOLUNAR_DISABLE_QSV_NATIVE");

        let w = 1920usize;
        let h = 1080usize;
        let mut tool = match Tool::new(luid) {
            Ok(t) => t,
            Err(_) => {
                rep.log("  [FAIL] Tool::new failed");
                return false;
            }
        };
        let tex = tool.get_texture(w as i32, h as i32);
        let mut pat = vec![0u8; w * h * 4];

        let enc_ctx = EncodeContext {
            f: FeatureContext {
                driver: Driver::FFMPEG,
                vendor: Driver::MFX,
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
        let mut enc = match Encoder::new_with_mode(enc_ctx, false, false, false) {
            Ok(e) if e.is_native_qsv() => e,
            _ => {
                rep.log("  [FAIL] QSV native encoder init failed in Part 2");
                return false;
            }
        };

        let dec_ctx = DecodeContext {
            device: Some(tool.device()),
            driver: Driver::FFMPEG,
            vendor: Driver::MFX,
            data_format: DataFormat::H265,
            luid,
        };
        let mut dec = match Decoder::new(dec_ctx) {
            Ok(d) if d.is_native_qsv() => d,
            _ => {
                rep.log("  [FAIL] QSV native decoder init failed in Part 2");
                return false;
            }
        };

        let mut ok = true;

        for i in 0..5usize {
            fill_animated_bgra(&mut pat, w, h, i * 3);
            unsafe {
                tool_texture_write_bgra(tex, pat.as_ptr(), w as i32, h as i32);
            }
            let pkts = match enc.encode(tex, (i as i64) * 16) {
                Ok(p) => p,
                Err(e) => {
                    rep.log(&format!("  [FAIL] baseline encode err={}", e));
                    return false;
                }
            };
            for p in pkts.iter() {
                if let Err(e) = dec.decode(&p.data) {
                    rep.log(&format!("  [FAIL] baseline decode err={}", e));
                    return false;
                }
            }
        }
        let t0 = match enc.telemetry() {
            Some(t) => t,
            None => {
                rep.log("  [FAIL] encoder telemetry missing");
                return false;
            }
        };
        rep.log(&format!(
            "  [baseline] frames={}, idrs={}, enc_us={}, conv_us={}, avg_us={}, bytes={}",
            t0.frames_encoded, t0.idr_count, t0.last_encode_us, t0.last_convert_us, t0.avg_encode_us, t0.last_frame_bytes
        ));
        if t0.frames_encoded != 5 || t0.idr_count != 1 || t0.last_encode_us == 0 || t0.last_frame_bytes == 0 {
            rep.log("  [FAIL] baseline encoder telemetry check failed");
            ok = false;
        }

        // Force IDR
        if let Err(e) = enc.force_idr() {
            rep.log(&format!("  [FAIL] force_idr err={}", e));
            return false;
        }
        fill_animated_bgra(&mut pat, w, h, 20);
        unsafe {
            tool_texture_write_bgra(tex, pat.as_ptr(), w as i32, h as i32);
        }
        let idr_pkts = match enc.encode(tex, 5 * 16) {
            Ok(p) => p,
            Err(e) => {
                rep.log(&format!("  [FAIL] encode after force_idr err={}", e));
                return false;
            }
        };
        let got_idr = idr_pkts.iter().any(|p| p.key != 0);
        for p in idr_pkts.iter() {
            let _ = dec.decode(&p.data);
        }
        let t1 = enc.telemetry().unwrap();
        rep.log(&format!(
            "  [force_idr] got_idr={}, idr_count={} (expected 2), last_is_key={}",
            got_idr, t1.idr_count, t1.last_frame_is_key
        ));
        if !got_idr || t1.idr_count != 2 || !t1.last_frame_is_key {
            rep.log("  [FAIL] force_idr check failed");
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
        if let Err(e) = enc.set_runtime_params(&params) {
            rep.log(&format!("  [FAIL] set_runtime_params err={}", e));
            return false;
        }
        for i in 6..12usize {
            fill_animated_bgra(&mut pat, w, h, i * 7);
            unsafe {
                tool_texture_write_bgra(tex, pat.as_ptr(), w as i32, h as i32);
            }
            let pkts = match enc.encode(tex, (i as i64) * 8) {
                Ok(p) => p,
                Err(e) => {
                    rep.log(&format!("  [FAIL] encode after reconfig err={}", e));
                    return false;
                }
            };
            for p in pkts.iter() {
                let _ = dec.decode(&p.data);
            }
        }
        let t2 = enc.telemetry().unwrap();
        rep.log(&format!(
            "  [reconfig] reconfig_count={}, bitrate={}kbps, fps={}, vbv_bits={}, max_bytes={}, qp_bounds=({:?},{:?})",
            t2.reconfig_count,
            t2.current_bitrate_kbps,
            t2.current_framerate,
            t2.current_vbv_bits,
            t2.current_max_frame_bytes,
            t2.current_min_qp,
            t2.current_max_qp
        ));
        if t2.reconfig_count < 1
            || t2.current_bitrate_kbps != 40_000
            || t2.current_framerate != 120
            || t2.current_max_frame_bytes != 50_000
        {
            rep.log("  [FAIL] atomic set_runtime_params telemetry mismatch");
            ok = false;
        }

        // Decoder control
        let _ = dec.set_max_display_delay(2);
        let dt_mid = dec.telemetry().unwrap();
        let _ = dec.flush();
        let _ = dec.set_max_display_delay(0);
        let dt = dec.telemetry().unwrap();
        rep.log(&format!(
            "  [qsv_dec_ctrl] frames={}, errors={}, mid_delay={}, final_delay={}, direct_interop={}, dec_us={}, conv_us={}, avg_us={}",
            dt.frames_decoded,
            dt.error_count,
            dt_mid.max_display_delay,
            dt.max_display_delay,
            dt.direct_interop,
            dt.last_decode_us,
            dt.last_convert_us,
            dt.avg_decode_us
        ));
        if dt.frames_decoded < 12
            || dt.error_count != 0
            || dt_mid.max_display_delay != 2
            || dt.max_display_delay != 0
            || !dt.direct_interop
        {
            rep.log("  [FAIL] decoder control/telemetry check failed");
            ok = false;
        }

        ok
    }

    pub fn run() {
        init_from_env(Env::default().filter_or(DEFAULT_FILTER_ENV, "info"));
        let mut rep = Reporter::new();
        rep.log("SolunarDesk Intel oneVPL (libvpl v2.18.0) Native Verification");
        rep.log(&format!("Report file: {}", rep.path.display()));
        rep.log("Isolation guarantee: DXGI VendorId=0x8086 only (NVIDIA/AMD GPUs untouched)");

        let drv_sts = unsafe { mfx_driver_support() };
        rep.log(&format!("[probe] mfx_driver_support() = {} (0 = oneVPL GPU runtime ready)", drv_sts));

        let intel = find_intel_adapter_only(&mut rep);

        match intel {
            Some((luid, desc)) => {
                rep.log(&format!("[target] Intel GPU: {} (luid={})", desc, luid));
                let p1_ok = run_functional_matrix(&mut rep, luid);
                let p2_ok = run_control_and_telemetry_test(&mut rep, luid);

                rep.log("\n=== SUMMARY ===");
                rep.log(&format!(
                    "  Part 1 (Intel oneVPL v2.18.0 Matrix): {}",
                    if p1_ok { "PASS" } else { "FAIL" }
                ));
                rep.log(&format!(
                    "  Part 2 (SLNP Control + Telemetry):    {}",
                    if p2_ok { "PASS" } else { "FAIL" }
                ));
                if !p1_ok || !p2_ok {
                    std::process::exit(1);
                }
            }
            None => {
                let ok = run_no_intel_safety_check(&mut rep);
                rep.log("\n=== SUMMARY ===");
                rep.log(&format!(
                    "  Non-Intel Host Safety Check: {}",
                    if ok { "PASS" } else { "FAIL" }
                ));
                if !ok {
                    std::process::exit(1);
                }
            }
        }
    }
}
