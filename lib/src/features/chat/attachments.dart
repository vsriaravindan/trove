import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:file_selector/file_selector.dart';
import 'package:just_audio/just_audio.dart';
import 'package:material_ui/material_ui.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../app_controller.dart';
import '../../core/link_preview.dart';
import '../../core/media.dart';
import '../../core/models.dart';
import '../../platform/native.dart';
import '../../ui/thumb_cache.dart';

/// Loads decrypted attachment bytes for display.
Future<Uint8List?> loadAttachmentBytes(
  TroveController controller,
  String hash, {
  int maxBytes = 120 * 1024 * 1024,
}) async {
  try {
    return await controller.requireEngine.blobs.readBytes(hash, maxBytes: maxBytes);
  } catch (_) {
    return null;
  }
}

/// Hands an attachment to the OS (video, documents, audio on desktop).
Future<bool> openAttachmentExternally(TroveController controller, Attachment attachment) async {
  try {
    final File file = await controller.requireEngine.blobs.extractToTemp(
      attachment.hash,
      fileName: attachment.name ?? 'file',
    );
    return await Native.openExternal(file);
  } catch (e) {
    return false;
  }
}

/// Saves a decrypted attachment wherever the user chooses.
Future<bool> saveAttachmentAs(TroveController controller, Attachment attachment) async {
  try {
    final FileSaveLocation? location = await getSaveLocation(
      suggestedName: attachment.name ?? 'trove-file',
    );
    if (location == null) {
      return false;
    }
    final Uint8List bytes = await controller.requireEngine.blobs.readBytes(attachment.hash);
    await File(location.path).writeAsBytes(bytes, flush: true);
    return true;
  } catch (_) {
    return false;
  }
}

/// Image bubble: shows the cached thumbnail, opens the viewer on tap.
class ImageAttachmentTile extends StatelessWidget {
  const ImageAttachmentTile({
    super.key,
    required this.controller,
    required this.attachment,
    required this.onTap,
    this.maxWidth = 320,
    this.maxHeight = 380,
  });

  final TroveController controller;
  final Attachment attachment;
  final VoidCallback onTap;
  final double maxWidth;
  final double maxHeight;

  @override
  Widget build(BuildContext context) {
    final ColorScheme scheme = Theme.of(context).colorScheme;
    final double aspect = (attachment.width != null && attachment.height != null && attachment.height! > 0)
        ? attachment.width! / attachment.height!
        : 4 / 3;
    final double width = (aspect >= 1 ? maxWidth : maxWidth * 0.72).clamp(120, maxWidth);
    final double height = (width / aspect).clamp(90, maxHeight);

    if (attachment.status != AttachmentStatus.ready) {
      return _PendingTile(width: width, height: height, label: 'Transferring photo…');
    }

    return GestureDetector(
      onTap: onTap,
      child: ClipRRect(
        borderRadius: BorderRadius.circular(14),
        child: SizedBox(
          width: width,
          height: height,
          child: FutureBuilder<Uint8List?>(
            future: controller.thumbs.thumbnail(attachment.hash),
            builder: (BuildContext context, AsyncSnapshot<Uint8List?> snapshot) {
              final Uint8List? bytes = snapshot.data;
              if (bytes != null) {
                return Image.memory(
                  bytes,
                  fit: BoxFit.cover,
                  gaplessPlayback: true,
                  filterQuality: FilterQuality.medium,
                );
              }
              return Container(
                color: scheme.surfaceContainerHighest,
                alignment: Alignment.center,
                child: snapshot.connectionState == ConnectionState.waiting
                    ? const SizedBox(width: 22, height: 22, child: CircularProgressIndicator(strokeWidth: 2))
                    : Icon(Icons.image_outlined, color: scheme.onSurfaceVariant, size: 28),
              );
            },
          ),
        ),
      ),
    );
  }
}

class _PendingTile extends StatelessWidget {
  const _PendingTile({required this.width, required this.height, required this.label});

  final double width;
  final double height;
  final String label;

  @override
  Widget build(BuildContext context) {
    final ColorScheme scheme = Theme.of(context).colorScheme;
    return Container(
      width: width,
      height: height,
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(14),
      ),
      alignment: Alignment.center,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2, color: scheme.primary)),
          const SizedBox(height: 8),
          Text(label, style: Theme.of(context).textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant)),
        ],
      ),
    );
  }
}

/// File / document bubble.
class FileAttachmentTile extends StatelessWidget {
  const FileAttachmentTile({
    super.key,
    required this.controller,
    required this.attachment,
    required this.onOpen,
  });

  final TroveController controller;
  final Attachment attachment;
  final Future<void> Function() onOpen;

  @override
  Widget build(BuildContext context) {
    final ColorScheme scheme = Theme.of(context).colorScheme;
    final IconData icon = switch (attachment.mime ?? '') {
      final String m when m.startsWith('application/pdf') => Icons.picture_as_pdf_outlined,
      final String m when m.startsWith('video/') => Icons.movie_outlined,
      final String m when m.startsWith('application/zip') || m.contains('rar') => Icons.folder_zip_outlined,
      final String m when m.startsWith('text/') => Icons.description_outlined,
      final String m when m.contains('android.package') => Icons.android_rounded,
      _ => Icons.insert_drive_file_outlined,
    };
    return InkWell(
      onTap: onOpen,
      borderRadius: BorderRadius.circular(12),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 4),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Container(
              width: 40,
              height: 40,
              decoration: BoxDecoration(
                color: Colors.white.withValues(alpha: 0.16),
                borderRadius: BorderRadius.circular(11),
              ),
              child: Icon(icon, size: 20, color: Colors.white),
            ),
            const SizedBox(width: 10),
            Flexible(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  Text(
                    attachment.name ?? 'File',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w600, fontSize: 13.5),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    humanBytes(attachment.size),
                    style: TextStyle(color: Colors.white.withValues(alpha: 0.75), fontSize: 11),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 6),
            if (attachment.status != AttachmentStatus.ready)
              SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2, color: scheme.onPrimary.withValues(alpha: 0.8)))
            else
              Icon(Icons.download_rounded, size: 18, color: Colors.white.withValues(alpha: 0.8)),
          ],
        ),
      ),
    );
  }
}

/// Video bubble: a poster with a play badge; playback is handed to the system
/// player so we do not ship a video decoder.
class VideoAttachmentTile extends StatelessWidget {
  const VideoAttachmentTile({
    super.key,
    required this.controller,
    required this.attachment,
    required this.onOpen,
  });

  final TroveController controller;
  final Attachment attachment;
  final Future<void> Function() onOpen;

  @override
  Widget build(BuildContext context) {
    final ColorScheme scheme = Theme.of(context).colorScheme;
    return GestureDetector(
      onTap: onOpen,
      child: ClipRRect(
        borderRadius: BorderRadius.circular(14),
        child: Container(
          width: 300,
          height: 190,
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
              colors: <Color>[scheme.surfaceContainerHighest, scheme.surfaceContainerHigh],
            ),
          ),
          child: Stack(
            alignment: Alignment.center,
            children: <Widget>[
              Icon(Icons.movie_outlined, size: 46, color: scheme.onSurfaceVariant.withValues(alpha: 0.4)),
              Container(
                width: 54,
                height: 54,
                decoration: BoxDecoration(color: Colors.white.withValues(alpha: 0.92), shape: BoxShape.circle),
                child: const Icon(Icons.play_arrow_rounded, color: Colors.black, size: 32),
              ),
              Positioned(
                left: 10,
                bottom: 8,
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                  decoration: BoxDecoration(color: Colors.black.withValues(alpha: 0.55), borderRadius: BorderRadius.circular(8)),
                  child: Text(
                    attachment.durationMs != null
                        ? humanDuration(Duration(milliseconds: attachment.durationMs!))
                        : humanBytes(attachment.size),
                    style: const TextStyle(color: Colors.white, fontSize: 11),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Voice note bubble with an inline play button.
class AudioAttachmentTile extends StatefulWidget {
  const AudioAttachmentTile({
    super.key,
    required this.controller,
    required this.attachment,
    required this.accent,
  });

  final TroveController controller;
  final Attachment attachment;
  final Color accent;

  @override
  State<AudioAttachmentTile> createState() => _AudioAttachmentTileState();
}

class _AudioAttachmentTileState extends State<AudioAttachmentTile> {
  static AudioPlayer? _sharedPlayer;
  bool _playing = false;
  bool _loading = false;

  Future<void> _toggle() async {
    if (_loading) {
      return;
    }
    if (!widget.controller.isAndroid) {
      // Desktop ships no audio backend; the system player is better than a
      // half-working decoder.
      await openAttachmentExternally(widget.controller, widget.attachment);
      return;
    }
    setState(() => _loading = true);
    try {
      final AudioPlayer player = _sharedPlayer ??= AudioPlayer();
      if (_playing) {
        await player.pause();
        setState(() => _playing = false);
        return;
      }
      final File file = await widget.controller.requireEngine.blobs.extractToTemp(
        widget.attachment.hash,
        fileName: widget.attachment.name ?? 'voice-note.m4a',
      );
      await player.stop();
      await player.setFilePath(file.path);
      setState(() => _playing = true);
      unawaited(player.play().then((_) {
        if (mounted) {
          setState(() => _playing = false);
        }
      }));
    } catch (_) {
      await openAttachmentExternally(widget.controller, widget.attachment);
    } finally {
      if (mounted) {
        setState(() => _loading = false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final int durationMs = widget.attachment.durationMs ?? 0;
    return InkWell(
      onTap: _toggle,
      borderRadius: BorderRadius.circular(12),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 2),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Container(
              width: 38,
              height: 38,
              decoration: BoxDecoration(color: Colors.white.withValues(alpha: 0.18), shape: BoxShape.circle),
              child: _loading
                  ? const Padding(
                      padding: EdgeInsets.all(10),
                      child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white),
                    )
                  : Icon(_playing ? Icons.pause_rounded : Icons.play_arrow_rounded, color: Colors.white, size: 22),
            ),
            const SizedBox(width: 10),
            // Static waveform-like bars: honest decoration, no fake animation.
            Row(
              children: List<Widget>.generate(22, (int i) {
                final double h = 6 + ((i * 37) % 16).toDouble();
                return Container(
                  width: 2.6,
                  height: h,
                  margin: const EdgeInsets.symmetric(horizontal: 1.4),
                  decoration: BoxDecoration(
                    color: Colors.white.withValues(alpha: 0.55),
                    borderRadius: BorderRadius.circular(2),
                  ),
                );
              }),
            ),
            const SizedBox(width: 10),
            Text(
              durationMs > 0 ? humanDuration(Duration(milliseconds: durationMs)) : 'Audio',
              style: const TextStyle(color: Colors.white, fontSize: 11.5),
            ),
          ],
        ),
      ),
    );
  }
}

/// Link preview card.
class LinkAttachmentTile extends StatelessWidget {
  const LinkAttachmentTile({
    super.key,
    required this.controller,
    required this.item,
  });

  final TroveController controller;
  final TroveItem item;

  Future<void> _open() async {
    final String? url = item.meta['linkUrl'] as String?;
    if (url == null) {
      return;
    }
    final Uri? uri = Uri.tryParse(url);
    if (uri == null) {
      return;
    }
    if (!await launchUrl(uri, mode: LaunchMode.externalApplication)) {
      await Native.copyToClipboard(url);
    }
  }

  @override
  Widget build(BuildContext context) {
    final String? title = item.meta['linkTitle'] as String?;
    final String? description = item.meta['linkDescription'] as String?;
    final String? site = item.meta['linkSite'] as String?;
    final String? url = item.meta['linkUrl'] as String? ?? item.body;
    final String host = site ?? (url == null ? '' : hostLabel(url));
    final ColorScheme scheme = Theme.of(context).colorScheme;

    return InkWell(
      onTap: _open,
      borderRadius: BorderRadius.circular(12),
      child: Container(
        constraints: const BoxConstraints(maxWidth: 380),
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: Colors.white.withValues(alpha: 0.12),
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: Colors.white.withValues(alpha: 0.14)),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Row(
              children: <Widget>[
                Icon(Icons.link_rounded, size: 14, color: Colors.white.withValues(alpha: 0.8)),
                const SizedBox(width: 5),
                Expanded(
                  child: Text(
                    host.toUpperCase(),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(color: Colors.white.withValues(alpha: 0.85), fontSize: 10.5, letterSpacing: 0.6, fontWeight: FontWeight.w700),
                  ),
                ),
              ],
            ),
            if (title != null && title.isNotEmpty) ...<Widget>[
              const SizedBox(height: 6),
              Text(
                title,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(color: Colors.white, fontSize: 14, fontWeight: FontWeight.w600, height: 1.25),
              ),
            ],
            if (description != null && description.isNotEmpty) ...<Widget>[
              const SizedBox(height: 4),
              Text(
                description,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(color: Colors.white.withValues(alpha: 0.75), fontSize: 12, height: 1.3),
              ),
            ],
            if (url != null) ...<Widget>[
              const SizedBox(height: 6),
              Text(
                url,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(color: scheme.onPrimary.withValues(alpha: 0.65), fontSize: 10.5),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// Video playback helper that falls back to the OS when needed.
Future<void> playVideo(TroveController controller, Attachment attachment, BuildContext context) async {
  final bool opened = await openAttachmentExternally(controller, attachment);
  if (!opened && context.mounted) {
    ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('No app available to play this video.')));
  }
}

/// Shared thumbnail widget for gallery grids.
class ThumbnailImage extends StatelessWidget {
  const ThumbnailImage({super.key, required this.thumbs, required this.hash, this.fit = BoxFit.cover});

  final ThumbCache thumbs;
  final String hash;
  final BoxFit fit;

  @override
  Widget build(BuildContext context) {
    return FutureBuilder<Uint8List?>(
      future: thumbs.thumbnail(hash),
      builder: (BuildContext context, AsyncSnapshot<Uint8List?> snapshot) {
        final Uint8List? bytes = snapshot.data;
        if (bytes == null) {
          return ColoredBox(
            color: Theme.of(context).colorScheme.surfaceContainerHighest,
            child: snapshot.connectionState == ConnectionState.waiting
                ? const Center(child: SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2)))
                : const SizedBox.shrink(),
          );
        }
        return Image.memory(bytes, fit: fit, gaplessPlayback: true);
      },
    );
  }
}

/// Small pill used for tags.
class TagChip extends StatelessWidget {
  const TagChip({super.key, required this.label, this.onTap});

  final String label;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
        margin: const EdgeInsets.only(right: 5, top: 4),
        decoration: BoxDecoration(
          color: Colors.white.withValues(alpha: 0.16),
          borderRadius: BorderRadius.circular(999),
        ),
        child: Text(
          '#$label',
          style: const TextStyle(color: Colors.white, fontSize: 11, fontWeight: FontWeight.w600),
        ),
      ),
    );
  }
}
