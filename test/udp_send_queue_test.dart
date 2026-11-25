import 'dart:async';
import 'dart:io';

import 'package:flutter_sip_ua/sip/audio/udp_send_queue.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('a back-to-back burst arrives complete and in order', () async {
    final rx = await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);
    final tx = await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(rx.close);
    addTearDown(tx.close);
    final queue = UdpSendQueue(tx, maxQueued: 100);
    tx.listen((e) {
      if (e == RawSocketEvent.write) queue.flush();
    });
    final got = <int>[];
    final done = Completer<void>();
    rx.listen((e) {
      final d = e == RawSocketEvent.read ? rx.receive() : null;
      if (d == null) return;
      got.add(d.data.first);
      if (got.length == 50 && !done.isCompleted) done.complete();
    });

    for (var i = 0; i < 50; i++) {
      queue.send(
        List<int>.filled(172, i),
        InternetAddress.loopbackIPv4,
        rx.port,
      );
    }

    await done.future.timeout(
      const Duration(seconds: 3),
      onTimeout: () => fail('received ${got.length} of 50'),
    );
    expect(got, List<int>.generate(50, (i) => i));
    expect(queue.dropped, 0);
  });
}
