import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../app_controller.dart';
import '../../core/media.dart';
import '../../core/models.dart';
import '../../ui/theme.dart';
import '../../ui/widgets/common.dart';
import '../chat/message_tile.dart';

/// Search across everything, with quick type filters.
///
/// Backed by SQLite FTS5 (prefix matching on every word), so results appear as
/// you type without scanning the whole vault in Dart.
class SearchView extends StatefulWidget {
  const SearchView({super.key, required this.controller, this.collectionId});

  final TroveController controller;
  final String? collectionId;

  @override
  State<SearchView> createState() => _SearchViewState();
}

class _SearchViewState extends State<SearchView> {
  final TextEditingController _query = TextEditingController();
  final FocusNode _focus = FocusNode();
  Timer? _debounce;
  List<TroveItem> _results = <TroveItem>[];
  bool _starredOnly = false;
  Set<ItemKind> _kinds = <ItemKind>{};
  bool _searching = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _focus.requestFocus());
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _query.dispose();
    _focus.dispose();
    super.dispose();
  }

  void _onChanged(String value) {
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 180), _run);
  }

  void _run() {
    final engine = widget.controller.engine;
    if (engine == null) {
      return;
    }
    setState(() {
      _searching = true;
      _error = null;
    });
    try {
      final List<TroveItem> results = engine.search(
        _query.text,
        collectionId: widget.collectionId,
        kinds: _kinds,
        starredOnly: _starredOnly,
        limit: 120,
      );
      setState(() {
        _results = results;
        _searching = false;
      });
    } catch (e) {
      setState(() {
        _error = 'Search failed: $e';
        _searching = false;
      });
      // FTS can reject exotic syntax; fall back to a plain listing so the
      // screen never becomes a dead end.
      try {
        setState(() {
          _results = engine.itemsInCollection(widget.collectionId ?? engine.defaultCollection?.id ?? '', limit: 60);
        });
      } catch (_) {}
    }
  }

  Future<void> _openItem(TroveItem item) async {
    final Collection? collection = widget.controller.engine?.collection(item.collectionId);
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (BuildContext context) => DraggableScrollableSheet(
        expand: false,
        initialChildSize: 0.5,
        maxChildSize: 0.92,
        builder: (BuildContext context, ScrollController controller) => Column(
          children: <Widget>[
            Padding(
              padding: const EdgeInsets.fromLTRB(18, 14, 10, 6),
              child: Row(
                children: <Widget>[
                  CollectionAvatar(
                    emoji: collection?.emoji,
                    color: TroveTheme.collectionColor(collection?.color, Theme.of(context).colorScheme),
                    size: 28,
                  ),
                  const SizedBox(width: 10),
                  Expanded(child: Text(collection?.name ?? 'Collection', style: Theme.of(context).textTheme.titleSmall)),
                  IconButton(onPressed: () => Navigator.of(context).pop(), icon: const Icon(Icons.close_rounded)),
                ],
              ),
            ),
            Expanded(
              child: SingleChildScrollView(
                controller: controller,
                padding: const EdgeInsets.only(bottom: 30),
                child: MessageTile(
                  controller: widget.controller,
                  item: item,
                  replyItem: null,
                  onChanged: _run,
                ),
              ),
            ),
          ],
        ),
      ),
    );
    _run();
  }

  @override
  Widget build(BuildContext context) {
    final ColorScheme scheme = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(
        leading: IconButton(icon: const Icon(Icons.arrow_back_rounded), onPressed: () => Navigator.of(context).pop()),
        titleSpacing: 0,
        title: TextField(
          controller: _query,
          focusNode: _focus,
          onChanged: _onChanged,
          textInputAction: TextInputAction.search,
          style: Theme.of(context).textTheme.bodyLarge,
          decoration: InputDecoration(
            hintText: 'Search notes, links, files…',
            filled: false,
            border: InputBorder.none,
            enabledBorder: InputBorder.none,
            focusedBorder: InputBorder.none,
            suffixIcon: _query.text.isEmpty
                ? null
                : IconButton(
                    icon: const Icon(Icons.close_rounded, size: 18),
                    onPressed: () {
                      _query.clear();
                      setState(() => _results = <TroveItem>[]);
                    },
                  ),
          ),
        ),
      ),
      body: Column(
        children: <Widget>[
          SizedBox(
            height: 46,
            child: ListView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(horizontal: 12),
              children: <Widget>[
                _filterChip('All', _kinds.isEmpty && !_starredOnly, () {
                  setState(() {
                    _kinds = <ItemKind>{};
                    _starredOnly = false;
                  });
                  _run();
                }),
                _filterChip('Starred', _starredOnly, () {
                  setState(() => _starredOnly = !_starredOnly);
                  _run();
                }),
                _filterChip('Text', _kinds.contains(ItemKind.text), () => _toggleKind(ItemKind.text)),
                _filterChip('Photos', _kinds.contains(ItemKind.image), () => _toggleKind(ItemKind.image)),
                _filterChip('Links', _kinds.contains(ItemKind.link), () => _toggleKind(ItemKind.link)),
                _filterChip('Files', _kinds.contains(ItemKind.file), () => _toggleKind(ItemKind.file)),
                _filterChip('Audio', _kinds.contains(ItemKind.audio), () => _toggleKind(ItemKind.audio)),
                _filterChip('Video', _kinds.contains(ItemKind.video), () => _toggleKind(ItemKind.video)),
              ],
            ),
          ),
          const Divider(height: 1),
          Expanded(
            child: _error != null
                ? Center(child: Text(_error!, style: TextStyle(color: scheme.error)))
                : _query.text.trim().isEmpty && _kinds.isEmpty && !_starredOnly
                    ? const EmptyState(
                        icon: Icons.search_rounded,
                        title: 'Search your trove',
                        message: 'Words, file names, link titles — everything you have ever saved here, including text inside captions.',
                      )
                    : _searching && _results.isEmpty
                        ? const Center(child: SizedBox(width: 22, height: 22, child: CircularProgressIndicator(strokeWidth: 2)))
                        : _results.isEmpty
                            ? EmptyState(
                                icon: Icons.search_off_rounded,
                                title: 'No matches',
                                message: 'Nothing matched “${_query.text.trim()}”. Try fewer or different words.',
                                compact: true,
                              )
                            : ListView.builder(
                                padding: const EdgeInsets.symmetric(vertical: 8),
                                itemCount: _results.length,
                                itemBuilder: (BuildContext context, int index) {
                                  final TroveItem item = _results[index];
                                  return _ResultRow(
                                    controller: widget.controller,
                                    item: item,
                                    onTap: () => _openItem(item),
                                  );
                                },
                              ),
          ),
        ],
      ),
    );
  }

  void _toggleKind(ItemKind kind) {
    setState(() {
      if (_kinds.contains(kind)) {
        _kinds.remove(kind);
      } else {
        _kinds.add(kind);
      }
      _starredOnly = false;
    });
    _run();
  }

  Widget _filterChip(String label, bool selected, VoidCallback onTap) {
    final ColorScheme scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.only(right: 6, top: 6, bottom: 6),
      child: ChoiceChip(
        label: Text(label),
        selected: selected,
        onSelected: (_) => onTap(),
        showCheckmark: false,
        backgroundColor: scheme.surfaceContainerLow,
        selectedColor: scheme.primaryContainer,
        labelStyle: TextStyle(
          fontSize: 12.5,
          fontWeight: FontWeight.w600,
          color: selected ? scheme.onPrimaryContainer : scheme.onSurfaceVariant,
        ),
        side: BorderSide(color: scheme.outlineVariant.withValues(alpha: 0.6)),
      ),
    );
  }
}

class _ResultRow extends StatelessWidget {
  const _ResultRow({required this.controller, required this.item, required this.onTap});

  final TroveController controller;
  final TroveItem item;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final ColorScheme scheme = Theme.of(context).colorScheme;
    final Collection? collection = controller.engine?.collection(item.collectionId);
    final (IconData, Color) visual = switch (item.kind) {
      ItemKind.image => (Icons.photo_outlined, const Color(0xFF3FA2E8)),
      ItemKind.video => (Icons.movie_outlined, const Color(0xFFF2557C)),
      ItemKind.audio => (Icons.graphic_eq_rounded, const Color(0xFF2FB3A0)),
      ItemKind.file => (Icons.attach_file_rounded, const Color(0xFFE9A23B)),
      ItemKind.link => (Icons.link_rounded, const Color(0xFF8CC43B)),
      ItemKind.text => (Icons.notes_rounded, const Color(0xFF8B90A3)),
    };

    return InkWell(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Container(
              width: 34,
              height: 34,
              decoration: BoxDecoration(
                color: visual.$2.withValues(alpha: 0.16),
                borderRadius: BorderRadius.circular(10),
              ),
              child: Icon(visual.$1, size: 17, color: visual.$2),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Text(
                    item.previewText.isEmpty ? 'Attachment' : item.previewText,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.bodyMedium?.copyWith(height: 1.3),
                  ),
                  const SizedBox(height: 3),
                  Row(
                    children: <Widget>[
                      Text(
                        collection?.name ?? 'Collection',
                        style: Theme.of(context).textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
                      ),
                      Text(' · ', style: TextStyle(color: scheme.outline, fontSize: 10)),
                      Text(
                        friendlyTime(DateTime.fromMillisecondsSinceEpoch(item.createdAt)),
                        style: Theme.of(context).textTheme.labelSmall?.copyWith(color: scheme.outline),
                      ),
                      if (item.starred) ...<Widget>[
                        const SizedBox(width: 6),
                        Icon(Icons.star_rounded, size: 12, color: scheme.primary),
                      ],
                    ],
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Navigation entry point used by the collections and chat screens.
Future<void> openSearch(BuildContext context, TroveController controller, {String? collectionId}) {
  return Navigator.of(context).push<void>(
    MaterialPageRoute<void>(
      fullscreenDialog: true,
      builder: (BuildContext context) => SearchView(controller: controller, collectionId: collectionId),
    ),
  );
}
