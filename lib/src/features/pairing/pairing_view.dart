import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../../app_controller.dart';
import '../../core/pairing.dart';
import '../../platform/native.dart';
import 'qr_scan.dart';

/// Device pairing.
///
/// The QR code contains the vault key, so it is treated like a password: only
/// generated after the user asks, expires after 15 minutes, and the screen says
/// plainly what it is.
class PairingView extends StatefulWidget {
  const PairingView({super.key, required this.controller});

  final TroveController controller;

  @override
  State<PairingView> createState() => _PairingViewState();
}

class _PairingViewState extends State<PairingView> {
  PairingPayload? _payload;
  bool _revealed = false;
  bool _loading = false;
  Timer? _ticker;

  @override
  void initState() {
    super.initState();
    _ticker = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted && _payload != null) {
        setState(() {});
      }
    });
  }

  @override
  void dispose() {
    _ticker?.cancel();
    super.dispose();
  }

  Future<void> _generate() async {
    setState(() => _loading = true);
    try {
      final PairingPayload payload = await widget.controller.currentPairingPayload();
      if (!mounted) {
        return;
      }
      setState(() {
        _payload = payload;
        _revealed = true;
        _loading = false;
      });
    } catch (e) {
      if (mounted) {
        setState(() => _loading = false);
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Could not create a pairing code: $e')));
      }
    }
  }


  /// Scan a code from another device and join that vault. Destructive on
  /// purpose-built warning: this device already has an identity, so the user has
  /// to confirm before we replace it.
  Future<void> _scanAndJoin() async {
    final String? scanned = await scanPairingCode(context);
    if (scanned == null || !mounted) {
      return;
    }
    final bool? confirmed = await showDialog<bool>(
      context: context,
      builder: (BuildContext context) => AlertDialog(
        title: const Text('Join this vault?'),
        content: const Text(
          'This device is already set up. Joining replaces its identity with the vault you just scanned; '
          'items already stored here stay in the old vault file but will no longer be shown.',
        ),
        actions: <Widget>[
          TextButton(onPressed: () => Navigator.of(context).pop(false), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.of(context).pop(true), child: const Text('Join')),
        ],
      ),
    );
    if (confirmed != true || !mounted) {
      return;
    }
    setState(() => _loading = true);
    try {
      await widget.controller.joinVault(
        deviceName: widget.controller.settings.deviceName,
        payload: scanned,
      );
      if (!mounted) {
        return;
      }
      Navigator.of(context).pop();
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Joined — syncing with the other device')),
      );
    } catch (e) {
      if (!mounted) {
        return;
      }
      setState(() => _loading = false);
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Could not join: $e')));
    }
  }

  @override
  Widget build(BuildContext context) {
    final ColorScheme scheme = Theme.of(context).colorScheme;
    final TextTheme text = Theme.of(context).textTheme;
    final PairingPayload? payload = _payload;

    return Scaffold(
      appBar: AppBar(title: const Text('Pair a device')),
      body: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(20, 8, 20, 40),
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 560),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                // Phones can also be the joining side, so offer the camera here
                // rather than only in the first-run flow.
                if (widget.controller.isAndroid) ...<Widget>[
                  Container(
                    padding: const EdgeInsets.all(16),
                    decoration: BoxDecoration(
                      color: scheme.surfaceContainerLow,
                      borderRadius: BorderRadius.circular(18),
                      border: Border.all(color: scheme.outlineVariant.withValues(alpha: 0.7)),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: <Widget>[
                        Row(
                          children: <Widget>[
                            Icon(Icons.qr_code_scanner_rounded, color: scheme.primary, size: 20),
                            const SizedBox(width: 10),
                            Expanded(
                              child: Text('Joining a vault instead?', style: text.titleSmall),
                            ),
                          ],
                        ),
                        const SizedBox(height: 6),
                        Text(
                          'Scan the code shown on the other device to bring this phone into that vault.',
                          style: text.bodySmall?.copyWith(color: scheme.onSurfaceVariant, height: 1.45),
                        ),
                        const SizedBox(height: 12),
                        FilledButton.icon(
                          onPressed: _loading ? null : _scanAndJoin,
                          icon: const Icon(Icons.qr_code_scanner_rounded, size: 18),
                          label: const Text('Scan QR code'),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 14),
                ],
                Container(
                  padding: const EdgeInsets.all(16),
                  decoration: BoxDecoration(
                    color: scheme.surfaceContainerLow,
                    borderRadius: BorderRadius.circular(18),
                    border: Border.all(color: scheme.outlineVariant.withValues(alpha: 0.7)),
                  ),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Icon(Icons.shield_outlined, color: scheme.primary, size: 20),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Text(
                          'This code is the key to your vault. Only show it to a screen you control — anyone who scans it can read everything.',
                          style: text.bodySmall?.copyWith(color: scheme.onSurfaceVariant, height: 1.45),
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 22),
                if (payload == null || !_revealed)
                  Column(
                    children: <Widget>[
                      Container(
                        height: 220,
                        decoration: BoxDecoration(
                          color: scheme.surfaceContainerLow,
                          borderRadius: BorderRadius.circular(20),
                          border: Border.all(color: scheme.outlineVariant.withValues(alpha: 0.7)),
                        ),
                        alignment: Alignment.center,
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: <Widget>[
                            const Icon(Icons.qr_code_2_rounded, size: 64, color: Colors.grey),
                            const SizedBox(height: 12),
                            Text('Code hidden', style: text.titleSmall),
                            const SizedBox(height: 4),
                            Text(
                              'Reveal it when you are ready to scan.',
                              style: text.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(height: 18),
                      SizedBox(
                        height: 50,
                        child: FilledButton.icon(
                          onPressed: _loading ? null : _generate,
                          icon: _loading
                              ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white))
                              : const Icon(Icons.qr_code_rounded),
                          label: const Text('Reveal pairing code'),
                        ),
                      ),
                    ],
                  )
                else
                  Column(
                    children: <Widget>[
                      Container(
                        padding: const EdgeInsets.all(18),
                        decoration: BoxDecoration(
                          color: Colors.white,
                          borderRadius: BorderRadius.circular(22),
                          border: Border.all(color: scheme.outlineVariant),
                        ),
                        child: QrImageView(
                          data: payload.encode(),
                          version: QrVersions.auto,
                          size: 260,
                          backgroundColor: Colors.white,
                          eyeStyle: const QrEyeStyle(eyeShape: QrEyeShape.circle, color: Colors.black),
                          dataModuleStyle: const QrDataModuleStyle(dataModuleShape: QrDataModuleShape.circle, color: Colors.black),
                        ),
                      ),
                      const SizedBox(height: 14),
                      Text(
                        'Expires in ${_remaining(payload)}',
                        style: text.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
                      ),
                      const SizedBox(height: 14),
                      Row(
                        children: <Widget>[
                          Expanded(
                            child: OutlinedButton.icon(
                              onPressed: () async {
                                await Native.copyToClipboard(payload.encode());
                                if (context.mounted) {
                                  ScaffoldMessenger.of(context).showSnackBar(
                                    const SnackBar(content: Text('Pairing code copied')),
                                  );
                                }
                              },
                              icon: const Icon(Icons.copy_rounded, size: 18),
                              label: const Text('Copy code'),
                            ),
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            child: FilledButton.icon(
                              onPressed: _generate,
                              icon: const Icon(Icons.refresh_rounded, size: 18),
                              label: const Text('New code'),
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                const SizedBox(height: 26),
                _step('1', 'On the other device, install Trove and choose “Join an existing vault”.'),
                _step('2', payload == null ? 'Reveal the code here.' : 'Scan this QR code (or paste the copied code).'),
                _step('3', 'Name that device. It will appear in your device list immediately.'),
                const SizedBox(height: 22),
                Container(
                  padding: const EdgeInsets.all(16),
                  decoration: BoxDecoration(
                    color: scheme.surfaceContainerLow,
                    borderRadius: BorderRadius.circular(18),
                    border: Border.all(color: scheme.outlineVariant.withValues(alpha: 0.7)),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Text('How devices reach each other', style: text.titleSmall),
                      const SizedBox(height: 8),
                      Text(
                        '• Same Wi-Fi: found automatically over the local network.\n'
                        '• Different networks: install Tailscale on both devices (free) and add the Tailscale name below in Settings → Devices.\n'
                        '• Nothing is routed through a server of ours — there is not one.',
                        style: text.bodySmall?.copyWith(color: scheme.onSurfaceVariant, height: 1.5),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  String _remaining(PairingPayload payload) {
    final Duration left = payload.expiresAt.difference(DateTime.now());
    if (left.isNegative) {
      return 'expired — generate a new one';
    }
    final int minutes = left.inMinutes;
    final int seconds = left.inSeconds % 60;
    return '$minutes:${seconds.toString().padLeft(2, '0')}';
  }

  Widget _step(String number, String text) {
    final ColorScheme scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Container(
            width: 24,
            height: 24,
            alignment: Alignment.center,
            decoration: BoxDecoration(color: scheme.primaryContainer, shape: BoxShape.circle),
            child: Text(
              number,
              style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: scheme.onPrimaryContainer),
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Padding(
              padding: const EdgeInsets.only(top: 2),
              child: Text(text, style: Theme.of(context).textTheme.bodyMedium?.copyWith(height: 1.4)),
            ),
          ),
        ],
      ),
    );
  }
}

/// Route helper.
Future<void> openPairing(BuildContext context, TroveController controller) {
  return Navigator.of(context).push<void>(
    MaterialPageRoute<void>(
      fullscreenDialog: true,
      builder: (BuildContext context) => PairingView(controller: controller),
    ),
  );
}
