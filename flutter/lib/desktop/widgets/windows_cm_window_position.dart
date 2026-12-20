import 'dart:io' show Platform;

import 'package:flutter/material.dart';
import 'package:flutter_hbb/utils/platform_channel.dart';
import 'package:window_manager/window_manager.dart';
import 'package:window_size/window_size.dart' as window_size;

/// Positions the Connection Manager (`--cm`) window docked flush to the right
/// edge of the active monitor at a consistent vertical offset so expanding and
/// collapsing the right-edge safety handle slides smoothly horizontally.
Future<void> applyCmWindowBounds(Size size) async {
  if (Platform.isWindows || Platform.isMacOS) {
    final ok = await RdPlatformChannel.instance.setCmWindowBounds(size);
    if (ok) return;
    if (Platform.isWindows) {
      await setWindowsCmWindowBounds(size);
      return;
    }
  }
  await windowManager.setSizeAlignment(size, Alignment.centerRight);
}

Future<void> setWindowsCmWindowBounds(Size size) async {
  window_size.PlatformWindow? window;
  try {
    window = await window_size.getWindowInfo();
  } catch (e) {
    debugPrint('Failed to get the CM window screen: $e');
  }
  final screen = window?.screen;
  if (window == null || screen == null) {
    await windowManager.setSizeAlignment(size, Alignment.centerRight);
    return;
  }

  // Keep monitor coordinates and window dimensions in physical pixels.
  final scaledSize = size * window.scaleFactor;
  final visible = screen.visibleFrame;
  final topOffset = visible.top + ((visible.height - scaledSize.height) * 0.50);
  final clampedTop = topOffset.clamp(
    visible.top,
    (visible.bottom - scaledSize.height).clamp(visible.top, visible.bottom),
  );
  await windowManager.setBounds(
    Rect.fromLTWH(
      visible.right - scaledSize.width,
      clampedTop.toDouble(),
      scaledSize.width,
      scaledSize.height,
    ),
    ignoreDevicePixelRatio: true,
  );
}
