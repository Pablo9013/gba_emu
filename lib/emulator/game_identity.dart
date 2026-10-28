// A game's identity is derived from the ROM's *contents*, not its filename, so
// saves and states stay attached across renames, file moves and new phones.
//
// The id is a SHA-1 of the whole ROM file. We also pull the two human-readable
// fields out of the cartridge header (the game code and the internal title) for
// display and diagnostics.

import 'dart:io';
import 'dart:isolate';

import 'package:crypto/crypto.dart';

/// The content-derived identity of a ROM.
class RomIdentity {
  const RomIdentity({
    required this.id,
    required this.gameCode,
    required this.internalTitle,
  });

  /// SHA-1 (hex) of the whole ROM file — the stable per-game id.
  final String id;

  /// 4-char game code at header offset 0xAC (e.g. "BPRE" for FireRed).
  final String gameCode;

  /// Up to 12 chars at header offset 0xA0 (e.g. "POKEMON FIRE").
  final String internalTitle;
}

// GBA cartridge header field offsets.
const int _titleOffset = 0xA0;
const int _titleLen = 12;
const int _codeOffset = 0xAC;
const int _codeLen = 4;

/// Parses the internal title and game code from ROM [bytes]. Pure and
/// synchronous so it is easy to unit-test; returns empty strings when the ROM
/// is shorter than the header (e.g. tiny homebrew / test ROMs).
({String code, String title}) parseRomHeader(List<int> bytes) {
  String ascii(int off, int len) {
    if (bytes.length < off + len) return '';
    final sb = StringBuffer();
    for (var i = off; i < off + len; i++) {
      final b = bytes[i];
      if (b == 0) break; // NUL-terminated
      if (b >= 0x20 && b < 0x7F) sb.writeCharCode(b); // printable ASCII only
    }
    return sb.toString().trim();
  }

  return (code: ascii(_codeOffset, _codeLen), title: ascii(_titleOffset, _titleLen));
}

/// Reads the ROM at [path] once, off the main isolate, and returns its content
/// identity. ROMs can be up to 32 MB, so the read + hash run via [Isolate.run]
/// to keep the UI responsive at import time.
Future<RomIdentity> identifyRom(String path) {
  return Isolate.run(() {
    final bytes = File(path).readAsBytesSync();
    final id = sha1.convert(bytes).toString();
    final header = parseRomHeader(bytes);
    return RomIdentity(id: id, gameCode: header.code, internalTitle: header.title);
  });
}
