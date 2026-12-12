import 'dart:typed_data';

import 'package:flutter_sip_ua/sip/video/video_codec.dart';
import 'package:flutter_sip_ua/sip/video/video_session.dart';
import 'package:flutter_test/flutter_test.dart';

/// An encoder that records the bitrate it is asked for.
final class _Adaptive extends PassthroughVideoCodec
    implements RateAdaptiveEncoder {
  final asked = <int>[];

  @override
  set targetBitrate(int bitsPerSecond) => asked.add(bitsPerSecond);
}

void main() {
  test('on RoQ, a rate-adaptive encoder follows the connection rate', () async {
    final encoder = _Adaptive();
    final video = VideoSession(encoder: encoder);
    var rate = 2000000;
    video.useRoq(
      (Uint8List _) => true,
      sendRate: () => rate,
      adaptEvery: const Duration(milliseconds: 20),
    );
    await Future<void>.delayed(const Duration(milliseconds: 70));
    expect(encoder.asked.first, 2000000 * 8 ~/ 10 - 100000);

    // Congestion: the rate falls, the encoder is told once, with a floor.
    rate = 100000;
    await Future<void>.delayed(const Duration(milliseconds: 70));
    expect(encoder.asked.last, VideoSession.minVideoBps);
    expect(
      encoder.asked.where((b) => b == VideoSession.minVideoBps),
      hasLength(1),
    );
    expect(video.targetBitrate, VideoSession.minVideoBps);
    await video.stop();
  });
}
