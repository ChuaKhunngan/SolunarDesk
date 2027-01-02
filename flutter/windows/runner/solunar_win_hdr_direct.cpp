#include "solunar_win_hdr_direct.h"

#include <d3d11.h>
#include <d3d11_4.h>
#include <d3dcompiler.h>
#include <dcomp.h>
#include <dwmapi.h>
#include <dxgi1_6.h>
#include <windows.h>
#include <wrl/client.h>

#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <cwchar>
#include <memory>
#include <mutex>
#include <string>
#include <unordered_map>
#include <vector>

namespace {

bool IsDirectDebugLogMode() {
  using IsDebugFn = int (*)();
  static IsDebugFn fn = []() -> IsDebugFn {
    HMODULE mod = GetModuleHandleW(L"libsolunardesk.dll");
    if (!mod) mod = GetModuleHandleW(nullptr);
    if (!mod) return nullptr;
    return reinterpret_cast<IsDebugFn>(
        GetProcAddress(mod, "solunar_is_debug_mode"));
  }();
  return fn ? (fn() != 0) : false;
}

void EmitDirectLog(const std::string& line) {
  using LogStatsFn = void (*)(const char*);
  static LogStatsFn fn = []() -> LogStatsFn {
    HMODULE mod = GetModuleHandleW(L"libsolunardesk.dll");
    if (!mod) mod = GetModuleHandleW(nullptr);
    if (!mod) return nullptr;
    return reinterpret_cast<LogStatsFn>(
        GetProcAddress(mod, "solunar_log_pacer_stats"));
  }();
  if (fn) {
    fn(line.c_str());
  }
}

using Microsoft::WRL::ComPtr;

constexpr wchar_t kUnderlayClassName[] = L"SolunarWinDirectUnderlay";

#ifndef DWMWA_TRANSITIONS_FORCEDISABLED
#define DWMWA_TRANSITIONS_FORCEDISABLED 3
#endif

struct SolunarDirectAccentPolicy {
  int AccentState;
  int AccentFlags;
  int GradientColor;
  int AnimationId;
};

struct SolunarDirectWcaData {
  int Attrib;
  void* pvData;
  size_t cbData;
};

using SetWindowCompositionAttributeFn =
    BOOL(WINAPI*)(HWND, SolunarDirectWcaData*);

void ApplyHwndDirectTransparency(HWND hwnd, bool enabled) {
  if (!hwnd || !IsWindow(hwnd)) return;
  MARGINS margins = enabled ? MARGINS{-1, -1, -1, -1} : MARGINS{0, 0, 0, 0};
  DwmExtendFrameIntoClientArea(hwnd, &margins);

  static SetWindowCompositionAttributeFn set_wca =
      reinterpret_cast<SetWindowCompositionAttributeFn>(
          GetProcAddress(GetModuleHandleW(L"user32.dll"),
                         "SetWindowCompositionAttribute"));
  if (!set_wca) return;
  SolunarDirectAccentPolicy policy{};
  // 2 = ACCENT_ENABLE_TRANSPARENTGRADIENT, 0 = ACCENT_DISABLED.
  // AccentFlags = 2 forces DWM to use GradientColor (0x00000000 = pure alpha)
  // instead of tinting with the Windows accent color.
  policy.AccentState = enabled ? 2 : 0;
  policy.AccentFlags = enabled ? 2 : 0;
  policy.GradientColor = 0x00000000;
  policy.AnimationId = 0;
  SolunarDirectWcaData data{};
  data.Attrib = 19;  // WCA_ACCENT_POLICY
  data.pvData = &policy;
  data.cbData = sizeof(policy);
  set_wca(hwnd, &data);
}

bool RegisterUnderlayWindowClass() {
  static std::once_flag once;
  static bool ok = false;
  std::call_once(once, []() {
    WNDCLASSEXW wc{};
    wc.cbSize = sizeof(wc);
    wc.lpfnWndProc = DefWindowProcW;
    wc.hInstance = GetModuleHandleW(nullptr);
    wc.lpszClassName = kUnderlayClassName;
    wc.hbrBackground = nullptr;
    ATOM atom = RegisterClassExW(&wc);
    ok = (atom != 0) || (GetLastError() == ERROR_CLASS_ALREADY_EXISTS);
  });
  return ok;
}

bool GetHwndClientScreenRect(HWND hwnd, RECT* out_rc) {
  if (!hwnd || !IsWindow(hwnd) || !out_rc) return false;
  RECT client{};
  if (!GetClientRect(hwnd, &client)) return false;
  POINT tl{client.left, client.top};
  POINT br{client.right, client.bottom};
  if (!ClientToScreen(hwnd, &tl) || !ClientToScreen(hwnd, &br)) {
    return false;
  }
  out_rc->left = tl.x;
  out_rc->top = tl.y;
  out_rc->right = br.x;
  out_rc->bottom = br.y;
  return true;
}

// Create the unowned borderless underlay HWND on the UI thread with NO mutex
// held so synchronous Win32 messages dispatched during CreateWindowExW can
// never deadlock.
HWND CreateUnderlayWindowForHost(HWND host_hwnd) {
  if (!host_hwnd || !IsWindow(host_hwnd) || !RegisterUnderlayWindowClass()) {
    return nullptr;
  }
  RECT rc{};
  if (!GetHwndClientScreenRect(host_hwnd, &rc)) {
    return nullptr;
  }
  const int w = (std::max)(1, static_cast<int>(rc.right - rc.left));
  const int h = (std::max)(1, static_cast<int>(rc.bottom - rc.top));
  HWND underlay = CreateWindowExW(
      WS_EX_NOACTIVATE | WS_EX_TRANSPARENT | WS_EX_TOOLWINDOW |
          WS_EX_NOREDIRECTIONBITMAP,
      kUnderlayClassName, L"", WS_POPUP | WS_DISABLED, rc.left, rc.top, w, h,
      nullptr, nullptr, GetModuleHandleW(nullptr), nullptr);
  if (!underlay) {
    return nullptr;
  }
  BOOL disable_transitions = TRUE;
  DwmSetWindowAttribute(underlay, DWMWA_TRANSITIONS_FORCEDISABLED,
                        &disable_transitions, sizeof(disable_transitions));
  return underlay;
}

struct Win32SyncAction {
  HWND hwnd = nullptr;
  HWND underlay_hwnd = nullptr;
  bool want_visible = false;
  bool want_transparent = false;
  bool apply_transparency = false;
  bool destroy_underlay = false;
};

// Always called on the UI thread with NO mutex held. Guarded against
// re-entrancy because SetWindowPos / DwmExtendFrameIntoClientArea synchronously
// dispatch WM_WINDOWPOSCHANGED back into FlutterWindow::MessageHandler.
void ExecuteWin32SyncOnUiThread(const Win32SyncAction& act) {
  thread_local bool g_in_sync = false;
  if (g_in_sync) return;
  g_in_sync = true;

  if (act.apply_transparency && act.hwnd && IsWindow(act.hwnd)) {
    ApplyHwndDirectTransparency(act.hwnd, act.want_transparent);
  }

  if (act.destroy_underlay) {
    if (act.underlay_hwnd && IsWindow(act.underlay_hwnd)) {
      if (GetWindowThreadProcessId(act.underlay_hwnd, nullptr) ==
          GetCurrentThreadId()) {
        DestroyWindow(act.underlay_hwnd);
      } else {
        ShowWindowAsync(act.underlay_hwnd, SW_HIDE);
        PostMessageW(act.underlay_hwnd, WM_CLOSE, 0, 0);
      }
    }
    g_in_sync = false;
    return;
  }

  if (act.underlay_hwnd && IsWindow(act.underlay_hwnd)) {
    if (act.want_visible && act.hwnd && IsWindow(act.hwnd) &&
        IsWindowVisible(act.hwnd) && !IsIconic(act.hwnd)) {
      RECT rc{};
      if (GetHwndClientScreenRect(act.hwnd, &rc)) {
        const int w = (std::max)(1, static_cast<int>(rc.right - rc.left));
        const int h = (std::max)(1, static_cast<int>(rc.bottom - rc.top));
        SetWindowPos(act.underlay_hwnd, act.hwnd, rc.left, rc.top, w, h,
                     SWP_NOACTIVATE | SWP_SHOWWINDOW);
      }
    } else {
      ShowWindow(act.underlay_hwnd, SW_HIDE);
    }
  }

  g_in_sync = false;
}

// Fullscreen triangle vertex shader (SV_VertexID, no vertex buffer needed).
constexpr const char* kHdrVsSource = R"(
struct VSOut {
  float4 pos : SV_Position;
  float2 uv  : TEXCOORD0;
};
VSOut main(uint id : SV_VertexID) {
  VSOut o;
  o.uv = float2((id << 1) & 2, id & 2);
  o.pos = float4(o.uv * float2(2.0, -2.0) + float2(-1.0, 1.0), 0.0, 1.0);
  return o;
}
)";

// Unified SDR / HDR10 DirectComposition Multi-Piece pixel shader.
constexpr const char* kHdrPsSource = R"(
Texture2D<float4> tex0 : register(t0);
Texture2D<float2> tex1 : register(t1);
SamplerState lin_sampler : register(s0);

cbuffer HdrParams : register(b0) {
  float2 inv_size;
  float sharpness;
  float max_cll_nits;
  uint input_mode;
  uint output_is_hdr;
  uint source_is_pq;
  float sdr_white_nits;
  float4 uv_rect;
};

float3 ycbcr_bt2020_p010_to_rgb(float y, float2 cbcr) {
  float yf = (y - 4096.0 / 65535.0) * (65535.0 / 56064.0);
  float cb = (cbcr.x - 32768.0 / 65535.0) * (65535.0 / 57344.0);
  float cr = (cbcr.y - 32768.0 / 65535.0) * (65535.0 / 57344.0);
  float r = yf + 1.4746 * cr;
  float g = yf - 0.164553 * cb - 0.571353 * cr;
  float b = yf + 1.8814 * cb;
  return saturate(float3(r, g, b));
}

float3 ycbcr_bt709_p010_to_rgb(float y, float2 cbcr) {
  float yf = (y - 4096.0 / 65535.0) * (65535.0 / 56064.0);
  float cb = (cbcr.x - 32768.0 / 65535.0) * (65535.0 / 57344.0);
  float cr = (cbcr.y - 32768.0 / 65535.0) * (65535.0 / 57344.0);
  float r = yf + 1.5748 * cr;
  float g = yf - 0.187324 * cb - 0.468124 * cr;
  float b = yf + 1.8556 * cb;
  return saturate(float3(r, g, b));
}

float3 ycbcr_bt709_to_rgb(float y, float2 cbcr) {
  float yf = (y - 16.0 / 255.0) * (255.0 / 219.0);
  float cb = (cbcr.x - 128.0 / 255.0) * (255.0 / 224.0);
  float cr = (cbcr.y - 128.0 / 255.0) * (255.0 / 224.0);
  float r = yf + 1.5748 * cr;
  float g = yf - 0.187324 * cb - 0.468124 * cr;
  float b = yf + 1.8556 * cb;
  return saturate(float3(r, g, b));
}

float3 sample_source(float2 uv) {
  if (input_mode == 1u) {
    float y = tex0.SampleLevel(lin_sampler, uv, 0).r;
    float2 cbcr = tex1.SampleLevel(lin_sampler, uv, 0).rg;
    return (source_is_pq != 0u) ? ycbcr_bt2020_p010_to_rgb(y, cbcr)
                                : ycbcr_bt709_p010_to_rgb(y, cbcr);
  } else if (input_mode == 2u) {
    float y = tex0.SampleLevel(lin_sampler, uv, 0).r;
    float2 cbcr = tex1.SampleLevel(lin_sampler, uv, 0).rg;
    return ycbcr_bt709_to_rgb(y, cbcr);
  }
  return tex0.SampleLevel(lin_sampler, uv, 0).rgb;
}

float3 pq_to_linear_nits(float3 pq) {
  const float m1 = 0.1593017578125;
  const float m2 = 78.84375;
  const float c1 = 0.8359375;
  const float c2 = 18.8515625;
  const float c3 = 18.6875;
  float3 p = pow(max(pq, 0.0), 1.0 / m2);
  float3 num = max(p - c1, 0.0);
  float3 den = max(c2 - c3 * p, 1e-6);
  return pow(num / den, 1.0 / m1) * 10000.0;
}

float3 bt2020_to_bt709(float3 c) {
  float r =  1.6604910 * c.r - 0.5876411 * c.g - 0.0728499 * c.b;
  float g = -0.1245505 * c.r + 1.1328999 * c.g - 0.0083494 * c.b;
  float b = -0.0181508 * c.r - 0.1005789 * c.g + 1.1187297 * c.b;
  return max(float3(r, g, b), 0.0);
}

float3 linear_to_srgb(float3 lin) {
  lin = saturate(lin);
  float3 lo = lin * 12.92;
  float3 hi = 1.055 * pow(lin, 1.0 / 2.4) - 0.055;
  return lerp(hi, lo, step(lin, 0.0031308));
}

float3 tonemap_pq_to_sdr(float3 pq) {
  float3 nits = pq_to_linear_nits(pq);
  float ref_white = max(sdr_white_nits, 80.0);
  float3 lin709 = bt2020_to_bt709(nits / ref_white);
  float peak_white = max(max_cll_nits / ref_white, 2.0);
  float lum = dot(lin709, float3(0.2126, 0.7152, 0.0722));
  float mapped_lum = (lum * (1.0 + lum / (peak_white * peak_white))) / (1.0 + lum);
  float scale = (lum > 1e-5) ? (mapped_lum / lum) : 1.0;
  return linear_to_srgb(lin709 * scale);
}

float4 main(float4 pos : SV_Position, float2 uv : TEXCOORD0) : SV_Target {
  float2 uv_min = uv_rect.xy;
  float2 uv_max = uv_rect.xy + uv_rect.zw;
  float2 sample_uv = clamp(uv_min + uv * uv_rect.zw, uv_min, uv_max);
  float3 c = sample_source(sample_uv);
  if (output_is_hdr == 0u && source_is_pq != 0u) {
    c = tonemap_pq_to_sdr(c);
  }
  return float4(c, 1.0);
}
)";

struct HdrShaderParams {
  float inv_size[2];
  float sharpness;
  float max_cll_nits;
  uint32_t input_mode;
  uint32_t output_is_hdr;
  uint32_t source_is_pq;
  float sdr_white_nits;
  float uv_rect[4];
};
static_assert(sizeof(HdrShaderParams) == 48,
              "HdrShaderParams must be 16-byte aligned");

struct CompiledDirectShaders {
  std::mutex mutex;
  ComPtr<ID3DBlob> vs_blob;
  ComPtr<ID3DBlob> ps_blob;
  bool attempted = false;
  bool ok = false;

  bool Get(ComPtr<ID3DBlob>& out_vs, ComPtr<ID3DBlob>& out_ps) {
    std::lock_guard<std::mutex> lock(mutex);
    if (!attempted) {
      attempted = true;
      ComPtr<ID3DBlob> err_blob;
      if (SUCCEEDED(D3DCompile(kHdrVsSource, std::strlen(kHdrVsSource), nullptr,
                               nullptr, nullptr, "main", "vs_5_0",
                               D3DCOMPILE_OPTIMIZATION_LEVEL3, 0, &vs_blob,
                               &err_blob)) &&
          SUCCEEDED(D3DCompile(kHdrPsSource, std::strlen(kHdrPsSource), nullptr,
                               nullptr, nullptr, "main", "ps_5_0",
                               D3DCOMPILE_OPTIMIZATION_LEVEL3, 0, &ps_blob,
                               &err_blob))) {
        ok = true;
      } else {
        vs_blob.Reset();
        ps_blob.Reset();
        ok = false;
      }
    }
    if (ok) {
      out_vs = vs_blob;
      out_ps = ps_blob;
    }
    return ok;
  }
};

CompiledDirectShaders& GlobalDirectShaders() {
  static CompiledDirectShaders instance;
  return instance;
}

bool GetAdapterAndLuidForTexture(ID3D11Texture2D* tex,
                                 ComPtr<IDXGIAdapter>* out_adapter,
                                 LUID* out_luid) {
  if (!tex || !out_adapter || !out_luid) return false;
  ComPtr<ID3D11Device> src_dev;
  tex->GetDevice(&src_dev);
  if (!src_dev) return false;
  ComPtr<IDXGIDevice> dxgi_dev;
  if (FAILED(src_dev.As(&dxgi_dev)) || !dxgi_dev) return false;
  ComPtr<IDXGIAdapter> adapter;
  if (FAILED(dxgi_dev->GetAdapter(&adapter)) || !adapter) return false;
  DXGI_ADAPTER_DESC desc{};
  if (FAILED(adapter->GetDesc(&desc))) return false;
  *out_adapter = std::move(adapter);
  *out_luid = desc.AdapterLuid;
  return true;
}

bool SameLuid(const LUID& a, const LUID& b) {
  return a.LowPart == b.LowPart && a.HighPart == b.HighPart;
}

struct MonitorDxgiInfo {
  bool has_hw_output = false;
  bool is_hdr = false;
  UINT adapter_vendor_id = 0;
  UINT adapter_device_id = 0;
};

MonitorDxgiInfo QueryMonitorDxgiInfoForHwnd(HWND hwnd) {
  MonitorDxgiInfo info{};
  if (!hwnd) return info;
  HMONITOR mon = MonitorFromWindow(hwnd, MONITOR_DEFAULTTONEAREST);
  if (!mon) return info;
  ComPtr<IDXGIFactory1> factory;
  if (FAILED(CreateDXGIFactory1(IID_PPV_ARGS(&factory))) || !factory) {
    info.has_hw_output = true;
    return info;
  }
  for (UINT a = 0;; ++a) {
    ComPtr<IDXGIAdapter1> adapter;
    if (factory->EnumAdapters1(a, &adapter) == DXGI_ERROR_NOT_FOUND) break;
    if (!adapter) continue;
    DXGI_ADAPTER_DESC1 adesc{};
    if (FAILED(adapter->GetDesc1(&adesc))) continue;
    for (UINT o = 0;; ++o) {
      ComPtr<IDXGIOutput> output;
      if (adapter->EnumOutputs(o, &output) == DXGI_ERROR_NOT_FOUND) break;
      if (!output) continue;
      DXGI_OUTPUT_DESC odesc{};
      if (SUCCEEDED(output->GetDesc(&odesc)) && odesc.Monitor == mon) {
        info.adapter_vendor_id = adesc.VendorId;
        info.adapter_device_id = adesc.DeviceId;
        const bool is_sw =
            ((adesc.Flags & DXGI_ADAPTER_FLAG_SOFTWARE) != 0) ||
            (adesc.VendorId == 0x1414);
        info.has_hw_output = !is_sw;
        ComPtr<IDXGIOutput6> output6;
        if (SUCCEEDED(output.As(&output6)) && output6) {
          DXGI_OUTPUT_DESC1 desc1{};
          if (SUCCEEDED(output6->GetDesc1(&desc1))) {
            info.is_hdr =
                (desc1.ColorSpace ==
                 DXGI_COLOR_SPACE_RGB_FULL_G2084_NONE_P2020);
          }
        }
        return info;
      }
    }
  }
  // No hardware DXGI adapter owns this HMONITOR (e.g. Microsoft Basic Display
  // Driver 1414:008D when a MUX-wired dGPU is disabled): hardware DirectDComp
  // scanout is unavailable and DWM runs in software WARP composition.
  return info;
}

float QueryMonitorSdrWhiteNitsForHwnd(HWND hwnd) {
  constexpr float kDefaultSdrWhiteNits = 203.0f;
  if (!hwnd) return kDefaultSdrWhiteNits;
  HMONITOR mon = MonitorFromWindow(hwnd, MONITOR_DEFAULTTONEAREST);
  if (!mon) return kDefaultSdrWhiteNits;

  MONITORINFOEXW mon_info{};
  mon_info.cbSize = sizeof(mon_info);
  if (!GetMonitorInfoW(mon, &mon_info)) return kDefaultSdrWhiteNits;

  UINT32 path_count = 0;
  UINT32 mode_count = 0;
  if (GetDisplayConfigBufferSizes(QDC_ONLY_ACTIVE_PATHS, &path_count,
                                  &mode_count) != ERROR_SUCCESS ||
      path_count == 0) {
    return kDefaultSdrWhiteNits;
  }

  std::vector<DISPLAYCONFIG_PATH_INFO> paths(path_count);
  std::vector<DISPLAYCONFIG_MODE_INFO> modes(mode_count);
  if (QueryDisplayConfig(QDC_ONLY_ACTIVE_PATHS, &path_count, paths.data(),
                         &mode_count, modes.data(),
                         nullptr) != ERROR_SUCCESS) {
    return kDefaultSdrWhiteNits;
  }

  for (UINT32 i = 0; i < path_count; ++i) {
    DISPLAYCONFIG_SOURCE_DEVICE_NAME src_name{};
    src_name.header.type = DISPLAYCONFIG_DEVICE_INFO_GET_SOURCE_NAME;
    src_name.header.size = sizeof(src_name);
    src_name.header.adapterId = paths[i].sourceInfo.adapterId;
    src_name.header.id = paths[i].sourceInfo.id;
    if (DisplayConfigGetDeviceInfo(&src_name.header) != ERROR_SUCCESS) {
      continue;
    }
    if (std::wcscmp(src_name.viewGdiDeviceName, mon_info.szDevice) != 0) {
      continue;
    }

    DISPLAYCONFIG_SDR_WHITE_LEVEL white_level{};
    white_level.header.type = DISPLAYCONFIG_DEVICE_INFO_GET_SDR_WHITE_LEVEL;
    white_level.header.size = sizeof(white_level);
    white_level.header.adapterId = paths[i].targetInfo.adapterId;
    white_level.header.id = paths[i].targetInfo.id;
    if (DisplayConfigGetDeviceInfo(&white_level.header) == ERROR_SUCCESS &&
        white_level.SDRWhiteLevel > 0) {
      const float nits = static_cast<float>(white_level.SDRWhiteLevel) * 0.08f;
      return (std::clamp)(nits, 80.0f, 480.0f);
    }
    break;
  }
  return kDefaultSdrWhiteNits;
}

// Per-HWND DirectComposition swap-chain presenter using an unowned borderless
// underlay HWND placed strictly behind the Flutter HWND.
//
// Owns a dedicated private ID3D11Device + ImmediateContext on the same adapter
// as the decoded textures, opening every piece via OpenSharedResource so it
// NEVER touches any decoder's ID3D11DeviceContext (preventing cross-thread 3D
// pipeline/state corruption, display #0 jitter, and 8-bit Nv12ToBgra black
// flashes on multi-display canvases).
//
// Thread-safety / deadlock-free invariant:
// - NEVER calls CreateWindowExW, DestroyWindow, SetWindowPos, ShowWindow,
//   DwmExtendFrameIntoClientArea, or SetWindowCompositionAttribute while
//   holding SolunarWinDirectManager::mutex_ or from a worker thread.
// - Instead, returns a Win32SyncAction (for UI thread) or sets need_ui_sync
//   so the caller posts SOLUNAR_WM_DIRECT_SYNC after releasing mutex_.
struct OutputTextureEntry {
  ComPtr<ID3D11Texture2D> texture;
  HANDLE fence_handle = nullptr;
  uint64_t fence_id = 0;
  uint64_t fence_value = 0;
};

class HwndDirectPresenter {
 public:
  explicit HwndDirectPresenter(HWND hwnd) : hwnd_(hwnd) {}
  ~HwndDirectPresenter() { ResetSwapChain(); }

  HWND hwnd() const { return hwnd_; }
  HWND underlay_hwnd() const { return underlay_hwnd_; }
  bool active() const { return active_; }
  bool visual_attached() const { return visual_attached_; }
  bool has_underlay() const {
    return underlay_hwnd_ != nullptr && IsWindow(underlay_hwnd_);
  }
  const std::vector<SolunarWinDirectPiece>& pieces() const { return pieces_; }
  void MarkDirty() { dirty_ = true; }
  bool TakeDirty() {
    bool was = dirty_;
    dirty_ = false;
    return was;
  }

  void SetUnderlayHwnd(HWND underlay) {
    underlay_hwnd_ = underlay;
    last_screen_rect_ = RECT{};
    last_zoomed_ = (hwnd_ && IsWindow(hwnd_)) ? (IsZoomed(hwnd_) != FALSE) : false;
    last_style_ = (hwnd_ && IsWindow(hwnd_)) ? GetWindowLongPtrW(hwnd_, GWL_STYLE) : 0;
    pending_post_zoom_sync_ = false;
  }

  HWND TakeUnderlayHwndForDestroy() {
    HWND h = underlay_hwnd_;
    underlay_hwnd_ = nullptr;
    return h;
  }

  void SetPieces(const SolunarWinDirectPiece* pieces,
                 int count,
                 float sharpness) {
    pieces_.clear();
    if (pieces && count > 0 && has_underlay()) {
      pieces_.assign(pieces, pieces + count);
      sharpness_ = (std::clamp)(sharpness, 0.0f, 1.0f);
      active_ = true;
    } else {
      active_ = false;
      DetachVisualOnly();
    }
  }

  void SetSharpness(float sharpness) {
    sharpness_ = (std::clamp)(sharpness, 0.0f, 1.0f);
  }

  void Clear() {
    pieces_.clear();
    active_ = false;
    pending_post_zoom_sync_ = false;
    DetachVisualOnly();
  }

  Win32SyncAction BuildSyncAction(bool destroy_underlay = false,
                                  bool* out_zoomed_changed = nullptr,
                                  bool* out_size_changed = nullptr) {
    Win32SyncAction act{};
    act.hwnd = hwnd_;
    act.underlay_hwnd =
        destroy_underlay ? TakeUnderlayHwndForDestroy() : underlay_hwnd_;
    act.destroy_underlay = destroy_underlay;
    act.want_visible = active_ && visual_attached_ && !destroy_underlay;
    act.want_transparent = act.want_visible;
    const bool now_zoomed =
        (hwnd_ && IsWindow(hwnd_)) ? (IsZoomed(hwnd_) != FALSE) : false;
    const LONG_PTR now_style =
        (hwnd_ && IsWindow(hwnd_)) ? GetWindowLongPtrW(hwnd_, GWL_STYLE) : 0;
    const bool zoomed_changed = (now_zoomed != last_zoomed_);
    const bool style_changed = (now_style != last_style_);
    const bool layout_transition = zoomed_changed || style_changed;
    const bool post_zoom_followup = pending_post_zoom_sync_ && !layout_transition;
    if (layout_transition) {
      last_zoomed_ = now_zoomed;
      last_style_ = now_style;
      pending_post_zoom_sync_ = act.want_visible;
    } else if (post_zoom_followup) {
      pending_post_zoom_sync_ = false;
    }
    if (out_zoomed_changed) *out_zoomed_changed = layout_transition;
    bool size_changed = false;
    if (act.want_visible && hwnd_ && IsWindow(hwnd_)) {
      RECT new_rc{};
      if (GetHwndClientScreenRect(hwnd_, &new_rc)) {
        const LONG old_w = last_screen_rect_.right - last_screen_rect_.left;
        const LONG old_h = last_screen_rect_.bottom - last_screen_rect_.top;
        const LONG new_w = new_rc.right - new_rc.left;
        const LONG new_h = new_rc.bottom - new_rc.top;
        size_changed = (new_w != old_w) || (new_h != old_h);
        last_screen_rect_ = new_rc;
      }
    }
    // Re-apply DWM transparency on Normal <-> Maximized / Fullscreen style or
    // size transitions because Windows DWM can drop WCA_ACCENT_POLICY on first
    // fullscreen entry, leaving an opaque black host backdrop over the underlay.
    if (act.want_transparent != hwnd_transparent_applied_ ||
        (act.want_transparent &&
         (layout_transition || post_zoom_followup || size_changed))) {
      act.apply_transparency = true;
      hwnd_transparent_applied_ = act.want_transparent;
    }
    if (out_size_changed) *out_size_changed = size_changed || post_zoom_followup;
    return act;
  }

  void ApplyHdrMetaData(uint32_t max_cll, uint32_t max_fall) {
    if (!swap_chain_ || !output_is_hdr_) return;
    DXGI_HDR_METADATA_HDR10 meta{};
    meta.RedPrimary[0] = 35400;
    meta.RedPrimary[1] = 14600;
    meta.GreenPrimary[0] = 8500;
    meta.GreenPrimary[1] = 39850;
    meta.BluePrimary[0] = 6550;
    meta.BluePrimary[1] = 2300;
    meta.WhitePoint[0] = 15635;
    meta.WhitePoint[1] = 16450;
    meta.MaxMasteringLuminance = max_cll * 10000u;
    meta.MinMasteringLuminance = 50u;
    meta.MaxContentLightLevel =
        static_cast<UINT16>((std::min)(max_cll, 10000u));
    meta.MaxFrameAverageLightLevel =
        static_cast<UINT16>((std::min)(max_fall, 10000u));
    swap_chain_->SetHDRMetaData(DXGI_HDR_METADATA_TYPE_HDR10, sizeof(meta),
                                &meta);
  }

  bool RenderAndPresent(
      const std::unordered_map<int64_t, void*>& tex_to_output,
      const std::unordered_map<void*, OutputTextureEntry>& output_textures,
      bool hdr_stream_active,
      uint32_t max_cll,
      uint32_t max_fall,
      float fallback_sharpness,
      bool* out_need_ui_sync) {
    if (out_need_ui_sync) *out_need_ui_sync = false;
    if (!active_ || pieces_.empty() || !hwnd_ || !IsWindow(hwnd_) ||
        !IsWindowVisible(hwnd_) || IsIconic(hwnd_) || !underlay_hwnd_ ||
        !IsWindow(underlay_hwnd_)) {
      if (DetachVisualOnly() && out_need_ui_sync) {
        *out_need_ui_sync = true;
      }
      return false;
    }

    // Resolve the first available D3D11 texture to identify the GPU adapter.
    ID3D11Texture2D* first_tex = nullptr;
    bool any_10bit_input = false;
    for (const auto& p : pieces_) {
      auto oit = tex_to_output.find(p.texture_id);
      if (oit == tex_to_output.end()) continue;
      auto tit = output_textures.find(oit->second);
      if (tit != output_textures.end() && tit->second.texture) {
        ID3D11Texture2D* tex = tit->second.texture.Get();
        if (!first_tex) {
          first_tex = tex;
        }
        D3D11_TEXTURE2D_DESC td{};
        tex->GetDesc(&td);
        if (td.Format == DXGI_FORMAT_P010 ||
            td.Format == DXGI_FORMAT_R10G10B10A2_UNORM ||
            td.Format == DXGI_FORMAT_R16G16B16A16_FLOAT) {
          any_10bit_input = true;
        }
      }
    }
    if (!first_tex) {
      return false;
    }

    RECT screen_rc{};
    if (!GetHwndClientScreenRect(hwnd_, &screen_rc)) {
      return false;
    }
    const UINT target_w = static_cast<UINT>(
        (std::max)(1L, screen_rc.right - screen_rc.left));
    const UINT target_h = static_cast<UINT>(
        (std::max)(1L, screen_rc.bottom - screen_rc.top));

    ComPtr<IDXGIAdapter> src_adapter;
    LUID src_luid{};
    if (!GetAdapterAndLuidForTexture(first_tex, &src_adapter, &src_luid)) {
      return false;
    }

    auto qpc_ms = [](LARGE_INTEGER a, LARGE_INTEGER b) -> double {
      static LARGE_INTEGER freq = []() {
        LARGE_INTEGER f{};
        QueryPerformanceFrequency(&f);
        if (f.QuadPart <= 0) f.QuadPart = 1;
        return f;
      }();
      return static_cast<double>(b.QuadPart - a.QuadPart) * 1000.0 /
             static_cast<double>(freq.QuadPart);
    };
    LARGE_INTEGER t0{}, t1{}, t2{}, t3{}, t4{};
    QueryPerformanceCounter(&t0);

    if (!EnsurePipeline(src_adapter.Get(), src_luid, target_w, target_h,
                        hdr_stream_active, any_10bit_input, max_cll,
                        max_fall)) {
      if (DetachVisualOnly() && out_need_ui_sync) {
        *out_need_ui_sync = true;
      }
      return false;
    }
    QueryPerformanceCounter(&t1);

    ComPtr<ID3D11Texture2D> back_buffer;
    if (FAILED(swap_chain_->GetBuffer(0, IID_PPV_ARGS(&back_buffer))) ||
        !back_buffer) {
      ResetSwapChain();
      if (out_need_ui_sync) *out_need_ui_sync = true;
      return false;
    }

    ComPtr<ID3D11RenderTargetView> rtv;
    if (FAILED(device_->CreateRenderTargetView(back_buffer.Get(), nullptr,
                                               &rtv)) ||
        !rtv) {
      return false;
    }
    QueryPerformanceCounter(&t2);

    int drawn_count = 0;
    const float clear_black[4] = {0.0f, 0.0f, 0.0f, 1.0f};
    context_->ClearRenderTargetView(rtv.Get(), clear_black);

    ID3D11RenderTargetView* rtvs[1] = {rtv.Get()};
    ID3D11Buffer* cbs[1] = {cbuffer_.Get()};
    ID3D11SamplerState* samplers[1] = {sampler_.Get()};

    context_->OMSetRenderTargets(1, rtvs, nullptr);
    context_->OMSetBlendState(nullptr, nullptr, 0xFFFFFFFF);
    context_->OMSetDepthStencilState(nullptr, 0);
    context_->RSSetState(rs_state_.Get());
    context_->IASetInputLayout(nullptr);
    context_->IASetPrimitiveTopology(D3D11_PRIMITIVE_TOPOLOGY_TRIANGLELIST);
    context_->VSSetShader(vs_.Get(), nullptr, 0);
    context_->PSSetShader(ps_.Get(), nullptr, 0);
    context_->PSSetConstantBuffers(0, 1, cbs);
    context_->PSSetSamplers(0, 1, samplers);

    const float eff_sharp =
        sharpness_ >= 0.0f ? sharpness_ : fallback_sharpness;
    const LONG tw = static_cast<LONG>(target_w);
    const LONG th = static_cast<LONG>(target_h);
    double open_total_ms = 0.0;
    double fence_total_ms = 0.0;
    double draw_total_ms = 0.0;
    int fence_used = 0;

    for (const auto& p : pieces_) {
      auto oit = tex_to_output.find(p.texture_id);
      if (oit == tex_to_output.end()) continue;
      auto tit = output_textures.find(oit->second);
      if (tit == output_textures.end() || !tit->second.texture) continue;

      const OutputTextureEntry& tex_entry = tit->second;
      LARGE_INTEGER tp0{}, tp1{}, tp2{}, tp3{};
      QueryPerformanceCounter(&tp0);
      const CachedSharedTexture* cached =
          OpenOrGetCachedSharedTexture(tex_entry.texture.Get());
      QueryPerformanceCounter(&tp1);
      open_total_ms += qpc_ms(tp0, tp1);
      if (!cached || !cached->srv0 || cached->width == 0 ||
          cached->height == 0) {
        continue;
      }
      if (tex_entry.fence_handle && tex_entry.fence_id != 0 &&
          tex_entry.fence_value != 0) {
        fence_used = 1;
      }
      WaitOnProducerFence(tex_entry.fence_handle, tex_entry.fence_id,
                          tex_entry.fence_value);
      QueryPerformanceCounter(&tp2);
      fence_total_ms += qpc_ms(tp1, tp2);

      // Snap piece edges to shared integer pixel coordinates so adjacent
      // occlusion-culled sub-rectangles (e.g. bottom band below an overlaid
      // virtual display) meet on the exact same pixel line with zero 1px seam.
      const LONG x0 = (std::clamp)(
          static_cast<LONG>(std::lround(
              (std::clamp)(p.dst_x, 0.0f, 1.0f) *
              static_cast<float>(target_w))),
          0L, tw);
      const LONG y0 = (std::clamp)(
          static_cast<LONG>(std::lround(
              (std::clamp)(p.dst_y, 0.0f, 1.0f) *
              static_cast<float>(target_h))),
          0L, th);
      const LONG x1 = (std::clamp)(
          static_cast<LONG>(std::lround(
              (std::clamp)(p.dst_x + p.dst_w, 0.0f, 1.0f) *
              static_cast<float>(target_w))),
          0L, tw);
      const LONG y1 = (std::clamp)(
          static_cast<LONG>(std::lround(
              (std::clamp)(p.dst_y + p.dst_h, 0.0f, 1.0f) *
              static_cast<float>(target_h))),
          0L, th);
      if (x1 <= x0 || y1 <= y0) continue;

      D3D11_VIEWPORT vp{};
      vp.TopLeftX = static_cast<float>(x0);
      vp.TopLeftY = static_cast<float>(y0);
      vp.Width = static_cast<float>(x1 - x0);
      vp.Height = static_cast<float>(y1 - y0);
      vp.MinDepth = 0.0f;
      vp.MaxDepth = 1.0f;

      D3D11_RECT scissor{x0, y0, x1, y1};

      HdrShaderParams params{};
      params.inv_size[0] = 1.0f / static_cast<float>(cached->width);
      params.inv_size[1] = 1.0f / static_cast<float>(cached->height);
      params.sharpness = eff_sharp;
      params.max_cll_nits = static_cast<float>(max_cll);
      params.input_mode = cached->input_mode;
      params.output_is_hdr = output_is_hdr_ ? 1u : 0u;
      params.source_is_pq = hdr_stream_active ? 1u : 0u;
      params.sdr_white_nits = sdr_white_nits_;
      params.uv_rect[0] = (std::clamp)(p.uv_x, 0.0f, 1.0f);
      params.uv_rect[1] = (std::clamp)(p.uv_y, 0.0f, 1.0f);
      params.uv_rect[2] = (std::clamp)(p.uv_w, 1e-4f, 1.0f);
      params.uv_rect[3] = (std::clamp)(p.uv_h, 1e-4f, 1.0f);
      context_->UpdateSubresource(cbuffer_.Get(), 0, nullptr, &params, 0, 0);

      ID3D11ShaderResourceView* srvs[2] = {cached->srv0.Get(),
                                           cached->srv1.Get()};
      context_->RSSetViewports(1, &vp);
      context_->RSSetScissorRects(1, &scissor);
      context_->PSSetShaderResources(0, 2, srvs);
      context_->Draw(3, 0);
      QueryPerformanceCounter(&tp3);
      draw_total_ms += qpc_ms(tp2, tp3);
      ++drawn_count;
    }

    ID3D11ShaderResourceView* null_srvs[2] = {nullptr, nullptr};
    context_->PSSetShaderResources(0, 2, null_srvs);
    context_->OMSetRenderTargets(0, nullptr, nullptr);

    if (drawn_count == 0) {
      return false;
    }

    QueryPerformanceCounter(&t3);
    // DXGI_SWAP_EFFECT_FLIP_DISCARD on a DirectComposition swapchain is always
    // non-blocking with sync_interval = 0; DWM/DComp latches the latest buffer
    // at hardware VBlank without stalling the VSync pacer or double-waiting.
    HRESULT hr = swap_chain_->Present(0u, 0u);
    QueryPerformanceCounter(&t4);
    const double total_ms = qpc_ms(t0, t4);
    const ULONGLONG now_tick = GetTickCount64();
    if (IsDirectDebugLogMode() &&
        (total_ms > 20.0 || (now_tick - last_timing_log_ms_) >= 2000ULL) &&
        (now_tick - last_timing_log_ms_) >= 500ULL) {
      last_timing_log_ms_ = now_tick;
      char tbuf[256];
      std::snprintf(
          tbuf, sizeof(tbuf),
          "[DirectTiming] total=%.2f ensure=%.2f rtv=%.2f open=%.2f fence=%.2f(u=%d) draw=%.2f present=%.2f hr=0x%08lx",
          total_ms, qpc_ms(t0, t1), qpc_ms(t1, t2), open_total_ms,
          fence_total_ms, fence_used, draw_total_ms, qpc_ms(t3, t4),
          static_cast<unsigned long>(hr));
      EmitDirectLog(tbuf);
    }
    if (FAILED(hr)) {
      ResetSwapChain();
      if (out_need_ui_sync) *out_need_ui_sync = true;
      return false;
    }

    const bool newly_attached = AttachVisualOnly();
    const bool rect_changed =
        (screen_rc.left != last_screen_rect_.left ||
         screen_rc.top != last_screen_rect_.top ||
         screen_rc.right != last_screen_rect_.right ||
         screen_rc.bottom != last_screen_rect_.bottom);
    if ((newly_attached || rect_changed || !hwnd_transparent_applied_) &&
        out_need_ui_sync) {
      *out_need_ui_sync = true;
    }
    return true;
  }

  void ResetSwapChain() {
    DetachVisualOnly();
    shared_cache_.clear();
    opened_fences_.clear();
    dcomp_visual_.Reset();
    dcomp_target_.Reset();
    dcomp_device_.Reset();
    swap_chain_.Reset();
    rs_state_.Reset();
    sampler_.Reset();
    cbuffer_.Reset();
    ps_.Reset();
    vs_.Reset();
    context4_.Reset();
    device5_.Reset();
    context_.Reset();
    device_.Reset();
    has_adapter_luid_ = false;
    adapter_luid_ = LUID{};
    sc_width_ = 0;
    sc_height_ = 0;
    output_is_hdr_ = false;
    output_is_10bit_ = false;
    dirty_ = false;
  }

 private:
  struct CachedSharedTexture {
    uintptr_t src_tex_ptr = 0;
    DXGI_FORMAT format = DXGI_FORMAT_UNKNOWN;
    ComPtr<ID3D11Texture2D> texture;
    ComPtr<ID3D11ShaderResourceView> srv0;
    ComPtr<ID3D11ShaderResourceView> srv1;
    UINT width = 0;
    UINT height = 0;
    uint32_t input_mode = 0;
  };

  void WaitOnProducerFence(HANDLE fence_handle,
                           uint64_t fence_id,
                           uint64_t fence_value) {
    if (!fence_handle || fence_id == 0 || fence_value == 0 || !device5_ ||
        !context4_) {
      return;
    }
    ID3D11Fence* fence = nullptr;
    auto it = opened_fences_.find(fence_id);
    if (it != opened_fences_.end()) {
      fence = it->second.Get();
    } else {
      if (opened_fences_.size() >= 32) {
        opened_fences_.clear();
      }
      ComPtr<ID3D11Fence> opened;
      if (SUCCEEDED(device5_->OpenSharedFence(fence_handle,
                                              IID_PPV_ARGS(&opened))) &&
          opened) {
        fence = opened.Get();
        opened_fences_.emplace(fence_id, std::move(opened));
      }
    }
    if (fence) {
      context4_->Wait(fence, fence_value);
    }
  }

  const CachedSharedTexture* OpenOrGetCachedSharedTexture(
      ID3D11Texture2D* src_tex) {
    if (!src_tex || !device_) return nullptr;
    D3D11_TEXTURE2D_DESC src_desc{};
    src_tex->GetDesc(&src_desc);
    if (src_desc.Width == 0 || src_desc.Height == 0) return nullptr;

    ComPtr<IDXGIResource> dxgi_res;
    HANDLE shared_handle = nullptr;
    if (FAILED(src_tex->QueryInterface(IID_PPV_ARGS(&dxgi_res))) || !dxgi_res ||
        FAILED(dxgi_res->GetSharedHandle(&shared_handle)) || !shared_handle) {
      return nullptr;
    }

    const uintptr_t src_ptr = reinterpret_cast<uintptr_t>(src_tex);
    auto it = shared_cache_.find(shared_handle);
    if (it != shared_cache_.end()) {
      if (it->second.src_tex_ptr == src_ptr &&
          it->second.width == src_desc.Width &&
          it->second.height == src_desc.Height &&
          it->second.format == src_desc.Format) {
        return &it->second;
      }
      shared_cache_.erase(it);
    }

    if (shared_cache_.size() >= 64) {
      shared_cache_.clear();
    }

    ComPtr<ID3D11Texture2D> opened;
    if (FAILED(device_->OpenSharedResource(shared_handle,
                                           IID_PPV_ARGS(&opened))) ||
        !opened) {
      return nullptr;
    }

    D3D11_TEXTURE2D_DESC desc{};
    opened->GetDesc(&desc);
    if (desc.Width == 0 || desc.Height == 0) {
      return nullptr;
    }

    CachedSharedTexture entry{};
    entry.src_tex_ptr = src_ptr;
    entry.format = desc.Format;
    entry.texture = opened;
    entry.width = desc.Width;
    entry.height = desc.Height;

    if (desc.Format == DXGI_FORMAT_P010) {
      entry.input_mode = 1;
      D3D11_SHADER_RESOURCE_VIEW_DESC y_desc{};
      y_desc.Format = DXGI_FORMAT_R16_UNORM;
      y_desc.ViewDimension = D3D11_SRV_DIMENSION_TEXTURE2D;
      y_desc.Texture2D.MipLevels = 1;
      D3D11_SHADER_RESOURCE_VIEW_DESC uv_desc{};
      uv_desc.Format = DXGI_FORMAT_R16G16_UNORM;
      uv_desc.ViewDimension = D3D11_SRV_DIMENSION_TEXTURE2D;
      uv_desc.Texture2D.MipLevels = 1;
      if (FAILED(device_->CreateShaderResourceView(opened.Get(), &y_desc,
                                                   &entry.srv0)) ||
          FAILED(device_->CreateShaderResourceView(opened.Get(), &uv_desc,
                                                   &entry.srv1))) {
        return nullptr;
      }
    } else if (desc.Format == DXGI_FORMAT_NV12) {
      entry.input_mode = 2;
      D3D11_SHADER_RESOURCE_VIEW_DESC y_desc{};
      y_desc.Format = DXGI_FORMAT_R8_UNORM;
      y_desc.ViewDimension = D3D11_SRV_DIMENSION_TEXTURE2D;
      y_desc.Texture2D.MipLevels = 1;
      D3D11_SHADER_RESOURCE_VIEW_DESC uv_desc{};
      uv_desc.Format = DXGI_FORMAT_R8G8_UNORM;
      uv_desc.ViewDimension = D3D11_SRV_DIMENSION_TEXTURE2D;
      uv_desc.Texture2D.MipLevels = 1;
      if (FAILED(device_->CreateShaderResourceView(opened.Get(), &y_desc,
                                                   &entry.srv0)) ||
          FAILED(device_->CreateShaderResourceView(opened.Get(), &uv_desc,
                                                   &entry.srv1))) {
        return nullptr;
      }
    } else {
      entry.input_mode = 0;
      D3D11_SHADER_RESOURCE_VIEW_DESC rgb_desc{};
      rgb_desc.Format = desc.Format;
      rgb_desc.ViewDimension = D3D11_SRV_DIMENSION_TEXTURE2D;
      rgb_desc.Texture2D.MipLevels = 1;
      if (FAILED(device_->CreateShaderResourceView(opened.Get(), &rgb_desc,
                                                   &entry.srv0))) {
        return nullptr;
      }
    }

    auto inserted = shared_cache_.emplace(shared_handle, std::move(entry));
    return &inserted.first->second;
  }

  void RefreshMonitorPropsCached() {
    HMONITOR mon = MonitorFromWindow(hwnd_, MONITOR_DEFAULTTONEAREST);
    const ULONGLONG now_ms = GetTickCount64();
    if (mon == cached_monitor_ && (now_ms - last_monitor_query_ms_) < 2000ULL) {
      return;
    }
    if (mon != cached_monitor_) {
      logged_sw_display_skip_ = false;
    }
    cached_monitor_ = mon;
    last_monitor_query_ms_ = now_ms;
    const MonitorDxgiInfo minfo = QueryMonitorDxgiInfoForHwnd(hwnd_);
    cached_monitor_has_hw_output_ = minfo.has_hw_output;
    cached_monitor_hdr_ = minfo.is_hdr;
    cached_monitor_vendor_id_ = minfo.adapter_vendor_id;
    cached_monitor_device_id_ = minfo.adapter_device_id;
    sdr_white_nits_ = QueryMonitorSdrWhiteNitsForHwnd(hwnd_);
  }

  bool EnsureShaders(ID3D11Device* dev) {
    if (vs_ && ps_ && cbuffer_ && sampler_ && rs_state_) return true;

    ComPtr<ID3DBlob> vs_blob;
    ComPtr<ID3DBlob> ps_blob;
    if (!GlobalDirectShaders().Get(vs_blob, ps_blob)) {
      return false;
    }
    if (FAILED(dev->CreateVertexShader(vs_blob->GetBufferPointer(),
                                       vs_blob->GetBufferSize(), nullptr,
                                       &vs_))) {
      return false;
    }
    if (FAILED(dev->CreatePixelShader(ps_blob->GetBufferPointer(),
                                      ps_blob->GetBufferSize(), nullptr,
                                      &ps_))) {
      return false;
    }

    D3D11_BUFFER_DESC cb_desc{};
    cb_desc.ByteWidth = sizeof(HdrShaderParams);
    cb_desc.Usage = D3D11_USAGE_DEFAULT;
    cb_desc.BindFlags = D3D11_BIND_CONSTANT_BUFFER;
    if (FAILED(dev->CreateBuffer(&cb_desc, nullptr, &cbuffer_))) {
      return false;
    }

    D3D11_SAMPLER_DESC samp_desc{};
    samp_desc.Filter = D3D11_FILTER_MIN_MAG_MIP_LINEAR;
    samp_desc.AddressU = D3D11_TEXTURE_ADDRESS_CLAMP;
    samp_desc.AddressV = D3D11_TEXTURE_ADDRESS_CLAMP;
    samp_desc.AddressW = D3D11_TEXTURE_ADDRESS_CLAMP;
    samp_desc.MaxLOD = D3D11_FLOAT32_MAX;
    if (FAILED(dev->CreateSamplerState(&samp_desc, &sampler_))) {
      return false;
    }

    D3D11_RASTERIZER_DESC rs_desc{};
    rs_desc.FillMode = D3D11_FILL_SOLID;
    rs_desc.CullMode = D3D11_CULL_NONE;
    rs_desc.DepthClipEnable = FALSE;
    rs_desc.ScissorEnable = TRUE;
    if (FAILED(dev->CreateRasterizerState(&rs_desc, &rs_state_))) {
      return false;
    }
    return true;
  }

  bool EnsurePipeline(IDXGIAdapter* adapter,
                      const LUID& adapter_luid,
                      UINT width,
                      UINT height,
                      bool hdr_stream_active,
                      bool prefer_10bit_sdr,
                      uint32_t max_cll,
                      uint32_t max_fall) {
    if (!underlay_hwnd_ || !IsWindow(underlay_hwnd_)) {
      return false;
    }

    RefreshMonitorPropsCached();
    if (!cached_monitor_has_hw_output_) {
      if (!logged_sw_display_skip_) {
        logged_sw_display_skip_ = true;
        char buf[192];
        std::snprintf(
            buf, sizeof(buf),
            "[SolunarDirectDComp] skip: monitor on software/basic display driver (vendor=0x%04x device=0x%04x)",
            cached_monitor_vendor_id_, cached_monitor_device_id_);
        EmitDirectLog(buf);
      }
      if (swap_chain_) {
        ResetSwapChain();
      }
      return false;
    }

    if (!has_adapter_luid_ || !SameLuid(adapter_luid_, adapter_luid)) {
      sdr10_swapchain_unsupported_ = false;
    }
    const bool hdr_out = cached_monitor_hdr_ && hdr_stream_active;
    const bool want_sdr10 = !hdr_out && prefer_10bit_sdr && !sdr10_swapchain_unsupported_;
    const bool want_10bit = hdr_out || want_sdr10;
    if (device_ && has_adapter_luid_ && SameLuid(adapter_luid_, adapter_luid) &&
        swap_chain_ && output_is_hdr_ == hdr_out && output_is_10bit_ == want_10bit) {
      if (sc_width_ == width && sc_height_ == height) {
        return true;
      }
      // Fast in-place resize without tearing down D3D11Device / DComp / shaders.
      if (context_) {
        context_->OMSetRenderTargets(0, nullptr, nullptr);
        context_->Flush();
      }
      if (SUCCEEDED(swap_chain_->ResizeBuffers(0, width, height,
                                               DXGI_FORMAT_UNKNOWN, 0u))) {
        sc_width_ = width;
        sc_height_ = height;
        if (dcomp_device_) {
          dcomp_device_->Commit();
        }
        return true;
      }
    }

    ResetSwapChain();

    constexpr UINT kCreateFlags = D3D11_CREATE_DEVICE_BGRA_SUPPORT;
    const D3D_FEATURE_LEVEL feature_levels[] = {
        D3D_FEATURE_LEVEL_11_1,
        D3D_FEATURE_LEVEL_11_0,
    };
    D3D_FEATURE_LEVEL obtained_level = D3D_FEATURE_LEVEL_11_0;
    HRESULT hr = D3D11CreateDevice(
        adapter,
        adapter ? D3D_DRIVER_TYPE_UNKNOWN : D3D_DRIVER_TYPE_HARDWARE,
        nullptr, kCreateFlags, feature_levels, ARRAYSIZE(feature_levels),
        D3D11_SDK_VERSION, &device_, &obtained_level, &context_);
    if (FAILED(hr) || !device_ || !context_) {
      ResetSwapChain();
      return false;
    }
    adapter_luid_ = adapter_luid;
    has_adapter_luid_ = true;
    device_.As(&device5_);
    context_.As(&context4_);

    ComPtr<IDXGIDevice> dxgi_dev;
    if (FAILED(device_.As(&dxgi_dev)) || !dxgi_dev) {
      ResetSwapChain();
      return false;
    }
    if (!EnsureShaders(device_.Get())) {
      ResetSwapChain();
      return false;
    }

    ComPtr<IDXGIAdapter> dev_adapter;
    if (FAILED(dxgi_dev->GetAdapter(&dev_adapter)) || !dev_adapter) {
      ResetSwapChain();
      return false;
    }
    ComPtr<IDXGIFactory2> factory2;
    if (FAILED(dev_adapter->GetParent(IID_PPV_ARGS(&factory2))) || !factory2) {
      ResetSwapChain();
      return false;
    }

    DXGI_SWAP_CHAIN_DESC1 sc_desc{};
    sc_desc.Width = width;
    sc_desc.Height = height;
    sc_desc.Format = want_10bit ? DXGI_FORMAT_R10G10B10A2_UNORM
                                : DXGI_FORMAT_B8G8R8A8_UNORM;
    sc_desc.Stereo = FALSE;
    sc_desc.SampleDesc.Count = 1;
    sc_desc.SampleDesc.Quality = 0;
    sc_desc.BufferUsage = DXGI_USAGE_RENDER_TARGET_OUTPUT;
    sc_desc.BufferCount = 3;
    sc_desc.Scaling = DXGI_SCALING_STRETCH;
    sc_desc.SwapEffect = DXGI_SWAP_EFFECT_FLIP_DISCARD;
    sc_desc.AlphaMode = DXGI_ALPHA_MODE_IGNORE;
    sc_desc.Flags = 0u;

    bool actual_10bit = want_10bit;
    ComPtr<IDXGISwapChain1> sc1;
    hr = factory2->CreateSwapChainForComposition(device_.Get(), &sc_desc,
                                                 nullptr, &sc1);
    if ((FAILED(hr) || !sc1) && want_sdr10) {
      // Safe fallback to 8-bit BGRA if driver/MPO rejects SDR R10G10B10A2_UNORM.
      sdr10_swapchain_unsupported_ = true;
      actual_10bit = false;
      sc_desc.Format = DXGI_FORMAT_B8G8R8A8_UNORM;
      EmitDirectLog("[SolunarDirectDComp] SDR 10-bit SwapChain unsupported, falling back to B8G8R8A8_UNORM");
      hr = factory2->CreateSwapChainForComposition(device_.Get(), &sc_desc,
                                                   nullptr, &sc1);
    }
    if (FAILED(hr) || !sc1) {
      ResetSwapChain();
      return false;
    }

    if (FAILED(sc1.As(&swap_chain_)) || !swap_chain_) {
      ResetSwapChain();
      return false;
    }

    output_is_hdr_ = hdr_out;
    output_is_10bit_ = actual_10bit;
    if (output_is_hdr_) {
      swap_chain_->SetColorSpace1(DXGI_COLOR_SPACE_RGB_FULL_G2084_NONE_P2020);
      ApplyHdrMetaData(max_cll, max_fall);
    } else if (output_is_10bit_) {
      swap_chain_->SetColorSpace1(DXGI_COLOR_SPACE_RGB_FULL_G22_NONE_P709);
    }

    if (FAILED(DCompositionCreateDevice(dxgi_dev.Get(),
                                        IID_PPV_ARGS(&dcomp_device_))) ||
        !dcomp_device_) {
      ResetSwapChain();
      return false;
    }
    if (FAILED(dcomp_device_->CreateTargetForHwnd(underlay_hwnd_, FALSE,
                                                  &dcomp_target_)) ||
        !dcomp_target_) {
      ResetSwapChain();
      return false;
    }
    if (FAILED(dcomp_device_->CreateVisual(&dcomp_visual_)) || !dcomp_visual_) {
      ResetSwapChain();
      return false;
    }
    if (FAILED(dcomp_visual_->SetContent(swap_chain_.Get()))) {
      ResetSwapChain();
      return false;
    }

    sc_width_ = width;
    sc_height_ = height;
    visual_attached_ = false;
    return true;
  }

  bool AttachVisualOnly() {
    if (!visual_attached_ && dcomp_target_ && dcomp_visual_ && dcomp_device_) {
      dcomp_target_->SetRoot(dcomp_visual_.Get());
      dcomp_device_->Commit();
      visual_attached_ = true;
      char buf[192];
      std::snprintf(
          buf, sizeof(buf),
          "[SolunarDirectDComp] active=1 hwnd=%p pieces=%zu size=%ux%u hdr=%d",
          static_cast<void*>(hwnd_), pieces_.size(), sc_width_, sc_height_,
          output_is_hdr_ ? 1 : 0);
      EmitDirectLog(buf);
      return true;
    }
    return false;
  }

  bool DetachVisualOnly() {
    if (visual_attached_ && dcomp_target_ && dcomp_device_) {
      dcomp_target_->SetRoot(nullptr);
      dcomp_device_->Commit();
      visual_attached_ = false;
      char buf[128];
      std::snprintf(buf, sizeof(buf),
                    "[SolunarDirectDComp] active=0 hwnd=%p",
                    static_cast<void*>(hwnd_));
      EmitDirectLog(buf);
      return true;
    }
    return false;
  }

  HWND hwnd_ = nullptr;
  HWND underlay_hwnd_ = nullptr;
  RECT last_screen_rect_{};
  bool active_ = false;
  float sharpness_ = 0.0f;
  std::vector<SolunarWinDirectPiece> pieces_;

  HMONITOR cached_monitor_ = nullptr;
  ULONGLONG last_monitor_query_ms_ = 0;
  ULONGLONG last_timing_log_ms_ = 0;
  bool cached_monitor_has_hw_output_ = true;
  bool cached_monitor_hdr_ = false;
  bool logged_sw_display_skip_ = false;
  UINT cached_monitor_vendor_id_ = 0;
  UINT cached_monitor_device_id_ = 0;
  float sdr_white_nits_ = 203.0f;

  ComPtr<ID3D11Device> device_;
  ComPtr<ID3D11DeviceContext> context_;
  ComPtr<ID3D11Device5> device5_;
  ComPtr<ID3D11DeviceContext4> context4_;
  LUID adapter_luid_{};
  bool has_adapter_luid_ = false;
  std::unordered_map<HANDLE, CachedSharedTexture> shared_cache_;
  std::unordered_map<uint64_t, ComPtr<ID3D11Fence>> opened_fences_;
  ComPtr<ID3D11VertexShader> vs_;
  ComPtr<ID3D11PixelShader> ps_;
  ComPtr<ID3D11Buffer> cbuffer_;
  ComPtr<ID3D11SamplerState> sampler_;
  ComPtr<ID3D11RasterizerState> rs_state_;
  ComPtr<IDXGISwapChain4> swap_chain_;
  ComPtr<IDCompositionDevice> dcomp_device_;
  ComPtr<IDCompositionTarget> dcomp_target_;
  ComPtr<IDCompositionVisual> dcomp_visual_;
  UINT sc_width_ = 0;
  UINT sc_height_ = 0;
  bool output_is_hdr_ = false;
  bool output_is_10bit_ = false;
  bool sdr10_swapchain_unsupported_ = false;
  bool dirty_ = false;
  bool visual_attached_ = false;
  bool hwnd_transparent_applied_ = false;
  bool last_zoomed_ = false;
  LONG_PTR last_style_ = 0;
  bool pending_post_zoom_sync_ = false;
};

class SolunarWinDirectManager {
 public:
  static SolunarWinDirectManager& Instance() {
    static SolunarWinDirectManager instance;
    return instance;
  }

  void SetHdrMetadata(bool active, uint32_t max_cll, uint32_t max_fall) {
    std::lock_guard<std::mutex> lock(mutex_);
    const bool changed = (hdr_active_ != active) || (max_cll_ != max_cll) ||
                         (max_fall_ != max_fall);
    hdr_active_ = active;
    max_cll_ = max_cll > 0 ? max_cll : 1000;
    max_fall_ = max_fall > 0 ? max_fall : 400;
    if (changed) {
      for (auto& kv : presenters_) {
        if (kv.second) {
          kv.second->ApplyHdrMetaData(max_cll_, max_fall_);
        }
      }
    }
  }

  void RegisterTexture(int64_t texture_id, void* output_ptr) {
    if (texture_id < 0 || !output_ptr) return;
    std::lock_guard<std::mutex> lock(mutex_);
    tex_to_output_[texture_id] = output_ptr;
  }

  void UnregisterTexture(int64_t texture_id) {
    std::lock_guard<std::mutex> lock(mutex_);
    tex_to_output_.erase(texture_id);
  }

  void UnregisterOutput(void* output_ptr) {
    if (!output_ptr) return;
    std::lock_guard<std::mutex> lock(mutex_);
    output_textures_.erase(output_ptr);
    for (auto it = tex_to_output_.begin(); it != tex_to_output_.end();) {
      if (it->second == output_ptr) {
        it = tex_to_output_.erase(it);
      } else {
        ++it;
      }
    }
  }

  // Always called on the UI thread.
  int SetPieces(HWND hwnd,
                const SolunarWinDirectPiece* pieces,
                int count,
                float sharpness) {
    if (!hwnd || !IsWindow(hwnd)) return 0;

    // If the target monitor has no hardware DXGI output (e.g. Microsoft Basic
    // Display Driver 1414:008D when a MUX-wired dGPU is disabled), hardware
    // DirectComposition underlay scanout is unavailable and WCA_ACCENT_POLICY
    // forces software DWM into a ~500ms/frame stall. Cleanly decline DirectDComp
    // so Flutter renders normally at full framerate; real AMD / NVIDIA / Intel
    // (including headless Intel + Virtual Display Adapter) all expose hardware
    // DXGI outputs and stay on DirectDComp.
    bool target_has_hw_output = true;
    if (pieces && count > 0) {
      const MonitorDxgiInfo minfo = QueryMonitorDxgiInfoForHwnd(hwnd);
      target_has_hw_output = minfo.has_hw_output;
      if (!target_has_hw_output) {
        static std::atomic<ULONGLONG> last_skip_log_ms{0};
        const ULONGLONG now_ms = GetTickCount64();
        ULONGLONG prev_ms = last_skip_log_ms.load(std::memory_order_relaxed);
        if (now_ms - prev_ms >= 5000ULL &&
            last_skip_log_ms.compare_exchange_strong(prev_ms, now_ms)) {
          char buf[192];
          std::snprintf(
              buf, sizeof(buf),
              "[SolunarDirectDComp] skip: monitor on software/basic display driver (vendor=0x%04x device=0x%04x)",
              minfo.adapter_vendor_id, minfo.adapter_device_id);
          EmitDirectLog(buf);
        }
      }
    }

    // 1. Check if we need to create the underlay HWND OUTSIDE mutex_ so
    // CreateWindowExW cannot deadlock on WM_ACTIVATE / WM_WINDOWPOSCHANGED.
    bool need_underlay = false;
    if (pieces && count > 0 && target_has_hw_output) {
      std::lock_guard<std::mutex> lock(mutex_);
      auto it = presenters_.find(hwnd);
      need_underlay = (it == presenters_.end() || !it->second ||
                       !it->second->has_underlay());
    }
    HWND created_underlay = nullptr;
    if (need_underlay) {
      created_underlay = CreateUnderlayWindowForHost(hwnd);
      if (!created_underlay) {
        return 0;
      }
    }

    std::vector<Win32SyncAction> sync_actions;
    int result_ok = 0;
    bool post_deferred_sync = false;
    {
      std::lock_guard<std::mutex> lock(mutex_);
      PruneDeadWindowsLocked(sync_actions);
      if (!pieces || count <= 0 || !target_has_hw_output) {
        auto it = presenters_.find(hwnd);
        if (it != presenters_.end() && it->second) {
          it->second->Clear();
          sync_actions.push_back(it->second->BuildSyncAction(false));
        }
        result_ok = 0;
      } else {
        auto& presenter = presenters_[hwnd];
        if (!presenter) {
          presenter = std::make_unique<HwndDirectPresenter>(hwnd);
        }
        if (created_underlay) {
          if (presenter->has_underlay()) {
            Win32SyncAction discard{};
            discard.underlay_hwnd = created_underlay;
            discard.destroy_underlay = true;
            sync_actions.push_back(discard);
          } else {
            presenter->SetUnderlayHwnd(created_underlay);
          }
          created_underlay = nullptr;
        }
        presenter->SetPieces(pieces, count, sharpness);
        if (presenter->active()) {
          bool need_sync = false;
          presenter->RenderAndPresent(tex_to_output_, output_textures_,
                                      hdr_active_, max_cll_, max_fall_,
                                      global_sharpness_, &need_sync);
          if (presenter->visual_attached()) {
            sync_actions.push_back(presenter->BuildSyncAction(false));
            result_ok = 1;
            if (need_sync) {
              post_deferred_sync = true;
            }
          } else {
            presenter->Clear();
            sync_actions.push_back(presenter->BuildSyncAction(false));
            result_ok = 0;
          }
        }
      }
    }

    if (created_underlay) {
      Win32SyncAction discard{};
      discard.underlay_hwnd = created_underlay;
      discard.destroy_underlay = true;
      sync_actions.push_back(discard);
    }

    // 2. Apply Win32 Z-order, visibility, and DWM transparency OUTSIDE mutex_.
    for (const auto& act : sync_actions) {
      ExecuteWin32SyncOnUiThread(act);
    }
    if (post_deferred_sync && IsWindow(hwnd)) {
      PostMessageW(hwnd, SOLUNAR_WM_DIRECT_SYNC, 0, 0);
    }
    return result_ok;
  }

  // Always called on the UI thread.
  void ClearHwnd(HWND hwnd) {
    if (!hwnd) return;
    Win32SyncAction act{};
    bool has_act = false;
    {
      std::lock_guard<std::mutex> lock(mutex_);
      auto it = presenters_.find(hwnd);
      if (it != presenters_.end()) {
        if (it->second) {
          it->second->Clear();
          act = it->second->BuildSyncAction(/*destroy_underlay=*/true);
          has_act = true;
        }
        presenters_.erase(it);
      }
    }
    if (has_act) {
      ExecuteWin32SyncOnUiThread(act);
    }
  }

  // Always called on the UI thread (from WM_WINDOWPOSCHANGED / SOLUNAR_WM_DIRECT_SYNC).
  void SyncWindowPos(HWND hwnd) {
    if (!hwnd) return;
    Win32SyncAction act{};
    bool has_act = false;
    bool need_deferred_sync = false;
    {
      std::lock_guard<std::mutex> lock(mutex_);
      auto it = presenters_.find(hwnd);
      if (it != presenters_.end() && it->second) {
        bool zoomed_changed = false;
        bool size_changed = false;
        act = it->second->BuildSyncAction(false, &zoomed_changed, &size_changed);
        has_act = true;
        if (it->second->active() && (zoomed_changed || size_changed)) {
          bool need_sync = false;
          it->second->RenderAndPresent(tex_to_output_, output_textures_,
                                       hdr_active_, max_cll_, max_fall_,
                                       global_sharpness_, &need_sync);
          if (zoomed_changed || size_changed || need_sync) {
            need_deferred_sync = true;
          }
        }
      }
    }
    if (has_act) {
      ExecuteWin32SyncOnUiThread(act);
    }
    if (need_deferred_sync && IsWindow(hwnd)) {
      // Schedule one post-transition sync after DWM settles maximize/restore.
      PostMessageW(hwnd, SOLUNAR_WM_DIRECT_SYNC, 0, 0);
    }
  }

  void SetSharpness(float sharpness) {
    std::vector<HWND> notify_hwnds;
    {
      std::lock_guard<std::mutex> lock(mutex_);
      global_sharpness_ = (std::clamp)(sharpness, 0.0f, 1.0f);
      for (auto& kv : presenters_) {
        if (kv.second && kv.second->active()) {
          kv.second->SetSharpness(global_sharpness_);
          bool need_sync = false;
          kv.second->RenderAndPresent(tex_to_output_, output_textures_,
                                      hdr_active_, max_cll_, max_fall_,
                                      global_sharpness_, &need_sync);
          if (need_sync) {
            notify_hwnds.push_back(kv.first);
          }
        }
      }
    }
    for (HWND h : notify_hwnds) {
      if (h && IsWindow(h)) {
        PostMessageW(h, SOLUNAR_WM_DIRECT_SYNC, 0, 0);
      }
    }
  }

  bool HasActiveTargetForOutput(void* output_ptr) {
    if (!output_ptr) return false;
    std::lock_guard<std::mutex> lock(mutex_);
    if (presenters_.empty()) return false;
    for (const auto& kv : presenters_) {
      HwndDirectPresenter* p = kv.second.get();
      if (!p || !p->active() || !p->has_underlay()) continue;
      for (const auto& piece : p->pieces()) {
        auto oit = tex_to_output_.find(piece.texture_id);
        if (oit != tex_to_output_.end() && oit->second == output_ptr) {
          return true;
        }
      }
    }
    return false;
  }

  // Caches the latest decoded texture for output_ptr and marks every active
  // fullscreen HWND referencing it as dirty without presenting yet.
  int UpdateTexture(void* output_ptr,
                    ID3D11Texture2D* src_tex,
                    HANDLE fence_handle = nullptr,
                    uint64_t fence_id = 0,
                    uint64_t fence_value = 0) {
    if (!output_ptr || !src_tex) return 0;
    std::lock_guard<std::mutex> lock(mutex_);
    OutputTextureEntry entry{};
    entry.texture = src_tex;
    entry.fence_handle = fence_handle;
    entry.fence_id = fence_id;
    entry.fence_value = fence_value;
    output_textures_[output_ptr] = std::move(entry);
    if (presenters_.empty()) {
      return 0;
    }
    bool any_active_match = false;
    for (auto& kv : presenters_) {
      HwndDirectPresenter* p = kv.second.get();
      if (!p || !p->active() || !p->has_underlay()) continue;
      for (const auto& piece : p->pieces()) {
        auto oit = tex_to_output_.find(piece.texture_id);
        if (oit != tex_to_output_.end() && oit->second == output_ptr) {
          p->MarkDirty();
          any_active_match = true;
          break;
        }
      }
    }
    return any_active_match ? 1 : 0;
  }

  // Composites and presents each dirty fullscreen HWND exactly once.
  void PresentDirty(float sharpness) {
    std::vector<HWND> notify_hwnds;
    {
      std::lock_guard<std::mutex> lock(mutex_);
      for (auto& kv : presenters_) {
        HwndDirectPresenter* p = kv.second.get();
        if (!p || !p->active() || !p->TakeDirty()) continue;
        bool need_sync = false;
        p->RenderAndPresent(tex_to_output_, output_textures_, hdr_active_,
                            max_cll_, max_fall_, sharpness, &need_sync);
        if (need_sync) {
          notify_hwnds.push_back(kv.first);
        }
      }
    }
    for (HWND h : notify_hwnds) {
      if (h && IsWindow(h)) {
        PostMessageW(h, SOLUNAR_WM_DIRECT_SYNC, 0, 0);
      }
    }
  }

  // Called on the VSync WorkerLoop / decode thread. Never calls synchronous
  // Win32 HWND/DWM APIs; posts SOLUNAR_WM_DIRECT_SYNC after unlocking mutex_.
  int SubmitFrame(void* output_ptr,
                  ID3D11Texture2D* src_tex,
                  float sharpness,
                  HANDLE fence_handle = nullptr,
                  uint64_t fence_id = 0,
                  uint64_t fence_value = 0) {
    if (!output_ptr || !src_tex) return 0;
    std::vector<HWND> notify_hwnds;
    bool any_active_match = false;
    bool any_presented = false;
    {
      std::lock_guard<std::mutex> lock(mutex_);
      OutputTextureEntry entry{};
      entry.texture = src_tex;
      entry.fence_handle = fence_handle;
      entry.fence_id = fence_id;
      entry.fence_value = fence_value;
      output_textures_[output_ptr] = std::move(entry);
      if (presenters_.empty()) {
        return 0;
      }

      for (auto& kv : presenters_) {
        HwndDirectPresenter* p = kv.second.get();
        if (!p || !p->active()) continue;
        bool uses_output = false;
        for (const auto& piece : p->pieces()) {
          auto oit = tex_to_output_.find(piece.texture_id);
          if (oit != tex_to_output_.end() && oit->second == output_ptr) {
            uses_output = true;
            break;
          }
        }
        if (!uses_output) continue;
        any_active_match = true;
        p->TakeDirty();
        bool need_sync = false;
        if (p->RenderAndPresent(tex_to_output_, output_textures_, hdr_active_,
                                max_cll_, max_fall_, sharpness, &need_sync)) {
          any_presented = true;
        }
        if (need_sync) {
          notify_hwnds.push_back(kv.first);
        }
      }
    }

    for (HWND h : notify_hwnds) {
      if (h && IsWindow(h)) {
        PostMessageW(h, SOLUNAR_WM_DIRECT_SYNC, 0, 0);
      }
    }
    return (any_active_match && any_presented) ? 1 : 0;
  }

  bool IsActiveForHwnd(HWND hwnd) {
    if (!hwnd) return false;
    std::lock_guard<std::mutex> lock(mutex_);
    auto it = presenters_.find(hwnd);
    return it != presenters_.end() && it->second && it->second->active() &&
           it->second->visual_attached();
  }

  bool IsStreamActive() {
    std::lock_guard<std::mutex> lock(mutex_);
    return hdr_active_;
  }

  void Shutdown() {
    std::vector<Win32SyncAction> sync_actions;
    {
      std::lock_guard<std::mutex> lock(mutex_);
      for (auto& kv : presenters_) {
        if (kv.second) {
          kv.second->ResetSwapChain();
          sync_actions.push_back(
              kv.second->BuildSyncAction(/*destroy_underlay=*/true));
        }
      }
      presenters_.clear();
      output_textures_.clear();
      tex_to_output_.clear();
      hdr_active_ = false;
    }
    for (const auto& act : sync_actions) {
      ExecuteWin32SyncOnUiThread(act);
    }
  }

 private:
  SolunarWinDirectManager() = default;
  ~SolunarWinDirectManager() { Shutdown(); }

  void PruneDeadWindowsLocked(std::vector<Win32SyncAction>& out_actions) {
    for (auto it = presenters_.begin(); it != presenters_.end();) {
      if (!it->first || !IsWindow(it->first)) {
        if (it->second) {
          it->second->ResetSwapChain();
          out_actions.push_back(
              it->second->BuildSyncAction(/*destroy_underlay=*/true));
        }
        it = presenters_.erase(it);
      } else {
        ++it;
      }
    }
  }

  std::mutex mutex_;
  bool hdr_active_ = false;
  uint32_t max_cll_ = 1000;
  uint32_t max_fall_ = 400;
  float global_sharpness_ = 0.0f;

  std::unordered_map<int64_t, void*> tex_to_output_;
  std::unordered_map<void*, OutputTextureEntry> output_textures_;
  std::unordered_map<HWND, std::unique_ptr<HwndDirectPresenter>> presenters_;
};

}  // namespace

extern "C" __declspec(dllexport) void SolunarWinSetHdrMetadata(
    int active,
    uint32_t max_cll,
    uint32_t max_fall) {
  SolunarWinDirectManager::Instance().SetHdrMetadata(active != 0, max_cll,
                                                     max_fall);
}

extern "C" __declspec(dllexport) void SolunarWinHdrSetTargetWindow(void*) {}

extern "C" __declspec(dllexport) void SolunarWinHdrSetFullscreen(int) {}

extern "C" __declspec(dllexport) void SolunarWinDirectRegisterTexture(
    int64_t texture_id,
    void* output_ptr) {
  SolunarWinDirectManager::Instance().RegisterTexture(texture_id, output_ptr);
}

extern "C" __declspec(dllexport) void SolunarWinDirectUnregisterTexture(
    int64_t texture_id) {
  SolunarWinDirectManager::Instance().UnregisterTexture(texture_id);
}

extern "C" __declspec(dllexport) void SolunarWinDirectUnregisterOutput(
    void* output_ptr) {
  SolunarWinDirectManager::Instance().UnregisterOutput(output_ptr);
}

extern "C" __declspec(dllexport) int SolunarWinDirectSetPieces(
    void* hwnd,
    const SolunarWinDirectPiece* pieces,
    int count,
    float sharpness) {
  return SolunarWinDirectManager::Instance().SetPieces(
      static_cast<HWND>(hwnd), pieces, count, sharpness);
}

extern "C" __declspec(dllexport) void SolunarWinDirectClearHwnd(void* hwnd) {
  SolunarWinDirectManager::Instance().ClearHwnd(static_cast<HWND>(hwnd));
}

extern "C" __declspec(dllexport) void SolunarWinDirectSyncWindowPos(
    void* hwnd) {
  SolunarWinDirectManager::Instance().SyncWindowPos(static_cast<HWND>(hwnd));
}

extern "C" __declspec(dllexport) void SolunarWinDirectSetSharpness(
    float sharpness) {
  SolunarWinDirectManager::Instance().SetSharpness(sharpness);
}

extern "C" __declspec(dllexport) int SolunarWinDirectHasActiveTargetForOutput(
    void* output_ptr) {
  return SolunarWinDirectManager::Instance().HasActiveTargetForOutput(
             output_ptr)
             ? 1
             : 0;
}

extern "C" __declspec(dllexport) int SolunarWinDirectSubmitFrame(
    void* output_ptr,
    void* d3d11_tex,
    float sharpness) {
  return SolunarWinDirectManager::Instance().SubmitFrame(
      output_ptr, static_cast<ID3D11Texture2D*>(d3d11_tex), sharpness);
}

extern "C" __declspec(dllexport) int SolunarWinDirectSubmitFrameEx(
    void* output_ptr,
    void* d3d11_tex,
    void* fence_handle,
    uint64_t fence_id,
    uint64_t fence_value,
    float sharpness) {
  return SolunarWinDirectManager::Instance().SubmitFrame(
      output_ptr, static_cast<ID3D11Texture2D*>(d3d11_tex), sharpness,
      static_cast<HANDLE>(fence_handle), fence_id, fence_value);
}

extern "C" __declspec(dllexport) int SolunarWinDirectUpdateTexture(
    void* output_ptr,
    void* d3d11_tex) {
  return SolunarWinDirectManager::Instance().UpdateTexture(
      output_ptr, static_cast<ID3D11Texture2D*>(d3d11_tex));
}

extern "C" __declspec(dllexport) int SolunarWinDirectUpdateTextureEx(
    void* output_ptr,
    void* d3d11_tex,
    void* fence_handle,
    uint64_t fence_id,
    uint64_t fence_value) {
  return SolunarWinDirectManager::Instance().UpdateTexture(
      output_ptr, static_cast<ID3D11Texture2D*>(d3d11_tex),
      static_cast<HANDLE>(fence_handle), fence_id, fence_value);
}

extern "C" __declspec(dllexport) void SolunarWinDirectPresentDirty(
    float sharpness) {
  SolunarWinDirectManager::Instance().PresentDirty(sharpness);
}

extern "C" __declspec(dllexport) int SolunarWinHdrTryPresent(void*, float) {
  return 0;
}

extern "C" __declspec(dllexport) int SolunarWinHdrIsActiveForHwnd(void* hwnd) {
  return SolunarWinDirectManager::Instance().IsActiveForHwnd(
             static_cast<HWND>(hwnd))
             ? 1
             : 0;
}

extern "C" __declspec(dllexport) int SolunarWinHdrIsStreamActive() {
  return SolunarWinDirectManager::Instance().IsStreamActive() ? 1 : 0;
}

extern "C" __declspec(dllexport) void SolunarWinHdrShutdown() {
  SolunarWinDirectManager::Instance().Shutdown();
}
