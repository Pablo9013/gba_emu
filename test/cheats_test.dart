import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:gba_emu/emulator/cheats.dart';

class _MemStore implements CheatStore {
  String? data;
  @override
  Future<String?> read() async => data;
  @override
  Future<void> write(String d) async => data = d;
}

void main() {
  group('Cheat normalisation', () {
    test('trims, upper-cases, collapses whitespace, drops blanks', () {
      final c = Cheat(name: 'Infinite HP', codes: [
        '  83000f0a 0063 ',
        '',
        '3200\t0f0b   00ff',
        '   ',
      ]);
      expect(c.codes, ['83000F0A 0063', '3200 0F0B 00FF']);
      expect(c.isEmpty, isFalse);
      expect(c.codesText, '83000F0A 0063\n3200 0F0B 00FF');
    });

    test('parseCodes splits a text field into lines', () {
      expect(Cheat.parseCodes('aaaa\n\nbbbb cccc\n'), ['AAAA', 'BBBB CCCC']);
    });

    test('a cheat with only blank lines is empty', () {
      expect(Cheat(name: 'x', codes: ['', '  ']).isEmpty, isTrue);
    });
  });

  group('CheatList.active', () {
    test('keeps only enabled, non-empty cheats in order', () {
      final list = CheatList([
        Cheat(name: 'A', codes: ['1111'], enabled: true),
        Cheat(name: 'B', codes: ['2222'], enabled: false),
        Cheat(name: 'C (empty)', codes: [''], enabled: true),
        Cheat(name: 'D', codes: ['3333'], enabled: true),
      ]);
      expect(list.active.map((c) => c.name), ['A', 'D']);
    });
  });

  group('toPayload (native GBA_CMD_SET_CHEATS format)', () {
    test('joins active cheats as sets separated by a blank line', () {
      final list = CheatList([
        Cheat(name: 'One', codes: ['83000F0A 0063'], enabled: true),
        Cheat(name: 'Two (multi-line)', codes: ['AAAAAAAA 1111', 'BBBBBBBB 2222'],
            enabled: true),
        Cheat(name: 'Off', codes: ['CCCCCCCC'], enabled: false),
      ]);
      expect(list.toPayload(),
          '83000F0A 0063\n\nAAAAAAAA 1111\nBBBBBBBB 2222');
    });

    test('is empty when nothing is active (clears the core)', () {
      expect(CheatList([Cheat(name: 'Off', codes: ['1111'], enabled: false)])
          .toPayload(), isEmpty);
      expect(CheatList.empty().toPayload(), isEmpty);
    });
  });

  group('copyWith', () {
    test('overrides only the given fields and re-normalises codes', () {
      final c = Cheat(name: 'A', codes: ['1111'], enabled: true);
      final toggled = c.copyWith(enabled: false);
      expect(toggled.name, 'A');
      expect(toggled.codes, ['1111']);
      expect(toggled.enabled, isFalse);
      final recoded = c.copyWith(codes: ['abcd ef01']);
      expect(recoded.codes, ['ABCD EF01']);
    });
  });

  group('persistence', () {
    test('round-trips through JSON', () async {
      final store = _MemStore();
      final list = CheatList([
        Cheat(name: 'Infinite HP', codes: ['83000F0A 0063'], enabled: true),
        Cheat(name: 'Max Gold', codes: ['82003228 FFFF'], enabled: false),
      ]);
      await CheatRepository(store).save(list);

      final loaded = await CheatRepository(store).load();
      expect(loaded.cheats.length, 2);
      expect(loaded.cheats[0].name, 'Infinite HP');
      expect(loaded.cheats[0].codes, ['83000F0A 0063']);
      expect(loaded.cheats[0].enabled, isTrue);
      expect(loaded.cheats[1].name, 'Max Gold');
      expect(loaded.cheats[1].enabled, isFalse);
    });

    test('absent store loads an empty list', () async {
      final loaded = await CheatRepository(_MemStore()).load();
      expect(loaded.cheats, isEmpty);
    });

    test('corrupt JSON loads an empty list rather than throwing', () async {
      final store = _MemStore()..data = 'not json {';
      final loaded = await CheatRepository(store).load();
      expect(loaded.cheats, isEmpty);
    });

    test('tolerates missing/invalid fields in stored cheats', () async {
      final store = _MemStore()
        ..data = jsonEncode({
          'version': 1,
          'cheats': [
            {'codes': ['1111']}, // no name, no enabled
            {'name': '  ', 'codes': [], 'enabled': false}, // blank name, empty
          ],
        });
      final loaded = await CheatRepository(store).load();
      expect(loaded.cheats.length, 2);
      expect(loaded.cheats[0].name, 'Cheat'); // defaulted
      expect(loaded.cheats[0].enabled, isTrue); // defaulted
      expect(loaded.cheats[1].name, 'Cheat'); // blank -> defaulted
      expect(loaded.cheats[1].isEmpty, isTrue);
      // Only the first (defaulted-enabled, non-empty) cheat is active.
      expect(loaded.active.map((c) => c.codes), [
        ['1111']
      ]);
    });
  });
}
