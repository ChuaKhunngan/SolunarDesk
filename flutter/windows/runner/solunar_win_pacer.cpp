#include "solunar_win_pacer.h"

#include "solunar_win_hdr_direct.h"

#include <d3d11.h>
#include <d3d11_4.h>
#include <dwmapi.h>
#include <dxgi.h>
#include <windows.h>
#include <wrl/client.h>

#include <algorithm>
#include <array>
#include <atomic>
#include <cmath>
#include <condition_variable>
#include <cstdint>
#include <cstdio>
#include <deque>
#include <memory>
#include <mutex>
#include <string>
#include <thread>
#include <unordered_map>
#include <vector>

namespace {

using Microsoft::WRL::ComPtr;

constexpr size_t kMaxQueueCapacity = 16;
constexpr size_t kCopyRingSize = 18;
constexpr double kIdleSleepTimeoutSec = 1.5;

double NowSeconds() {
  static LARGE_INTEGER freq = []() {
    LARGE_INTEGER f{};
    QueryPerformanceFrequency(&f);
    if (f.QuadPart <= 0) f.QuadPart = 1;
    return f;
  }();
  LARGE_INTEGER now{};
  QueryPerformanceCounter(&now);
  return static_cast<double>(now.QuadPart) / static_cast<double>(freq.QuadPart);
}

// Queries the active monitor's refresh period in seconds (supports 60-480Hz).
double QueryRefreshPeriodSec(HWND hwnd, HMONITOR* out_monitor) {
  HMONITOR monitor = nullptr;
  if (hwnd && IsWindow(hwnd)) {
    monitor = MonitorFromWindow(hwnd, MONITOR_DEFAULTTONEAREST);
  }
  if (!monitor) {
    POINT pt{0, 0};
    monitor = MonitorFromPoint(pt, MONITOR_DEFAULTTOPRIMARY);
  }
  if (out_monitor) {
    *out_monitor = monitor;
  }

  if (monitor) {
    MONITORINFOEXW mi{};
    mi.cbSize = sizeof(mi);
    if (GetMonitorInfoW(monitor, &mi)) {
      DEVMODEW dm{};
      dm.dmSize = sizeof(dm);
      if (EnumDisplaySettingsW(mi.szDevice, ENUM_CURRENT_SETTINGS, &dm) &&
          dm.dmDisplayFrequency >= 30 && dm.dmDisplayFrequency <= 480) {
        return 1.0 / static_cast<double>(dm.dmDisplayFrequency);
      }
    }
  }

  DWM_TIMING_INFO ti{};
  ti.cbSize = sizeof(ti);
  if (SUCCEEDED(DwmGetCompositionTimingInfo(nullptr, &ti)) &&
      ti.qpcRefreshPeriod > 0) {
    LARGE_INTEGER freq{};
    if (QueryPerformanceFrequency(&freq) && freq.QuadPart > 0) {
      double period =
          static_cast<double>(ti.qpcRefreshPeriod) / static_cast<double>(freq.QuadPart);
      if (period >= (1.0 / 480.0) && period <= (1.0 / 30.0)) {
        return period;
      }
    }
  }

  return 1.0 / 60.0;
}

std::atomic<uint64_t> g_next_copy_fence_id{1};

// Pure VRAM-to-VRAM shared copy ring ensuring queued frames remain immutable
// even if the decoder reuses src_tex, paired with a shared ID3D11Fence so a
// separate DirectComposition D3D11 device never samples a slot before
// CopyResource completes on the GPU (zero CPU stall).
struct GpuCopyRing {
  ComPtr<ID3D11Device> device;
  ComPtr<ID3D11Fence> fence;
  HANDLE fence_shared_handle = nullptr;
  uint64_t fence_id = 0;
  uint64_t fence_value = 0;
  ComPtr<ID3D11Query> fallback_event_query;
  UINT width = 0;
  UINT height = 0;
  DXGI_FORMAT format = DXGI_FORMAT_UNKNOWN;
  ComPtr<ID3D11Texture2D> slots[kCopyRingSize];
  size_t index = 0;

  ~GpuCopyRing() { Reset(); }

  void Reset() {
    if (fence_shared_handle) {
      CloseHandle(fence_shared_handle);
      fence_shared_handle = nullptr;
    }
    fence.Reset();
    fence_id = 0;
    fence_value = 0;
    fallback_event_query.Reset();
    device.Reset();
    width = 0;
    height = 0;
    format = DXGI_FORMAT_UNKNOWN;
    for (size_t i = 0; i < kCopyRingSize; ++i) {
      slots[i].Reset();
    }
    index = 0;
  }

  ComPtr<ID3D11Texture2D> CopyFrom(ID3D11Texture2D* src,
                                   HANDLE* out_fence_handle = nullptr,
                                   uint64_t* out_fence_id = nullptr,
                                   uint64_t* out_fence_value = nullptr) {
    if (out_fence_handle) *out_fence_handle = nullptr;
    if (out_fence_id) *out_fence_id = 0;
    if (out_fence_value) *out_fence_value = 0;
    if (!src) return nullptr;

    D3D11_TEXTURE2D_DESC src_desc{};
    src->GetDesc(&src_desc);
    if (src_desc.Width == 0 || src_desc.Height == 0) return src;

    ComPtr<ID3D11Device> dev;
    src->GetDevice(&dev);
    if (!dev) return src;

    ComPtr<ID3D11DeviceContext> ctx;
    dev->GetImmediateContext(&ctx);
    if (!ctx) return src;

    if (device.Get() != dev.Get() || width != src_desc.Width ||
        height != src_desc.Height || format != src_desc.Format || !slots[0]) {
      Reset();
      device = dev;
      width = src_desc.Width;
      height = src_desc.Height;
      format = src_desc.Format;

      D3D11_TEXTURE2D_DESC desc{};
      desc.Width = src_desc.Width;
      desc.Height = src_desc.Height;
      desc.MipLevels = 1;
      desc.ArraySize = 1;
      desc.Format = src_desc.Format;
      desc.SampleDesc.Count = 1;
      desc.SampleDesc.Quality = 0;
      desc.Usage = D3D11_USAGE_DEFAULT;
      desc.BindFlags = D3D11_BIND_SHADER_RESOURCE | D3D11_BIND_RENDER_TARGET;
      desc.CPUAccessFlags = 0;
      desc.MiscFlags = D3D11_RESOURCE_MISC_SHARED;

      for (size_t i = 0; i < kCopyRingSize; ++i) {
        if (FAILED(dev->CreateTexture2D(&desc, nullptr, &slots[i]))) {
          Reset();
          return src;
        }
      }

      // Use producer-side D3D11_QUERY_EVENT instead of cross-device shared
      // ID3D11Fence: on AMD Adrenalin D3D11 drivers, signaling a shared
      // ID3D11Fence on a video-enabled decode device and waiting on a separate
      // DirectComposition device stalls swap_chain_->Present() for ~500ms per
      // frame. Waiting on D3D11_QUERY_EVENT after CopyResource completes in
      // <0.2ms on the decode thread and guarantees the shared slot is ready
      // across all GPU vendors (AMD, NVIDIA, Intel).
      D3D11_QUERY_DESC qdesc{};
      qdesc.Query = D3D11_QUERY_EVENT;
      dev->CreateQuery(&qdesc, &fallback_event_query);
    }

    const size_t slot = index;
    index = (index + 1) % kCopyRingSize;
    ID3D11Texture2D* dst = slots[slot].Get();
    ctx->CopyResource(dst, src);

    if (fallback_event_query) {
      ctx->End(fallback_event_query.Get());
      ctx->Flush();
      const double deadline = NowSeconds() + 0.050;
      while (ctx->GetData(fallback_event_query.Get(), nullptr, 0, 0) ==
             S_FALSE) {
        if (NowSeconds() >= deadline) break;
        SwitchToThread();
      }
    } else {
      ctx->Flush();
    }
    return slots[slot];
  }
};

HMODULE ResolveCoreModule() {
  if (HMODULE dll = GetModuleHandleW(L"libsolunardesk.dll")) {
    return dll;
  }
  return GetModuleHandleW(nullptr);
}

bool IsDebugLogMode() {
  using IsDebugFn = int (*)();
  static IsDebugFn fn = []() -> IsDebugFn {
    HMODULE mod = ResolveCoreModule();
    if (!mod) return nullptr;
    return reinterpret_cast<IsDebugFn>(
        GetProcAddress(mod, "solunar_is_debug_mode"));
  }();
  return fn ? (fn() != 0) : false;
}

void EmitPacerLog(const std::string& line) {
  using LogStatsFn = void (*)(const char*);
  static LogStatsFn fn = []() -> LogStatsFn {
    HMODULE mod = ResolveCoreModule();
    if (!mod) return nullptr;
    return reinterpret_cast<LogStatsFn>(
        GetProcAddress(mod, "solunar_log_pacer_stats"));
  }();
  if (fn) {
    fn(line.c_str());
  } else {
    std::string dbg = "[FramePacer] " + line + "\n";
    OutputDebugStringA(dbg.c_str());
  }
}

struct SolunarPhaseConfigC {
  uint32_t scene_policy;
  uint32_t fps_mode;
  float target_fps;
  float min_fps;
  uint32_t max_pacing_buffer_us;
  uint32_t width;
  uint32_t height;
  uint8_t is_10bit;
  uint8_t _pad[3];
};
static_assert(sizeof(SolunarPhaseConfigC) == 32, "SolunarPhaseConfigC size mismatch");

struct SolunarPhaseClientObsC {
  uint64_t capture_ts_us;
  uint64_t client_ready_ts_us;
  uint32_t decode_us;
  uint32_t render_us;
  uint32_t vsync_period_us;
  int32_t vsync_phase_err_us;
  uint32_t input_event_count;
  float drag_velocity;
  uint8_t missed_vsync;
  uint8_t gamepad_active;
  uint8_t _pad[2];
};
static_assert(sizeof(SolunarPhaseClientObsC) == 48, "SolunarPhaseClientObsC size mismatch");

struct SolunarPhaseClientDecisionC {
  uint32_t pacing_buffer_us;
  uint32_t max_display_delay;
  float interact_prob;
  uint32_t cvar_jitter_us;
  uint8_t has_feedback;
  uint8_t feedback_bytes[22];
  uint8_t _pad;
};
static_assert(sizeof(SolunarPhaseClientDecisionC) == 40, "SolunarPhaseClientDecisionC size mismatch");

struct PhasePacerApi {
  using NewFn = void* (*)(const SolunarPhaseConfigC*);
  using FreeFn = void (*)(void*);
  using UpdateConfigFn = void (*)(void*, const SolunarPhaseConfigC*);
  using StepFn = int32_t (*)(void*, const SolunarPhaseClientObsC*, SolunarPhaseClientDecisionC*);
  using SubmitFbFn = void (*)(const uint8_t*, size_t);
  using GetTimingFn = int32_t (*)(uint64_t*, uint32_t*, uint32_t*);
  using GetConfigFn = uint64_t (*)(SolunarPhaseConfigC*);
  using IsGamepadActiveFn = uint8_t (*)();

  NewFn create = nullptr;
  FreeFn destroy = nullptr;
  UpdateConfigFn update_config = nullptr;
  StepFn step = nullptr;
  SubmitFbFn submit_feedback = nullptr;
  GetTimingFn get_timing = nullptr;
  GetConfigFn get_config = nullptr;
  IsGamepadActiveFn is_gamepad_active = nullptr;

  bool ready() const { return create && destroy && step; }
};

const PhasePacerApi& GetPhasePacerApi() {
  static PhasePacerApi api = []() {
    PhasePacerApi a{};
    HMODULE mod = ResolveCoreModule();
    if (!mod) return a;
    a.create = reinterpret_cast<PhasePacerApi::NewFn>(
        GetProcAddress(mod, "solunar_phase_pacer_new"));
    a.destroy = reinterpret_cast<PhasePacerApi::FreeFn>(
        GetProcAddress(mod, "solunar_phase_pacer_free"));
    a.update_config = reinterpret_cast<PhasePacerApi::UpdateConfigFn>(
        GetProcAddress(mod, "solunar_phase_pacer_update_config"));
    a.step = reinterpret_cast<PhasePacerApi::StepFn>(
        GetProcAddress(mod, "solunar_phase_pacer_step"));
    a.submit_feedback = reinterpret_cast<PhasePacerApi::SubmitFbFn>(
        GetProcAddress(mod, "solunar_phase_submit_client_feedback"));
    a.get_timing = reinterpret_cast<PhasePacerApi::GetTimingFn>(
        GetProcAddress(mod, "solunar_phase_get_latest_frame_timing"));
    a.get_config = reinterpret_cast<PhasePacerApi::GetConfigFn>(
        GetProcAddress(mod, "solunar_phase_get_client_config"));
    a.is_gamepad_active = reinterpret_cast<PhasePacerApi::IsGamepadActiveFn>(
        GetProcAddress(mod, "solunar_phase_is_gamepad_active"));
    return a;
  }();
  return api;
}

struct PhasePacerHandle {
  void* ptr = nullptr;
  uint64_t config_gen = 0;
  PhasePacerHandle() = default;
  PhasePacerHandle(const PhasePacerHandle&) = delete;
  PhasePacerHandle& operator=(const PhasePacerHandle&) = delete;
  PhasePacerHandle(PhasePacerHandle&& other) noexcept
      : ptr(other.ptr), config_gen(other.config_gen) {
    other.ptr = nullptr;
    other.config_gen = 0;
  }
  PhasePacerHandle& operator=(PhasePacerHandle&& other) noexcept {
    if (this != &other) {
      Reset();
      ptr = other.ptr;
      config_gen = other.config_gen;
      other.ptr = nullptr;
      other.config_gen = 0;
    }
    return *this;
  }
  ~PhasePacerHandle() { Reset(); }
  void Reset() {
    if (ptr) {
      const auto& api = GetPhasePacerApi();
      if (api.destroy) api.destroy(ptr);
      ptr = nullptr;
    }
    config_gen = 0;
  }
  void EnsureInit(double period_sec) {
    if (ptr) return;
    const auto& api = GetPhasePacerApi();
    if (!api.ready()) return;
    SolunarPhaseConfigC cfg{};
    cfg.scene_policy = 1;  // Balanced
    cfg.fps_mode = 0;      // VFR
    const double hz = (period_sec > 0.0) ? (1.0 / period_sec) : 60.0;
    cfg.target_fps = static_cast<float>((std::clamp)(hz, 30.0, 480.0));
    cfg.min_fps = 24.0f;
    cfg.max_pacing_buffer_us = 45000;
    cfg.width = 1920;
    cfg.height = 1080;
    cfg.is_10bit = 0;
    if (api.get_config) {
      SolunarPhaseConfigC live_cfg = cfg;
      const uint64_t gen = api.get_config(&live_cfg);
      if (gen > 0) {
        if (live_cfg.target_fps < 15.0f) {
          live_cfg.target_fps = cfg.target_fps;
        }
        cfg = live_cfg;
        config_gen = gen;
      }
    }
    ptr = api.create(&cfg);
  }
  void SyncConfig(double period_sec) {
    if (!ptr) return;
    const auto& api = GetPhasePacerApi();
    if (!api.get_config || !api.update_config) return;
    const uint64_t cur_gen = api.get_config(nullptr);
    if (cur_gen == 0 || cur_gen == config_gen) return;
    SolunarPhaseConfigC cfg{};
    const uint64_t fetched_gen = api.get_config(&cfg);
    if (fetched_gen > 0) {
      if (cfg.target_fps < 15.0f) {
        const double hz = (period_sec > 0.0) ? (1.0 / period_sec) : 60.0;
        cfg.target_fps = static_cast<float>((std::clamp)(hz, 30.0, 480.0));
      }
      api.update_config(ptr, &cfg);
      config_gen = fetched_gen;
    }
  }
};

double Percentile(std::vector<double>& vals, double p) {
  if (vals.empty()) return 0.0;
  std::sort(vals.begin(), vals.end());
  size_t idx = static_cast<size_t>(static_cast<double>(vals.size() - 1) * p);
  if (idx >= vals.size()) idx = vals.size() - 1;
  return vals[idx];
}

struct QueuedFrame {
  ComPtr<ID3D11Texture2D> texture;
  HANDLE fence_handle = nullptr;
  uint64_t fence_id = 0;
  uint64_t fence_value = 0;
  double arrival_time = 0.0;
  uint64_t capture_ts_us = 0;
};

constexpr size_t kCadenceWindowSize = 72;

struct StreamCopyRing {
  std::mutex mutex;
  GpuCopyRing ring;
};

struct OutputStreamState {
  SolunarWinDeliverTextureFn deliver_fn = nullptr;
  std::shared_ptr<StreamCopyRing> copy_ring;
  std::deque<QueuedFrame> queue;
  bool delivered_first_frame = false;
  double last_arrival_time = 0.0;
  bool has_capture_clock_offset = false;
  double capture_clock_offset_sec = 0.0;
  std::deque<double> recent_dts;
  double recent_dt_sum = 0.0;
  double ema_interval = 1.0 / 60.0;
  double jitter_envelope = 0.001;
  double last_base_cadence = 1.0 / 60.0;
  double locked_divisor = 0.0;
  double ema_queue_depth = 0.0;
  int vsync_ticks_remaining = 0;
  int drift_cooldown_frames = 0;
  double frac_vsync_phase = 1.0;
  double oversample_phase = 1.0;
  int consecutive_two_count = 0;
  PhasePacerHandle phase_pacer;
  double phase_cushion_frames = 0.0;
  float phase_interact_prob = 0.0f;
  bool phase_has_decision = false;

  // 2-second lightweight telemetry window
  double stats_window_start = 0.0;
  int stats_in_count = 0;
  int stats_out_count = 0;
  int stats_drops = 0;
  int stats_repeats = 0;
  size_t stats_max_q = 0;
  double stats_last_del_time = 0.0;
  std::vector<double> stats_arr_ms;
  std::vector<double> stats_del_ms;
};

void UpdateCaptureClockOffset(OutputStreamState& st,
                              uint64_t capture_ts_us,
                              double now) {
  if (capture_ts_us == 0) return;
  const double cap_sec = static_cast<double>(capture_ts_us) * 1e-6;
  const double raw_offset = now - cap_sec;
  if (!st.has_capture_clock_offset ||
      std::fabs(raw_offset - st.capture_clock_offset_sec) > 2.0) {
    st.capture_clock_offset_sec = raw_offset;
    st.has_capture_clock_offset = true;
  } else if (raw_offset < st.capture_clock_offset_sec) {
    st.capture_clock_offset_sec =
        st.capture_clock_offset_sec * 0.5 + raw_offset * 0.5;
  } else {
    st.capture_clock_offset_sec +=
        (raw_offset - st.capture_clock_offset_sec) * 0.0005;
  }
}

double EffectiveFrameAge(const OutputStreamState& st,
                         const QueuedFrame& qf,
                         double now) {
  const double arr_age = (std::max)(0.0, now - qf.arrival_time);
  if (qf.capture_ts_us > 0 && st.has_capture_clock_offset) {
    const double transit_age = (std::max)(
        0.0,
        now - (static_cast<double>(qf.capture_ts_us) * 1e-6 +
               st.capture_clock_offset_sec));
    return (std::max)(arr_age, transit_age);
  }
  return arr_age;
}

// Sticky integer-divisor cadence lock with hysteresis: prevents transient
// Wi-Fi / AWDL arrival bursts from pulling a locked 120fps (2xVSync) or
// 60fps (4xVSync) stream into non-integer beat-frequency judder.
double ComputeBaseCadence(OutputStreamState& st, double period) {
  if (period <= 0.0) return 1.0 / 60.0;
  const double raw_interval =
      (st.recent_dts.size() >= 4) ? st.ema_interval : period;
  const double source_interval = (std::max)(period, raw_interval);
  const double ratio = source_interval / period;
  if (ratio <= 1.08) {
    st.locked_divisor = 1.0;
    return period;
  }
  if (st.locked_divisor >= 2.0 && st.locked_divisor <= 8.0) {
    if (std::fabs(ratio - st.locked_divisor) <= 0.14 * st.locked_divisor) {
      return st.locked_divisor * period;
    }
    st.locked_divisor = 0.0;
  }
  const double nearest_k = std::round(ratio);
  if (nearest_k >= 2.0 && nearest_k <= 8.0 &&
      std::fabs(ratio - nearest_k) <= 0.08 * nearest_k) {
    st.locked_divisor = nearest_k;
    return nearest_k * period;
  }
  st.locked_divisor = 0.0;
  return source_interval;
}

double ComputeTargetCushion(double jitter_envelope, double base_cadence) {
  if (jitter_envelope >= 0.022 || jitter_envelope >= base_cadence * 2.2) {
    return 4.0;
  }
  if (jitter_envelope >= 0.015 || jitter_envelope >= base_cadence * 1.5) {
    return 3.0;
  }
  if (jitter_envelope >= 0.010 || jitter_envelope >= base_cadence * 1.0) {
    return 2.25;
  }
  if (jitter_envelope >= 0.006 || jitter_envelope >= base_cadence * 0.65) {
    return 1.5;
  }
  if (jitter_envelope >= 0.003 || jitter_envelope >= base_cadence * 0.30) {
    return 1.0;
  }
  return 0.5;
}

// Gentle drift correction for non-integer heterogeneous ratios (e.g. 144Hz/60fps
// or 240Hz/90fps). Integer-locked ratios use exact VSync tick counting instead.
double ComputePacedInterval(double base_cadence,
                            double period,
                            double smoothed_queue_depth,
                            double target_cushion) {
  const double error = smoothed_queue_depth - target_cushion;
  double paced = base_cadence;
  if (error > 1.0) {
    const double nudge = (std::min)(0.04, (error - 1.0) * 0.02);
    paced = base_cadence * (1.0 - nudge);
  } else if (error < -1.0) {
    const double nudge = (std::min)(0.04, (-error - 1.0) * 0.02);
    paced = base_cadence * (1.0 + nudge);
  }
  return (std::max)(period, paced);
}

// Schedules the next delivery after emitting a frame on the current VSync tick:
// - Locked integer divisor K >= 1: exact K VSync ticks with rare +/-1 tick
//   drift correction only outside a wide +/-1.5 frame deadband and 24-frame
//   cooldown (zero floating-point drift / zero periodic 12.5ms beat hitches).
// - Non-integer ratio (locked_divisor == 0): Bresenham fractional VSync phase
//   accumulator for optimal minimum-judder pulldown.
void ScheduleNextDelivery(OutputStreamState& st,
                          double base_cadence,
                          double period,
                          double target_cushion) {
  if (st.drift_cooldown_frames > 0) {
    st.drift_cooldown_frames -= 1;
  }
  if (st.locked_divisor >= 1.0) {
    int k = static_cast<int>(std::lround(st.locked_divisor));
    if (k < 1) k = 1;
    const double err = st.ema_queue_depth - target_cushion;
    if (st.drift_cooldown_frames == 0) {
      if (err > 1.5 && k > 1) {
        k -= 1;
        st.drift_cooldown_frames = 24;
      } else if (err < -1.5) {
        k += 1;
        st.drift_cooldown_frames = 24;
      }
    }
    st.vsync_ticks_remaining = k;
    st.frac_vsync_phase = 0.0;
  } else {
    st.vsync_ticks_remaining = 0;
    if (st.frac_vsync_phase >= 1.0) {
      st.frac_vsync_phase -= 1.0;
      if (st.frac_vsync_phase >= 1.0) {
        st.frac_vsync_phase = 0.0;
      }
    }
  }
}

std::string MaybeFlushStats(OutputStreamState& st,
                            double now,
                            double period,
                            bool enabled) {
  if (st.stats_window_start == 0.0) {
    st.stats_window_start = now;
    return {};
  }
  const double elapsed = now - st.stats_window_start;
  if (elapsed < 2.0) return {};

  std::string out;
  if (IsDebugLogMode() && (st.stats_in_count > 0 || st.stats_out_count > 0)) {
    const double in_fps = static_cast<double>(st.stats_in_count) / elapsed;
    const double out_fps = static_cast<double>(st.stats_out_count) / elapsed;
    const int hz = (period > 0.0) ? static_cast<int>(std::lround(1.0 / period)) : 60;
    const double arr_p50 = Percentile(st.stats_arr_ms, 0.50);
    const double arr_p95 = Percentile(st.stats_arr_ms, 0.95);
    const double arr_max = st.stats_arr_ms.empty() ? 0.0 : st.stats_arr_ms.back();
    const double del_p50 = Percentile(st.stats_del_ms, 0.50);
    const double del_p95 = Percentile(st.stats_del_ms, 0.95);
    const double del_max = st.stats_del_ms.empty() ? 0.0 : st.stats_del_ms.back();
    char buf[320];
    std::snprintf(
        buf, sizeof(buf),
        "Windows pacer=%d hz=%d in=%.1ffps out=%.1ffps arr_ms(p50=%.2f p95=%.2f max=%.2f) del_ms(p50=%.2f p95=%.2f max=%.2f) drops=%d repeats=%d q_max=%zu jit=%.2fms cad=%.2fms ip=%.2f",
        enabled ? 1 : 0, hz, in_fps, out_fps,
        arr_p50, arr_p95, arr_max,
        del_p50, del_p95, del_max,
        st.stats_drops, st.stats_repeats, st.stats_max_q,
        st.jitter_envelope * 1000.0, st.last_base_cadence * 1000.0,
        st.phase_interact_prob);
    out = buf;
  }
  st.stats_window_start = now;
  st.stats_in_count = 0;
  st.stats_out_count = 0;
  st.stats_drops = 0;
  st.stats_repeats = 0;
  st.stats_max_q = 0;
  st.stats_arr_ms.clear();
  st.stats_del_ms.clear();
  return out;
}

class SolunarWinFramePacer {
 public:
  static SolunarWinFramePacer& Instance() {
    static SolunarWinFramePacer instance;
    return instance;
  }

  void SetEnabled(bool enabled) {
    enabled_.store(enabled, std::memory_order_release);
    if (!enabled) {
      // Collapse any multi-frame pacing backlog down to the single freshest
      // frame so Pacer-OFF immediately switches to 0-queue-delay VSync mailbox.
      std::lock_guard<std::mutex> lock(queue_mutex_);
      for (auto& kv : streams_) {
        auto& st = kv.second;
        while (st.queue.size() > 1) {
          st.queue.pop_front();
        }
        st.vsync_ticks_remaining = 0;
        st.drift_cooldown_frames = 0;
        st.frac_vsync_phase = 1.0;
        st.oversample_phase = 1.0;
        st.locked_divisor = 0.0;
        st.ema_queue_depth = 0.0;
        st.consecutive_two_count = 0;
      }
    }
    cv_.notify_one();
  }

  void SetTargetWindow(HWND hwnd) {
    {
      std::lock_guard<std::mutex> lock(window_mutex_);
      target_hwnd_ = hwnd;
      cached_monitor_ = nullptr;
      cached_dxgi_output_.Reset();
    }
    refresh_period_sec_.store(QueryRefreshPeriodSec(hwnd, nullptr),
                              std::memory_order_relaxed);
    SolunarWinHdrSetTargetWindow(hwnd);
  }

  void SetFullscreenMode(bool fullscreen) {
    fullscreen_.store(fullscreen, std::memory_order_release);
    SolunarWinHdrSetFullscreen(fullscreen ? 1 : 0);
  }

  void SubmitTexture(void* output_ptr,
                     void* d3d11_tex,
                     float /*sharpness*/,
                     SolunarWinDeliverTextureFn deliver_fn) {
    if (!output_ptr || !d3d11_tex || !deliver_fn) return;
    last_sharpness_.store(0.0f, std::memory_order_relaxed);

    const bool pacing_enabled = enabled_.load(std::memory_order_acquire);
    // Windowed non-direct Pacer-OFF can deliver directly to Flutter's VSync-
    // latched texture compositor with 0ms delay. Fullscreen DirectComposition
    // Pacer-OFF uses a 0-queue-delay VSync-aligned 1-slot latest-frame mailbox
    // in WorkerLoop below so Wi-Fi arrival clumps never thrash FLIP_DISCARD.
    if (!pacing_enabled &&
        SolunarWinDirectHasActiveTargetForOutput(output_ptr) == 0) {
      deliver_fn(output_ptr, d3d11_tex);
      const double now = NowSeconds();
      std::string log_line;
      {
        std::lock_guard<std::mutex> lock(queue_mutex_);
        auto& st = streams_[output_ptr];
        active_stream_count_.store(streams_.size(), std::memory_order_release);
        if (st.last_arrival_time > 0.0) {
          const double dt = now - st.last_arrival_time;
          if (dt >= 0.0002 && dt <= 0.5) st.stats_arr_ms.push_back(dt * 1000.0);
        }
        st.last_arrival_time = now;
        if (st.stats_last_del_time > 0.0) {
          const double dt = now - st.stats_last_del_time;
          if (dt >= 0.0002 && dt <= 0.5) st.stats_del_ms.push_back(dt * 1000.0);
        }
        st.stats_last_del_time = now;
        st.stats_in_count += 1;
        st.stats_out_count += 1;
        log_line = MaybeFlushStats(
            st, now, refresh_period_sec_.load(std::memory_order_relaxed), false);
      }
      if (!log_line.empty()) EmitPacerLog(log_line);
      return;
    }

    // Zero-overhead frame preparation on the decode thread (never stalling VSync):
    // - When DirectComposition direct scanout is NOT active for this output and
    //   CAS sharpening is enabled, run CAS directly into CAS's 8-slot shared
    //   VRAM output ring (eliminating both the GpuCopyRing copy AND any shader
    //   work/Flush on the VSync worker thread).
    // - When DirectComposition IS active (fullscreen direct scanout) or CAS is
    //   off, copy the raw texture into this stream's dedicated copy ring so
    //   DirectComposition can run 1-pass CAS + YUV/HDR straight to hardware.
    std::shared_ptr<StreamCopyRing> copy_ring;
    bool is_first_frame_for_stream = false;
    {
      std::lock_guard<std::mutex> lock(queue_mutex_);
      if (shutdown_) {
        EmitPacerLog("Windows pacer=1 skipped: shutdown_=true");
        return;
      }
      auto& st = streams_[output_ptr];
      active_stream_count_.store(streams_.size(), std::memory_order_release);
      is_first_frame_for_stream = !st.delivered_first_frame;
      if (!st.copy_ring) {
        st.copy_ring = std::make_shared<StreamCopyRing>();
      }
      copy_ring = st.copy_ring;
    }
    (void)is_first_frame_for_stream;
    ComPtr<ID3D11Texture2D> owned_tex;
    HANDLE owned_fence_handle = nullptr;
    uint64_t owned_fence_id = 0;
    uint64_t owned_fence_value = 0;
    {
      std::lock_guard<std::mutex> clock(copy_ring->mutex);
      owned_tex = copy_ring->ring.CopyFrom(
          static_cast<ID3D11Texture2D*>(d3d11_tex), &owned_fence_handle,
          &owned_fence_id, &owned_fence_value);
    }
    if (!owned_tex) {
      EmitPacerLog("Windows pacer=1 fallback: owned_tex is null");
      deliver_fn(output_ptr, d3d11_tex);
      return;
    }

    // Cache the ID3D11Device for DXGI Output VBlank enumeration if needed.
    {
      std::lock_guard<std::mutex> wlock(window_mutex_);
      if (!dxgi_device_ref_) {
        ComPtr<ID3D11Device> dev;
        owned_tex->GetDevice(&dev);
        dxgi_device_ref_ = dev;
      }
    }

    const double now = NowSeconds();
    bool deliver_sync_first = false;
    bool is_shutdown = false;
    bool has_phase_fb = false;
    uint8_t phase_fb_bytes[22]{};
    {
      std::lock_guard<std::mutex> lock(queue_mutex_);
      if (shutdown_) {
        is_shutdown = true;
      } else {
        EnsureWorkerStartedLocked();

        auto& st = streams_[output_ptr];
        active_stream_count_.store(streams_.size(), std::memory_order_release);
        st.deliver_fn = deliver_fn;
        if (!st.delivered_first_frame) {
          // Deliver the very first frame synchronously before returning so
          // D3D11Output::EnsureTexture initializes surface_desc_ (DXGI shared
          // handle, width, height) before EventToUI::Texture mounts the widget.
          st.delivered_first_frame = true;
          st.last_arrival_time = now;
          st.stats_last_del_time = now;
          st.stats_in_count += 1;
          st.stats_out_count += 1;
          last_global_activity_ = now;
          deliver_sync_first = true;
        } else if (!pacing_enabled) {
          // 0-queue-delay VSync-aligned latest-frame mailbox (Pacer OFF in
          // fullscreen DirectComposition): always keep only the single newest
          // decoded texture and latch it cleanly on the next VSync tick.
          if (st.last_arrival_time > 0.0) {
            const double dt = now - st.last_arrival_time;
            if (dt >= 0.0002 && dt <= 0.5) {
              st.stats_arr_ms.push_back(dt * 1000.0);
            }
          }
          st.last_arrival_time = now;
          st.stats_in_count += 1;
          if (!st.queue.empty()) {
            st.queue.clear();
            st.stats_drops += 1;
          }
          QueuedFrame qf{};
          qf.texture = owned_tex;
          qf.fence_handle = owned_fence_handle;
          qf.fence_id = owned_fence_id;
          qf.fence_value = owned_fence_value;
          qf.arrival_time = now;
          st.queue.push_back(std::move(qf));
          if (st.queue.size() > st.stats_max_q) {
            st.stats_max_q = st.queue.size();
          }
          last_global_activity_ = now;
        } else {
          const double period = effective_period_sec_.load(std::memory_order_relaxed);
          const double dt =
              (st.last_arrival_time > 0.0) ? (now - st.last_arrival_time) : 0.0;
          const double vfr_idle_threshold = (std::max)(period * 4.0, 0.075);
          const double hard_idle_threshold = (std::max)(period * 6.0, 0.180);

          if (st.last_arrival_time == 0.0 ||
              (st.queue.empty() && dt > vfr_idle_threshold) ||
              dt > hard_idle_threshold) {
            // Zone 0: VFR Idle Instant Wakeup -- preserve queue across 45-75ms
            // Wi-Fi/AWDL radio stalls while waking instantly after real idle.
            st.queue.clear();
            st.vsync_ticks_remaining = 0;
            st.drift_cooldown_frames = 0;
            st.frac_vsync_phase = 1.0;
            st.oversample_phase = 1.0;
            st.ema_queue_depth = 0.0;
            if (dt > 3.0) {
              st.recent_dts.clear();
              st.recent_dt_sum = 0.0;
              st.ema_interval = period;
              st.locked_divisor = 0.0;
            }
            st.jitter_envelope = (std::max)(0.0005, st.jitter_envelope * 0.5);
            st.consecutive_two_count = 0;
          } else {
            if (dt >= 0.0002 && dt <= 0.5) {
              st.stats_arr_ms.push_back(dt * 1000.0);
            }
            st.recent_dts.push_back(dt);
            st.recent_dt_sum += dt;
            if (st.recent_dts.size() > kCadenceWindowSize) {
              st.recent_dt_sum -= st.recent_dts.front();
              st.recent_dts.pop_front();
            }
            const double window_mean =
                st.recent_dt_sum / static_cast<double>(st.recent_dts.size());
            if (st.recent_dts.size() <= 4) {
              st.ema_interval = window_mean;
            } else {
              st.ema_interval = st.ema_interval * 0.85 + window_mean * 0.15;
            }
            const double deviation = std::fabs(dt - window_mean);
            if (deviation > st.jitter_envelope) {
              st.jitter_envelope = st.jitter_envelope * 0.70 + deviation * 0.30;
            } else {
              st.jitter_envelope = st.jitter_envelope * 0.96 + deviation * 0.04;
            }
          }

          // Oversampled input (in_fps > display Hz): smoothly decimate excess
          // frames using a fractional phase accumulator so queue never builds
          // into periodic multi-frame hard-overflow jumps.
          bool oversample_drop = false;
          if (st.recent_dts.size() >= 6 && period > 0.0 &&
              st.ema_interval < period * 0.96) {
            st.oversample_phase += st.ema_interval / period;
            if (st.oversample_phase < 1.0 && st.queue.size() >= 2) {
              st.stats_drops += 1;
              oversample_drop = true;
            } else if (st.oversample_phase >= 1.0) {
              st.oversample_phase -= 1.0;
            }
          } else {
            st.oversample_phase = 1.0;
          }

          st.last_arrival_time = now;
          st.stats_in_count += 1;
          const auto& phase_api = GetPhasePacerApi();
          uint64_t cap_ts_us = 0;
          uint32_t dec_us = 0;
          uint32_t ren_us = 0;
          if (phase_api.get_timing) {
            phase_api.get_timing(&cap_ts_us, &dec_us, &ren_us);
          }
          UpdateCaptureClockOffset(st, cap_ts_us, now);
          if (!oversample_drop) {
            if (st.queue.size() >= kMaxQueueCapacity) {
              st.queue.pop_front();
              st.stats_drops += 1;
            }
            QueuedFrame qf{};
            qf.texture = owned_tex;
            qf.fence_handle = owned_fence_handle;
            qf.fence_id = owned_fence_id;
            qf.fence_value = owned_fence_value;
            qf.arrival_time = now;
            qf.capture_ts_us = cap_ts_us;
            st.queue.push_back(std::move(qf));
            if (st.queue.size() > st.stats_max_q) {
              st.stats_max_q = st.queue.size();
            }
          }
          if (phase_api.ready()) {
            st.phase_pacer.EnsureInit(period);
            if (st.phase_pacer.ptr) {
              st.phase_pacer.SyncConfig(period);
              uint32_t input_events = 0;
              float drag_vel = 0.0f;
              SampleInputActivity(now, &input_events, &drag_vel);
              int32_t phase_err_us = 0;
              const double last_vsync =
                  last_vsync_time_sec_.load(std::memory_order_relaxed);
              if (last_vsync > 0.0 && period > 0.001) {
                const double elapsed = now - last_vsync;
                const double phase =
                    elapsed - std::floor(elapsed / period) * period;
                double err = phase - (0.85 * period);
                if (err > 0.5 * period) err -= period;
                if (err < -0.5 * period) err += period;
                const double err_us = std::round(err * 1e6);
                phase_err_us = static_cast<int32_t>(
                    (std::clamp)(err_us, -30000.0, 30000.0));
              }
              SolunarPhaseClientObsC obs{};
              const uint64_t now_us = static_cast<uint64_t>(now * 1e6);
              obs.capture_ts_us = (cap_ts_us > 0) ? cap_ts_us : now_us;
              obs.client_ready_ts_us = now_us;
              obs.decode_us = (dec_us > 0) ? dec_us : 1200;
              obs.render_us = (ren_us > 0) ? ren_us : 500;
              obs.vsync_period_us = static_cast<uint32_t>(
                  (std::max)(2000.0, period * 1e6));
              obs.vsync_phase_err_us = phase_err_us;
              obs.input_event_count = input_events;
              obs.drag_velocity = drag_vel;
              obs.missed_vsync = 0;
              obs.gamepad_active = phase_api.is_gamepad_active
                                       ? phase_api.is_gamepad_active()
                                       : 0;
              SolunarPhaseClientDecisionC dec{};
              if (phase_api.step(st.phase_pacer.ptr, &obs, &dec) == 0) {
                const double base_cad = (st.last_base_cadence > 0.0)
                                            ? st.last_base_cadence
                                            : (period > 0.0 ? period : (1.0 / 60.0));
                st.phase_cushion_frames =
                    static_cast<double>(dec.pacing_buffer_us) / (base_cad * 1e6);
                st.phase_interact_prob = dec.interact_prob;
                st.phase_has_decision = true;
                if (dec.has_feedback != 0) {
                  has_phase_fb = true;
                  std::copy(std::begin(dec.feedback_bytes),
                            std::end(dec.feedback_bytes), phase_fb_bytes);
                }
              }
            }
          }
          last_global_activity_ = now;
        }
      }
    }

    if (has_phase_fb) {
      const auto& phase_api = GetPhasePacerApi();
      if (phase_api.submit_feedback) {
        phase_api.submit_feedback(phase_fb_bytes, sizeof(phase_fb_bytes));
      }
    }

    if (is_shutdown) {
      EmitPacerLog("Windows pacer=1 skipped: shutdown_=true");
      return;
    }

    if (deliver_sync_first) {
      if (IsDebugLogMode()) {
        D3D11_TEXTURE2D_DESC desc{};
        owned_tex->GetDesc(&desc);
        char buf[224];
        std::snprintf(
            buf, sizeof(buf),
            "Windows first-frame sync deliver: out=%p %ux%u fmt=%u bind=0x%x misc=0x%x",
            output_ptr, desc.Width, desc.Height,
            static_cast<unsigned>(desc.Format), desc.BindFlags, desc.MiscFlags);
        EmitPacerLog(buf);
      }
      std::lock_guard<std::mutex> dlock(deliver_mutex_);
      if (IsOutputRegisteredLocked(output_ptr)) {
        // Cache frame 0 in DirectComposition manager so immediate fullscreen
        // renders without waiting for frame 2, and still deliver to Flutter so
        // D3D11Output::EnsureTexture initializes surface_desc_.
        SolunarWinDirectSubmitFrameEx(output_ptr, owned_tex.Get(),
                                      owned_fence_handle, owned_fence_id,
                                      owned_fence_value, 0.0f);
        deliver_fn(output_ptr, owned_tex.Get());
      }
      return;
    }

    cv_.notify_one();
  }

  void UnregisterOutput(void* output_ptr) {
    if (!output_ptr) return;
    // Acquire deliver_mutex_ first so any in-flight deliver_fn finishes before
    // this function returns, guaranteeing output_ptr is never used after free.
    std::lock_guard<std::mutex> dlock(deliver_mutex_);
    std::lock_guard<std::mutex> qlock(queue_mutex_);
    streams_.erase(output_ptr);
    active_stream_count_.store(streams_.size(), std::memory_order_release);
    SolunarWinDirectUnregisterOutput(output_ptr);
  }

  bool IsEnabled() const {
    return enabled_.load(std::memory_order_acquire);
  }

  void Shutdown() {
    std::thread to_join;
    {
      std::lock_guard<std::mutex> dlock(deliver_mutex_);
      std::lock_guard<std::mutex> qlock(queue_mutex_);
      shutdown_ = true;
      streams_.clear();
      active_stream_count_.store(0, std::memory_order_release);
      if (worker_.joinable()) {
        to_join = std::move(worker_);
      }
    }
    cv_.notify_all();
    if (to_join.joinable()) {
      to_join.join();
    }
    {
      std::lock_guard<std::mutex> wlock(window_mutex_);
      cached_dxgi_output_.Reset();
      dxgi_device_ref_.Reset();
      cached_monitor_ = nullptr;
    }
    SolunarWinHdrShutdown();
    {
      // Allow the process-wide singleton to restart cleanly for later windows.
      std::lock_guard<std::mutex> qlock(queue_mutex_);
      worker_started_ = false;
      shutdown_ = false;
    }
  }

 private:
  SolunarWinFramePacer() = default;
  ~SolunarWinFramePacer() { Shutdown(); }

  bool IsOutputRegisteredLocked(void* output_ptr) {
    std::lock_guard<std::mutex> qlock(queue_mutex_);
    return streams_.find(output_ptr) != streams_.end();
  }

  void EnsureWorkerStartedLocked() {
    if (worker_started_) return;
    worker_started_ = true;
    worker_ = std::thread([this]() { WorkerLoop(); });
  }

  ComPtr<IDXGIOutput> ResolveDxgiOutputForMonitor(HMONITOR monitor) {
    if (!monitor) return nullptr;
    std::lock_guard<std::mutex> wlock(window_mutex_);
    if (cached_monitor_ == monitor && cached_dxgi_output_) {
      return cached_dxgi_output_;
    }
    cached_monitor_ = monitor;
    cached_dxgi_output_.Reset();

    if (!dxgi_device_ref_) return nullptr;
    ComPtr<IDXGIDevice> dxgi_dev;
    if (FAILED(dxgi_device_ref_.As(&dxgi_dev)) || !dxgi_dev) return nullptr;

    ComPtr<IDXGIAdapter> adapter;
    if (FAILED(dxgi_dev->GetAdapter(&adapter)) || !adapter) return nullptr;

    for (UINT i = 0;; ++i) {
      ComPtr<IDXGIOutput> output;
      if (adapter->EnumOutputs(i, &output) == DXGI_ERROR_NOT_FOUND) break;
      if (!output) continue;
      DXGI_OUTPUT_DESC desc{};
      if (SUCCEEDED(output->GetDesc(&desc)) && desc.Monitor == monitor) {
        cached_dxgi_output_ = output;
        return cached_dxgi_output_;
      }
    }
    return nullptr;
  }

  int WaitForNextVSync(double* out_wait_ms = nullptr) {
    const double t0 = NowSeconds();
    HWND hwnd = nullptr;
    {
      std::lock_guard<std::mutex> wlock(window_mutex_);
      hwnd = target_hwnd_;
    }

    HMONITOR monitor = nullptr;
    const double period = QueryRefreshPeriodSec(hwnd, &monitor);
    refresh_period_sec_.store(period, std::memory_order_relaxed);

    // Fullscreen mode: lock directly to the target monitor's hardware scanout
    // VBlank via IDXGIOutput::WaitForVBlank(), bypassing DWM's composition queue.
    if (fullscreen_.load(std::memory_order_acquire) && monitor) {
      ComPtr<IDXGIOutput> output = ResolveDxgiOutputForMonitor(monitor);
      if (output && SUCCEEDED(output->WaitForVBlank())) {
        if (out_wait_ms) *out_wait_ms = (NowSeconds() - t0) * 1000.0;
        return 1;  // WaitForVBlank
      }
    }

    // Windowed mode (or fallback): lock to DWM composition VSync.
    if (SUCCEEDED(DwmFlush())) {
      if (out_wait_ms) *out_wait_ms = (NowSeconds() - t0) * 1000.0;
      return 2;  // DwmFlush
    }

    // Fallback sleep if DWM composition is unavailable (e.g. RDP/headless).
    DWORD sleep_ms = static_cast<DWORD>(std::lround(period * 1000.0));
    if (sleep_ms < 1) sleep_ms = 1;
    Sleep(sleep_ms);
    if (out_wait_ms) *out_wait_ms = (NowSeconds() - t0) * 1000.0;
    return 3;  // Sleep
  }

  void WorkerLoop() {
    // Elevate VSync pacer thread priority and register with MMCSS ("Games")
    // dynamically so Windows schedules VSync delivery with sub-millisecond jitter.
    SetThreadPriority(GetCurrentThread(), THREAD_PRIORITY_TIME_CRITICAL);
    HMODULE avrt_mod = LoadLibraryW(L"avrt.dll");
    HANDLE avrt_handle = nullptr;
    using AvSetMmThreadCharacteristicsWFn = HANDLE(WINAPI*)(LPCWSTR, LPDWORD);
    using AvRevertMmThreadCharacteristicsFn = BOOL(WINAPI*)(HANDLE);
    AvRevertMmThreadCharacteristicsFn revert_fn = nullptr;
    if (avrt_mod) {
      auto set_fn = reinterpret_cast<AvSetMmThreadCharacteristicsWFn>(
          GetProcAddress(avrt_mod, "AvSetMmThreadCharacteristicsW"));
      revert_fn = reinterpret_cast<AvRevertMmThreadCharacteristicsFn>(
          GetProcAddress(avrt_mod, "AvRevertMmThreadCharacteristics"));
      if (set_fn) {
        DWORD task_idx = 0;
        avrt_handle = set_fn(L"Games", &task_idx);
      }
    }

    struct DeliveryItem {
      void* output_ptr;
      SolunarWinDeliverTextureFn deliver_fn;
      ComPtr<ID3D11Texture2D> texture;
      HANDLE fence_handle;
      uint64_t fence_id;
      uint64_t fence_value;
    };
    std::vector<DeliveryItem> batch;
    batch.reserve(4);

    for (;;) {
      {
        std::unique_lock<std::mutex> lock(queue_mutex_);
        cv_.wait(lock, [this]() {
          if (shutdown_) return true;
          for (const auto& kv : streams_) {
            if (!kv.second.queue.empty()) return true;
          }
          return false;
        });
        if (shutdown_) break;
      }

      // Active VSync pacing loop until idle timeout elapses.
      double last_vsync_time = 0.0;
      double measured_period = refresh_period_sec_.load(std::memory_order_relaxed);
      double last_timing_log = 0.0;
      for (;;) {
        double vsync_wait_ms = 0.0;
        const int vsync_mode = WaitForNextVSync(&vsync_wait_ms);

        batch.clear();
        std::vector<std::string> log_lines;
        std::vector<std::array<uint8_t, 22>> phase_fbs;
        bool should_sleep = false;
        const double now = NowSeconds();
        const double nominal_period =
            refresh_period_sec_.load(std::memory_order_relaxed);
        if (last_vsync_time > 0.0 && nominal_period > 0.0) {
          const double tick_dt = now - last_vsync_time;
          if (tick_dt >= nominal_period * 0.85 &&
              tick_dt <= nominal_period * 1.15) {
            if (measured_period < nominal_period * 0.80 ||
                measured_period > nominal_period * 1.20) {
              measured_period = tick_dt;
            } else {
              measured_period = measured_period * 0.92 + tick_dt * 0.08;
            }
          }
        } else if (nominal_period > 0.0) {
          measured_period = nominal_period;
        }
        last_vsync_time = now;
        last_vsync_time_sec_.store(now, std::memory_order_relaxed);
        const double period =
            (measured_period > 0.0) ? measured_period : nominal_period;
        effective_period_sec_.store(period, std::memory_order_relaxed);
        const double vfr_idle_threshold = (std::max)(period * 4.0, 0.075);
        const bool pacing_enabled = enabled_.load(std::memory_order_acquire);

        {
          std::lock_guard<std::mutex> lock(queue_mutex_);
          if (shutdown_) {
            should_sleep = true;
          } else {
            bool any_queued = false;
            for (auto& kv : streams_) {
              auto& st = kv.second;
              if (!pacing_enabled) {
                // 0-queue-delay VSync mailbox mode (Pacer OFF): pop the single
                // freshest frame on VSync for clean, tear/clump-free scanout.
                if (!st.queue.empty()) {
                  any_queued = true;
                  auto qf = std::move(st.queue.back());
                  st.queue.clear();
                  if (qf.texture && st.deliver_fn) {
                    if (st.stats_last_del_time > 0.0) {
                      const double dt = now - st.stats_last_del_time;
                      if (dt >= 0.0002 && dt <= 0.5) {
                        st.stats_del_ms.push_back(dt * 1000.0);
                      }
                    }
                    st.stats_last_del_time = now;
                    st.stats_out_count += 1;
                    batch.push_back({kv.first, st.deliver_fn,
                                     std::move(qf.texture), qf.fence_handle,
                                     qf.fence_id, qf.fence_value});
                  }
                }
                std::string line = MaybeFlushStats(st, now, period, false);
                if (!line.empty()) log_lines.push_back(std::move(line));
                continue;
              }

              const double base_cadence = ComputeBaseCadence(st, period);
              st.last_base_cadence = base_cadence;
              const double raw_cushion = st.phase_has_decision
                  ? (std::clamp)(st.phase_cushion_frames, 0.25, 6.0)
                  : ComputeTargetCushion(st.jitter_envelope, base_cadence);
              const bool is_interactive =
                  st.phase_has_decision && st.phase_interact_prob > 0.5f;
              const double target_cushion =
                  is_interactive ? (std::min)(raw_cushion, 1.0) : raw_cushion;

              // Advance exact integer VSync-tick counter (or Bresenham phase
              // accumulator for non-integer heterogeneous Hz ratios).
              bool is_due = false;
              if (st.locked_divisor >= 1.0) {
                if (st.vsync_ticks_remaining > 0) {
                  st.vsync_ticks_remaining -= 1;
                }
                is_due = (st.vsync_ticks_remaining <= 0);
              } else {
                const double paced = ComputePacedInterval(
                    base_cadence, period, st.ema_queue_depth, target_cushion);
                st.frac_vsync_phase += (paced > 0.0) ? (period / paced) : 1.0;
                is_due = (st.frac_vsync_phase >= 1.0);
              }

              if (st.queue.empty()) {
                if (is_due) {
                  if (st.last_arrival_time > 0.0 &&
                      (now - st.last_arrival_time) <= vfr_idle_threshold) {
                    st.stats_repeats += 1;
                    const auto& phase_api = GetPhasePacerApi();
                    if (phase_api.ready() && st.phase_pacer.ptr) {
                      uint32_t input_events = 0;
                      float drag_vel = 0.0f;
                      SampleInputActivity(now, &input_events, &drag_vel);
                      SolunarPhaseClientObsC obs{};
                      const uint64_t now_us = static_cast<uint64_t>(now * 1e6);
                      obs.capture_ts_us = now_us;
                      obs.client_ready_ts_us = now_us;
                      obs.vsync_period_us = static_cast<uint32_t>(
                          (std::max)(2000.0, period * 1e6));
                      obs.input_event_count = input_events;
                      obs.drag_velocity = drag_vel;
                      obs.missed_vsync = 1;
                      obs.gamepad_active = phase_api.is_gamepad_active
                                               ? phase_api.is_gamepad_active()
                                               : 0;
                      SolunarPhaseClientDecisionC dec{};
                      if (phase_api.step(st.phase_pacer.ptr, &obs, &dec) == 0) {
                        st.phase_cushion_frames =
                            static_cast<double>(dec.pacing_buffer_us) / (base_cadence * 1e6);
                        st.phase_interact_prob = dec.interact_prob;
                        st.phase_has_decision = true;
                        if (dec.has_feedback != 0) {
                          std::array<uint8_t, 22> fb{};
                          std::copy(std::begin(dec.feedback_bytes),
                                    std::end(dec.feedback_bytes), fb.begin());
                          phase_fbs.push_back(fb);
                        }
                      }
                    }
                  }
                  // Keep integer cadence phase ready so the first frame after
                  // a brief stall presents immediately on the next VSync.
                  st.vsync_ticks_remaining = 0;
                  if (st.frac_vsync_phase > 1.0) st.frac_vsync_phase = 1.0;
                }
                std::string line = MaybeFlushStats(st, now, period, true);
                if (!line.empty()) log_lines.push_back(std::move(line));
                continue;
              }
              any_queued = true;

              ComPtr<ID3D11Texture2D> chosen;
              HANDLE chosen_fence_handle = nullptr;
              uint64_t chosen_fence_id = 0;
              uint64_t chosen_fence_value = 0;
              const double head_age = EffectiveFrameAge(st, st.queue.front(), now);
              const size_t keep_frames = is_interactive
                  ? static_cast<size_t>(2)
                  : (std::min)(
                        static_cast<size_t>(6),
                        (std::max)(static_cast<size_t>(2),
                                   static_cast<size_t>(std::ceil(target_cushion)) + 1));
              const double severe_age = is_interactive
                  ? (std::max)(base_cadence * 4.0, 0.032)
                  : (std::max)(base_cadence * (target_cushion + 5.0), 0.065);
              const size_t hard_max_q = is_interactive
                  ? (std::max)(keep_frames + 2, static_cast<size_t>(4))
                  : (std::max)(keep_frames + 3, static_cast<size_t>(6));
              const bool severe_overflow =
                  (st.queue.size() >= kMaxQueueCapacity) ||
                  (st.queue.size() > hard_max_q && head_age > severe_age);

              if (severe_overflow) {
                // Hard latency guard: trim backlog down to 1 frame to deliver + cushion.
                while (st.queue.size() > keep_frames) {
                  st.queue.pop_front();
                  st.stats_drops += 1;
                }
                chosen = st.queue.front().texture;
                chosen_fence_handle = st.queue.front().fence_handle;
                chosen_fence_id = st.queue.front().fence_id;
                chosen_fence_value = st.queue.front().fence_value;
                st.queue.pop_front();
                st.ema_queue_depth = static_cast<double>(st.queue.size());
                ScheduleNextDelivery(st, base_cadence, period, target_cushion);
                st.consecutive_two_count = 0;
              } else if (is_due) {
                const double gentle_age = is_interactive
                    ? (std::max)(base_cadence * 2.0, 0.014)
                    : (std::max)(base_cadence * (target_cushion + 2.5), 0.030);
                if (st.queue.size() >= keep_frames + 2 &&
                    head_age > severe_age * 0.75) {
                  // Smooth accelerated catch-up on burst/blackout recovery: drop up to 2
                  // stale frames per VSync so fresh frames take over smoothly.
                  int dropped = 0;
                  while (dropped < 2 && st.queue.size() > keep_frames) {
                    st.queue.pop_front();
                    st.stats_drops += 1;
                    dropped += 1;
                  }
                  st.consecutive_two_count = 0;
                } else if (st.queue.size() > keep_frames && head_age > gentle_age) {
                  // Gentle 1-frame-per-VSync trim preserves burst cushion without jumps.
                  st.queue.pop_front();
                  st.stats_drops += 1;
                  st.consecutive_two_count = 0;
                } else if (base_cadence <= period * 1.05 && st.queue.size() == 2) {
                  // 1:1 matched low-jitter clock-drift trim (native display Hz).
                  st.consecutive_two_count += 1;
                  if (st.consecutive_two_count >= 60 &&
                      st.jitter_envelope < period * 0.15 &&
                      head_age > period * 1.6) {
                    st.queue.pop_front();
                    st.stats_drops += 1;
                    st.consecutive_two_count = 0;
                  }
                } else {
                  st.consecutive_two_count = 0;
                }
                chosen = st.queue.front().texture;
                chosen_fence_handle = st.queue.front().fence_handle;
                chosen_fence_id = st.queue.front().fence_id;
                chosen_fence_value = st.queue.front().fence_value;
                st.queue.pop_front();
                st.ema_queue_depth = st.ema_queue_depth * 0.90 +
                                     static_cast<double>(st.queue.size()) * 0.10;
                ScheduleNextDelivery(st, base_cadence, period, target_cushion);
              }

              if (chosen && st.deliver_fn) {
                if (st.stats_last_del_time > 0.0) {
                  const double dt = now - st.stats_last_del_time;
                  if (dt >= 0.0002 && dt <= 0.5) {
                    st.stats_del_ms.push_back(dt * 1000.0);
                  }
                }
                st.stats_last_del_time = now;
                st.stats_out_count += 1;
                batch.push_back({kv.first, st.deliver_fn, std::move(chosen),
                                 chosen_fence_handle, chosen_fence_id,
                                 chosen_fence_value});
              }
              std::string line = MaybeFlushStats(st, now, period, true);
              if (!line.empty()) log_lines.push_back(std::move(line));
            }

            if (!any_queued &&
                (now - last_global_activity_) > kIdleSleepTimeoutSec) {
              should_sleep = true;
            }
          }
        }

        if (!phase_fbs.empty()) {
          const auto& phase_api = GetPhasePacerApi();
          if (phase_api.submit_feedback) {
            for (const auto& fb : phase_fbs) {
              phase_api.submit_feedback(fb.data(), fb.size());
            }
          }
        }

        double present_ms = 0.0;
        if (!batch.empty()) {
          const double t_del0 = NowSeconds();
          std::lock_guard<std::mutex> dlock(deliver_mutex_);
          bool any_direct_dirty = false;
          for (auto& item : batch) {
            if (IsOutputRegisteredLocked(item.output_ptr)) {
              if (SolunarWinDirectUpdateTextureEx(
                      item.output_ptr, item.texture.Get(), item.fence_handle,
                      item.fence_id, item.fence_value) != 0) {
                any_direct_dirty = true;
              } else {
                item.deliver_fn(item.output_ptr, item.texture.Get());
              }
            }
          }
          if (any_direct_dirty) {
            SolunarWinDirectPresentDirty(0.0f);
          }
          present_ms = (NowSeconds() - t_del0) * 1000.0;
        }
        if (IsDebugLogMode() &&
            (vsync_wait_ms > 35.0 || present_ms > 25.0) &&
            (now - last_timing_log) >= 0.5) {
          last_timing_log = now;
          char tbuf[192];
          std::snprintf(
              tbuf, sizeof(tbuf),
              "[PacerTiming] mode=%d vsync_ms=%.2f present_ms=%.2f batch=%zu fs=%d",
              vsync_mode, vsync_wait_ms, present_ms, batch.size(),
              fullscreen_.load(std::memory_order_relaxed) ? 1 : 0);
          EmitPacerLog(tbuf);
        }
        for (const auto& line : log_lines) {
          EmitPacerLog(line);
        }

        if (should_sleep) break;
      }
    }

    if (avrt_handle && revert_fn) {
      revert_fn(avrt_handle);
    }
    if (avrt_mod) {
      FreeLibrary(avrt_mod);
    }
  }

  std::atomic<bool> enabled_{false};
  std::atomic<bool> fullscreen_{false};
  std::atomic<size_t> active_stream_count_{0};
  std::atomic<double> refresh_period_sec_{1.0 / 60.0};
  std::atomic<double> effective_period_sec_{1.0 / 60.0};
  std::atomic<double> last_vsync_time_sec_{0.0};
  std::atomic<float> last_sharpness_{0.0f};

  std::mutex queue_mutex_;
  std::mutex deliver_mutex_;
  std::condition_variable cv_;
  std::unordered_map<void*, OutputStreamState> streams_;
  double last_global_activity_ = 0.0;
  bool worker_started_ = false;
  bool shutdown_ = false;
  std::thread worker_;


  // Lightweight O(1) Win32 input sampler for Solunar-Phase 2.0 intent estimation.
  // Works in both windowed and fullscreen DirectComposition without hooks.
  void SampleInputActivity(double now, uint32_t* out_events, float* out_drag_vel) {
    uint32_t events = 0;
    float drag_vel = 0.0f;
    POINT pt{};
    const bool has_pt = (GetCursorPos(&pt) != FALSE);
    const bool btn_down =
        ((GetAsyncKeyState(VK_LBUTTON) & 0x8000) != 0) ||
        ((GetAsyncKeyState(VK_RBUTTON) & 0x8000) != 0);
    LASTINPUTINFO lii{};
    lii.cbSize = sizeof(lii);
    const bool has_lii = (GetLastInputInfo(&lii) != FALSE);

    std::lock_guard<std::mutex> ilock(input_mutex_);
    if (has_lii) {
      if (has_last_input_tick_ && lii.dwTime != last_input_tick_) {
        events += 1;
      }
      last_input_tick_ = lii.dwTime;
      has_last_input_tick_ = true;
    }
    if (has_pt) {
      if (has_last_cursor_pt_) {
        const double dx = static_cast<double>(pt.x - last_cursor_pt_.x);
        const double dy = static_cast<double>(pt.y - last_cursor_pt_.y);
        const double dist = std::hypot(dx, dy);
        if (dist >= 1.0) {
          events += 1;
        }
        if (btn_down && dist >= 0.5) {
          drag_vel = static_cast<float>((std::clamp)(dist / 20.0, 0.35, 2.0));
          last_drag_active_time_ = now;
        }
      }
      last_cursor_pt_ = pt;
      has_last_cursor_pt_ = true;
    }
    if (last_drag_active_time_ > 0.0 && (now - last_drag_active_time_) >= 0.0 &&
        (now - last_drag_active_time_) < 0.12) {
      drag_vel = (std::max)(drag_vel, 0.35f);
    }
    if (out_events) *out_events = events;
    if (out_drag_vel) *out_drag_vel = drag_vel;
  }

  std::mutex input_mutex_;
  POINT last_cursor_pt_{0, 0};
  bool has_last_cursor_pt_ = false;
  DWORD last_input_tick_ = 0;
  bool has_last_input_tick_ = false;
  double last_drag_active_time_ = 0.0;

  std::mutex window_mutex_;
  HWND target_hwnd_ = nullptr;
  HMONITOR cached_monitor_ = nullptr;
  ComPtr<ID3D11Device> dxgi_device_ref_;
  ComPtr<IDXGIOutput> cached_dxgi_output_;
};

}  // namespace

extern "C" __declspec(dllexport) void SolunarWinSetFramePacing(int enabled) {
  SolunarWinFramePacer::Instance().SetEnabled(enabled != 0);
}

extern "C" __declspec(dllexport) int SolunarWinGetFramePacing() {
  return SolunarWinFramePacer::Instance().IsEnabled() ? 1 : 0;
}

extern "C" __declspec(dllexport) void SolunarWinSetTargetWindow(void* hwnd) {
  SolunarWinFramePacer::Instance().SetTargetWindow(static_cast<HWND>(hwnd));
}

extern "C" __declspec(dllexport) void SolunarWinSetFullscreenMode(
    int fullscreen) {
  SolunarWinFramePacer::Instance().SetFullscreenMode(fullscreen != 0);
}

extern "C" __declspec(dllexport) void SolunarWinSubmitTexture(
    void* output_ptr,
    void* d3d11_tex,
    float sharpness,
    SolunarWinDeliverTextureFn deliver_fn) {
  SolunarWinFramePacer::Instance().SubmitTexture(output_ptr, d3d11_tex,
                                                 sharpness, deliver_fn);
}

extern "C" __declspec(dllexport) void SolunarWinUnregisterOutput(
    void* output_ptr) {
  SolunarWinFramePacer::Instance().UnregisterOutput(output_ptr);
}

extern "C" __declspec(dllexport) void SolunarWinShutdownPacer() {
  SolunarWinFramePacer::Instance().Shutdown();
}
