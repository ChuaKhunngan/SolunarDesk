import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'canvas_plan.dart';
import 'canvas_topology.dart';

/// Platform-agnostic rendering & topology backend contract used by [SolunarCanvas].
/// Implemented natively on macOS (`CAMetalLayer` + `NSScreen`) and Windows
/// (`DirectComposition`/`IDXGISwapChain4` + `EnumDisplayMonitors`/`QueryDisplayConfig`).
abstract class CanvasRenderBackendAdapter {
  CanvasPlatform get platform;
  CanvasRenderBackend get backend;

  /// Queries OS-authoritative physical displays. Returns empty list if unavailable
  /// so the caller can fall back cleanly to `window_size`.
  Future<List<LocalPhysicalDisplay>> queryLocalDisplays();

  /// Applies a surface configuration (rect, UV crop, HDR mode) to the current window.
  Future<bool> configureSurface({
    required bool active,
    required int textureId,
    required Rect rect,
    required CanvasUvRect uvRect,
    required double sharpness,
    CanvasHdrMode hdrMode = CanvasHdrMode.autoTonemap,
  });

  /// Disables direct-scanout rendering on the current window.
  Future<void> disableSurface();
}

/// Default MethodChannel implementation shared across macOS, Windows, and Linux.
class MethodChannelCanvasBackend implements CanvasRenderBackendAdapter {
  static const MethodChannel _displaysChannel =
      MethodChannel('solunar/displays');
  static const MethodChannel _macSurfaceChannel =
      MethodChannel('solunar/cv_texture');
  static const MethodChannel _winHostChannel =
      MethodChannel('org.solunar.solunardesk/host');

  @override
  CanvasPlatform get platform {
    if (kIsWeb) return CanvasPlatform.other;
    if (Platform.isMacOS) return CanvasPlatform.macos;
    if (Platform.isWindows) return CanvasPlatform.windows;
    if (Platform.isLinux) return CanvasPlatform.linux;
    return CanvasPlatform.other;
  }

  @override
  CanvasRenderBackend get backend {
    switch (platform) {
      case CanvasPlatform.macos:
        return CanvasRenderBackend.metalDirect;
      case CanvasPlatform.windows:
        return CanvasRenderBackend.d3d11DirectComposition;
      case CanvasPlatform.linux:
      case CanvasPlatform.other:
        return CanvasRenderBackend.flutterTexture;
    }
  }

  @override
  Future<List<LocalPhysicalDisplay>> queryLocalDisplays() async {
    if (kIsWeb || (!Platform.isMacOS && !Platform.isWindows)) {
      return const [];
    }
    try {
      final raw =
          await _displaysChannel.invokeMethod<List<dynamic>>('getDisplays');
      if (raw == null || raw.isEmpty) return const [];
      return [
        for (var i = 0; i < raw.length; i++)
          if (raw[i] is Map)
            LocalPhysicalDisplay.fromMap(
              raw[i] as Map,
              i,
              defaultBackend: backend,
            ),
      ];
    } catch (e) {
      debugPrint('[SolunarCanvas] solunar/displays query fallback: $e');
      return const [];
    }
  }

  @override
  Future<bool> configureSurface({
    required bool active,
    required int textureId,
    required Rect rect,
    required CanvasUvRect uvRect,
    required double sharpness,
    CanvasHdrMode hdrMode = CanvasHdrMode.autoTonemap,
  }) async {
    if (kIsWeb) return false;
    final payload = <String, dynamic>{
      'active': active,
      'textureId': textureId,
      'x': rect.left,
      'y': rect.top,
      'width': rect.width,
      'height': rect.height,
      'sharpness': sharpness,
      'uvX': uvRect.x,
      'uvY': uvRect.y,
      'uvW': uvRect.width,
      'uvH': uvRect.height,
      'hdrMode': hdrMode.name,
    };
    try {
      if (Platform.isMacOS) {
        return await _macSurfaceChannel.invokeMethod<bool>(
              'setDirectMetalOverlay',
              payload,
            ) ==
            true;
      }
      if (Platform.isWindows) {
        return await _winHostChannel.invokeMethod<bool>(
              'setDirectSurfaceOverlay',
              payload,
            ) ==
            true;
      }
    } catch (e) {
      debugPrint('[SolunarCanvas] configureSurface fallback: $e');
    }
    return false;
  }

  @override
  Future<void> disableSurface() async {
    if (kIsWeb) return;
    try {
      if (Platform.isMacOS) {
        await _macSurfaceChannel.invokeMethod('setDirectMetalOverlay', {
          'active': false,
          'textureId': -1,
          'x': 0.0,
          'y': 0.0,
          'width': 0.0,
          'height': 0.0,
          'sharpness': 0.0,
          'uvX': 0.0,
          'uvY': 0.0,
          'uvW': 1.0,
          'uvH': 1.0,
        });
      } else if (Platform.isWindows) {
        await _winHostChannel.invokeMethod('setDirectSurfaceOverlay', {
          'active': false,
          'textureId': -1,
        });
      }
    } catch (_) {}
  }
}
