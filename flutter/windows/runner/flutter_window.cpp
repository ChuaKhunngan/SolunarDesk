#include "flutter_window.h"

#include <desktop_multi_window/desktop_multi_window_plugin.h>
#include <texture_rgba_renderer/texture_rgba_renderer_plugin_c_api.h>
#include <flutter_gpu_texture_renderer/flutter_gpu_texture_renderer_plugin_c_api.h>

#include "flutter/generated_plugin_registrant.h"

#include <flutter/event_channel.h>
#include <flutter/event_sink.h>
#include <flutter/event_stream_handler_functions.h>
#include <flutter/method_channel.h>
#include <flutter/standard_method_codec.h>

#include <windows.h>
#include <dwmapi.h>

#include <algorithm>
#include <cmath>
#include <memory>
#include <optional>
#include <string>
#include <vector>

#include "solunar_win_hdr_direct.h"
#include "solunar_win_pacer.h"
#include "win32_desktop.h"

namespace {

// If the window is resized between the creation of the Flutter surface and the
// present of the first frame - which is what the PowerToys FancyZones option
// "Move newly created windows to their last known zone" does - the embedder's
// resize synchronization enters kResizeStarted and from then on only presents
// frames that match the new size. A frame already generated for the old size
// is rejected, nothing schedules a matching one, and the window stays white
// until a real resize re-enters OnWindowSizeChanged, which resets the resize
// target and resends the window metrics. That is why minimize/restore heals
// it; ForceChildRefresh() below does the same programmatically.
// https://github.com/rustdesk/rustdesk/issues/6756
// https://github.com/flutter/flutter/issues/159630
//
// The timer below drives that recovery. Two subtleties, verified against the
// embedder sources (identical in 3.24.5 and 3.44.0):
// - FlutterViewController::ForceRedraw() only schedules a frame when NO resize
//   is pending (resize_status_ == kDone), so it cannot heal the wedge above.
//   It is kept as a cheap first kick for the case it was designed for: a
//   window created hidden and shown later, with nothing scheduling a frame.
// - The SetNextFrameCallback used to detect the first frame fires when a frame
//   is GENERATED (raster thread), even if the resize gate then rejects its
//   present. So it must not be the only stop condition: one final
//   ForceChildRefresh() is issued to guarantee a present at the current size.
//   Note this premise is not load-bearing, and the redundancy is deliberate:
//   if the callback in fact only fired on a successful present, then
//   first_frame_rendered_ would stay false and the timer below would keep
//   nudging until it healed.
// This also relies on HandleTopLevelWindowProc not consuming WM_TIMER (no
// plugin registers a delegate for it today).
constexpr UINT_PTR kForceRedrawTimerId = 0xFB15;
constexpr UINT kForceRedrawIntervalMs = 200;
// Give up eventually (with a log), so a genuinely stuck engine doesn't keep a
// timer alive forever. 25 * 200ms covers slow starts comfortably.
constexpr UINT kForceRedrawMaxTries = 25;
// The first ticks use the cheap ForceRedraw(); later ticks use
// ForceChildRefresh(), which may block the platform thread for up to 2x100ms
// per call (each nudge re-enters the 100ms resize wait).
constexpr UINT kForceRedrawCheapTries = 2;

// A nonzero intermediate width can time out before Flutter resizes its surface.
// Restoring the old width then leaves that intermediate resize pending. Zero
// width resends metrics without creating a new resize target, as in the plugin.
void ForceChildRefresh(HWND child) {
  if (!child) {
    return;
  }
  // FancyZones can queue a hide before the Flutter view is reparented.
  if ((GetWindowLongPtr(child, GWL_STYLE) & WS_VISIBLE) == 0) {
    ShowWindow(child, SW_SHOWNA);
  }
  RECT rect;
  GetWindowRect(child, &rect);
  LONG width = rect.right - rect.left;
  LONG height = rect.bottom - rect.top;
  SetWindowPos(child, nullptr, 0, 0, 0, height,
               SWP_NOZORDER | SWP_NOOWNERZORDER | SWP_NOMOVE | SWP_FRAMECHANGED);
  SetWindowPos(child, nullptr, 0, 0, width, height,
               SWP_NOZORDER | SWP_NOOWNERZORDER | SWP_NOMOVE | SWP_FRAMECHANGED);
}

#ifndef DWMWA_WINDOW_CORNER_PREFERENCE
#define DWMWA_WINDOW_CORNER_PREFERENCE 33
#endif
#ifndef DWMWCP_DEFAULT
#define DWMWCP_DEFAULT 0
#endif
#ifndef DWMWCP_DONOTROUND
#define DWMWCP_DONOTROUND 1
#endif
#ifndef DWMWA_BORDER_COLOR
#define DWMWA_BORDER_COLOR 34
#endif
#ifndef DWMWA_COLOR_NONE
#define DWMWA_COLOR_NONE 0xFFFFFFFE
#endif
#ifndef DWMWA_COLOR_DEFAULT
#define DWMWA_COLOR_DEFAULT 0xFFFFFFFF
#endif

struct SolunarAccentPolicy {
  int AccentState;
  int AccentFlags;
  int GradientColor;
  int AnimationId;
};

struct SolunarWindowCompositionAttribData {
  int Attrib;
  void* pvData;
  size_t cbData;
};

using SetWindowCompositionAttributeFn =
    BOOL(WINAPI*)(HWND, SolunarWindowCompositionAttribData*);

void ApplyTransparentAccent(HWND hwnd, bool enabled) {
  if (!hwnd) return;
  static SetWindowCompositionAttributeFn set_wca =
      reinterpret_cast<SetWindowCompositionAttributeFn>(
          GetProcAddress(GetModuleHandleW(L"user32.dll"),
                         "SetWindowCompositionAttribute"));
  if (!set_wca) return;
  SolunarAccentPolicy policy{};
  // 2 = ACCENT_ENABLE_TRANSPARENTGRADIENT, 0 = ACCENT_DISABLED.
  // AccentFlags MUST be 2 (use GradientColor); with 0, DWM ignores
  // GradientColor and tints the entire window with the Windows accent color.
  policy.AccentState = enabled ? 2 : 0;
  policy.AccentFlags = enabled ? 2 : 0;
  policy.GradientColor = 0x00000000;
  policy.AnimationId = 0;
  SolunarWindowCompositionAttribData data{};
  data.Attrib = 19;  // WCA_ACCENT_POLICY
  data.pvData = &policy;
  data.cbData = sizeof(policy);
  set_wca(hwnd, &data);
}

using GetDpiForWindowFn = UINT(WINAPI*)(HWND);

UINT GetEffectiveDpi(HWND hwnd, HMONITOR monitor) {
  if (hwnd) {
    static GetDpiForWindowFn get_dpi_for_window =
        reinterpret_cast<GetDpiForWindowFn>(
            GetProcAddress(GetModuleHandleW(L"user32.dll"),
                           "GetDpiForWindow"));
    if (get_dpi_for_window) {
      UINT dpi = get_dpi_for_window(hwnd);
      if (dpi > 0) {
        return dpi;
      }
    }
  }
  if (monitor) {
    UINT dpi = FlutterDesktopGetDpiForMonitor(monitor);
    if (dpi > 0) {
      return dpi;
    }
  }
  return 96;
}

void ApplyCmTransparentFrame(HWND hwnd) {
  if (!hwnd) return;
  DWORD corner = DWMWCP_DONOTROUND;
  DwmSetWindowAttribute(hwnd, DWMWA_WINDOW_CORNER_PREFERENCE, &corner,
                        sizeof(corner));
  COLORREF border_none = DWMWA_COLOR_NONE;
  DwmSetWindowAttribute(hwnd, DWMWA_BORDER_COLOR, &border_none,
                        sizeof(border_none));
  MARGINS margins = {-1, -1, -1, -1};
  DwmExtendFrameIntoClientArea(hwnd, &margins);
  ApplyTransparentAccent(hwnd, true);
}

std::string WideToUtf8(const wchar_t* wstr) {
  if (!wstr || !*wstr) return {};
  int len = WideCharToMultiByte(CP_UTF8, 0, wstr, -1, nullptr, 0, nullptr, nullptr);
  if (len <= 1) return {};
  std::string out(static_cast<size_t>(len - 1), '\0');
  WideCharToMultiByte(CP_UTF8, 0, wstr, -1, out.data(), len, nullptr, nullptr);
  return out;
}

flutter::EncodableList QueryWindowsDisplayTopology() {
  struct EnumCtx {
    std::vector<flutter::EncodableMap> items;
  } ctx;

  EnumDisplayMonitors(
      nullptr, nullptr,
      [](HMONITOR hmon, HDC, LPRECT, LPARAM lparam) -> BOOL {
        auto* c = reinterpret_cast<EnumCtx*>(lparam);
        MONITORINFOEXW mi{};
        mi.cbSize = sizeof(mi);
        if (!GetMonitorInfoW(hmon, &mi)) return TRUE;

        const int idx = static_cast<int>(c->items.size());
        const bool is_primary = (mi.dwFlags & MONITORINFOF_PRIMARY) != 0;
        const double lx = static_cast<double>(mi.rcMonitor.left);
        const double ly = static_cast<double>(mi.rcMonitor.top);
        const double lw = static_cast<double>(mi.rcMonitor.right - mi.rcMonitor.left);
        const double lh = static_cast<double>(mi.rcMonitor.bottom - mi.rcMonitor.top);

        int pw = static_cast<int>(mi.rcMonitor.right - mi.rcMonitor.left);
        int ph = static_cast<int>(mi.rcMonitor.bottom - mi.rcMonitor.top);
        double hz = 60.0;
        int rot_deg = 0;
        DEVMODEW dm{};
        dm.dmSize = sizeof(dm);
        if (EnumDisplaySettingsW(mi.szDevice, ENUM_CURRENT_SETTINGS, &dm)) {
          if (dm.dmPelsWidth > 0) pw = static_cast<int>(dm.dmPelsWidth);
          if (dm.dmPelsHeight > 0) ph = static_cast<int>(dm.dmPelsHeight);
          if (dm.dmDisplayFrequency >= 24) hz = static_cast<double>(dm.dmDisplayFrequency);
          switch (dm.dmDisplayOrientation) {
            case DMDO_90: rot_deg = 90; break;
            case DMDO_180: rot_deg = 180; break;
            case DMDO_270: rot_deg = 270; break;
            default: rot_deg = 0; break;
          }
        }

        UINT dpi = GetEffectiveDpi(nullptr, hmon);
        double scale = dpi > 0 ? static_cast<double>(dpi) / 96.0 : 1.0;

        std::string name = WideToUtf8(mi.szDevice);
        if (name.empty()) {
          name = is_primary ? "Primary Display" : ("Display " + std::to_string(idx + 1));
        }

        flutter::EncodableMap m;
        m[flutter::EncodableValue("displayId")] = flutter::EncodableValue(idx + 1);
        m[flutter::EncodableValue("index")] = flutter::EncodableValue(idx);
        m[flutter::EncodableValue("name")] = flutter::EncodableValue(name);
        m[flutter::EncodableValue("isPrimary")] = flutter::EncodableValue(is_primary);
        m[flutter::EncodableValue("logicalX")] = flutter::EncodableValue(lx);
        m[flutter::EncodableValue("logicalY")] = flutter::EncodableValue(ly);
        m[flutter::EncodableValue("logicalWidth")] = flutter::EncodableValue(lw);
        m[flutter::EncodableValue("logicalHeight")] = flutter::EncodableValue(lh);
        m[flutter::EncodableValue("physicalWidth")] = flutter::EncodableValue(pw);
        m[flutter::EncodableValue("physicalHeight")] = flutter::EncodableValue(ph);
        m[flutter::EncodableValue("scaleFactor")] = flutter::EncodableValue(scale);
        m[flutter::EncodableValue("refreshRateHz")] = flutter::EncodableValue(hz);
        m[flutter::EncodableValue("rotationDegrees")] = flutter::EncodableValue(rot_deg);
        m[flutter::EncodableValue("supportsHdr")] = flutter::EncodableValue(false);
        m[flutter::EncodableValue("maxEdr")] = flutter::EncodableValue(1.0);
        m[flutter::EncodableValue("backend")] = flutter::EncodableValue(std::string("d3d11DirectComposition"));
        c->items.push_back(std::move(m));
        return TRUE;
      },
      reinterpret_cast<LPARAM>(&ctx));

  flutter::EncodableList list;
  list.reserve(ctx.items.size());
  for (auto& item : ctx.items) {
    list.push_back(flutter::EncodableValue(std::move(item)));
  }
  return list;
}

}  // namespace

FlutterWindow::FlutterWindow(const flutter::DartProject& project)
    : project_(project) {}

FlutterWindow::~FlutterWindow() {}

bool FlutterWindow::OnCreate() {
  if (!Win32Window::OnCreate()) {
    return false;
  }

  RECT frame = GetClientArea();

  // The size here must match the window dimensions to avoid unnecessary surface
  // creation / destruction in the startup path.
  flutter_controller_ = std::make_unique<flutter::FlutterViewController>(
      frame.right - frame.left, frame.bottom - frame.top, project_);
  // Ensure that basic setup of the controller was successful.
  if (!flutter_controller_->engine() || !flutter_controller_->view()) {
    return false;
  }
  RegisterPlugins(flutter_controller_->engine());

  flutter::MethodChannel<> channel(
    flutter_controller_->engine()->messenger(),
    "org.solunar.solunardesk/host",
    &flutter::StandardMethodCodec::GetInstance());

  HWND hwnd = GetHandle();
  SolunarWinSetTargetWindow(hwnd);
  channel.SetMethodCallHandler(
    [this, hwnd](const flutter::MethodCall<>& call, std::unique_ptr<flutter::MethodResult<>> result) {
      if (call.method_name() == "bumpMouse") {
        auto arguments = call.arguments();

        int dx = 0, dy = 0;

        if (std::holds_alternative<flutter::EncodableMap>(*arguments)) {
          auto argsMap = std::get<flutter::EncodableMap>(*arguments);

          auto dxIt = argsMap.find(flutter::EncodableValue("dx"));
          auto dyIt = argsMap.find(flutter::EncodableValue("dy"));

          if ((dxIt != argsMap.end()) && std::holds_alternative<int>(dxIt->second)) {
            dx = std::get<int>(dxIt->second);
          }
          if ((dyIt != argsMap.end()) && std::holds_alternative<int>(dyIt->second)) {
            dy = std::get<int>(dyIt->second);
          }
        } else if (std::holds_alternative<flutter::EncodableList>(*arguments)) {
          auto argsList = std::get<flutter::EncodableList>(*arguments);

          if ((argsList.size() >= 1) && std::holds_alternative<int>(argsList[0])) {
            dx = std::get<int>(argsList[0]);
          }
          if ((argsList.size() >= 2) && std::holds_alternative<int>(argsList[1])) {
            dy = std::get<int>(argsList[1]);
          }
        }

        bool succeeded = Win32Desktop::BumpMouse(dx, dy);

        result->Success(succeeded);
      } else if (call.method_name() == "getCursorRelativeToWindow") {
        POINT pt;
        RECT rect;
        if (hwnd && GetCursorPos(&pt) && GetWindowRect(hwnd, &rect)) {
          HMONITOR monitor = MonitorFromWindow(hwnd, MONITOR_DEFAULTTONEAREST);
          UINT dpi = GetEffectiveDpi(hwnd, monitor);
          double scale = dpi > 0 ? static_cast<double>(dpi) / 96.0 : 1.0;
          flutter::EncodableMap resp;
          resp[flutter::EncodableValue("dx")] =
              flutter::EncodableValue(static_cast<double>(pt.x - rect.left) / scale);
          resp[flutter::EncodableValue("dy")] =
              flutter::EncodableValue(static_cast<double>(pt.y - rect.top) / scale);
          resp[flutter::EncodableValue("width")] =
              flutter::EncodableValue(static_cast<double>(rect.right - rect.left) / scale);
          resp[flutter::EncodableValue("height")] =
              flutter::EncodableValue(static_cast<double>(rect.bottom - rect.top) / scale);
          result->Success(flutter::EncodableValue(resp));
        } else if (hwnd) {
          // Transiently unavailable (e.g. Windows lock screen / Winlogon secure
          // desktop causes GetCursorPos to fail with ERROR_ACCESS_DENIED).
          flutter::EncodableMap resp;
          resp[flutter::EncodableValue("unavailable")] =
              flutter::EncodableValue(true);
          result->Success(flutter::EncodableValue(resp));
        } else {
          result->Success();
        }
      } else if (call.method_name() == "setRawInputConfig") {
        bool active = false;
        int ox = 0, oy = 0, rw = 0, rh = 0;
        if (call.arguments() && std::holds_alternative<flutter::EncodableMap>(*call.arguments())) {
          auto argsMap = std::get<flutter::EncodableMap>(*call.arguments());
          auto getBool = [&](const char* k) {
            auto it = argsMap.find(flutter::EncodableValue(k));
            return it != argsMap.end() && std::holds_alternative<bool>(it->second) && std::get<bool>(it->second);
          };
          auto getInt = [&](const char* k) {
            auto it = argsMap.find(flutter::EncodableValue(k));
            return (it != argsMap.end() && std::holds_alternative<int>(it->second)) ? std::get<int>(it->second) : 0;
          };
          active = getBool("active");
          ox = getInt("originX");
          oy = getInt("originY");
          rw = getInt("remoteW");
          rh = getInt("remoteH");
        }
        HMODULE rust_mod = GetModuleHandleA("libsolunardesk.dll");
        if (rust_mod) {
          using ConfigureFn = void (*)(int, int, int, int, int);
          auto fn = reinterpret_cast<ConfigureFn>(GetProcAddress(rust_mod, "solunar_raw_input_configure"));
          if (fn) {
            fn(active ? 1 : 0, ox, oy, rw, rh);
          }
        }
        RAWINPUTDEVICE rid{};
        rid.usUsagePage = 0x01;
        rid.usUsage = 0x02; // HID_USAGE_GENERIC_MOUSE
        rid.dwFlags = active ? 0 : RIDEV_REMOVE;
        rid.hwndTarget = active ? hwnd : nullptr;
        RegisterRawInputDevices(&rid, 1, sizeof(rid));
        result->Success(active);
      } else if (call.method_name() == "setCmAuraMode") {
        bool docked = false;
        if (call.arguments() && std::holds_alternative<flutter::EncodableMap>(*call.arguments())) {
          auto argsMap = std::get<flutter::EncodableMap>(*call.arguments());
          auto it = argsMap.find(flutter::EncodableValue("docked"));
          if (it != argsMap.end() && std::holds_alternative<bool>(it->second)) {
            docked = std::get<bool>(it->second);
          }
        }
        SetCmAuraMode(docked);
        result->Success(true);
      } else if (call.method_name() == "setCmAuraVisible") {
        bool visible = false;
        if (call.arguments() && std::holds_alternative<flutter::EncodableMap>(*call.arguments())) {
          auto argsMap = std::get<flutter::EncodableMap>(*call.arguments());
          auto it = argsMap.find(flutter::EncodableValue("visible"));
          if (it != argsMap.end() && std::holds_alternative<bool>(it->second)) {
            visible = std::get<bool>(it->second);
          }
        }
        SetCmAuraVisible(visible);
        result->Success(true);
      } else if (call.method_name() == "setCmWindowBounds") {
        double width = 0.0;
        double height = 0.0;
        if (call.arguments() && std::holds_alternative<flutter::EncodableMap>(*call.arguments())) {
          auto argsMap = std::get<flutter::EncodableMap>(*call.arguments());
          auto wIt = argsMap.find(flutter::EncodableValue("width"));
          auto hIt = argsMap.find(flutter::EncodableValue("height"));
          if (wIt != argsMap.end() && std::holds_alternative<double>(wIt->second)) {
            width = std::get<double>(wIt->second);
          }
          if (hIt != argsMap.end() && std::holds_alternative<double>(hIt->second)) {
            height = std::get<double>(hIt->second);
          }
        }
        if (width > 0.0 && height > 0.0) {
          SetCmWindowBounds(width, height);
          result->Success(true);
        } else {
          result->Success(false);
        }
      } else if (call.method_name() == "setFramePacing") {
        bool enabled = true;
        if (call.arguments() && std::holds_alternative<bool>(*call.arguments())) {
          enabled = std::get<bool>(*call.arguments());
        }
        SolunarWinSetFramePacing(enabled ? 1 : 0);
        result->Success(true);
      } else if (call.method_name() == "setFullscreenMode") {
        bool fullscreen = false;
        if (call.arguments() && std::holds_alternative<bool>(*call.arguments())) {
          fullscreen = std::get<bool>(*call.arguments());
        }
        SolunarWinSetTargetWindow(hwnd);
        SolunarWinSetFullscreenMode(fullscreen ? 1 : 0);
        result->Success(true);
      } else {
        result->NotImplemented();
      }
    });

  flutter::MethodChannel<> displays_channel(
      flutter_controller_->engine()->messenger(),
      "solunar/displays",
      &flutter::StandardMethodCodec::GetInstance());
  displays_channel.SetMethodCallHandler(
      [](const flutter::MethodCall<>& call,
         std::unique_ptr<flutter::MethodResult<>> result) {
        if (call.method_name() == "getDisplays") {
          result->Success(flutter::EncodableValue(QueryWindowsDisplayTopology()));
        } else {
          result->NotImplemented();
        }
      });

  DesktopMultiWindowSetWindowCreatedCallback([](void *controller) {
    auto *flutter_view_controller =
        reinterpret_cast<flutter::FlutterViewController *>(controller);
    auto *registry = flutter_view_controller->engine();
    TextureRgbaRendererPluginCApiRegisterWithRegistrar(
        registry->GetRegistrarForPlugin("TextureRgbaRendererPlugin"));
    FlutterGpuTextureRendererPluginCApiRegisterWithRegistrar(
        registry->GetRegistrarForPlugin("FlutterGpuTextureRendererPluginCApi"));
    // Register org.solunar.solunardesk/host on sub-windows for multi-monitor parity.
    HWND sub_hwnd = flutter_view_controller->view()
                        ? GetAncestor(flutter_view_controller->view()->GetNativeWindow(), GA_ROOT)
                        : nullptr;
    auto sub_channel = std::make_shared<flutter::MethodChannel<>>(
        registry->messenger(),
        "org.solunar.solunardesk/host",
        &flutter::StandardMethodCodec::GetInstance());
    sub_channel->SetMethodCallHandler(
        [sub_hwnd, sub_channel](const flutter::MethodCall<>& call,
                                std::unique_ptr<flutter::MethodResult<>> result) {
          if (call.method_name() == "bumpMouse") {
            int dx = 0, dy = 0;
            if (call.arguments() &&
                std::holds_alternative<flutter::EncodableMap>(*call.arguments())) {
              auto argsMap = std::get<flutter::EncodableMap>(*call.arguments());
              auto dxIt = argsMap.find(flutter::EncodableValue("dx"));
              auto dyIt = argsMap.find(flutter::EncodableValue("dy"));
              if (dxIt != argsMap.end() && std::holds_alternative<int>(dxIt->second)) {
                dx = std::get<int>(dxIt->second);
              }
              if (dyIt != argsMap.end() && std::holds_alternative<int>(dyIt->second)) {
                dy = std::get<int>(dyIt->second);
              }
            }
            result->Success(Win32Desktop::BumpMouse(dx, dy));
          } else if (call.method_name() == "setFramePacing") {
            bool enabled = true;
            if (call.arguments() && std::holds_alternative<bool>(*call.arguments())) {
              enabled = std::get<bool>(*call.arguments());
            }
            SolunarWinSetFramePacing(enabled ? 1 : 0);
            result->Success(true);
          } else if (call.method_name() == "setFullscreenMode") {
            bool fullscreen = false;
            if (call.arguments() && std::holds_alternative<bool>(*call.arguments())) {
              fullscreen = std::get<bool>(*call.arguments());
            }
            if (sub_hwnd) {
              SolunarWinSetTargetWindow(sub_hwnd);
            }
            SolunarWinSetFullscreenMode(fullscreen ? 1 : 0);
            result->Success(true);
          } else if (call.method_name() == "getCursorRelativeToWindow") {
            POINT pt;
            RECT rect;
            if (sub_hwnd && GetCursorPos(&pt) && GetWindowRect(sub_hwnd, &rect)) {
              HMONITOR monitor = MonitorFromWindow(sub_hwnd, MONITOR_DEFAULTTONEAREST);
              UINT dpi = GetEffectiveDpi(sub_hwnd, monitor);
              double scale = dpi > 0 ? static_cast<double>(dpi) / 96.0 : 1.0;
              flutter::EncodableMap resp;
              resp[flutter::EncodableValue("dx")] =
                  flutter::EncodableValue(static_cast<double>(pt.x - rect.left) / scale);
              resp[flutter::EncodableValue("dy")] =
                  flutter::EncodableValue(static_cast<double>(pt.y - rect.top) / scale);
              resp[flutter::EncodableValue("width")] =
                  flutter::EncodableValue(static_cast<double>(rect.right - rect.left) / scale);
              resp[flutter::EncodableValue("height")] =
                  flutter::EncodableValue(static_cast<double>(rect.bottom - rect.top) / scale);
              result->Success(flutter::EncodableValue(resp));
            } else {
              result->Success();
            }
          } else {
            result->NotImplemented();
          }
        });
  });
  SetChildContent(flutter_controller_->view()->GetNativeWindow());

  // See the comment on kForceRedrawTimerId above.
  flutter_controller_->engine()->SetNextFrameCallback(
      [this]() { first_frame_rendered_ = true; });
  SetTimer(GetHandle(), kForceRedrawTimerId, kForceRedrawIntervalMs, nullptr);

  return true;
}

void FlutterWindow::OnDestroy() {
  KillTimer(GetHandle(), kForceRedrawTimerId);
  SolunarWinHdrShutdown();
  if (flutter_controller_) {
    flutter_controller_ = nullptr;
  }

  Win32Window::OnDestroy();
}

void FlutterWindow::SetCmAuraMode(bool docked) {
  HWND hwnd = GetHandle();
  if (!hwnd) return;

  if (!cm_window_managed_) {
    saved_cm_style_ = GetWindowLongPtr(hwnd, GWL_STYLE);
    saved_cm_ex_style_ = GetWindowLongPtr(hwnd, GWL_EXSTYLE);
    cm_window_managed_ = true;
  }
  cm_aura_docked_ = docked;

  // Keep the --cm window as a frameless WS_POPUP in BOTH docked and expanded
  // modes so Windows never restores WS_OVERLAPPEDWINDOW non-client borders or
  // paints a solid white right strip when expanding or unlocking.
  LONG_PTR visible_bit = GetWindowLongPtr(hwnd, GWL_STYLE) & WS_VISIBLE;
  SetWindowLongPtr(hwnd, GWL_STYLE, WS_POPUP | visible_bit);

  // Remove WS_EX_LAYERED / WS_EX_TRANSPARENT so LWA_ALPHA never breaks
  // DirectComposition per-pixel alpha. Only docked aura uses WS_EX_NOACTIVATE
  // so clicking the aura delivers WM_LBUTTONDOWN immediately without focus
  // races, while expanded mode can accept keyboard focus for chat input.
  LONG_PTR base_ex = (saved_cm_ex_style_ &
                      ~(WS_EX_LAYERED | WS_EX_TRANSPARENT | WS_EX_APPWINDOW |
                        WS_EX_NOACTIVATE)) |
                     WS_EX_TOPMOST | WS_EX_TOOLWINDOW;
  LONG_PTR ex_style = docked ? (base_ex | WS_EX_NOACTIVATE) : base_ex;
  SetWindowLongPtr(hwnd, GWL_EXSTYLE, ex_style);

  ApplyCmTransparentFrame(hwnd);

  // Do not call ShowWindow(SW_SHOW) here when expanding: SetCmWindowBounds()
  // immediately follows to resize from 108x240 to 348x490 and shows/refreshes
  // the child view at the final dimensions without flashing or squishing.
  SetWindowPos(hwnd, HWND_TOPMOST, 0, 0, 0, 0,
               SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE | SWP_FRAMECHANGED);
}

void FlutterWindow::SetCmWindowBounds(double logical_width,
                                      double logical_height) {
  HWND hwnd = GetHandle();
  if (!hwnd) return;

  if (!cm_window_managed_) {
    saved_cm_style_ = GetWindowLongPtr(hwnd, GWL_STYLE);
    saved_cm_ex_style_ = GetWindowLongPtr(hwnd, GWL_EXSTYLE);
    cm_window_managed_ = true;
    LONG_PTR visible_bit = saved_cm_style_ & WS_VISIBLE;
    SetWindowLongPtr(hwnd, GWL_STYLE, WS_POPUP | visible_bit);
    LONG_PTR ex_style = (saved_cm_ex_style_ &
                         ~(WS_EX_LAYERED | WS_EX_TRANSPARENT | WS_EX_APPWINDOW |
                           WS_EX_NOACTIVATE)) |
                        WS_EX_TOPMOST | WS_EX_TOOLWINDOW;
    SetWindowLongPtr(hwnd, GWL_EXSTYLE, ex_style);
  }

  HMONITOR monitor = MonitorFromWindow(hwnd, MONITOR_DEFAULTTONEAREST);
  if (!monitor) {
    POINT pt{0, 0};
    monitor = MonitorFromPoint(pt, MONITOR_DEFAULTTOPRIMARY);
  }
  MONITORINFO mi{};
  mi.cbSize = sizeof(mi);
  if (!monitor || !GetMonitorInfoW(monitor, &mi)) return;

  UINT dpi = GetEffectiveDpi(hwnd, monitor);
  double scale = dpi > 0 ? static_cast<double>(dpi) / 96.0 : 1.0;

  int phys_w = static_cast<int>(std::lround(logical_width * scale));
  int phys_h = static_cast<int>(std::lround(logical_height * scale));
  if (phys_w < 1) phys_w = 1;
  if (phys_h < 1) phys_h = 1;

  RECT work = mi.rcWork;
  int work_h = work.bottom - work.top;
  int x = work.right - phys_w;
  int y = work.top + static_cast<int>(std::lround((work_h - phys_h) * 0.50));
  int max_y = (std::max)(static_cast<int>(work.top),
                         static_cast<int>(work.bottom - phys_h));
  if (y < work.top) y = work.top;
  if (y > max_y) y = max_y;

  ApplyCmTransparentFrame(hwnd);
  SetWindowPos(hwnd, HWND_TOPMOST, x, y, phys_w, phys_h,
               SWP_NOACTIVATE | SWP_FRAMECHANGED);

  if (!cm_aura_docked_ && !IsWindowVisible(hwnd)) {
    ShowWindow(hwnd, SW_SHOW);
  }

  if (flutter_controller_ && flutter_controller_->view()) {
    HWND child = flutter_controller_->view()->GetNativeWindow();
    if (child) {
      RECT client{};
      GetClientRect(hwnd, &client);
      MoveWindow(child, 0, 0, client.right - client.left,
                 client.bottom - client.top, TRUE);
      if (IsWindowVisible(hwnd)) {
        ForceChildRefresh(child);
        flutter_controller_->ForceRedraw();
        cm_aura_needs_refresh_ = false;
      } else {
        cm_aura_needs_refresh_ = true;
      }
    }
  }
}

void FlutterWindow::SetCmAuraVisible(bool visible) {
  HWND hwnd = GetHandle();
  if (!hwnd) return;
  if (visible) {
    ApplyCmTransparentFrame(hwnd);
    ShowWindow(hwnd, SW_SHOWNOACTIVATE);
    SetWindowPos(hwnd, HWND_TOPMOST, 0, 0, 0, 0,
                 SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE | SWP_SHOWWINDOW);
    if (cm_aura_needs_refresh_ && flutter_controller_ &&
        flutter_controller_->view()) {
      HWND child = flutter_controller_->view()->GetNativeWindow();
      if (child) {
        RECT client{};
        GetClientRect(hwnd, &client);
        MoveWindow(child, 0, 0, client.right - client.left,
                   client.bottom - client.top, TRUE);
        ForceChildRefresh(child);
        flutter_controller_->ForceRedraw();
      }
      cm_aura_needs_refresh_ = false;
    }
  } else {
    ShowWindow(hwnd, SW_HIDE);
  }
}

LRESULT
FlutterWindow::MessageHandler(HWND hwnd, UINT const message,
                              WPARAM const wparam,
                              LPARAM const lparam) noexcept {
  if (cm_window_managed_) {
    if (message == WM_ERASEBKGND) {
      return 1;
    }
    if (message == WM_NCCALCSIZE && wparam == TRUE) {
      return 0;
    }
    if (message == WM_GETMINMAXINFO) {
      auto* mmi = reinterpret_cast<MINMAXINFO*>(lparam);
      mmi->ptMinTrackSize.x = 1;
      mmi->ptMinTrackSize.y = 1;
      return 0;
    }
    if (message == WM_DWMCOMPOSITIONCHANGED || message == WM_DISPLAYCHANGE) {
      ApplyCmTransparentFrame(hwnd);
      if (flutter_controller_ && flutter_controller_->view()) {
        HWND child = flutter_controller_->view()->GetNativeWindow();
        if (child && IsWindowVisible(hwnd)) {
          RECT client{};
          GetClientRect(hwnd, &client);
          MoveWindow(child, 0, 0, client.right - client.left,
                     client.bottom - client.top, TRUE);
          ForceChildRefresh(child);
          flutter_controller_->ForceRedraw();
        } else {
          cm_aura_needs_refresh_ = true;
        }
      }
    }
  }
  // Give Flutter, including plugins, an opportunity to handle window messages.
  if (flutter_controller_) {
    std::optional<LRESULT> result =
        flutter_controller_->HandleTopLevelWindowProc(hwnd, message, wparam,
                                                      lparam);
    if (result) {
      return *result;
    }
  }

  switch (message) {
    case WM_INPUT: {
      UINT size = 0;
      if (GetRawInputData(reinterpret_cast<HRAWINPUT>(lparam), RID_INPUT,
                          nullptr, &size, sizeof(RAWINPUTHEADER)) == 0 && size > 0 && size <= 256) {
        BYTE buf[256];
        if (GetRawInputData(reinterpret_cast<HRAWINPUT>(lparam), RID_INPUT,
                            buf, &size, sizeof(RAWINPUTHEADER)) == size) {
          auto* raw = reinterpret_cast<const RAWINPUT*>(buf);
          if (raw->header.dwType == RIM_TYPEMOUSE) {
            HMODULE rust_mod = GetModuleHandleA("libsolunardesk.dll");
            if (rust_mod) {
              uint32_t mods = 0;
              if (GetKeyState(VK_MENU) & 0x8000) mods |= (1u << 0);
              if (GetKeyState(VK_CONTROL) & 0x8000) mods |= (1u << 1);
              if (GetKeyState(VK_SHIFT) & 0x8000) mods |= (1u << 2);
              if ((GetKeyState(VK_LWIN) & 0x8000) || (GetKeyState(VK_RWIN) & 0x8000)) mods |= (1u << 3);
              const auto& m = raw->data.mouse;
              if ((m.usFlags & MOUSE_MOVE_ABSOLUTE) == 0 && (m.lLastX != 0 || m.lLastY != 0)) {
                using RelFn = int (*)(int, int, uint32_t);
                auto rel_fn = reinterpret_cast<RelFn>(GetProcAddress(rust_mod, "solunar_raw_mouse_move_relative"));
                if (rel_fn) {
                  rel_fn(static_cast<int>(m.lLastX), static_cast<int>(m.lLastY), mods);
                }
              }
              if (m.usButtonFlags & RI_MOUSE_WHEEL) {
                using WheelFn = int (*)(int, int, uint32_t);
                auto w_fn = reinterpret_cast<WheelFn>(GetProcAddress(rust_mod, "solunar_raw_mouse_wheel"));
                if (w_fn) {
                  int delta = static_cast<short>(m.usButtonData);
                  w_fn(0, delta, mods);
                }
              }
            }
          }
        }
      }
      break;
    }
    case WM_FONTCHANGE:
      flutter_controller_->engine()->ReloadSystemFonts();
      break;
    case WM_TIMER:
      if (wparam == kForceRedrawTimerId) {
        if (!flutter_controller_) {
          KillTimer(hwnd, kForceRedrawTimerId);
        } else if (first_frame_rendered_) {
          // A frame was generated, which does not mean it was presented: if a
          // resize was pending, the gate rejected it (see the comment on
          // kForceRedrawTimerId). One child refresh guarantees a present at the
          // current size. Unconditional because gating it bought nothing: the
          // WM_SIZE that CreateWindow() sends already arrives before the first
          // frame, so the flag this used to check was always set by the time we
          // got here. Doing it unconditionally is safe either way - at worst it
          // is one extra nudge, and it is cheap once the engine is running.
          ForceChildRefresh(flutter_controller_->view()->GetNativeWindow());
          KillTimer(hwnd, kForceRedrawTimerId);
        } else if (++force_redraw_tries_ > kForceRedrawMaxTries) {
          // Not std::cerr: the runner only attaches a console when started from
          // one or under a debugger (see main.cpp), and this fires on end-user
          // machines. OutputDebugString is readable with DebugView there.
          OutputDebugStringA(
              "rustdesk: Flutter window did not render its first frame, "
              "giving up.\n");
          KillTimer(hwnd, kForceRedrawTimerId);
        } else if (force_redraw_tries_ <= kForceRedrawCheapTries) {
          flutter_controller_->ForceRedraw();
        } else {
          ForceChildRefresh(flutter_controller_->view()->GetNativeWindow());
        }
        return 0;
      }
      break;
    case WM_SHOWWINDOW:
      // A window created hidden (e.g. the connection manager) may be shown
      // long after the creation-time force-redraw timer has given up, and
      // FancyZones moves windows exactly when they are shown. Re-arm the
      // protection if the first frame still hasn't been rendered by now (see
      // kForceRedrawTimerId).
      if (wparam == TRUE && !first_frame_rendered_ && flutter_controller_) {
        force_redraw_tries_ = 0;
        SetTimer(hwnd, kForceRedrawTimerId, kForceRedrawIntervalMs, nullptr);
      }
      break;
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}
