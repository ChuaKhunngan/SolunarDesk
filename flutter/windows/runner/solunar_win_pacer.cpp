#include "solunar_win_pacer.h"

#include "solunar_d3d_cas.h"
#include "solunar_win_hdr_direct.h"

#include <d3d11.h>
#include <d3d11_4.h>
#include <dwmapi.h>
#include <dxgi.h>
#include <windows.h>
#include <wrl/client.h>

#include <algorithm>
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

constexpr size_t kMaxQueueCapacity = 12;
constexpr size_t kCopyRingSize = 14;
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

      ComPtr<ID3D11Device5> dev5;
      if (SUCCEEDED(dev.As(&dev5)) && dev5) {
        ComPtr<ID3D11Fence> new_fence;
        HANDLE new_handle = nullptr;
        if (SUCCEEDED(dev5->CreateFence(0, D3D11_FENCE_FLAG_SHARED,
                                        IID_PPV_ARGS(&new_fence))) &&
            new_fence &&
            SUCCEEDED(new_fence->CreateSharedHandle(
                nullptr, GENERIC_ALL, nullptr, &new_handle)) &&
            new_handle) {
          fence = std::move(new_fence);
          fence_shared_handle = new_handle;
          fence_id = g_next_copy_fence_id.fetch_add(1, std::memory_order_relaxed);
          fence_value = 0;
        }
      }
      if (!fence) {
        D3D11_QUERY_DESC qdesc{};
        qdesc.Query = D3D11_QUERY_EVENT;
        dev->CreateQuery(&qdesc, &fallback_event_query);
      }
    }

    const size_t slot = index;
    index = (index + 1) % kCopyRingSize;
    ID3D11Texture2D* dst = slots[slot].Get();
    ctx->CopyResource(dst, src);

    bool signaled = false;
    if (fence && fence_shared_handle) {
      ComPtr<ID3D11DeviceContext4> ctx4;
      if (SUCCEEDED(ctx.As(&ctx4)) && ctx4) {
        const uint64_t val = ++fence_value;
        if (SUCCEEDED(ctx4->Signal(fence.Get(), val))) {
          ctx->Flush();
          if (out_fence_handle) *out_fence_handle = fence_shared_handle;
          if (out_fence_id) *out_fence_id = fence_id;
          if (out_fence_value) *out_fence_value = val;
          signaled = true;
        }
      }
    }
    if (!signaled) {
      if (fallback_event_query) {
        ctx->End(fallback_event_query.Get());
        ctx->Flush();
        const double deadline = NowSeconds() + 0.005;
        while (ctx->GetData(fallback_event_query.Get(), nullptr, 0, 0) ==
               S_FALSE) {
          if (NowSeconds() >= deadline) break;
          SwitchToThread();
        }
      } else {
        ctx->Flush();
      }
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
  bool cas_applied = false;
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
  std::deque<double> recent_dts;
  double recent_dt_sum = 0.0;
  double ema_interval = 1.0 / 60.0;
  double jitter_envelope = 0.001;
  double last_base_cadence = 1.0 / 60.0;
  double locked_divisor = 0.0;
  double ema_queue_depth = 0.0;
  double next_deliver_time = 0.0;
  double oversample_phase = 1.0;
  int consecutive_two_count = 0;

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

// Sticky integer-divisor cadence lock with hysteresis: prevents transient
// Wi-Fi / AWDL arrival bursts from pulling a locked 120fps (2xVSync) or
// 80fps (3xVSync) stream into non-integer beat-frequency judder.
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
  return source_interval;
}

double ComputeTargetCushion(double jitter_envelope, double base_cadence) {
  if (jitter_envelope >= 0.018 || jitter_envelope >= base_cadence * 1.8) {
    return 3.5;
  }
  if (jitter_envelope >= 0.012 || jitter_envelope >= base_cadence * 1.25) {
    return 2.5;
  }
  if (jitter_envelope >= 0.008 || jitter_envelope >= base_cadence * 0.85) {
    return 2.0;
  }
  if (jitter_envelope >= 0.003 || jitter_envelope >= base_cadence * 0.30) {
    return 1.25;
  }
  return 0.5;
}

// Gentle drift correction based on smoothed queue depth so transient Wi-Fi
// arrival clumps never trigger aggressive drain/starve oscillations.
double ComputePacedInterval(double base_cadence,
                            double period,
                            double smoothed_queue_depth,
                            double target_cushion) {
  const double error = smoothed_queue_depth - target_cushion;
  double paced = base_cadence;
  if (error > 0.75) {
    const double nudge = (std::min)(0.05, (error - 0.75) * 0.025);
    paced = base_cadence * (1.0 - nudge);
  } else if (error < -0.75) {
    const double nudge = (std::min)(0.05, (-error - 0.75) * 0.025);
    paced = base_cadence * (1.0 + nudge);
  }
  return (std::max)(period, paced);
}

void AdvanceNextDeliverTime(OutputStreamState& st,
                            double now,
                            double period,
                            double paced_interval) {
  if (st.next_deliver_time <= 0.0) {
    st.next_deliver_time = now + paced_interval;
    return;
  }
  st.next_deliver_time += paced_interval;
  if (st.next_deliver_time < now + period * 0.5 ||
      st.next_deliver_time > now + paced_interval * 1.5) {
    st.next_deliver_time = now + paced_interval;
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
    char buf[288];
    std::snprintf(
        buf, sizeof(buf),
        "Windows pacer=%d hz=%d in=%.1ffps out=%.1ffps arr_ms(p50=%.2f p95=%.2f max=%.2f) del_ms(p50=%.2f p95=%.2f max=%.2f) drops=%d repeats=%d q_max=%zu jit=%.2fms cad=%.2fms",
        enabled ? 1 : 0, hz, in_fps, out_fps,
        arr_p50, arr_p95, arr_max,
        del_p50, del_p95, del_max,
        st.stats_drops, st.stats_repeats, st.stats_max_q,
        st.jitter_envelope * 1000.0, st.last_base_cadence * 1000.0);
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
      struct FlushItem {
        void* output_ptr;
        SolunarWinDeliverTextureFn deliver_fn;
        ComPtr<ID3D11Texture2D> texture;
        HANDLE fence_handle;
        uint64_t fence_id;
        uint64_t fence_value;
        bool cas_applied;
      };
      std::vector<FlushItem> flushed;
      {
        std::lock_guard<std::mutex> lock(queue_mutex_);
        for (auto& kv : streams_) {
          auto& st = kv.second;
          if (!st.queue.empty() && st.deliver_fn) {
            const auto& back = st.queue.back();
            flushed.push_back({kv.first, st.deliver_fn, back.texture,
                               back.fence_handle, back.fence_id,
                               back.fence_value, back.cas_applied});
          }
          st.queue.clear();
          st.next_deliver_time = 0.0;
          st.oversample_phase = 1.0;
          st.locked_divisor = 0.0;
          st.ema_queue_depth = 0.0;
          st.consecutive_two_count = 0;
        }
      }
      if (!flushed.empty()) {
        const float sharp = last_sharpness_.load(std::memory_order_relaxed);
        std::lock_guard<std::mutex> dlock(deliver_mutex_);
        bool any_direct_dirty = false;
        for (auto& item : flushed) {
          if (IsOutputRegisteredLocked(item.output_ptr) && item.deliver_fn &&
              item.texture) {
            if (!item.cas_applied &&
                SolunarWinDirectUpdateTextureEx(
                    item.output_ptr, item.texture.Get(), item.fence_handle,
                    item.fence_id, item.fence_value) != 0) {
              any_direct_dirty = true;
            } else {
              void* out_tex = item.texture.Get();
              if (!item.cas_applied && sharp > 0.001f) {
                out_tex = SolunarWinProcessCasTexture(out_tex, sharp);
              }
              item.deliver_fn(item.output_ptr, out_tex);
            }
          }
        }
        if (any_direct_dirty) {
          SolunarWinDirectPresentDirty(sharp);
        }
      }
    }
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
                     float sharpness,
                     SolunarWinDeliverTextureFn deliver_fn) {
    if (!output_ptr || !d3d11_tex || !deliver_fn) return;
    last_sharpness_.store(sharpness, std::memory_order_relaxed);

    // Fast bypass path when Frame Pacer is disabled (0ms buffering).
    if (!enabled_.load(std::memory_order_acquire)) {
      const bool direct_active =
          SolunarWinDirectHasActiveTargetForOutput(output_ptr) != 0;
      ComPtr<ID3D11Texture2D> direct_owned;
      void* direct_tex = d3d11_tex;
      HANDLE fence_handle = nullptr;
      uint64_t fence_id = 0;
      uint64_t fence_value = 0;
      if (direct_active) {
        // Snapshot the decoder's live ring texture into this stream's VRAM
        // copy ring and signal its shared ID3D11Fence so DirectComposition
        // waits on the GPU for CopyResource to complete before sampling.
        std::shared_ptr<StreamCopyRing> copy_ring;
        {
          std::lock_guard<std::mutex> lock(queue_mutex_);
          auto& st = streams_[output_ptr];
          if (!st.copy_ring) {
            st.copy_ring = std::make_shared<StreamCopyRing>();
          }
          copy_ring = st.copy_ring;
        }
        if (copy_ring) {
          std::lock_guard<std::mutex> clock(copy_ring->mutex);
          direct_owned = copy_ring->ring.CopyFrom(
              static_cast<ID3D11Texture2D*>(d3d11_tex), &fence_handle,
              &fence_id, &fence_value);
          if (direct_owned) {
            direct_tex = direct_owned.Get();
          }
        }
      }
      if (SolunarWinDirectSubmitFrameEx(output_ptr, direct_tex, fence_handle,
                                        fence_id, fence_value,
                                        sharpness) == 0) {
        void* out_tex = d3d11_tex;
        if (sharpness > 0.001f) {
          out_tex = SolunarWinProcessCasTexture(d3d11_tex, sharpness);
        }
        deliver_fn(output_ptr, out_tex);
      }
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
    const bool direct_active =
        SolunarWinDirectHasActiveTargetForOutput(output_ptr) != 0;
    ComPtr<ID3D11Texture2D> owned_tex;
    HANDLE owned_fence_handle = nullptr;
    uint64_t owned_fence_id = 0;
    uint64_t owned_fence_value = 0;
    bool cas_applied = false;
    if (!direct_active && !is_first_frame_for_stream && sharpness > 0.001f) {
      void* cas_tex = SolunarWinProcessCasTexture(d3d11_tex, sharpness);
      if (cas_tex && cas_tex != d3d11_tex) {
        owned_tex = static_cast<ID3D11Texture2D*>(cas_tex);
        cas_applied = true;
      }
    }
    if (!owned_tex) {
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
        } else {
          const double period = refresh_period_sec_.load(std::memory_order_relaxed);
          const double dt =
              (st.last_arrival_time > 0.0) ? (now - st.last_arrival_time) : 0.0;
          const double vfr_idle_threshold = (std::max)(period * 4.0, 0.065);
          const double hard_idle_threshold = (std::max)(period * 6.0, 0.160);

          if (st.last_arrival_time == 0.0 ||
              (st.queue.empty() && dt > vfr_idle_threshold) ||
              dt > hard_idle_threshold) {
            // Zone 0: VFR Idle Instant Wakeup -- only reset when truly idle
            // (>160ms hard idle, or queue already drained >65ms) so 45-70ms
            // Wi-Fi/AWDL radio stalls never wipe queued frames or reset jitter.
            st.queue.clear();
            st.next_deliver_time = 0.0;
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
            qf.cas_applied = cas_applied;
            st.queue.push_back(std::move(qf));
            if (st.queue.size() > st.stats_max_q) {
              st.stats_max_q = st.queue.size();
            }
          }
          last_global_activity_ = now;
        }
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
            "Windows first-frame sync deliver: out=%p %ux%u fmt=%u bind=0x%x misc=0x%x sharp=%.2f",
            output_ptr, desc.Width, desc.Height,
            static_cast<unsigned>(desc.Format), desc.BindFlags, desc.MiscFlags,
            sharpness);
        EmitPacerLog(buf);
      }
      std::lock_guard<std::mutex> dlock(deliver_mutex_);
      if (IsOutputRegisteredLocked(output_ptr)) {
        // Cache frame 0 in DirectComposition manager so immediate fullscreen
        // renders without waiting for frame 2, and still deliver to Flutter so
        // D3D11Output::EnsureTexture initializes surface_desc_.
        SolunarWinDirectSubmitFrameEx(output_ptr, owned_tex.Get(),
                                      owned_fence_handle, owned_fence_id,
                                      owned_fence_value, sharpness);
        void* out_tex = owned_tex.Get();
        if (sharpness > 0.001f) {
          out_tex = SolunarWinProcessCasTexture(out_tex, sharpness);
        }
        deliver_fn(output_ptr, out_tex);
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
    SolunarWinCasClearCache();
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

  void WaitForNextVSync() {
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
        return;
      }
    }

    // Windowed mode (or fallback): lock to DWM composition VSync.
    if (SUCCEEDED(DwmFlush())) {
      return;
    }

    // Fallback sleep if DWM composition is unavailable (e.g. RDP/headless).
    DWORD sleep_ms = static_cast<DWORD>(std::lround(period * 1000.0));
    if (sleep_ms < 1) sleep_ms = 1;
    Sleep(sleep_ms);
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
      bool cas_applied;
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
      for (;;) {
        WaitForNextVSync();

        batch.clear();
        std::vector<std::string> log_lines;
        bool should_sleep = false;
        const double now = NowSeconds();
        const double period =
            refresh_period_sec_.load(std::memory_order_relaxed);
        const double vfr_idle_threshold = (std::max)(period * 4.0, 0.065);

        {
          std::lock_guard<std::mutex> lock(queue_mutex_);
          if (shutdown_) {
            should_sleep = true;
          } else {
            bool any_queued = false;
            for (auto& kv : streams_) {
              auto& st = kv.second;
              const double base_cadence = ComputeBaseCadence(st, period);
              st.last_base_cadence = base_cadence;
              const double target_cushion =
                  ComputeTargetCushion(st.jitter_envelope, base_cadence);

              if (st.queue.empty()) {
                const bool is_due = (st.next_deliver_time <= 0.0) ||
                                    (now + period * 0.45 >= st.next_deliver_time);
                if (is_due && st.last_arrival_time > 0.0 &&
                    (now - st.last_arrival_time) <= vfr_idle_threshold) {
                  st.stats_repeats += 1;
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
              bool chosen_cas_applied = false;
              const double head_age = now - st.queue.front().arrival_time;
              const size_t keep_frames = (std::min)(
                  static_cast<size_t>(6),
                  (std::max)(static_cast<size_t>(2),
                             static_cast<size_t>(std::ceil(target_cushion)) + 1));
              const double severe_age = (std::max)(base_cadence * 8.0, 0.130);
              const bool severe_overflow =
                  (st.queue.size() >= kMaxQueueCapacity) ||
                  (st.queue.size() > keep_frames + 2 && head_age > severe_age);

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
                chosen_cas_applied = st.queue.front().cas_applied;
                st.queue.pop_front();
                st.ema_queue_depth = static_cast<double>(st.queue.size());
                const double paced = ComputePacedInterval(
                    base_cadence, period, st.ema_queue_depth, target_cushion);
                st.next_deliver_time = now + paced;
                st.consecutive_two_count = 0;
              } else {
                const bool is_due = (st.next_deliver_time <= 0.0) ||
                                    (now + period * 0.45 >= st.next_deliver_time);
                if (is_due) {
                  const double gentle_age = (std::max)(base_cadence * 5.0, 0.085);
                  if (st.queue.size() > keep_frames && head_age > gentle_age) {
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
                  chosen_cas_applied = st.queue.front().cas_applied;
                  st.queue.pop_front();
                  st.ema_queue_depth = st.ema_queue_depth * 0.90 +
                                       static_cast<double>(st.queue.size()) * 0.10;
                  const double paced = ComputePacedInterval(
                      base_cadence, period, st.ema_queue_depth, target_cushion);
                  AdvanceNextDeliverTime(st, now, period, paced);
                }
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
                                 chosen_fence_value, chosen_cas_applied});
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

        if (!batch.empty()) {
          const float sharp = last_sharpness_.load(std::memory_order_relaxed);
          std::lock_guard<std::mutex> dlock(deliver_mutex_);
          bool any_direct_dirty = false;
          for (auto& item : batch) {
            if (IsOutputRegisteredLocked(item.output_ptr)) {
              if (!item.cas_applied &&
                  SolunarWinDirectUpdateTextureEx(
                      item.output_ptr, item.texture.Get(), item.fence_handle,
                      item.fence_id, item.fence_value) != 0) {
                any_direct_dirty = true;
              } else {
                void* out_tex = item.texture.Get();
                if (!item.cas_applied && sharp > 0.001f) {
                  out_tex = SolunarWinProcessCasTexture(out_tex, sharp);
                }
                item.deliver_fn(item.output_ptr, out_tex);
              }
            }
          }
          if (any_direct_dirty) {
            SolunarWinDirectPresentDirty(sharp);
          }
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

  std::atomic<bool> enabled_{true};
  std::atomic<bool> fullscreen_{false};
  std::atomic<size_t> active_stream_count_{0};
  std::atomic<double> refresh_period_sec_{1.0 / 60.0};
  std::atomic<float> last_sharpness_{0.35f};

  std::mutex queue_mutex_;
  std::mutex deliver_mutex_;
  std::condition_variable cv_;
  std::unordered_map<void*, OutputStreamState> streams_;
  double last_global_activity_ = 0.0;
  bool worker_started_ = false;
  bool shutdown_ = false;
  std::thread worker_;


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
