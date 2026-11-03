// Owns the cloud store + wires the sync engine to the app's real paths and
// library. The UI talks to this; the app drives sync on start and on leaving a
// game. Off by default — nothing happens until the user signs in.

import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../emulator/library_index.dart';
import 'cloud_store.dart';
import 'cloud_sync.dart';
import 'drive_cloud_store.dart';

class CloudManager {
  CloudManager({CloudStore? store}) : store = store ?? DriveCloudStore();

  final CloudStore store;

  /// How conflicts are resolved (set by the app to show a dialog). Defaults to
  /// keeping the device copy if the UI hasn't provided one.
  ConflictResolver? conflictResolver;

  bool get isSignedIn => store.isSignedIn;
  String? get accountLabel => store.accountLabel;

  /// Silently restores a prior Google session, if any.
  Future<void> restore() async {
    final s = store;
    if (s is DriveCloudStore) await s.restore();
  }

  Future<void> signIn() => store.signIn();
  Future<void> signOut() => store.signOut();

  Future<Directory> _gbaRoot() async {
    final docs = await getApplicationDocumentsDirectory();
    final root = Directory(p.join(docs.path, 'gba'));
    await root.create(recursive: true);
    return root;
  }

  Future<CloudSync> _sync() async {
    final root = await _gbaRoot();
    final index = File(p.join(root.path, 'library.json'));
    final names = LibraryIndex.parse(
        await index.exists() ? await index.readAsString() : null);
    final nameById = {for (final g in names.games) g.id: g.name};
    return CloudSync(
      root: root,
      store: store,
      deviceName: _deviceName,
      nameForId: (id) => nameById[id] ?? '',
      onConflict: conflictResolver ?? (c) async => ConflictChoice.keepDevice,
    );
  }

  /// Runs a full sync. Safe to call when signed out (returns notSignedIn) or
  /// offline (returns offline; nothing is lost and it retries next time).
  Future<SyncResult> syncNow() async {
    if (!store.isSignedIn) return const SyncResult(SyncStatus.notSignedIn);
    return (await _sync()).syncNow();
  }

  Future<void> deleteCloudData() async => (await _sync()).deleteCloudData();

  String get _deviceName {
    try {
      final h = Platform.localHostname;
      return h.isNotEmpty && h != 'localhost' ? h : 'This phone';
    } catch (_) {
      return 'This phone';
    }
  }
}
