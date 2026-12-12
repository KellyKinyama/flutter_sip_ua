/// [WebRtcMedia] on native targets: unused there (media is
/// `MediaSession`'s RTP), so constructing it throws.
library;

import 'ice_server.dart';

class WebRtcMedia {
  WebRtcMedia({
    List<IceServer> iceServers = const [],
    Duration gatherTimeout = const Duration(seconds: 3),
  }) {
    throw UnsupportedError('WebRtcMedia is the web build\'s media');
  }

  Future<String> createOffer() async => '';
  Future<void> setAnswer(String sdp) async {}
  Future<String> answer(String offer) async => '';
  String? get localSdp => null;
  bool muted = false;
  String get connectionState => 'closed';
  Future<void> sendDtmf(
    String digit, {
    Duration duration = const Duration(milliseconds: 200),
  }) async {}
  Future<Map<String, Object?>> stats() async => const {};
  Future<void> close() async {}
}
