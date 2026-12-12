/// Pure-Dart SIP user agent.
///
/// Implements the subset of RFC 3261 needed to interoperate with the
/// dart-pbx server (see ../../../../lib/handlers/requests_handlers.dart):
///
///   * Transports: WebSocket (ws/wss) **and** UDP (RFC 3261 §18.1).
///     Selected automatically from the account's `serverUri` scheme.
///   * REGISTER with MD5 / qop=auth digest, expires negotiation, refresh.
///   * OPTIONS keep-alive (and answering inbound OPTIONS qualifies).
///   * MESSAGE (out-of-dialog).
///   * INVITE / 200 OK / ACK / BYE / CANCEL with a real G.711/RTP media
///     session (mic capture + μ-law/A-law encode + RTP send via the
///     pure-Dart packetizer under `audio/`).
///   * RFC 4028 Session Timers: Session-Expires / Min-SE negotiation,
///     re-INVITE refresh at half-interval (when refresher = uac),
///     hard-timeout BYE when refresher = uas and no refresh arrives,
///     422 Session Interval Too Small handling.
library;

import 'dart:async';
import 'dart:math';

import 'package:uuid/uuid.dart';

import 'audio/audio_sink.dart';
import 'audio/media_session_platform.dart';
import 'digest.dart';
import 'is_web.dart' if (dart.library.io) 'is_web_io.dart';
import 'sdp.dart';
import 'sip_file_logger.dart';
import 'sip_message.dart';
import 'srtp/srtp.dart' show SrtpSession;
import 'transport.dart';
import 'video/video_codec.dart';
import 'video/video_session_platform.dart';
import 'webrtc/webrtc_media.dart';

export 'webrtc/ice_server.dart';

/// User-visible registration state.
enum RegistrationState { unregistered, registering, registered, failed }

/// User-visible call lifecycle.
enum CallState {
  idle,
  outgoingRinging, // INVITE sent, waiting for 180/200
  incomingRinging, // INVITE received, awaiting answer/decline
  active, // 200 OK / ACK exchanged
  ended, // BYE / CANCEL / failure
}

/// Snapshot of an in-flight or finished call exposed to the UI.
class SipCall {
  SipCall({
    required this.id,
    required this.remoteParty,
    required this.outgoing,
    this.state = CallState.idle,
    this.startedAt,
    this.endedAt,
  });

  final String id;
  final String remoteParty;
  final bool outgoing;
  CallState state;
  DateTime? startedAt;
  DateTime? endedAt;

  /// True while the call is locally or remotely on hold. Mirrors the
  /// internal context held flag and is updated before [_emitCall] so the
  /// UI sees the change reactively.
  bool held = false;

  /// True once audio is negotiated as SRTP.
  bool secure = false;

  /// Progress of a transfer this side requested ([SipUserAgent.transfer],
  /// [SipUserAgent.attendedTransfer]): the latest status the peer
  /// reported (100 trying, 2xx done, 3xx-6xx failed), or null.
  int? transferStatus;
}

/// SDES-SRTP policy (RFC 4568) for a [SipAccount].
///
/// SDES keys travel in the SDP, so use it with TLS or WSS signalling.
enum SrtpMode {
  /// Plain RTP. Offers with `RTP/SAVP` are rejected with 488.
  off,

  /// Offer `RTP/AVP` with `a=crypto` lines and use SRTP when the peer
  /// accepts a key; answer with SRTP whenever an offer carries one.
  optional,

  /// Offer `RTP/SAVP`; reject (488) or hang up on peers without SRTP.
  required,
}

class SipAccount {
  const SipAccount({
    required this.username,
    required this.password,
    required this.domain,
    required this.serverUri,
    this.displayName,
    this.sessionExpires = 1800,
    this.minSE = 90,
    this.srtp = SrtpMode.off,
    this.rtpOverQuic = true,
    this.iceServers = const [],
  });

  final String username;
  final String password;
  final String domain;

  /// Where to connect. Schemes:
  ///  * `ws://host:port`  — plain WebSocket
  ///  * `wss://host:port` — TLS WebSocket
  ///  * `sip:host:port`   — UDP (default port 5060)
  final Uri serverUri;

  final String? displayName;

  /// RFC 4028 desired session interval (seconds).
  final int sessionExpires;

  /// RFC 4028 minimum session interval we will accept.
  final int minSE;

  /// Whether audio uses SDES-SRTP. Video is always plain RTP.
  final SrtpMode srtp;

  /// With SIP over QUIC (`transport=quic`), offer audio as RTP over QUIC
  /// too (`QUIC/RTP/AVP`, draft-ietf-avtcore-rtp-over-quic-14): one QUIC
  /// connection to the PBX's media port, which survives network changes.
  /// Offers that come as RTP over QUIC are always accepted.
  final bool rtpOverQuic;

  /// STUN and TURN servers for calls in a browser (the web build's
  /// WebRTC media), e.g. the PBX's own TURN relay for networks that block
  /// UDP. Native builds don't use them.
  final List<IceServer> iceServers;

  String get aor => 'sip:$username@$domain';

  /// Backwards-compatible alias for older code that used `wsUri`.
  Uri get wsUri => serverUri;
}

/// What a watched extension is doing, from its dialog event package
/// NOTIFYs (RFC 4235): the busy lamp field state.
enum BlfState {
  /// Not known yet, or the subscription failed or ended.
  unknown,
  idle,

  /// A call is ringing there.
  ringing,

  /// In a call, or calling out.
  busy,
}

/// A [SipUserAgent.watch] target's latest [BlfState].
class BlfStatus {
  const BlfStatus({required this.target, required this.state, this.remote});

  /// The watched URI (`sip:101@pbx.example.com`).
  final String target;
  final BlfState state;

  /// The other party of the busiest dialog, when the server names it.
  final String? remote;
}

class SipTextMessage {
  SipTextMessage({
    required this.from,
    required this.body,
    required this.receivedAt,
    this.to = '',
    this.outgoing = false,
  });
  final String from;
  final String to;
  final String body;
  final DateTime receivedAt;
  final bool outgoing;

  /// The remote party for this message regardless of direction. Useful when
  /// grouping messages into a per-buddy thread.
  String get peer => outgoing ? to : from;
}

class SipUserAgent {
  SipUserAgent({
    Random? rng,
    AudioSink Function()? audioSinkFactory,
    String? publicMediaAddress,
    RtpPacketTap? rtpPacketTap,
  }) : _rng = rng ?? Random.secure(),
       _digest = DigestClient(),
       _audioSinkFactory = audioSinkFactory,
       _publicMediaAddress = publicMediaAddress,
       _rtpPacketTap = rtpPacketTap;

  final Random _rng;
  final DigestClient _digest;
  final AudioSink Function()? _audioSinkFactory;
  final _uuid = const Uuid();

  /// Optional override for the host advertised in `c=` / `o=` of every
  /// SDP we emit. Useful when this client sits behind NAT or in a
  /// container where the socket-local IP isn't reachable by the peer.
  /// When null, falls back to the SIP transport's local host.
  final String? _publicMediaAddress;

  /// Optional RTP/RTCP packet tap. See [RtpPacketTap].
  final RtpPacketTap? _rtpPacketTap;

  /// Optional sink that records every wire-format SIP message to disk.
  /// Set with [attachFileLogger] before calling [start] for full coverage.
  SipFileLogger? _fileLogger;

  SipAccount? _account;
  SipTransport? _transport;
  StreamSubscription<SipMessage>? _msgSub;
  StreamSubscription<TransportState>? _stateSub;
  Timer? _registerTimer;
  Timer? _keepAliveTimer;

  // Active UDP retransmitters keyed by Via branch value.
  final Map<String, _Retransmitter> _retransmits = {};

  // Registration bookkeeping.
  String? _regCallId;
  String _regFromTag = '';
  int _regCseq = 0;
  int _registrationExpires = 600;
  int _registerAttempts = 0;
  DigestChallenge? _pendingChallenge;

  final Map<String, _CallContext> _calls = {};

  final _registrationCtl = StreamController<RegistrationState>.broadcast();
  final _callCtl = StreamController<SipCall>.broadcast();
  final _messageCtl = StreamController<SipTextMessage>.broadcast();
  final _logCtl = StreamController<String>.broadcast();
  final _blfCtl = StreamController<BlfStatus>.broadcast();

  /// BLF subscriptions by target URI, and by their Call-ID.
  final Map<String, _BlfWatch> _watches = {};

  Stream<RegistrationState> get registrationStream => _registrationCtl.stream;
  Stream<SipCall> get callStream => _callCtl.stream;
  Stream<SipTextMessage> get messageStream => _messageCtl.stream;
  Stream<String> get logStream => _logCtl.stream;

  /// Every change of a [watch]ed target's busy lamp.
  Stream<BlfStatus> get blfStream => _blfCtl.stream;

  /// The latest status of [target] (as passed to [watch]), if watched.
  BlfStatus? blfStatus(String target) {
    final acc = _account;
    if (acc == null) return null;
    return _watches[_normaliseTarget(target, acc.domain)]?.status;
  }

  RegistrationState _regState = RegistrationState.unregistered;
  RegistrationState get registrationState => _regState;
  SipAccount? get account => _account;

  /// Snapshot of the call with [callId], or `null` if no such call is
  /// active. Lets the UI seed itself synchronously instead of waiting for
  /// the next [callStream] emission (which broadcast semantics don't
  /// replay).
  SipCall? callById(String callId) => _calls[callId]?.call;

  /// Attach a wire-format file logger. Every subsequent inbound/outbound
  /// SIP message is written to [logger]'s file verbatim.
  void attachFileLogger(SipFileLogger logger) {
    _fileLogger = logger;
    _log('file logger: writing wire dump to ${logger.path}');
  }

  // ===========================================================================
  // Lifecycle
  // ===========================================================================

  Future<void> start(SipAccount account) async {
    await stop();
    _account = account;
    final transport = SipTransport.forUri(account.serverUri);
    _transport = transport;
    _stateSub = transport.state.listen(_onTransportState);
    if (transport is NetworkAwareTransport) {
      // The transport noticed a network change by itself: media follows.
      (transport as NetworkAwareTransport).onRebound = () {
        unawaited(_mediaNetworkChanged());
      };
    }
    _msgSub = transport.messages.listen(_onMessage);
    await transport.connect();
    _register(expires: _registrationExpires);
  }

  /// Tell the agent the device's network changed (e.g. from a
  /// connectivity listener: Wi-Fi to mobile data). Over QUIC the
  /// connection moves to the new network and calls carry on; other
  /// transports detect the change themselves when they break.
  Future<void> networkChanged() async {
    final tx = _transport;
    if (tx is NetworkAwareTransport) {
      // Media follows through [NetworkAwareTransport.onRebound].
      await (tx as NetworkAwareTransport).rebind();
    } else {
      await _mediaNetworkChanged();
    }
  }

  /// RTP over QUIC calls move their media connection to the new network.
  Future<void> _mediaNetworkChanged() async {
    for (final ctx in _calls.values.toList()) {
      try {
        await ctx.media?.rebindNetwork();
      } catch (e) {
        _log('media: rebind after a network change failed: $e');
      }
    }
  }

  /// RoQ video rides the call's audio connection, as its own flow.
  void _roqVideo(MediaSession media, VideoSession video, VideoEndpoint to) {
    if (!to.roq) return;
    video.useRoq(
      media.attachRoqFlow(to.roqFlow, video.receiveRoq),
      sendRate: () => media.roqStats?.sendRateBps,
    );
  }

  /// Offer RTP over QUIC: the account wants it and signalling is QUIC.
  bool _roqFor(SipAccount acc) =>
      acc.rtpOverQuic && _transport?.protocol == 'QUIC';

  Future<void> stop() async {
    _registerTimer?.cancel();
    _registerTimer = null;
    _keepAliveTimer?.cancel();
    _keepAliveTimer = null;
    for (final ctx in _calls.values.toList()) {
      ctx.cancelTimers();
    }
    for (final w in _watches.values) {
      w.refresh?.cancel();
    }
    _watches.clear();
    if (_transport != null &&
        _account != null &&
        _regState == RegistrationState.registered) {
      try {
        _register(expires: 0);
      } catch (_) {}
    }
    // Cancel after the final un-REGISTER: _send arms a retransmitter for
    // it, which must not fire once the transport below is closed.
    for (final r in _retransmits.values) r.cancel();
    _retransmits.clear();
    await _msgSub?.cancel();
    await _stateSub?.cancel();
    await _transport?.close();
    _msgSub = null;
    _stateSub = null;
    _transport = null;
    _setRegState(RegistrationState.unregistered);
  }

  // ===========================================================================
  // Public actions
  // ===========================================================================

  Future<SipCall?> makeCall(
    String target, {
    bool withVideo = false,
    VideoEncoder? videoEncoder,
    VideoDecoder? videoDecoder,
  }) async {
    final acc = _account;
    final tx = _transport;
    if (acc == null || tx == null || !tx.isConnected) return null;
    final targetUri = _normaliseTarget(target, acc.domain);
    if (isWeb) return _makeWebCall(acc, targetUri, withVideo: withVideo);
    final callId = _uuid.v4();
    final fromTag = _shortTag();
    final branch = _branch();
    final cseq = _nextCseq();

    // Bind a local RTP port and put it in our SDP offer.
    final media = MediaSession(
      sink: _audioSinkFactory?.call(),
      packetTap: _rtpPacketTap,
    );
    final rtpPort = await media.bindLocalPort();

    VideoSession? video;
    int? videoPort;
    if (withVideo) {
      video = VideoSession(encoder: videoEncoder, decoder: videoDecoder);
      videoPort = await video.bindLocalPort();
    }

    final sdpSid = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    // RTP over QUIC (audio, and video on the same connection); QUIC
    // encrypts it (no SDES keys).
    final roq = _roqFor(acc);
    final offeredCrypto = roq ? const <SdpCrypto>[] : _newOfferCrypto(acc);
    final secure = !roq && acc.srtp == SrtpMode.required;
    final body = video == null
        ? buildG711Offer(
            username: acc.username,
            localHost: _mediaLocalHost(),
            localPort: rtpPort,
            rtcpPort: media.localRtcpPort,
            sessionId: sdpSid,
            sessionVersion: sdpSid,
            crypto: offeredCrypto,
            secure: secure,
            roq: roq,
            roqFingerprint: media.roqLocalFingerprint,
          )
        : buildAvOffer(
            username: acc.username,
            localHost: _mediaLocalHost(),
            audioPort: rtpPort,
            videoPort: videoPort,
            audioRtcpPort: media.localRtcpPort,
            sessionId: sdpSid,
            sessionVersion: sdpSid,
            audioCrypto: offeredCrypto,
            audioSecure: secure,
            roq: roq,
            roqFingerprint: media.roqLocalFingerprint,
          );

    final extra = <String, String>{
      'Content-Type': 'application/sdp',
      // RFC 4028: advertise session timer support and propose interval.
      'Supported': 'timer',
      'Session-Expires': '${acc.sessionExpires};refresher=uac',
      'Min-SE': '${acc.minSE}',
    };
    final invite = _buildRequest(
      method: 'INVITE',
      requestUri: targetUri,
      callId: callId,
      fromTag: fromTag,
      cseq: cseq,
      branch: branch,
      target: targetUri,
      account: acc,
      extra: extra,
      body: body,
    );

    final ctx = _CallContext(
      call: SipCall(
        id: callId,
        remoteParty: targetUri,
        outgoing: true,
        state: CallState.outgoingRinging,
        startedAt: DateTime.now(),
      ),
      localTag: fromTag,
      cseq: cseq,
      lastInvite: invite,
      branch: branch,
      proposedSE: acc.sessionExpires,
      minSE: acc.minSE,
      sdpSessionId: sdpSid,
    );
    ctx.media = media;
    ctx.video = video;
    ctx.offeredCrypto = offeredCrypto;
    ctx.audioProfile = roq
        ? sdpProfileRoq
        : secure
        ? sdpProfileSrtp
        : sdpProfileRtp;
    _calls[callId] = ctx;
    _emitCall(ctx.call);
    _send(invite);
    return ctx.call;
  }

  /// The video of [callId], once negotiated: push camera frames to it
  /// ([VideoSession.pushFrame], [VideoSession.pushEncoded]) and read the
  /// peer's ([VideoSession.incomingFrames]). `null` for audio-only calls.
  VideoSession? videoSessionOf(String callId) => _calls[callId]?.video;

  /// Toggle whether mic input is dropped on the wire for [callId]. Returns
  /// the new muted state, or `null` if the call isn't active.
  bool? setMuted(String callId, bool muted) {
    final webrtc = _calls[callId]?.webrtc;
    if (webrtc != null) return webrtc.muted = muted;
    final media = _calls[callId]?.media;
    if (media == null) return null;
    media.muted = muted;
    return media.muted;
  }

  /// Convenience: returns whether [callId] is currently muted, or `null`
  /// if the call has no active media.
  bool? isMuted(String callId) =>
      _calls[callId]?.media?.muted ?? _calls[callId]?.webrtc?.muted;

  /// A browser call's media counters ([WebRtcMedia.stats]: packets each
  /// way, loss, audio energy, codec, connection state); `null` for native
  /// calls and unknown ones.
  Future<Map<String, Object?>?> webRtcStats(String callId) async =>
      _calls[callId]?.webrtc?.stats();

  /// Place [callId] on hold (or resume it). Sends a re-INVITE with
  /// `a=sendonly` (hold) or `a=sendrecv` (resume). The local mic is also
  /// muted while held so we don't keep streaming audio after the peer
  /// stops listening. Returns the new held state, or `null` if the call
  /// isn't active.
  bool? setHold(String callId, bool hold) {
    final ctx = _calls[callId];
    if (ctx == null) return null;
    if (ctx.call.state != CallState.active) return null;
    if (ctx.held == hold) return ctx.held;
    ctx.held = hold;
    ctx.call.held = hold;
    final media = ctx.media;
    if (media != null) media.muted = hold;
    ctx.webrtc?.muted = hold;
    _sendReinvite(ctx);
    _emitCall(ctx.call);
    return ctx.held;
  }

  /// Whether [callId] is currently on hold.
  bool? isHeld(String callId) => _calls[callId]?.held;

  void hangup(String callId) {
    final ctx = _calls[callId];
    if (ctx == null) return;
    final acc = _account;
    if (acc == null) return;

    if (ctx.call.state == CallState.outgoingRinging) {
      // RFC 3261 §9.1: To (no tag), From, Call-ID, CSeq number and the
      // top Via branch must equal the INVITE being cancelled. A To-tag
      // learnt from a provisional must not be copied in.
      final cancel = _buildRequest(
        method: 'CANCEL',
        requestUri: ctx.call.remoteParty,
        callId: callId,
        fromTag: ctx.localTag,
        cseq: ctx.cseq,
        branch: ctx.branch,
        target: ctx.call.remoteParty,
        account: acc,
      );
      cancel.setHeader('CSeq', '${ctx.cseq} CANCEL');
      _send(cancel);
    } else if (ctx.call.state == CallState.incomingRinging) {
      _respondToInvite(ctx, code: 603, reason: 'Decline');
    } else if (ctx.call.state == CallState.active) {
      final cseq = _nextCseq();
      final bye = _buildRequest(
        method: 'BYE',
        requestUri: ctx.remoteContact ?? ctx.call.remoteParty,
        callId: callId,
        fromTag: ctx.localTag,
        cseq: cseq,
        branch: _branch(),
        target: ctx.remoteContact ?? ctx.call.remoteParty,
        account: acc,
        toTag: ctx.remoteTag,
        toDialogUri: ctx.call.remoteParty,
        routeSet: ctx.routeSet,
      );
      _send(bye);
    }
    _markEnded(ctx);
  }

  /// Blind transfer (RFC 3515): asks the peer of active call [callId] to
  /// call [target] instead. Progress lands in [SipCall.transferStatus];
  /// on success the peer (or PBX) ends this call.
  void transfer(String callId, String target) {
    final acc = _account;
    final ctx = _calls[callId];
    if (acc == null || ctx == null || ctx.call.state != CallState.active) {
      return;
    }
    _sendRefer(ctx, acc, '<${_normaliseTarget(target, acc.domain)}>');
  }

  /// Attended transfer (RFC 3891): connects the peer of [callId] with
  /// the peer of [consultCallId], an active call this side made or took
  /// to consult the target. Both calls end on success.
  void attendedTransfer(String callId, String consultCallId) {
    final acc = _account;
    final ctx = _calls[callId];
    final consult = _calls[consultCallId];
    if (acc == null ||
        ctx == null ||
        consult == null ||
        ctx.call.state != CallState.active ||
        consult.call.state != CallState.active ||
        consult.remoteTag == null) {
      return;
    }
    // Replaces names the consultation dialog from the target's side:
    // its tag is the to-tag, ours the from-tag.
    final replaces = Uri.encodeComponent(
      '$consultCallId;to-tag=${consult.remoteTag};from-tag=${consult.localTag}',
    );
    _sendRefer(ctx, acc, '<${consult.call.remoteParty}?Replaces=$replaces>');
  }

  void _sendRefer(_CallContext ctx, SipAccount acc, String referTo) {
    final target = ctx.remoteContact ?? ctx.call.remoteParty;
    final refer = _buildRequest(
      method: 'REFER',
      requestUri: target,
      callId: ctx.call.id,
      fromTag: ctx.localTag,
      cseq: _nextCseq(),
      branch: _branch(),
      target: target,
      account: acc,
      toTag: ctx.remoteTag,
      toDialogUri: ctx.call.remoteParty,
      routeSet: ctx.routeSet,
      extra: {'Refer-To': referTo, 'Referred-By': '<${acc.aor}>'},
    );
    _send(refer);
    _setTransferStatus(ctx, 100);
  }

  /// A refer-event NOTIFY (RFC 3515 §2.4.4): its `message/sipfrag` body
  /// carries the status line of the transferee's call to the target.
  void _onReferNotify(SipMessage msg) {
    final event = msg.header('Event') ?? msg.header('o') ?? '';
    if (!event.trim().toLowerCase().startsWith('refer')) return;
    final ctx = _calls[msg.callId];
    if (ctx == null) return;
    final m = RegExp(r'^SIP/2\.0\s+(\d{3})').firstMatch(msg.body.trim());
    if (m == null) return;
    _log('transfer: ${msg.body.trim()}');
    _setTransferStatus(ctx, int.parse(m.group(1)!));
  }

  void _setTransferStatus(_CallContext ctx, int status) {
    ctx.call.transferStatus = status;
    _emitCall(ctx.call);
  }

  // ===========================================================================
  // Busy lamp fields (RFC 4235 dialog event package)
  // ===========================================================================

  /// Subscribes to [target]'s dialog state (an extension or park slot on
  /// the PBX); changes arrive on [blfStream]. Refreshed until [unwatch].
  void watch(String target, {int expires = 600}) {
    final acc = _account;
    if (acc == null) return;
    final uri = _normaliseTarget(target, acc.domain);
    if (_watches.containsKey(uri)) return;
    final w = _BlfWatch(
      target: uri,
      callId: _uuid.v4(),
      fromTag: _shortTag(),
      expires: expires,
    );
    _watches[uri] = w;
    _sendSubscribe(w, acc);
  }

  /// Ends the subscription [watch] started.
  void unwatch(String target) {
    final acc = _account;
    if (acc == null) return;
    final w = _watches.remove(_normaliseTarget(target, acc.domain));
    if (w == null) return;
    w.refresh?.cancel();
    if (w.toTag != null) _sendSubscribe(w, acc, expires: 0);
  }

  void _sendSubscribe(
    _BlfWatch w,
    SipAccount acc, {
    int? expires,
    String? authorization,
    String? authHeader,
  }) {
    w.cseq++;
    final requestUri = w.remoteContact ?? w.target;
    final req = _buildRequest(
      method: 'SUBSCRIBE',
      requestUri: requestUri,
      callId: w.callId,
      fromTag: w.fromTag,
      cseq: w.cseq,
      branch: _branch(),
      target: requestUri,
      account: acc,
      toTag: w.toTag,
      toDialogUri: w.target,
      extra: {
        'Event': 'dialog',
        'Accept': 'application/dialog-info+xml',
        'Expires': '${expires ?? w.expires}',
        if (authorization != null) authHeader!: authorization,
      },
    );
    w.lastRequestUri = requestUri;
    _send(req);
  }

  _BlfWatch? _watchByCallId(String? callId) =>
      _watches.values.where((w) => w.callId == callId).firstOrNull;

  void _onSubscribeResponse(SipMessage msg) {
    final w = _watchByCallId(msg.callId);
    final acc = _account;
    if (w == null || acc == null) return;
    final code = msg.statusCode!;
    if (code == 401 || code == 407) {
      if (w.authAttempts++ >= 2) {
        _setBlf(w, BlfState.unknown);
        return;
      }
      final hdr =
          msg.header(code == 401 ? 'WWW-Authenticate' : 'Proxy-Authenticate') ??
          '';
      final auth = _digest.authorize(
        challenge: DigestChallenge.fromParams(parseAuthHeader(hdr)),
        username: acc.username,
        password: acc.password,
        method: 'SUBSCRIBE',
        uri: w.lastRequestUri ?? w.target,
      );
      _sendSubscribe(
        w,
        acc,
        authorization: 'Digest $auth',
        authHeader: code == 401 ? 'Authorization' : 'Proxy-Authorization',
      );
      return;
    }
    if (code >= 200 && code < 300) {
      w.authAttempts = 0;
      w.toTag ??= msg.toTag;
      w.remoteContact = _firstContactUri(msg) ?? w.remoteContact;
      final granted = int.tryParse(msg.header('Expires') ?? '') ?? w.expires;
      w.refresh?.cancel();
      if (granted > 0) {
        w.refresh = Timer(
          Duration(seconds: (granted * 0.8).floor().clamp(5, 1 << 30)),
          () => _sendSubscribe(w, acc),
        );
      }
      return;
    }
    if (code >= 300) {
      _log('blf: ${w.target} subscription failed: $code');
      _watches.remove(w.target);
      _setBlf(w, BlfState.unknown);
    }
  }

  /// A dialog event NOTIFY: true when it belongs to a [watch].
  bool _onDialogNotify(SipMessage msg) {
    final w = _watchByCallId(msg.callId);
    if (w == null) return false;
    w.toTag ??= msg.fromTag;
    final body = msg.body;
    final dialogs = RegExp(
      r'<(?:\w+:)?dialog(?=[\s>])([^>]*)>([\s\S]*?)</(?:\w+:)?dialog>',
    ).allMatches(body);
    var state = BlfState.idle;
    String? remote;
    for (final d in dialogs) {
      final s = RegExp(
        r'<(?:\w+:)?state[^>]*>\s*(\w+)',
      ).firstMatch(d.group(2)!)?.group(1)?.toLowerCase();
      final recipient = d.group(1)!.contains('direction="recipient"');
      final next = switch (s) {
        'confirmed' => BlfState.busy,
        'early' ||
        'trying' ||
        'proceeding' => recipient ? BlfState.ringing : BlfState.busy,
        _ => null,
      };
      if (next == null) continue;
      if (state == BlfState.idle || next == BlfState.busy) {
        state = next;
        remote = RegExp(
          r'<(?:\w+:)?identity[^>]*>([^<]+)<',
        ).firstMatch(d.group(2)!)?.group(1)?.trim();
      }
    }
    final subState = (msg.header('Subscription-State') ?? '').toLowerCase();
    if (subState.startsWith('terminated')) {
      w.refresh?.cancel();
      if (identical(_watches[w.target], w)) {
        _watches.remove(w.target);
        final acc = _account;
        // The server let it lapse: start again.
        if (acc != null && !subState.contains('noresource')) {
          watch(w.target, expires: w.expires);
        }
      }
      _setBlf(w, BlfState.unknown);
      return true;
    }
    _setBlf(w, state, remote: remote);
    return true;
  }

  void _setBlf(_BlfWatch w, BlfState state, {String? remote}) {
    final status = BlfStatus(target: w.target, state: state, remote: remote);
    final was = w.status;
    w.status = status;
    if (was?.state == state && was?.remote == remote) return;
    _log('blf: ${w.target} ${state.name}${remote == null ? '' : ' ($remote)'}');
    if (!_blfCtl.isClosed) _blfCtl.add(status);
  }

  Future<void> answer(
    String callId, {
    VideoEncoder? videoEncoder,
    VideoDecoder? videoDecoder,
  }) async {
    final ctx = _calls[callId];
    if (ctx == null || ctx.call.state != CallState.incomingRinging) return;
    final acc = _account;
    if (acc == null) return;
    if (isWeb) return _answerWeb(ctx, acc);

    // Bind RTP socket and parse the peer's offer so we know where to send.
    final media = MediaSession(
      sink: _audioSinkFactory?.call(),
      packetTap: _rtpPacketTap,
    );
    final rtpPort = await media.bindLocalPort();
    ctx.media = media;
    final offer = parseSdp(ctx.lastInvite.body);
    final remoteAudio = offer.audio;
    final remoteVideo = offer.video;
    if (remoteAudio != null) {
      ctx.negotiatedAudioCodec = remoteAudio.codec;
      ctx.negotiatedDtmfPt = remoteAudio.telephoneEventPt;
      ctx.negotiatedDtmfRange = remoteAudio.telephoneEventRange;
    }

    VideoSession? video;
    int? videoPort;
    if (remoteVideo != null) {
      video = VideoSession(encoder: videoEncoder, decoder: videoDecoder);
      videoPort = await video.bindLocalPort();
      ctx.video = video;
    }

    final answerSdp = video == null
        ? (remoteAudio == null
              ? buildG711Offer(
                  username: acc.username,
                  localHost: _mediaLocalHost(),
                  localPort: rtpPort,
                  rtcpPort: media.localRtcpPort,
                  sessionId: ctx.sdpSessionId,
                  sessionVersion: ctx.bumpSdpVersion(),
                  crypto: ctx.offeredCrypto = _roqFor(acc)
                      ? const <SdpCrypto>[]
                      : _newOfferCrypto(acc),
                  secure: !_roqFor(acc) && acc.srtp == SrtpMode.required,
                  roq: _roqFor(acc),
                  roqFingerprint: media.roqLocalFingerprint,
                )
              : buildG711Answer(
                  username: acc.username,
                  localHost: _mediaLocalHost(),
                  localPort: rtpPort,
                  remoteOffer: remoteAudio,
                  rtcpPort: media.localRtcpPort,
                  sessionId: ctx.sdpSessionId,
                  sessionVersion: ctx.bumpSdpVersion(),
                  crypto: ctx.localCrypto,
                  roqFingerprint: media.roqLocalFingerprint,
                ))
        : buildAvOffer(
            username: acc.username,
            localHost: _mediaLocalHost(),
            audioPort: rtpPort,
            videoPort: videoPort,
            audioRtcpPort: media.localRtcpPort,
            audioPreferred: remoteAudio?.codec ?? G711Variant.pcmu,
            audioSecond: null,
            telephoneEventPt: remoteAudio?.telephoneEventPt,
            telephoneEventRange: remoteAudio?.telephoneEventRange ?? '0-15',
            videoPayloadType: remoteVideo!.payloadType,
            videoCodec: remoteVideo.codec,
            sessionId: ctx.sdpSessionId,
            sessionVersion: ctx.bumpSdpVersion(),
            audioCrypto: [?ctx.localCrypto],
            audioSecure: ctx.audioProfile == sdpProfileSrtp,
            roq: isRoqProfile(ctx.audioProfile),
            roqFingerprint: media.roqLocalFingerprint,
          );

    // An INVITE without an offer (late offer, e.g. click-to-dial through a
    // B2BUA): our 200 is the offer and the answer comes in the ACK.
    if (remoteAudio == null && video == null) {
      ctx.answerInAck = true;
      ctx.audioProfile = _roqFor(acc)
          ? sdpProfileRoq
          : acc.srtp == SrtpMode.required
          ? sdpProfileSrtp
          : sdpProfileRtp;
    }

    // RFC 4028: if the peer asked for timers, accept and choose refresher.
    final extra = <String, String>{};
    if (ctx.proposedSE != null) {
      // If peer didn't pin a refresher, take the role ourselves (uas).
      ctx.refresher ??= 'uas';
      extra['Require'] = 'timer';
      extra['Session-Expires'] = '${ctx.proposedSE};refresher=${ctx.refresher}';
    }
    _respondToInvite(
      ctx,
      code: 200,
      reason: 'OK',
      sdp: answerSdp,
      extra: extra,
    );
    ctx.call.state = CallState.active;
    _emitCall(ctx.call);
    _armSessionTimers(ctx);
    if (remoteAudio != null) {
      final local = ctx.localCrypto;
      final remote = ctx.remoteCrypto;
      if (local != null && remote != null) {
        _useSrtp(ctx, local: local, remote: remote);
      }
      try {
        await media.start(remoteAudio.toEndpoint());
      } catch (e) {
        _log('media: failed to start: $e');
      }
    }
    if (video != null && remoteVideo != null) {
      _roqVideo(media, video, VideoEndpoint.fromSdp(remoteVideo));
      try {
        await video.start(VideoEndpoint.fromSdp(remoteVideo));
      } catch (e) {
        _log('video: failed to start: $e');
      }
    }
  }

  /// Send an RFC 4733 DTMF digit on an active call. No-op if the call
  /// isn't active or DTMF wasn't negotiated.
  Future<void> sendDtmf(
    String callId,
    String digit, {
    Duration duration = const Duration(milliseconds: 200),
  }) async {
    final ctx = _calls[callId];
    if (ctx == null || ctx.call.state != CallState.active) return;
    if (ctx.webrtc case final webrtc?) {
      await webrtc.sendDtmf(digit, duration: duration);
      return;
    }
    final media = ctx.media;
    if (media == null) return;
    try {
      await media.sendDtmf(digit, duration: duration);
    } catch (e) {
      _log('dtmf: $e');
    }
  }

  void sendMessage(String target, String text) {
    final acc = _account;
    if (acc == null) return;
    final targetUri = _normaliseTarget(target, acc.domain);
    final callId = _uuid.v4();
    final msg = _buildRequest(
      method: 'MESSAGE',
      requestUri: targetUri,
      callId: callId,
      fromTag: _shortTag(),
      cseq: _nextCseq(),
      branch: _branch(),
      target: targetUri,
      account: acc,
      extra: {'Content-Type': 'text/plain'},
      body: text,
    );
    _send(msg);
    // Echo the outbound message into the message stream so that UIs which
    // render two-sided threads can show the sent line immediately.
    _messageCtl.add(
      SipTextMessage(
        from: acc.aor,
        to: targetUri,
        body: text,
        receivedAt: DateTime.now(),
        outgoing: true,
      ),
    );
  }

  // ===========================================================================
  // Inbound dispatch
  // ===========================================================================

  void _onTransportState(TransportState s) {
    _log('transport: $s');
    _fileLogger?.note('transport: $s');
    switch (s) {
      case TransportState.connecting:
        _setRegState(RegistrationState.registering);
        break;
      case TransportState.connected:
        _scheduleKeepAlive();
        break;
      case TransportState.disconnected:
        _keepAliveTimer?.cancel();
        _keepAliveTimer = null;
        _setRegState(RegistrationState.unregistered);
        break;
    }
  }

  void _onMessage(SipMessage msg) {
    _fileLogger?.log('IN ', msg);
    _log(
      '<-- ${msg.isResponse ? "${msg.statusCode} ${msg.reasonPhrase}" : "${msg.method} ${msg.requestUri}"}',
    );
    // RFC 3261 §17.1: cancel UDP retransmitter on first response.
    if (msg.isResponse) {
      final branch = _extractBranch(msg.header('Via') ?? '');
      if (branch != null) _retransmits.remove(branch)?.cancel();
    }
    if (msg.isResponse) {
      // Surface the server's reason on failure so the user/dev can read why
      // a call was rejected (e.g. Asterisk's 488 'SDP not acceptable').
      final code = msg.statusCode ?? 0;
      if (code >= 300) {
        final warning = msg.header('Warning');
        if (warning != null) _log('    Warning: $warning');
        final body = msg.body.trim();
        if (body.isNotEmpty) {
          for (final line in body.split('\n')) {
            final t = line.trimRight();
            if (t.isNotEmpty) _log('    | $t');
          }
        }
      }
      _onResponse(msg);
    } else {
      _onRequest(msg);
    }
  }

  void _onResponse(SipMessage msg) {
    final cseqMethod = msg.cseqMethod;
    final code = msg.statusCode!;
    final callId = msg.callId;

    if (cseqMethod == 'REGISTER' && callId == _regCallId) {
      _onRegisterResponse(msg);
      return;
    }
    if (cseqMethod == 'SUBSCRIBE') {
      _onSubscribeResponse(msg);
      return;
    }
    if (callId == null) return;
    final ctx = _calls[callId];
    if (ctx == null) return;

    if (cseqMethod == 'INVITE') {
      final cseq = msg.cseqNumber;
      if (code >= 300 && cseq != null && cseq != ctx.cseq) {
        // A retransmitted final response to an INVITE already replaced
        // (e.g. the 407 before our authenticated retry): ACK it again and
        // nothing else (RFC 3261 §17.1.1.2). Retrying would send a second
        // INVITE for the same call.
        _ackStale(ctx, msg, cseq);
        return;
      }
      if (msg.toTag != null) ctx.remoteTag = msg.toTag;
      if (code >= 100 && code < 200) {
        if (code != 100) {
          ctx.call.state = CallState.outgoingRinging;
          _emitCall(ctx.call);
        }
      } else if (code >= 200 && code < 300) {
        ctx.remoteContact = _firstContactUri(msg) ?? ctx.remoteContact;
        // RFC 3261 §12.1.2: route set = Record-Route from 2xx, reversed.
        final rr = msg.headersAll('Record-Route');
        if (rr.isNotEmpty) {
          ctx.routeSet = rr.reversed.map(extractUri).toList();
        }
        _absorbSessionExpires(ctx, msg, weAreUac: true);
        _sendAck(ctx, msg);
        final wasRefresh = ctx.call.state == CallState.active;
        ctx.call.state = CallState.active;
        _emitCall(ctx.call);
        if (!wasRefresh && ctx.webrtc != null) {
          _armSessionTimers(ctx);
          ctx.webrtc!.setAnswer(msg.body).catchError((Object e) {
            _log('webrtc: the answer was refused: $e');
            hangup(ctx.call.id);
          });
        } else if (!wasRefresh) {
          _armSessionTimers(ctx);
          // Start mic + RTP from the peer's answer SDP.
          final answer = parseSdp(msg.body);
          final remoteAudio = answer.audio;
          final remoteVideo = answer.video;
          if (remoteAudio != null) {
            ctx.negotiatedAudioCodec = remoteAudio.codec;
            ctx.negotiatedDtmfPt = remoteAudio.telephoneEventPt;
            ctx.negotiatedDtmfRange = remoteAudio.telephoneEventRange;
            if (!_acceptAnswerCrypto(ctx, remoteAudio)) {
              _log(
                'srtp: the answer has no a=crypto for our offer but SRTP '
                'is required; hanging up',
              );
              hangup(ctx.call.id);
              return;
            }
          }
          final media = ctx.media;
          if (media != null && remoteAudio != null) {
            media.start(remoteAudio.toEndpoint()).catchError((e) {
              _log('media: failed to start: $e');
            });
          }
          final video = ctx.video;
          if (video != null && remoteVideo != null) {
            if (media != null) {
              _roqVideo(media, video, VideoEndpoint.fromSdp(remoteVideo));
            }
            video.start(VideoEndpoint.fromSdp(remoteVideo)).catchError((e) {
              _log('video: failed to start: $e');
            });
          }
        } else {
          // Re-arm after a successful refresh.
          _armSessionTimers(ctx);
        }
      } else if (code == 401 || code == 407) {
        _retryInviteWithAuth(ctx, msg);
      } else if (code == 422) {
        // Session Interval Too Small — bump Min-SE and resend INVITE.
        _retryInviteWith422(ctx, msg);
      } else if (code == 488 &&
          isRoqProfile(ctx.audioProfile) &&
          ctx.call.state == CallState.outgoingRinging) {
        // The far end can't take RTP over QUIC (e.g. a PBX relaying media
        // directly): offer plain RTP once.
        _retryInviteWithoutRoq(ctx, msg);
      } else {
        _markEnded(ctx);
      }
    } else if (cseqMethod == 'REFER') {
      // 202: progress follows in NOTIFYs; anything else ends the attempt.
      if (code >= 300) _setTransferStatus(ctx, code);
    } else if (cseqMethod == 'BYE' || cseqMethod == 'CANCEL') {
      _markEnded(ctx);
    }
  }

  void _onRequest(SipMessage msg) {
    final method = msg.method!.toUpperCase();
    switch (method) {
      case 'OPTIONS':
        _send(_buildResponseFor(msg, 200, 'OK'));
        return;
      case 'INVITE':
        _onInboundInvite(msg);
        return;
      case 'ACK':
        final ctx = _calls[msg.callId];
        if (ctx != null && ctx.answerInAck) _onAckAnswer(ctx, msg);
        return;
      case 'BYE':
        _send(_buildResponseFor(msg, 200, 'OK'));
        final ctx = _calls[msg.callId];
        if (ctx != null) _markEnded(ctx);
        return;
      case 'CANCEL':
        _send(_buildResponseFor(msg, 200, 'OK'));
        final ctx = _calls[msg.callId];
        if (ctx != null && ctx.call.state == CallState.incomingRinging) {
          _respondToInvite(ctx, code: 487, reason: 'Request Terminated');
          _markEnded(ctx);
        }
        return;
      case 'UPDATE':
        // Honour an UPDATE-style session refresh (RFC 4028 §11) by echoing
        // the negotiated Session-Expires.
        final ctx = _calls[msg.callId];
        if (ctx == null) {
          _send(_buildResponseFor(msg, 481, 'Call/Transaction Does Not Exist'));
          return;
        }
        _absorbSessionExpiresFromRequest(ctx, msg);
        final extra = <String, String>{};
        if (ctx.negotiatedSE != null) {
          extra['Session-Expires'] =
              '${ctx.negotiatedSE};refresher=${ctx.refresher ?? 'uac'}';
          extra['Require'] = 'timer';
        }
        _send(
          _buildResponseFor(
            msg,
            200,
            'OK',
            addToTag: ctx.localTag,
            extra: extra,
          ),
        );
        _armSessionTimers(ctx);
        return;
      case 'MESSAGE':
        _send(_buildResponseFor(msg, 200, 'OK'));
        final from = extractUri(msg.header('From') ?? '');
        _messageCtl.add(
          SipTextMessage(
            from: from,
            body: msg.body,
            receivedAt: DateTime.now(),
          ),
        );
        return;
      case 'NOTIFY':
        final event = (msg.header('Event') ?? msg.header('o') ?? '')
            .trim()
            .toLowerCase();
        if (event.startsWith('dialog')) {
          final known = _watchByCallId(msg.callId) != null;
          _send(
            known
                ? _buildResponseFor(msg, 200, 'OK')
                : _buildResponseFor(msg, 481, 'Subscription Does Not Exist'),
          );
          if (known) _onDialogNotify(msg);
          return;
        }
        _send(_buildResponseFor(msg, 200, 'OK'));
        _onReferNotify(msg);
        return;
      case 'INFO':
        _send(_buildResponseFor(msg, 200, 'OK'));
        return;
      default:
        _send(_buildResponseFor(msg, 405, 'Method Not Allowed'));
    }
  }

  void _onInboundInvite(SipMessage msg) {
    final callId = msg.callId;
    if (callId == null) return;

    // Re-INVITE within an existing dialog: treat as a session refresh.
    final existing = _calls[callId];
    if (existing != null && existing.call.state == CallState.active) {
      _absorbSessionExpiresFromRequest(existing, msg);
      if (existing.webrtc case final webrtc?) {
        unawaited(_onWebReoffer(existing, webrtc, msg));
        return;
      }

      // Detect peer-initiated hold/resume from the offer's media direction.
      // RFC 3264 §8.4: peer's `a=sendonly` / `a=inactive` puts us on hold.
      final offered = parseSdpAudio(msg.body);
      final srtpSuite = existing.localCrypto?.suite;
      if (offered != null &&
          srtpSuite != null &&
          !offered.crypto.any((c) => c.suite == srtpSuite) &&
          _account?.srtp == SrtpMode.required) {
        _log('srtp: 488 for a re-offer without a=crypto (SRTP required)');
        _send(_buildResponseFor(msg, 488, 'Not Acceptable Here'));
        return;
      }
      if (offered != null) {
        final wasHeld = existing.held;
        final peerHolds =
            offered.direction == SdpDirection.sendonly ||
            offered.direction == SdpDirection.inactive;
        if (peerHolds != wasHeld) {
          existing.held = peerHolds;
          existing.call.held = peerHolds;
          // Stop sending audio while the peer holds us; resume on unhold.
          existing.media?.muted = peerHolds;
          _emitCall(existing.call);
        }
      }

      final extra = <String, String>{};
      if (existing.negotiatedSE != null) {
        extra['Session-Expires'] =
            '${existing.negotiatedSE};refresher=${existing.refresher ?? 'uac'}';
        extra['Require'] = 'timer';
      }
      final acc = _account;
      _send(
        _buildResponseFor(
          msg,
          200,
          'OK',
          addToTag: existing.localTag,
          sdp: acc == null
              ? null
              : _buildAnswerSdpForCall(existing, acc, offered),
          extra: extra,
        ),
      );
      existing.lastInvite = msg;
      if (offered != null) _followReoffer(existing, offered);
      _armSessionTimers(existing);
      return;
    }
    if (existing != null) return;

    _send(_buildResponseFor(msg, 100, 'Trying'));
    final localTag = _shortTag();

    // Pre-screen Session-Expires so we can reject early with 422 if needed.
    final acc = _account;
    final wantedMin = acc?.minSE ?? 90;
    final hdr = msg.header('Session-Expires') ?? msg.header('x');
    int? proposedSE;
    String? refresher;
    if (hdr != null) {
      final parsed = _parseSessionExpires(hdr);
      proposedSE = parsed.expires;
      refresher = parsed.refresher;
      if (proposedSE != null && proposedSE < wantedMin) {
        _send(
          _buildResponseFor(
            msg,
            422,
            'Session Interval Too Small',
            extra: {'Min-SE': '$wantedMin'},
          ),
        );
        return;
      }
    }

    // SDES-SRTP: take the first offered key we support; refuse offers we
    // can't satisfy before ringing.
    final offeredAudio = parseSdpAudio(msg.body);
    if (isWeb &&
        offeredAudio != null &&
        !isWebRtcProfile(offeredAudio.profile)) {
      _log(
        'webrtc: 488 for an ${offeredAudio.profile} offer: a browser takes '
        'WebRTC (DTLS-SRTP) media only (srtp: dtls at the PBX)',
      );
      _send(
        _buildResponseFor(
          msg,
          488,
          'Not Acceptable Here',
          addToTag: _shortTag(),
        ),
      );
      return;
    }
    // A browser's media is keyed by DTLS in its peer connection, not SDES.
    final srtpMode = isWeb ? SrtpMode.off : acc?.srtp ?? SrtpMode.off;
    final remoteCrypto = srtpMode == SrtpMode.off
        ? null
        : offeredAudio?.crypto.firstOrNull;
    if (!isWeb &&
        offeredAudio != null &&
        remoteCrypto == null &&
        (offeredAudio.profile.contains('SAVP') ||
            srtpMode == SrtpMode.required)) {
      _log(
        'srtp: 488 for an ${offeredAudio.profile} offer with '
        '${offeredAudio.crypto.length} usable a=crypto (SRTP ${srtpMode.name})',
      );
      _send(
        _buildResponseFor(
          msg,
          488,
          'Not Acceptable Here',
          addToTag: _shortTag(),
        ),
      );
      return;
    }

    final ringing = _buildResponseFor(msg, 180, 'Ringing', addToTag: localTag);
    _send(ringing);

    final from = extractUri(msg.header('From') ?? '');
    final ctx = _CallContext(
      call: SipCall(
        id: callId,
        remoteParty: from,
        outgoing: false,
        state: CallState.incomingRinging,
        startedAt: DateTime.now(),
      ),
      localTag: localTag,
      cseq: msg.cseqNumber ?? 0,
      lastInvite: msg,
      branch: _branch(),
      proposedSE: proposedSE,
      minSE: wantedMin,
    );
    ctx.refresher = refresher;
    ctx.remoteTag = msg.fromTag;
    ctx.remoteContact = _firstContactUri(msg);
    ctx.audioProfile = offeredAudio?.profile ?? sdpProfileRtp;
    if (remoteCrypto != null) {
      ctx.remoteCrypto = remoteCrypto;
      ctx.localCrypto = SdpCrypto(
        tag: remoteCrypto.tag,
        suite: remoteCrypto.suite,
        keys: SrtpKeyMaterial.random(),
      );
    }
    // RFC 3261 §12.1.1: UAS route set = Record-Route in forward order.
    final rrUas = msg.headersAll('Record-Route');
    if (rrUas.isNotEmpty) ctx.routeSet = rrUas.map(extractUri).toList();
    _calls[callId] = ctx;
    _emitCall(ctx.call);
  }

  // ===========================================================================
  // Session timers (RFC 4028)
  // ===========================================================================

  void _absorbSessionExpires(
    _CallContext ctx,
    SipMessage msg, {
    required bool weAreUac,
  }) {
    final hdr = msg.header('Session-Expires') ?? msg.header('x');
    if (hdr == null) {
      ctx.negotiatedSE = null;
      ctx.refresher = null;
      return;
    }
    final parsed = _parseSessionExpires(hdr);
    if (parsed.expires == null) return;
    ctx.negotiatedSE = parsed.expires;
    ctx.refresher = parsed.refresher ?? (weAreUac ? 'uac' : 'uas');
  }

  void _absorbSessionExpiresFromRequest(_CallContext ctx, SipMessage req) {
    final hdr = req.header('Session-Expires') ?? req.header('x');
    if (hdr == null) return;
    final parsed = _parseSessionExpires(hdr);
    if (parsed.expires != null) ctx.negotiatedSE = parsed.expires;
    if (parsed.refresher != null) ctx.refresher = parsed.refresher;
  }

  _SessionExpires _parseSessionExpires(String value) {
    final parts = value.split(';');
    final expires = int.tryParse(parts.first.trim());
    String? refresher;
    for (var i = 1; i < parts.length; i++) {
      final p = parts[i].trim();
      if (p.toLowerCase().startsWith('refresher=')) {
        refresher = p.substring('refresher='.length).trim().toLowerCase();
      }
    }
    return _SessionExpires(expires: expires, refresher: refresher);
  }

  void _armSessionTimers(_CallContext ctx) {
    ctx.cancelTimers();
    final se = ctx.negotiatedSE;
    if (se == null) return;
    if (ctx.refresher == 'uac') {
      // Refresh at half-interval.
      final delay = Duration(seconds: (se / 2).floor().clamp(1, 1 << 30));
      ctx.refreshTimer = Timer(delay, () => _sendRefreshInvite(ctx));
      _log('session-timer: will refresh ${ctx.call.id} in ${delay.inSeconds}s');
    } else {
      // Peer refreshes; arm a hard timeout after full interval (+ small grace).
      final delay = Duration(seconds: se + 32);
      ctx.expiryTimer = Timer(delay, () {
        _log(
          'session-timer: peer missed refresh, sending BYE on ${ctx.call.id}',
        );
        hangup(ctx.call.id);
      });
    }
  }

  void _sendRefreshInvite(_CallContext ctx) {
    final acc = _account;
    if (acc == null) return;
    if (ctx.call.state != CallState.active) return;
    final newCseq = _nextCseq();
    final newBranch = _branch();
    final target = ctx.remoteContact ?? ctx.call.remoteParty;
    final extra = <String, String>{
      'Content-Type': 'application/sdp',
      'Supported': 'timer',
      'Session-Expires':
          '${ctx.negotiatedSE ?? acc.sessionExpires};refresher=uac',
      'Min-SE': '${ctx.minSE ?? acc.minSE}',
    };
    final invite = _buildRequest(
      method: 'INVITE',
      requestUri: target,
      callId: ctx.call.id,
      fromTag: ctx.localTag,
      cseq: newCseq,
      branch: newBranch,
      target: target,
      account: acc,
      toTag: ctx.remoteTag,
      toDialogUri: ctx.call.remoteParty,
      routeSet: ctx.routeSet,
      extra: extra,
      body: _buildOfferSdpForCall(ctx, acc),
    );
    ctx.cseq = newCseq;
    ctx.branch = newBranch;
    ctx.lastInvite = invite;
    _send(invite);
  }

  /// Send a re-INVITE that re-negotiates the media direction (used for
  /// hold/resume). Reuses the existing dialog and the bound RTP port.
  void _sendReinvite(_CallContext ctx) {
    final acc = _account;
    if (acc == null) return;
    final newCseq = _nextCseq();
    final newBranch = _branch();
    final target = ctx.remoteContact ?? ctx.call.remoteParty;
    final extra = <String, String>{
      'Content-Type': 'application/sdp',
      if (ctx.negotiatedSE != null) ...{
        'Supported': 'timer',
        'Session-Expires':
            '${ctx.negotiatedSE};refresher=${ctx.refresher ?? 'uac'}',
        'Min-SE': '${ctx.minSE ?? acc.minSE}',
      },
    };
    final invite = _buildRequest(
      method: 'INVITE',
      requestUri: target,
      callId: ctx.call.id,
      fromTag: ctx.localTag,
      cseq: newCseq,
      branch: newBranch,
      target: target,
      account: acc,
      toTag: ctx.remoteTag,
      toDialogUri: ctx.call.remoteParty,
      routeSet: ctx.routeSet,
      extra: extra,
      body: _buildOfferSdpForCall(ctx, acc),
    );
    ctx.cseq = newCseq;
    ctx.branch = newBranch;
    ctx.lastInvite = invite;
    _send(invite);
  }

  void _retryInviteWith422(_CallContext ctx, SipMessage resp) {
    final acc = _account;
    if (acc == null) return;
    final minHdr = resp.header('Min-SE');
    final newMin = int.tryParse(minHdr ?? '') ?? (ctx.minSE ?? 90) * 2;
    ctx.minSE = newMin;
    final newSE = newMin > (ctx.proposedSE ?? acc.sessionExpires)
        ? newMin
        : (ctx.proposedSE ?? acc.sessionExpires);
    ctx.proposedSE = newSE;

    // ACK the 422 first.
    _sendAck(ctx, resp);

    final newCseq = _nextCseq();
    final newBranch = _branch();
    final extra = <String, String>{
      'Content-Type': 'application/sdp',
      'Supported': 'timer',
      'Session-Expires': '$newSE;refresher=uac',
      'Min-SE': '$newMin',
    };
    final invite = _buildRequest(
      method: 'INVITE',
      requestUri: ctx.call.remoteParty,
      callId: ctx.call.id,
      fromTag: ctx.localTag,
      cseq: newCseq,
      branch: newBranch,
      target: ctx.call.remoteParty,
      account: acc,
      extra: extra,
      body: _buildOfferSdpForCall(ctx, acc),
    );
    ctx.cseq = newCseq;
    ctx.branch = newBranch;
    ctx.lastInvite = invite;
    _send(invite);
  }

  void _retryInviteWithoutRoq(_CallContext ctx, SipMessage resp) {
    final acc = _account;
    if (acc == null) return;
    _log('roq: 488 for RTP over QUIC; offering RTP');
    _sendAck(ctx, resp);
    final secure = acc.srtp == SrtpMode.required;
    ctx
      ..audioProfile = secure ? sdpProfileSrtp : sdpProfileRtp
      ..offeredCrypto = _newOfferCrypto(acc);
    final newCseq = _nextCseq();
    final newBranch = _branch();
    final invite = _buildRequest(
      method: 'INVITE',
      requestUri: ctx.call.remoteParty,
      callId: ctx.call.id,
      fromTag: ctx.localTag,
      cseq: newCseq,
      branch: newBranch,
      target: ctx.call.remoteParty,
      account: acc,
      extra: {
        'Content-Type': 'application/sdp',
        'Supported': 'timer',
        'Session-Expires':
            '${ctx.proposedSE ?? acc.sessionExpires};refresher=uac',
        'Min-SE': '${ctx.minSE ?? acc.minSE}',
      },
      body: _buildOfferSdpForCall(ctx, acc),
    );
    ctx.cseq = newCseq;
    ctx.branch = newBranch;
    ctx.lastInvite = invite;
    _send(invite);
  }

  // ===========================================================================
  // REGISTER
  // ===========================================================================

  void _register({required int expires}) {
    final acc = _account;
    final tx = _transport;
    if (acc == null || tx == null) return;
    _regCallId ??= _uuid.v4();
    if (_regFromTag.isEmpty) _regFromTag = _shortTag();
    _regCseq++;
    _registerAttempts = 0;
    _setRegState(
      expires == 0
          ? RegistrationState.unregistered
          : RegistrationState.registering,
    );
    _send(_buildRegister(acc, expires: expires));
  }

  SipMessage _buildRegister(SipAccount acc, {required int expires}) {
    final registrarUri = 'sip:${acc.domain}';
    final req = _buildRequest(
      method: 'REGISTER',
      requestUri: registrarUri,
      callId: _regCallId!,
      fromTag: _regFromTag,
      cseq: _regCseq,
      branch: _branch(),
      target: acc.aor,
      account: acc,
      extra: {
        'Expires': '$expires',
        'Allow':
            'INVITE, ACK, CANCEL, BYE, MESSAGE, OPTIONS, NOTIFY, INFO, UPDATE',
        'Supported': 'timer, replaces',
      },
    );
    final challenge = _pendingChallenge;
    if (challenge != null) {
      final auth = _digest.authorize(
        challenge: challenge,
        username: acc.username,
        password: acc.password,
        method: 'REGISTER',
        uri: registrarUri,
      );
      req.setHeader('Authorization', 'Digest $auth');
    }
    return req;
  }

  void _onRegisterResponse(SipMessage msg) {
    final code = msg.statusCode!;
    if (code == 401 || code == 407) {
      if (_registerAttempts >= 2) {
        _setRegState(RegistrationState.failed);
        return;
      }
      _registerAttempts++;
      final hdr =
          msg.header(code == 401 ? 'WWW-Authenticate' : 'Proxy-Authenticate') ??
          '';
      _pendingChallenge = DigestChallenge.fromParams(parseAuthHeader(hdr));
      final acc = _account;
      if (acc == null) return;
      _regCseq++;
      _send(_buildRegister(acc, expires: _registrationExpires));
      return;
    }
    if (code >= 200 && code < 300) {
      final contact = msg.header('Contact');
      int? granted;
      if (contact != null) {
        final m = RegExp(
          r'expires=(\d+)',
          caseSensitive: false,
        ).firstMatch(contact);
        if (m != null) granted = int.tryParse(m.group(1)!);
      }
      granted ??= int.tryParse(msg.header('Expires') ?? '');
      if (granted != null && granted > 0) {
        _registrationExpires = granted;
        final refreshIn = (granted * 0.8).floor();
        _registerTimer?.cancel();
        _registerTimer = Timer(
          Duration(seconds: refreshIn),
          () => _register(expires: _registrationExpires),
        );
        _setRegState(RegistrationState.registered);
      } else {
        _setRegState(RegistrationState.unregistered);
      }
      return;
    }
    if (code >= 400) {
      _setRegState(RegistrationState.failed);
    }
  }

  // ===========================================================================
  // Builders
  // ===========================================================================

  SipMessage _buildRequest({
    required String method,
    required String requestUri,
    required String callId,
    required String fromTag,
    required int cseq,
    required String branch,
    required String target,
    required SipAccount account,
    String? toTag,
    // RFC 3261 §12: dialog To URI (may differ from requestUri for in-dialog
    // requests where requestUri = remote Contact and To = original AOR).
    String? toDialogUri,
    // RFC 3261 §12.1.2: route set built from Record-Route (already reversed).
    List<String> routeSet = const [],
    Map<String, String>? extra,
    String body = '',
  }) {
    final tx = _transport!;
    final scheme = tx.protocol;
    final localHost = _localContactHost();
    final fromDisplay = account.displayName == null
        ? ''
        : '"${account.displayName}" ';
    final toUri = method == 'REGISTER' ? account.aor : (toDialogUri ?? target);
    final toLine = toTag == null ? '<$toUri>' : '<$toUri>;tag=$toTag';

    // RFC 3261 §12.2.1.1: apply route set.
    // Loose routing (;lr in first route): requestUri stays as remote target,
    // all routes go into Route headers.
    // Strict routing (no ;lr): requestUri = first route, remaining routes +
    // remote target appended as Route headers.
    final effectiveRequestUri;
    final routeHeaders = <String>[];
    if (routeSet.isNotEmpty) {
      final first = routeSet.first;
      if (first.contains(';lr')) {
        effectiveRequestUri = requestUri;
        routeHeaders.addAll(routeSet);
      } else {
        effectiveRequestUri = first;
        routeHeaders.addAll(routeSet.skip(1));
        routeHeaders.add(requestUri);
      }
    } else {
      effectiveRequestUri = requestUri;
    }

    final headers = <MapEntry<String, String>>[
      MapEntry('Via', 'SIP/2.0/$scheme $localHost;branch=$branch;rport'),
      MapEntry('Max-Forwards', '70'),
      MapEntry('From', '$fromDisplay<${account.aor}>;tag=$fromTag'),
      MapEntry('To', toLine),
      MapEntry('Call-ID', callId),
      MapEntry('CSeq', '$cseq $method'),
      MapEntry(
        'Contact',
        '<sip:${account.username}@$localHost;transport=$scheme>',
      ),
      const MapEntry('User-Agent', 'flutter_sip_ua/1.0 (pure-dart)'),
    ];
    for (final r in routeHeaders) {
      headers.add(MapEntry('Route', '<$r>'));
    }
    if (extra != null) {
      extra.forEach((k, v) => headers.add(MapEntry(k, v)));
    }
    return SipMessage.request(
      method,
      effectiveRequestUri,
      headers: headers,
      body: body,
    );
  }

  SipMessage _buildResponseFor(
    SipMessage req,
    int code,
    String reason, {
    String? addToTag,
    String? sdp,
    Map<String, String>? extra,
  }) {
    final headers = <MapEntry<String, String>>[];
    for (final h in req.headers) {
      final k = h.key.toLowerCase();
      if (k == 'via' ||
          k == 'from' ||
          k == 'call-id' ||
          k == 'cseq' ||
          k == 'record-route') {
        headers.add(h);
      } else if (k == 'to') {
        var v = h.value;
        if (addToTag != null && _paramOfHeader(v, 'tag') == null) {
          v = '$v;tag=$addToTag';
        }
        headers.add(MapEntry(h.key, v));
      }
    }
    final acc = _account;
    if (acc != null && _transport != null) {
      final scheme = _transport!.protocol;
      final localHost = _localContactHost();
      headers.add(
        MapEntry(
          'Contact',
          '<sip:${acc.username}@$localHost;transport=$scheme>',
        ),
      );
    }
    headers.add(const MapEntry('User-Agent', 'flutter_sip_ua/1.0'));
    if (extra != null) {
      extra.forEach((k, v) => headers.add(MapEntry(k, v)));
    }
    final body = sdp ?? '';
    if (sdp != null) {
      headers.add(const MapEntry('Content-Type', 'application/sdp'));
    }
    return SipMessage.response(
      code: code,
      reason: reason,
      headers: headers,
      body: body,
    );
  }

  void _respondToInvite(
    _CallContext ctx, {
    required int code,
    required String reason,
    String? sdp,
    Map<String, String>? extra,
  }) {
    final resp = _buildResponseFor(
      ctx.lastInvite,
      code,
      reason,
      addToTag: ctx.localTag,
      sdp: sdp,
      extra: extra,
    );
    _send(resp);
  }

  /// ACK for a retransmitted non-2xx final response to an earlier INVITE
  /// of [ctx]: same branch and CSeq as that INVITE.
  void _ackStale(_CallContext ctx, SipMessage resp, int cseq) {
    final acc = _account;
    final branch = _extractBranch(resp.header('Via') ?? '');
    if (acc == null || branch == null) return;
    _send(
      _buildRequest(
        method: 'ACK',
        requestUri: ctx.call.remoteParty,
        callId: ctx.call.id,
        fromTag: ctx.localTag,
        cseq: cseq,
        branch: branch,
        target: ctx.call.remoteParty,
        account: acc,
        toTag: resp.toTag,
        toDialogUri: ctx.call.remoteParty,
      ),
    );
  }

  void _sendAck(_CallContext ctx, SipMessage resp) {
    final acc = _account;
    if (acc == null) return;
    final code = resp.statusCode ?? 0;
    final isTwoXx = code >= 200 && code < 300;
    // RFC 3261 §17.1.1.3: ACK to a non-2xx final response is part of the
    // INVITE *server* transaction and MUST reuse the INVITE's branch and
    // Request-URI. RFC 3261 §13.2.2.4: ACK to a 2xx is a new transaction,
    // gets a fresh branch, and is sent to the remote target (Contact).
    final remoteTarget = isTwoXx
        ? (ctx.remoteContact ?? ctx.call.remoteParty)
        : ctx.call.remoteParty;
    final branch = isTwoXx ? _branch() : ctx.branch;
    final ack = _buildRequest(
      method: 'ACK',
      requestUri: remoteTarget,
      callId: ctx.call.id,
      fromTag: ctx.localTag,
      cseq: ctx.cseq,
      branch: branch,
      target: remoteTarget,
      account: acc,
      toTag: resp.toTag ?? ctx.remoteTag,
      toDialogUri: ctx.call.remoteParty,
      routeSet: isTwoXx ? ctx.routeSet : const [],
    );
    _send(ack);
  }

  void _retryInviteWithAuth(_CallContext ctx, SipMessage challenge) {
    if (ctx.authAttempts >= 2) {
      _markEnded(ctx);
      return;
    }
    ctx.authAttempts++;
    final acc = _account;
    if (acc == null) return;
    final code = challenge.statusCode!;
    final hdr = challenge.header(
      code == 401 ? 'WWW-Authenticate' : 'Proxy-Authenticate',
    );
    if (hdr == null) {
      _markEnded(ctx);
      return;
    }
    _sendAck(ctx, challenge);

    final newCseq = _nextCseq();
    final newBranch = _branch();
    final ch = DigestChallenge.fromParams(parseAuthHeader(hdr));
    final auth = _digest.authorize(
      challenge: ch,
      username: acc.username,
      password: acc.password,
      method: 'INVITE',
      uri: ctx.call.remoteParty,
    );
    final extra = <String, String>{
      'Content-Type': 'application/sdp',
      'Supported': 'timer',
      'Session-Expires':
          '${ctx.proposedSE ?? acc.sessionExpires};refresher=uac',
      'Min-SE': '${ctx.minSE ?? acc.minSE}',
      code == 401 ? 'Authorization' : 'Proxy-Authorization': 'Digest $auth',
    };
    final invite = _buildRequest(
      method: 'INVITE',
      requestUri: ctx.call.remoteParty,
      callId: ctx.call.id,
      fromTag: ctx.localTag,
      cseq: newCseq,
      branch: newBranch,
      target: ctx.call.remoteParty,
      account: acc,
      extra: extra,
      body: _buildOfferSdpForCall(ctx, acc),
    );
    ctx.cseq = newCseq;
    ctx.branch = newBranch;
    ctx.lastInvite = invite;
    _send(invite);
  }

  // ===========================================================================
  // Misc
  // ===========================================================================

  String _localContactHost() {
    final tx = _transport!;
    final host = tx.localHost;
    final port = tx.localPort;
    return port == 0 ? host : '$host:$port';
  }

  String _normaliseTarget(String target, String defaultDomain) {
    final t = target.trim();
    if (t.startsWith('sip:') || t.startsWith('sips:')) return t;
    if (t.contains('@')) return 'sip:$t';
    return 'sip:$t@$defaultDomain';
  }

  String _branch() => 'z9hG4bK${_uuid.v4().replaceAll('-', '')}';

  String _shortTag() {
    final bytes = List<int>.generate(8, (_) => _rng.nextInt(256));
    return bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
  }

  int _nextCseq() => DateTime.now().millisecondsSinceEpoch & 0x3fffffff;

  /// [makeCall] in a browser: the offer is its peer connection's (ICE,
  /// DTLS-SRTP), and so is the media.
  Future<SipCall?> _makeWebCall(
    SipAccount acc,
    String targetUri, {
    required bool withVideo,
  }) async {
    if (withVideo) {
      _log('makeCall: video is not supported on web yet; audio only');
    }
    final webrtc = WebRtcMedia(iceServers: acc.iceServers);
    final String body;
    try {
      body = await webrtc.createOffer();
    } catch (e) {
      _log('makeCall: no WebRTC offer (microphone allowed?): $e');
      await webrtc.close();
      return null;
    }
    final tx = _transport;
    if (tx == null || !tx.isConnected) {
      await webrtc.close();
      return null;
    }
    final callId = _uuid.v4();
    final fromTag = _shortTag();
    final branch = _branch();
    final cseq = _nextCseq();
    final invite = _buildRequest(
      method: 'INVITE',
      requestUri: targetUri,
      callId: callId,
      fromTag: fromTag,
      cseq: cseq,
      branch: branch,
      target: targetUri,
      account: acc,
      extra: {
        'Content-Type': 'application/sdp',
        'Supported': 'timer',
        'Session-Expires': '${acc.sessionExpires};refresher=uac',
        'Min-SE': '${acc.minSE}',
      },
      body: body,
    );
    final ctx = _CallContext(
      call: SipCall(
        id: callId,
        remoteParty: targetUri,
        outgoing: true,
        state: CallState.outgoingRinging,
        startedAt: DateTime.now(),
      ),
      localTag: fromTag,
      cseq: cseq,
      lastInvite: invite,
      branch: branch,
      proposedSE: acc.sessionExpires,
      minSE: acc.minSE,
    );
    ctx.webrtc = webrtc;
    ctx.audioProfile = sdpProfileWebRtc;
    _calls[callId] = ctx;
    _emitCall(ctx.call);
    _send(invite);
    return ctx.call;
  }

  /// [answer] in a browser: the peer connection answers the offer (or,
  /// for an INVITE without one, offers; the ACK answers).
  Future<void> _answerWeb(_CallContext ctx, SipAccount acc) async {
    final webrtc = ctx.webrtc = WebRtcMedia(iceServers: acc.iceServers);
    final offer = ctx.lastInvite.body;
    final String sdp;
    try {
      if (offer.trim().isEmpty) {
        sdp = await webrtc.createOffer();
        ctx.answerInAck = true;
      } else {
        sdp = await webrtc.answer(offer);
      }
    } catch (e) {
      _log('answer: no WebRTC answer (microphone allowed?): $e');
      if (ctx.webrtc == webrtc) ctx.webrtc = null;
      await webrtc.close();
      if (ctx.call.state == CallState.incomingRinging) {
        _respondToInvite(ctx, code: 488, reason: 'Not Acceptable Here');
        _markEnded(ctx);
      }
      return;
    }
    if (ctx.call.state != CallState.incomingRinging) {
      // Cancelled while the browser was answering.
      await webrtc.close();
      return;
    }
    ctx.audioProfile = sdpProfileWebRtc;
    final extra = <String, String>{};
    if (ctx.proposedSE != null) {
      ctx.refresher ??= 'uas';
      extra['Require'] = 'timer';
      extra['Session-Expires'] = '${ctx.proposedSE};refresher=${ctx.refresher}';
    }
    _respondToInvite(ctx, code: 200, reason: 'OK', sdp: sdp, extra: extra);
    ctx.call.state = CallState.active;
    _emitCall(ctx.call);
    _armSessionTimers(ctx);
  }

  /// A re-INVITE on a browser call: the peer connection answers the
  /// re-offer (hold, a transfer re-pointing media), or offers when the
  /// re-INVITE has none.
  Future<void> _onWebReoffer(
    _CallContext ctx,
    WebRtcMedia webrtc,
    SipMessage msg,
  ) async {
    final offered = parseSdpAudio(msg.body);
    if (offered != null) {
      final peerHolds =
          offered.direction == SdpDirection.sendonly ||
          offered.direction == SdpDirection.inactive;
      if (peerHolds != ctx.held) {
        ctx.held = peerHolds;
        ctx.call.held = peerHolds;
        webrtc.muted = peerHolds;
        _emitCall(ctx.call);
      }
    }
    final String sdp;
    try {
      if (msg.body.trim().isEmpty) {
        sdp = await webrtc.createOffer();
        ctx.answerInAck = true;
      } else {
        sdp = await webrtc.answer(msg.body);
      }
    } catch (e) {
      _log('webrtc: 488 for a re-offer the browser refused: $e');
      _send(_buildResponseFor(msg, 488, 'Not Acceptable Here'));
      return;
    }
    final extra = <String, String>{};
    if (ctx.negotiatedSE != null) {
      extra['Session-Expires'] =
          '${ctx.negotiatedSE};refresher=${ctx.refresher ?? 'uac'}';
      extra['Require'] = 'timer';
    }
    _send(
      _buildResponseFor(
        msg,
        200,
        'OK',
        addToTag: ctx.localTag,
        sdp: sdp,
        extra: extra,
      ),
    );
    ctx.lastInvite = msg;
    _armSessionTimers(ctx);
  }

  /// Our re-offer on a browser call (hold, session refresh, an auth
  /// retry): the SDP in effect, sending only while held. Unchanged, it
  /// keeps its `o=` version (RFC 3264 §8); changed, the version goes up.
  String _webReoffer(_CallContext ctx, WebRtcMedia webrtc) {
    var sdp = webrtc.localSdp ?? '';
    if (ctx.held) sdp = sdp.replaceAll('a=sendrecv', 'a=sendonly');
    final o = RegExp(r'^o=(\S+) (\S+) (\d+) ', multiLine: true).firstMatch(sdp);
    if (o == null) return sdp;
    final rest = sdp.replaceFirst(o[0]!, '');
    final theirs = int.parse(o[3]!);
    final last = ctx.webOffer;
    if (last == null) {
      ctx.webVersion = theirs;
    } else if (rest != last) {
      ctx.webVersion = max(ctx.webVersion + 1, theirs);
    }
    ctx.webOffer = rest;
    return sdp.replaceFirst(o[0]!, 'o=${o[1]} ${o[2]} ${ctx.webVersion} ');
  }

  /// Hold-aware variant: uses the call's bound RTP port if available and
  /// flips `a=sendonly` while the call is on hold so the peer knows to
  /// stop sending audio.
  String _buildOfferSdpForCall(_CallContext ctx, SipAccount acc) {
    if (ctx.webrtc case final webrtc?) return _webReoffer(ctx, webrtc);
    final media = ctx.media;
    final port = media?.localPort ?? 0;
    final rtcp = media?.localRtcpPort;
    final crypto = switch (ctx.localCrypto) {
      final local? => [local],
      null => ctx.offeredCrypto,
    };
    final video = ctx.video;
    if (video != null) {
      // A video call's re-offers (auth and 422 retries, hold) keep its
      // video stream.
      return buildAvOffer(
        username: acc.username,
        localHost: _mediaLocalHost(),
        audioPort: port,
        videoPort: video.localPort,
        audioRtcpPort: rtcp,
        videoRtcpPort: video.localRtcpPort,
        direction: ctx.held ? SdpDirection.sendonly : SdpDirection.sendrecv,
        sessionId: ctx.sdpSessionId,
        sessionVersion: ctx.bumpSdpVersion(),
        audioCrypto: crypto,
        audioSecure: ctx.audioProfile == sdpProfileSrtp,
        roq: isRoqProfile(ctx.audioProfile),
        roqFingerprint: media?.roqLocalFingerprint,
      );
    }
    return buildG711Offer(
      username: acc.username,
      localHost: _mediaLocalHost(),
      localPort: port,
      rtcpPort: rtcp,
      direction: ctx.held ? SdpDirection.sendonly : SdpDirection.sendrecv,
      sessionId: ctx.sdpSessionId,
      sessionVersion: ctx.bumpSdpVersion(),
      // Re-offers keep the negotiated SRTP key (RFC 4568 §7.1.4); auth and
      // 422 retries of the initial INVITE resend the pending offer's keys.
      crypto: switch (ctx.localCrypto) {
        final local? => [local],
        null => ctx.offeredCrypto,
      },
      secure: ctx.audioProfile == sdpProfileSrtp,
      roq: isRoqProfile(ctx.audioProfile),
      roqFingerprint: media?.roqLocalFingerprint,
    );
  }

  /// Build the SDP body for a 200 OK to a peer-sent (re-)INVITE.
  ///
  /// RFC 3264 \u00a78: a re-INVITE answer must stay within what was already
  /// negotiated; it is **not** a fresh offer. We pick the codec from the
  /// new offer if it intersects with the previously-agreed codec, else
  /// fall back to the new offer's first codec, else fall back to the
  /// cached one. The bound RTP port and direction (hold/active) come from
  /// the call context, same as outbound offers.
  String _buildAnswerSdpForCall(
    _CallContext ctx,
    SipAccount acc,
    SdpAudio? newOffer,
  ) {
    final media = ctx.media;
    final port = media?.localPort ?? 0;
    final rtcp = media?.localRtcpPort;
    final direction = ctx.held ? SdpDirection.sendonly : SdpDirection.sendrecv;

    SdpAudio? answerOffer = newOffer;
    if (answerOffer == null && ctx.negotiatedAudioCodec != null) {
      // Re-INVITE without an offer body: synthesise one from cached state
      // so the answer stays consistent with the original negotiation.
      answerOffer = SdpAudio(
        host: _mediaLocalHost(),
        port: port,
        codec: ctx.negotiatedAudioCodec!,
        telephoneEventPt: ctx.negotiatedDtmfPt,
        telephoneEventRange: ctx.negotiatedDtmfRange,
        profile: ctx.audioProfile,
      );
    }
    if (answerOffer == null) {
      // No offer and nothing cached \u2014 must be the very first response and
      // we have no codec context. Fall back to a full G.711 offer so the
      // call doesn't stall, even though strictly this isn't an answer.
      return buildG711Offer(
        username: acc.username,
        localHost: _mediaLocalHost(),
        localPort: port,
        rtcpPort: rtcp,
        direction: direction,
        sessionId: ctx.sdpSessionId,
        sessionVersion: ctx.bumpSdpVersion(),
      );
    }
    // Update cached negotiation so subsequent re-INVITEs stay in sync.
    ctx.negotiatedAudioCodec = answerOffer.codec;
    ctx.negotiatedDtmfPt = answerOffer.telephoneEventPt;
    ctx.negotiatedDtmfRange = answerOffer.telephoneEventRange;
    return buildG711Answer(
      username: acc.username,
      localHost: _mediaLocalHost(),
      localPort: port,
      remoteOffer: answerOffer,
      rtcpPort: rtcp,
      direction: direction,
      sessionId: ctx.sdpSessionId,
      sessionVersion: ctx.bumpSdpVersion(),
      crypto: newOffer == null
          ? ctx.localCrypto
          : _reofferCrypto(ctx, newOffer),
      roqFingerprint: media?.roqLocalFingerprint,
    );
  }

  /// The `a=crypto` answering a re-offer on an SRTP call, or null when the
  /// call is plain RTP or the re-offer dropped SRTP (the call then falls
  /// back to RTP). A changed peer key re-keys inbound media only; our own
  /// key and SRTP state continue (RFC 4568 §7.1.4).
  SdpCrypto? _reofferCrypto(_CallContext ctx, SdpAudio offer) {
    final local = ctx.localCrypto;
    if (local == null) return null;
    final match = offer.crypto.where((c) => c.suite == local.suite).firstOrNull;
    final media = ctx.media;
    if (match == null) {
      _log('srtp: re-offer without a=crypto; continuing with plain RTP');
      ctx.localCrypto = null;
      ctx.remoteCrypto = null;
      ctx.audioProfile = sdpProfileRtp;
      ctx.call.secure = false;
      media?.srtp = null;
      return null;
    }
    if (match.keys != ctx.remoteCrypto?.keys) {
      _log('srtp: peer changed its key; re-keying inbound media');
      media?.srtp = media.srtp?.withRemote(match.keys);
    }
    ctx.remoteCrypto = match;
    ctx.audioProfile = offer.profile;
    return ctx.localCrypto = SdpCrypto(
      tag: match.tag,
      suite: local.suite,
      keys: local.keys,
    );
  }

  /// The answer to the offer in our 200 (late offer): starts media.
  void _onAckAnswer(_CallContext ctx, SipMessage ack) {
    ctx.answerInAck = false;
    if (ctx.webrtc case final webrtc?) {
      if (ack.body.trim().isEmpty) {
        _log('webrtc: the ACK has no answer to our offer; no audio');
        return;
      }
      webrtc.setAnswer(ack.body).catchError((Object e) {
        _log('webrtc: the answer in the ACK was refused: $e');
        hangup(ctx.call.id);
      });
      return;
    }
    final remoteAudio = parseSdp(ack.body).audio;
    if (remoteAudio == null || remoteAudio.port == 0) {
      _log('media: the ACK refused our offer; no audio');
      return;
    }
    ctx.negotiatedAudioCodec = remoteAudio.codec;
    ctx.negotiatedDtmfPt = remoteAudio.telephoneEventPt;
    ctx.negotiatedDtmfRange = remoteAudio.telephoneEventRange;
    if (!_acceptAnswerCrypto(ctx, remoteAudio)) {
      _log(
        'srtp: the ACK has no a=crypto for our offer but SRTP is required; '
        'hanging up',
      );
      hangup(ctx.call.id);
      return;
    }
    final to = remoteAudio.toEndpoint();
    _log('media: the ACK answered our offer: ${to.host}:${to.port}');
    ctx.media?.start(to).catchError((Object e) {
      _log('media: failed to start: $e');
    });
  }

  /// SDES keys for an offer we make: none with SRTP off.
  static List<SdpCrypto> _newOfferCrypto(SipAccount acc) =>
      acc.srtp == SrtpMode.off
      ? const <SdpCrypto>[]
      : [
          for (final (tag, suite) in [
            (1, SrtpSuite.aesCm128HmacSha1_80),
            (2, SrtpSuite.aesCm128HmacSha1_32),
          ])
            SdpCrypto(tag: tag, suite: suite, keys: SrtpKeyMaterial.random()),
        ];

  /// Applies the answer to our SRTP offer. False when SRTP was required
  /// and the answer accepted none of our keys.
  bool _acceptAnswerCrypto(_CallContext ctx, SdpAudio answer) {
    final offered = ctx.offeredCrypto;
    if (offered.isEmpty) return true;
    ctx.offeredCrypto = const [];
    for (final remote in answer.crypto) {
      final local = offered
          .where((o) => o.tag == remote.tag && o.suite == remote.suite)
          .firstOrNull;
      if (local != null) {
        ctx.audioProfile = answer.profile;
        _useSrtp(ctx, local: local, remote: remote);
        return true;
      }
    }
    ctx.audioProfile = sdpProfileRtp;
    return _account?.srtp != SrtpMode.required;
  }

  /// Follows a re-offer that moved the peer (a transfer re-INVITE):
  /// re-targets RTP to the new `c=`/`m=`. A new SRTP key was already taken
  /// by [_reofferCrypto] while answering.
  void _followReoffer(_CallContext ctx, SdpAudio offered) {
    ctx.negotiatedAudioCodec = offered.codec;
    final media = ctx.media;
    final was = media?.signalledRemote;
    if (media == null || was == null) return;
    final to = offered.toEndpoint();
    if (was.host != to.host || was.port != to.port || was.codec != to.codec) {
      _log('media: peer moved to ${to.host}:${to.port} (${to.codec.name})');
      media.retarget(to).catchError((Object e) {
        _log('media: failed to retarget: $e');
      });
    }
  }

  void _useSrtp(
    _CallContext ctx, {
    required SdpCrypto local,
    required SdpCrypto remote,
  }) {
    ctx.localCrypto = local;
    ctx.remoteCrypto = remote;
    ctx.media?.srtp = SrtpSession(
      suite: local.suite,
      local: local.keys,
      remote: remote.keys,
    );
    ctx.call.secure = true;
    _log('srtp: ${local.suite.sdpName}');
    _emitCall(ctx.call);
  }

  /// Best-effort "public" host to put in `c=` / `o=`. Prefers an explicit
  /// override; otherwise the SIP transport's local host. Refuses to emit
  /// `0.0.0.0` / `::` which most SBCs interpret as hold-equivalent —
  /// falls back to loopback in that case so the call at least connects on
  /// a single host while the operator notices the warning.
  String _mediaLocalHost() {
    final override = _publicMediaAddress?.trim();
    if (override != null && override.isNotEmpty) return override;
    final tx = _transport;
    if (tx == null) return '127.0.0.1';
    final h = tx.localHost;
    if (h.isEmpty || h == '0.0.0.0' || h == '::') {
      _log(
        'sdp: transport local host is unspecified ($h); '
        'falling back to 127.0.0.1 — set publicMediaAddress for real deployments',
      );
      return '127.0.0.1';
    }
    return h;
  }

  String? _firstContactUri(SipMessage msg) {
    final c = msg.header('Contact') ?? msg.header('m');
    if (c == null) return null;
    return extractUri(c);
  }

  void _scheduleKeepAlive() {
    _keepAliveTimer?.cancel();
    final tx = _transport;
    if (tx == null) return;
    // Only WS variants need RFC 5626 CRLF keep-alives.
    if (tx.protocol != 'WS' && tx.protocol != 'WSS') return;
    _keepAliveTimer = Timer.periodic(const Duration(seconds: 25), (_) {
      if (tx.isConnected) {
        try {
          tx.sendRaw('\r\n\r\n');
        } catch (_) {}
      }
    });
  }

  void _send(SipMessage msg) {
    _fileLogger?.log('OUT', msg);
    _log(
      '--> ${msg.isResponse ? "${msg.statusCode} ${msg.reasonPhrase}" : "${msg.method} ${msg.requestUri}"}',
    );
    final tx = _transport;
    if (tx == null) return;
    tx.send(msg);
    // RFC 3261 §17: retransmission only applies to UDP (TCP/TLS is reliable).
    // ACK and responses are never retransmitted by the client.
    if (tx.protocol == 'UDP' && msg.isRequest && msg.method != 'ACK') {
      final branch = _extractBranch(msg.header('Via') ?? '');
      if (branch != null) {
        _retransmits[branch]?.cancel();
        _retransmits[branch] = _Retransmitter(
          raw: msg.encode(),
          sender: (raw) => tx.sendRaw(raw),
          isInvite: msg.method == 'INVITE',
          onTimeout: () {
            _retransmits.remove(branch);
          },
        );
      }
    }
  }

  static String? _extractBranch(String viaHeader) {
    final m = RegExp(
      r'branch=([^\s;,>]+)',
      caseSensitive: false,
    ).firstMatch(viaHeader);
    return m?.group(1);
  }

  void _markEnded(_CallContext ctx) {
    ctx.cancelTimers();
    final webrtc = ctx.webrtc;
    ctx.webrtc = null;
    if (webrtc != null) unawaited(webrtc.close());
    final media = ctx.media;
    ctx.media = null;
    if (media != null) {
      media.stop();
    }
    final video = ctx.video;
    ctx.video = null;
    if (video != null) {
      video.stop();
    }
    ctx.call.state = CallState.ended;
    ctx.call.endedAt = DateTime.now();
    _emitCall(ctx.call);
    _calls.remove(ctx.call.id);
  }

  void _emitCall(SipCall call) => _callCtl.add(call);

  void _setRegState(RegistrationState s) {
    if (_regState == s) return;
    _regState = s;
    _registrationCtl.add(s);
  }

  void _log(String line) => _logCtl.add(line);
}

class _CallContext {
  _CallContext({
    required this.call,
    required this.localTag,
    required this.cseq,
    required this.lastInvite,
    required this.branch,
    this.proposedSE,
    this.minSE,
    int? sdpSessionId,
  }) : sdpSessionId =
           sdpSessionId ?? DateTime.now().millisecondsSinceEpoch ~/ 1000,
       sdpVersion =
           sdpSessionId ?? DateTime.now().millisecondsSinceEpoch ~/ 1000;

  final SipCall call;
  final String localTag;
  String? remoteTag;
  String? remoteContact;

  /// Route set for in-dialog requests, built from Record-Route in the
  /// 200 OK (reversed, per RFC 3261 §12.1.2). Each entry is a bare URI
  /// suitable for a Route header value.
  List<String> routeSet = [];

  int cseq;
  String branch;
  SipMessage lastInvite;
  int authAttempts = 0;

  /// Stable `o=` session id for the lifetime of this dialog (RFC 4566 §5.2).
  final int sdpSessionId;

  /// Monotonically incremented `o=` version. Bump via [bumpSdpVersion]
  /// before every outgoing offer/answer that re-describes the session.
  int sdpVersion;

  /// Returns the new version after incrementing.
  int bumpSdpVersion() => ++sdpVersion;

  /// Active media plane (mic capture + RTP socket). Null until the call is
  /// being set up, and again once it ends.
  MediaSession? media;

  /// Optional video plane; only present when the call is negotiated with
  /// `m=video`.
  VideoSession? video;

  /// The call's media in a browser (instead of [media]): its peer
  /// connection, which writes and reads the SDP itself.
  WebRtcMedia? webrtc;

  /// Our last browser re-offer without its `o=` line, and the version it
  /// went with: an unchanged re-offer keeps it (RFC 3264 §8).
  String? webOffer;
  int webVersion = 0;

  /// True once a hold re-INVITE has been sent and 200-OK confirmed (or
  /// optimistically, while the re-INVITE is in flight).
  bool held = false;

  /// Codec we agreed to use after the initial offer/answer. Used when a
  /// peer-initiated re-INVITE arrives so we re-emit an answer that's a
  /// strict intersection (RFC 3264 §8) instead of a fresh full menu.
  G711Variant? negotiatedAudioCodec;

  /// Telephone-event PT and fmtp range carried alongside [negotiatedAudioCodec].
  int? negotiatedDtmfPt;
  String? negotiatedDtmfRange;

  /// SDES-SRTP: the `a=crypto` lines of our pending offer, then the pair
  /// in use (our key, the peer's key). Null keys mean plain RTP.
  List<SdpCrypto> offeredCrypto = const [];

  /// We answered an INVITE without SDP with an offer; the ACK answers it.
  bool answerInAck = false;
  SdpCrypto? localCrypto;
  SdpCrypto? remoteCrypto;

  /// Profile of the negotiated `m=audio` line, kept in re-offers.
  String audioProfile = sdpProfileRtp;

  // RFC 4028 state.
  int? proposedSE;
  int? negotiatedSE;
  int? minSE;
  String? refresher; // 'uac' | 'uas'
  Timer? refreshTimer;
  Timer? expiryTimer;

  void cancelTimers() {
    refreshTimer?.cancel();
    refreshTimer = null;
    expiryTimer?.cancel();
    expiryTimer = null;
  }
}

class _SessionExpires {
  const _SessionExpires({this.expires, this.refresher});
  final int? expires;
  final String? refresher;
}

String? _paramOfHeader(String value, String name) {
  final lower = name.toLowerCase();
  for (final part in value.split(';')) {
    final eq = part.indexOf('=');
    if (eq <= 0) continue;
    if (part.substring(0, eq).trim().toLowerCase() == lower) {
      return part.substring(eq + 1).trim();
    }
  }
  return null;
}

/// RFC 3261 §17 UDP client-transaction retransmitter.
///
/// Fires the first retransmit after T1 (500 ms), then doubles the interval
/// (capped at T2=4 s for non-INVITE; uncapped for INVITE per Timer A).
/// Timer B/F (64*T1 = 32 s) fires [onTimeout] if no response cancels us.
class _Retransmitter {
  static const _t1Ms = 500;
  static const _t2Ms = 4000;
  static const _timeoutMs = 32000; // 64 * T1

  _Retransmitter({
    required this.raw,
    required this.sender,
    required this.onTimeout,
    required this.isInvite,
  }) {
    _arm(_t1Ms);
    _timeoutTimer = Timer(const Duration(milliseconds: _timeoutMs), () {
      cancel();
      onTimeout();
    });
  }

  final String raw;
  final void Function(String) sender;
  final void Function() onTimeout;
  final bool isInvite;

  int _intervalMs = _t1Ms;
  Timer? _retransmitTimer;
  Timer? _timeoutTimer;

  void _arm(int ms) {
    _intervalMs = ms;
    _retransmitTimer = Timer(Duration(milliseconds: ms), () {
      try {
        sender(raw);
      } catch (_) {
        // Transport gone (closed or failed): stop retransmitting.
        cancel();
        return;
      }
      final next = _intervalMs * 2;
      _arm(isInvite ? next : next.clamp(0, _t2Ms));
    });
  }

  void cancel() {
    _retransmitTimer?.cancel();
    _timeoutTimer?.cancel();
  }
}

/// One [SipUserAgent.watch] subscription.
class _BlfWatch {
  _BlfWatch({
    required this.target,
    required this.callId,
    required this.fromTag,
    required this.expires,
  });

  final String target;
  final String callId;
  final String fromTag;
  final int expires;
  int cseq = 0;
  String? toTag;
  String? remoteContact;
  String? lastRequestUri;
  int authAttempts = 0;
  Timer? refresh;
  BlfStatus? status;
}
