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

import '../emulator/bt_link_test.dart';
import '../emulator/gba_core.dart';
import 'theme.dart';
import 'widgets.dart';
import 'wifi_lock.dart';

/// Which transport the Link-test is measuring.
enum _Transport { wifi, bluetooth }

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

  String _partner = '';
  int _count = 0;
  int _median = -1, _p95 = -1, _max = -1;
  bool _pinging = false;

  // Shared live-view status (filled by either transport's tick).
  String _statusLabel = '—';
  bool _connected = false;

  // --- Bluetooth (BT0) --------------------------------------------------------
  _Transport _transport = _Transport.wifi;
  final BtLinkTest _bt = BtLinkTest();
  bool _btSupported = false, _btEnabled = false;
  List<BtDevice> _btPaired = const [];
  String? _btAddress; // selected paired device (join mode)

  @override
  void initState() {
    super.initState();
    _loadLocalIps();
    _loadBt();
  }

  Future<void> _loadBt() async {
    final a = await _bt.available();
    if (!mounted) return;
    setState(() {
      _btSupported = a.supported;
      _btEnabled = a.enabled;
    });
    if (a.supported && a.enabled) _refreshPaired();
  }

  Future<void> _refreshPaired() async {
    final list = await _bt.paired();
    if (mounted) setState(() => _btPaired = list);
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
      _partner = core.netPartner;
      _count = core.netPingCount;
      _median = core.netRttPct(5000);
      _p95 = core.netRttPct(9500);
      _max = core.netRttPct(10000);
      _connected = state == NetLinkState.ready;
      _statusLabel = switch (state) {
        NetLinkState.connecting => 'Connecting…',
        NetLinkState.ready => 'Connected',
        NetLinkState.rejected => 'Rejected (version/role mismatch)',
        NetLinkState.lost => 'Connection lost',
        NetLinkState.none => '—',
      };
    });
  }

  // --- Bluetooth connect / poll (BT0) -----------------------------------------
  Future<void> _connectBt({required bool host}) async {
    setState(() => _error = '');
    if (!host && (_btAddress == null || _btAddress!.isEmpty)) {
      setState(() => _error = 'Pick a paired device to join.');
      return;
    }
    if (host) {
      await _bt.startHost();
    } else {
      await _bt.startGuest(_btAddress!);
    }
    setState(() {
      _running = true;
      _count = 0;
      _median = _p95 = _max = -1;
      _partner = '';
      _statusLabel = host ? 'Waiting for the other phone…' : 'Connecting…';
      _connected = false;
    });
    _poll = Timer.periodic(const Duration(milliseconds: 400), (_) => _tickBt());
  }

  Future<void> _tickBt() async {
    final s = await _bt.stats();
    if (!mounted) return;
    setState(() {
      _count = s.count;
      _median = s.median;
      _p95 = s.p95;
      _max = s.max;
      _partner = s.partner;
      _connected = s.state == BtState.running;
      _statusLabel = switch (s.state) {
        BtState.idle => '—',
        BtState.connecting => 'Connecting…',
        BtState.running => 'Connected',
        BtState.error => 'Error: ${s.error}',
      };
    });
  }

  Future<void> _teardown() async {
    _poll?.cancel();
    _poll = null;
    if (_transport == _Transport.bluetooth) {
      await _bt.stop();
    }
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
        _count = 0;
        _median = _p95 = _max = -1;
        _partner = '';
        _statusLabel = '—';
        _connected = false;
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
        SegmentedButton<_Transport>(
          segments: const [
            ButtonSegment(value: _Transport.wifi, label: Text('Wi-Fi'), icon: Icon(Icons.wifi)),
            ButtonSegment(
                value: _Transport.bluetooth, label: Text('Bluetooth'), icon: Icon(Icons.bluetooth)),
          ],
          selected: {_transport},
          onSelectionChanged: (s) => setState(() {
            _transport = s.first;
            _error = '';
          }),
        ),
        const SizedBox(height: 16),
        ...(_transport == _Transport.wifi ? _wifiSetup(c) : _btSetup(c)),
        if (_error.isNotEmpty) ...[
          const SizedBox(height: 12),
          Text(_error, style: nunito(14, FontWeight.w700, Colors.redAccent)),
        ],
      ];

  List<Widget> _wifiSetup(AppColors c) => [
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
      ];

  List<Widget> _btSetup(AppColors c) {
    if (!_btSupported) {
      return [Text('Bluetooth is not available on this device.',
          style: nunito(14, FontWeight.w700, c.text))];
    }
    if (!_btEnabled) {
      return [
        Text('Bluetooth is off. Turn it on, then reopen this screen.',
            style: nunito(14, FontWeight.w700, c.text)),
        const SizedBox(height: 12),
        OutlinedButton.icon(
            onPressed: _loadBt, icon: const Icon(Icons.refresh), label: const Text('Re-check')),
      ];
    }
    return [
      Text('Measure Bluetooth (RFCOMM) round-trip time between two paired phones. '
          'Pair them first in Android settings. One hosts, the other joins by tapping '
          'it in the paired list. Usually slower than Wi-Fi.',
          style: nunito(14, FontWeight.w500, c.secondary)),
      const SizedBox(height: 16),
      SegmentedButton<bool>(
        segments: const [
          ButtonSegment(value: true, label: Text('Host'), icon: Icon(Icons.bluetooth_audio)),
          ButtonSegment(value: false, label: Text('Join'), icon: Icon(Icons.login)),
        ],
        selected: {_host},
        onSelectionChanged: (s) => setState(() => _host = s.first),
      ),
      const SizedBox(height: 16),
      if (_host) ...[
        Text('This device will wait for the other phone to connect. Start hosting here, '
            'then on the other phone pick this device from its paired list.',
            style: nunito(13, FontWeight.w600, c.secondary)),
        const SizedBox(height: 20),
        FilledButton.icon(
          onPressed: () => _connectBt(host: true),
          icon: const Icon(Icons.bluetooth_searching),
          label: const Text('Start hosting'),
        ),
      ] else ...[
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Text('Paired devices', style: nunito(13, FontWeight.w600, c.secondary)),
            TextButton.icon(
                onPressed: _refreshPaired,
                icon: const Icon(Icons.refresh, size: 18),
                label: const Text('Refresh')),
          ],
        ),
        if (_btPaired.isEmpty)
          Text('(no paired devices — pair the other phone in Android settings first, '
              'or grant the Nearby devices permission and Refresh)',
              style: nunito(13, FontWeight.w600, c.text))
        else
          for (final d in _btPaired)
            ListTile(
              dense: true,
              onTap: () => setState(() => _btAddress = d.address),
              leading: Icon(
                  _btAddress == d.address ? Icons.radio_button_checked : Icons.radio_button_off,
                  color: _btAddress == d.address ? c.accent : c.secondary),
              title: Text(d.name, style: fredoka(16, FontWeight.w600, c.text)),
              subtitle: Text(d.address, style: nunito(12, FontWeight.w500, c.secondary)),
            ),
        const SizedBox(height: 16),
        FilledButton.icon(
          onPressed: _btAddress == null ? null : () => _connectBt(host: false),
          icon: const Icon(Icons.link),
          label: const Text('Connect'),
        ),
      ],
    ];
  }

  List<Widget> _liveView(AppColors c) {
    final hasData = _median >= 0;
    final transportLabel = _transport == _Transport.bluetooth ? 'Bluetooth' : 'Wi-Fi';
    return [
      Text(transportLabel, style: nunito(13, FontWeight.w700, c.secondary)),
      const SizedBox(height: 4),
      Row(children: [
        Icon(_connected ? Icons.check_circle : Icons.sync,
            color: _connected ? Colors.green : c.secondary),
        const SizedBox(width: 8),
        Expanded(child: Text(_statusLabel, style: fredoka(18, FontWeight.w600, c.text))),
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
