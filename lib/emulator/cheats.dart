// Per-game cheat lists: the data model, its persistence, and the payload the
// native bridge expects.
//
// A game has an ordered list of cheats; each cheat is a name, its raw code
// lines (GameShark / Pro Action Replay / Codebreaker / VBA — the native core
// auto-detects the format per line), and an enabled flag. Only enabled cheats
// are pushed to the core. This file is pure Dart (no FFI, no widgets) so the
// model, normalisation, load/save and payload building are unit-tested
// directly; the native bridge (applying the codes to the running core) and the
// UI build on top.

import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

/// One cheat entry: a display name, its code lines, and whether it is active.
class Cheat {
  Cheat({required this.name, required List<String> codes, this.enabled = true})
      : codes = normalizeCodes(codes);

  String name;

  /// Code lines, normalised (trimmed, upper-cased, blank lines dropped). Each
  /// line is one code as the user typed it, e.g. "83000F0A 0063".
  List<String> codes;

  bool enabled;

  /// The codes joined one-per-line, for editing/display in a text field.
  String get codesText => codes.join('\n');

  /// A cheat with no usable code lines can't be applied.
  bool get isEmpty => codes.isEmpty;

  Cheat copyWith({String? name, List<String>? codes, bool? enabled}) => Cheat(
        name: name ?? this.name,
        codes: codes ?? this.codes,
        enabled: enabled ?? this.enabled,
      );

  /// Splits free-form text (newlines or whitespace-separated groups) into
  /// normalised code lines: trimmed, upper-cased, blanks removed. Interior
  /// whitespace in a line is collapsed to single spaces so "83000F0A  0063"
  /// and "83000f0a 0063" normalise the same.
  static List<String> normalizeCodes(Iterable<String> lines) => [
        for (final raw in lines)
          if (raw.trim().isNotEmpty)
            raw.trim().toUpperCase().replaceAll(RegExp(r'\s+'), ' '),
      ];

  /// Parses the multi-line text of an editor field into code lines.
  static List<String> parseCodes(String text) => normalizeCodes(text.split('\n'));

  Map<String, dynamic> toJson() =>
      {'name': name, 'codes': codes, 'enabled': enabled};

  factory Cheat.fromJson(Map<String, dynamic> j) => Cheat(
        name: (j['name'] as String?)?.trim().isNotEmpty == true
            ? (j['name'] as String).trim()
            : 'Cheat',
        codes: ((j['codes'] as List?) ?? const [])
            .map((e) => e.toString())
            .toList(),
        enabled: j['enabled'] as bool? ?? true,
      );
}

/// A game's ordered list of cheats.
class CheatList {
  CheatList(this.cheats);

  final List<Cheat> cheats;

  static const int schemaVersion = 1;

  factory CheatList.empty() => CheatList([]);

  /// The enabled, non-empty cheats — the ones the core should actually run.
  List<Cheat> get active =>
      [for (final c in cheats) if (c.enabled && !c.isEmpty) c];

  /// The payload for GBA_CMD_SET_CHEATS: each active cheat is one "set" (its
  /// code lines joined by '\n'), and sets are separated by a blank line. Empty
  /// when nothing is active (clears the core's cheats).
  String toPayload() => active.map((c) => c.codesText).join('\n\n');

  Map<String, dynamic> toJson() => {
        'version': schemaVersion,
        'cheats': [for (final c in cheats) c.toJson()],
      };

  factory CheatList.fromJson(Map<String, dynamic> json) => CheatList([
        for (final e in (json['cheats'] as List? ?? const []))
          Cheat.fromJson((e as Map).cast<String, dynamic>()),
      ]);
}

/// Where a game's cheats are persisted. Injectable for tests.
abstract class CheatStore {
  Future<String?> read();
  Future<void> write(String data);
}

/// Stores each game's cheats as JSON at {documents}/gba/cheats/<game id>.json,
/// keyed by the ROM content id so cheats stay attached across renames/moves.
class FileCheatStore implements CheatStore {
  FileCheatStore(this.gameId);

  final String gameId;

  Future<File> _file() async {
    final docs = await getApplicationDocumentsDirectory();
    return File(p.join(docs.path, 'gba', 'cheats', '$gameId.json'));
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

/// Loads a [CheatList] (empty if absent/corrupt) and saves it.
class CheatRepository {
  CheatRepository(this._store);

  final CheatStore _store;

  Future<CheatList> load() async {
    final raw = await _store.read();
    if (raw == null) return CheatList.empty();
    try {
      return CheatList.fromJson((jsonDecode(raw) as Map).cast<String, dynamic>());
    } catch (_) {
      return CheatList.empty();
    }
  }

  Future<void> save(CheatList list) => _store.write(jsonEncode(list.toJson()));
}
