import 'dart:async';
import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../../app_controller.dart';
import '../../core/models.dart';
import '../../platform/native.dart';
import '../../ui/theme.dart';

/// Message composer: text, attachments, drag & drop, and (on Android) voice
/// notes. Sending is optimistic — the message is written to the local database
/// first and the UI never waits for a network round trip, which is the whole
/// point of a local-first design.
class Composer extends StatefulWidget {
  const Composer({
    super.key,
    required this.controller,
    required this.collectionId,
    required this.onSent,
    this.initialText,
    this.onDraftConsumed,
  });

  final TroveController controller;
  final String collectionId;
  final void Function(TroveItem item) onSent;
  final String? initialText;
  final VoidCallback? onDraftConsumed;

  @override
  State<Composer> createState() => ComposerState();
}

class ComposerState extends State<Composer> {
  void requestFocus() => _focus.requestFocus();

  final TextEditingController _text = TextEditingController();
  final FocusNode _focus = FocusNode();
  bool _sending = false;
  bool _recording = false;
  Duration _recordElapsed = Duration.zero;
  Timer? _recordTimer;

  @override
  void initState() {
    super.initState();
    final String? initial = widget.initialText;
    if (initial != null && initial.isNotEmpty) {
      _text.text = initial;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _focus.requestFocus();
        _text.selection = TextSelection.collapsed(offset: _text.text.length);
        widget.onDraftConsumed?.call();
      });
    }
  }

  @override
  void dispose() {
    _recordTimer?.cancel();
    _text.dispose();
    _focus.dispose();
    super.dispose();
  }

  bool get _canSend => _text.text.trim().isNotEmpty && !_sending;

  Future<void> _send() async {
    final String value = _text.text;
    if (value.trim().isEmpty || _sending) {
      return;
    }
    setState(() => _sending = true);
    try {
      final TroveItem item = await widget.controller.requireEngine.addText(
        collectionId: widget.collectionId,
        text: value,
      );
      _text.clear();
      widget.onSent(item);
      _focus.requestFocus();
    } catch (e) {
      _toast('Could not save: $e');
    } finally {
      if (mounted) {
        setState(() => _sending = false);
      }
    }
  }

  Future<void> _attachFiles({bool imagesOnly = false}) async {
    try {
      final XTypeGroup group = imagesOnly
          ? const XTypeGroup(label: 'Photos & videos', extensions: <String>['jpg', 'jpeg', 'png', 'gif', 'webp', 'heic', 'heif', 'avif', 'bmp', 'mp4', 'mov', 'mkv', 'webm'])
          : const XTypeGroup(label: 'Any file');
      final List<XFile> files = await openFiles(acceptedTypeGroups: <XTypeGroup>[group]);
      if (files.isEmpty) {
        return;
      }
      await _sendFiles(files);
    } catch (e) {
      _toast('Could not open picker: $e');
    }
  }

  /// Accept files from the picker or from a drag & drop.
  Future<void> _sendFiles(List<XFile> files) async {
    if (files.isEmpty) {
      return;
    }
    setState(() => _sending = true);
    try {
      final List<File> local = <File>[];
      final List<XFile> remote = <XFile>[];
      for (final XFile file in files) {
        if (file.path.startsWith('content://') || file.path.isEmpty) {
          remote.add(file);
        } else {
          local.add(File(file.path));
        }
      }
      if (local.isNotEmpty) {
        await widget.controller.requireEngine.addFiles(
          collectionId: widget.collectionId,
          files: local,
        );
      }
      for (final XFile file in remote) {
        final bytes = await file.readAsBytes();
        await widget.controller.requireEngine.addBytes(
          collectionId: widget.collectionId,
          bytes: bytes,
          fileName: file.name,
        );
      }
      widget.onSent(await _latest());
    } catch (e) {
      _toast('Could not attach: $e');
    } finally {
      if (mounted) {
        setState(() => _sending = false);
      }
    }
  }

  Future<TroveItem> _latest() async {
    final List<TroveItem> items = widget.controller.requireEngine.itemsInCollection(widget.collectionId, limit: 1);
    return items.isEmpty ? Future<TroveItem>.error(StateError('empty')) : Future<TroveItem>.value(items.first);
  }

  // --- voice notes (Android) -------------------------------------------------

  Future<void> _startRecording() async {
    if (!widget.controller.isAndroid) {
      _toast('Voice notes are recorded on the phone. On desktop, drag in an audio file.');
      return;
    }
    try {
      await Native.startVoiceRecording();
      setState(() {
        _recording = true;
        _recordElapsed = Duration.zero;
      });
      _recordTimer = Timer.periodic(const Duration(seconds: 1), (_) {
        if (mounted) {
          setState(() => _recordElapsed += const Duration(seconds: 1));
        }
      });
    } catch (e) {
      _toast('Microphone unavailable: $e');
    }
  }

  Future<void> _stopRecording({required bool send}) async {
    _recordTimer?.cancel();
    _recordTimer = null;
    if (!_recording) {
      return;
    }
    setState(() => _recording = false);
    try {
      final Map<String, dynamic>? result = await Native.stopVoiceRecording(send: send);
      if (!send) {
        return;
      }
      final String? path = result?['path'] as String?;
      final int durationMs = (result?['durationMs'] as num?)?.toInt() ?? _recordElapsed.inMilliseconds;
      if (path == null) {
        return;
      }
      final File file = File(path);
      if (!await file.exists()) {
        return;
      }
      await widget.controller.requireEngine.addFiles(
        collectionId: widget.collectionId,
        files: <File>[file],
        forceKind: ItemKind.audio,
        durationMs: durationMs,
      );
      widget.onSent(await _latest());
    } catch (e) {
      _toast('Could not save voice note: $e');
    }
  }

  void _toast(String message) {
    if (!mounted) {
      return;
    }
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(message)));
  }

  @override
  Widget build(BuildContext context) {
    final ColorScheme scheme = Theme.of(context).colorScheme;
    final bool desktop = !widget.controller.isAndroid;

    if (_recording) {
      return _recordingBar(scheme);
    }

    return Container(
      padding: const EdgeInsets.fromLTRB(10, 8, 10, 10),
      decoration: BoxDecoration(
        color: scheme.surface,
        border: Border(top: BorderSide(color: scheme.outlineVariant.withValues(alpha: 0.5))),
      ),
      child: SafeArea(
        top: false,
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.end,
          children: <Widget>[
            _CircleButton(
              icon: Icons.add_rounded,
              tooltip: 'Attach',
              onTap: _sending ? null : () => _showAttachMenu(),
            ),
            const SizedBox(width: 6),
            Expanded(
              child: Container(
                constraints: const BoxConstraints(minHeight: 46, maxHeight: 190),
                decoration: BoxDecoration(
                  color: scheme.surfaceContainerHigh,
                  borderRadius: BorderRadius.circular(23),
                ),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.end,
                  children: <Widget>[
                    Expanded(
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 16),
                        child: TextField(
                          controller: _text,
                          focusNode: _focus,
                          minLines: 1,
                          maxLines: 6,
                          textCapitalization: TextCapitalization.sentences,
                          keyboardType: TextInputType.multiline,
                          textInputAction: desktop ? TextInputAction.newline : TextInputAction.newline,
                          style: Theme.of(context).textTheme.bodyLarge,
                          onChanged: (_) => setState(() {}),
                          onSubmitted: (_) => _send(),
                          decoration: InputDecoration(
                            hintText: 'Write something…',
                            hintStyle: Theme.of(context).textTheme.bodyLarge?.copyWith(color: scheme.onSurfaceVariant.withValues(alpha: 0.7)),
                            border: InputBorder.none,
                            enabledBorder: InputBorder.none,
                            focusedBorder: InputBorder.none,
                            isDense: true,
                            filled: false,
                            contentPadding: const EdgeInsets.symmetric(vertical: 13),
                          ),
                        ),
                      ),
                    ),
                    if (widget.controller.isAndroid)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 6, right: 4),
                        child: IconButton(
                          onPressed: _sending ? null : _startRecording,
                          icon: Icon(Icons.mic_none_rounded, color: scheme.onSurfaceVariant),
                          tooltip: 'Hold to record',
                        ),
                      ),
                  ],
                ),
              ),
            ),
            const SizedBox(width: 8),
            _SendButton(enabled: _canSend, onTap: _send, busy: _sending),
          ],
        ),
      ),
    );
  }

  Widget _recordingBar(ColorScheme scheme) {
    return Container(
      padding: const EdgeInsets.fromLTRB(14, 10, 14, 10),
      decoration: BoxDecoration(color: scheme.surface),
      child: SafeArea(
        top: false,
        child: Row(
          children: <Widget>[
            const SyncPulseDot(),
            const SizedBox(width: 10),
            Text('Recording ${_format(_recordElapsed)}', style: Theme.of(context).textTheme.bodyMedium),
            const Spacer(),
            TextButton(
              onPressed: () => _stopRecording(send: false),
              child: const Text('Cancel'),
            ),
            const SizedBox(width: 6),
            FilledButton.icon(
              onPressed: () => _stopRecording(send: true),
              icon: const Icon(Icons.send_rounded, size: 16),
              label: const Text('Send'),
            ),
          ],
        ),
      ),
    );
  }

  String _format(Duration d) {
    final String m = d.inMinutes.toString().padLeft(2, '0');
    final String s = (d.inSeconds % 60).toString().padLeft(2, '0');
    return '$m:$s';
  }

  Future<void> _showAttachMenu() async {
    final String? choice = await showModalBottomSheet<String>(
      context: context,
      builder: (BuildContext context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            ListTile(
              leading: const Icon(Icons.photo_library_outlined),
              title: const Text('Photos & videos'),
              onTap: () => Navigator.of(context).pop('media'),
            ),
            ListTile(
              leading: const Icon(Icons.insert_drive_file_outlined),
              title: const Text('Any file'),
              onTap: () => Navigator.of(context).pop('file'),
            ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
    if (choice == 'media') {
      await _attachFiles(imagesOnly: true);
    } else if (choice == 'file') {
      await _attachFiles();
    }
  }

  /// Exposed so drag & drop in the chat view can reuse the send path.
  Future<void> acceptDroppedFiles(List<XFile> files) => _sendFiles(files);
}

class _CircleButton extends StatelessWidget {
  const _CircleButton({required this.icon, this.onTap, this.tooltip});

  final IconData icon;
  final VoidCallback? onTap;
  final String? tooltip;

  @override
  Widget build(BuildContext context) {
    final ColorScheme scheme = Theme.of(context).colorScheme;
    return Tooltip(
      message: tooltip ?? '',
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(23),
        child: Container(
          width: 46,
          height: 46,
          alignment: Alignment.center,
          decoration: BoxDecoration(color: scheme.surfaceContainerHigh, shape: BoxShape.circle),
          child: Icon(icon, size: 22, color: scheme.onSurfaceVariant),
        ),
      ),
    );
  }
}

class _SendButton extends StatelessWidget {
  const _SendButton({required this.enabled, required this.onTap, required this.busy});

  final bool enabled;
  final VoidCallback onTap;
  final bool busy;

  @override
  Widget build(BuildContext context) {
    final LinearGradient gradient = TroveTheme.bubbleGradient(Theme.of(context).brightness);
    return AnimatedOpacity(
      duration: const Duration(milliseconds: 120),
      opacity: enabled ? 1 : 0.45,
      child: InkWell(
        onTap: enabled ? onTap : null,
        borderRadius: BorderRadius.circular(23),
        child: Container(
          width: 46,
          height: 46,
          decoration: BoxDecoration(gradient: gradient, shape: BoxShape.circle),
          alignment: Alignment.center,
          child: busy
              ? const SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white),
                )
              : const Icon(Icons.arrow_upward_rounded, color: Colors.white, size: 22),
        ),
      ),
    );
  }
}

class SyncPulseDot extends StatefulWidget {
  const SyncPulseDot({super.key});

  @override
  State<SyncPulseDot> createState() => _SyncPulseDotState();
}

class _SyncPulseDotState extends State<SyncPulseDot> with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(vsync: this, duration: const Duration(milliseconds: 900))..repeat(reverse: true);

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return FadeTransition(
      opacity: Tween<double>(begin: 0.35, end: 1).animate(_controller),
      child: Container(
        width: 10,
        height: 10,
        decoration: const BoxDecoration(color: Color(0xFFFF5A5A), shape: BoxShape.circle),
      ),
    );
  }
}

/// Kept for parity with the desktop drag&drop path; names the drop payload.
String describeDroppedFile(XFile file) => p.basename(file.path);
