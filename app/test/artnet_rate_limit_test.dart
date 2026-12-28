import 'dart:io';

import 'package:dmx_controller/core/artnet/artnet_service.dart';
import 'package:dmx_controller/models/artnet_settings.dart';
import 'package:dmx_controller/models/universe_config.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('frames are capped per universe, identical ones skipped, the newest state always lands', () async {
    final receiver = await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);
    final frames = <List<int>>[];
    receiver.listen((e) {
      if (e != RawSocketEvent.read) return;
      final d = receiver.receive();
      if (d != null) frames.add(d.data.sublist(18, 18 + 4));
    });
    final service = ArtNetService();
    await service.connect(ArtNetSettings(host: '127.0.0.1', port: receiver.port));
    const u = UniverseConfig(id: 'u1', name: 'U1', net: 0, subNet: 0, universe: 0);

    // 40 changes in ~200 ms: far fewer frames go out, the last value wins.
    for (var i = 1; i <= 40; i++) {
      service.setChannel(u, 0, i);
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    await Future<void>.delayed(const Duration(milliseconds: 150));
    expect(frames.length, lessThanOrEqualTo(8));
    expect(frames.last[0], 40);

    // Nothing changed: nothing more is sent (until the keep-alive).
    final before = frames.length;
    service.setChannel(u, 0, 40);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(frames.length, before);

    // A blackout right after a frame still goes out within one slot.
    service.setChannel(u, 0, 99);
    service.blackoutUniverse(u);
    await Future<void>.delayed(const Duration(milliseconds: 80));
    expect(frames.last[0], 0);

    await service.disconnect();
    receiver.close();
  });
}
