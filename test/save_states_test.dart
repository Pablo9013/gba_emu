import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:gba_emu/emulator/save_states.dart';
import 'package:path/path.dart' as p;

void main() {
  late Directory tmp;
  late SaveStateManager mgr;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('gba_states_test');
    mgr = SaveStateManager(stateDir: tmp, gameName: 'Test Game');
  });

  tearDown(() async {
    if (await tmp.exists()) await tmp.delete(recursive: true);
  });

  test('slot order is auto (0) then 1..4', () {
    expect(SaveStateManager.slotOrder, [0, 1, 2, 3, 4]);
    expect(SaveStateManager.autoSlot, 0);
    expect(SaveStateManager.manualSlots, 4);
  });

  test('state and thumbnail paths match the game name and slot', () {
    expect(p.basename(mgr.stateFile(0).path), 'Test Game.ss0');
    expect(p.basename(mgr.stateFile(3).path), 'Test Game.ss3');
    expect(p.basename(mgr.thumbnailFile(0).path), 'Test Game.ss0.png');
    expect(p.basename(mgr.thumbnailFile(3).path), 'Test Game.ss3.png');
  });

  test('a missing slot reports not-existing with no timestamp', () async {
    final info = await mgr.slotInfo(2);
    expect(info.exists, false);
    expect(info.savedAt, isNull);
    expect(info.hasThumbnail, false);
    expect(info.isAuto, false);
  });

  test('an existing slot reports exists + a timestamp', () async {
    await mgr.stateFile(1).writeAsBytes([1, 2, 3]);
    final info = await mgr.slotInfo(1);
    expect(info.exists, true);
    expect(info.savedAt, isNotNull);
    expect(info.hasThumbnail, false); // no PNG written
  });

  test('hasThumbnail is true only when both state and PNG exist', () async {
    await mgr.stateFile(1).writeAsBytes([1]);
    await mgr.thumbnailFile(1).writeAsBytes([2]);
    final info = await mgr.slotInfo(1);
    expect(info.hasThumbnail, true);
  });

  test('slot 0 is flagged as the auto slot', () async {
    final info = await mgr.slotInfo(0);
    expect(info.isAuto, true);
  });

  test('hasAutoSave reflects the auto slot file', () async {
    expect(mgr.hasAutoSave(), false);
    await mgr.stateFile(SaveStateManager.autoSlot).writeAsBytes([1]);
    expect(mgr.hasAutoSave(), true);
  });

  test('list returns all five slots in order', () async {
    await mgr.stateFile(0).writeAsBytes([1]);
    await mgr.stateFile(4).writeAsBytes([1]);
    final slots = await mgr.list();
    expect(slots.map((s) => s.slot), [0, 1, 2, 3, 4]);
    expect(slots[0].exists, true); // auto
    expect(slots[1].exists, false);
    expect(slots[4].exists, true);
  });

  test('different games do not share slot files', () {
    final other = SaveStateManager(stateDir: tmp, gameName: 'Other Game');
    expect(mgr.stateFile(1).path, isNot(other.stateFile(1).path));
  });
}
