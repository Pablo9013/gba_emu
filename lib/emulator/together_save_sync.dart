// together_save_sync.dart — v2.2 I2.5: sync each console's CURRENT save before a Together
// session starts.
//
// Together requires both peers to replicate-simulate BOTH consoles identically (that's how it
// gets zero-latency determinism). The I2.4 ROM-match check only verifies the two ROM FILES
// match — it says nothing about each console's SAVE data, which is mutable and, for any real
// player, will already hold real progress that differs between the two devices. If left
// unsynced, the two peers start console A (or B) from different SRAM and diverge from frame
// one (found on a real two-device run, 2026-12-17 — see docs/link-protocol.md §17 I2.5).
//
// Fix: a tiny one-shot exchange over its own socket (port+1, separate from the main Together
// link) BEFORE the native session starts. The host is authoritative for console A's current
// save, the joiner for console B's — each sends its own, adopts the partner's. Order is fixed
// (host sends then receives; join receives then sends) so neither side blocks waiting for the
// other to speak first. A zero-length payload means the authoritative peer has NO save for that
// console; the receiver must then CLEAR its own copy (delete the file) so both sides start that
// console fresh from identical (empty) SRAM — keeping a stale local copy desyncs the session.
//
// Plain Dart (dart:io sockets) — no native/transport changes, so it can't destabilize the
// shared gba_link_net.c protocol other features (BT, v2.0 link) also depend on.

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

Future<void> _sendFile(Socket sock, File f) async {
  final bytes = f.existsSync() ? await f.readAsBytes() : Uint8List(0);
  final len = ByteData(4)..setUint32(0, bytes.length, Endian.big);
  sock.add(len.buffer.asUint8List());
  if (bytes.isNotEmpty) sock.add(bytes);
  await sock.flush();
}

Future<void> _recvFile(Socket sock, _ByteReader<Uint8List> q, File f) async {
  final lenBytes = await q.take(4);
  final len = ByteData.sublistView(lenBytes).getUint32(0, Endian.big);
  if (len == 0) {
    // The AUTHORITATIVE peer for this console has NO save — our local copy must match that
    // (empty) state, so delete any stale local save. Keeping it (the old behavior) desynced
    // every session where one device had progress and the other was fresh: that console would
    // start from different SRAM on each side and diverge from frame one (found 2026-12-18 —
    // one phone wiped, the other had an imported save). An empty save means "start fresh",
    // and BOTH sides must honour that identically.
    if (await f.exists()) await f.delete();
    return;
  }
  final bytes = await q.take(len);
  await f.writeAsBytes(bytes, flush: true);
}

/// Reads exactly [n] bytes from a byte stream, buffering across chunk boundaries (a TCP
/// socket may deliver the length prefix and the payload in separate reads, or split either).
class _ByteReader<T extends List<int>> {
  _ByteReader(Stream<T> stream) {
    _sub = stream.listen(_onData,
        onDone: () => _done = true, onError: (Object e) => _error = e);
  }
  final _buf = <int>[];
  late final StreamSubscription<T> _sub;
  bool _done = false;
  Object? _error;
  Completer<void>? _waiting;

  void _onData(T chunk) {
    _buf.addAll(chunk);
    _waiting?.complete();
  }

  Future<Uint8List> take(int n) async {
    while (_buf.length < n) {
      if (_error != null) throw _error!;
      if (_done) {
        throw const SocketException(
            'connection closed before all bytes arrived');
      }
      _waiting = Completer<void>();
      await _waiting!.future;
    }
    final out = Uint8List.fromList(_buf.take(n).toList());
    _buf.removeRange(0, n);
    return out;
  }

  Future<void> close() => _sub.cancel();
}

/// Host side: accept the one expected connection on [port], exchange saves, close.
/// Host sends first (console A's save) then receives (console B's save) — fixed order so
/// neither side can deadlock waiting for the other to speak first.
Future<void> hostExchangeSaves({
  required int port,
  required File saveA,
  required File saveB,
  // Generous: this is mostly the host WAITING for the friend to find the host in discovery and
  // tap it — which realistically takes longer than a tight 30s (discovery lag + the friend
  // navigating, and on a reconnect they must re-pick the host). The spinner has a Back button, so
  // a too-long wait is cancellable rather than a hang. The actual exchange once connected is tiny.
  Duration timeout = const Duration(seconds: 120),
}) async {
  final server = await ServerSocket.bind(InternetAddress.anyIPv4, port);
  try {
    final sock = await server.first.timeout(timeout);
    final q = _ByteReader<Uint8List>(sock);
    try {
      await _sendFile(sock, saveA);
      await _recvFile(sock, q, saveB).timeout(timeout);
    } finally {
      await q.close();
      await sock.close();
    }
  } finally {
    await server.close();
  }
}

/// Join side: connect to the host's save-exchange port, exchange saves, close.
/// Join receives first (console A's save, from the host) then sends (console B's save) —
/// matching order to the host side above.
Future<void> joinExchangeSaves({
  required String host,
  required int port,
  required File saveA,
  required File saveB,
  // Match the host's generous window: the joiner retries the connect for this long (the host may
  // not have bound its save-sync socket yet, or the friend tapped Join first). Cancellable Back.
  Duration timeout = const Duration(seconds: 120),
}) async {
  // Retry the connect for a few seconds: the joiner can tap "Join" before the host's
  // ServerSocket is bound, which gives an immediate connection-refused. The native link
  // (do_connect) already retries for exactly this race; this pre-phase runs even earlier, so
  // it needs the same tolerance. (A refused connect throws fast, so this loops quickly.)
  final deadline = DateTime.now().add(timeout);
  Socket? connected;
  while (connected == null) {
    try {
      connected = await Socket.connect(host, port, timeout: timeout);
    } on SocketException {
      if (DateTime.now().isAfter(deadline)) rethrow;
      await Future<void>.delayed(const Duration(milliseconds: 200));
    }
  }
  final sock = connected;
  final q = _ByteReader<Uint8List>(sock);
  try {
    await _recvFile(sock, q, saveA).timeout(timeout);
    await _sendFile(sock, saveB);
  } finally {
    await q.close();
    await sock.close();
  }
}
