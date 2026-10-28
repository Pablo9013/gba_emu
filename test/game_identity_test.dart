// Milestone 2: a game's identity is the SHA-1 of its ROM contents, so saves and
// states stay attached across renames, file moves and new phones.

import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gba_emu/emulator/game_identity.dart';
import 'package:gba_emu/emulator/game_library.dart';
import 'package:path/path.dart' as p;

void main() {
  group('parseRomHeader', () {
    test('reads the internal title and game code', () {
      final bytes = List<int>.filled(0xC0, 0);
      for (final (i, c) in 'POKEMON FIRE'.codeUnits.indexed) {
        bytes[0xA0 + i] = c;
      }
      for (final (i, c) in 'BPRE'.codeUnits.indexed) {
        bytes[0xAC + i] = c;
      }
      final h = parseRomHeader(bytes);
      expect(h.title, 'POKEMON FIRE');
      expect(h.code, 'BPRE');
    });

    test('is empty for a ROM shorter than the header', () {
      final h = parseRomHeader([0, 1, 2]);
      expect(h.code, '');
      expect(h.title, '');
    });

    test('stops at NUL and drops non-printable bytes', () {
      final bytes = List<int>.filled(0xC0, 0);
      bytes[0xA0] = 0x41; // 'A'
      bytes[0xA1] = 0x42; // 'B'
      bytes[0xA2] = 0x00; // NUL -> stop
      bytes[0xA3] = 0x43; // 'C' (after NUL, ignored)
      expect(parseRomHeader(bytes).title, 'AB');
    });
  });

  group('identifyRom (SHA-1 of contents)', () {
    late Directory tmp;
    setUp(() async => tmp = await Directory.systemTemp.createTemp('gba_id'));
    tearDown(() async => tmp.delete(recursive: true));

    test('id equals the sha1 of the bytes; header is parsed', () async {
      final bytes = List<int>.generate(0xC0, (i) => i & 0xFF);
      for (final (i, c) in 'ZELD'.codeUnits.indexed) {
        bytes[0xAC + i] = c;
      }
      final f = File(p.join(tmp.path, 'a.gba'))..writeAsBytesSync(bytes);
      final id = await identifyRom(f.path);
      expect(id.id, sha1.convert(bytes).toString());
      expect(id.gameCode, 'ZELD');
    });

    test('same contents at a different path give the same id', () async {
      final bytes = List<int>.filled(64, 0x42);
      final a = File(p.join(tmp.path, 'one.gba'))..writeAsBytesSync(bytes);
      final b = File(p.join(tmp.path, 'two (copy).gba'))..writeAsBytesSync(bytes);
      expect((await identifyRom(a.path)).id, (await identifyRom(b.path)).id);
    });

    test('different contents give different ids', () async {
      final a = File(p.join(tmp.path, 'a.gba'))..writeAsBytesSync([1, 2, 3]);
      final b = File(p.join(tmp.path, 'b.gba'))..writeAsBytesSync([1, 2, 4]);
      expect((await identifyRom(a.path)).id, isNot((await identifyRom(b.path)).id));
    });
  });

  group('library identity: dedup, reattach, rename, delete, persistence', () {
    late Directory root;
    late GameLibrary lib;

    setUp(() async {
      root = await Directory.systemTemp.createTemp('gba_id_lib');
      lib = await GameLibrary.openAt(root);
    });
    tearDown(() async => root.delete(recursive: true));

    // Writes a source ROM with [bytes] under [filename] and imports it (real
    // content hashing, no injected identity).
    Future<ImportResult> importBytes(String filename, List<int> bytes) async {
      final dir = await Directory.systemTemp.createTemp('gba_src');
      final f = File(p.join(dir.path, filename))..writeAsBytesSync(bytes);
      final r = await lib.import(f.path);
      await dir.delete(recursive: true);
      return r;
    }

    test('re-importing the same ROM is a duplicate, not a second copy', () async {
      final first = await importBytes('Game.gba', [9, 9, 9, 1]);
      expect(first.status, ImportStatus.added);
      final again = await importBytes('Renamed On Disk.gba', [9, 9, 9, 1]);
      expect(again.status, ImportStatus.duplicate);
      expect(again.game.id, first.game.id);
      expect((await lib.list()).length, 1);
    });

    test('identity survives a rename and keeps saves attached', () async {
      final r = await importBytes('Original.gba', [1, 2, 3, 4, 5]);
      await r.game.save.writeAsBytes([0xCA, 0xFE]);
      final renamed = await lib.rename(r.game, 'New Title');
      expect(renamed!.id, r.game.id);
      expect(renamed.save.readAsBytesSync(), [0xCA, 0xFE]);
      // The same content still resolves to the renamed game.
      final again = await importBytes('whatever.gba', [1, 2, 3, 4, 5]);
      expect(again.status, ImportStatus.duplicate);
      expect(again.game.name, 'New Title');
    });

    test('orphaned saves reattach when the ROM is re-imported', () async {
      final r = await importBytes('Lost.gba', [7, 7, 7, 7]);
      await r.game.save.writeAsBytes([0x11, 0x22]);
      await r.game.states.ensureDir();
      await r.game.states.stateFile(0).writeAsBytes([0x33]);
      // Simulate a backup restore: ROM gone, data + index remain.
      await r.game.rom.delete();
      expect((await lib.list()).any((g) => g.id == r.game.id), isFalse);

      final again = await importBytes('Found Again.gba', [7, 7, 7, 7]);
      expect(again.status, ImportStatus.reattached);
      expect(again.game.id, r.game.id);
      expect(again.game.save.readAsBytesSync(), [0x11, 0x22]);
      expect(again.game.states.stateFile(0).readAsBytesSync(), [0x33]);
      expect((await lib.list()).length, 1);
    });

    test('reattaches even if only the data survived (no index entry)', () async {
      final bytes = [5, 4, 3, 2, 1];
      final id = sha1.convert(bytes).toString();
      final save = File(p.join(root.path, 'saves', '$id.sav'))
        ..createSync(recursive: true);
      await save.writeAsBytes([0xAB]);

      final again = await importBytes('Restored.gba', bytes);
      expect(again.status, ImportStatus.reattached);
      expect(again.game.id, id);
      expect(again.game.save.readAsBytesSync(), [0xAB]);
    });

    test('delete removes the ROM, save, states, cheats and index entry', () async {
      final r = await importBytes('Doomed.gba', [8, 8, 8]);
      await r.game.save.writeAsBytes([1]);
      await r.game.states.ensureDir();
      await r.game.states.stateFile(0).writeAsBytes([2]);
      await r.game.cheatsFile.create(recursive: true);
      await r.game.cheatsFile.writeAsString('{}');

      await lib.delete(r.game);
      expect(r.game.rom.existsSync(), isFalse);
      expect(r.game.save.existsSync(), isFalse);
      expect(r.game.stateDir.existsSync(), isFalse);
      expect(r.game.cheatsFile.existsSync(), isFalse);
      expect(lib.gameById(r.game.id), isNull);
    });

    test('the index persists across reopen', () async {
      final r = await importBytes('Persist.gba', [1, 1, 2, 3, 5, 8]);
      final lib2 = await GameLibrary.openAt(root);
      expect(lib2.gameById(r.game.id)?.name, r.game.name);
    });
  });
}
