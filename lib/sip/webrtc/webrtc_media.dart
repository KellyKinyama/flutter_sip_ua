/// Platform facade for [WebRtcMedia]: the browser's `RTCPeerConnection`
/// on web; on native targets (which carry media in `MediaSession`) a
/// stub that throws.
library;

export 'ice_server.dart';
export 'webrtc_media_web.dart' if (dart.library.io) 'webrtc_media_stub.dart';
