import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:gba_emu/emulator/game_library.dart';
import 'package:path/path.dart' as p;

import 'fake_library.dart';

void main() {
  late Directory tmp;
  late GameLibrary lib;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('gba_lib_manage_test');
    lib = await GameLibrary.openAt(tmp);
  });

  tearDown(() async {
    if (await tmp.exists()) await tmp.delete(recursive: true);
  });

  // Imports a game (content-hashed id) and fills in a save, a state slot + its
  // thumbnail, and a cheats file, all under the game's id.
  Future<GameFiles> makeGame(String name) async {
    final game = await addGame(lib, name);
    await game.save.parent.create(recursive: true);
    await game.save.writeAsBytes([1, 2, 3]);
    await game.states.ensureDir();
    await game.states.stateFile(1).writeAsBytes([4, 5]);
    await game.states.thumbnailFile(1).writeAsBytes([6]);
    await game.cheatsFile.parent.create(recursive: true);
    await game.cheatsFile.writeAsString('{"version":1,"cheats":[]}');
    return game;
  }

  List<File> associated(GameFiles g) => [
        g.rom,
        g.save,
        g.states.stateFile(1),
        g.states.thumbnailFile(1),
        g.cheatsFile,
      ];

  group('delete', () {
    test('removes the ROM and every associated file + the index entry', () async {
      final game = await makeGame('Game A');
      for (final f in associated(game)) {
        expect(f.existsSync(), isTrue, reason: '${f.path} should exist first');
      }
      await lib.delete(game);
      for (final f in associated(game)) {
        expect(f.existsSync(), isFalse, reason: '${f.path} should be gone');
      }
      expect(lib.gameById(game.id), isNull);
      expect((await lib.list()).any((g) => g.id == game.id), isFalse);
    });

    test('leaves other games untouched (e.g. a patched entry)', () async {
      final base = await makeGame('Base');
      final hack = await addPatched(lib, base, 'Base (hack)');
      await hack.states.ensureDir();
      await hack.states.stateFile(1).writeAsBytes([9]);

      await lib.delete(base);
      for (final f in associated(base)) {
        expect(f.existsSync(), isFalse);
      }
      expect(hack.rom.existsSync(), isTrue, reason: 'patched ROM must survive');
      expect(hack.states.stateFile(1).existsSync(), isTrue);
      expect(lib.gameById(hack.id), isNotNull);
    });

    test('is a no-op when files are already gone', () async {
      final game = await makeGame('Gone');
      await lib.delete(game);
      await lib.delete(game); // should not throw
      expect(associated(game).every((f) => !f.existsSync()), isTrue);
    });
  });

  group('rename (display name only)', () {
    test('changes the name but keeps the id and all files in place', () async {
      final game = await makeGame('Old Name');
      final romPath = game.rom.path;
      final savePath = game.save.path;

      final renamed = await lib.rename(game, 'New Name');
      expect(renamed, isNotNull);
      expect(renamed!.name, 'New Name');
      expect(renamed.id, game.id, reason: 'identity is content-based, unchanged');

      // Nothing moved: same id-keyed paths, same content.
      expect(renamed.rom.path, romPath);
      expect(renamed.save.path, savePath);
      expect(renamed.save.readAsBytesSync(), [1, 2, 3]);
      expect(renamed.states.stateFile(1).readAsBytesSync(), [4, 5]);

      // The index reflects the new name.
      expect(lib.gameById(game.id)!.name, 'New Name');
    });

    test('allows a name already used by another game (id is identity)', () async {
      await makeGame('A');
      final b = await makeGame('B');
      final r = await lib.rename(b, 'A');
      expect(r, isNotNull);
      expect(r!.name, 'A');
      // Two distinct games may now share the display name "A".
      final names = (await lib.list()).map((g) => g.name).toList();
      expect(names.where((n) => n == 'A').length, 2);
    });

    test('empty / whitespace name returns null', () async {
      final game = await makeGame('Keep');
      expect(await lib.rename(game, '   '), isNull);
      expect(await lib.rename(game, '.gba'), isNull);
      expect(lib.gameById(game.id)!.name, 'Keep');
    });
  });

  group('sanitizeGameName', () {
    test('trims, strips illegal characters and a trailing .gba', () {
      expect(GameLibrary.sanitizeGameName('  Pokémon: Fire/Red.gba '), 'Pokémon FireRed');
      expect(GameLibrary.sanitizeGameName('a<b>c?'), 'abc');
      expect(GameLibrary.sanitizeGameName('   '), isEmpty);
    });
  });

  group('importBios', () {
    test('rejects a wrong-sized file', () async {
      final f = File(p.join(tmp.path, 'small.bin'));
      await f.writeAsBytes(List<int>.filled(1024, 0));
      expect(await lib.importBios(f.path), BiosResult.wrongSize);
      expect(lib.hasBios(), isFalse);
    });

    test('rejects a 16 KiB file with the wrong checksum', () async {
      final f = File(p.join(tmp.path, 'fake_bios.bin'));
      await f.writeAsBytes(List<int>.filled(GameLibrary.biosSize, 0));
      expect(await lib.importBios(f.path), BiosResult.wrongChecksum);
      expect(lib.hasBios(), isFalse);
    });

    test('ioError when the file is missing', () async {
      expect(await lib.importBios('/no/such/bios.bin'), BiosResult.ioError);
    });

    test('removeBios clears an installed BIOS', () async {
      await lib.biosFile.parent.create(recursive: true);
      await lib.biosFile.writeAsBytes([0]);
      expect(lib.hasBios(), isTrue);
      await lib.removeBios();
      expect(lib.hasBios(), isFalse);
    });
  });
}
