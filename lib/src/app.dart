import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:material_ui/material_ui.dart';
import 'package:window_manager/legacy.dart';

import 'app_controller.dart';
import 'features/capture/quick_capture_dialog.dart';
import 'features/onboarding/onboarding_view.dart';
import 'features/shell.dart';
import 'platform/desktop_ipc.dart';
import 'ui/theme.dart';
import 'ui/widgets/common.dart';

/// Provides the controller (and everything under it) to the widget tree.
class TroveScope extends InheritedNotifier<TroveController> {
  const TroveScope({super.key, required TroveController controller, required super.child})
      : super(notifier: controller);

  static TroveController of(BuildContext context) {
    final TroveScope? scope = context.dependOnInheritedWidgetOfExactType<TroveScope>();
    assert(scope != null, 'TroveScope missing above this widget');
    return scope!.notifier!;
  }

  /// Read without subscribing to rebuilds (for callbacks).
  static TroveController read(BuildContext context) {
    final TroveScope? scope = context.getInheritedWidgetOfExactType<TroveScope>();
    return scope!.notifier!;
  }
}

class TroveApp extends StatefulWidget {
  const TroveApp({
    super.key,
    this.captureMode = false,
    this.controller,
    this.onOpenCapture,
  });

  final bool captureMode;
  final TroveController? controller;
  final VoidCallback? onOpenCapture;

  @override
  State<TroveApp> createState() => _TroveAppState();
}

class _TroveAppState extends State<TroveApp> with WindowListener {
  late final TroveController _controller = widget.controller ?? TroveController();
  final GlobalKey<NavigatorState> _navigatorKey = GlobalKey<NavigatorState>();
  late final DesktopIpc _ipc = DesktopIpc(onCommand: _handleIpcCommand);
  bool _booted = false;

  @override
  void initState() {
    super.initState();
    unawaited(_boot());
  }

  Future<void> _boot() async {
    if (!Platform.isAndroid) {
      try {
        await windowManager.ensureInitialized();
        final Size screen = _logicalScreenSize();
        final Size size = widget.captureMode
            ? Size((screen.width * 0.62).clamp(400, 680), 300)
            : Size((screen.width * 0.92).clamp(380, 1280), (screen.height * 0.9).clamp(480, 860));
        final WindowOptions options = WindowOptions(
          size: size,
          minimumSize: widget.captureMode ? const Size(420, 200) : Size((screen.width * 0.34).clamp(360, 520), (screen.height * 0.55).clamp(420, 620)),
          center: true,
          title: widget.captureMode ? 'Trove — quick capture' : 'Trove',
          titleBarStyle: TitleBarStyle.normal,
          backgroundColor: Colors.transparent,
          skipTaskbar: false,
          alwaysOnTop: widget.captureMode,
        );
        await windowManager.waitUntilReadyToShow(options, () async {
          await windowManager.show();
          await windowManager.focus();
        });
        windowManager.addListener(this);
        // Running from a keybinding should not steal focus back forever.
        if (widget.captureMode) {
          await windowManager.setAlwaysOnTop(true);
        } else {
          await _becomePrimary();
        }
      } catch (_) {}
    }
    await _controller.boot();
    if (mounted) {
      setState(() => _booted = true);
    }
  }

  /// The usable size of the primary display in logical pixels.
  Size _logicalScreenSize() {
    try {
      final Iterable<ui.Display> displays = WidgetsBinding.instance.platformDispatcher.displays;
      if (displays.isNotEmpty) {
        final ui.Display display = displays.first;
        final double ratio = display.devicePixelRatio <= 0 ? 1 : display.devicePixelRatio;
        return Size(display.size.width / ratio, display.size.height / ratio);
      }
    } catch (_) {}
    return const Size(1280, 800);
  }

  /// Handle commands forwarded by a second launch or by the `trove` CLI:
  /// `show` reveals the window, `capture` adds a quick-capture sheet on top.
  void _handleIpcCommand(String command, Map<String, dynamic> args) {
    switch (command) {
      case 'show':
        unawaited(_revealWindow());
        break;
      case 'capture':
        unawaited(_revealWindow(capture: true));
        break;
      case 'sync':
        unawaited(_controller.engine?.sync?.syncNow() ?? Future<void>.value());
        break;
      default:
        break;
    }
  }

  Future<void> _revealWindow({bool capture = false}) async {
    if (!Platform.isAndroid) {
      try {
        await windowManager.show();
        await windowManager.focus();
      } catch (_) {}
    }
    if (!capture) {
      return;
    }
    final BuildContext? context = _navigatorKey.currentContext;
    if (context == null || _controller.engine == null) {
      return;
    }
    if (!context.mounted) {
      return;
    }
    await showDialog<void>(
      context: context,
      barrierDismissible: true,
      builder: (BuildContext context) => QuickCaptureDialog(controller: _controller),
    );
  }

  /// Register the single-instance socket so a second launch focuses this window
  /// (and `trove capture` can pop the quick-capture strip).
  Future<void> _becomePrimary() async {
    final bool primary = await _ipc.tryBecomePrimary();
    if (!primary) {
      return;
    }
  }

  @override
  void onWindowClose() async {
    final bool keepAlive = !Platform.isAndroid && _controller.settings.closeToBackground;
    if (keepAlive && _controller.engine != null) {
      // Hiding instead of quitting keeps the sync server reachable, which is
      // what makes "open the laptop and everything is already there" work.
      await windowManager.hide();
      await NativeToast.show('Trove is still running in the background. Launch it again to reopen.');
      return;
    }
    await _controller.shutdown();
    exit(0);
  }

  @override
  void dispose() {
    if (!Platform.isAndroid) {
      windowManager.removeListener(this);
    }
    unawaited(_ipc.dispose());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return TroveScope(
      controller: _controller,
      child: AnimatedBuilder(
        animation: _controller,
        builder: (BuildContext context, _) {
          final AppState state = _controller.appState;
          return MaterialApp(
            title: 'Trove',
            navigatorKey: _navigatorKey,
            debugShowCheckedModeBanner: false,
            theme: TroveTheme.light(),
            darkTheme: TroveTheme.dark(),
            themeMode: _themeMode,
            home: _home(state),
          );
        },
      ),
    );
  }

  ThemeMode get _themeMode {
    final String mode = _booted ? _controller.settings.themeMode : 'system';
    switch (mode) {
      case 'dark':
        return ThemeMode.dark;
      case 'light':
        return ThemeMode.light;
      default:
        return ThemeMode.system;
    }
  }

  Widget _home(AppState state) {
    if (!_booted) {
      return const _SplashScreen();
    }
    if (state.error != null) {
      return _ErrorScreen(message: state.error!);
    }
    if (!state.ready) {
      return OnboardingView(controller: _controller);
    }
    return HomeShell(controller: _controller, captureMode: widget.captureMode);
  }
}

/// Minimal splash: the mark on the theme background, no spinner theatre.
class _SplashScreen extends StatelessWidget {
  const _SplashScreen();

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            const _PulseMark(),
            const SizedBox(height: 18),
            Text('Trove', style: Theme.of(context).textTheme.titleMedium?.copyWith(letterSpacing: 2)),
          ],
        ),
      ),
    );
  }
}

class _PulseMark extends StatefulWidget {
  const _PulseMark();

  @override
  State<_PulseMark> createState() => _PulseMarkState();
}

class _PulseMarkState extends State<_PulseMark> with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(vsync: this, duration: const Duration(milliseconds: 1600))..repeat(reverse: true);

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _controller,
      builder: (BuildContext context, Widget? child) {
        return Transform.scale(scale: 0.94 + 0.06 * _controller.value, child: child);
      },
      child: const TroveMark(size: 72),
    );
  }
}

class _ErrorScreen extends StatelessWidget {
  const _ErrorScreen({required this.message});

  final String message;

  @override
  Widget build(BuildContext context) {
    final ColorScheme scheme = Theme.of(context).colorScheme;
    return Scaffold(
      body: Center(
        child: Padding(
          padding: const EdgeInsets.all(28),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Icon(Icons.error_outline_rounded, size: 46, color: scheme.error),
              const SizedBox(height: 14),
              Text('Trove could not start', style: Theme.of(context).textTheme.titleMedium),
              const SizedBox(height: 8),
              SelectableText(
                message,
                style: Theme.of(context).textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                textAlign: TextAlign.center,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Small helper so the app can show a native notification without importing the
/// platform layer everywhere.
class NativeToast {
  const NativeToast._();

  static Future<void> show(String message) async {
    if (Platform.isLinux) {
      try {
        await Process.run('notify-send', <String>['-a', 'Trove', 'Trove', message]);
      } catch (_) {}
    }
  }
}
