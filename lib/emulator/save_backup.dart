// Battery-save backups (v2.0; first used by link sessions in M1/M4).
//
// Before a risky operation — chiefly a link session, where a trade could leave a
// save half-written if the connection drops mid-exchange — the app snapshots a
// game's battery save to:
//
//   gba/backups/<gameId>/<timestamp>.sav   (+ <timestamp>.json metadata)
//
// keeping the most recent [SaveBackupStore.keepPerGame] per game. Each backup
// carries a short human label (e.g. "before link session with <partner>") so the
// per-game "Restore save backup" list reads well (date, time, label).

import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

/// One archived battery save.
class SaveBackup {
  const SaveBackup({
    required this.file,
    required this.createdAt,
    required this.label,
  });

  /// The archived `.sav` file.
  final File file;

  /// When it was taken (from the filename; also its sort key).
  final DateTime createdAt;

  /// Why it was taken, e.g. "before link session with Pokémon Emerald". May be
  /// empty for backups with no recorded reason.
  final String label;
}

/// Keeps a small rolling set of battery-save backups per game.
class SaveBackupStore {
  SaveBackupStore(this.root);

  /// Root of the backups tree, e.g. `<docs>/gba/backups`.
  final Directory root;

  /// How many backups to keep per game; older ones are pruned.
  static const int keepPerGame = 5;

  /// Opens the store under the app documents directory. Tests use the
  /// constructor directly with a temp dir.
  static Future<SaveBackupStore> open() async {
    final docs = await getApplicationDocumentsDirectory();
    return SaveBackupStore(Directory(p.join(docs.path, 'gba', 'backups')));
  }

  Directory _dirFor(String gameId) => Directory(p.join(root.path, gameId));
  File _savFile(String gameId, int millis) =>
      File(p.join(root.path, gameId, '$millis.sav'));
  File _metaFile(String gameId, int millis) =>
      File(p.join(root.path, gameId, '$millis.json'));

  /// Snapshots [saveFile] for [gameId] with [label], then prunes to the most
  /// recent [keepPerGame]. Returns the new backup, or null if [saveFile] is
  /// missing or empty (nothing worth backing up).
  Future<SaveBackup?> backup(String gameId, File saveFile,
      {String label = ''}) async {
    if (!await saveFile.exists()) return null;
    final bytes = await saveFile.readAsBytes();
    if (bytes.isEmpty) return null;

    await _dirFor(gameId).create(recursive: true);
    // Unique, time-sortable name; bump on the rare same-millisecond collision so
    // rapid successive backups never overwrite each other.
    var millis = DateTime.now().millisecondsSinceEpoch;
    while (await _savFile(gameId, millis).exists()) {
      millis++;
    }
    await _savFile(gameId, millis).writeAsBytes(bytes, flush: true);
    await _metaFile(gameId, millis)
        .writeAsString(jsonEncode({'label': label}), flush: true);

    await _prune(gameId);
    return SaveBackup(
      file: _savFile(gameId, millis),
      createdAt: DateTime.fromMillisecondsSinceEpoch(millis),
      label: label,
    );
  }

  /// Backups for [gameId], most recent first.
  Future<List<SaveBackup>> list(String gameId) async {
    final dir = _dirFor(gameId);
    if (!await dir.exists()) return [];
    final out = <SaveBackup>[];
    await for (final e in dir.list()) {
      if (e is! File || !e.path.endsWith('.sav')) continue;
      final millis = int.tryParse(p.basenameWithoutExtension(e.path));
      if (millis == null) continue;
      out.add(SaveBackup(
        file: e,
        createdAt: DateTime.fromMillisecondsSinceEpoch(millis),
        label: await _readLabel(gameId, millis),
      ));
    }
    out.sort((a, b) => b.createdAt.compareTo(a.createdAt));
    return out;
  }

  /// Restores [backup] into [dest] (the game's live battery save). The caller is
  /// responsible for making sure the game isn't running against [dest].
  Future<void> restore(SaveBackup backup, File dest) async {
    await dest.parent.create(recursive: true);
    await backup.file.copy(dest.path);
  }

  Future<String> _readLabel(String gameId, int millis) async {
    final meta = _metaFile(gameId, millis);
    if (!await meta.exists()) return '';
    try {
      final j = jsonDecode(await meta.readAsString());
      return j is Map && j['label'] is String ? j['label'] as String : '';
    } catch (_) {
      return ''; // a corrupt sidecar just means no label
    }
  }

  Future<void> _prune(String gameId) async {
    final all = await list(gameId); // newest first
    for (final old in all.skip(keepPerGame)) {
      final millis = old.createdAt.millisecondsSinceEpoch;
      await _deleteQuietly(_savFile(gameId, millis));
      await _deleteQuietly(_metaFile(gameId, millis));
    }
  }

  Future<void> _deleteQuietly(File f) async {
    try {
      if (await f.exists()) await f.delete();
    } catch (_) {}
  }
}
