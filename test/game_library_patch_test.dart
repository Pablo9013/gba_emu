import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:gba_emu/emulator/game_library.dart';
import 'package:gba_emu/emulator/gba_core.dart';
import 'package:path/path.dart' as p;

void main() {
  late Directory tmp;
  late GameLibrary lib;
  late GameFiles base;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('gba_lib_patch_test');
    lib = await GameLibrary.openAt(tmp);
    // A base ROM in the library.
    final rom = File(p.join(tmp.path, 'roms', 'Base.gba'));
    await rom.writeAsBytes(List<int>.filled(16, 0xAA));
    base = lib.filesFor(rom);
  });

  tearDown(() async {
    if (await tmp.exists()) await tmp.delete(recursive: true);
  });

  // A fake applier that "patches" by writing a marker file (records its args).
  ({String rom, String patch, String out}) lastCall =
      (rom: '', patch: '', out: '');
  PatchResult fakeApply(String rom, String patch, String out) {
    lastCall = (rom: rom, patch: patch, out: out);
    File(out).writeAsBytesSync([0xBB]);
    return PatchResult.ok;
  }

  test('creates a new game named after the patch, with its own files', () async {
    final patch = p.join(tmp.path, 'Cool Hack v1.ips');
    final (:game, :result) = await lib.applyPatch(base, patch, apply: fakeApply);

    expect(result, PatchResult.ok);
    expect(game, isNotNull);
    expect(game!.name, 'Cool Hack v1');
    expect(p.basename(game.rom.path), 'Cool Hack v1.gba');
    expect(game.rom.existsSync(), isTrue);
    // Applier was called with the base ROM, the patch, and the new ROM path.
    expect(lastCall.rom, base.rom.path);
    expect(lastCall.patch, patch);
    expect(lastCall.out, game.rom.path);
    // The patched game gets its own save/state identity (distinct from base).
    expect(game.save.path, isNot(base.save.path));
    expect(game.states.stateFile(0).path, isNot(base.states.stateFile(0).path));
  });

  test('explicit name overrides the patch basename', () async {
    final (:game, :result) = await lib.applyPatch(base, '/x/whatever.ups',
        name: 'My Hack', apply: fakeApply);
    expect(result, PatchResult.ok);
    expect(game!.name, 'My Hack');
  });

  test('uniquifies when the name is already taken', () async {
    final patch = p.join(tmp.path, 'Hack.ips');
    final first = await lib.applyPatch(base, patch, apply: fakeApply);
    final second = await lib.applyPatch(base, patch, apply: fakeApply);
    expect(first.game!.name, 'Hack');
    expect(second.game!.name, 'Hack (2)');
    expect(second.game!.rom.existsSync(), isTrue);
  });

  test('propagates a mismatch and leaves no file', () async {
    final (:game, :result) = await lib.applyPatch(base, '/x/wrong.ups',
        apply: (rom, patch, out) {
      File(out).writeAsBytesSync([0]); // simulate a partial write before failure
      return PatchResult.mismatch;
    });
    expect(game, isNull);
    expect(result, PatchResult.mismatch);
    expect(File(p.join(tmp.path, 'roms', 'wrong.gba')).existsSync(), isFalse);
  });

  test('returns failed and leaves no file when the patch is invalid', () async {
    final (:game, :result) =
        await lib.applyPatch(base, '/x/bad.ips', apply: (r, pa, o) => PatchResult.failed);
    expect(game, isNull);
    expect(result, PatchResult.failed);
    expect(File(p.join(tmp.path, 'roms', 'bad.gba')).existsSync(), isFalse);
  });

  test('the patched ROM shows up in the library listing', () async {
    await lib.applyPatch(base, p.join(tmp.path, 'Hack.ips'), apply: fakeApply);
    final names = (await lib.list()).map((g) => g.name).toSet();
    expect(names, containsAll(['Base', 'Hack']));
  });
}
