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
///   * RFC 3515 REFER (blind + attended transfer, both directions) with
///     RFC 3892 Referred-By and RFC 3891 INVITE-with-Replaces.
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
import 'transport.dart';
import 'video/video_codec.dart';
import 'video/video_session_platform.dart';

const _allowedMethods =
    'INVITE, ACK, CANCEL, BYE, MESSAGE, OPTIONS, NOTIFY, INFO, UPDATE, REFER';
const _supported = 'timer, replaces';
const _referTimeout = Duration(seconds: 90);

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

/// Progress of a REFER-based transfer involving this call.
enum TransferState { none, pending, completed, failed }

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

  TransferState transfer = TransferState.none;

  /// URI the call is being transferred to while [transfer] is not `none`.
  String? transferTarget;

  /// Id of the earlier call this one takes over from: the referred dialog
  /// when we act on a REFER, or the dialog named by an inbound Replaces.
  String? replacesCallId;

  /// Id of the held call this consultation call will complete a transfer
  /// for (see [SipUserAgent.startAttendedTransfer]).
  String? consultFor;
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

  String get aor => 'sip:$username@$domain';

  /// Backwards-compatible alias for older code that used `wsUri`.
  Uri get wsUri => serverUri;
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
    SipTransport Function(Uri serverUri)? transportFactory,
  }) : _rng = rng ?? Random.secure(),
       _digest = DigestClient(),
       _audioSinkFactory = audioSinkFactory,
       _publicMediaAddress = publicMediaAddress,
       _rtpPacketTap = rtpPacketTap,
       _transportFactory = transportFactory ?? SipTransport.forUri;

  final Random _rng;
  final DigestClient _digest;
  final AudioSink Function()? _audioSinkFactory;
  final SipTransport Function(Uri serverUri) _transportFactory;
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

  Stream<RegistrationState> get registrationStream => _registrationCtl.stream;
  Stream<SipCall> get callStream => _callCtl.stream;
  Stream<SipTextMessage> get messageStream => _messageCtl.stream;
  Stream<String> get logStream => _logCtl.stream;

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
    final transport = _transportFactory(account.serverUri);
    _transport = transport;
    _stateSub = transport.state.listen(_onTransportState);
    _msgSub = transport.messages.listen(_onMessage);
    await transport.connect();
    _register(expires: _registrationExpires);
  }

  Future<void> stop() async {
    _registerTimer?.cancel();
    _registerTimer = null;
    _keepAliveTimer?.cancel();
    _keepAliveTimer = null;
    for (final r in _retransmits.values) r.cancel();
    _retransmits.clear();
    for (final ctx in _calls.values.toList()) {
      ctx.cancelTimers();
    }
    if (_transport != null &&
        _account != null &&
        _regState == RegistrationState.registered) {
      try {
        _register(expires: 0);
      } catch (_) {}
    }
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
  }) => _startCall(
    target,
    withVideo: withVideo,
    videoEncoder: videoEncoder,
    videoDecoder: videoDecoder,
  );

  Future<SipCall?> _startCall(
    String target, {
    bool withVideo = false,
    VideoEncoder? videoEncoder,
    VideoDecoder? videoDecoder,
    Map<String, String> inviteHeaders = const {},
    _CallContext? referrer,
    String? replacesCallId,
    String? consultFor,
  }) async {
    final acc = _account;
    final tx = _transport;
    if (acc == null || tx == null || !tx.isConnected) return null;
    if (isWeb) {
      _log(
        'makeCall: rejected — RTP media (UDP) is not supported on web. '
        'Outgoing audio/video calls require a native build.',
      );
      return null;
    }
    final targetUri = _normaliseTarget(target, acc.domain);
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
    final body = video == null
        ? buildG711Offer(
            username: acc.username,
            localHost: _mediaLocalHost(),
            localPort: rtpPort,
            rtcpPort: media.localRtcpPort,
            sessionId: sdpSid,
            sessionVersion: sdpSid,
          )
        : buildAvOffer(
            username: acc.username,
            localHost: _mediaLocalHost(),
            audioPort: rtpPort,
            videoPort: videoPort,
            audioRtcpPort: media.localRtcpPort,
            sessionId: sdpSid,
            sessionVersion: sdpSid,
          );

    final extra = <String, String>{
      'Content-Type': 'application/sdp',
      // RFC 4028: advertise session timer support and propose interval.
      'Supported': _supported,
      'Session-Expires': '${acc.sessionExpires};refresher=uac',
      'Min-SE': '${acc.minSE}',
      ...inviteHeaders,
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
    ctx.inviteHeaders = inviteHeaders;
    ctx.referrer = referrer;
    ctx.call.replacesCallId = replacesCallId;
    ctx.call.consultFor = consultFor;
    _calls[callId] = ctx;
    _emitCall(ctx.call);
    _send(invite);
    return ctx.call;
  }

  /// Toggle whether mic input is dropped on the wire for [callId]. Returns
  /// the new muted state, or `null` if the call isn't active.
  bool? setMuted(String callId, bool muted) {
    final media = _calls[callId]?.media;
    if (media == null) return null;
    media.muted = muted;
    return media.muted;
  }

  /// Convenience: returns whether [callId] is currently muted, or `null`
  /// if the call has no active media.
  bool? isMuted(String callId) => _calls[callId]?.media?.muted;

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
    _sendReinvite(ctx);
    _emitCall(ctx.call);
    return ctx.held;
  }

  /// Whether [callId] is currently on hold.
  bool? isHeld(String callId) => _calls[callId]?.held;

  /// Blind transfer: REFER the peer of [callId] to [target]. Progress is
  /// reported through [SipCall.transfer]; the call is hung up once the
  /// peer reports success.
  bool transfer(String callId, String target) {
    final ctx = _calls[callId];
    final acc = _account;
    if (ctx == null || acc == null || ctx.call.state != CallState.active) {
      return false;
    }
    final uri = _normaliseTarget(target, acc.domain);
    _sendRefer(ctx, '<$uri>', uri);
    return true;
  }

  /// Attended transfer, step 1: hold [callId] and dial [target] as a
  /// consultation call. Finish with [attendedTransfer], or hang up the
  /// consultation call to abandon it.
  Future<SipCall?> startAttendedTransfer(String callId, String target) async {
    final ctx = _calls[callId];
    if (ctx == null || ctx.call.state != CallState.active) return null;
    if (!ctx.held) setHold(callId, true);
    return _startCall(target, consultFor: callId);
  }

  /// Attended transfer, step 2: REFER the peer of [callId] to the peer of
  /// [consultCallId] with a Replaces header so the two get bridged. Both
  /// calls are hung up once the peer reports success.
  bool attendedTransfer(String callId, String consultCallId) {
    final ctx = _calls[callId];
    final consult = _calls[consultCallId];
    final remoteTag = consult?.remoteTag;
    if (ctx == null ||
        consult == null ||
        remoteTag == null ||
        ctx.call.state != CallState.active ||
        consult.call.state != CallState.active) {
      return false;
    }
    final replaces = Replaces(
      callId: consultCallId,
      toTag: remoteTag,
      fromTag: consult.localTag,
    );
    final uri = consult.call.remoteParty;
    ctx.consultCallId = consultCallId;
    _sendRefer(
      ctx,
      '<$uri?Replaces=${Uri.encodeComponent(replaces.encode())}>',
      uri,
    );
    return true;
  }

  void hangup(String callId) {
    final ctx = _calls[callId];
    if (ctx == null) return;
    final acc = _account;
    if (acc == null) return;

    if (ctx.call.state == CallState.outgoingRinging) {
      final cancel = _buildRequest(
        method: 'CANCEL',
        requestUri: ctx.call.remoteParty,
        callId: callId,
        fromTag: ctx.localTag,
        cseq: ctx.cseq,
        branch: ctx.branch,
        target: ctx.call.remoteParty,
        account: acc,
        toTag: ctx.remoteTag,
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

  Future<void> answer(
    String callId, {
    VideoEncoder? videoEncoder,
    VideoDecoder? videoDecoder,
  }) async {
    final ctx = _calls[callId];
    if (ctx == null || ctx.call.state != CallState.incomingRinging) return;
    final acc = _account;
    if (acc == null) return;
    if (isWeb) {
      _log(
        'answer: rejected — RTP media (UDP) is not supported on web. '
        'Answering audio/video calls requires a native build.',
      );
      return;
    }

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
                )
              : buildG711Answer(
                  username: acc.username,
                  localHost: _mediaLocalHost(),
                  localPort: rtpPort,
                  remoteOffer: remoteAudio,
                  rtcpPort: media.localRtcpPort,
                  sessionId: ctx.sdpSessionId,
                  sessionVersion: ctx.bumpSdpVersion(),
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
          );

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
      try {
        await media.start(remoteAudio.toEndpoint());
      } catch (e) {
        _log('media: failed to start: $e');
      }
    }
    if (video != null && remoteVideo != null) {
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
    if (callId == null) return;
    final ctx = _calls[callId];
    if (ctx == null) return;

    if (cseqMethod == 'INVITE') {
      if (msg.toTag != null) ctx.remoteTag = msg.toTag;
      if (code >= 100 && code < 200) {
        if (code != 100) {
          ctx.call.state = CallState.outgoingRinging;
          _emitCall(ctx.call);
          _notifyReferrer(ctx, code, msg.reasonPhrase ?? '');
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
        if (!wasRefresh) {
          _notifyReferrer(ctx, code, msg.reasonPhrase ?? 'OK');
          _armSessionTimers(ctx);
          // Start mic + RTP from the peer's answer SDP.
          final answer = parseSdp(msg.body);
          final remoteAudio = answer.audio;
          final remoteVideo = answer.video;
          if (remoteAudio != null) {
            ctx.negotiatedAudioCodec = remoteAudio.codec;
            ctx.negotiatedDtmfPt = remoteAudio.telephoneEventPt;
            ctx.negotiatedDtmfRange = remoteAudio.telephoneEventRange;
          }
          final media = ctx.media;
          if (media != null && remoteAudio != null) {
            media.start(remoteAudio.toEndpoint()).catchError((e) {
              _log('media: failed to start: $e');
            });
          }
          final video = ctx.video;
          if (video != null && remoteVideo != null) {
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
      } else {
        _notifyReferrer(ctx, code, msg.reasonPhrase ?? '');
        _markEnded(ctx);
      }
    } else if (cseqMethod == 'BYE' || cseqMethod == 'CANCEL') {
      _markEnded(ctx);
    } else if (cseqMethod == 'REFER' && code >= 300) {
      _finishTransfer(ctx, TransferState.failed);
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
      case 'REFER':
        _onInboundRefer(msg);
        return;
      case 'NOTIFY':
        _onNotify(msg);
        return;
      case 'INFO':
        _send(_buildResponseFor(msg, 200, 'OK'));
        return;
      default:
        _send(
          _buildResponseFor(
            msg,
            405,
            'Method Not Allowed',
            extra: {'Allow': _allowedMethods},
          ),
        );
    }
  }

  void _onInboundInvite(SipMessage msg) {
    final callId = msg.callId;
    if (callId == null) return;

    // Re-INVITE within an existing dialog: treat as a session refresh.
    final existing = _calls[callId];
    if (existing != null && existing.call.state == CallState.active) {
      _absorbSessionExpiresFromRequest(existing, msg);

      // Detect peer-initiated hold/resume from the offer's media direction.
      // RFC 3264 §8.4: peer's `a=sendonly` / `a=inactive` puts us on hold.
      final offered = parseSdpAudio(msg.body);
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
      _armSessionTimers(existing);
      return;
    }
    if (existing != null) return;

    final replacesHdr = msg.header('Replaces');
    _CallContext? replaced;
    if (replacesHdr != null) {
      replaced = _findReplacedDialog(replacesHdr);
      if (replaced == null || replaced.call.state != CallState.active) {
        _send(_buildResponseFor(msg, 481, 'Call/Transaction Does Not Exist'));
        return;
      }
    }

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

    if (replaced == null) {
      _send(_buildResponseFor(msg, 180, 'Ringing', addToTag: localTag));
    }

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
    // RFC 3261 §12.1.1: UAS route set = Record-Route in forward order.
    final rrUas = msg.headersAll('Record-Route');
    if (rrUas.isNotEmpty) ctx.routeSet = rrUas.map(extractUri).toList();
    _calls[callId] = ctx;
    if (replaced != null) ctx.call.replacesCallId = replaced.call.id;
    _emitCall(ctx.call);
    if (replaced != null) _answerReplacing(ctx, replaced);
  }

  // ===========================================================================
  // REFER (RFC 3515) / Replaces (RFC 3891)
  // ===========================================================================

  void _sendRefer(_CallContext ctx, String referTo, String target) {
    final acc = _account;
    if (acc == null) return;
    final remote = ctx.remoteContact ?? ctx.call.remoteParty;
    final refer = _buildRequest(
      method: 'REFER',
      requestUri: remote,
      callId: ctx.call.id,
      fromTag: ctx.localTag,
      cseq: _nextCseq(),
      branch: _branch(),
      target: remote,
      account: acc,
      toTag: ctx.remoteTag,
      toDialogUri: ctx.call.remoteParty,
      routeSet: ctx.routeSet,
      extra: {'Refer-To': referTo, 'Referred-By': '<${acc.aor}>'},
    );
    ctx.call.transfer = TransferState.pending;
    ctx.call.transferTarget = target;
    _armReferTimer(ctx);
    _emitCall(ctx.call);
    _send(refer);
  }

  void _armReferTimer(_CallContext ctx) {
    ctx.referTimer?.cancel();
    ctx.referTimer = Timer(
      _referTimeout,
      () => _finishTransfer(ctx, TransferState.failed),
    );
  }

  void _finishTransfer(_CallContext ctx, TransferState result) {
    if (ctx.call.transfer != TransferState.pending) return;
    ctx.referTimer?.cancel();
    ctx.referTimer = null;
    final consultId = ctx.consultCallId;
    ctx.consultCallId = null;
    ctx.call.transfer = result;
    _emitCall(ctx.call);
    if (result != TransferState.completed) return;
    hangup(ctx.call.id);
    if (consultId != null) hangup(consultId);
  }

  void _onNotify(SipMessage msg) {
    final event = (msg.header('Event') ?? '').trim().toLowerCase();
    if (event != 'refer' && !event.startsWith('refer;')) {
      _send(_buildResponseFor(msg, 200, 'OK'));
      return;
    }
    final ctx = _calls[msg.callId];
    if (ctx == null) {
      _send(_buildResponseFor(msg, 481, 'Call/Transaction Does Not Exist'));
      return;
    }
    _send(_buildResponseFor(msg, 200, 'OK', addToTag: ctx.localTag));
    final status = _sipfragStatus(msg.body);
    final subState = (msg.header('Subscription-State') ?? '').trim();
    if (status != null && status >= 200 && status < 300) {
      _finishTransfer(ctx, TransferState.completed);
    } else if ((status != null && status >= 300) ||
        subState.toLowerCase().startsWith('terminated')) {
      _finishTransfer(ctx, TransferState.failed);
    } else if (ctx.call.transfer == TransferState.pending) {
      _armReferTimer(ctx);
    }
  }

  int? _sipfragStatus(String body) {
    final m = RegExp(r'^SIP/2\.0\s+(\d{3})').firstMatch(body.trim());
    return m == null ? null : int.tryParse(m.group(1)!);
  }

  Future<void> _onInboundRefer(SipMessage msg) async {
    final ctx = _calls[msg.callId];
    if (ctx == null || ctx.call.state != CallState.active) {
      _send(_buildResponseFor(msg, 481, 'Call/Transaction Does Not Exist'));
      return;
    }
    final referTo = msg.header('Refer-To');
    if (referTo == null) {
      _send(_buildResponseFor(msg, 400, 'Bad Request', addToTag: ctx.localTag));
      return;
    }
    final target = parseReferTo(referTo);
    _send(_buildResponseFor(msg, 202, 'Accepted', addToTag: ctx.localTag));
    ctx.call.transfer = TransferState.pending;
    ctx.call.transferTarget = target.uri;
    _emitCall(ctx.call);
    _sendReferNotify(ctx, 100, 'Trying', terminated: false);

    final call = await _startCall(
      target.uri,
      inviteHeaders: {
        'Referred-By': ?msg.header('Referred-By'),
        'Replaces': ?target.headers['replaces'],
      },
      referrer: ctx,
      replacesCallId: ctx.call.id,
    );
    if (call == null && _calls[msg.callId] == ctx) {
      ctx.call.transfer = TransferState.failed;
      _emitCall(ctx.call);
      _sendReferNotify(ctx, 503, 'Service Unavailable', terminated: true);
    }
  }

  void _notifyReferrer(_CallContext ctx, int code, String reason) {
    final referrer = ctx.referrer;
    if (referrer == null) return;
    final isFinal = code >= 200;
    if (isFinal) ctx.referrer = null;
    if (_calls[referrer.call.id] != referrer) return;
    if (isFinal) {
      referrer.call.transfer = code < 300
          ? TransferState.completed
          : TransferState.failed;
      _emitCall(referrer.call);
    }
    _sendReferNotify(referrer, code, reason, terminated: isFinal);
  }

  void _sendReferNotify(
    _CallContext ctx,
    int code,
    String reason, {
    required bool terminated,
  }) {
    final acc = _account;
    if (acc == null) return;
    final remote = ctx.remoteContact ?? ctx.call.remoteParty;
    _send(
      _buildRequest(
        method: 'NOTIFY',
        requestUri: remote,
        callId: ctx.call.id,
        fromTag: ctx.localTag,
        cseq: _nextCseq(),
        branch: _branch(),
        target: remote,
        account: acc,
        toTag: ctx.remoteTag,
        toDialogUri: ctx.call.remoteParty,
        routeSet: ctx.routeSet,
        extra: {
          'Event': 'refer',
          'Subscription-State': terminated
              ? 'terminated;reason=noresource'
              : 'active;expires=60',
          'Content-Type': 'message/sipfrag;version=2.0',
        },
        body: 'SIP/2.0 $code $reason\r\n',
      ),
    );
  }

  _CallContext? _findReplacedDialog(String header) {
    final r = Replaces.parse(header);
    if (r == null) return null;
    final ctx = _calls[r.callId];
    if (ctx == null || ctx.localTag != r.toTag || ctx.remoteTag != r.fromTag) {
      return null;
    }
    return ctx;
  }

  Future<void> _answerReplacing(_CallContext ctx, _CallContext replaced) async {
    await answer(ctx.call.id);
    if (ctx.call.state != CallState.active) return;
    if (_calls[replaced.call.id] == replaced) hangup(replaced.call.id);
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
      'Supported': _supported,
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
        'Supported': _supported,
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
      'Supported': _supported,
      'Session-Expires': '$newSE;refresher=uac',
      'Min-SE': '$newMin',
      ...ctx.inviteHeaders,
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
        'Allow': _allowedMethods,
        'Supported': _supported,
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
    final fromDisplay =
        account.displayName == null ? '' : '"${account.displayName}" ';
    final toUri =
        method == 'REGISTER' ? account.aor : (toDialogUri ?? target);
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
      if (method == 'INVITE') const MapEntry('Allow', _allowedMethods),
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
    if (code >= 200 && code < 300) {
      headers.add(const MapEntry('Allow', _allowedMethods));
    }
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
      'Supported': _supported,
      'Session-Expires':
          '${ctx.proposedSE ?? acc.sessionExpires};refresher=uac',
      'Min-SE': '${ctx.minSE ?? acc.minSE}',
      ...ctx.inviteHeaders,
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

  int _lastCseq = 0;

  int _nextCseq() {
    final now = DateTime.now().millisecondsSinceEpoch & 0x3fffffff;
    _lastCseq = now > _lastCseq ? now : _lastCseq + 1;
    return _lastCseq;
  }

  String _buildOfferSdp(SipAccount acc) {
    // Backwards-compatible offer used when no MediaSession is bound
    // (re-INVITE refresh paths). Real port/codec come from MediaSession
    // when one exists.
    return buildG711Offer(
      username: acc.username,
      localHost: _mediaLocalHost(),
      localPort: 0,
    );
  }

  /// Hold-aware variant: uses the call's bound RTP port if available and
  /// flips `a=sendonly` while the call is on hold so the peer knows to
  /// stop sending audio.
  String _buildOfferSdpForCall(_CallContext ctx, SipAccount acc) {
    final media = ctx.media;
    final port = media?.localPort ?? 0;
    final rtcp = media?.localRtcpPort;
    return buildG711Offer(
      username: acc.username,
      localHost: _mediaLocalHost(),
      localPort: port,
      rtcpPort: rtcp,
      direction: ctx.held ? SdpDirection.sendonly : SdpDirection.sendrecv,
      sessionId: ctx.sdpSessionId,
      sessionVersion: ctx.bumpSdpVersion(),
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
    );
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
    final m = RegExp(r'branch=([^\s;,>]+)', caseSensitive: false)
        .firstMatch(viaHeader);
    return m?.group(1);
  }

  void _markEnded(_CallContext ctx) {
    _notifyReferrer(ctx, 487, 'Request Terminated');
    ctx.cancelTimers();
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

  /// True once a hold re-INVITE has been sent and 200-OK confirmed (or
  /// optimistically, while the re-INVITE is in flight).
  bool held = false;

  Map<String, String> inviteHeaders = const {};
  _CallContext? referrer;
  Timer? referTimer;
  String? consultCallId;

  /// Codec we agreed to use after the initial offer/answer. Used when a
  /// peer-initiated re-INVITE arrives so we re-emit an answer that's a
  /// strict intersection (RFC 3264 §8) instead of a fresh full menu.
  G711Variant? negotiatedAudioCodec;

  /// Telephone-event PT and fmtp range carried alongside [negotiatedAudioCodec].
  int? negotiatedDtmfPt;
  String? negotiatedDtmfRange;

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
    referTimer?.cancel();
    referTimer = null;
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
    _timeoutTimer = Timer(
      const Duration(milliseconds: _timeoutMs),
      () { cancel(); onTimeout(); },
    );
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
      sender(raw);
      final next = _intervalMs * 2;
      _arm(isInvite ? next : next.clamp(0, _t2Ms));
    });
  }

  void cancel() {
    _retransmitTimer?.cancel();
    _timeoutTimer?.cancel();
  }
}
