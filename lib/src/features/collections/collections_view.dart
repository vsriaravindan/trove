import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../app_controller.dart';
import '../../core/media.dart';
import '../../core/models.dart';
import '../../ui/theme.dart';
import '../search/search_view.dart';
import '../settings/settings_view.dart';
import '../../ui/widgets/common.dart';

/// The "chat list": one row per collection, with the last thing you put in it.
/// This is the screen that has to open instantly, so it does no network work at
/// all — everything comes from the local database.
class CollectionsView extends StatefulWidget {
  const CollectionsView({
    super.key,
    required this.controller,
    required this.onOpenCollection,
    this.selectedId,
    this.embedded = false,
  });

  final TroveController controller;
  final void Function(String collectionId) onOpenCollection;
  final String? selectedId;

  /// Embedded in the desktop two-pane layout (no scaffold, no app bar).
  final bool embedded;

  @override
  State<CollectionsView> createState() => _CollectionsViewState();
}

class _CollectionsViewState extends State<CollectionsView> {
  List<Collection> _collections = <Collection>[];
  Map<String, TroveItem> _lastItems = <String, TroveItem>{};
  Map<String, int> _counts = <String, int>{};
  String _query = '';
  StreamSubscription<void>? _sub;

  @override
  void initState() {
    super.initState();
    _reload();
    _sub = widget.controller.engine?.changes.listen((_) => _scheduleReload());
  }

  bool _reloadScheduled = false;

  void _scheduleReload() {
    if (_reloadScheduled) {
      return;
    }
    _reloadScheduled = true;
    scheduleMicrotask(() {
      _reloadScheduled = false;
      if (mounted) {
        _reload();
      }
    });
  }

  void _reload() {
    final engine = widget.controller.engine;
    if (engine == null) {
      return;
    }
    setState(() {
      _collections = engine.collections();
      _lastItems = engine.lastItemPerCollection();
      _counts = engine.itemCountsPerCollection();
    });
  }

  @override
  void didUpdateWidget(covariant CollectionsView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      _sub?.cancel();
      _sub = widget.controller.engine?.changes.listen((_) => _scheduleReload());
      _reload();
    }
  }

  @override
  void dispose() {
    _sub?.cancel();
    super.dispose();
  }

  List<Collection> get _visible {
    if (_query.trim().isEmpty) {
      return _collections;
    }
    final String q = _query.toLowerCase();
    return _collections.where((Collection c) {
      if (c.name.toLowerCase().contains(q)) {
        return true;
      }
      final TroveItem? last = _lastItems[c.id];
      return (last?.previewText.toLowerCase().contains(q)) ?? false;
    }).toList();
  }

  Future<void> _createCollection() async {
    final String? name = await showDialog<String>(
      context: context,
      builder: (BuildContext context) => const _NewCollectionDialog(),
    );
    if (name == null || name.trim().isEmpty) {
      return;
    }
    final engine = widget.controller.engine;
    if (engine == null) {
      return;
    }
    final Collection created = await engine.createCollection(name: name.trim(), emoji: _pickEmoji(name));
    _reload();
    widget.onOpenCollection(created.id);
  }

  static String _pickEmoji(String name) {
    const List<String> pool = <String>['📝', '💡', '🔗', '📸', '🎧', '📎', '🧠', '🗂'];
    return pool[name.runes.fold<int>(0, (int a, int b) => a + b) % pool.length];
  }

  @override
  Widget build(BuildContext context) {
    final ColorScheme scheme = Theme.of(context).colorScheme;
    final List<Collection> visible = _visible;

    final Widget body = Column(
      children: <Widget>[
        if (!widget.embedded) _Header(controller: widget.controller, onCreate: _createCollection),
        if (widget.embedded) _EmbeddedHeader(controller: widget.controller, onCreate: _createCollection),
        if (_collections.length > 4)
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 4, 14, 8),
            child: _SearchField(
              onChanged: (String value) => setState(() => _query = value),
            ),
          ),
        Expanded(
          child: visible.isEmpty
              ? EmptyState(
                  icon: _query.isEmpty ? Icons.forum_outlined : Icons.search_off_rounded,
                  title: _query.isEmpty ? 'No collections yet' : 'Nothing matches “$_query”',
                  message: _query.isEmpty
                      ? 'A collection is a place for notes, photos or links. Start with one and it will sync to your other devices.'
                      : 'Try a different word — search looks inside your messages too.',
                  compact: true,
                  action: _query.isEmpty
                      ? FilledButton(onPressed: _createCollection, child: const Text('New collection'))
                      : null,
                )
              : ListView.builder(
                  padding: const EdgeInsets.fromLTRB(8, 2, 8, 90),
                  itemCount: visible.length,
                  itemBuilder: (BuildContext context, int index) {
                    final Collection collection = visible[index];
                    return _CollectionRow(
                      collection: collection,
                      lastItem: _lastItems[collection.id],
                      count: _counts[collection.id] ?? 0,
                      selected: widget.selectedId == collection.id,
                      onTap: () => widget.onOpenCollection(collection.id),
                      onLongPress: () => _showCollectionMenu(collection),
                    );
                  },
                ),
        ),
      ],
    );

    if (widget.embedded) {
      return DecoratedBox(
        decoration: BoxDecoration(
          color: scheme.surfaceContainerLowest,
          border: Border(right: BorderSide(color: scheme.outlineVariant.withValues(alpha: 0.6))),
        ),
        child: body,
      );
    }

    return Scaffold(
      body: SafeArea(child: body),
      floatingActionButton: FloatingActionButton(
        onPressed: _createCollection,
        backgroundColor: scheme.primary,
        foregroundColor: scheme.onPrimary,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
        child: const Icon(Icons.add_rounded),
      ),
    );
  }

  Future<void> _showCollectionMenu(Collection collection) async {
    final engine = widget.controller.engine;
    if (engine == null) {
      return;
    }
    final String? action = await showModalBottomSheet<String>(
      context: context,
      builder: (BuildContext context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 18, 20, 8),
              child: Row(
                children: <Widget>[
                  CollectionAvatar(emoji: collection.emoji, color: TroveTheme.collectionColor(collection.color, Theme.of(context).colorScheme), size: 34),
                  const SizedBox(width: 12),
                  Text(collection.name, style: Theme.of(context).textTheme.titleMedium),
                ],
              ),
            ),
            ListTile(
              leading: const Icon(Icons.drive_file_rename_outline_rounded),
              title: const Text('Rename'),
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
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
    if (action == 'rename') {
      final String? name = await showDialog<String>(
        context: context,
        builder: (BuildContext context) => _RenameDialog(initial: collection.name),
      );
      if (name != null && name.trim().isNotEmpty) {
        await engine.renameCollection(collection.id, name: name.trim());
        _reload();
      }
    } else if (action == 'archive') {
      await engine.setCollectionArchived(collection.id, !collection.archived);
      _reload();
    } else if (action == 'delete') {
      final bool? confirmed = await showDialog<bool>(
        context: context,
        builder: (BuildContext context) => AlertDialog(
          title: const Text('Delete this collection?'),
          content: Text(
            'Every message inside “${collection.name}” is deleted on all of your devices. This cannot be undone.',
          ),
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
        _reload();
      }
    }
  }
}

class _Header extends StatelessWidget {
  const _Header({required this.controller, required this.onCreate});

  final TroveController controller;
  final VoidCallback onCreate;

  @override
  Widget build(BuildContext context) {
    final ColorScheme scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(18, 18, 10, 10),
      child: Row(
        children: <Widget>[
          const TroveMark(size: 32),
          const SizedBox(width: 12),
          Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Text('Trove', style: Theme.of(context).textTheme.titleLarge?.copyWith(letterSpacing: -0.4)),
              _SyncLine(controller: controller),
            ],
          ),
          const Spacer(),
          IconButton(
            tooltip: 'Search everything',
            icon: const Icon(Icons.search_rounded),
            onPressed: () => openSearch(context, controller),
          ),
          IconButton(
            tooltip: 'Settings',
            icon: const Icon(Icons.tune_rounded),
            onPressed: () => openSettings(context, controller),
          ),
        ],
      ),
    );
  }
}

class _EmbeddedHeader extends StatelessWidget {
  const _EmbeddedHeader({required this.controller, required this.onCreate});

  final TroveController controller;
  final VoidCallback onCreate;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(18, 18, 10, 12),
      child: Row(
        children: <Widget>[
          const TroveMark(size: 28),
          const SizedBox(width: 10),
          Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Text('Trove', style: Theme.of(context).textTheme.titleMedium?.copyWith(letterSpacing: -0.3)),
              _SyncLine(controller: controller, compact: true),
            ],
          ),
          const Spacer(),
          IconButton(
            tooltip: 'New collection',
            icon: const Icon(Icons.add_rounded),
            onPressed: onCreate,
          ),
          IconButton(
            tooltip: 'Search (Ctrl+K)',
            icon: const Icon(Icons.search_rounded),
            onPressed: () => openSearch(context, controller),
          ),
          IconButton(
            tooltip: 'Settings',
            icon: const Icon(Icons.tune_rounded),
            onPressed: () => openSettings(context, controller),
          ),
        ],
      ),
    );
  }
}

/// One-line honest sync state, not a scary spinner.
class _SyncLine extends StatelessWidget {
  const _SyncLine({required this.controller, this.compact = false});

  final TroveController controller;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final ColorScheme scheme = Theme.of(context).colorScheme;
    final TextStyle? style = Theme.of(context).textTheme.labelSmall?.copyWith(
          color: scheme.onSurfaceVariant,
          fontSize: compact ? 10 : 11,
        );
    return StreamBuilder<SyncStatus>(
      stream: controller.engine?.syncStatus.stream,
      builder: (BuildContext context, AsyncSnapshot<SyncStatus> snapshot) {
        final SyncStatus status = snapshot.data ?? controller.engine?.syncStatus.value ?? const SyncStatus();
        final int connected = status.peers.where((PeerStatus p) => p.connected).length;
        if (!controller.settings.syncEnabled) {
          return Text('Sync off', style: style);
        }
        if (connected > 0) {
          final bool busy = status.peers.any((PeerStatus p) => p.connected && (p.itemsIn > 0 || p.itemsOut > 0));
          return Text(
            busy ? 'Syncing · $connected connected' : 'Synced · $connected device${connected == 1 ? '' : 's'} online',
            style: style,
          );
        }
        final int known = status.peers.length;
        return Text(
          known == 0 ? 'No devices yet' : 'Offline · $known paired',
          style: style,
        );
      },
    );
  }
}

class _SearchField extends StatefulWidget {
  const _SearchField({required this.onChanged});

  final void Function(String) onChanged;

  @override
  State<_SearchField> createState() => _SearchFieldState();
}

class _SearchFieldState extends State<_SearchField> {
  final TextEditingController _controller = TextEditingController();

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final ColorScheme scheme = Theme.of(context).colorScheme;
    return TextField(
      controller: _controller,
      onChanged: widget.onChanged,
      style: Theme.of(context).textTheme.bodyMedium,
      decoration: InputDecoration(
        isDense: true,
        hintText: 'Filter collections',
        prefixIcon: Icon(Icons.search_rounded, size: 18, color: scheme.onSurfaceVariant),
        prefixIconConstraints: const BoxConstraints(minWidth: 38, minHeight: 36),
        contentPadding: const EdgeInsets.symmetric(vertical: 10, horizontal: 8),
        filled: true,
        fillColor: scheme.surfaceContainerLow,
        border: OutlineInputBorder(borderRadius: BorderRadius.circular(12), borderSide: BorderSide.none),
        enabledBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(12), borderSide: BorderSide.none),
      ),
    );
  }
}

class _CollectionRow extends StatelessWidget {
  const _CollectionRow({
    required this.collection,
    required this.lastItem,
    required this.count,
    required this.selected,
    required this.onTap,
    required this.onLongPress,
  });

  final Collection collection;
  final TroveItem? lastItem;
  final int count;
  final bool selected;
  final VoidCallback onTap;
  final VoidCallback onLongPress;

  @override
  Widget build(BuildContext context) {
    final ColorScheme scheme = Theme.of(context).colorScheme;
    final Color color = TroveTheme.collectionColor(collection.color, scheme);
    final TroveItem? last = lastItem;
    final String preview = last == null ? 'Empty — start writing' : last.previewText;
    final String when = last == null ? '' : friendlyTime(DateTime.fromMillisecondsSinceEpoch(last.createdAt));

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
      child: PressableScale(
        onTap: onTap,
        onLongPress: onLongPress,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 160),
          curve: Curves.easeOut,
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 11),
          decoration: BoxDecoration(
            color: selected ? scheme.surfaceContainerHigh : Colors.transparent,
            borderRadius: BorderRadius.circular(16),
          ),
          child: Row(
            children: <Widget>[
              CollectionAvatar(emoji: collection.emoji, color: color, size: 46, selected: selected),
              const SizedBox(width: 13),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Row(
                      children: <Widget>[
                        Expanded(
                          child: Text(
                            collection.name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: Theme.of(context).textTheme.titleSmall?.copyWith(
                                  letterSpacing: -0.1,
                                ),
                          ),
                        ),
                        if (when.isNotEmpty)
                          Padding(
                            padding: const EdgeInsets.only(left: 8),
                            child: Text(
                              when,
                              style: Theme.of(context).textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
                            ),
                          ),
                      ],
                    ),
                    const SizedBox(height: 3),
                    Row(
                      children: <Widget>[
                        Icon(
                          last != null && last.kind == ItemKind.image
                              ? Icons.photo_outlined
                              : last != null && last.kind == ItemKind.link
                                  ? Icons.link_rounded
                                  : last != null && last.kind == ItemKind.audio
                                      ? Icons.graphic_eq_rounded
                                      : last != null && last.kind == ItemKind.file
                                          ? Icons.attach_file_rounded
                                          : Icons.notes_rounded,
                          size: 13,
                          color: last == null ? scheme.outline : scheme.onSurfaceVariant,
                        ),
                        const SizedBox(width: 5),
                        Expanded(
                          child: Text(
                            preview.isEmpty ? '…' : preview,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: Theme.of(context).textTheme.bodySmall?.copyWith(
                                  color: last == null ? scheme.outline : scheme.onSurfaceVariant,
                                ),
                          ),
                        ),
                        if (count > 0)
                          Padding(
                            padding: const EdgeInsets.only(left: 8),
                            child: Text(
                              '$count',
                              style: Theme.of(context).textTheme.labelSmall?.copyWith(color: scheme.outline),
                            ),
                          ),
                      ],
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _NewCollectionDialog extends StatefulWidget {
  const _NewCollectionDialog();

  @override
  State<_NewCollectionDialog> createState() => _NewCollectionDialogState();
}

class _NewCollectionDialogState extends State<_NewCollectionDialog> {
  final TextEditingController _name = TextEditingController();
  String _emoji = '📝';

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    const List<String> emojis = <String>['📝', '💡', '🔗', '📸', '🎧', '📎', '🧠', '🗂', '✈️', '🍜', '💸', '❤️'];
    return AlertDialog(
      title: const Text('New collection'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          TextField(
            controller: _name,
            autofocus: true,
            textCapitalization: TextCapitalization.sentences,
            decoration: const InputDecoration(hintText: 'Name, e.g. Ideas'),
            onSubmitted: (String value) => Navigator.of(context).pop(value),
          ),
          const SizedBox(height: 14),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: emojis
                .map((String e) => GestureDetector(
                      onTap: () => setState(() => _emoji = e),
                      child: AnimatedContainer(
                        duration: const Duration(milliseconds: 140),
                        width: 38,
                        height: 38,
                        alignment: Alignment.center,
                        decoration: BoxDecoration(
                          color: _emoji == e ? Theme.of(context).colorScheme.primaryContainer : Theme.of(context).colorScheme.surfaceContainerHigh,
                          borderRadius: BorderRadius.circular(11),
                        ),
                        child: Text(e, style: const TextStyle(fontSize: 18)),
                      ),
                    ))
                .toList(),
          ),
        ],
      ),
      actions: <Widget>[
        TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('Cancel')),
        FilledButton(
          onPressed: () => Navigator.of(context).pop(_name.text.isEmpty ? 'Untitled' : _name.text),
          child: const Text('Create'),
        ),
      ],
    );
  }
}

class _RenameDialog extends StatefulWidget {
  const _RenameDialog({required this.initial});

  final String initial;

  @override
  State<_RenameDialog> createState() => _RenameDialogState();
}

class _RenameDialogState extends State<_RenameDialog> {
  late final TextEditingController _controller = TextEditingController(text: widget.initial);

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('Rename collection'),
      content: TextField(
        controller: _controller,
        autofocus: true,
        onSubmitted: (String value) => Navigator.of(context).pop(value),
      ),
      actions: <Widget>[
        TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('Cancel')),
        FilledButton(onPressed: () => Navigator.of(context).pop(_controller.text), child: const Text('Save')),
      ],
    );
  }
}

