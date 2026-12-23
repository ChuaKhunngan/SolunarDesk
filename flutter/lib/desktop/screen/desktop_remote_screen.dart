import 'package:flutter/material.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/desktop/pages/remote_tab_page.dart';
import 'package:flutter_hbb/models/desktop_render_texture.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_hbb/models/state_model.dart';
import 'package:get/get.dart';
import 'package:provider/provider.dart';

/// multi-tab desktop remote screen
class DesktopRemoteScreen extends StatelessWidget {
  final Map<String, dynamic> params;

  DesktopRemoteScreen({Key? key, required this.params}) : super(key: key) {
      bind.mainInitInputSource();
      stateGlobal.getInputSource(force: true);
  }

  @override
  Widget build(BuildContext context) {
    return MultiProvider(
        providers: [
          ChangeNotifierProvider.value(value: gFFI.ffiModel),
          ChangeNotifierProvider.value(value: gFFI.imageModel),
          ChangeNotifierProvider.value(value: gFFI.cursorModel),
          ChangeNotifierProvider.value(value: gFFI.canvasModel),
        ],
        child: Obx(() {
          final transparentForDirectMetal =
              (isMacOS || isWindows) && SolunarDirectMetalBridge.active.value;
          return Scaffold(
            // Set transparent background for padding the resize area out of the flutter view
            // (Linux) or to reveal the native CAMetalLayer direct-out surface (macOS fullscreen).
            backgroundColor: (isLinux || transparentForDirectMetal)
                ? Colors.transparent
                : null,
            body: ConnectionTabPage(
              params: params,
            ),
          );
        }));
  }
}
