import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../app_controller.dart';
import '../ui/widgets/common.dart';
import 'chat/chat_view.dart';
import 'collections/collections_view.dart';
import 'search/search_view.dart';
import 'settings/settings_view.dart';

/// The responsive shell.
///
/// Wide screens get the two-pane layout every desktop messenger uses (list on
/// the left, conversation on the right). Narrow screens get one pane at a time,
/// which is what a phone needs. Same widgets, different composition — no
/// separate mobile code path to rot.
class HomeShell extends StatefulWidget {
  const HomeShell({super.key, required this.controller, this.captureMode = false});

  final TroveController controller;
  final bool captureMode;

  @override
  State<HomeShell> createState() => _HomeShellState();
}

class _HomeShellState extends State<HomeShell> {
  String? _mobileCollectionId;

  TroveController get controller => widget.controller;

  @override
  Widget build(BuildContext context) {
    final double width = MediaQuery.of(context).size.width;
    final bool twoPane = width >= 860;

    if (widget.captureMode) {
      return _CaptureMode(controller: controller);
    }

    if (twoPane) {
      final String selected = controller.selectedCollectionId;
      final bool hasCollection = controller.engine?.collection(selected) != null;
      return Scaffold(
        body: CallbackShortcuts(
          bindings: <ShortcutActivator, VoidCallback>{
            const SingleActivator(LogicalKeyboardKey.keyK, control: true): () => openSearch(context, controller),
            const SingleActivator(LogicalKeyboardKey.keyK, meta: true): () => openSearch(context, controller),
            const SingleActivator(LogicalKeyboardKey.comma, control: true): () => openSettings(context, controller),
          },
          child: Row(
            children: <Widget>[
              SizedBox(
                width: 330,
                child: CollectionsView(
                  controller: controller,
                  embedded: true,
                  selectedId: selected,
                  onOpenCollection: (String id) => controller.selectCollection(id),
                ),
              ),
              Expanded(
                child: hasCollection
                    ? ChatView(
                        key: ValueKey<String>(selected),
                        controller: controller,
                        collectionId: selected,
                        embedded: true,
                      )
                    : const _NothingSelected(),
              ),
            ],
          ),
        ),
      );
    }

    // Phone layout: one pane at a time.
    final String? open = _mobileCollectionId;
    if (open == null) {
      return CollectionsView(
        controller: controller,
        onOpenCollection: (String id) {
          controller.selectCollection(id);
          setState(() => _mobileCollectionId = id);
        },
      );
    }
    // Android's back gesture must return to the collection list, not leave the
    // app: on phones the chat is a pane of this shell, not a Navigator route, so
    // without this the system pop went straight to the root and exited.
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (bool didPop, Object? result) {
        if (didPop) {
          return;
        }
        setState(() => _mobileCollectionId = null);
      },
      child: ChatView(
        key: ValueKey<String>(open),
        controller: controller,
        collectionId: open,
        onBack: () => setState(() => _mobileCollectionId = null),
      ),
    );
  }
}

class _NothingSelected extends StatelessWidget {
  const _NothingSelected();

  @override
  Widget build(BuildContext context) {
    final ColorScheme scheme = Theme.of(context).colorScheme;
    return Container(
      decoration: BoxDecoration(
        gradient: RadialGradient(
          center: const Alignment(0.2, -0.4),
          radius: 1.2,
          colors: <Color>[
            scheme.surface,
            scheme.surfaceContainerLowest,
          ],
        ),
      ),
      child: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            const TroveMark(size: 64),
            const SizedBox(height: 20),
            Text('Pick a collection', style: Theme.of(context).textTheme.titleMedium),
            const SizedBox(height: 6),
            Text(
              'Your notes stay here, on this device, until you pair another one.',
              style: Theme.of(context).textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
            ),
          ],
        ),
      ),
    );
  }
}

/// The quick-capture window: a single input, a collection picker, and nothing
/// else. Bound to a keybinding so a thought can be captured in under two
/// seconds without ever opening the full app.
class _CaptureMode extends StatefulWidget {
  const _CaptureMode({required this.controller});

  final TroveController controller;

  @override
  State<_CaptureMode> createState() => _CaptureModeState();
}

class _CaptureModeState extends State<_CaptureMode> {
  final TextEditingController _text = TextEditingController();
  final FocusNode _focus = FocusNode();
  String? _collectionId;
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    _collectionId = widget.controller.selectedCollectionId;
    WidgetsBinding.instance.addPostFrameCallback((_) => _focus.requestFocus());
  }

  @override
  void dispose() {
    _text.dispose();
    _focus.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    final String value = _text.text.trim();
    if (value.isEmpty || _saving) {
      return;
    }
    setState(() => _saving = true);
    final String collectionId = _collectionId ?? widget.controller.requireEngine.defaultCollection?.id ?? '';
    try {
      await widget.controller.requireEngine.addText(collectionId: collectionId, text: value);
      if (Platform.isLinux) {
        await Process.run('notify-send', <String>['-a', 'Trove', '-t', '1500', 'Saved to Trove', value.length > 60 ? '${value.substring(0, 60)}…' : value]);
      }
      _text.clear();
      if (mounted) {
        setState(() => _saving = false);
        exit(0);
      }
    } catch (e) {
      if (mounted) {
        setState(() => _saving = false);
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Could not save: $e')));
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final ColorScheme scheme = Theme.of(context).colorScheme;
    final List<dynamic> collections = widget.controller.engine?.collections() ?? <dynamic>[];
    return Scaffold(
      body: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Row(
              children: <Widget>[
                const TroveMark(size: 24),
                const SizedBox(width: 8),
                Text('Quick capture', style: Theme.of(context).textTheme.titleSmall),
                const Spacer(),
                Text('⏎ save · Esc close', style: Theme.of(context).textTheme.labelSmall?.copyWith(color: scheme.outline)),
              ],
            ),
            const SizedBox(height: 12),
            Expanded(
              child: TextField(
                controller: _text,
                focusNode: _focus,
                maxLines: null,
                expands: true,
                textAlignVertical: TextAlignVertical.top,
                style: Theme.of(context).textTheme.bodyLarge?.copyWith(height: 1.4),
                onSubmitted: (_) => _save(),
                decoration: const InputDecoration(
                  hintText: 'What’s on your mind?',
                  border: InputBorder.none,
                  enabledBorder: InputBorder.none,
                  focusedBorder: InputBorder.none,
                  filled: false,
                ),
              ),
            ),
            const SizedBox(height: 10),
            Row(
              children: <Widget>[
                DropdownButtonHideUnderline(
                  child: DropdownButton<String>(
                    value: _collectionId,
                    isDense: true,
                    borderRadius: BorderRadius.circular(14),
                    items: <DropdownMenuItem<String>>[
                      for (final dynamic collection in collections)
                        DropdownMenuItem<String>(
                          value: collection.id as String,
                          child: Text('${collection.emoji ?? '📁'}  ${collection.name}'),
                        ),
                    ],
                    onChanged: (String? value) => setState(() => _collectionId = value),
                  ),
                ),
                const Spacer(),
                FilledButton.icon(
                  onPressed: _saving ? null : _save,
                  icon: _saving
                      ? const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white))
                      : const Icon(Icons.check_rounded, size: 18),
                  label: const Text('Save'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
