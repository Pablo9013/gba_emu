import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gba_emu/emulator/game_identity.dart';
import 'package:gba_emu/emulator/game_library.dart';
import 'package:gba_emu/emulator/gba_core.dart';
import 'package:path/path.dart' as p;

import 'fake_library.dart';

void main() {
  late Directory tmp;
  late GameLibrary lib;
  late GameFiles base;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('gba_lib_patch_test');
    lib = await GameLibrary.openAt(tmp);
    base = await addGame(lib, 'Base');
  });

  tearDown(() async {
    if (await tmp.exists()) await tmp.delete(recursive: true);
  });

  ({String rom, String patch, String out}) lastCall = (rom: '', patch: '', out: '');

  // A fake applier that writes [out] bytes and records its args.
  PatchApplier applierWriting(List<int> out) => (rom, patch, outPath) {
        lastCall = (rom: rom, patch: patch, out: outPath);
        File(outPath).writeAsBytesSync(out);
        return PatchResult.ok;
      };

  RomIdentity idOf(List<int> bytes) =>
      RomIdentity(id: sha1.convert(bytes).toString(), gameCode: '', internalTitle: '');

  test('creates a patched game with its own id, linked to the base', () async {
    final patch = p.join(tmp.path, 'Cool Hack v1.ips');
    final out = [0xBB, 0x01];
    final r = await lib.applyPatch(base, patch, apply: applierWriting(out), identity: idOf(out));

    expect(r.result, PatchResult.ok);
    expect(r.duplicate, isFalse);
    expect(r.game, isNotNull);
    expect(r.game!.name, 'Cool Hack v1');
    expect(r.game!.isPatched, isTrue);
    expect(r.game!.baseId, base.id);
    expect(r.game!.rom.existsSync(), isTrue);
    expect(p.basename(r.game!.rom.path), '${r.game!.id}.gba');
    expect(lastCall.rom, base.rom.path);
    expect(lastCall.patch, patch);
    // Distinct id => distinct per-game data from the base.
    expect(r.game!.id, isNot(base.id));
    expect(r.game!.save.path, isNot(base.save.path));
    expect(r.game!.stateDir.path, isNot(base.stateDir.path));
  });

  test('explicit name overrides the patch basename', () async {
    final out = [0xBB, 0x02];
    final r = await lib.applyPatch(base, '/x/whatever.ups',
        name: 'My Hack', apply: applierWriting(out), identity: idOf(out));
    expect(r.result, PatchResult.ok);
    expect(r.game!.name, 'My Hack');
  });

  test('re-applying the same patch is a duplicate (same content id)', () async {
    final out = [0xBB, 0x03];
    final first = await lib.applyPatch(base, '/x/Hack.ips',
        apply: applierWriting(out), identity: idOf(out));
    final second = await lib.applyPatch(base, '/x/Hack.ips',
        apply: applierWriting(out), identity: idOf(out));
    expect(first.duplicate, isFalse);
    expect(second.duplicate, isTrue);
    expect(second.game!.id, first.game!.id);
    expect((await lib.list()).where((g) => g.isPatched).length, 1);
  });

  test('propagates a mismatch and adds no game', () async {
    final before = (await lib.list()).length;
    final r = await lib.applyPatch(base, '/x/wrong.ups', apply: (rom, patch, out) {
      File(out).writeAsBytesSync([0]); // partial write before failure
      return PatchResult.mismatch;
    });
    expect(r.game, isNull);
    expect(r.result, PatchResult.mismatch);
    expect((await lib.list()).length, before);
  });

  test('returns failed and adds no game when the patch is invalid', () async {
    final before = (await lib.list()).length;
    final r = await lib.applyPatch(base, '/x/bad.ips',
        apply: (rom, pa, o) => PatchResult.failed);
    expect(r.game, isNull);
    expect(r.result, PatchResult.failed);
    expect((await lib.list()).length, before);
  });

  test('the patched ROM shows up in the library listing', () async {
    final out = [0xBB, 0x04];
    await lib.applyPatch(base, '/x/Hack.ips',
        name: 'Hack', apply: applierWriting(out), identity: idOf(out));
    final names = (await lib.list()).map((g) => g.name).toSet();
    expect(names, containsAll(['Base', 'Hack']));
  });
}
