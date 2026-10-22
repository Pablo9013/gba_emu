// Stores controller profiles and resolves which one applies to a device.
//
// Persisted as a single JSON file (via [MappingStore]). The store is injectable
// so the resolution/persistence logic can be unit-tested with an in-memory
// store, with no filesystem or plugins.

import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'controller_profile.dart';

/// Where profiles are persisted. Injectable for tests.
abstract class MappingStore {
  Future<String?> read();
  Future<void> write(String data);
}

/// Default store: a JSON file in the app documents directory.
class FileMappingStore implements MappingStore {
  Future<File> _file() async {
    final docs = await getApplicationDocumentsDirectory();
    return File(p.join(docs.path, 'gba', 'controllers.json'));
  }

  @override
  Future<String?> read() async {
    final f = await _file();
    return await f.exists() ? f.readAsString() : null;
  }

  @override
  Future<void> write(String data) async {
    final f = await _file();
    await f.parent.create(recursive: true);
    await f.writeAsString(data);
  }
}

class ControllerMappings {
  ControllerMappings(this._store);

  final MappingStore _store;
  final Map<String, ControllerProfile> _profiles = {};

  /// Loads profiles, seeding the default profile if none is stored.
  Future<void> load() async {
    _profiles.clear();
    final raw = await _store.read();
    if (raw != null) {
      final json = (jsonDecode(raw) as Map)['profiles'] as Map? ?? {};
      for (final entry in json.cast<String, dynamic>().entries) {
        _profiles[entry.key] = ControllerProfile.fromJson(
            (entry.value as Map).cast<String, dynamic>());
      }
    }
    _profiles.putIfAbsent(
        ControllerProfile.defaultName, () => ControllerProfile.defaults());
  }

  Future<void> save() async {
    final json = {
      'profiles': {for (final e in _profiles.entries) e.key: e.value.toJson()},
    };
    await _store.write(jsonEncode(json));
  }

  /// The profile for [device], falling back to the default profile.
  ControllerProfile profileFor(String device) =>
      _profiles[device] ?? _profiles[ControllerProfile.defaultName]!;

  ControllerProfile get defaultProfile =>
      _profiles[ControllerProfile.defaultName]!;

  /// Device names that have their own profile (includes "default").
  List<String> get knownDevices => _profiles.keys.toList();

  /// Returns the profile for [device], creating a copy of the default profile
  /// for it if it doesn't have one yet.
  ControllerProfile ensureProfile(String device) {
    return _profiles.putIfAbsent(
      device,
      () => ControllerProfile(
        device: device,
        bindings: {...defaultProfile.bindings},
      ),
    );
  }

  void removeProfile(String device) {
    if (device != ControllerProfile.defaultName) _profiles.remove(device);
  }
}
