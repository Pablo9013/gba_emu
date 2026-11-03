// M5 cloud saves: the sync engine against a fake Drive client.

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:gba_emu/cloud/cloud_sync.dart';
import 'package:path/path.dart' as p;

import 'fake_cloud_store.dart';

void main() {
  final temps = <Directory>[];

  Future<Directory> gbaRoot() async {
    final t = await Directory.systemTemp.createTemp('gba_cloud');
    temps.add(t);
    return Directory(p.join(t.path, 'gba'))..createSync(recursive: true);
  }

  tearDown(() async {
    for (final t in temps) {
      if (await t.exists()) await t.delete(recursive: true);
    }
    temps.clear();
  });

  Future<void> writeSave(Directory root, String id, List<int> bytes) async {
    final f = File(p.join(root.path, 'saves', '$id.sav'));
    await f.parent.create(recursive: true);
    await f.writeAsBytes(bytes);
  }

  Future<void> writeCheats(Directory root, String id, String json) async {
    final f = File(p.join(root.path, 'cheats', '$id.json'));
    await f.parent.create(recursive: true);
    await f.writeAsString(json);
  }

  List<int> readSave(Directory root, String id) =>
      File(p.join(root.path, 'saves', '$id.sav')).readAsBytesSync();

  CloudSync syncFor(Directory root, FakeCloudStore store,
          {ConflictResolver? onConflict, String device = 'DeviceA'}) =>
      CloudSync(
        root: root,
        store: store,
        deviceName: device,
        nameForId: (id) => 'Game $id',
        onConflict: onConflict ?? (c) async => ConflictChoice.keepDevice,
      );

  test('refuses to sync when signed out', () async {
    final r = await syncFor(await gbaRoot(), FakeCloudStore()).syncNow();
    expect(r.status, SyncStatus.notSignedIn);
  });

  test('first sync uploads the save + a manifest', () async {
    final store = FakeCloudStore()..signedIn = true;
    final root = await gbaRoot();
    await writeSave(root, 'aaa', [1, 2, 3]);
    await writeCheats(root, 'aaa', '{"cheats":[]}');

    final r = await syncFor(root, store).syncNow();
    expect(r.status, SyncStatus.ok);
    expect(r.uploaded, 1);
    expect(store.files.containsKey('saves/aaa.sav'), isTrue);
    expect(store.files.containsKey('cheats/aaa.json'), isTrue);
    expect(store.files.containsKey('manifest.json'), isTrue);
    // ROMs are never uploaded.
    expect(store.files.keys.any((k) => k.endsWith('.gba')), isFalse);
  });

  test('a second sync with no changes does nothing', () async {
    final store = FakeCloudStore()..signedIn = true;
    final root = await gbaRoot();
    await writeSave(root, 'aaa', [1]);
    await syncFor(root, store).syncNow();
    final again = await syncFor(root, store).syncNow();
    expect(again.uploaded, 0);
    expect(again.downloaded, 0);
  });

  test('downloads onto a fresh install (reattaches by game id)', () async {
    final store = FakeCloudStore()..signedIn = true;
    final a = await gbaRoot();
    await writeSave(a, 'bpre', [9, 9, 9]);
    await syncFor(a, store, device: 'Phone A').syncNow();

    final b = await gbaRoot(); // a different device, empty
    final r = await syncFor(b, store, device: 'Phone B').syncNow();
    expect(r.downloaded, 1);
    expect(readSave(b, 'bpre'), [9, 9, 9]); // lands at saves/<id>.sav
  });

  group('conflicts (both sides changed)', () {
    // Sets up device A and B on a common synced state, then changes both.
    Future<(Directory, Directory, FakeCloudStore)> diverge() async {
      final store = FakeCloudStore()..signedIn = true;
      final a = await gbaRoot();
      await writeSave(a, 'g', [1]);
      await syncFor(a, store, device: 'A').syncNow(); // cloud = [1]
      final b = await gbaRoot();
      await syncFor(b, store, device: 'B').syncNow(); // b downloads [1]
      await writeSave(a, 'g', [2]); // A -> 2
      await writeSave(b, 'g', [3]); // B -> 3
      await syncFor(a, store, device: 'A').syncNow(); // cloud = [2]
      return (a, b, store);
    }

    test('keep cloud: local is replaced, local backup kept', () async {
      final (_, b, store) = await diverge();
      CloudConflict? seen;
      final r = await syncFor(b, store, device: 'B', onConflict: (c) async {
        seen = c;
        return ConflictChoice.keepCloud;
      }).syncNow();
      expect(r.conflicts, 1);
      expect(seen!.cloud.deviceName, 'A');
      expect(readSave(b, 'g'), [2]); // took the cloud copy
      expect(Directory(p.join(b.path, 'cloud_backups')).existsSync(), isTrue);
    });

    test('keep device: cloud is replaced, cloud backup kept', () async {
      final (_, b, store) = await diverge();
      final r = await syncFor(b, store, device: 'B',
          onConflict: (c) async => ConflictChoice.keepDevice).syncNow();
      expect(r.conflicts, 1);
      expect(readSave(b, 'g'), [3]); // kept the device copy
      expect(store.files['saves/g.sav']!.bytes, [3]); // pushed to cloud
      expect(Directory(p.join(b.path, 'cloud_backups')).existsSync(), isTrue);
    });
  });

  test('offline is non-destructive and the change syncs once back online', () async {
    final store = FakeCloudStore()
      ..signedIn = true
      ..offline = true;
    final root = await gbaRoot();
    await writeSave(root, 'g', [1]);

    final offline = await syncFor(root, store).syncNow();
    expect(offline.status, SyncStatus.offline);
    expect(store.files, isEmpty); // nothing uploaded

    store.offline = false;
    final online = await syncFor(root, store).syncNow();
    expect(online.status, SyncStatus.ok);
    expect(online.uploaded, 1); // the queued change is pushed
    expect(store.files.containsKey('saves/g.sav'), isTrue);
  });

  test('delete cloud data clears the cloud + local sync state, keeps saves', () async {
    final store = FakeCloudStore()..signedIn = true;
    final root = await gbaRoot();
    await writeSave(root, 'g', [1]);
    final sync = syncFor(root, store);
    await sync.syncNow();
    expect(store.files, isNotEmpty);
    expect(File(p.join(root.path, 'cloud_state.json')).existsSync(), isTrue);

    await sync.deleteCloudData();
    expect(store.files, isEmpty);
    expect(File(p.join(root.path, 'cloud_state.json')).existsSync(), isFalse);
    expect(readSave(root, 'g'), [1]); // local save untouched
  });
}
