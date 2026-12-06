import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';

import '../../app_controller.dart';
import '../../core/media.dart';
import '../../core/models.dart';
import '../../platform/native.dart';
import '../chat/attachments.dart';

/// Full-screen, zoomable photo viewer.
///
/// Decrypts the full-resolution bytes on demand (the bubble only holds a
/// thumbnail), so opening a 40 MP photo does not cost memory until it is asked
/// for.
class ImageViewerScreen extends StatefulWidget {
  const ImageViewerScreen({
    super.key,
    required this.controller,
    required this.attachment,
    this.caption,
  });

  final TroveController controller;
  final Attachment attachment;
  final String? caption;

  @override
  State<ImageViewerScreen> createState() => _ImageViewerScreenState();
}

class _ImageViewerScreenState extends State<ImageViewerScreen> {
  Uint8List? _bytes;
  bool _loading = true;
  bool _failed = false;
  final TransformationController _transform = TransformationController();

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final Uint8List? bytes = await loadAttachmentBytes(widget.controller, widget.attachment.hash, maxBytes: 260 * 1024 * 1024);
    if (!mounted) {
      return;
    }
    setState(() {
      _bytes = bytes;
      _loading = false;
      _failed = bytes == null;
    });
  }

  @override
  void dispose() {
    _transform.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final String name = widget.attachment.name ?? 'Photo';
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black.withValues(alpha: 0.6),
        foregroundColor: Colors.white,
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Text(name, style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600)),
            if (widget.attachment.width != null && widget.attachment.height != null)
              Text(
                '${widget.attachment.width} × ${widget.attachment.height} · ${humanBytes(widget.attachment.size)}',
                style: const TextStyle(fontSize: 11, color: Colors.white70),
              ),
          ],
        ),
        actions: <Widget>[
          IconButton(
            tooltip: 'Open in system viewer',
            icon: const Icon(Icons.open_in_new_rounded),
            onPressed: () => openAttachmentExternally(widget.controller, widget.attachment),
          ),
          IconButton(
            tooltip: 'Save as…',
            icon: const Icon(Icons.download_rounded),
            onPressed: () => saveAttachmentAs(widget.controller, widget.attachment),
          ),
          IconButton(
            tooltip: 'Copy file',
            icon: const Icon(Icons.copy_rounded),
            onPressed: () async {
              final String? path = widget.attachment.name;
              if (path != null) {
                await Native.copyToClipboard(path);
              }
            },
          ),
        ],
      ),
      body: GestureDetector(
        onDoubleTap: () {
          _transform.value = _transform.value.isIdentity()
              ? (Matrix4.identity()..scale(2.2))
              : Matrix4.identity();
        },
        child: InteractiveViewer(
          transformationController: _transform,
          minScale: 1,
          maxScale: 6,
          boundaryMargin: const EdgeInsets.all(40),
          child: Center(
            child: _loading
                ? const CircularProgressIndicator(color: Colors.white)
                : _failed
                    ? const Padding(
                        padding: EdgeInsets.all(24),
                        child: Text(
                          'This photo has not arrived from your other device yet.',
                          style: TextStyle(color: Colors.white70),
                          textAlign: TextAlign.center,
                        ),
                      )
                    : Image.memory(
                        _bytes!,
                        fit: BoxFit.contain,
                        gaplessPlayback: true,
                        filterQuality: FilterQuality.high,
                      ),
          ),
        ),
      ),
      bottomNavigationBar: widget.caption == null || widget.caption!.isEmpty
          ? null
          : SafeArea(
              child: Container(
                width: double.infinity,
                padding: const EdgeInsets.fromLTRB(20, 14, 20, 18),
                color: Colors.black.withValues(alpha: 0.55),
                child: Text(
                  widget.caption!,
                  style: const TextStyle(color: Colors.white, fontSize: 14, height: 1.4),
                ),
              ),
            ),
    );
  }
}
