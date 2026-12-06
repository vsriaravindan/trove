import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../app_controller.dart';
import '../../core/media.dart';
import '../../core/models.dart';
import '../../platform/native.dart';
import '../../ui/theme.dart';
import '../../ui/widgets/common.dart';
import '../viewer/image_viewer.dart';
import 'attachments.dart';

/// One message bubble.
///
/// Because Trove has exactly one user, every message is "mine": bubbles are
/// right aligned with the accent gradient, like a WhatsApp self-chat, and the
/// only author distinction the UI makes is a subtle device hint for messages
/// that came from another device.
class MessageTile extends StatefulWidget {
  const MessageTile({
    super.key,
    required this.controller,
    required this.item,
    required this.replyItem,
    required this.onChanged,
    this.highlighted = false,
    this.selected = false,
    this.selectionMode = false,
    this.onToggleSelected,
  });

  final TroveController controller;
  final TroveItem item;
  final TroveItem? replyItem;
  final VoidCallback onChanged;
  final bool highlighted;
  final bool selected;
  final bool selectionMode;
  final VoidCallback? onToggleSelected;

  @override
  State<MessageTile> createState() => _MessageTileState();
}

class _MessageTileState extends State<MessageTile> {
  bool _hovered = false;

  TroveItem get item => widget.item;
  TroveController get controller => widget.controller;

  void _openImage(Attachment attachment) {
    Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        fullscreenDialog: true,
        builder: (BuildContext context) => ImageViewerScreen(
          controller: controller,
          attachment: attachment,
          caption: item.body,
        ),
      ),
    );
  }

  Future<void> _openFile(Attachment attachment) async {
    if (attachment.status != AttachmentStatus.ready) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Still on its way from your other device…')));
      return;
    }
    final bool opened = await openAttachmentExternally(controller, attachment);
    if (!opened && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Could not open that file here.')));
    }
  }

  Future<void> _copyText() async {
    final String text = item.body ?? item.previewText;
    await Native.copyToClipboard(text);
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Copied'), duration: Duration(milliseconds: 900)));
    }
  }

  @override
  Widget build(BuildContext context) {
    final ColorScheme scheme = Theme.of(context).colorScheme;
    final List<Attachment> media = item.attachments.where((Attachment a) => a.isImage).toList();
    final List<Attachment> videos = item.attachments.where((Attachment a) => a.isVideo).toList();
    final List<Attachment> audio = item.attachments.where((Attachment a) => (a.mime ?? '').startsWith('audio/')).toList();
    final List<Attachment> files = item.attachments.where((Attachment a) => !a.isImage && !a.isVideo && !(a.mime ?? '').startsWith('audio/')).toList();
    final bool hasCaption = (item.body ?? '').trim().isNotEmpty && item.kind != ItemKind.link;
    final List<String> tags = (item.meta['tags'] as List<dynamic>? ?? const <dynamic>[]).map((Object? e) => '$e').toList();

    final Widget bubble = GestureDetector(
      onTap: widget.selectionMode ? widget.onToggleSelected : null,
      onLongPress: () => showMessageActions(context, controller, item, onChanged: widget.onChanged),
      onSecondaryTap: () => showMessageActions(context, controller, item, onChanged: widget.onChanged),
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 200),
        constraints: BoxConstraints(maxWidth: _bubbleMaxWidth(context)),
        padding: EdgeInsets.fromLTRB(media.isEmpty && videos.isEmpty ? 14 : 0, media.isEmpty && videos.isEmpty ? 10 : 0, 0, 0),
        decoration: BoxDecoration(
          gradient: TroveTheme.bubbleGradient(Theme.of(context).brightness),
          borderRadius: BorderRadius.only(
            topLeft: const Radius.circular(TroveTheme.radiusBubble),
            topRight: const Radius.circular(TroveTheme.radiusBubble),
            bottomLeft: const Radius.circular(TroveTheme.radiusBubble),
            bottomRight: const Radius.circular(TroveTheme.radiusBubble * 0.35),
          ),
          boxShadow: <BoxShadow>[
            BoxShadow(
              color: (TroveTheme.bubbleGradient(Theme.of(context).brightness).colors.first).withValues(alpha: widget.highlighted ? 0.55 : 0.22),
              blurRadius: widget.highlighted ? 26 : 14,
              offset: const Offset(0, 6),
            ),
          ],
          border: widget.selected ? Border.all(color: Colors.white, width: 2) : null,
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            if (widget.replyItem != null) _replyQuote(widget.replyItem!),
            if (media.isNotEmpty || videos.isNotEmpty)
              Padding(
                padding: const EdgeInsets.fromLTRB(6, 6, 6, 0),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    for (final Attachment a in media)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 6),
                        child: ImageAttachmentTile(
                          controller: controller,
                          attachment: a,
                          onTap: () => _openImage(a),
                          maxWidth: 320,
                        ),
                      ),
                    for (final Attachment a in videos)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 6),
                        child: VideoAttachmentTile(
                          controller: controller,
                          attachment: a,
                          onOpen: () => playVideo(controller, a, context),
                        ),
                      ),
                  ],
                ),
              ),
            if (hasCaption)
              Padding(
                padding: EdgeInsets.fromLTRB(14, media.isEmpty && videos.isEmpty ? 0 : 8, 14, 0),
                child: SelectableText(
                  item.body!,
                  style: const TextStyle(color: Colors.white, fontSize: 15, height: 1.36),
                ),
              ),
            if (item.kind == ItemKind.link)
              Padding(
                padding: const EdgeInsets.fromLTRB(14, 0, 14, 0),
                child: LinkAttachmentTile(controller: controller, item: item),
              ),
            for (final Attachment a in audio)
              Padding(
                padding: const EdgeInsets.fromLTRB(10, 4, 10, 2),
                child: AudioAttachmentTile(controller: controller, attachment: a, accent: scheme.primary),
              ),
            for (final Attachment a in files)
              Padding(
                padding: const EdgeInsets.fromLTRB(10, 4, 10, 2),
                child: FileAttachmentTile(
                  controller: controller,
                  attachment: a,
                  onOpen: () => _openFile(a),
                ),
              ),
            if (tags.isNotEmpty)
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 6, 12, 0),
                child: Wrap(
                  children: tags
                      .map((String tag) => TagChip(
                            label: tag,
                            onTap: () {
                              Native.copyToClipboard('#$tag');
                            },
                          ))
                      .toList(),
                ),
              ),
            Padding(
              padding: const EdgeInsets.fromLTRB(14, 5, 12, 8),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  if (item.pinned) ...<Widget>[
                    const Icon(Icons.push_pin_rounded, size: 12, color: Colors.white70),
                    const SizedBox(width: 4),
                  ],
                  if (item.starred) ...<Widget>[
                    const Icon(Icons.star_rounded, size: 12, color: Colors.white70),
                    const SizedBox(width: 4),
                  ],
                  if (item.editedAt != null) ...<Widget>[
                    const Text('edited', style: TextStyle(color: Colors.white70, fontSize: 10.5)),
                    const SizedBox(width: 6),
                  ],
                  Text(
                    friendlyTime(DateTime.fromMillisecondsSinceEpoch(item.createdAt)),
                    style: const TextStyle(color: Colors.white70, fontSize: 10.5),
                  ),
                  if (item.hlc.isNotEmpty) ...<Widget>[
                    const SizedBox(width: 6),
                    Icon(Icons.done_all_rounded, size: 12, color: Colors.white.withValues(alpha: 0.7)),
                  ],
                ],
              ),
            ),
          ],
        ),
      ),
    );

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 3),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.end,
        crossAxisAlignment: CrossAxisAlignment.end,
        children: <Widget>[
          if (widget.selectionMode)
            Padding(
              padding: const EdgeInsets.only(right: 8, bottom: 10),
              child: Icon(
                widget.selected ? Icons.check_circle_rounded : Icons.radio_button_unchecked_rounded,
                size: 20,
                color: widget.selected ? scheme.primary : scheme.outline,
              ),
            ),
          // Hover actions (desktop) sit to the left of the bubble.
          if (!widget.selectionMode)
            AnimatedOpacity(
              duration: const Duration(milliseconds: 120),
              opacity: _hovered ? 1 : 0,
              child: MouseRegion(
                onEnter: (_) => setState(() => _hovered = true),
                onExit: (_) => setState(() => _hovered = false),
                child: _HoverActions(
                  onCopy: _copyText,
                  onStar: () async {
                    await controller.requireEngine.toggleStarred(item.id);
                    widget.onChanged();
                  },
                  onPin: () async {
                    await controller.requireEngine.togglePinned(item.id);
                    widget.onChanged();
                  },
                  onMore: () => showMessageActions(context, controller, item, onChanged: widget.onChanged),
                ),
              ),
            ),
          MouseRegion(
            onEnter: (_) => setState(() => _hovered = true),
            onExit: (_) => setState(() => _hovered = false),
            child: bubble,
          ),
        ],
      ),
    );
  }

  Widget _replyQuote(TroveItem reply) {
    return Container(
      margin: const EdgeInsets.fromLTRB(8, 8, 8, 0),
      padding: const EdgeInsets.fromLTRB(10, 6, 10, 6),
      decoration: BoxDecoration(
        color: Colors.black.withValues(alpha: 0.16),
        borderRadius: BorderRadius.circular(10),
        border: Border(left: BorderSide(color: Colors.white.withValues(alpha: 0.7), width: 3)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Text(
            'You',
            style: TextStyle(color: Colors.white.withValues(alpha: 0.85), fontSize: 10.5, fontWeight: FontWeight.w700),
          ),
          const SizedBox(height: 2),
          Text(
            reply.deleted ? 'Message removed' : reply.previewText,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(color: Colors.white.withValues(alpha: 0.9), fontSize: 12, fontStyle: reply.deleted ? FontStyle.italic : null),
          ),
        ],
      ),
    );
  }

  double _bubbleMaxWidth(BuildContext context) {
    final double width = MediaQuery.of(context).size.width;
    if (width >= 1200) {
      return 560;
    }
    if (width >= 700) {
      return width * 0.62;
    }
    return width * 0.84;
  }
}

class _HoverActions extends StatelessWidget {
  const _HoverActions({required this.onCopy, required this.onStar, required this.onPin, required this.onMore});

  final VoidCallback onCopy;
  final VoidCallback onStar;
  final VoidCallback onPin;
  final VoidCallback onMore;

  @override
  Widget build(BuildContext context) {
    final ColorScheme scheme = Theme.of(context).colorScheme;
    Widget button(IconData icon, String tip, VoidCallback tap) => Tooltip(
          message: tip,
          child: InkWell(
            onTap: tap,
            borderRadius: BorderRadius.circular(20),
            child: Padding(
              padding: const EdgeInsets.all(6),
              child: Icon(icon, size: 16, color: scheme.onSurfaceVariant),
            ),
          ),
        );
    return Container(
      margin: const EdgeInsets.only(right: 6, bottom: 6),
      padding: const EdgeInsets.symmetric(horizontal: 2),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerLow,
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: scheme.outlineVariant.withValues(alpha: 0.7)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          button(Icons.copy_rounded, 'Copy', onCopy),
          button(Icons.star_outline_rounded, 'Star', onStar),
          button(Icons.push_pin_outlined, 'Pin', onPin),
          button(Icons.more_horiz_rounded, 'More', onMore),
        ],
      ),
    );
  }
}

/// The long-press / right-click menu. Kept in one place so every entry point
/// offers the same actions in the same order.
Future<void> showMessageActions(
  BuildContext context,
  TroveController controller,
  TroveItem item, {
  required VoidCallback onChanged,
}) async {
  final ColorScheme scheme = Theme.of(context).colorScheme;
  final List<Attachment> attachments = item.attachments;
  final bool hasAttachment = attachments.isNotEmpty;
  final bool canEdit = item.kind == ItemKind.text && (item.body ?? '').isNotEmpty;

  final String? action = await showModalBottomSheet<String>(
    context: context,
    isScrollControlled: true,
    builder: (BuildContext context) => SafeArea(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          if (item.body != null && item.body!.isNotEmpty)
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 16, 20, 10),
              child: Text(
                item.body!,
                maxLines: 3,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(context).textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
              ),
            ),
          ListTile(
            leading: const Icon(Icons.copy_rounded),
            title: const Text('Copy text'),
            onTap: () => Navigator.of(context).pop('copy'),
          ),
          if (canEdit)
            ListTile(
              leading: const Icon(Icons.edit_outlined),
              title: const Text('Edit'),
              onTap: () => Navigator.of(context).pop('edit'),
            ),
          ListTile(
            leading: Icon(item.starred ? Icons.star_rounded : Icons.star_outline_rounded),
            title: Text(item.starred ? 'Unstar' : 'Star'),
            onTap: () => Navigator.of(context).pop('star'),
          ),
          ListTile(
            leading: Icon(item.pinned ? Icons.push_pin_rounded : Icons.push_pin_outlined),
            title: Text(item.pinned ? 'Unpin' : 'Pin to top'),
            onTap: () => Navigator.of(context).pop('pin'),
          ),
          if (hasAttachment)
            ListTile(
              leading: const Icon(Icons.download_rounded),
              title: const Text('Save as…'),
              onTap: () => Navigator.of(context).pop('save'),
            ),
          ListTile(
            leading: const Icon(Icons.drive_file_move_outline),
            title: const Text('Move to another collection'),
            onTap: () => Navigator.of(context).pop('move'),
          ),
          ListTile(
            leading: Icon(Icons.delete_outline_rounded, color: scheme.error),
            title: Text('Delete', style: TextStyle(color: scheme.error)),
            onTap: () => Navigator.of(context).pop('delete'),
          ),
          const SizedBox(height: 6),
        ],
      ),
    ),
  );
  if (action == null || !context.mounted) {
    return;
  }

  switch (action) {
    case 'copy':
      final String text = item.body ?? attachments.map((Attachment a) => a.name ?? '').join(', ');
      if (text.isNotEmpty) {
        await Native.copyToClipboard(text);
        if (context.mounted) {
          ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Copied')));
        }
      }
      break;
    case 'edit':
      final String? updated = await showDialog<String>(
        context: context,
        builder: (BuildContext context) => _EditDialog(initial: item.body ?? ''),
      );
      if (updated != null && updated.trim().isNotEmpty) {
        await controller.requireEngine.editItem(item.id, updated);
        onChanged();
      }
      break;
    case 'star':
      await controller.requireEngine.toggleStarred(item.id);
      onChanged();
      break;
    case 'pin':
      await controller.requireEngine.togglePinned(item.id);
      onChanged();
      break;
    case 'save':
      if (attachments.isNotEmpty) {
        final bool saved = await saveAttachmentAs(controller, attachments.first);
        if (context.mounted && saved) {
          ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Saved')));
        }
      }
      break;
    case 'move':
      if (!context.mounted) {
        return;
      }
      final List<Collection> collections = controller.requireEngine.collections().where((Collection c) => c.id != item.collectionId).toList();
      if (collections.isEmpty) {
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('No other collection to move it to.')));
        return;
      }
      final String? target = await showModalBottomSheet<String>(
        context: context,
        builder: (BuildContext context) => SafeArea(
          child: ListView(
            shrinkWrap: true,
            children: <Widget>[
              const Padding(
                padding: EdgeInsets.fromLTRB(20, 16, 20, 6),
                child: Text('Move to'),
              ),
              for (final Collection collection in collections)
                ListTile(
                  leading: CollectionAvatar(
                    emoji: collection.emoji,
                    color: TroveTheme.collectionColor(collection.color, Theme.of(context).colorScheme),
                    size: 32,
                  ),
                  title: Text(collection.name),
                  onTap: () => Navigator.of(context).pop(collection.id),
                ),
            ],
          ),
        ),
      );
      if (target != null) {
        await controller.requireEngine.setCollection(item.id, target);
        onChanged();
      }
      break;
    case 'delete':
      if (!context.mounted) {
        return;
      }
      final bool? confirmed = await showDialog<bool>(
        context: context,
        builder: (BuildContext context) => AlertDialog(
          title: const Text('Delete this message?'),
          content: const Text('It is removed on all of your devices. This cannot be undone.'),
          actions: <Widget>[
            TextButton(onPressed: () => Navigator.of(context).pop(false), child: const Text('Cancel')),
            FilledButton(
              style: FilledButton.styleFrom(backgroundColor: scheme.error),
              onPressed: () => Navigator.of(context).pop(true),
              child: const Text('Delete'),
            ),
          ],
        ),
      );
      if (confirmed == true) {
        await controller.requireEngine.deleteItem(item.id);
        onChanged();
      }
      break;
  }
}

class _EditDialog extends StatefulWidget {
  const _EditDialog({required this.initial});

  final String initial;

  @override
  State<_EditDialog> createState() => _EditDialogState();
}

class _EditDialogState extends State<_EditDialog> {
  late final TextEditingController _controller = TextEditingController(text: widget.initial);

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('Edit message'),
      content: TextField(
        controller: _controller,
        autofocus: true,
        minLines: 3,
        maxLines: 10,
        decoration: const InputDecoration(hintText: 'Message'),
      ),
      actions: <Widget>[
        TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('Cancel')),
        FilledButton(onPressed: () => Navigator.of(context).pop(_controller.text), child: const Text('Save')),
      ],
    );
  }
}
