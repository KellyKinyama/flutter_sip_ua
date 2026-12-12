/// A STUN or TURN server for a browser's WebRTC media ([SipAccount
/// .iceServers]), as in `RTCIceServer`. For TURN with time-limited
/// (TURN REST) credentials, [username] is `<expiry>:<user>` and
/// [credential] the HMAC the server's shared secret gives it.
class IceServer {
  const IceServer({required this.urls, this.username, this.credential});

  /// e.g. `stun:pbx.example.com:3478`, `turn:pbx.example.com:3478?transport=tcp`,
  /// `turns:pbx.example.com:5349`.
  final List<String> urls;
  final String? username;
  final String? credential;
}
