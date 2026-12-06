import 'dart:async';
import 'dart:io';

import 'package:flutter/widgets.dart';

import 'src/app.dart';
import 'src/app_controller.dart';
import 'src/platform/desktop_ipc.dart';

/// Entry point.
///
/// On desktop this is also the single-instance guard: a second launch does not
/// start a second vault, it asks the running window to show itself (or to open
/// quick capture), then exits. That is what makes a Hyprland keybinding bound to
/// `trove capture` feel instant instead of spawning duplicates.
Future<void> main(List<String> args) async {
  WidgetsFlutterBinding.ensureInitialized();

  final bool captureMode = args.contains('--capture') || args.contains('capture');
  final bool forcedFresh = args.contains('--new-window');

  if (!Platform.isAndroid && !forcedFresh && !captureMode) {
    final bool forwarded = await DesktopIpc.sendToPrimary('show');
    if (forwarded) {
      exit(0);
    }
  }
  if (captureMode && !Platform.isAndroid) {
    // A second process is fine for capture only if the primary did not accept
    // it; otherwise prefer forwarding so the capture strip appears in the
    // running window (and shares its vault lock).
    final bool forwarded = await DesktopIpc.sendToPrimary('capture');
    if (forwarded) {
      exit(0);
    }
  }

  final TroveController controller = TroveController();
  runApp(TroveApp(
    captureMode: captureMode,
    controller: controller,
  ));
}
