import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:gba_emu/emulator/save_backup.dart';
import 'package:path/path.dart' as p;

void main() {
  late Directory tmp;
  late SaveBackupStore store;
  late File save;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('gba_backup_test');
    store = SaveBackupStore(Directory(p.join(tmp.path, 'backups')));
    save = File(p.join(tmp.path, 'live.sav'));
  });

  tearDown(() async {
    if (await tmp.exists()) await tmp.delete(recursive: true);
  });

  // Writes a one-byte battery save with a distinct marker, then backs it up.
  Future<SaveBackup?> backupWith(int marker, {String label = ''}) async {
    await save.writeAsBytes(Uint8List.fromList([marker]));
    return store.backup('game1', save, label: label);
  }

  test('backs up a save and lists it with its label', () async {
    final b = await backupWith(7, label: 'before link session with Emerald');
    expect(b, isNotNull);
    expect(await b!.file.exists(), isTrue);

    final all = await store.list('game1');
    expect(all, hasLength(1));
    expect(all.single.label, 'before link session with Emerald');
    expect(await all.single.file.readAsBytes(), [7]);
  });

  test('nothing to back up: missing or empty save returns null', () async {
    expect(await store.backup('game1', save), isNull); // doesn't exist
    await save.writeAsBytes(Uint8List(0));
    expect(await store.backup('game1', save), isNull); // empty
    expect(await store.list('game1'), isEmpty);
  });

  test('keeps only the last 5, pruning the oldest', () async {
    for (var i = 0; i < 7; i++) {
      final b = await backupWith(i);
      expect(b, isNotNull);
    }
    final all = await store.list('game1'); // newest first
    expect(all, hasLength(SaveBackupStore.keepPerGame));

    // The five survivors are the five most recent (markers 2..6), newest first.
    final markers = [for (final b in all) (await b.file.readAsBytes()).single];
    expect(markers, [6, 5, 4, 3, 2]);

    // Sorted strictly newest-first by timestamp.
    for (var i = 1; i < all.length; i++) {
      expect(all[i - 1].createdAt.isAfter(all[i].createdAt), isTrue);
    }

    // Pruned backups' sidecar metadata is gone too (no orphan .json files).
    final files = await Directory(p.join(store.root.path, 'game1')).list().toList();
    expect(files.whereType<File>(), hasLength(SaveBackupStore.keepPerGame * 2));
  });

  test('restore overwrites the live save with the backup contents', () async {
    final b = await backupWith(42);
    await save.writeAsBytes(Uint8List.fromList([99])); // game writes new data
    expect((await save.readAsBytes()).single, 99);

    await store.restore(b!, save);
    expect((await save.readAsBytes()).single, 42);
  });

  test('backups are isolated per game id', () async {
    await backupWith(1);
    await save.writeAsBytes(Uint8List.fromList([2]));
    await store.backup('game2', save);

    expect(await store.list('game1'), hasLength(1));
    expect(await store.list('game2'), hasLength(1));
    expect((await (await store.list('game2')).single.file.readAsBytes()).single, 2);
  });

  test('list is empty for an unknown game', () async {
    expect(await store.list('nope'), isEmpty);
  });
}
