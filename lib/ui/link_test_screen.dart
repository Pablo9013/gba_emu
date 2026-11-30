// Debug Link-test screen (v2.0 M2, docs/link-protocol.md §11).
//
// Connects two phones with the REAL net link transport (TCP_NODELAY + the Wi-Fi
// low-latency lock) and runs the synthetic ping load, reporting median / p95 /
// max RTT and the fps the synchronous driver would sustain under Pokémon's
// measured 9-transfers-per-frame load. This is the tool that produces the real
// on-device RTT numbers used to decide push-ahead vs. rollback (§8c); it is not
// user-facing play (M3 adds that).
//
// It runs its own idle core (a tiny generated ROM that just loops) so the ping
// is the only link traffic — a game driving SIO would collide with it.

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:path_provider/path_provider.dart';
import 'package:path/path.dart' as p;

import '../emulator/gba_core.dart';
import 'theme.dart';
import 'widgets.dart';
import 'wifi_lock.dart';

/// The measured Pokémon Cable Club load (transfers per frame); see §8b.
const double _tpf = 9.0;
const int _defaultPort = 47821;

/// fps the synchronous driver sustains at [rttMs] under the 9-tpf load.
double _projectedFps(int rttMs) {
  final f = 1000.0 / (16.7 + _tpf * rttMs);
  return f > 59.7 ? 59.7 : f;
}

class LinkTestScreen extends StatefulWidget {
  const LinkTestScreen({super.key});

  @override
  State<LinkTestScreen> createState() => _LinkTestScreenState();
}

class _LinkTestScreenState extends State<LinkTestScreen> {
  bool _host = true;
  final _ipController = TextEditingController();
  final _portController = TextEditingController(text: '$_defaultPort');

  GbaCore? _core;
  Timer? _poll;
  final _wifi = WifiLock();
  bool _running = false;
  String _error = '';
  List<String> _localIps = const [];

  NetLinkState _state = NetLinkState.none;
  String _partner = '';
  int _count = 0;
  int _median = -1, _p95 = -1, _max = -1;
  bool _pinging = false;

  @override
  void initState() {
    super.initState();
    _loadLocalIps();
  }

  @override
  void dispose() {
    _teardown();
    _ipController.dispose();
    _portController.dispose();
    super.dispose();
  }

  Future<void> _loadLocalIps() async {
    try {
      final ifaces = await NetworkInterface.list(
          type: InternetAddressType.IPv4, includeLoopback: false);
      final ips = [for (final i in ifaces) for (final a in i.addresses) a.address];
      if (mounted) setState(() => _localIps = ips);
    } catch (_) {/* best-effort */}
  }

  // A 1 KB ROM whose entry point is an infinite ARM `b .` loop: boots on mGBA's
  // HLE BIOS and idles, so the core is "running" (required to open a net link)
  // without producing any SIO traffic. Generated here to avoid committing a ROM.
  Uint8List _idleRom() {
    final rom = Uint8List(0x400);
    final bd = ByteData.sublistView(rom);
    bd.setUint32(0x00, 0xEA00002E, Endian.little); // b 0xC0 (entry -> code)
    const title = 'LINKTEST';
    for (var i = 0; i < title.length; i++) {
      rom[0xA0 + i] = title.codeUnitAt(i);
    }
    const code = 'ZLKT';
    for (var i = 0; i < 4; i++) {
      rom[0xAC + i] = code.codeUnitAt(i);
    }
    rom[0xB0] = 0x30; // '0'
    rom[0xB1] = 0x30; // '0'
    rom[0xB2] = 0x96; // fixed value the header requires
    var sum = 0;
    for (var i = 0xA0; i < 0xBD; i++) {
      sum += rom[i];
    }
    rom[0xBD] = (-(sum + 0x19)) & 0xFF; // header checksum
    bd.setUint32(0xC0, 0xEAFFFFFE, Endian.little); // b . (idle loop)
    return rom;
  }

  Future<void> _connect() async {
    setState(() => _error = '');
    final port = int.tryParse(_portController.text.trim()) ?? _defaultPort;
    final host = _ipController.text.trim();
    if (!_host && host.isEmpty) {
      setState(() => _error = "Enter the host's IP address.");
      return;
    }
    try {
      final dir = await getApplicationDocumentsDirectory();
      final romPath = p.join(dir.path, 'linktest.gba');
      await File(romPath).writeAsBytes(_idleRom());
      final savePath = p.join(dir.path, 'linktest.sav');

      final core = GbaCore();
      if (!core.loadRom(romPath) || !core.loadSave(savePath) || !core.start()) {
        core.dispose();
        setState(() => _error = 'Could not start the test core.');
        return;
      }
      await _wifi.acquire(); // hold the radio in low-latency mode for the session
      if (!core.linkNet(host.isEmpty ? '127.0.0.1' : host, port, isHost: _host)) {
        core.dispose();
        await _wifi.release();
        setState(() => _error = 'Could not open the network link.');
        return;
      }
      _core = core;
      setState(() => _running = true);
      _poll = Timer.periodic(const Duration(milliseconds: 400), (_) => _tick());
    } catch (e) {
      setState(() => _error = '$e');
    }
  }

  void _tick() {
    final core = _core;
    if (core == null) return;
    final state = core.netState;
    if (state == NetLinkState.ready && !_pinging) {
      core.netPingStart(); // begin the synthetic load once both sides are up
      _pinging = true;
    }
    setState(() {
      _state = state;
      _partner = core.netPartner;
      _count = core.netPingCount;
      _median = core.netRttPct(5000);
      _p95 = core.netRttPct(9500);
      _max = core.netRttPct(10000);
    });
  }

  Future<void> _teardown() async {
    _poll?.cancel();
    _poll = null;
    final core = _core;
    _core = null;
    if (core != null) {
      core.linkNetDestroy();
      core.dispose();
    }
    await _wifi.release();
    _pinging = false;
  }

  Future<void> _stop() async {
    await _teardown();
    if (mounted) {
      setState(() {
        _running = false;
        _state = NetLinkState.none;
        _count = 0;
        _median = _p95 = _max = -1;
        _partner = '';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.c;
    return Scaffold(
      backgroundColor: c.background,
      appBar: AppBar(
        title: const Text('Link test (debug)'),
        backgroundColor: c.background,
      ),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.all(16),
          children: _running ? _liveView(c) : _setupView(c),
        ),
      ),
    );
  }

  List<Widget> _setupView(AppColors c) => [
        Text('Measure the real network latency between two phones on the same '
            'Wi-Fi. Run this app on both: one hosts, the other joins with the '
            "host's IP. Same port on both.",
            style: nunito(14, FontWeight.w500, c.secondary)),
        const SizedBox(height: 16),
        SegmentedButton<bool>(
          segments: const [
            ButtonSegment(value: true, label: Text('Host'), icon: Icon(Icons.wifi_tethering)),
            ButtonSegment(value: false, label: Text('Join'), icon: Icon(Icons.login)),
          ],
          selected: {_host},
          onSelectionChanged: (s) => setState(() => _host = s.first),
        ),
        const SizedBox(height: 16),
        if (_host) ...[
          Text('This device — tell the other phone to join one of these:',
              style: nunito(13, FontWeight.w600, c.secondary)),
          const SizedBox(height: 4),
          if (_localIps.isEmpty)
            Text('(no Wi-Fi address found)', style: nunito(14, FontWeight.w700, c.text))
          else
            for (final ip in _localIps)
              SelectableText(ip, style: fredoka(18, FontWeight.w600, c.text)),
        ] else
          TextField(
            controller: _ipController,
            keyboardType: TextInputType.number,
            decoration: const InputDecoration(
                labelText: "Host's IP address", hintText: 'e.g. 192.168.0.42'),
          ),
        const SizedBox(height: 12),
        TextField(
          controller: _portController,
          keyboardType: TextInputType.number,
          decoration: const InputDecoration(labelText: 'Port'),
        ),
        const SizedBox(height: 20),
        FilledButton.icon(
          onPressed: _connect,
          icon: const Icon(Icons.link),
          label: Text(_host ? 'Start hosting' : 'Connect'),
        ),
        if (_error.isNotEmpty) ...[
          const SizedBox(height: 12),
          Text(_error, style: nunito(14, FontWeight.w700, Colors.redAccent)),
        ],
      ];

  List<Widget> _liveView(AppColors c) {
    final stateLabel = switch (_state) {
      NetLinkState.connecting => 'Connecting…',
      NetLinkState.ready => 'Connected',
      NetLinkState.rejected => 'Rejected (version/role mismatch)',
      NetLinkState.lost => 'Connection lost',
      NetLinkState.none => '—',
    };
    final hasData = _median >= 0;
    return [
      Row(children: [
        Icon(_state == NetLinkState.ready ? Icons.check_circle : Icons.sync,
            color: _state == NetLinkState.ready ? Colors.green : c.secondary),
        const SizedBox(width: 8),
        Text(stateLabel, style: fredoka(18, FontWeight.w600, c.text)),
      ]),
      if (_partner.isNotEmpty) ...[
        const SizedBox(height: 4),
        Text('Partner: $_partner', style: nunito(14, FontWeight.w600, c.secondary)),
      ],
      const SizedBox(height: 20),
      _stat(c, 'Round-trips', '$_count'),
      _stat(c, 'Median RTT', hasData ? '$_median ms' : '…'),
      _stat(c, 'p95 RTT', hasData ? '$_p95 ms' : '…'),
      _stat(c, 'Max RTT', hasData ? '$_max ms' : '…'),
      const Divider(height: 32),
      _stat(c, 'Projected fps @ 9 tpf',
          hasData ? _projectedFps(_median).toStringAsFixed(1) : '…', big: true),
      Text('fps ≈ 1000 / (16.7 + 9 × RTT). 45+ is comfortable; below ~30 means a '
          'latency-hiding option (§8c) is needed for this link.',
          style: nunito(12, FontWeight.w500, c.secondary)),
      const SizedBox(height: 24),
      OutlinedButton.icon(
        onPressed: _stop,
        icon: const Icon(Icons.stop),
        label: const Text('Stop'),
      ),
    ];
  }

  Widget _stat(AppColors c, String label, String value, {bool big = false}) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 6),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Text(label, style: nunito(big ? 16 : 15, FontWeight.w600, c.secondary)),
            Text(value, style: fredoka(big ? 28 : 18, FontWeight.w700, c.text)),
          ],
        ),
      );
}
