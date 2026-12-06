import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:mobile_scanner/mobile_scanner.dart';

/// Camera scanner for Trove pairing codes.
///
/// Shared by the first-run "join a vault" flow and by the pairing screen, so a
/// phone can scan a code at any time, not only before the vault exists.
class QrScanScreen extends StatefulWidget {
  const QrScanScreen({super.key});

  @override
  State<QrScanScreen> createState() => _QrScanScreenState();
}

class _QrScanScreenState extends State<QrScanScreen> {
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

/// Opens the scanner and returns the pairing code, or null if cancelled.
Future<String?> scanPairingCode(BuildContext context) {
  return Navigator.of(context).push<String>(
    MaterialPageRoute<String>(builder: (BuildContext context) => const QrScanScreen()),
  );
}
