import 'dart:typed_data';

import 'package:gba_emu/cloud/cloud_manager.dart';
import 'package:gba_emu/cloud/cloud_store.dart';

/// A signed-out CloudManager backed by the fake store, for widget tests that
/// just need to construct the Library/Settings screens.
CloudManager testCloudManager() => CloudManager(store: FakeCloudStore());

/// An in-memory [CloudStore] for tests. Toggle [offline] to simulate a dropped
/// network; the counters make upload/download behaviour assertable.
class FakeCloudStore implements CloudStore {
  final Map<String, ({Uint8List bytes, DateTime mtime})> files = {};
  bool signedIn = false;
  bool offline = false;
  int uploads = 0, downloads = 0, deletes = 0;

  @override
  bool get isSignedIn => signedIn;

  @override
  String? get accountLabel => signedIn ? 'tester@example.com' : null;

  @override
  Future<void> signIn() async => signedIn = true;

  @override
  Future<void> signOut() async => signedIn = false;

  void _net() {
    if (offline) throw const CloudOfflineException();
  }

  @override
  Future<List<CloudFile>> list() async {
    _net();
    return [
      for (final e in files.entries)
        CloudFile(name: e.key, modifiedTime: e.value.mtime, size: e.value.bytes.length),
    ];
  }

  @override
  Future<Uint8List?> download(String name) async {
    _net();
    downloads++;
    final f = files[name];
    return f == null ? null : Uint8List.fromList(f.bytes);
  }

  @override
  Future<void> upload(String name, Uint8List bytes) async {
    _net();
    uploads++;
    files[name] = (bytes: Uint8List.fromList(bytes), mtime: DateTime.now());
  }

  @override
  Future<void> delete(String name) async {
    _net();
    deletes++;
    files.remove(name);
  }

  @override
  Future<void> deleteAll() async {
    _net();
    files.clear();
  }
}
