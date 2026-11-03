// The cloud-save sync engine (M5). Syncs each game's per-id data — battery save,
// save states + thumbnails, cheats — plus a manifest, between the device and a
// [CloudStore]. ROMs are never synced.
//
// It's a last-synced-state diff: push when only the device changed, pull when
// only the cloud changed, and raise a conflict (keeping a local backup of the
// losing side) when both changed. Offline is non-destructive and retried. The
// engine is pure Dart over the filesystem + a CloudStore, so it's unit-tested
// against a fake client.

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import 'cloud_store.dart';

const String _manifestName = 'manifest.json';

/// One game's manifest entry: its files (relpath -> content hash) plus display
/// metadata.
class GameManifest {
  GameManifest({
    required this.id,
    required this.name,
    required this.updatedTime,
    required this.deviceName,
    required this.files,
  });

  final String id;
  final String name;
  final DateTime updatedTime;
  final String deviceName;
  final Map<String, String> files; // relpath -> sha1 hex

  Map<String, dynamic> toJson() => {
        'name': name,
        'updatedTime': updatedTime.toIso8601String(),
        'deviceName': deviceName,
        'files': files,
      };

  static GameManifest fromJson(String id, Map<String, dynamic> j) => GameManifest(
        id: id,
        name: j['name'] as String? ?? '',
        updatedTime: DateTime.tryParse(j['updatedTime'] as String? ?? '') ??
            DateTime.fromMillisecondsSinceEpoch(0),
        deviceName: j['deviceName'] as String? ?? '',
        files: ((j['files'] as Map?) ?? const {})
            .map((k, v) => MapEntry(k as String, v as String)),
      );
}

bool _filesEqual(Map<String, String> a, Map<String, String> b) {
  if (a.length != b.length) return false;
  for (final e in a.entries) {
    if (b[e.key] != e.value) return false;
  }
  return true;
}

/// The whole manifest: id -> entry.
class Manifest {
  Manifest(this.games);
  final Map<String, GameManifest> games;

  String toJsonString() => const JsonEncoder.withIndent('  ').convert({
        'version': 1,
        'games': {for (final e in games.entries) e.key: e.value.toJson()},
      });

  static Manifest parse(Uint8List? bytes) {
    if (bytes == null || bytes.isEmpty) return Manifest({});
    try {
      final j = jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>;
      final g = (j['games'] as Map?) ?? const {};
      return Manifest({
        for (final e in g.entries)
          e.key as String:
              GameManifest.fromJson(e.key as String, (e.value as Map).cast<String, dynamic>()),
      });
    } catch (_) {
      return Manifest({});
    }
  }
}

enum ConflictChoice { keepDevice, keepCloud }

class CloudConflict {
  CloudConflict({required this.id, required this.name, required this.local, required this.cloud});
  final String id;
  final String name;
  final GameManifest local;
  final GameManifest cloud;
}

typedef ConflictResolver = Future<ConflictChoice> Function(CloudConflict conflict);

enum SyncStatus { ok, offline, notSignedIn }

class SyncResult {
  const SyncResult(this.status, {this.uploaded = 0, this.downloaded = 0, this.conflicts = 0});
  final SyncStatus status;
  final int uploaded;
  final int downloaded;
  final int conflicts;
}

class CloudSync {
  CloudSync({
    required this.root,
    required this.store,
    required this.deviceName,
    required this.nameForId,
    required this.onConflict,
  });

  /// The gba/ directory (saves/, states/, cheats/ live under it).
  final Directory root;
  final CloudStore store;
  final String deviceName;

  /// Display name for a game id (from the local library index); falls back to
  /// the cloud name or the id when unknown.
  final String Function(String id) nameForId;
  final ConflictResolver onConflict;

  File get _stateFile => File(p.join(root.path, 'cloud_state.json'));
  File _file(String relpath) => File(p.join(root.path, relpath));

  // The relpaths that make up a game's synced data (only those that exist).
  Future<List<String>> _localFilesOf(String id) async {
    final out = <String>[];
    if (await _file('saves/$id.sav').exists()) out.add('saves/$id.sav');
    final stateDir = Directory(p.join(root.path, 'states', id));
    if (await stateDir.exists()) {
      await for (final e in stateDir.list()) {
        if (e is File) out.add('states/$id/${p.basename(e.path)}');
      }
    }
    if (await _file('cheats/$id.json').exists()) out.add('cheats/$id.json');
    out.sort();
    return out;
  }

  Future<GameManifest?> _localEntry(String id, {String? cloudName}) async {
    final files = await _localFilesOf(id);
    if (files.isEmpty) return null;
    final hashes = <String, String>{};
    var newest = DateTime.fromMillisecondsSinceEpoch(0);
    for (final rel in files) {
      hashes[rel] = sha1.convert(await _file(rel).readAsBytes()).toString();
      final m = await _file(rel).lastModified();
      if (m.isAfter(newest)) newest = m;
    }
    final name = nameForId(id);
    return GameManifest(
      id: id,
      name: name.isNotEmpty ? name : (cloudName ?? id),
      updatedTime: newest,
      deviceName: deviceName,
      files: hashes,
    );
  }

  Future<Set<String>> _localIds() async {
    final ids = <String>{};
    for (final sub in ['saves', 'cheats']) {
      final d = Directory(p.join(root.path, sub));
      if (!await d.exists()) continue;
      await for (final e in d.list()) {
        if (e is File) ids.add(p.basenameWithoutExtension(e.path));
      }
    }
    final states = Directory(p.join(root.path, 'states'));
    if (await states.exists()) {
      await for (final e in states.list()) {
        if (e is Directory) ids.add(p.basename(e.path));
      }
    }
    return ids;
  }

  Future<Manifest> _loadState() async =>
      await _stateFile.exists() ? Manifest.parse(await _stateFile.readAsBytes()) : Manifest({});

  Future<void> _saveState(Manifest m) async {
    await _stateFile.parent.create(recursive: true);
    await _stateFile.writeAsString(m.toJsonString(), flush: true);
  }

  /// Runs a full sync. Non-destructive and retried when offline.
  Future<SyncResult> syncNow() async {
    if (!store.isSignedIn) return const SyncResult(SyncStatus.notSignedIn);
    try {
      final cloud = Manifest.parse(await store.download(_manifestName));
      final state = await _loadState();
      final ids = {...await _localIds(), ...cloud.games.keys, ...state.games.keys};

      final newState = Manifest({...state.games});
      var uploaded = 0, downloaded = 0, conflicts = 0;

      for (final id in ids) {
        final cloudE = cloud.games[id];
        final last = state.games[id];
        final local = await _localEntry(id, cloudName: cloudE?.name);

        final localFiles = local?.files ?? const {};
        final lastFiles = last?.files ?? const {};
        final cloudFiles = cloudE?.files ?? const {};

        final localChanged = !_filesEqual(localFiles, lastFiles);
        final cloudChanged = !_filesEqual(cloudFiles, lastFiles);
        if (!localChanged && !cloudChanged) continue;

        if (localChanged && !cloudChanged) {
          await _push(id, local, cloud, newState);
          uploaded++;
        } else if (!localChanged && cloudChanged) {
          await _pull(id, cloudE!, newState);
          downloaded++;
        } else if (_filesEqual(localFiles, cloudFiles)) {
          newState.games[id] = cloudE ?? local!; // both changed to the same thing
        } else {
          conflicts++;
          final choice = await onConflict(CloudConflict(
              id: id, name: local?.name ?? cloudE?.name ?? id, local: local!, cloud: cloudE!));
          if (choice == ConflictChoice.keepDevice) {
            await _backupCloud(id, cloudE); // keep a local backup of the loser
            await _push(id, local, cloud, newState);
            uploaded++;
          } else {
            await _backupLocal(id); // keep a local backup of the loser
            await _pull(id, cloudE, newState);
            downloaded++;
          }
        }
      }

      await store.upload(_manifestName, _utf8(cloud.toJsonString()));
      await _saveState(newState);
      return SyncResult(SyncStatus.ok, uploaded: uploaded, downloaded: downloaded, conflicts: conflicts);
    } on CloudOfflineException {
      return const SyncResult(SyncStatus.offline); // nothing persisted; retry later
    }
  }

  Future<void> _push(String id, GameManifest? local, Manifest cloud, Manifest newState) async {
    final current = local?.files.keys.toSet() ?? <String>{};
    final prev = cloud.games[id]?.files.keys.toSet() ?? <String>{};
    for (final gone in prev.difference(current)) {
      await store.delete(gone);
    }
    for (final rel in current) {
      await store.upload(rel, await _file(rel).readAsBytes());
    }
    if (local != null) {
      cloud.games[id] = local;
      newState.games[id] = local;
    } else {
      cloud.games.remove(id);
      newState.games.remove(id);
    }
  }

  Future<void> _pull(String id, GameManifest cloudE, Manifest newState) async {
    final localNow = (await _localFilesOf(id)).toSet();
    for (final gone in localNow.difference(cloudE.files.keys.toSet())) {
      final f = _file(gone);
      if (await f.exists()) await f.delete();
    }
    for (final rel in cloudE.files.keys) {
      final bytes = await store.download(rel);
      if (bytes == null) continue;
      final f = _file(rel);
      await f.parent.create(recursive: true);
      await f.writeAsBytes(bytes, flush: true);
    }
    newState.games[id] = cloudE;
  }

  Future<void> _backupLocal(String id) async {
    final stamp = DateTime.now().millisecondsSinceEpoch;
    for (final rel in await _localFilesOf(id)) {
      final dest = File(p.join(root.path, 'cloud_backups', '${id}_device_$stamp', rel));
      await dest.parent.create(recursive: true);
      await _file(rel).copy(dest.path);
    }
  }

  Future<void> _backupCloud(String id, GameManifest cloudE) async {
    final stamp = DateTime.now().millisecondsSinceEpoch;
    for (final rel in cloudE.files.keys) {
      final bytes = await store.download(rel);
      if (bytes == null) continue;
      final dest = File(p.join(root.path, 'cloud_backups', '${id}_cloud_$stamp', rel));
      await dest.parent.create(recursive: true);
      await dest.writeAsBytes(bytes, flush: true);
    }
  }

  /// Removes all cloud data and forgets the local sync state. Local games stay.
  Future<void> deleteCloudData() async {
    await store.deleteAll();
    if (await _stateFile.exists()) await _stateFile.delete();
  }

  static Uint8List _utf8(String s) => Uint8List.fromList(utf8.encode(s));
}
