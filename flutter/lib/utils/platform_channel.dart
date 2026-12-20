import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/main.dart';
import 'package:flutter_hbb/common.dart';

enum SystemWindowTheme { light, dark }

/// The platform channel for RustDesk.
class RdPlatformChannel {
  RdPlatformChannel._();

  static final RdPlatformChannel _windowUtil = RdPlatformChannel._();

  static RdPlatformChannel get instance => _windowUtil;

  final MethodChannel _hostMethodChannel =
      MethodChannel("org.solunar.solunardesk/host");

  /// Bump the position of the mouse cursor, if applicable
  Future<bool> bumpMouse({required int dx, required int dy}) async {
    // No debug output; this call is too chatty.

    bool? result = await _hostMethodChannel
      .invokeMethod("bumpMouse", {"dx": dx, "dy": dy});

    return result ?? false;
  }

  /// Change the theme of the system window
  Future<void> changeSystemWindowTheme(SystemWindowTheme theme) {
    assert(isMacOS);
    if (kDebugMode) {
      print(
          "[Window ${kWindowId ?? 'Main'}] change system window theme to ${theme.name}");
    }
    return _hostMethodChannel
        .invokeMethod("setWindowTheme", {"themeName": theme.name});
  }

  /// Terminate .app manually.
  Future<void> terminate() {
    assert(isMacOS);
    return _hostMethodChannel.invokeMethod("terminate");
  }

  /// Returns global cursor position relative to the current Flutter window's
  /// top-left corner in logical pixels: `{dx, dy, width, height}`, or null
  /// when unsupported on the current platform.
  Future<Map<String, double>?> getCursorRelativeToWindow() async {
    if (!isMacOS && !isWindows) return null;
    try {
      final raw = await _hostMethodChannel
          .invokeMethod<Map<dynamic, dynamic>>("getCursorRelativeToWindow");
      if (raw == null) return null;
      if (raw['unavailable'] == true) {
        return const {'unavailable': 1.0};
      }
      final dx = (raw['dx'] as num?)?.toDouble();
      final dy = (raw['dy'] as num?)?.toDouble();
      final width = (raw['width'] as num?)?.toDouble();
      final height = (raw['height'] as num?)?.toDouble();
      if (dx == null || dy == null || width == null || height == null) {
        return null;
      }
      return {
        'dx': dx,
        'dy': dy,
        'width': width,
        'height': height,
      };
    } catch (_) {
      return null;
    }
  }

  /// Switches the Windows `--cm` window between frameless per-pixel-alpha aura
  /// mode (docked) and standard drawer mode (undocked) without using
  /// `WS_EX_LAYERED` / `LWA_ALPHA` (which breaks Flutter per-pixel alpha).
  Future<void> setCmAuraMode(bool docked) async {
    if (!isWindows && !isMacOS) return;
    try {
      await _hostMethodChannel
          .invokeMethod("setCmAuraMode", {"docked": docked});
    } catch (_) {}
  }

  /// Shows (`SW_SHOWNOACTIVATE`) or hides (`SW_HIDE`) the Windows docked `--cm`
  /// aura window without touching `setOpacity` / `WS_EX_LAYERED`.
  Future<void> setCmAuraVisible(bool visible) async {
    if (!isWindows) return;
    try {
      await _hostMethodChannel
          .invokeMethod("setCmAuraVisible", {"visible": visible});
    } catch (_) {}
  }

  /// Directly positions and resizes the Windows `--cm` window flush to the
  /// active monitor's right work-area edge using native Win32 DPI coordinates
  /// and synchronizes the Flutter child view surface immediately.
  Future<bool> setCmWindowBounds(Size size) async {
    if (!isWindows && !isMacOS) return false;
    try {
      final res = await _hostMethodChannel.invokeMethod<bool>(
        "setCmWindowBounds",
        {"width": size.width, "height": size.height},
      );
      return res ?? false;
    } catch (_) {
      return false;
    }
  }
}
