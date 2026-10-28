import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:gba_emu/emulator/game_identity.dart';
import 'package:gba_emu/emulator/game_library.dart';
import 'package:gba_emu/emulator/gba_core.dart';
import 'package:gba_emu/emulator/save_states.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';

/// Points path_provider at a fixed docs directory so GameLibrary.open() works
/// against a temp folder in tests.
class FakePaths extends PathProviderPlatform {
  FakePaths(this.docs);
  final String docs;
  @override
  Future<String?> getApplicationDocumentsPath() async => docs;
  @override
  Future<String?> getApplicationSupportPath() async => docs;
  @override
  Future<String?> getTemporaryPath() async => docs;
}

/// Creates a temp docs dir and routes path_provider to it.
Future<Directory> useFakeDocs() async {
  final tmp = await Directory.systemTemp.createTemp('gba_fake_docs');
  PathProviderPlatform.instance = FakePaths(tmp.path);
  return tmp;
}

/// A real content-based identity, computed synchronously (sha1, no isolate) so
/// tests — including widget tests in the fake-async zone — can import games
/// without spinning up [Isolate.run].
RomIdentity fakeIdentity(List<int> bytes, {String code = '', String title = ''}) =>
    RomIdentity(id: sha1.convert(bytes).toString(), gameCode: code, internalTitle: title);

/// Imports a game into [lib] from synthetic ROM bytes. Distinct [name]s/[bytes]
/// hash to distinct ids, mirroring the real content-based identity. Pass [auto]
/// to seed a resumable auto-save state.
Future<GameFiles> addGame(
  GameLibrary lib,
  String name, {
  bool auto = false,
  List<int>? bytes,
  String code = '',
  String title = '',
}) async {
  final data = bytes ?? utf8.encode('rom::$name');
  // Name the source file after the game so the imported display name matches.
  final dir = await Directory.systemTemp.createTemp('gba_src');
  final src = File(p.join(dir.path, '$name.gba'));
  await src.writeAsBytes(data);
  final res = await lib.import(src.path, identity: fakeIdentity(data, code: code, title: title));
  await dir.delete(recursive: true);
  final g = res.game;
  if (auto) {
    await g.states.ensureDir();
    await g.states.stateFile(SaveStateManager.autoSlot).writeAsBytes([1]);
  }
  return g;
}

/// Creates a patched game from [base] with a fake applier + id (no native core,
/// no isolate). The result is an independent entry linked to [base] by baseId.
Future<GameFiles> addPatched(
  GameLibrary lib,
  GameFiles base,
  String name, {
  List<int>? bytes,
}) async {
  final data = bytes ?? utf8.encode('patched::$name');
  final r = await lib.applyPatch(
    base,
    '/fake/$name.ips',
    name: name,
    apply: (rom, patch, out) {
      File(out).writeAsBytesSync(data);
      return PatchResult.ok;
    },
    identity: fakeIdentity(data),
  );
  return r.game!;
}

/// Seeds [docs]/gba with [count] games: #0 has a very long name + an auto state
/// (drives Jump-back-in), #1 is a patched entry (patched from #0, so the total
/// stays [count]); the rest are short names.
Future<void> seedGames(Directory docs, int count) async {
  final lib = await GameLibrary.openAt(Directory(p.join(docs.path, 'gba')));
  GameFiles? first;
  for (var i = 0; i < count; i++) {
    final name = i == 0
        ? 'A Very Long Pokémon ROM Hack Title That Must Ellipsize Nicely'
        : 'Game ${i.toString().padLeft(2, '0')}';
    if (i == 1 && first != null) {
      await addPatched(lib, first, name);
    } else {
      final g = await addGame(lib, name, auto: i == 0);
      if (i == 0) first = g;
    }
  }
}
