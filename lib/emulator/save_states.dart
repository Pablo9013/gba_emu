// Save-state slot bookkeeping: one auto slot plus four manual slots per game.
//
// Each slot is a state file written by the native core (mCoreSaveStateNamed)
// and an optional PNG thumbnail written by Dart from the framebuffer (mGBA's
// PNG support is compiled out of our lean build). This class only computes
// paths and reads filesystem metadata, so it is pure Dart and unit-tested.

import 'dart:io';

import 'package:path/path.dart' as p;

/// Metadata about one save-state slot.
class SlotInfo {
  const SlotInfo({
    required this.slot,
    required this.state,
    required this.thumbnail,
    required this.exists,
    required this.savedAt,
  });

  /// 0 is the auto slot; 1..[SaveStateManager.manualSlots] are manual.
  final int slot;
  final File state;
  final File thumbnail;
  final bool exists;
  final DateTime? savedAt;

  bool get isAuto => slot == SaveStateManager.autoSlot;
  bool get hasThumbnail => exists && thumbnail.existsSync();
}

class SaveStateManager {
  SaveStateManager({required this.stateDir});

  /// The per-game state directory: gba/states/<game id>/.
  final Directory stateDir;

  static const int autoSlot = 0;
  static const int manualSlots = 4;

  /// All slot numbers in display order: auto first, then 1..manualSlots.
  static List<int> get slotOrder =>
      [autoSlot, for (var i = 1; i <= manualSlots; i++) i];

  /// The state file for [slot] ("0.ss" for auto, "1.ss".. inside [stateDir]).
  File stateFile(int slot) => File(p.join(stateDir.path, '$slot.ss'));

  /// The thumbnail that sits next to the state file.
  File thumbnailFile(int slot) => File(p.join(stateDir.path, '$slot.png'));

  /// Ensures the per-game state directory exists before a slot is written.
  Future<void> ensureDir() => stateDir.create(recursive: true);

  Future<SlotInfo> slotInfo(int slot) async {
    final file = stateFile(slot);
    final exists = await file.exists();
    return SlotInfo(
      slot: slot,
      state: file,
      thumbnail: thumbnailFile(slot),
      exists: exists,
      savedAt: exists ? await file.lastModified() : null,
    );
  }

  /// All slots in display order (auto, 1..manualSlots).
  Future<List<SlotInfo>> list() async =>
      [for (final slot in slotOrder) await slotInfo(slot)];

  /// Whether a resumable auto-save exists for this game.
  bool hasAutoSave() => stateFile(autoSlot).existsSync();
}
