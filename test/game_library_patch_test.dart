import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:gba_emu/emulator/game_library.dart';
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
  bool fakeApply(String rom, String patch, String out) {
    lastCall = (rom: rom, patch: patch, out: out);
    File(out).writeAsBytesSync([0xBB]);
    return true;
  }

  test('creates a new game named after the patch, with its own files', () async {
    final patch = p.join(tmp.path, 'Cool Hack v1.ips');
    final game = await lib.applyPatch(base, patch, apply: fakeApply);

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
    final game = await lib.applyPatch(base, '/x/whatever.ups',
        name: 'My Hack', apply: fakeApply);
    expect(game!.name, 'My Hack');
  });

  test('uniquifies when the name is already taken', () async {
    final patch = p.join(tmp.path, 'Hack.ips');
    final first = await lib.applyPatch(base, patch, apply: fakeApply);
    final second = await lib.applyPatch(base, patch, apply: fakeApply);
    expect(first!.name, 'Hack');
    expect(second!.name, 'Hack (2)');
    expect(second.rom.existsSync(), isTrue);
  });

  test('returns null and leaves no file when the patch fails', () async {
    final game = await lib.applyPatch(base, '/x/bad.ips',
        apply: (rom, patch, out) {
      File(out).writeAsBytesSync([0]); // simulate a partial write before failure
      return false;
    });
    expect(game, isNull);
    // The partial output was cleaned up.
    expect(File(p.join(tmp.path, 'roms', 'bad.gba')).existsSync(), isFalse);
  });

  test('the patched ROM shows up in the library listing', () async {
    await lib.applyPatch(base, p.join(tmp.path, 'Hack.ips'), apply: fakeApply);
    final names = (await lib.list()).map((g) => g.name).toSet();
    expect(names, containsAll(['Base', 'Hack']));
  });
}
