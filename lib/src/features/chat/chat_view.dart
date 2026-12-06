import 'dart:async';
import 'dart:typed_data';

import 'package:desktop_drop/desktop_drop.dart';
import 'package:file_selector/file_selector.dart';
import 'package:material_ui/material_ui.dart';

import '../../app_controller.dart';
import '../../core/media.dart';
import '../../core/models.dart';
import '../../platform/native.dart';
import '../../ui/theme.dart';
import '../../ui/widgets/common.dart';
import '../search/search_view.dart';
import '../viewer/image_viewer.dart';
import 'composer.dart';
import 'message_tile.dart';

/// The conversation with yourself.
///
/// Rendering notes: messages are loaded newest-first and the list is reversed,
/// so the newest message sits at the bottom and older pages can be appended at
/// the top without the scroll position jumping (the classic chat trick).
class ChatView extends StatefulWidget {
  const ChatView({
    super.key,
    required this.controller,
    required this.collectionId,
    this.embedded = false,
    this.onBack,
  });

  final TroveController controller;
  final String collectionId;
  final bool embedded;
  final VoidCallback? onBack;

  @override
  State<ChatView> createState() => _ChatViewState();
}

/// A row in the message list: either a message or a day separator.
class _Entry {
  const _Entry.message(this.item) : day = null;
  const _Entry.day(this.day) : item = null;

  final TroveItem? item;
  final DateTime? day;
}

class _ChatViewState extends State<ChatView> {
  final ScrollController _scroll = ScrollController();
  final GlobalKey<ComposerState> _composerKey = GlobalKey<ComposerState>();

  List<TroveItem> _items = <TroveItem>[];
  List<_Entry> _entries = <_Entry>[];
  List<TroveItem> _pinned = <TroveItem>[];
  final Map<String, TroveItem> _index = <String, TroveItem>{};
  bool _loading = true;
  bool _hasMore = true;
  String? _sharedDraft;
  bool _dragging = false;
  String? _highlightId;
  StreamSubscription<void>? _changesSub;
  StreamSubscription<SharedPayload>? _shareSub;
  bool _refreshQueued = false;

  @override
  void initState() {
    super.initState();
    _bind();
    _loadInitial();
  }

  void _bind() {
    _changesSub?.cancel();
    _changesSub = widget.controller.engine?.changes.listen((_) => _queueRefresh());
    _shareSub?.cancel();
    _shareSub = widget.controller.incomingShares.listen(_handleShare);
  }

  void _handleShare(SharedPayload payload) {
    if (payload.isEmpty) {
      return;
    }
    if (payload.files.isNotEmpty) {
      final List<XFile> files = payload.files.map((String path) => XFile(path)).toList();
      _composerKey.currentState?.acceptDroppedFiles(files);
      return;
    }
    if (payload.text != null && payload.text!.trim().isNotEmpty) {
      setState(() => _sharedDraft = payload.text);
    }
  }

  @override
  void didUpdateWidget(covariant ChatView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.collectionId != widget.collectionId) {
      _items = <TroveItem>[];
      _entries = <_Entry>[];
      _pinned = <TroveItem>[];
      _index.clear();
      _hasMore = true;
      _loading = true;
      _loadInitial();
    }
  }

  @override
  void dispose() {
    _changesSub?.cancel();
    _shareSub?.cancel();
    _scroll.dispose();
    super.dispose();
  }

  void _queueRefresh() {
    if (_refreshQueued || !mounted) {
      return;
    }
    _refreshQueued = true;
    scheduleMicrotask(() {
      _refreshQueued = false;
      if (mounted) {
        _refresh();
      }
    });
  }

  Future<void> _loadInitial() async {
    final engine = widget.controller.engine;
    if (engine == null) {
      return;
    }
    final List<TroveItem> page = engine.itemsInCollection(widget.collectionId, limit: 60);
    if (!mounted) {
      return;
    }
    setState(() {
      _items = page;
      _hasMore = page.length >= 60;
      _loading = false;
      _rebuildEntries();
      _pinned = engine.pinnedItems(widget.collectionId);
    });
    WidgetsBinding.instance.addPostFrameCallback((_) => _scrollToBottom(animate: false));
  }

  /// Reload the newest page, keeping already-loaded older pages intact.
  Future<void> _refresh() async {
    final engine = widget.controller.engine;
    if (engine == null) {
      return;
    }
    final int keep = _items.isEmpty ? 60 : _items.length.clamp(60, 400);
    final List<TroveItem> page = engine.itemsInCollection(widget.collectionId, limit: keep);
    if (!mounted) {
      return;
    }
    final bool wasAtBottom = !_scroll.hasClients || _scroll.offset < 120;
    setState(() {
      _items = page;
      _rebuildEntries();
      _pinned = engine.pinnedItems(widget.collectionId);
    });
    if (wasAtBottom) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _scrollToBottom(animate: true));
    }
  }

  Future<void> _loadOlder() async {
    if (!_hasMore || _loading || _items.isEmpty) {
      return;
    }
    final engine = widget.controller.engine;
    if (engine == null) {
      return;
    }
    final TroveItem last = _items.last;
    final List<TroveItem> page = engine.itemsInCollection(
      widget.collectionId,
      limit: 60,
      beforeCreatedAt: last.createdAt,
      beforeId: last.id,
    );
    if (!mounted) {
      return;
    }
    setState(() {
      _items = <TroveItem>[..._items, ...page];
      _hasMore = page.length >= 60;
      _rebuildEntries();
    });
  }

  void _rebuildEntries() {
    final List<_Entry> entries = <_Entry>[];
    _index.clear();
    for (int i = 0; i < _items.length; i++) {
      final TroveItem item = _items[i];
      entries.add(_Entry.message(item));
      _index[item.id] = item;
      final bool isLast = i == _items.length - 1;
      if (isLast) {
        continue;
      }
      final DateTime current = DateTime.fromMillisecondsSinceEpoch(item.createdAt).toLocal();
      final DateTime older = DateTime.fromMillisecondsSinceEpoch(_items[i + 1].createdAt).toLocal();
      if (current.year != older.year || current.month != older.month || current.day != older.day) {
        entries.add(_Entry.day(DateTime(older.year, older.month, older.day)));
      }
    }
    _entries = entries;
  }

  void _scrollToBottom({bool animate = true}) {
    if (!_scroll.hasClients) {
      return;
    }
    final double target = _scroll.position.minScrollExtent;
    if (animate) {
      _scroll.animateTo(target, duration: const Duration(milliseconds: 260), curve: Curves.easeOutCubic);
    } else {
      _scroll.jumpTo(target);
    }
  }

  Future<void> _showGallery() async {
    final engine = widget.controller.engine;
    if (engine == null) {
      return;
    }
    final List<Attachment> media = engine.mediaGallery(collectionId: widget.collectionId, limit: 400);
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (BuildContext context) {
        final ColorScheme scheme = Theme.of(context).colorScheme;
        return DraggableScrollableSheet(
          expand: false,
          initialChildSize: 0.7,
          maxChildSize: 0.94,
          builder: (BuildContext context, ScrollController controller) {
            return Column(
              children: <Widget>[
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 16, 12, 8),
                  child: Row(
                    children: <Widget>[
                      Text('Photos & files', style: Theme.of(context).textTheme.titleMedium),
                      const Spacer(),
                      Text('${media.length}', style: TextStyle(color: scheme.onSurfaceVariant)),
                      IconButton(onPressed: () => Navigator.of(context).pop(), icon: const Icon(Icons.close_rounded)),
                    ],
                  ),
                ),
                Expanded(
                  child: media.isEmpty
                      ? const EmptyState(
                          icon: Icons.photo_library_outlined,
                          title: 'Nothing here yet',
                          message: 'Photos and videos you add will collect here.',
                          compact: true,
                        )
                      : GridView.builder(
                          controller: controller,
                          padding: const EdgeInsets.all(10),
                          gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
                            maxCrossAxisExtent: 130,
                            crossAxisSpacing: 8,
                            mainAxisSpacing: 8,
                          ),
                          itemCount: media.length,
                          itemBuilder: (BuildContext context, int index) {
                            final Attachment attachment = media[index];
                            return GestureDetector(
                              onTap: () {
                                Navigator.of(context).pop();
                                Navigator.of(context).push<void>(
                                  MaterialPageRoute<void>(
                                    fullscreenDialog: true,
                                    builder: (BuildContext context) => ImageViewerScreen(
                                      controller: widget.controller,
                                      attachment: attachment,
                                    ),
                                  ),
                                );
                              },
                              child: ClipRRect(
                                borderRadius: BorderRadius.circular(10),
                                child: Stack(
                                  fit: StackFit.expand,
                                  children: <Widget>[
                                    if (attachment.isImage)
                                      ThumbnailBorder(controller: widget.controller, hash: attachment.hash)
                                    else
                                      ColoredBox(
                                        color: scheme.surfaceContainerHighest,
                                        child: Icon(
                                          attachment.isVideo ? Icons.movie_outlined : Icons.insert_drive_file_outlined,
                                          color: scheme.onSurfaceVariant,
                                        ),
                                      ),
                                  ],
                                ),
                              ),
                            );
                          },
                        ),
                ),
              ],
            );
          },
        );
      },
    );
  }

  Future<void> _showMenu() async {
    final engine = widget.controller.engine;
    final Collection? collection = engine?.collection(widget.collectionId);
    if (engine == null || collection == null) {
      return;
    }
    final String? action = await showModalBottomSheet<String>(
      context: context,
      builder: (BuildContext context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            ListTile(
              leading: const Icon(Icons.photo_library_outlined),
              title: const Text('Photos & files'),
              onTap: () => Navigator.of(context).pop('gallery'),
            ),
            ListTile(
              leading: const Icon(Icons.drive_file_rename_outline_rounded),
              title: const Text('Rename collection'),
              onTap: () => Navigator.of(context).pop('rename'),
            ),
            ListTile(
              leading: const Icon(Icons.archive_outlined),
              title: Text(collection.archived ? 'Unarchive' : 'Archive'),
              onTap: () => Navigator.of(context).pop('archive'),
            ),
            ListTile(
              leading: Icon(Icons.delete_outline_rounded, color: Theme.of(context).colorScheme.error),
              title: Text('Delete collection', style: TextStyle(color: Theme.of(context).colorScheme.error)),
              onTap: () => Navigator.of(context).pop('delete'),
            ),
            const SizedBox(height: 6),
          ],
        ),
      ),
    );
    if (action == null || !mounted) {
      return;
    }
    if (action == 'gallery') {
      await _showGallery();
    } else if (action == 'archive') {
      await engine.setCollectionArchived(collection.id, !collection.archived);
      _onBackIfArchived(collection.archived);
    } else if (action == 'rename') {
      final TextEditingController field = TextEditingController(text: collection.name);
      final String? name = await showDialog<String>(
        context: context,
        builder: (BuildContext context) => AlertDialog(
          title: const Text('Rename collection'),
          content: TextField(controller: field, autofocus: true),
          actions: <Widget>[
            TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('Cancel')),
            FilledButton(onPressed: () => Navigator.of(context).pop(field.text), child: const Text('Save')),
          ],
        ),
      );
      if (name != null && name.trim().isNotEmpty) {
        await engine.renameCollection(collection.id, name: name.trim());
      }
    } else if (action == 'delete') {
      final bool? confirmed = await showDialog<bool>(
        context: context,
        builder: (BuildContext context) => AlertDialog(
          title: const Text('Delete this collection?'),
          content: const Text('All messages in it are deleted on every device. This cannot be undone.'),
          actions: <Widget>[
            TextButton(onPressed: () => Navigator.of(context).pop(false), child: const Text('Cancel')),
            FilledButton(
              style: FilledButton.styleFrom(backgroundColor: Theme.of(context).colorScheme.error),
              onPressed: () => Navigator.of(context).pop(true),
              child: const Text('Delete'),
            ),
          ],
        ),
      );
      if (confirmed == true) {
        await engine.deleteCollection(collection.id);
        _onBackIfArchived(true);
      }
    }
  }

  void _onBackIfArchived(bool archived) {
    if (archived && widget.onBack != null) {
      widget.onBack!();
    }
  }

  @override
  Widget build(BuildContext context) {
    final ColorScheme scheme = Theme.of(context).colorScheme;
    final Collection? collection = widget.controller.engine?.collection(widget.collectionId);

    final Widget body = Column(
      children: <Widget>[
        if (_pinned.isNotEmpty && !widget.embedded) _pinnedStrip(),
        Expanded(
          child: _loading
              ? const Center(child: SizedBox(width: 26, height: 26, child: CircularProgressIndicator(strokeWidth: 2)))
              : _items.isEmpty
                  ? EmptyState(
                      icon: Icons.auto_awesome_outlined,
                      title: 'A quiet page',
                      message: 'Write a note, drop a photo, or paste a link. Everything here is private to you and appears on your other devices.',
                      action: widget.controller.isAndroid
                          ? null
                          : OutlinedButton.icon(
                              onPressed: () => _composerKey.currentState?.requestFocus(),
                              icon: const Icon(Icons.keyboard_rounded, size: 18),
                              label: const Text('Start typing'),
                            ),
                    )
                  : ListView.builder(
                      controller: _scroll,
                      reverse: true,
                      padding: const EdgeInsets.only(top: 12, bottom: 8),
                      itemCount: _entries.length + (_hasMore ? 1 : 0),
                      itemBuilder: (BuildContext context, int index) {
                        if (_hasMore && index == _entries.length) {
                          // Reaching the oldest loaded message triggers a page
                          // load; the builder runs when it scrolls into view.
                          WidgetsBinding.instance.addPostFrameCallback((_) => _loadOlder());
                          return const Padding(
                            padding: EdgeInsets.symmetric(vertical: 18),
                            child: Center(child: SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))),
                          );
                        }
                        final _Entry entry = _entries[index];
                        if (entry.day != null) {
                          return _DayDivider(day: entry.day!);
                        }
                        final TroveItem item = entry.item!;
                        final TroveItem? reply = item.replyTo == null ? null : _index[item.replyTo!] ?? widget.controller.engine?.item(item.replyTo!);
                        return MessageTile(
                          key: ValueKey<String>(item.id),
                          controller: widget.controller,
                          item: item,
                          replyItem: reply,
                          highlighted: _highlightId == item.id,
                          onChanged: _refresh,
                        );
                      },
                    ),
        ),
        DropTarget(
          onDragEntered: (_) => setState(() => _dragging = true),
          onDragExited: (_) => setState(() => _dragging = false),
          onDragDone: (DropDoneDetails details) {
            setState(() => _dragging = false);
            final List<XFile> files = details.files.where((DropItem f) => f.path.isNotEmpty).map((DropItem f) => XFile(f.path)).toList();
            if (files.isNotEmpty) {
              _composerKey.currentState?.acceptDroppedFiles(files);
            }
          },
          child: Column(
            children: <Widget>[
              if (_dragging)
                Container(
                  width: double.infinity,
                  margin: const EdgeInsets.fromLTRB(14, 0, 14, 8),
                  padding: const EdgeInsets.all(14),
                  decoration: BoxDecoration(
                    color: scheme.primary.withValues(alpha: 0.12),
                    borderRadius: BorderRadius.circular(14),
                    border: Border.all(color: scheme.primary.withValues(alpha: 0.5)),
                  ),
                  child: Row(
                    children: <Widget>[
                      Icon(Icons.file_download_outlined, color: scheme.primary, size: 18),
                      const SizedBox(width: 10),
                      Text('Drop to add to “${collection?.name ?? 'this collection'}”', style: TextStyle(color: scheme.primary)),
                    ],
                  ),
                ),
              Composer(
                key: _composerKey,
                controller: widget.controller,
                collectionId: widget.collectionId,
                initialText: _sharedDraft,
                onDraftConsumed: () => setState(() => _sharedDraft = null),
                onSent: (TroveItem item) {
                  _refresh();
                  WidgetsBinding.instance.addPostFrameCallback((_) => _scrollToBottom());
                },
              ),
            ],
          ),
        ),
      ],
    );

    if (widget.embedded) {
      return Column(
        children: <Widget>[
          _embeddedHeader(collection),
          const Divider(height: 1),
          Expanded(child: body),
        ],
      );
    }

    return Scaffold(
      appBar: _appBar(collection),
      body: body,
    );
  }

  PreferredSizeWidget _appBar(Collection? collection) {
    final ColorScheme scheme = Theme.of(context).colorScheme;
    final int count = widget.controller.engine?.itemCountsPerCollection()[widget.collectionId] ?? 0;
    return AppBar(
      leading: widget.onBack == null
          ? null
          : IconButton(
              icon: const Icon(Icons.arrow_back_rounded),
              onPressed: widget.onBack,
            ),
      titleSpacing: widget.onBack == null ? 16 : 0,
      title: Row(
        children: <Widget>[
          CollectionAvatar(
            emoji: collection?.emoji,
            color: TroveTheme.collectionColor(collection?.color, scheme),
            size: 36,
          ),
          const SizedBox(width: 11),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  collection?.name ?? 'Collection',
                  style: Theme.of(context).textTheme.titleMedium?.copyWith(letterSpacing: -0.2),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                Text(
                  count == 1 ? '1 message' : '$count messages',
                  style: Theme.of(context).textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
                ),
              ],
            ),
          ),
        ],
      ),
      actions: <Widget>[
        IconButton(
          tooltip: 'Search here',
          icon: const Icon(Icons.search_rounded),
          onPressed: () => openSearch(context, widget.controller, collectionId: widget.collectionId),
        ),
        IconButton(
          tooltip: 'More',
          icon: const Icon(Icons.more_vert_rounded),
          onPressed: _showMenu,
        ),
      ],
    );
  }

  Widget _embeddedHeader(Collection? collection) {
    final ColorScheme scheme = Theme.of(context).colorScheme;
    final int count = widget.controller.engine?.itemCountsPerCollection()[widget.collectionId] ?? 0;
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 14, 8, 12),
      child: Row(
        children: <Widget>[
          CollectionAvatar(
            emoji: collection?.emoji,
            color: TroveTheme.collectionColor(collection?.color, scheme),
            size: 34,
          ),
          const SizedBox(width: 12),
          Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Text(collection?.name ?? 'Collection', style: Theme.of(context).textTheme.titleMedium),
              Text(
                count == 1 ? '1 message' : '$count messages',
                style: Theme.of(context).textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
              ),
            ],
          ),
          const Spacer(),
          IconButton(
            tooltip: 'Photos & files',
            icon: const Icon(Icons.photo_library_outlined),
            onPressed: _showGallery,
          ),
          IconButton(
            tooltip: 'More',
            icon: const Icon(Icons.more_vert_rounded),
            onPressed: _showMenu,
          ),
        ],
      ),
    );
  }

  Widget _pinnedStrip() {
    final ColorScheme scheme = Theme.of(context).colorScheme;
    return SizedBox(
      height: 46,
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.fromLTRB(14, 4, 14, 6),
        itemCount: _pinned.length,
        separatorBuilder: (_, __) => const SizedBox(width: 8),
        itemBuilder: (BuildContext context, int index) {
          final TroveItem item = _pinned[index];
          return InkWell(
            borderRadius: BorderRadius.circular(12),
            onTap: () {
              setState(() => _highlightId = item.id);
              Future<void>.delayed(const Duration(milliseconds: 1600), () {
                if (mounted) {
                  setState(() => _highlightId = null);
                }
              });
              if (!_index.containsKey(item.id)) {
                ScaffoldMessenger.of(context).showSnackBar(
                  const SnackBar(content: Text('That pinned message is older — search to find it.')),
                );
              }
            },
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 10),
              decoration: BoxDecoration(
                color: scheme.surfaceContainerHigh,
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: scheme.outlineVariant.withValues(alpha: 0.6)),
              ),
              child: Row(
                children: <Widget>[
                  Icon(Icons.push_pin_rounded, size: 13, color: scheme.primary),
                  const SizedBox(width: 6),
                  ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 210),
                    child: Text(
                      snippet(item.deleted ? 'Message removed' : item.previewText, max: 46),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context).textTheme.bodySmall,
                    ),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }
}

class _DayDivider extends StatelessWidget {
  const _DayDivider({required this.day});

  final DateTime day;

  String get _label {
    final DateTime now = DateTime.now();
    final DateTime today = DateTime(now.year, now.month, now.day);
    final int diff = today.difference(day).inDays;
    if (diff == 0) {
      return 'Today';
    }
    if (diff == 1) {
      return 'Yesterday';
    }
    const List<String> months = <String>['January', 'February', 'March', 'April', 'May', 'June', 'July', 'August', 'September', 'October', 'November', 'December'];
    if (day.year == now.year) {
      return '${day.day} ${months[day.month - 1]}';
    }
    return '${day.day} ${months[day.month - 1]} ${day.year}';
  }

  @override
  Widget build(BuildContext context) {
    final ColorScheme scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 12),
      child: Center(
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 4),
          decoration: BoxDecoration(
            color: scheme.surfaceContainerHigh,
            borderRadius: BorderRadius.circular(999),
          ),
          child: Text(
            _label,
            style: Theme.of(context).textTheme.labelSmall?.copyWith(
                  color: scheme.onSurfaceVariant,
                  fontWeight: FontWeight.w600,
                  letterSpacing: 0.2,
                ),
          ),
        ),
      ),
    );
  }
}

/// Bordered thumbnail used in the gallery grid.
class ThumbnailBorder extends StatelessWidget {
  const ThumbnailBorder({super.key, required this.controller, required this.hash});

  final TroveController controller;
  final String hash;

  @override
  Widget build(BuildContext context) {
    return FutureBuilder<Uint8List?>(
      future: controller.thumbs.thumbnail(hash),
      builder: (BuildContext context, AsyncSnapshot<Uint8List?> snapshot) {
        final Uint8List? bytes = snapshot.data;
        if (bytes == null) {
          return ColoredBox(color: Theme.of(context).colorScheme.surfaceContainerHighest);
        }
        return Image.memory(bytes, fit: BoxFit.cover, gaplessPlayback: true);
      },
    );
  }
}

