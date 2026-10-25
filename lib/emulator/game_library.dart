// Where ROMs, battery saves and save states live on the device.
//
// ROMs are copied into the app's own storage when imported, so a game keeps
// working after the original file is moved and nothing depends on a picker URI.

import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'crc32.dart';
import 'gba_core.dart';
import 'save_states.dart';

/// Outcome of [GameLibrary.importBios].
enum BiosResult { ok, wrongSize, wrongChecksum, ioError }

/// Lower-cases and strips common Latin diacritics, so library search is both
/// case- and accent-insensitive ("pokemon" matches "Pokémon").
String foldForSearch(String s) {
  const groups = {
    'a': 'àáâãäåā',
    'e': 'èéêëē',
    'i': 'ìíîïī',
    'o': 'òóôõöō',
    'u': 'ùúûüū',
    'c': 'ç',
    'n': 'ñ',
    'y': 'ýÿ',
  };
  var out = s.toLowerCase();
  groups.forEach((base, accents) {
    for (final ch in accents.split('')) {
      out = out.replaceAll(ch, base);
    }
  });
  return out;
}

/// Games whose name matches [query] (case- and accent-insensitive). An empty
/// query returns all of them, order preserved.
List<GameFiles> searchGames(List<GameFiles> games, String query) {
  final q = foldForSearch(query.trim());
  if (q.isEmpty) return games;
  return [for (final g in games) if (foldForSearch(g.name).contains(q)) g];
}

/// The most recently played game that has a resumable auto-save state (by the
/// auto slot's modified time), or null if none do — the "Jump back in" pick.
GameFiles? jumpBackInGame(List<GameFiles> games) {
  GameFiles? best;
  DateTime? bestAt;
  for (final g in games) {
    final f = g.states.stateFile(SaveStateManager.autoSlot);
    if (!f.existsSync()) continue;
    final at = f.lastModifiedSync();
    if (bestAt == null || at.isAfter(bestAt)) {
      best = g;
      bestAt = at;
    }
  }
  return best;
}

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

  /// The optional official BIOS, shared by all games (gba/gba_bios.bin). When
  /// present it's loaded instead of mGBA's built-in HLE BIOS.
  File get bios => File(p.join(p.dirname(stateDir.path), 'gba_bios.bin'));

  /// Marker written next to a ROM created by applying a patch.
  File get patchMarker => File(p.join(p.dirname(rom.path), '$name.patched'));
  bool get isPatched => patchMarker.existsSync();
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
      final game = filesFor(dest);
      await game.patchMarker.writeAsString(''); // mark it as a patched entry
      return (game: game, result: result);
    }
  }

  // All files that belong to the game named [name]: the ROM, its battery save,
  // every save-state slot + thumbnail, and its cheats. (The on-screen layout is
  // global, not per-game, so it isn't included.)
  List<File> _filesOf(GameFiles game) {
    final name = game.name;
    return [
      game.rom,
      game.save,
      for (final slot in SaveStateManager.slotOrder) ...[
        game.states.stateFile(slot),
        game.states.thumbnailFile(slot),
      ],
      File(p.join(_root.path, 'cheats', '$name.json')),
      game.patchMarker,
    ];
  }

  /// Deletes [game] and everything attached to it (ROM, save, states,
  /// thumbnails, cheats). Other games are untouched.
  Future<void> delete(GameFiles game) async {
    for (final f in _filesOf(game)) {
      if (await f.exists()) await f.delete();
    }
  }

  /// Renames [game] to [rawName], moving the ROM and all its associated files so
  /// saves/states/cheats stay attached. Returns the renamed game, or null if the
  /// name is empty or already taken by a different game.
  Future<GameFiles?> rename(GameFiles game, String rawName) async {
    final newName = sanitizeGameName(rawName);
    if (newName.isEmpty) return null;
    if (newName == game.name) return game; // no-op
    final newRom = File(p.join(_roms.path, '$newName.gba'));
    if (await newRom.exists()) return null; // name taken by another ROM

    final renamed = filesFor(newRom);
    final sources = _filesOf(game);
    final dests = _filesOf(renamed);
    for (var i = 0; i < sources.length; i++) {
      if (await sources[i].exists()) {
        await dests[i].parent.create(recursive: true);
        await sources[i].rename(dests[i].path);
      }
    }
    return renamed;
  }

  /// Makes [raw] a safe single-segment file name: trims, drops any path
  /// separators and characters illegal on common filesystems, and removes a
  /// trailing ".gba".
  static String sanitizeGameName(String raw) {
    var name = raw.trim();
    if (name.toLowerCase().endsWith('.gba')) {
      name = name.substring(0, name.length - 4);
    }
    return name.replaceAll(RegExp(r'[\\/:*?"<>|]'), '').trim();
  }

  GameFiles filesFor(File rom) {
    final name = p.basenameWithoutExtension(rom.path);
    return GameFiles(
      rom: rom,
      save: File(p.join(_root.path, 'saves', '$name.sav')),
      stateDir: Directory(p.join(_root.path, 'states')),
    );
  }

  // --- official BIOS (optional) --------------------------------------------

  /// The official GBA BIOS is 16 KiB with this CRC32. We verify both before
  /// accepting an import; without one, mGBA's built-in HLE BIOS is used.
  static const int biosSize = 16 * 1024;
  static const int biosCrc32 = 0x81977335;

  File get biosFile => File(p.join(_root.path, 'gba_bios.bin'));
  bool hasBios() => biosFile.existsSync();

  /// Verifies the file at [path] is the official GBA BIOS (size + CRC32) and
  /// copies it into the library. We never bundle a BIOS; the user supplies it.
  Future<BiosResult> importBios(String path) async {
    try {
      final bytes = await File(path).readAsBytes();
      if (bytes.length != biosSize) return BiosResult.wrongSize;
      if (crc32(bytes) != biosCrc32) return BiosResult.wrongChecksum;
      await biosFile.parent.create(recursive: true);
      await biosFile.writeAsBytes(bytes, flush: true);
      return BiosResult.ok;
    } catch (_) {
      return BiosResult.ioError;
    }
  }

  Future<void> removeBios() async {
    if (await biosFile.exists()) await biosFile.delete();
  }
}
