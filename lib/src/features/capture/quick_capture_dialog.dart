import 'package:material_ui/material_ui.dart';

import '../../app_controller.dart';
import '../../core/models.dart';
import '../../ui/theme.dart';
import '../../ui/widgets/common.dart';

/// A single-field capture sheet, opened from the global keybinding, the tray
/// equivalent (`trove capture`) or the app menu.
///
/// Deliberately tiny: one field, one collection picker, Enter to save. The point
/// is to be faster than opening any other app.
class QuickCaptureDialog extends StatefulWidget {
  const QuickCaptureDialog({super.key, required this.controller, this.initialText});

  final TroveController controller;
  final String? initialText;

  @override
  State<QuickCaptureDialog> createState() => _QuickCaptureDialogState();
}

class _QuickCaptureDialogState extends State<QuickCaptureDialog> {
  late final TextEditingController _text = TextEditingController(text: widget.initialText ?? '');
  late final FocusNode _focus = FocusNode();
  String? _collectionId;
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    _collectionId = widget.controller.selectedCollectionId;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _focus.requestFocus();
      _text.selection = TextSelection.collapsed(offset: _text.text.length);
    });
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
    final controller = widget.controller;
    final String collectionId = _collectionId ?? controller.requireEngine.defaultCollection?.id ?? '';
    setState(() => _saving = true);
    try {
      await controller.requireEngine.addText(collectionId: collectionId, text: value);
      if (mounted) {
        Navigator.of(context).pop();
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Saved to Trove'), duration: Duration(milliseconds: 1100)),
        );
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
    final List<Collection> collections = widget.controller.engine?.collections() ?? const <Collection>[];
    return Dialog(
      alignment: Alignment.topCenter,
      insetPadding: const EdgeInsets.fromLTRB(24, 90, 24, 24),
      backgroundColor: Colors.transparent,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 560),
        child: Container(
          padding: const EdgeInsets.fromLTRB(18, 16, 18, 12),
          decoration: BoxDecoration(
            color: scheme.surfaceContainerHigh,
            borderRadius: BorderRadius.circular(20),
            border: Border.all(color: scheme.outlineVariant.withValues(alpha: 0.7)),
            boxShadow: <BoxShadow>[
              BoxShadow(color: scheme.shadow.withValues(alpha: 0.35), blurRadius: 40, offset: const Offset(0, 18)),
            ],
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Row(
                children: <Widget>[
                  const TroveMark(size: 22),
                  const SizedBox(width: 9),
                  Text('Quick capture', style: Theme.of(context).textTheme.titleSmall),
                  const Spacer(),
                  Text(
                    '⏎ save · esc close',
                    style: Theme.of(context).textTheme.labelSmall?.copyWith(color: scheme.outline),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              TextField(
                controller: _text,
                focusNode: _focus,
                minLines: 2,
                maxLines: 8,
                style: Theme.of(context).textTheme.bodyLarge?.copyWith(height: 1.4),
                decoration: const InputDecoration(
                  hintText: 'What’s on your mind?',
                  filled: false,
                  border: InputBorder.none,
                  enabledBorder: InputBorder.none,
                  focusedBorder: InputBorder.none,
                ),
                onSubmitted: (_) => _save(),
              ),
              const SizedBox(height: 8),
              Row(
                children: <Widget>[
                  if (collections.isNotEmpty)
                    DropdownButtonHideUnderline(
                      child: DropdownButton<String>(
                        value: _collectionId,
                        isDense: true,
                        borderRadius: BorderRadius.circular(14),
                        style: Theme.of(context).textTheme.bodySmall,
                        items: <DropdownMenuItem<String>>[
                          for (final Collection collection in collections)
                            DropdownMenuItem<String>(
                              value: collection.id,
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
      ),
    );
  }
}
