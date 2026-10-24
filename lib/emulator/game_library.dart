// Where ROMs, battery saves and save states live on the device.
//
// ROMs are copied into the app's own storage when imported, so a game keeps
// working after the original file is moved and nothing depends on a picker URI.

import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'gba_core.dart';
import 'save_states.dart';

/// Applies an IPS/UPS/BPS patch at [patch] to the ROM at [rom], writing [out].
/// Injectable so [GameLibrary.applyPatch] is testable without the native bridge.
typedef PatchApplier = PatchResult Function(String rom, String patch, String out);

class GameFiles {
  GameFiles({required this.rom, required this.save, required this.stateDir});

  final File rom;
  final File save;
  final Directory stateDir;

  String get name => p.basenameWithoutExtension(rom.path);

  /// Save-state slots (auto + 4 manual) for this game.
  SaveStateManager get states =>
      SaveStateManager(stateDir: stateDir, gameName: name);
}

class GameLibrary {
  GameLibrary._(this._root);

  final Directory _root;

  static Future<GameLibrary> open() async {
    final docs = await getApplicationDocumentsDirectory();
    return openAt(Directory(p.join(docs.path, 'gba')));
  }

  /// Opens a library rooted at [root], creating its subfolders. [open] uses the
  /// app documents directory; this is also the seam tests use with a temp dir.
  static Future<GameLibrary> openAt(Directory root) async {
    for (final sub in ['roms', 'saves', 'states']) {
      await Directory(p.join(root.path, sub)).create(recursive: true);
    }
    return GameLibrary._(root);
  }

  Directory get _roms => Directory(p.join(_root.path, 'roms'));

  /// Copies a picked .gba file into the library and returns its files.
  ///
  /// A ROM is identified by its stored filename, which also names its `.sav`
  /// file and save states. Two different ROMs that share a basename would
  /// otherwise collide, so an import whose name is already taken by a
  /// *different* ROM is stored under a unique name ("Game (2).gba").
  /// Re-importing a ROM already in the library reuses the existing copy.
  Future<GameFiles> import(String pickedPath) async {
    final picked = File(pickedPath);
    final name = p.basenameWithoutExtension(pickedPath);
    final ext = p.extension(pickedPath);

    for (var n = 1;; n++) {
      final dest =
          File(p.join(_roms.path, n == 1 ? '$name$ext' : '$name ($n)$ext'));
      if (p.canonicalize(pickedPath) == p.canonicalize(dest.path)) {
        return filesFor(dest); // picked file is already the library copy
      }
      if (!await dest.exists()) {
        await picked.copy(dest.path);
        return filesFor(dest);
      }
      if (await _sameContent(picked, dest)) {
        return filesFor(dest); // identical ROM already imported; reuse it
      }
      // Name taken by a different ROM — try the next "(n)" suffix.
    }
  }

  static Future<bool> _sameContent(File a, File b) async {
    if (await a.length() != await b.length()) return false;
    final ab = await a.readAsBytes();
    final bb = await b.readAsBytes();
    for (var i = 0; i < ab.length; i++) {
      if (ab[i] != bb[i]) return false;
    }
    return true;
  }

  /// Imported games, most recently changed first.
  Future<List<GameFiles>> list() async {
    final roms = await _roms
        .list()
        .where((e) => e is File && p.extension(e.path).toLowerCase() == '.gba')
        .cast<File>()
        .toList();
    roms.sort((a, b) => b.lastModifiedSync().compareTo(a.lastModifiedSync()));
    return roms.map(filesFor).toList();
  }

  /// Applies [patchPath] (an IPS/UPS/BPS romhack / translation patch) to [base]'s
  /// ROM and stores the result as a new game in the library, so the patched
  /// game gets its own save, states and cheats. The new game is named [name]
  /// (default: the patch file's basename), uniquified like [import]. Returns the
  /// new game's files ([PatchResult.ok]) or null with the reason it failed.
  Future<({GameFiles? game, PatchResult result})> applyPatch(
    GameFiles base,
    String patchPath, {
    String? name,
    PatchApplier apply = GbaCore.applyPatch,
  }) async {
    final wanted = (name ?? p.basenameWithoutExtension(patchPath)).trim();
    final baseName = wanted.isEmpty ? '${base.name} (patched)' : wanted;
    for (var n = 1;; n++) {
      final dest =
          File(p.join(_roms.path, n == 1 ? '$baseName.gba' : '$baseName ($n).gba'));
      if (await dest.exists()) {
        continue; // name taken by another game — try the next "(n)" suffix
      }
      final result = apply(base.rom.path, patchPath, dest.path);
      if (result != PatchResult.ok) {
        if (await dest.exists()) await dest.delete(); // drop any partial output
        return (game: null, result: result);
      }
      return (game: filesFor(dest), result: result);
    }
  }

  GameFiles filesFor(File rom) {
    final name = p.basenameWithoutExtension(rom.path);
    return GameFiles(
      rom: rom,
      save: File(p.join(_root.path, 'saves', '$name.sav')),
      stateDir: Directory(p.join(_root.path, 'states')),
    );
  }
}
