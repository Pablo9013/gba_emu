import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:gba_emu/emulator/game_library.dart';
import 'package:path/path.dart' as p;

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

  // Creates a full set of files for a game and returns its GameFiles.
  Future<GameFiles> makeGame(String name, {int romByte = 0xAA}) async {
    final rom = File(p.join(tmp.path, 'roms', '$name.gba'));
    await rom.writeAsBytes([romByte]);
    final game = lib.filesFor(rom);
    await game.save.parent.create(recursive: true);
    await game.save.writeAsBytes([1, 2, 3]);
    await game.states.stateFile(1).writeAsBytes([4, 5]);
    await game.states.thumbnailFile(1).writeAsBytes([6]);
    final cheats = File(p.join(tmp.path, 'cheats', '$name.json'));
    await cheats.parent.create(recursive: true);
    await cheats.writeAsString('{"version":1,"cheats":[]}');
    return game;
  }

  List<File> associated(String name) => [
        File(p.join(tmp.path, 'roms', '$name.gba')),
        File(p.join(tmp.path, 'saves', '$name.sav')),
        File(p.join(tmp.path, 'states', '$name.ss1')),
        File(p.join(tmp.path, 'states', '$name.ss1.png')),
        File(p.join(tmp.path, 'cheats', '$name.json')),
      ];

  group('delete', () {
    test('removes the ROM and every associated file', () async {
      final game = await makeGame('Game A');
      for (final f in associated('Game A')) {
        expect(f.existsSync(), isTrue, reason: '${f.path} should exist first');
      }
      await lib.delete(game);
      for (final f in associated('Game A')) {
        expect(f.existsSync(), isFalse, reason: '${f.path} should be gone');
      }
    });

    test('leaves other games untouched (e.g. a patched entry)', () async {
      final base = await makeGame('Base');
      await makeGame('Base (hack)'); // a patched entry is just another game
      await lib.delete(base);
      for (final f in associated('Base')) {
        expect(f.existsSync(), isFalse);
      }
      for (final f in associated('Base (hack)')) {
        expect(f.existsSync(), isTrue, reason: 'patched entry must survive');
      }
    });

    test('is a no-op when files are already gone', () async {
      final game = await makeGame('Gone');
      await lib.delete(game);
      await lib.delete(game); // should not throw
      expect(associated('Gone').every((f) => !f.existsSync()), isTrue);
    });
  });

  group('rename', () {
    test('moves every associated file and keeps them attached', () async {
      await makeGame('Old Name', romByte: 0x11);
      final game = lib.filesFor(File(p.join(tmp.path, 'roms', 'Old Name.gba')));

      final renamed = await lib.rename(game, 'New Name');
      expect(renamed, isNotNull);
      expect(renamed!.name, 'New Name');

      // Old files gone, new files present with preserved content.
      for (final f in associated('Old Name')) {
        expect(f.existsSync(), isFalse, reason: '${f.path} should be moved');
      }
      for (final f in associated('New Name')) {
        expect(f.existsSync(), isTrue, reason: '${f.path} should exist');
      }
      expect(renamed.rom.readAsBytesSync(), [0x11]);
      expect(renamed.save.readAsBytesSync(), [1, 2, 3]);
      // The resolved GameFiles points at the moved save/states/cheats.
      expect(renamed.save.path, p.join(tmp.path, 'saves', 'New Name.sav'));
      expect(renamed.states.stateFile(1).readAsBytesSync(), [4, 5]);
    });

    test('a patched entry renames without touching its base', () async {
      await makeGame('Base');
      await makeGame('Hack');
      final hack = lib.filesFor(File(p.join(tmp.path, 'roms', 'Hack.gba')));
      await lib.rename(hack, 'Hack v2');
      expect(associated('Hack v2').every((f) => f.existsSync()), isTrue);
      expect(associated('Base').every((f) => f.existsSync()), isTrue);
    });

    test('refuses a name already taken by another game', () async {
      await makeGame('A');
      await makeGame('B');
      final a = lib.filesFor(File(p.join(tmp.path, 'roms', 'A.gba')));
      final result = await lib.rename(a, 'B');
      expect(result, isNull);
      // A's files are untouched.
      expect(associated('A').every((f) => f.existsSync()), isTrue);
    });

    test('empty / whitespace name returns null', () async {
      final game = await makeGame('Keep');
      expect(await lib.rename(game, '   '), isNull);
      expect(await lib.rename(game, '.gba'), isNull);
    });

    test('renaming to the same name is a no-op', () async {
      final game = await makeGame('Same');
      final r = await lib.rename(game, 'Same');
      expect(r!.name, 'Same');
      expect(associated('Same').every((f) => f.existsSync()), isTrue);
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
