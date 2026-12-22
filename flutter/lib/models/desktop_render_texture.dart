import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_gpu_texture_renderer/flutter_gpu_texture_renderer.dart';
import 'package:flutter_hbb/common/shared_state.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/models/model.dart';
import 'package:get/get.dart';

import '../../common.dart';
import './platform_model.dart';

import 'package:texture_rgba_renderer/texture_rgba_renderer.dart'
    if (dart.library.html) 'package:flutter_hbb/web/texture_rgba_renderer.dart';

class _PixelbufferTexture {
  int _textureKey = -1;
  int _display = 0;
  SessionID? _sessionId;
  bool _destroying = false;
  int? _id;

  final textureRenderer = TextureRgbaRenderer();

  int get display => _display;

  create(int d, SessionID sessionId, FFI ffi) {
    _display = d;
    _textureKey = bind.getNextTextureKey();
    _sessionId = sessionId;

    textureRenderer.createTexture(_textureKey).then((id) async {
      _id = id;
      if (id != -1) {
        ffi.textureModel.setRgbaTextureId(display: d, id: id);
        final ptr = await textureRenderer.getTexturePtr(_textureKey);
        platformFFI.registerPixelbufferTexture(sessionId, display, ptr);
        debugPrint(
            "create pixelbuffer texture: peerId: ${ffi.id} display:$_display, textureId:$id, texturePtr:$ptr");
      }
    });
  }

  destroy(bool unregisterTexture, FFI ffi) async {
    if (!_destroying && _textureKey != -1 && _sessionId != null) {
      _destroying = true;
      if (unregisterTexture) {
        platformFFI.registerPixelbufferTexture(_sessionId!, display, 0);
        // sleep for a while to avoid the texture is used after it's unregistered.
        await Future.delayed(Duration(milliseconds: 100));
      }
      await textureRenderer.closeTexture(_textureKey);
      _textureKey = -1;
      _destroying = false;
      debugPrint(
          "destroy pixelbuffer texture: peerId: ${ffi.id} display:$_display, textureId:$_id");
    }
  }
}

/// Bridge controlling macOS native CAMetalLayer fullscreen direct-out rendering
/// (bypasses Flutter's compositor for <0.5ms VideoToolbox -> Metal CAS -> Display scanout).
class SolunarDirectMetalBridge {
  static const MethodChannel _channel = MethodChannel('solunar/cv_texture');
  static const MethodChannel _winHostChannel =
      MethodChannel('org.solunar.solunardesk/host');
  static final RxBool active = false.obs;
  static int _lastTextureId = -1;
  static Rect _lastRect = Rect.zero;
  static double _lastSharpness = -1.0;
  static double currentSharpness = 0.35;

  static Future<void> setSharpness(double sharpness) async {
    currentSharpness = sharpness.clamp(0.0, 1.0);
    if (isWeb || !Platform.isMacOS) return;
    try {
      await _channel.invokeMethod<bool>('setSharpness', currentSharpness);
    } catch (_) {}
  }

  static bool framePacingEnabled = true;
  static bool framePacingInitialized = false;
  static bool rawFullscreenInputEnabled = true;
  static bool _rawInputSuspended = false;
  static bool _desiredRawActive = false;
  static bool _lastRawActive = false;
  static Rect _lastRawRect = Rect.zero;
  static int _lastRawOriginX = 0;
  static int _lastRawOriginY = 0;
  static int _lastRawW = 0;
  static int _lastRawH = 0;
  static bool _lastRawRelative = false;

  static Future<void> setRawInputSuspended(bool suspended) async {
    if (_rawInputSuspended == suspended) return;
    _rawInputSuspended = suspended;
    await _pushRawInputConfig();
  }

  static Future<void> setRawInputConfig({
    required bool active,
    Rect videoRect = Rect.zero,
    int originX = 0,
    int originY = 0,
    int remoteW = 0,
    int remoteH = 0,
    bool relative = false,
  }) async {
    if (isWeb) return;
    final prevDesired = _desiredRawActive;
    _desiredRawActive = active;
    if (active) {
      final sameGeometry = prevDesired &&
          (videoRect.left - _lastRawRect.left).abs() < 0.5 &&
          (videoRect.top - _lastRawRect.top).abs() < 0.5 &&
          (videoRect.width - _lastRawRect.width).abs() < 0.5 &&
          (videoRect.height - _lastRawRect.height).abs() < 0.5 &&
          originX == _lastRawOriginX &&
          originY == _lastRawOriginY &&
          remoteW == _lastRawW &&
          remoteH == _lastRawH &&
          relative == _lastRawRelative;
      _lastRawRect = videoRect;
      _lastRawOriginX = originX;
      _lastRawOriginY = originY;
      _lastRawW = remoteW;
      _lastRawH = remoteH;
      _lastRawRelative = relative;
      if (sameGeometry &&
          _lastRawActive ==
              (_desiredRawActive &&
                  rawFullscreenInputEnabled &&
                  !_rawInputSuspended)) {
        return;
      }
    }
    await _pushRawInputConfig();
  }

  static Future<void> _pushRawInputConfig() async {
    if (isWeb) return;
    final effective =
        _desiredRawActive && rawFullscreenInputEnabled && !_rawInputSuspended;
    if (!effective && !_lastRawActive) return;
    _lastRawActive = effective;
    final args = <String, dynamic>{
      'active': effective,
      'x': _lastRawRect.left,
      'y': _lastRawRect.top,
      'width': _lastRawRect.width,
      'height': _lastRawRect.height,
      'originX': _lastRawOriginX,
      'originY': _lastRawOriginY,
      'remoteW': _lastRawW,
      'remoteH': _lastRawH,
      'relative': _lastRawRelative,
    };
    try {
      if (Platform.isMacOS) {
        await _channel.invokeMethod<bool>('setRawInputConfig', args);
      } else if (Platform.isWindows) {
        await _winHostChannel.invokeMethod<bool>('setRawInputConfig', args);
      }
    } catch (_) {}
  }

  static Future<void> setFramePacing(bool enabled) async {
    framePacingEnabled = enabled;
    framePacingInitialized = true;
    if (isWeb) return;
    try {
      if (Platform.isMacOS) {
        await _channel.invokeMethod<bool>('setFramePacing', framePacingEnabled);
      } else if (Platform.isWindows) {
        await _winHostChannel.invokeMethod<bool>(
            'setFramePacing', framePacingEnabled);
      }
    } catch (_) {}
  }

  static Rect _lastUvRect = const Rect.fromLTWH(0.0, 0.0, 1.0, 1.0);

  static Future<void> update({
    required bool enable,
    required int textureId,
    required Rect rect,
    double? sharpness,
    Rect uvRect = const Rect.fromLTWH(0.0, 0.0, 1.0, 1.0),
  }) async {
    final effectiveSharpness = sharpness ?? currentSharpness;
    if (isWeb || !Platform.isMacOS) return;
    if (!enable || textureId < 0 || rect.width <= 1 || rect.height <= 1) {
      await disable();
      return;
    }
    final sameRect = (rect.left - _lastRect.left).abs() < 0.5 &&
        (rect.top - _lastRect.top).abs() < 0.5 &&
        (rect.width - _lastRect.width).abs() < 0.5 &&
        (rect.height - _lastRect.height).abs() < 0.5;
    final sameUv = (uvRect.left - _lastUvRect.left).abs() < 1e-4 &&
        (uvRect.top - _lastUvRect.top).abs() < 1e-4 &&
        (uvRect.width - _lastUvRect.width).abs() < 1e-4 &&
        (uvRect.height - _lastUvRect.height).abs() < 1e-4;
    if (active.value &&
        _lastTextureId == textureId &&
        sameRect &&
        sameUv &&
        (effectiveSharpness - _lastSharpness).abs() < 0.01) {
      return;
    }
    _lastTextureId = textureId;
    _lastRect = rect;
    _lastUvRect = uvRect;
    _lastSharpness = effectiveSharpness;
    try {
      final ok = await _channel.invokeMethod<bool>('setDirectMetalOverlay', {
        'active': true,
        'textureId': textureId,
        'x': rect.left,
        'y': rect.top,
        'width': rect.width,
        'height': rect.height,
        'sharpness': effectiveSharpness,
        'uvX': uvRect.left,
        'uvY': uvRect.top,
        'uvW': uvRect.width,
        'uvH': uvRect.height,
      });
      active.value = ok == true;
    } catch (_) {
      active.value = false;
    }
  }

  static Future<void> disable() async {
    setRawInputConfig(active: false);
    if (isWeb || !Platform.isMacOS) return;
    if (!active.value && _lastTextureId < 0) return;
    active.value = false;
    _lastTextureId = -1;
    _lastRect = Rect.zero;
    _lastUvRect = const Rect.fromLTWH(0.0, 0.0, 1.0, 1.0);
    _lastSharpness = -1.0;
    try {
      await _channel.invokeMethod('setDirectMetalOverlay', {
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
    } catch (_) {}
  }
}

class _GpuTexture {
  int _textureId = -1;
  SessionID? _sessionId;
  final support = bind.mainHasGpuTextureRender();
  bool _destroying = false;
  int _display = 0;
  int? _id;
  int? _output;

  int get display => _display;

  final gpuTextureRenderer = FlutterGpuTextureRenderer();
  static const MethodChannel _macCvChannel =
      MethodChannel('solunar/cv_texture');

  _GpuTexture();

  create(int d, SessionID sessionId, FFI ffi) {
    if (support) {
      _sessionId = sessionId;
      _display = d;

      if (!isWeb && Platform.isMacOS) {
        _macCvChannel.invokeMapMethod<String, dynamic>('registerTexture').then(
          (res) {
            final id = (res?['textureId'] as num?)?.toInt();
            final output = (res?['output'] as num?)?.toInt();
            _id = id;
            _output = output;
            if (id != null && output != null) {
              _textureId = id;
              ffi.textureModel.setGpuTextureId(display: d, id: id);
              platformFFI.registerGpuTexture(sessionId, d, output);
              debugPrint(
                  "create macOS CVPixelBuffer texture: peerId: ${ffi.id} display:$_display, textureId:$id, output:$output");
            }
          },
          onError: (err) {
            debugPrint("Failed to register macOS CVPixelBuffer texture:$err");
          },
        );
        return;
      }

      gpuTextureRenderer.registerTexture().then((id) async {
        _id = id;
        if (id != null) {
          _textureId = id;
          ffi.textureModel.setGpuTextureId(display: d, id: id);
          final output = await gpuTextureRenderer.output(id);
          _output = output;
          if (output != null) {
            platformFFI.registerGpuTexture(sessionId, d, output);
          }
          debugPrint(
              "create gpu texture: peerId: ${ffi.id} display:$_display, textureId:$id, output:$output");
        }
      }, onError: (err) {
        debugPrint("Failed to register gpu texture:$err");
      });
    }
  }

  destroy(bool unregisterTexture, FFI ffi) async {
    // must stop texture render, render unregistered texture cause crash
    if (!_destroying && support && _sessionId != null && _textureId != -1) {
      _destroying = true;
      if (unregisterTexture) {
        platformFFI.registerGpuTexture(_sessionId!, _display, 0);
        // sleep for a while to avoid the texture is used after it's unregistered.
        await Future.delayed(Duration(milliseconds: 100));
      }
      if (!isWeb && Platform.isMacOS) {
        await _macCvChannel.invokeMethod('unregisterTexture', _textureId);
      } else {
        await gpuTextureRenderer.unregisterTexture(_textureId);
      }
      _textureId = -1;
      _destroying = false;
      debugPrint(
          "destroy gpu texture: peerId: ${ffi.id} display:$_display, textureId:$_id, output:$_output");
    }
  }
}

class _Control {
  RxInt textureID = (-1).obs;

  int _rgbaTextureId = -1;
  int get rgbaTextureId => _rgbaTextureId;
  int _gpuTextureId = -1;
  int get gpuTextureId => _gpuTextureId;
  bool _isGpuTexture = false;
  bool get isGpuTexture => _isGpuTexture;

  setTextureType({bool gpuTexture = false}) {
    _isGpuTexture = gpuTexture;
    textureID.value = _isGpuTexture ? gpuTextureId : rgbaTextureId;
  }

  setRgbaTextureId(int id) {
    _rgbaTextureId = id;
    textureID.value = _isGpuTexture ? gpuTextureId : rgbaTextureId;
  }

  setGpuTextureId(int id) {
    _gpuTextureId = id;
    textureID.value = _isGpuTexture ? gpuTextureId : rgbaTextureId;
  }
}

class TextureModel {
  final WeakReference<FFI> parent;
  final Map<int, _Control> _control = {};
  final Map<int, _PixelbufferTexture> _pixelbufferRenderTextures = {};
  final Map<int, _GpuTexture> _gpuRenderTextures = {};

  TextureModel(this.parent);

  bool isGpuTextureActive(int display) =>
      _control[display]?.isGpuTexture ?? false;

  setTextureType({required int display, required bool gpuTexture}) {
    debugPrint("setTextureType: display=$display, isGpuTexture=$gpuTexture");
    ensureControl(display);
    _control[display]?.setTextureType(gpuTexture: gpuTexture);
    // For versions that do not support multiple displays, the display parameter is always 0, need set type of current display
    final ffi = parent.target;
    if (ffi == null) return;
    if (!ffi.ffiModel.pi.isSupportMultiDisplay) {
      final currentDisplay = CurrentDisplayState.find(ffi.id).value;
      if (currentDisplay != display) {
        debugPrint(
            "setTextureType: currentDisplay=$currentDisplay, isGpuTexture=$gpuTexture");
        ensureControl(currentDisplay);
        _control[currentDisplay]?.setTextureType(gpuTexture: gpuTexture);
      }
    }
    final cur = ffi.ffiModel.pi.currentDisplay;
    if (display == cur ||
        cur == kAllDisplayValue ||
        !ffi.ffiModel.pi.isSupportMultiDisplay) {
      ffi.qualityMonitorModel.setGpuTextureActive(gpuTexture);
    }
  }

  setRgbaTextureId({required int display, required int id}) {
    ensureControl(display);
    _control[display]?.setRgbaTextureId(id);
  }

  setGpuTextureId({required int display, required int id}) {
    ensureControl(display);
    _control[display]?.setGpuTextureId(id);
  }

  RxInt getTextureId(int display) {
    ensureControl(display);
    return _control[display]!.textureID;
  }

  updateCurrentDisplay(int curDisplay) {
    if (isWeb) return;
    final ffi = parent.target;
    if (ffi == null) return;
    tryCreateTexture(int idx) {
      if (!_pixelbufferRenderTextures.containsKey(idx)) {
        final renderTexture = _PixelbufferTexture();
        _pixelbufferRenderTextures[idx] = renderTexture;
        renderTexture.create(idx, ffi.sessionId, ffi);
      }
      if (!_gpuRenderTextures.containsKey(idx)) {
        final renderTexture = _GpuTexture();
        _gpuRenderTextures[idx] = renderTexture;
        renderTexture.create(idx, ffi.sessionId, ffi);
      }
    }

    tryRemoveTexture(int idx) {
      _control.remove(idx);
      if (_pixelbufferRenderTextures.containsKey(idx)) {
        _pixelbufferRenderTextures[idx]!.destroy(true, ffi);
        _pixelbufferRenderTextures.remove(idx);
      }
      if (_gpuRenderTextures.containsKey(idx)) {
        _gpuRenderTextures[idx]!.destroy(true, ffi);
        _gpuRenderTextures.remove(idx);
      }
    }

    if (curDisplay == kAllDisplayValue) {
      final displays = ffi.ffiModel.pi.getCurDisplays();
      for (var i = 0; i < displays.length; i++) {
        tryCreateTexture(i);
      }
    } else {
      tryCreateTexture(curDisplay);
      for (var i = 0; i < ffi.ffiModel.pi.displays.length; i++) {
        if (i != curDisplay) {
          tryRemoveTexture(i);
        }
      }
    }
  }

  onRemotePageDispose(bool closeSession) async {
    final ffi = parent.target;
    if (ffi == null) return;
    for (final texture in _pixelbufferRenderTextures.values) {
      await texture.destroy(closeSession, ffi);
    }
    for (final texture in _gpuRenderTextures.values) {
      await texture.destroy(closeSession, ffi);
    }
  }

  onViewCameraPageDispose(bool closeSession) async {
    final ffi = parent.target;
    if (ffi == null) return;
    for (final texture in _pixelbufferRenderTextures.values) {
      await texture.destroy(closeSession, ffi);
    }
    for (final texture in _gpuRenderTextures.values) {
      await texture.destroy(closeSession, ffi);
    }
  }

  ensureControl(int display) {
    var ctl = _control[display];
    if (ctl == null) {
      ctl = _Control();
      _control[display] = ctl;
    }
  }
}
