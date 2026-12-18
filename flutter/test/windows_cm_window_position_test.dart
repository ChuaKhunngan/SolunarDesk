import 'package:flutter/services.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/desktop/widgets/windows_cm_window_position.dart';
import 'package:flutter_test/flutter_test.dart';

void expectRectCloseTo(Rect actual, Rect expected) {
  expect(actual.left, closeTo(expected.left, 1e-6));
  expect(actual.top, closeTo(expected.top, 1e-6));
  expect(actual.width, closeTo(expected.width, 1e-6));
  expect(actual.height, closeTo(expected.height, 1e-6));
}

/// Toggles between the expanded drawer (`348x490`) and right-edge docked handle
/// (`36x148`) twice and expects each transition to be one `setBounds` on the
/// window's monitor: a resize followed by a move is what let the window cross
/// into a monitor with a different scale.
Future<void> expectSidePanelToggle(
  WidgetTester tester, {
  required double scale,
  required List<double> monitor,
  required List<double> workArea,
  required Rect docked,
  required Rect expanded,
}) async {
  final messenger = tester.binding.defaultBinaryMessenger;
  const windowChannel = MethodChannel('window_manager');
  const screenChannel = MethodChannel('flutter/windowsize');
  var bounds = expanded;
  var setBoundsCalls = 0;
  messenger.setMockMethodCallHandler(
      screenChannel,
      (_) async => {
            'frame': [bounds.left, bounds.top, bounds.width, bounds.height],
            'scaleFactor': scale,
            'screen': {
              'frame': monitor,
              'visibleFrame': workArea,
              'scaleFactor': scale,
            },
          });
  messenger.setMockMethodCallHandler(windowChannel, (call) async {
    if (call.method == 'setBounds') {
      final args = call.arguments;
      final ratio = args['devicePixelRatio'] as double;
      setBoundsCalls++;
      bounds = Rect.fromLTWH(
        args['x'] == null ? bounds.left : args['x'] * ratio,
        args['y'] == null ? bounds.top : args['y'] * ratio,
        args['width'] == null ? bounds.width : args['width'] * ratio,
        args['height'] == null ? bounds.height : args['height'] * ratio,
      );
    }
    return null;
  });
  addTearDown(() {
    messenger.setMockMethodCallHandler(windowChannel, null);
    messenger.setMockMethodCallHandler(screenChannel, null);
  });

  for (var i = 0; i < 2; i++) {
    setBoundsCalls = 0;
    await setWindowsCmWindowBounds(kConnectionManagerWindowSizeDocked);
    expect(setBoundsCalls, 1);
    expectRectCloseTo(bounds, docked);
    setBoundsCalls = 0;
    await setWindowsCmWindowBounds(kConnectionManagerWindowSizeClosedChat);
    expect(setBoundsCalls, 1);
    expectRectCloseTo(bounds, expanded);
  }
}

void main() {
  testWidgets(
      'CM side panel opens in one move at the right edge of a 100% monitor',
      (tester) async {
    await expectSidePanelToggle(
      tester,
      scale: 1.0,
      monitor: [0.0, 0.0, 1920.0, 1080.0],
      workArea: [0.0, 0.0, 1920.0, 1040.0],
      // (1040 - 220) * 0.34 = 278.8, (1040 - 490) * 0.34 = 187.0
      docked: const Rect.fromLTWH(1844, 278.8, 76, 220),
      expanded: const Rect.fromLTWH(1572, 187, 348, 490),
    );
  });

  testWidgets('CM side panel keeps its size on a 150% monitor', (tester) async {
    await expectSidePanelToggle(
      tester,
      scale: 1.5,
      monitor: [1920.0, 0.0, 1920.0, 1080.0],
      workArea: [1920.0, 0.0, 1920.0, 1008.0],
      // scaled docked: 114x330 -> top = (1008 - 330) * 0.34 = 230.52
      // scaled expanded: 522x735 -> top = (1008 - 735) * 0.34 = 92.82
      docked: const Rect.fromLTWH(3726, 230.52, 114, 330),
      expanded: const Rect.fromLTWH(3318, 92.82, 522, 735),
    );
  });
}
