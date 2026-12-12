/// A call's media in the browser: its own `RTCPeerConnection` (ICE,
/// DTLS-SRTP, Opus/G.711, echo cancellation), the microphone, and the
/// far end's audio played out. The SIP layer carries its SDP whole: one
/// offer or answer with the candidates gathered (no trickle), as a SIP
/// peer expects.
library;

import 'dart:async';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import 'package:web/web.dart' as web;

import 'ice_server.dart';

class WebRtcMedia {
  WebRtcMedia({
    List<IceServer> iceServers = const [],
    this.gatherTimeout = const Duration(seconds: 3),
  }) : _pc = web.RTCPeerConnection(
         web.RTCConfiguration(
           iceServers: [
             for (final s in iceServers)
               s.username == null
                   ? web.RTCIceServer(urls: _urls(s))
                   : web.RTCIceServer(
                       urls: _urls(s),
                       username: s.username!,
                       credential: s.credential ?? '',
                     ),
           ].toJS,
         ),
       ) {
    _pc.addEventListener(
      'track',
      ((web.RTCTrackEvent e) {
        final streams = e.streams.toDart;
        final stream = streams.isNotEmpty
            ? streams.first
            : web.MediaStream([e.track].toJS);
        final audio = _audio ??= web.HTMLAudioElement()..autoplay = true;
        audio.srcObject = stream;
        unawaited(audio.play().toDart.then((_) {}, onError: (_) {}));
      }).toJS,
    );
  }

  static JSAny _urls(IceServer s) => [for (final u in s.urls) u.toJS].toJS;

  /// How long an offer or answer waits for ICE candidates before it goes
  /// with those gathered so far.
  final Duration gatherTimeout;

  final web.RTCPeerConnection _pc;
  web.MediaStream? _mic;
  web.RTCRtpSender? _sender;
  web.HTMLAudioElement? _audio;
  bool _muted = false;

  /// The underlying connection (tests, statistics).
  web.RTCPeerConnection get peerConnection => _pc;

  /// Our offer, with the microphone; the answer goes to [setAnswer].
  Future<String> createOffer() async {
    await _ensureMic();
    await _pc.setLocalDescription().toDart;
    await _gathered();
    return _pc.localDescription!.sdp;
  }

  /// Applies the far end's answer to our offer.
  Future<void> setAnswer(String sdp) => _pc
      .setRemoteDescription(
        web.RTCSessionDescriptionInit(type: 'answer', sdp: sdp),
      )
      .toDart;

  /// Our answer to [offer] (the first, or a re-offer).
  Future<String> answer(String offer) async {
    await _ensureMic();
    await _pc
        .setRemoteDescription(
          web.RTCSessionDescriptionInit(type: 'offer', sdp: offer),
        )
        .toDart;
    await _pc.setLocalDescription().toDart;
    await _gathered();
    return _pc.localDescription!.sdp;
  }

  /// The SDP in effect on our side (re-sent unchanged in refreshes).
  String? get localSdp => _pc.localDescription?.sdp;

  /// Silence the microphone (the track keeps sending silence).
  bool get muted => _muted;
  set muted(bool value) {
    _muted = value;
    for (final t in _mic?.getAudioTracks().toDart ?? <web.MediaStreamTrack>[]) {
      t.enabled = !value;
    }
  }

  /// `new`, `connecting`, `connected`, `disconnected`, `failed`, `closed`.
  String get connectionState => _pc.connectionState;

  /// An RFC 4733 digit, as the browser sends it (telephone-event).
  Future<void> sendDtmf(
    String digit, {
    Duration duration = const Duration(milliseconds: 200),
  }) async {
    _sender?.dtmf?.insertDTMF(digit, duration.inMilliseconds);
  }

  /// Audio counters: `packetsSent`, `packetsReceived`, `packetsLost`,
  /// `totalAudioEnergy` (of what is played), `codec`, `connectionState`.
  Future<Map<String, Object?>> stats() async {
    final report = await _pc.getStats().toDart;
    final byId = <String, JSObject>{};
    report.callMethod(
      'forEach'.toJS,
      ((JSObject value, JSString key) {
        byId[key.toDart] = value;
      }).toJS,
    );
    String? str(JSObject o, String k) => (o[k] as JSString?)?.toDart;
    num? number(JSObject o, String k) => (o[k] as JSNumber?)?.toDartDouble;
    final out = <String, Object?>{'connectionState': _pc.connectionState};
    for (final s in byId.values) {
      if (str(s, 'kind') != 'audio') continue;
      switch (str(s, 'type')) {
        case 'inbound-rtp':
          out['packetsReceived'] = number(s, 'packetsReceived')?.toInt();
          out['packetsLost'] = number(s, 'packetsLost')?.toInt();
          out['totalAudioEnergy'] = number(s, 'totalAudioEnergy');
          final codec = byId[str(s, 'codecId')];
          if (codec != null) out['codec'] = str(codec, 'mimeType');
        case 'outbound-rtp':
          out['packetsSent'] = number(s, 'packetsSent')?.toInt();
      }
    }
    for (final s in byId.values) {
      if (str(s, 'type') == 'transport') {
        out['dtlsState'] = str(s, 'dtlsState');
        out['iceState'] = str(s, 'iceState');
      }
    }
    out['iceConnectionState'] = _pc.iceConnectionState;
    return out;
  }

  Future<void> close() async {
    for (final t in _mic?.getTracks().toDart ?? <web.MediaStreamTrack>[]) {
      t.stop();
    }
    _mic = null;
    _audio
      ?..pause()
      ..srcObject = null;
    _pc.close();
  }

  Future<void> _ensureMic() async {
    if (_mic != null) return;
    final stream = await web.window.navigator.mediaDevices
        .getUserMedia(web.MediaStreamConstraints(audio: true.toJS))
        .toDart;
    _mic = stream;
    for (final t in stream.getAudioTracks().toDart) {
      t.enabled = !_muted;
      _sender = _pc.addTrack(t, stream);
    }
  }

  Future<void> _gathered() async {
    if (_pc.iceGatheringState == 'complete') return;
    final done = Completer<void>();
    final listener = ((web.Event _) {
      if (_pc.iceGatheringState == 'complete' && !done.isCompleted) {
        done.complete();
      }
    }).toJS;
    _pc.addEventListener('icegatheringstatechange', listener);
    try {
      await done.future.timeout(gatherTimeout, onTimeout: () {});
    } finally {
      _pc.removeEventListener('icegatheringstatechange', listener);
    }
  }
}
