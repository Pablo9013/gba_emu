// Where ROMs, battery saves, save states and cheats live on the device.
//
// A game is identified by the SHA-1 of its ROM contents (see game_identity.dart),
// NOT by its filename. Everything a game owns is stored under that id:
//
//   gba/library.json        the index: id -> display name, patched/baseId, times
//   gba/roms/<id>.gba        the ROM copy
//   gba/saves/<id>.sav       battery save
//   gba/states/<id>/<slot>.ss (+ .png thumbnails)
//   gba/cheats/<id>.json     cheats
//   gba/gba_bios.bin         optional shared BIOS
//
// Because identity is content-based, saves and states survive renames, file
// moves and new phones: re-importing the same ROM re-attaches its data.

import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'crc32.dart';
import 'game_identity.dart';
import 'gba_core.dart';
import 'library_index.dart';
import 'save_states.dart';

/// Outcome of [GameLibrary.importBios].
enum BiosResult { ok, wrongSize, wrongChecksum, ioError }

/// What happened when importing a ROM.
enum ImportStatus {
  /// A brand-new game was added.
  added,

  /// The same ROM (same content hash) is already in the library.
  duplicate,

  /// Data for this ROM existed without the ROM file (e.g. after a backup
  /// restore); the ROM was re-attached to its saves.
  reattached,
}

class ImportResult {
  const ImportResult(this.status, this.game);
  final ImportStatus status;
  final GameFiles game;
}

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

/// The files + metadata for one game, all keyed by its content id.
class GameFiles {
  GameFiles({
    required this.entry,
    required this.rom,
    required this.save,
    required this.stateDir,
    required this.cheatsFile,
    required this.biosFile,
  });

  /// The index entry (display metadata) this view is built from.
  final GameEntry entry;

  final File rom;
  final File save;
  final Directory stateDir;
  final File cheatsFile;
  final File biosFile;

  String get id => entry.id;
  String get name => entry.name;
  bool get isPatched => entry.patched;
  String? get baseId => entry.baseId;
  String get gameCode => entry.gameCode;
  String get internalTitle => entry.internalTitle;
  DateTime? get lastPlayed => entry.lastPlayed;
  Duration get playTime => entry.playTime;

  /// Save-state slots (auto + 4 manual) for this game.
  SaveStateManager get states => SaveStateManager(stateDir: stateDir);

  /// The optional official BIOS, shared by all games.
  File get bios => biosFile;
}

class GameLibrary {
  GameLibrary._(this._root);

  final Directory _root;
  LibraryIndex _index = LibraryIndex([]);

  static Future<GameLibrary> open() async {
    final docs = await getApplicationDocumentsDirectory();
    return openAt(Directory(p.join(docs.path, 'gba')));
  }

  /// Opens a library rooted at [root], creating its subfolders and loading the
  /// index. [open] uses the app documents directory; this is also the seam
  /// tests use with a temp dir.
  static Future<GameLibrary> openAt(Directory root) async {
    for (final sub in ['roms', 'saves', 'states', 'cheats']) {
      await Directory(p.join(root.path, sub)).create(recursive: true);
    }
    final lib = GameLibrary._(root);
    await lib._load();
    return lib;
  }

  File get _indexFile => File(p.join(_root.path, 'library.json'));

  Future<void> _load() async {
    _index = LibraryIndex.parse(
        await _indexFile.exists() ? await _indexFile.readAsString() : null);
  }

  Future<void> _save() async {
    await _indexFile.parent.create(recursive: true);
    await _indexFile.writeAsString(_index.toJsonString(), flush: true);
  }

  File _romFile(String id) => File(p.join(_root.path, 'roms', '$id.gba'));
  File _saveFile(String id) => File(p.join(_root.path, 'saves', '$id.sav'));
  Directory _stateDir(String id) => Directory(p.join(_root.path, 'states', id));
  File _cheatsFile(String id) => File(p.join(_root.path, 'cheats', '$id.json'));

  GameFiles _filesFor(GameEntry e) => GameFiles(
        entry: e,
        rom: _romFile(e.id),
        save: _saveFile(e.id),
        stateDir: _stateDir(e.id),
        cheatsFile: _cheatsFile(e.id),
        biosFile: biosFile,
      );

  /// The game with content id [id], or null. Only useful once it's in the index.
  GameFiles? gameById(String id) {
    final e = _index.byId(id);
    return e == null ? null : _filesFor(e);
  }

  /// Whether any per-id data for [id] exists on disk (save, states or cheats),
  /// regardless of whether the ROM or an index entry is present.
  Future<bool> _hasDataFor(String id) async =>
      await _saveFile(id).exists() ||
      await _stateDir(id).exists() ||
      await _cheatsFile(id).exists();

  /// Copies a picked .gba file into the library, keyed by its content hash.
  ///
  /// - [ImportStatus.duplicate]: the same ROM is already here (returns the
  ///   existing game; the UI may offer to replace the stored copy).
  /// - [ImportStatus.reattached]: data for this ROM existed without the ROM
  ///   file (e.g. after a backup restore); the ROM is re-attached.
  /// - [ImportStatus.added]: a brand-new game.
  ///
  /// [identity] lets tests/callers pass a precomputed identity; otherwise it's
  /// hashed off the main isolate.
  Future<ImportResult> import(String pickedPath, {RomIdentity? identity}) async {
    final rid = identity ?? await identifyRom(pickedPath);
    final id = rid.id;
    final existing = _index.byId(id);
    final rom = _romFile(id);
    final romPresent = await rom.exists();

    if (existing != null && romPresent) {
      return ImportResult(ImportStatus.duplicate, _filesFor(existing));
    }

    final reattach = existing != null || await _hasDataFor(id);
    await rom.parent.create(recursive: true);
    await File(pickedPath).copy(rom.path);

    final entry = existing ??
        GameEntry(
          id: id,
          name: _displayNameFor(pickedPath, rid),
          gameCode: rid.gameCode,
          internalTitle: rid.internalTitle,
          addedAt: DateTime.now(),
        );
    if (existing == null) _index.games.add(entry);
    await _save();
    return ImportResult(
        reattach ? ImportStatus.reattached : ImportStatus.added, _filesFor(entry));
  }

  /// Overwrites the stored ROM for [game] with the file at [pickedPath]. Used
  /// when the user re-imports a duplicate and chooses to replace the copy.
  Future<GameFiles> replaceStoredRom(GameFiles game, String pickedPath) async {
    await game.rom.parent.create(recursive: true);
    await File(pickedPath).copy(game.rom.path);
    return game;
  }

  /// All imported games whose ROM is present, most recently played first.
  /// Entries whose ROM is missing (e.g. after a backup restore) stay in the
  /// index for re-attachment but aren't listed until their ROM is re-imported.
  Future<List<GameFiles>> list() async {
    final out = <GameFiles>[];
    for (final e in _index.games) {
      if (await _romFile(e.id).exists()) out.add(_filesFor(e));
    }
    out.sort((a, b) {
      final at = a.lastPlayed ?? a.entry.addedAt;
      final bt = b.lastPlayed ?? b.entry.addedAt;
      return bt.compareTo(at);
    });
    return out;
  }

  /// Applies [patchPath] (an IPS/UPS/BPS romhack / translation patch) to [base]'s
  /// ROM and stores the result as its own game (own id, save, states, cheats),
  /// linked to [base] via [GameEntry.baseId]. The new game is named [name]
  /// (default: the patch file's basename). Returns the new game ([PatchResult.ok]),
  /// with [duplicate] true if the patched result was already in the library, or
  /// a null game with the failure reason.
  Future<({GameFiles? game, PatchResult result, bool duplicate})> applyPatch(
    GameFiles base,
    String patchPath, {
    String? name,
    PatchApplier apply = GbaCore.applyPatch,
    RomIdentity? identity,
  }) async {
    final tmp = File(p.join(
        _root.path, 'roms', '.patch_tmp_${DateTime.now().microsecondsSinceEpoch}.gba'));
    await tmp.parent.create(recursive: true);
    final result = apply(base.rom.path, patchPath, tmp.path);
    if (result != PatchResult.ok) {
      if (await tmp.exists()) await tmp.delete();
      return (game: null, result: result, duplicate: false);
    }

    final rid = identity ?? await identifyRom(tmp.path);
    final existing = _index.byId(rid.id);
    final dest = _romFile(rid.id);
    if (existing != null && await dest.exists()) {
      await tmp.delete(); // identical patched game already present
      return (game: _filesFor(existing), result: PatchResult.ok, duplicate: true);
    }
    await dest.parent.create(recursive: true);
    if (await dest.exists()) await dest.delete();
    await tmp.rename(dest.path);

    final wanted = (name ?? p.basenameWithoutExtension(patchPath)).trim();
    final entry = existing ??
        GameEntry(
          id: rid.id,
          name: wanted.isEmpty ? '${base.name} (patched)' : sanitizeGameName(wanted),
          patched: true,
          baseId: base.id,
          gameCode: rid.gameCode,
          internalTitle: rid.internalTitle,
          addedAt: DateTime.now(),
        );
    if (existing == null) _index.games.add(entry);
    await _save();
    return (game: _filesFor(entry), result: PatchResult.ok, duplicate: false);
  }

  /// Renames [game] — this only changes the display name (identity is the
  /// content hash, so no files move). Returns the updated game, or null if the
  /// name is empty or the game is unknown.
  Future<GameFiles?> rename(GameFiles game, String rawName) async {
    final newName = sanitizeGameName(rawName);
    if (newName.isEmpty) return null;
    final e = _index.byId(game.id);
    if (e == null) return null;
    e.name = newName;
    await _save();
    return _filesFor(e);
  }

  /// Deletes [game] and everything attached to it (ROM, save, states,
  /// thumbnails, cheats) plus its index entry. Other games are untouched.
  Future<void> delete(GameFiles game) async {
    if (await game.rom.exists()) await game.rom.delete();
    if (await game.save.exists()) await game.save.delete();
    if (await game.stateDir.exists()) await game.stateDir.delete(recursive: true);
    if (await game.cheatsFile.exists()) await game.cheatsFile.delete();
    _index.games.removeWhere((g) => g.id == game.id);
    await _save();
  }

  /// Records a play session: bumps last-played to now and adds [session] to the
  /// accumulated play time.
  Future<void> recordPlay(GameFiles game, Duration session) async {
    final e = _index.byId(game.id);
    if (e == null) return;
    e.lastPlayed = DateTime.now();
    e.playTime += session;
    await _save();
  }

  String _displayNameFor(String pickedPath, RomIdentity rid) {
    final fromFile = sanitizeGameName(p.basenameWithoutExtension(pickedPath));
    if (fromFile.isNotEmpty) return fromFile;
    if (rid.internalTitle.isNotEmpty) return rid.internalTitle;
    return rid.gameCode.isNotEmpty ? rid.gameCode : 'Game ${rid.id.substring(0, 6)}';
  }

  /// Makes [raw] a safe display name: trims, drops characters illegal on common
  /// filesystems (kept for tidy export filenames), and removes a trailing ".gba".
  static String sanitizeGameName(String raw) {
    var name = raw.trim();
    if (name.toLowerCase().endsWith('.gba')) {
      name = name.substring(0, name.length - 4);
    }
    return name.replaceAll(RegExp(r'[\\/:*?"<>|]'), '').trim();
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
