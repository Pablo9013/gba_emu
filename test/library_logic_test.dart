import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:gba_emu/emulator/game_library.dart';
import 'package:gba_emu/emulator/save_states.dart';
import 'package:gba_emu/ui/relative_time.dart';
import 'package:path/path.dart' as p;

void main() {
  group('searchGames (case- and accent-insensitive)', () {
    late Directory tmp;
    late GameLibrary lib;
    late List<GameFiles> games;

    setUp(() async {
      tmp = await Directory.systemTemp.createTemp('gba_search_test');
      lib = await GameLibrary.openAt(tmp);
      GameFiles g(String name) => lib.filesFor(File(p.join(tmp.path, 'roms', '$name.gba')));
      games = [g('Pokémon FireRed'), g('Metroid Fusion'), g('Golden Sun')];
    });
    tearDown(() async => tmp.delete(recursive: true));

    test('empty query returns everything', () {
      expect(searchGames(games, '  ').length, 3);
    });
    test('case-insensitive', () {
      expect(searchGames(games, 'metroid').single.name, 'Metroid Fusion');
    });
    test('accent-insensitive both ways', () {
      expect(searchGames(games, 'pokemon').single.name, 'Pokémon FireRed');
      expect(searchGames(games, 'POKÉMON').single.name, 'Pokémon FireRed');
    });
    test('substring match', () {
      expect(searchGames(games, 'sun').single.name, 'Golden Sun');
    });
    test('no match returns empty', () {
      expect(searchGames(games, 'zelda'), isEmpty);
    });
  });

  group('jumpBackInGame', () {
    late Directory tmp;
    late GameLibrary lib;

    setUp(() async {
      tmp = await Directory.systemTemp.createTemp('gba_jump_test');
      lib = await GameLibrary.openAt(tmp);
    });
    tearDown(() async => tmp.delete(recursive: true));

    Future<GameFiles> game(String name, {bool auto = false}) async {
      final rom = File(p.join(tmp.path, 'roms', '$name.gba'));
      await rom.writeAsBytes([0]);
      final g = lib.filesFor(rom);
      if (auto) {
        await g.states.stateFile(SaveStateManager.autoSlot).writeAsBytes([1]);
      }
      return g;
    }

    test('null when no game has an auto state', () async {
      final games = [await game('A'), await game('B')];
      expect(jumpBackInGame(games), isNull);
    });

    test('picks the most recently auto-saved game', () async {
      final a = await game('A', auto: true);
      await Future<void>.delayed(const Duration(milliseconds: 60));
      final b = await game('B', auto: true);
      await Future<void>.delayed(const Duration(milliseconds: 60));
      // Re-touch A's auto state so it becomes the most recent.
      await a.states.stateFile(SaveStateManager.autoSlot).writeAsBytes([2]);
      expect(jumpBackInGame([a, b, await game('C')])!.name, 'A');
    });

    test('ignores games without an auto state', () async {
      final withAuto = await game('Saved', auto: true);
      final games = [await game('Fresh'), withAuto];
      expect(jumpBackInGame(games)!.name, 'Saved');
    });
  });

  group('relativeTime', () {
    final now = DateTime(2026, 1, 1, 12);
    test('buckets', () {
      expect(relativeTime(now.subtract(const Duration(seconds: 5)), now: now), 'just now');
      expect(relativeTime(now.subtract(const Duration(minutes: 2)), now: now), '2 m ago');
      expect(relativeTime(now.subtract(const Duration(hours: 2)), now: now), '2 h ago');
      expect(relativeTime(now.subtract(const Duration(days: 3)), now: now), '3 d ago');
      expect(relativeTime(now.subtract(const Duration(days: 20)), now: now), '2 w ago');
    });
  });
}
