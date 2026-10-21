// A modal grid of save-state slots (auto + 4 manual) showing each slot's
// thumbnail and timestamp, with Save / Load actions. Picking an action pops the
// sheet and calls back; EmulatorScreen does the actual save/load + toast.

import 'package:flutter/material.dart';

import '../emulator/save_states.dart';

Future<void> showStateSlots(
  BuildContext context, {
  required SaveStateManager states,
  required String title,
  required void Function(int slot) onSave,
  required void Function(int slot) onLoad,
}) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    builder: (_) => _StateSlotsSheet(
      states: states,
      title: title,
      onSave: onSave,
      onLoad: onLoad,
    ),
  );
}

class _StateSlotsSheet extends StatelessWidget {
  const _StateSlotsSheet({
    required this.states,
    required this.title,
    required this.onSave,
    required this.onLoad,
  });

  final SaveStateManager states;
  final String title;
  final void Function(int slot) onSave;
  final void Function(int slot) onLoad;

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.only(bottom: 12, left: 4),
              child: Text(title, style: Theme.of(context).textTheme.titleMedium),
            ),
            FutureBuilder<List<SlotInfo>>(
              future: states.list(),
              builder: (context, snapshot) {
                final slots = snapshot.data;
                if (slots == null) {
                  return const Padding(
                    padding: EdgeInsets.all(32),
                    child: Center(child: CircularProgressIndicator()),
                  );
                }
                return GridView.count(
                  crossAxisCount: 2,
                  shrinkWrap: true,
                  physics: const NeverScrollableScrollPhysics(),
                  childAspectRatio: 1.15,
                  crossAxisSpacing: 12,
                  mainAxisSpacing: 12,
                  children: [for (final info in slots) _SlotCard(info, onSave, onLoad)],
                );
              },
            ),
          ],
        ),
      ),
    );
  }
}

class _SlotCard extends StatelessWidget {
  const _SlotCard(this.info, this.onSave, this.onLoad);

  final SlotInfo info;
  final void Function(int slot) onSave;
  final void Function(int slot) onLoad;

  String get _label => info.isAuto ? 'Auto' : 'Slot ${info.slot}';

  String get _subtitle {
    final at = info.savedAt;
    if (at == null) return 'Empty';
    String two(int n) => n.toString().padLeft(2, '0');
    return '${at.year}-${two(at.month)}-${two(at.day)}  ${two(at.hour)}:${two(at.minute)}';
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Card(
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Expanded(
            child: ColoredBox(
              color: Colors.black,
              child: info.hasThumbnail
                  ? Image.file(
                      info.thumbnail,
                      key: ValueKey(info.savedAt), // refresh when overwritten
                      fit: BoxFit.contain,
                      filterQuality: FilterQuality.none,
                      gaplessPlayback: true,
                    )
                  : Icon(
                      info.exists ? Icons.save : Icons.save_outlined,
                      color: colors.onSurface.withValues(alpha: 0.3),
                    ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(_label, style: Theme.of(context).textTheme.labelLarge),
                      Text(_subtitle,
                          style: Theme.of(context).textTheme.bodySmall,
                          overflow: TextOverflow.ellipsis),
                    ],
                  ),
                ),
                IconButton(
                  tooltip: 'Save',
                  visualDensity: VisualDensity.compact,
                  icon: const Icon(Icons.save),
                  onPressed: () {
                    Navigator.pop(context);
                    onSave(info.slot);
                  },
                ),
                IconButton(
                  tooltip: 'Load',
                  visualDensity: VisualDensity.compact,
                  icon: const Icon(Icons.play_arrow),
                  onPressed: info.exists
                      ? () {
                          Navigator.pop(context);
                          onLoad(info.slot);
                        }
                      : null,
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
