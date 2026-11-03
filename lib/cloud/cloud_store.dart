// The storage backend for cloud saves (M5). The real implementation is a hidden
// per-app Google Drive folder (the `drive.appdata` scope); tests use a fake.
//
// Keys are relative paths inside the app's gba/ folder, e.g. "saves/<id>.sav" or
// "states/<id>/0.ss". ROMs are NEVER stored here — only saves, states,
// thumbnails, cheats and the manifest.

import 'dart:typed_data';

/// Metadata for one file in the cloud app-folder.
class CloudFile {
  const CloudFile({required this.name, required this.modifiedTime, required this.size});

  final String name; // relative-path key
  final DateTime modifiedTime;
  final int size;
}

/// Thrown when a cloud operation can't reach the network/API. The sync engine
/// treats this as "offline": it makes no local changes and retries next sync.
class CloudOfflineException implements Exception {
  const CloudOfflineException([this.message = 'offline']);
  final String message;
  @override
  String toString() => 'CloudOfflineException: $message';
}

/// An account-scoped blob store keyed by relative path. The real backend is the
/// user's own hidden Google Drive app folder, which only this app can read.
abstract class CloudStore {
  /// Whether a user is currently signed in.
  bool get isSignedIn;

  /// A label for the signed-in account (email), for display; null if signed out.
  String? get accountLabel;

  /// Interactive sign-in (opt-in). Throws on failure/cancel.
  Future<void> signIn();

  /// Signs out. Local data is untouched.
  Future<void> signOut();

  /// Lists every file currently in the app folder.
  Future<List<CloudFile>> list();

  /// Downloads a file's bytes, or null if it doesn't exist.
  Future<Uint8List?> download(String name);

  /// Creates or replaces a file.
  Future<void> upload(String name, Uint8List bytes);

  /// Deletes a file (no-op if absent).
  Future<void> delete(String name);

  /// Removes everything in the app folder ("Delete cloud data").
  Future<void> deleteAll();
}
