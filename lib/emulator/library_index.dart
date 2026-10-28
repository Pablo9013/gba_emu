// The library index: a JSON file (gba/library.json) that maps a content-based
// game id to its display metadata. The id ([GameEntry.id]) is a SHA-1 of the
// ROM contents (see game_identity.dart); all of a game's files live under that
// id, so the index — not the filesystem layout — is the source of truth for
// names, patched links, last-played and play time.

import 'dart:convert';

class GameEntry {
  GameEntry({
    required this.id,
    required this.name,
    this.patched = false,
    this.baseId,
    this.gameCode = '',
    this.internalTitle = '',
    required this.addedAt,
    this.lastPlayed,
    this.playTime = Duration.zero,
  });

  /// Content SHA-1 of the ROM — the stable identity.
  final String id;

  /// Display name. Mutable: renaming a game only changes this.
  String name;

  /// True for games created by applying a patch (own id, own data).
  final bool patched;

  /// For a patched game, the id of the base game it was patched from.
  final String? baseId;

  final String gameCode;
  final String internalTitle;
  final DateTime addedAt;
  DateTime? lastPlayed;
  Duration playTime;

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'patched': patched,
        if (baseId != null) 'baseId': baseId,
        'gameCode': gameCode,
        'internalTitle': internalTitle,
        'addedAt': addedAt.toIso8601String(),
        if (lastPlayed != null) 'lastPlayed': lastPlayed!.toIso8601String(),
        'playTimeSeconds': playTime.inSeconds,
      };

  static GameEntry fromJson(Map<String, dynamic> j) => GameEntry(
        id: j['id'] as String,
        name: j['name'] as String? ?? '',
        patched: j['patched'] as bool? ?? false,
        baseId: j['baseId'] as String?,
        gameCode: j['gameCode'] as String? ?? '',
        internalTitle: j['internalTitle'] as String? ?? '',
        addedAt: DateTime.tryParse(j['addedAt'] as String? ?? '') ??
            DateTime.fromMillisecondsSinceEpoch(0),
        lastPlayed: j['lastPlayed'] is String
            ? DateTime.tryParse(j['lastPlayed'] as String)
            : null,
        playTime: Duration(seconds: j['playTimeSeconds'] as int? ?? 0),
      );
}

class LibraryIndex {
  LibraryIndex(this.games);

  final List<GameEntry> games;

  /// Bump when the on-disk shape changes in a non-backward-compatible way.
  static const int schemaVersion = 1;

  GameEntry? byId(String id) {
    for (final g in games) {
      if (g.id == id) return g;
    }
    return null;
  }

  String toJsonString() => const JsonEncoder.withIndent('  ').convert({
        'version': schemaVersion,
        'games': [for (final g in games) g.toJson()],
      });

  /// Parses an index from [jsonStr]; tolerates null/empty/corrupt input by
  /// returning an empty index (the app then rebuilds it as games are imported).
  static LibraryIndex parse(String? jsonStr) {
    if (jsonStr == null || jsonStr.trim().isEmpty) return LibraryIndex([]);
    try {
      final j = jsonDecode(jsonStr) as Map<String, dynamic>;
      final games = [
        for (final e in (j['games'] as List? ?? const []))
          GameEntry.fromJson(e as Map<String, dynamic>),
      ];
      return LibraryIndex(games);
    } catch (_) {
      return LibraryIndex([]);
    }
  }
}
