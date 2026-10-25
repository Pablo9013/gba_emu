import 'dart:io';

import 'package:gba_emu/emulator/game_library.dart';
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

/// Seeds [docs]/gba with [count] games: #0 has a very long name + an auto state
/// (drives Jump-back-in), #1 is a patched entry; the rest are short names.
Future<void> seedGames(Directory docs, int count) async {
  final lib = await GameLibrary.openAt(Directory(p.join(docs.path, 'gba')));
  for (var i = 0; i < count; i++) {
    final name = i == 0
        ? 'A Very Long Pokémon ROM Hack Title That Must Ellipsize Nicely'
        : 'Game ${i.toString().padLeft(2, '0')}';
    final rom = File(p.join(docs.path, 'gba', 'roms', '$name.gba'));
    await rom.writeAsBytes([0]);
    final g = lib.filesFor(rom);
    if (i == 0) {
      await g.states.stateFile(SaveStateManager.autoSlot).writeAsBytes([1]);
    }
    if (i == 1) await g.patchMarker.writeAsString('');
  }
}
