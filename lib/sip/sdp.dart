/// Tiny SDP helper — only what the SIP UA needs to negotiate G.711 audio
/// (and optional VP8 video) against dart-pbx. Not a full RFC 4566 parser.
library;

import 'audio/rtp_types.dart';
import 'srtp/srtp.dart';

export 'srtp/srtp.dart' show SrtpKeyMaterial, SrtpSuite;

/// Direction attribute (RFC 4566 §6).
enum SdpDirection { sendrecv, sendonly, recvonly, inactive }

/// Plain RTP profile, also used for best-effort SRTP (`a=crypto` offered
/// on `RTP/AVP`).
const String sdpProfileRtp = 'RTP/AVP';

/// Secure RTP profile (RFC 3711): only SRTP is acceptable.
const String sdpProfileSrtp = 'RTP/SAVP';

/// RTP over QUIC (draft-ietf-avtcore-rtp-over-quic-14, SDP per
/// draft-dawkins-avtcore-sdp-rtp-quic): media in one QUIC connection,
/// which this client always dials (`a=setup:active`, port 9).
const String sdpProfileRoq = 'QUIC/RTP/AVP';

/// The `m=` profile is RTP over QUIC.
bool isRoqProfile(String profile) => profile.startsWith('QUIC/RTP/');

/// WebRTC's profile (RFC 5764, RFC 8843): what a browser sends and takes.
const String sdpProfileWebRtc = 'UDP/TLS/RTP/SAVPF';

/// The `m=` profile is DTLS-SRTP (`UDP/TLS/RTP/SAVP[F]`, `TCP/TLS/...`).
bool isWebRtcProfile(String profile) => profile.contains('/TLS/RTP/');

/// What a RoQ `m=` of ours says: we connect (RFC 4145 `setup`), on a new
/// connection (the first stream) or the same one ([existing]: video), RTCP
/// muxed, and the certificate we present ([fingerprint], RFC 8122), which
/// the PBX pins.
List<String> _roqLines(String? fingerprint, {bool existing = false}) => [
  'a=setup:active',
  existing ? 'a=connection:existing' : 'a=connection:new',
  'a=rtcp-mux',
  if (fingerprint != null) 'a=fingerprint:$fingerprint',
];

/// One SDES `a=crypto` attribute (RFC 4568): tag, suite and inline key.
class SdpCrypto {
  const SdpCrypto({required this.tag, required this.suite, required this.keys});

  final int tag;
  final SrtpSuite suite;
  final SrtpKeyMaterial keys;

  String get attribute =>
      'a=crypto:$tag ${suite.sdpName} inline:${keys.inline}';

  /// Parses `a=crypto:<tag> <suite> inline:<key||salt>[|<lifetime>]`.
  /// `null` for unknown suites, several keys, MKIs or session parameters,
  /// none of which this client supports.
  static SdpCrypto? tryParse(String line) {
    if (!line.startsWith('a=crypto:')) return null;
    final parts = line
        .substring('a=crypto:'.length)
        .trim()
        .split(RegExp(r'\s+'));
    if (parts.length != 3) return null;
    final tag = int.tryParse(parts[0]);
    final suite = SrtpSuite.fromSdpName(parts[1]);
    if (tag == null || suite == null || !parts[2].startsWith('inline:')) {
      return null;
    }
    final fields = parts[2].substring('inline:'.length).split('|');
    // key||salt [| lifetime] — an MKI field ("1:4") is not supported.
    if (fields.length > 2 || (fields.length == 2 && fields[1].contains(':'))) {
      return null;
    }
    final keys = SrtpKeyMaterial.fromInline(fields[0]);
    if (keys == null) return null;
    return SdpCrypto(tag: tag, suite: suite, keys: keys);
  }
}

class SdpAudio {
  const SdpAudio({
    required this.host,
    required this.port,
    required this.codec,
    this.rtcpPort,
    this.direction = SdpDirection.sendrecv,
    this.telephoneEventPt,
    this.telephoneEventRange,
    this.profile = sdpProfileRtp,
    this.crypto = const [],
    this.fingerprint,
  });

  /// Connection address from `c=`.
  final String host;

  /// RTP port from `m=audio <port>`.
  final int port;

  /// Negotiated G.711 variant.
  final G711Variant codec;

  /// Explicit RTCP port from `a=rtcp:<port>`. Null means RFC 3550 default
  /// (`port + 1`).
  final int? rtcpPort;

  /// Direction (`a=sendrecv` etc.). Defaults to `sendrecv` when absent.
  final SdpDirection direction;

  /// Payload type for `telephone-event` if the peer offered RFC 4733 DTMF.
  final int? telephoneEventPt;

  /// `a=fmtp:<pt> <range>` value paired with [telephoneEventPt] (e.g.
  /// `0-15` or `0-16`). Null when no fmtp line was present.
  final String? telephoneEventRange;

  /// Transport profile from `m=audio`: [sdpProfileRtp] or [sdpProfileSrtp].
  final String profile;

  /// Supported `a=crypto` attributes, in the peer's preference order.
  final List<SdpCrypto> crypto;

  /// `a=fingerprint` (RFC 8122): with [sdpProfileRoq], the certificate of
  /// the QUIC server at [host]:[port].
  final String? fingerprint;

  /// Effective RTCP port (explicit if signalled, otherwise port + 1).
  int get effectiveRtcpPort => rtcpPort ?? (port + 1);

  RtpEndpoint toEndpoint() => RtpEndpoint(
    host: host,
    port: port,
    codec: codec,
    rtcpPort: effectiveRtcpPort,
    telephoneEventPt: telephoneEventPt,
    roq: isRoqProfile(profile),
    roqFingerprint: fingerprint,
  );
}

/// Build a minimal SDP offer/answer for a G.711 audio session.
///
/// Also advertises RFC 4733 `telephone-event` (DTMF) on PT 101 by default.
/// [crypto] adds SDES `a=crypto` lines; [secure] uses `RTP/SAVP` (SRTP
/// required) instead of `RTP/AVP` (SRTP optional). [roq] offers RTP over
/// QUIC ([sdpProfileRoq]) instead: port 9 (we dial), no RTCP port, no
/// keys (QUIC encrypts).
///
/// [sessionId] / [sessionVersion] should be supplied (and version
/// monotonically incremented) for re-INVITEs in the same dialog so the
/// peer can tell descriptions apart per RFC 4566 §5.2 / RFC 3264 §8.
String buildG711Offer({
  required String username,
  required String localHost,
  required int localPort,
  G711Variant preferred = G711Variant.pcmu,
  G711Variant? second = G711Variant.pcma,
  int? rtcpPort,
  int? telephoneEventPt = 101,
  String telephoneEventRange = '0-15',
  SdpDirection direction = SdpDirection.sendrecv,
  int? sessionId,
  int? sessionVersion,
  List<SdpCrypto> crypto = const [],
  bool secure = false,
  bool roq = false,
  String? roqFingerprint,
}) {
  final sid = sessionId ?? DateTime.now().millisecondsSinceEpoch ~/ 1000;
  final ver = sessionVersion ?? sid;
  final pts = <G711Variant>[
    preferred,
    if (second != null && second != preferred) second,
  ];
  final ptNumbers = pts.map((v) => v.payloadType).toList();
  if (telephoneEventPt != null) ptNumbers.add(telephoneEventPt);
  final ptList = ptNumbers.join(' ');

  final lines = <String>[
    'v=0',
    'o=$username $sid $ver IN IP4 $localHost',
    's=flutter_sip_ua',
    'c=IN IP4 $localHost',
    't=0 0',
    'm=audio ${roq ? 9 : localPort} '
        '${roq
            ? sdpProfileRoq
            : secure
            ? sdpProfileSrtp
            : sdpProfileRtp} '
        '$ptList',
    for (final v in pts) 'a=rtpmap:${v.payloadType} ${v.rtpmap}/8000',
    if (telephoneEventPt != null) ...[
      'a=rtpmap:$telephoneEventPt telephone-event/8000',
      'a=fmtp:$telephoneEventPt $telephoneEventRange',
    ],
    if (roq)
      ..._roqLines(roqFingerprint)
    else ...[
      if (rtcpPort != null) 'a=rtcp:$rtcpPort',
      for (final c in crypto) c.attribute,
    ],
    'a=ptime:20',
    'a=${_directionToken(direction)}',
  ];
  return '${lines.join('\r\n')}\r\n';
}

/// Build an SDP **answer** for a G.711 audio offer, per RFC 3264 §6.
///
/// Unlike [buildG711Offer], the resulting `m=audio` line lists *only* the
/// codec we agreed to use plus (optionally) the peer's telephone-event
/// payload type — not a fresh full menu. That matters for peers that
/// pick the first PT from our answer instead of intersecting again.
///
/// The profile mirrors the offer's (RFC 3264 §6). [crypto] is the chosen
/// `a=crypto` (same tag and suite as the offered one, our own key).
String buildG711Answer({
  required String username,
  required String localHost,
  required int localPort,
  required SdpAudio remoteOffer,
  int? rtcpPort,
  SdpDirection direction = SdpDirection.sendrecv,
  int? sessionId,
  int? sessionVersion,
  SdpCrypto? crypto,
  String? roqFingerprint,
}) {
  final sid = sessionId ?? DateTime.now().millisecondsSinceEpoch ~/ 1000;
  final ver = sessionVersion ?? sid;
  final codec = remoteOffer.codec;
  final dtmfPt = remoteOffer.telephoneEventPt;
  final dtmfRange = remoteOffer.telephoneEventRange ?? '0-15';
  final ptNumbers = <int>[codec.payloadType, if (dtmfPt != null) dtmfPt];
  final roq = isRoqProfile(remoteOffer.profile);

  final lines = <String>[
    'v=0',
    'o=$username $sid $ver IN IP4 $localHost',
    's=flutter_sip_ua',
    'c=IN IP4 $localHost',
    't=0 0',
    'm=audio ${roq ? 9 : localPort} ${remoteOffer.profile} '
        '${ptNumbers.join(' ')}',
    'a=rtpmap:${codec.payloadType} ${codec.rtpmap}/8000',
    if (dtmfPt != null) ...[
      'a=rtpmap:$dtmfPt telephone-event/8000',
      'a=fmtp:$dtmfPt $dtmfRange',
    ],
    if (roq)
      ..._roqLines(roqFingerprint)
    else ...[
      if (rtcpPort != null) 'a=rtcp:$rtcpPort',
      ?crypto?.attribute,
    ],
    'a=ptime:20',
    'a=${_directionToken(direction)}',
  ];
  return '${lines.join('\r\n')}\r\n';
}

String _directionToken(SdpDirection d) {
  switch (d) {
    case SdpDirection.sendrecv:
      return 'sendrecv';
    case SdpDirection.sendonly:
      return 'sendonly';
    case SdpDirection.recvonly:
      return 'recvonly';
    case SdpDirection.inactive:
      return 'inactive';
  }
}

/// Parse the remote audio endpoint from an SDP body. Returns null if the
/// body has no audio media line we can use.
SdpAudio? parseSdpAudio(String sdp) {
  if (sdp.trim().isEmpty) return null;
  String? sessionConn;
  String? mediaConn;
  String? mLine;
  int? rtcpPort;
  SdpDirection? direction;
  int? telephoneEventPt;
  // fmtp parameters keyed by payload type (e.g. {101: '0-16'}).
  final fmtpByPt = <int, String>{};
  final crypto = <SdpCrypto>[];
  String? fingerprint;
  var inSession = true;
  // Track which payload types appear in m= and any rtpmap entries so we
  // can pick PCMU (0) or PCMA (8) deterministically.
  final ptInMedia = <int>[];
  final rtpmapNames = <int, String>{};

  var inAudio = false;
  for (final raw in sdp.split('\n')) {
    final line = raw.trim();
    if (line.isEmpty) continue;
    if (line.startsWith('c=') && !inAudio) {
      sessionConn = line;
    } else if (line.startsWith('m=')) {
      inSession = false;
      inAudio = line.startsWith('m=audio');
      if (inAudio) {
        mLine = line;
        // m=audio <port> RTP/AVP <pt> <pt> ...
        final parts = line.split(RegExp(r'\s+'));
        for (var i = 3; i < parts.length; i++) {
          final pt = int.tryParse(parts[i]);
          if (pt != null) ptInMedia.add(pt);
        }
      }
    } else if (inAudio && line.startsWith('c=')) {
      mediaConn = line;
    } else if (inAudio && line.startsWith('a=rtpmap:')) {
      // a=rtpmap:<pt> <name>/<rate>[/channels]
      final rest = line.substring('a=rtpmap:'.length);
      final sp = rest.indexOf(' ');
      if (sp > 0) {
        final pt = int.tryParse(rest.substring(0, sp));
        if (pt != null) {
          final name = rest.substring(sp + 1).split('/').first.toUpperCase();
          rtpmapNames[pt] = name;
          if (name == 'TELEPHONE-EVENT') telephoneEventPt = pt;
        }
      }
    } else if (inAudio && line.startsWith('a=crypto:')) {
      final c = SdpCrypto.tryParse(line);
      if (c != null) crypto.add(c);
    } else if (line.startsWith('a=fingerprint:') && (inAudio || inSession)) {
      // Media-level wins over session-level (RFC 8122 §5).
      if (inAudio || fingerprint == null) {
        fingerprint = line.substring('a=fingerprint:'.length).trim();
      }
    } else if (inAudio && line.startsWith('a=rtcp:')) {
      // a=rtcp:<port> [<nettype> <addrtype> <addr>]
      final rest = line.substring('a=rtcp:'.length).trim();
      final tok = rest.split(RegExp(r'\s+')).first;
      rtcpPort = int.tryParse(tok);
    } else if (inAudio && line.startsWith('a=fmtp:')) {
      // a=fmtp:<pt> <params>
      final rest = line.substring('a=fmtp:'.length);
      final sp = rest.indexOf(' ');
      if (sp > 0) {
        final pt = int.tryParse(rest.substring(0, sp));
        if (pt != null) fmtpByPt[pt] = rest.substring(sp + 1).trim();
      }
    } else if (inAudio) {
      switch (line) {
        case 'a=sendrecv':
          direction = SdpDirection.sendrecv;
          break;
        case 'a=sendonly':
          direction = SdpDirection.sendonly;
          break;
        case 'a=recvonly':
          direction = SdpDirection.recvonly;
          break;
        case 'a=inactive':
          direction = SdpDirection.inactive;
          break;
      }
    }
  }

  if (mLine == null) return null;
  final mParts = mLine.split(RegExp(r'\s+'));
  if (mParts.length < 4) return null;
  final port = int.tryParse(mParts[1]);
  if (port == null || port == 0) return null;

  final connLine = mediaConn ?? sessionConn;
  if (connLine == null) return null;
  // c=IN IP4 <host>
  final cParts = connLine.split(RegExp(r'\s+'));
  if (cParts.length < 3) return null;
  final host = cParts[2];

  // Pick first PT we know about (prefer PCMU then PCMA).
  G711Variant? chosen;
  for (final pt in ptInMedia) {
    final variant = G711Variant.fromPayloadType(pt);
    if (variant != null) {
      chosen = variant;
      break;
    }
  }
  // Fall back to rtpmap-by-name if the static PTs weren't 0/8.
  if (chosen == null) {
    for (final entry in rtpmapNames.entries) {
      if (entry.value == 'PCMU') {
        chosen = G711Variant.pcmu;
        break;
      }
      if (entry.value == 'PCMA') {
        chosen = G711Variant.pcma;
        break;
      }
    }
  }
  if (chosen == null) return null;

  return SdpAudio(
    host: host,
    port: port,
    codec: chosen,
    rtcpPort: rtcpPort,
    direction: direction ?? SdpDirection.sendrecv,
    telephoneEventPt: telephoneEventPt,
    telephoneEventRange: telephoneEventPt == null
        ? null
        : fmtpByPt[telephoneEventPt],
    profile: mParts[2],
    crypto: crypto,
    fingerprint: fingerprint,
  );
}

// ---------------------------------------------------------------------------
// Video (VP8 over RTP, RFC 7741)
// ---------------------------------------------------------------------------

/// Video codecs we understand for SDP negotiation.
enum SdpVideoCodec {
  vp8('VP8', 90000),
  vp9('VP9', 90000),
  h264('H264', 90000);

  const SdpVideoCodec(this.rtpmap, this.clockRate);
  final String rtpmap;
  final int clockRate;
}

class SdpVideo {
  const SdpVideo({
    required this.host,
    required this.port,
    required this.payloadType,
    required this.codec,
    this.rtcpPort,
    this.direction = SdpDirection.sendrecv,
    this.profile = sdpProfileRtp,
    this.index = 1,
  });

  final String host;
  final int port;

  /// Transport profile from `m=video`.
  final String profile;

  /// Position of the `m=video` line: its RoQ flow identifier.
  final int index;

  /// Dynamic RTP payload type (96..127) negotiated for this codec.
  final int payloadType;

  final SdpVideoCodec codec;
  final int? rtcpPort;
  final SdpDirection direction;

  int get effectiveRtcpPort => rtcpPort ?? (port + 1);
}

/// Bundle returned by [parseSdp] — either or both media sections may be null.
class SdpOffer {
  const SdpOffer({this.audio, this.video});
  final SdpAudio? audio;
  final SdpVideo? video;
}

/// Build an audio+video SDP offer/answer. Audio uses the same defaults as
/// [buildG711Offer]; video advertises VP8 on PT 96 by default.
String buildAvOffer({
  required String username,
  required String localHost,
  required int audioPort,
  int? videoPort,
  G711Variant audioPreferred = G711Variant.pcmu,
  G711Variant? audioSecond = G711Variant.pcma,
  int? audioRtcpPort,
  int? telephoneEventPt = 101,
  String telephoneEventRange = '0-15',
  int videoPayloadType = 96,
  SdpVideoCodec videoCodec = SdpVideoCodec.vp8,
  int? videoRtcpPort,
  SdpDirection direction = SdpDirection.sendrecv,
  int? sessionId,
  int? sessionVersion,
  List<SdpCrypto> audioCrypto = const [],
  bool audioSecure = false,
  bool roq = false,
  String? roqFingerprint,
}) {
  final sid = sessionId ?? DateTime.now().millisecondsSinceEpoch ~/ 1000;
  final ver = sessionVersion ?? sid;
  final audioPts = <G711Variant>[
    audioPreferred,
    if (audioSecond != null && audioSecond != audioPreferred) audioSecond,
  ];
  final audioPtNumbers = audioPts.map((v) => v.payloadType).toList();
  if (telephoneEventPt != null) audioPtNumbers.add(telephoneEventPt);

  final lines = <String>[
    'v=0',
    'o=$username $sid $ver IN IP4 $localHost',
    's=flutter_sip_ua',
    'c=IN IP4 $localHost',
    't=0 0',
    'm=audio ${roq ? 9 : audioPort} '
        '${roq
            ? sdpProfileRoq
            : audioSecure
            ? sdpProfileSrtp
            : sdpProfileRtp} '
        '${audioPtNumbers.join(' ')}',
    for (final v in audioPts) 'a=rtpmap:${v.payloadType} ${v.rtpmap}/8000',
    if (telephoneEventPt != null) ...[
      'a=rtpmap:$telephoneEventPt telephone-event/8000',
      'a=fmtp:$telephoneEventPt $telephoneEventRange',
    ],
    if (roq)
      ..._roqLines(roqFingerprint)
    else ...[
      if (audioRtcpPort != null) 'a=rtcp:$audioRtcpPort',
      for (final c in audioCrypto) c.attribute,
    ],
    'a=ptime:20',
    'a=${_directionToken(direction)}',
    if (videoPort != null) ...[
      // RoQ video rides the audio's connection, as flow 1.
      'm=video ${roq ? 9 : videoPort} ${roq ? sdpProfileRoq : sdpProfileRtp} '
          '$videoPayloadType',
      'a=rtpmap:$videoPayloadType ${videoCodec.rtpmap}/${videoCodec.clockRate}',
      if (roq)
        ..._roqLines(roqFingerprint, existing: true)
      else if (videoRtcpPort != null)
        'a=rtcp:$videoRtcpPort',
      'a=${_directionToken(direction)}',
    ],
  ];
  return '${lines.join('\r\n')}\r\n';
}

/// Parse a full SDP body into its audio + optional video section. Reuses
/// [parseSdpAudio] internally for the audio half so all the existing code
/// paths keep working.
SdpOffer parseSdp(String sdp) {
  final audio = parseSdpAudio(sdp);
  final video = _parseSdpVideo(sdp);
  return SdpOffer(audio: audio, video: video);
}

SdpVideo? _parseSdpVideo(String sdp) {
  if (sdp.trim().isEmpty) return null;
  String? sessionConn;
  String? mediaConn;
  String? mLine;
  int? rtcpPort;
  SdpDirection? direction;
  final ptInMedia = <int>[];
  final rtpmapNames = <int, String>{};
  var mIndex = -1;
  var videoIndex = 1;

  var inVideo = false;
  for (final raw in sdp.split('\n')) {
    final line = raw.trim();
    if (line.isEmpty) continue;
    if (line.startsWith('c=') && !inVideo && sessionConn == null) {
      sessionConn = line;
    } else if (line.startsWith('m=')) {
      mIndex++;
      inVideo = line.startsWith('m=video') && mLine == null;
      if (inVideo) {
        videoIndex = mIndex;
        mLine = line;
        final parts = line.split(RegExp(r'\s+'));
        for (var i = 3; i < parts.length; i++) {
          final pt = int.tryParse(parts[i]);
          if (pt != null) ptInMedia.add(pt);
        }
      }
    } else if (inVideo && line.startsWith('c=')) {
      mediaConn = line;
    } else if (inVideo && line.startsWith('a=rtpmap:')) {
      final rest = line.substring('a=rtpmap:'.length);
      final sp = rest.indexOf(' ');
      if (sp > 0) {
        final pt = int.tryParse(rest.substring(0, sp));
        if (pt != null) {
          rtpmapNames[pt] = rest
              .substring(sp + 1)
              .split('/')
              .first
              .toUpperCase();
        }
      }
    } else if (inVideo && line.startsWith('a=rtcp:')) {
      final rest = line.substring('a=rtcp:'.length).trim();
      rtcpPort = int.tryParse(rest.split(RegExp(r'\s+')).first);
    } else if (inVideo) {
      switch (line) {
        case 'a=sendrecv':
          direction = SdpDirection.sendrecv;
          break;
        case 'a=sendonly':
          direction = SdpDirection.sendonly;
          break;
        case 'a=recvonly':
          direction = SdpDirection.recvonly;
          break;
        case 'a=inactive':
          direction = SdpDirection.inactive;
          break;
      }
    }
  }

  if (mLine == null) return null;
  final mParts = mLine.split(RegExp(r'\s+'));
  if (mParts.length < 4) return null;
  final port = int.tryParse(mParts[1]);
  if (port == null || port == 0) return null;

  final connLine = mediaConn ?? sessionConn;
  if (connLine == null) return null;
  final cParts = connLine.split(RegExp(r'\s+'));
  if (cParts.length < 3) return null;
  final host = cParts[2];

  // Pick the first PT whose rtpmap names a codec we recognise.
  int? chosenPt;
  SdpVideoCodec? chosenCodec;
  for (final pt in ptInMedia) {
    final name = rtpmapNames[pt];
    if (name == null) continue;
    for (final codec in SdpVideoCodec.values) {
      if (codec.rtpmap == name) {
        chosenPt = pt;
        chosenCodec = codec;
        break;
      }
    }
    if (chosenCodec != null) break;
  }
  if (chosenPt == null || chosenCodec == null) return null;

  return SdpVideo(
    host: host,
    port: port,
    payloadType: chosenPt,
    codec: chosenCodec,
    rtcpPort: rtcpPort,
    direction: direction ?? SdpDirection.sendrecv,
    profile: mParts[2],
    index: videoIndex,
  );
}
