import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:mobile_scanner/mobile_scanner.dart';

import '../../app_controller.dart';
import '../../ui/theme.dart';
import '../../ui/widgets/common.dart';

/// First run: create a vault, or join the one that already exists on another
/// device. Deliberately two doors and no sign-up form — there is no account,
/// no email, no password to forget.
class OnboardingView extends StatefulWidget {
  const OnboardingView({super.key, required this.controller});

  final TroveController controller;

  @override
  State<OnboardingView> createState() => _OnboardingViewState();
}

class _OnboardingViewState extends State<OnboardingView> {
  bool _busy = false;
  String? _error;

  Future<void> _createVault() async {
    final String? name = await _askDeviceName(title: 'Name this device', hint: 'e.g. Sri’s laptop');
    if (name == null) {
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.controller.createVault(deviceName: name);
    } catch (e) {
      setState(() => _error = '$e');
    } finally {
      if (mounted) {
        setState(() => _busy = false);
      }
    }
  }

  Future<void> _joinVault({String? presetCode}) async {
    final String? code = presetCode ?? await _askPairingCode();
    if (code == null || code.trim().isEmpty) {
      return;
    }
    final String? name = await _askDeviceName(title: 'Name this device', hint: 'e.g. My phone');
    if (name == null) {
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.controller.joinVault(deviceName: name, payload: code);
    } catch (e) {
      setState(() => _error = e.toString().replaceFirst('FormatException: ', ''));
    } finally {
      if (mounted) {
        setState(() => _busy = false);
      }
    }
  }

  Future<String?> _askDeviceName({required String title, required String hint}) async {
    final TextEditingController field = TextEditingController(text: _defaultDeviceName());
    final String? result = await showDialog<String>(
      context: context,
      builder: (BuildContext context) => AlertDialog(
        title: Text(title),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            TextField(
              controller: field,
              autofocus: true,
              textCapitalization: TextCapitalization.words,
              decoration: InputDecoration(hintText: hint),
              onSubmitted: (String value) => Navigator.of(context).pop(value.trim()),
            ),
            const SizedBox(height: 10),
            Text(
              'Shown on your other devices so you can tell them apart.',
              style: Theme.of(context).textTheme.bodySmall?.copyWith(color: Theme.of(context).colorScheme.onSurfaceVariant),
            ),
          ],
        ),
        actions: <Widget>[
          TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('Cancel')),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(field.text.trim().isEmpty ? _defaultDeviceName() : field.text.trim()),
            child: const Text('Continue'),
          ),
        ],
      ),
    );
    field.dispose();
    return result;
  }

  String _defaultDeviceName() {
    if (widget.controller.isAndroid) {
      return 'My phone';
    }
    return 'My computer';
  }

  Future<String?> _askPairingCode() async {
    final TextEditingController field = TextEditingController();
    return showModalBottomSheet<String>(
      context: context,
      isScrollControlled: true,
      builder: (BuildContext context) {
        final ColorScheme scheme = Theme.of(context).colorScheme;
        return Padding(
          padding: EdgeInsets.only(bottom: MediaQuery.of(context).viewInsets.bottom),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(20, 18, 20, 26),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                Row(
                  children: <Widget>[
                    Text('Join a vault', style: Theme.of(context).textTheme.titleLarge),
                    const Spacer(),
                    IconButton(onPressed: () => Navigator.of(context).pop(), icon: const Icon(Icons.close_rounded)),
                  ],
                ),
                const SizedBox(height: 4),
                Text(
                  'On the device that already has your vault, open Settings → Devices → Pair a device, then paste the code here.',
                  style: Theme.of(context).textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                ),
                const SizedBox(height: 16),
                TextField(
                  controller: field,
                  autofocus: true,
                  minLines: 3,
                  maxLines: 6,
                  style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
                  decoration: const InputDecoration(hintText: 'TROVE1:…'),
                ),
                const SizedBox(height: 14),
                Row(
                  children: <Widget>[
                    if (widget.controller.isAndroid)
                      Expanded(
                        child: OutlinedButton.icon(
                          onPressed: () async {
                            final String? scanned = await Navigator.of(context).push<String>(
                              MaterialPageRoute<String>(builder: (BuildContext context) => const _QrScanScreen()),
                            );
                            if (scanned != null && context.mounted) {
                              Navigator.of(context).pop(scanned);
                            }
                          },
                          icon: const Icon(Icons.qr_code_scanner_rounded, size: 18),
                          label: const Text('Scan QR'),
                        ),
                      ),
                    if (widget.controller.isAndroid) const SizedBox(width: 10),
                    Expanded(
                      flex: 2,
                      child: FilledButton(
                        onPressed: () => Navigator.of(context).pop(field.text.trim()),
                        child: const Text('Join'),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final ColorScheme scheme = Theme.of(context).colorScheme;
    final TextTheme text = Theme.of(context).textTheme;
    final bool wide = MediaQuery.of(context).size.width >= 860;

    return Scaffold(
      body: Stack(
        children: <Widget>[
          const Positioned.fill(child: _AuroraBackground()),
          SafeArea(
            child: Center(
              child: SingleChildScrollView(
                padding: const EdgeInsets.all(28),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 980),
                  child: wide
                      ? Row(
                          crossAxisAlignment: CrossAxisAlignment.center,
                          children: <Widget>[
                            Expanded(child: _brand(scheme, text)),
                            const SizedBox(width: 48),
                            Expanded(child: _actions(scheme, text)),
                          ],
                        )
                      : Column(
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: <Widget>[
                            _brand(scheme, text),
                            const SizedBox(height: 28),
                            _actions(scheme, text),
                          ],
                        ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _brand(ColorScheme scheme, TextTheme text) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        const TroveMark(size: 76),
        const SizedBox(height: 22),
        Text(
          'Your private trove',
          style: text.displaySmall?.copyWith(fontWeight: FontWeight.w700, height: 1.05),
        ),
        const SizedBox(height: 12),
        Text(
          'Notes, photos, links and files — kept on your own devices and synced directly between them. No account, no server, no waiting for an app to load.',
          style: text.bodyLarge?.copyWith(color: scheme.onSurfaceVariant, height: 1.45),
        ),
        const SizedBox(height: 26),
        for (final (String, String, String) row in <(String, String, String)>[
          ('⚡', 'Opens instantly', 'Local-first. No network needed to read your own notes.'),
          ('🔒', 'Yours only', 'End-to-end encrypted device-to-device sync.'),
          ('🛰', 'No server', 'Works over your home Wi-Fi or Tailscale, even offline.'),
        ])
          Padding(
              padding: const EdgeInsets.only(bottom: 14),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Container(
                    width: 34,
                    height: 34,
                    alignment: Alignment.center,
                    decoration: BoxDecoration(
                      color: scheme.surfaceContainerHigh,
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Text(row.$1, style: const TextStyle(fontSize: 16)),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        Text(row.$2, style: text.titleSmall),
                        const SizedBox(height: 2),
                        Text(row.$3, style: text.bodySmall?.copyWith(color: scheme.onSurfaceVariant)),
                      ],
                    ),
                  ),
                ],
              ),
            ),
      ],
    );
  }

  Widget _actions(ColorScheme scheme, TextTheme text) {
    return Container(
      padding: const EdgeInsets.all(22),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerLow.withValues(alpha: 0.86),
        borderRadius: BorderRadius.circular(26),
        border: Border.all(color: scheme.outlineVariant.withValues(alpha: 0.7)),
        boxShadow: <BoxShadow>[
          BoxShadow(color: scheme.shadow.withValues(alpha: 0.18), blurRadius: 40, offset: const Offset(0, 18)),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Text('Get started', style: text.titleMedium),
          const SizedBox(height: 6),
          Text(
            'First device creates the vault. Every other device joins with a pairing code.',
            style: text.bodySmall?.copyWith(color: scheme.onSurfaceVariant, height: 1.4),
          ),
          const SizedBox(height: 20),
          SizedBox(
            height: 52,
            child: FilledButton(
              onPressed: _busy ? null : _createVault,
              style: FilledButton.styleFrom(
                backgroundColor: Colors.transparent,
                shadowColor: Colors.transparent,
                padding: EdgeInsets.zero,
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
              ),
              child: Ink(
                decoration: BoxDecoration(
                  gradient: TroveTheme.bubbleGradient(Theme.of(context).brightness),
                  borderRadius: BorderRadius.circular(16),
                ),
                child: Center(
                  child: _busy
                      ? const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white))
                      : const Text('Create my vault', style: TextStyle(fontWeight: FontWeight.w600, fontSize: 15, color: Colors.white)),
                ),
              ),
            ),
          ),
          const SizedBox(height: 10),
          SizedBox(
            height: 52,
            child: OutlinedButton.icon(
              onPressed: _busy ? null : () => _joinVault(),
              icon: const Icon(Icons.qr_code_2_rounded, size: 19),
              label: const Text('Join an existing vault'),
            ),
          ),
          if (_error != null) ...<Widget>[
            const SizedBox(height: 14),
            Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: scheme.errorContainer,
                borderRadius: BorderRadius.circular(12),
              ),
              child: Text(
                _error!,
                style: text.bodySmall?.copyWith(color: scheme.onErrorContainer),
              ),
            ),
          ],
          const SizedBox(height: 16),
          Text(
            'Nothing leaves your devices unless another device you paired asks for it.',
            style: text.labelSmall?.copyWith(color: scheme.onSurfaceVariant, height: 1.4),
          ),
        ],
      ),
    );
  }
}

/// Slow drifting gradient blobs. Cheap: two animated circles, no shaders.
class _AuroraBackground extends StatefulWidget {
  const _AuroraBackground();

  @override
  State<_AuroraBackground> createState() => _AuroraBackgroundState();
}

class _AuroraBackgroundState extends State<_AuroraBackground> with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(vsync: this, duration: const Duration(seconds: 22))..repeat(reverse: true);

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final ColorScheme scheme = Theme.of(context).colorScheme;
    return AnimatedBuilder(
      animation: _controller,
      builder: (BuildContext context, Widget? child) {
        final double t = _controller.value;
        return DecoratedBox(
          decoration: BoxDecoration(color: scheme.surface),
          child: Stack(
            children: <Widget>[
              Positioned(
                left: -120 + 60 * t,
                top: -140 + 40 * t,
                child: _blob(520, scheme.primary.withValues(alpha: 0.22)),
              ),
              Positioned(
                right: -160 - 40 * t,
                bottom: -180 + 30 * t,
                child: _blob(560, scheme.tertiary.withValues(alpha: 0.16)),
              ),
              Positioned(
                right: 80 - 50 * t,
                top: 60,
                child: _blob(280, scheme.secondary.withValues(alpha: 0.16)),
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _blob(double size, Color color) {
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        gradient: RadialGradient(colors: <Color>[color, color.withValues(alpha: 0)]),
      ),
    );
  }
}

/// Camera QR scan (Android only).
class _QrScanScreen extends StatefulWidget {
  const _QrScanScreen();

  @override
  State<_QrScanScreen> createState() => _QrScanScreenState();
}

class _QrScanScreenState extends State<_QrScanScreen> {
  final MobileScannerController _scanner = MobileScannerController(
    detectionSpeed: DetectionSpeed.noDuplicates,
    facing: CameraFacing.back,
  );
  bool _handled = false;

  @override
  void dispose() {
    _scanner.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black,
        foregroundColor: Colors.white,
        title: const Text('Scan pairing code'),
      ),
      body: Stack(
        fit: StackFit.expand,
        children: <Widget>[
          MobileScanner(
            controller: _scanner,
            onDetect: (BarcodeCapture capture) {
              if (_handled) {
                return;
              }
              for (final Barcode barcode in capture.barcodes) {
                final String? raw = barcode.rawValue;
                if (raw != null && raw.contains('TROVE1:')) {
                  _handled = true;
                  unawaited(_scanner.stop());
                  Navigator.of(context).pop(raw);
                  return;
                }
              }
            },
          ),
          Center(
            child: Container(
              width: 240,
              height: 240,
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(28),
                border: Border.all(color: Colors.white.withValues(alpha: 0.85), width: 2.5),
              ),
            ),
          ),
          const Positioned(
            left: 0,
            right: 0,
            bottom: 44,
            child: Text(
              'Point at the QR code on your other device',
              textAlign: TextAlign.center,
              style: TextStyle(color: Colors.white70, fontSize: 13),
            ),
          ),
        ],
      ),
    );
  }
}
