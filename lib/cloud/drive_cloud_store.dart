// The real [CloudStore]: the user's hidden Google Drive app folder, reached with
// google_sign_in (the drive.appdata scope ONLY) + the Drive v3 REST API. Only
// this app can see this folder; ROMs are never put here (see CloudSync).
//
// Needs a Google Cloud OAuth client configured for this app's package + SHA-1s
// (see docs/play-console.md). Untestable in CI without that, so the sync logic
// is tested against a fake; this is the thin REST/auth layer.

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:google_sign_in/google_sign_in.dart';
import 'package:http/http.dart' as http;

import 'cloud_store.dart';

class DriveCloudStore implements CloudStore {
  DriveCloudStore();

  static const String _scope = 'https://www.googleapis.com/auth/drive.appdata';
  static const String _api = 'https://www.googleapis.com/drive/v3';
  static const String _uploadApi = 'https://www.googleapis.com/upload/drive/v3';

  final GoogleSignIn _gsi = GoogleSignIn(scopes: const [_scope]);
  GoogleSignInAccount? _account;

  // Drive is a flat id store; we key files by a `name` (our relative path), so
  // cache name -> fileId. Refreshed by [list].
  final Map<String, String> _idByName = {};

  @override
  bool get isSignedIn => _account != null;

  @override
  String? get accountLabel => _account?.email;

  /// Restores a previous session without any UI, if one exists.
  Future<void> restore() async {
    try {
      _account ??= await _gsi.signInSilently();
    } catch (_) {
      // No cached session / not available — stay signed out.
    }
  }

  @override
  Future<void> signIn() async {
    final account = await _gsi.signIn();
    if (account == null) throw StateError('Google sign-in was cancelled');
    _account = account;
  }

  @override
  Future<void> signOut() async {
    await _gsi.signOut();
    _account = null;
    _idByName.clear();
  }

  Future<Map<String, String>> _authHeaders() async {
    final account = _account;
    if (account == null) throw StateError('not signed in');
    final auth = await account.authentication;
    final token = auth.accessToken;
    if (token == null) throw const CloudOfflineException('no access token');
    return {'Authorization': 'Bearer $token'};
  }

  Future<T> _net<T>(Future<T> Function() op) async {
    try {
      return await op();
    } on SocketException {
      throw const CloudOfflineException();
    } on http.ClientException {
      throw const CloudOfflineException();
    }
  }

  @override
  Future<List<CloudFile>> list() async {
    final headers = await _authHeaders();
    final uri = Uri.parse(
        '$_api/files?spaces=appDataFolder&pageSize=1000&fields=files(id,name,modifiedTime,size)');
    final res = await _net(() => http.get(uri, headers: headers));
    if (res.statusCode != 200) throw CloudOfflineException('list ${res.statusCode}');
    final json = jsonDecode(res.body) as Map<String, dynamic>;
    _idByName.clear();
    final out = <CloudFile>[];
    for (final f in (json['files'] as List? ?? const [])) {
      final m = f as Map<String, dynamic>;
      final name = m['name'] as String;
      _idByName[name] = m['id'] as String;
      out.add(CloudFile(
        name: name,
        modifiedTime: DateTime.tryParse(m['modifiedTime'] as String? ?? '') ?? DateTime.now(),
        size: int.tryParse('${m['size'] ?? 0}') ?? 0,
      ));
    }
    return out;
  }

  Future<String?> _idOf(String name) async {
    if (_idByName.containsKey(name)) return _idByName[name];
    await list();
    return _idByName[name];
  }

  @override
  Future<Uint8List?> download(String name) async {
    final id = await _idOf(name);
    if (id == null) return null;
    final headers = await _authHeaders();
    final res = await _net(() => http.get(Uri.parse('$_api/files/$id?alt=media'), headers: headers));
    if (res.statusCode == 404) return null;
    if (res.statusCode != 200) throw CloudOfflineException('download ${res.statusCode}');
    return res.bodyBytes;
  }

  @override
  Future<void> upload(String name, Uint8List bytes) async {
    final id = await _idOf(name) ?? await _create(name);
    final headers = await _authHeaders();
    final res = await _net(() => http.patch(
          Uri.parse('$_uploadApi/files/$id?uploadType=media'),
          headers: {...headers, 'Content-Type': 'application/octet-stream'},
          body: bytes,
        ));
    if (res.statusCode != 200) throw CloudOfflineException('upload ${res.statusCode}');
  }

  // Creates an empty appdata file with [name], returning its id. The bytes are
  // written in a follow-up media PATCH (see [upload]).
  Future<String> _create(String name) async {
    final headers = await _authHeaders();
    final res = await _net(() => http.post(
          Uri.parse('$_api/files?fields=id'),
          headers: {...headers, 'Content-Type': 'application/json'},
          body: jsonEncode({
            'name': name,
            'parents': ['appDataFolder'],
          }),
        ));
    if (res.statusCode != 200) throw CloudOfflineException('create ${res.statusCode}');
    final id = (jsonDecode(res.body) as Map<String, dynamic>)['id'] as String;
    _idByName[name] = id;
    return id;
  }

  @override
  Future<void> delete(String name) async {
    final id = await _idOf(name);
    if (id == null) return;
    final headers = await _authHeaders();
    final res = await _net(() => http.delete(Uri.parse('$_api/files/$id'), headers: headers));
    if (res.statusCode != 204 && res.statusCode != 200 && res.statusCode != 404) {
      throw CloudOfflineException('delete ${res.statusCode}');
    }
    _idByName.remove(name);
  }

  @override
  Future<void> deleteAll() async {
    for (final f in await list()) {
      await delete(f.name);
    }
  }
}
