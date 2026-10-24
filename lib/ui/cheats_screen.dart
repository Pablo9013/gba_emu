// The per-game cheats manager: a list of cheats with enable toggles, plus
// add / edit / delete. It edits a working copy of the [CheatList] and reports
// every change through [onChanged]; EmulatorScreen persists it and pushes the
// active codes to the running core. Reached from the in-game pause menu.

import 'dart:async';

import 'package:flutter/material.dart';

import '../emulator/cheats.dart';

/// Pushes the cheats manager as a full page (room for the code editor + the
/// on-screen keyboard). [onChanged] fires after every edit with the new list.
Future<void> showCheats(
  BuildContext context, {
  required CheatList list,
  required String title,
  required void Function(CheatList) onChanged,
}) {
  return Navigator.of(context).push(MaterialPageRoute<void>(
    builder: (_) => CheatsScreen(list: list, title: title, onChanged: onChanged),
  ));
}

class CheatsScreen extends StatefulWidget {
  const CheatsScreen({
    super.key,
    required this.list,
    required this.title,
    required this.onChanged,
  });

  final CheatList list;
  final String title;
  final void Function(CheatList) onChanged;

  @override
  State<CheatsScreen> createState() => _CheatsScreenState();
}

class _CheatsScreenState extends State<CheatsScreen> {
  // A mutable working copy so edits don't leak until committed through onChanged.
  late final List<Cheat> _cheats = [...widget.list.cheats];

  // Auto-dismiss timer for the "deleted" snackbar. A SnackBar with an action
  // doesn't time out on its own, so we close it explicitly via its controller.
  Timer? _undoTimer;

  @override
  void dispose() {
    _undoTimer?.cancel();
    super.dispose();
  }

  void _commit() {
    widget.onChanged(CheatList([..._cheats]));
    setState(() {});
  }

  Future<void> _addOrEdit([int? index]) async {
    final edited = await showDialog<Cheat>(
      context: context,
      builder: (_) => _CheatEditor(existing: index == null ? null : _cheats[index]),
    );
    if (edited == null) return;
    if (index == null) {
      _cheats.add(edited);
    } else {
      _cheats[index] = edited;
    }
    _commit();
  }

  void _delete(int index) {
    final removed = _cheats.removeAt(index);
    _commit();
    final messenger = ScaffoldMessenger.of(context)..hideCurrentSnackBar();
    _undoTimer?.cancel();
    final controller = messenger.showSnackBar(SnackBar(
      content: Text('Deleted "${removed.name}"'),
      action: SnackBarAction(
        label: 'Undo',
        onPressed: () {
          _undoTimer?.cancel();
          _cheats.insert(index.clamp(0, _cheats.length), removed);
          _commit();
        },
      ),
    ));
    // A SnackBarAction stops the built-in timeout, so close it ourselves.
    _undoTimer = Timer(const Duration(seconds: 4), controller.close);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: Text(widget.title)),
      floatingActionButton: FloatingActionButton.extended(
        onPressed: () => _addOrEdit(),
        icon: const Icon(Icons.add),
        label: const Text('Add cheat'),
      ),
      body: _cheats.isEmpty
          ? _EmptyState(onAdd: () => _addOrEdit())
          : ListView.separated(
              padding: const EdgeInsets.only(bottom: 96),
              itemCount: _cheats.length,
              separatorBuilder: (_, __) => const Divider(height: 1),
              itemBuilder: (context, i) {
                final c = _cheats[i];
                final lines = c.codes.length;
                return SwitchListTile(
                  value: c.enabled && !c.isEmpty,
                  onChanged: c.isEmpty
                      ? null
                      : (v) {
                          _cheats[i] = c.copyWith(enabled: v);
                          _commit();
                        },
                  title: Text(c.name,
                      maxLines: 1, overflow: TextOverflow.ellipsis),
                  subtitle: Text(c.isEmpty
                      ? 'No codes'
                      : '$lines ${lines == 1 ? 'line' : 'lines'}'),
                  secondary: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      IconButton(
                        tooltip: 'Edit',
                        icon: const Icon(Icons.edit_outlined),
                        onPressed: () => _addOrEdit(i),
                      ),
                      IconButton(
                        tooltip: 'Delete',
                        icon: const Icon(Icons.delete_outline),
                        onPressed: () => _delete(i),
                      ),
                    ],
                  ),
                );
              },
            ),
    );
  }
}

class _EmptyState extends StatelessWidget {
  const _EmptyState({required this.onAdd});
  final VoidCallback onAdd;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.videogame_asset_outlined,
                size: 56, color: colors.onSurface.withValues(alpha: 0.3)),
            const SizedBox(height: 16),
            Text('No cheats yet', style: Theme.of(context).textTheme.titleMedium),
            const SizedBox(height: 8),
            Text(
              'Add GameShark, Action Replay, Codebreaker or raw codes. '
              'Toggle each on or off while you play.',
              textAlign: TextAlign.center,
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ],
        ),
      ),
    );
  }
}

/// A dialog to enter/edit a cheat's name and code lines. Returns the new [Cheat]
/// (preserving the enabled flag when editing), or null if cancelled.
class _CheatEditor extends StatefulWidget {
  const _CheatEditor({this.existing});
  final Cheat? existing;

  @override
  State<_CheatEditor> createState() => _CheatEditorState();
}

class _CheatEditorState extends State<_CheatEditor> {
  late final TextEditingController _name =
      TextEditingController(text: widget.existing?.name ?? '');
  late final TextEditingController _codes =
      TextEditingController(text: widget.existing?.codesText ?? '');

  @override
  void dispose() {
    _name.dispose();
    _codes.dispose();
    super.dispose();
  }

  void _save() {
    final name = _name.text.trim();
    final codes = Cheat.parseCodes(_codes.text);
    Navigator.pop(
      context,
      Cheat(
        name: name.isEmpty ? 'Cheat' : name,
        codes: codes,
        enabled: widget.existing?.enabled ?? true,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text(widget.existing == null ? 'Add cheat' : 'Edit cheat'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              controller: _name,
              textCapitalization: TextCapitalization.words,
              decoration: const InputDecoration(
                labelText: 'Name',
                hintText: 'e.g. Infinite HP',
              ),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _codes,
              minLines: 3,
              maxLines: 8,
              autocorrect: false,
              enableSuggestions: false,
              style: const TextStyle(fontFamily: 'monospace'),
              decoration: const InputDecoration(
                labelText: 'Codes',
                hintText: 'One code per line\n83000F0A 0063',
                alignLabelWithHint: true,
                border: OutlineInputBorder(),
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
            onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
        FilledButton(onPressed: _save, child: const Text('Save')),
      ],
    );
  }
}
