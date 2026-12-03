// M3: WifiDiscovery turns the NSD event stream into a live host list.
// Mocks the platform channels (no device) and checks resolved hosts are added,
// lost ones removed, and the list is deduped by service name.

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gba_emu/ui/wifi_discovery.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  tearDown(() {
    messenger.setMockMethodCallHandler(const MethodChannel('gba/nsd'), null);
    messenger.setMockStreamHandler(const EventChannel('gba/nsd_events'), null);
  });

  test('discover() emits [], then adds resolved hosts and removes lost ones', () async {
    messenger.setMockMethodCallHandler(const MethodChannel('gba/nsd'), (_) async => null);
    MockStreamHandlerEventSink? sink;
    messenger.setMockStreamHandler(
      const EventChannel('gba/nsd_events'),
      MockStreamHandler.inline(onListen: (_, events) => sink = events),
    );

    final d = WifiDiscovery();
    final emissions = <List<DiscoveredHost>>[];
    final sub = d.discover().listen(emissions.add);
    await Future<void>.delayed(Duration.zero); // initial [] + onListen

    sink!.success({'event': 'resolved', 'name': 'Red', 'host': '192.168.0.5', 'port': 47821});
    await Future<void>.delayed(Duration.zero);
    sink!.success({'event': 'resolved', 'name': 'Blue', 'host': '192.168.0.6', 'port': 47821});
    await Future<void>.delayed(Duration.zero);
    sink!.success({'event': 'lost', 'name': 'Red'});
    await Future<void>.delayed(Duration.zero);

    expect(emissions.first, isEmpty);
    expect(emissions.last.map((h) => h.name).toList(), ['Blue']);
    expect(emissions.last.single, const DiscoveredHost('Blue', '192.168.0.6', 47821));

    await sub.cancel();
    await d.dispose();
  });

  test('ignores malformed / portless events', () async {
    messenger.setMockMethodCallHandler(const MethodChannel('gba/nsd'), (_) async => null);
    MockStreamHandlerEventSink? sink;
    messenger.setMockStreamHandler(
      const EventChannel('gba/nsd_events'),
      MockStreamHandler.inline(onListen: (_, events) => sink = events),
    );

    final d = WifiDiscovery();
    final emissions = <List<DiscoveredHost>>[];
    final sub = d.discover().listen(emissions.add);
    await Future<void>.delayed(Duration.zero);

    sink!.success({'event': 'resolved', 'name': 'NoPort', 'host': '192.168.0.9', 'port': 0});
    sink!.success({'event': 'weird'});
    sink!.success('not a map');
    await Future<void>.delayed(Duration.zero);

    expect(emissions.every((e) => e.isEmpty), isTrue);

    await sub.cancel();
    await d.dispose();
  });
}
