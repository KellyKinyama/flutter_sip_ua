/// No-op stub for [VideoSession] used on platforms without `dart:io`
/// (e.g. web). Constructing it throws [UnsupportedError].
library;

import 'dart:typed_data';

import 'video_codec.dart';
import 'video_types.dart';

export 'video_types.dart';

class VideoSession {
  VideoSession({
    VideoEncoder? encoder,
    VideoDecoder? decoder,
    String? cname,
    int maxPayloadSize = 1200,
  }) {
    throw UnsupportedError(
      'VideoSession (UDP RTP) is not supported on this platform. '
      'Video is only available on native targets with dart:io.',
    );
  }

  int get localPort => 0;
  int get localRtcpPort => 0;

  Future<int> bindLocalPort({String bindAddress = '0.0.0.0'}) async => 0;
  Future<void> start(VideoEndpoint remote) async {}

  void useRoq(
    bool Function(Uint8List packet) send, {
    int? Function()? sendRate,
    Duration adaptEvery = const Duration(seconds: 1),
  }) {}

  int? get targetBitrate => null;

  void receiveRoq(Uint8List packet) {}

  Stream<YuvFrame> get incomingFrames => const Stream.empty();

  Stream<Uint8List> get incomingEncoded => const Stream.empty();

  void pushFrame(
    YuvFrame frame, {
    bool forceKeyframe = false,
    int tsIncrement90k = 3000,
  }) {}

  void pushEncoded(Uint8List frame, {int tsIncrement90k = 3000}) {}
  Future<void> stop() async {}
}
