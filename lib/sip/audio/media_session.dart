/// Media plane for SIP calls.
///
/// * Opens a UDP socket on an ephemeral local port (the RTP port that goes
///   into our SDP offer/answer).
/// * Captures microphone audio via `record` (16-bit signed PCM,
///   cross-platform: Windows / macOS / Linux / Android / iOS / Web).
/// * Down-samples to 8 kHz mono if the device gave us a higher rate.
/// * Encodes 20 ms frames (160 samples) with G.711 (μ-law or A-law).
/// * Builds RTP packets via `rtp.dart` and sends them to the remote
///   IP/port learned from the peer's SDP.
/// * Receives RTP and exposes a stream of decoded Int16 PCM frames so a
///   future playback engine can render them. Playback itself is wired
///   through the [AudioSink] passed in the constructor (defaults to
///   [NullAudioSink], which discards everything — useful for tests).
library;

import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:dart_quiche/dart_quiche.dart'
    show EcdsaCert, generateSelfSignedP256Cert;
import 'package:dart_quiche/roq.dart';
import 'package:record/record.dart';

import '../srtp/srtp.dart';

import 'audio_sink.dart';
import 'g711.dart';
import 'jitter_buffer.dart';
import 'rtcp.dart';
import 'rtp.dart';
import 'rtp_stats.dart';
import 'rtp_types.dart';
import 'udp_send_queue.dart';

export 'rtp_types.dart';

/// 20 ms RTP packetisation at 8 kHz = 160 samples per frame.
const int _g711FrameSamples = 160;
const int _g711ClockRate = 8000;

/// Default RTCP report interval. RFC 3550 §6.2 suggests dynamic intervals
/// based on session bandwidth; for a unicast 2-party G.711 call a fixed
/// 5 s cadence is well within the recommended bounds.
const Duration _rtcpInterval = Duration(seconds: 5);

/// RFC 4733 DTMF events use a 4-byte payload (event, end+volume, duration).
const int _dtmfPayloadBytes = 4;
const int _dtmfTickSamples = 160; // one G.711 frame == 20 ms

final Random _rng = Random.secure();

class MediaSession {
  MediaSession({
    String? cname,
    AudioSink? sink,
    int jitterTargetFrames = 3,
    int jitterMaxFrames = 12,
    RtpPacketTap? packetTap,
    int packetTapHead = 5,
    int packetTapEvery = 250,
  }) : cname = cname ?? _defaultCname(),
       _sink = sink ?? const NullAudioSink(),
       _jitterTargetFrames = jitterTargetFrames,
       _jitterMaxFrames = jitterMaxFrames,
       _packetTap = packetTap,
       _packetTapHead = packetTapHead,
       _packetTapEvery = packetTapEvery;

  /// CNAME advertised in SDES. Stable for the life of this session.
  final String cname;

  RawDatagramSocket? _socket;
  RawDatagramSocket? _rtcpSocket;

  /// RTP over QUIC to the peer, when its SDP was `QUIC/RTP/AVP`: the RTP
  /// socket carries the QUIC connection, and RTP and RTCP go inside it.
  RoqSession? _roq;
  String _bindAddress = '0.0.0.0';

  /// The RTP over QUIC connection is up (media flows), when used.
  bool get roqConnected => _roq?.connected ?? false;

  /// This app's RoQ client certificate (self-signed, made once): the
  /// PBX lets only its holder in, by the fingerprint in our SDP.
  static final EcdsaCert _roqCert = generateSelfSignedP256Cert();

  /// `a=fingerprint` of [_roqCert] (`sha-256 AB:CD:...`) for our SDP.
  String get roqLocalFingerprint => roqFingerprint(_roqCert);

  /// Other RTP sessions (video) on the RoQ connection, by flow.
  final Map<int, void Function(Uint8List packet)> _roqFlows = {};

  /// Carries another RTP session (video) on this call's RTP over QUIC
  /// connection as flow [flowId]: its packets go to [onPacket], and the
  /// function returned sends (false while the connection isn't up).
  bool Function(Uint8List packet) attachRoqFlow(
    int flowId,
    void Function(Uint8List packet) onPacket,
  ) {
    _roqFlows[flowId] = onPacket;
    return (p) => _roq?.sendPacket(flowId, p) ?? false;
  }

  /// Statistics of the RoQ connection (rate estimate, RTT, drops), for
  /// rate adaptation; `null` without RoQ.
  ({int? sendRateBps, Duration? rtt, int dropped})? get roqStats {
    final roq = _roq;
    if (roq == null) return null;
    return (
      sendRateBps: roq.sendRateEstimate,
      rtt: roq.rtt,
      dropped: roq.datagramsDropped,
    );
  }

  // Back-to-back sends (several frames per mic chunk, DTMF end packets)
  // are queued instead of lost; see [UdpSendQueue].
  UdpSendQueue? _rtpOut;
  UdpSendQueue? _rtcpOut;
  StreamSubscription<RawSocketEvent>? _rtcpSub;
  InternetAddress? _remoteAddr;
  InternetAddress? _remoteRtcpAddr;
  RtpEndpoint? _remote;
  AudioRecorder? _recorder;
  StreamSubscription<Uint8List>? _micSub;
  StreamSubscription<RawSocketEvent>? _socketSub;
  RtpState? _state;
  G711Variant _codec = G711Variant.pcmu;
  int _rtpTimestamp = 0;
  int _captureSampleRate = 8000;
  Timer? _rtcpTimer;

  /// Set true when the next outbound audio packet should carry the marker
  /// bit (start of a talkspurt, RFC 3551 §4.1).
  bool _markNextPacket = false;

  /// True once we've locked the remote RTP source/port from the first
  /// inbound packet (symmetric RTP, RFC 4961).
  bool _symmetricLocked = false;

  /// The remote endpoint as signalled in SDP (before symmetric latching).
  RtpEndpoint? get signalledRemote => _signalled;
  RtpEndpoint? _signalled;

  /// SSRC of the last inbound packet; a change restarts the jitter buffer.
  int? _sourceSsrc;

  /// The source before [retarget]: its in-flight packets must not latch
  /// symmetric RTP back onto it, nor play.
  ({InternetAddress address, int port, int ssrc})? _staleSource;
  ({InternetAddress address, int port})? _latchedFrom;

  /// Stats used to populate SR/RR.
  final RtpStats stats = RtpStats();

  /// When true, mic input is dropped before RTP encoding (audio still
  /// flows in the receive direction).
  bool muted = false;

  /// SDES-SRTP keys for this stream, or null for plain RTP. Every RTP,
  /// RTCP and DTMF packet is protected with it, and inbound packets that
  /// fail authentication or replay checks are dropped.
  SrtpSession? srtp;

  /// Inbound packets dropped by [srtp] (bad tag, replay, not SRTP).
  int get srtpRejected => _srtpRejected;
  int _srtpRejected = 0;

  /// Where decoded inbound PCM goes for playback. The default sink is a
  /// no-op so the signalling-only behaviour is preserved unless the host
  /// app provides a real one.
  final AudioSink _sink;
  AudioSink get sink => _sink;

  final int _jitterTargetFrames;
  final int _jitterMaxFrames;
  JitterBuffer? _jitter;
  Timer? _jitterTick;

  /// Wire-level packet tap (optional). See [RtpPacketTap].
  final RtpPacketTap? _packetTap;
  final int _packetTapHead;
  final int _packetTapEvery;
  int _rtpOutCount = 0;
  int _rtpInCount = 0;
  int _rtcpOutCount = 0;
  int _rtcpInCount = 0;

  bool _shouldTap(int n, int head, int every) =>
      n < head || (every > 0 && n % every == 0);

  /// Diagnostic snapshot of the current playout buffer.
  ({int buffered, int played, int lateDrops, int overflowDrops})
  get jitterStats {
    final j = _jitter;
    return (
      buffered: j?.length ?? 0,
      played: j?.playedFrames ?? 0,
      lateDrops: j?.lateDrops ?? 0,
      overflowDrops: j?.overflowDrops ?? 0,
    );
  }

  static String _defaultCname() {
    final r = DateTime.now().microsecondsSinceEpoch.toRadixString(16);
    return 'flutter_sip_ua-$r@local';
  }

  /// Buffer of accumulated mic samples (Int16) waiting to fill a 160-sample
  /// G.711 frame after downsampling.
  final List<int> _pcmAccum = <int>[];

  /// Stream of decoded inbound PCM frames (8 kHz, mono, signed 16-bit).
  final _incomingPcmCtl = StreamController<Int16List>.broadcast();
  Stream<Int16List> get incomingPcm => _incomingPcmCtl.stream;

  /// Local RTP port to advertise in SDP. Available after [bindLocalPort].
  int get localPort => _socket?.port ?? 0;

  /// Local RTCP port. By RFC 3550 convention this is `localPort + 1`.
  int get localRtcpPort => _rtcpSocket?.port ?? 0;

  /// Bind RTP + RTCP sockets and return the RTP port. RTCP is bound on the
  /// next odd port if available; otherwise on whatever port the OS gives.
  Future<int> bindLocalPort({String bindAddress = '0.0.0.0'}) async {
    if (_socket != null) return _socket!.port;
    _bindAddress = bindAddress;
    final addr = InternetAddress(bindAddress);

    // Try to grab an even RTP port whose +1 is free, retrying a handful
    // of times before falling back to whatever the OS hands us.
    RawDatagramSocket? rtp;
    RawDatagramSocket? rtcp;
    for (var i = 0; i < 8; i++) {
      final candidate = await RawDatagramSocket.bind(addr, 0);
      final port = candidate.port;
      if (port.isEven) {
        try {
          rtcp = await RawDatagramSocket.bind(addr, port + 1);
          rtp = candidate;
          break;
        } catch (_) {
          candidate.close();
          continue;
        }
      } else {
        candidate.close();
      }
    }
    rtp ??= await RawDatagramSocket.bind(addr, 0);
    rtcp ??= await RawDatagramSocket.bind(addr, 0);

    _socket = rtp;
    _rtcpSocket = rtcp;
    _rtpOut = UdpSendQueue(rtp);
    _rtcpOut = UdpSendQueue(rtcp);
    _socketSub = _socket!.listen(_onSocketEvent);
    _rtcpSub = _rtcpSocket!.listen(_onRtcpEvent);
    return _socket!.port;
  }

  /// Wire up the remote endpoint and start sending RTP from the mic.
  ///
  /// Requires [bindLocalPort] to have been called first. Requests
  /// microphone permission on Android/iOS.
  Future<void> start(RtpEndpoint remote) async {
    final socket = _socket;
    if (socket == null) {
      throw StateError('Call bindLocalPort() before start()');
    }
    _remote = remote;
    _signalled = remote;
    _codec = remote.codec;
    try {
      _remoteAddr = InternetAddress(remote.host);
    } catch (_) {
      final list = await InternetAddress.lookup(remote.host);
      if (list.isEmpty) {
        throw SocketException('Cannot resolve ${remote.host}');
      }
      _remoteAddr = list.first;
    }
    _remoteRtcpAddr = _remoteAddr;
    if (remote.roq) _startRoq(remote);

    _state = RtpState(
      // RFC 3550 §8.1: SSRC must be random; §5.1: initial seq must be random
      // (security recommendation — makes off-path injection harder).
      ssrc: _rng.nextInt(0xFFFFFFFF),
      payloadType: _codec.payloadType,
      initialSequenceNumber: _rng.nextInt(0xFFFF),
    );
    // RFC 3550 §5.1: initial RTP timestamp must also be random.
    _rtpTimestamp = _rng.nextInt(0xFFFFFFFF);
    // First audio packet of the session marks the start of a talkspurt
    // (RFC 3551 §4.1). Reset on every start() so a re-INVITE that restarts
    // media also re-marks.
    _markNextPacket = true;

    // Spin up the playout buffer. Even with a NullAudioSink this gives
    // useful diagnostics via [jitterStats].
    _jitter = JitterBuffer(
      sink: _sink,
      targetFrames: _jitterTargetFrames,
      maxFrames: _jitterMaxFrames,
    );
    // Pump the clock at the packetisation interval so playback continues
    // through brief network gaps.
    _jitterTick = Timer.periodic(
      const Duration(milliseconds: 20),
      (_) => _jitter?.tick(),
    );

    // Permission gate. `record` handles platform specifics for us.
    final recorder = AudioRecorder();
    _recorder = recorder;
    if (!await recorder.hasPermission()) {
      _packetTap?.call(
        RtpFlow.rtpOut,
        'mic ERROR: microphone permission denied',
      );
      throw StateError('Microphone permission denied');
    }

    // Try to capture at 8 kHz directly; if the platform forces another
    // rate we'll downsample on the fly.
    Stream<Uint8List> stream;
    try {
      stream = await recorder.startStream(
        const RecordConfig(
          encoder: AudioEncoder.pcm16bits,
          sampleRate: _g711ClockRate,
          numChannels: 1,
        ),
      );
    } catch (e) {
      _packetTap?.call(RtpFlow.rtpOut, 'mic ERROR: startStream failed: $e');
      rethrow;
    }
    // record honours the requested rate when the platform supports it; if
    // it falls back, our manual downsampler takes over.
    _captureSampleRate = _g711ClockRate;
    _packetTap?.call(
      RtpFlow.rtpOut,
      'mic START: requested ${_g711ClockRate}Hz mono pcm16',
    );
    _micSub = stream.listen(
      _onMicChunk,
      onError: (Object e) {
        _packetTap?.call(RtpFlow.rtpOut, 'mic ERROR: $e');
      },
    );

    // Schedule RTCP. Per RFC 3550 §6.3.2 the initial transmission is
    // randomized to half the deterministic interval so multiple endpoints
    // joining simultaneously don't synchronise their reports.
    _rtcpTimer?.cancel();
    final firstDelay = Duration(
      milliseconds: (_rtcpInterval.inMilliseconds * (0.5 + _rng.nextDouble()))
          .round(),
    );
    _rtcpTimer = Timer(firstDelay, () {
      _sendRtcpReport();
      _rtcpTimer = Timer.periodic(_rtcpInterval, (_) => _sendRtcpReport());
    });
  }

  /// Send to a new remote endpoint on a started session, e.g. after a
  /// re-INVITE moved the peer (a transfer). Keeps the mic, sockets and
  /// SSRC; symmetric RTP latches again onto the new peer's packets.
  Future<void> retarget(RtpEndpoint remote) async {
    final state = _state;
    if (_socket == null || state == null) return;
    InternetAddress addr;
    try {
      addr = InternetAddress(remote.host);
    } catch (_) {
      final list = await InternetAddress.lookup(remote.host);
      if (list.isEmpty) {
        throw SocketException('Cannot resolve ${remote.host}');
      }
      addr = list.first;
    }
    final roq = _roq;
    final sameServer =
        remote.roq &&
        roq != null &&
        roq.peer != null &&
        addr == _remoteAddr &&
        remote.port == _remote?.port;
    _remote = remote;
    _signalled = remote;
    _remoteAddr = addr;
    _remoteRtcpAddr = addr;
    if (!sameServer) {
      // A new RoQ server, or none: the old connection is done.
      roq?.close();
      _roq = null;
      if (remote.roq) _startRoq(remote);
    }
    if (remote.codec != _codec) {
      _codec = remote.codec;
      _state = RtpState(
        ssrc: state.ssrc,
        payloadType: _codec.payloadType,
        initialSequenceNumber: state.seq,
      );
    }
    _symmetricLocked = false;
    final latched = _latchedFrom;
    final ssrc = _sourceSsrc;
    _staleSource = latched == null || ssrc == null
        ? null
        : (address: latched.address, port: latched.port, ssrc: ssrc);
    _markNextPacket = true;
  }

  void _startRoq(RtpEndpoint remote) {
    final pin = remote.roqFingerprint == null
        ? null
        : roqFingerprintDigest(remote.roqFingerprint!);
    if (pin == null) {
      _packetTap?.call(
        RtpFlow.rtpOut,
        'roq ERROR: no usable a=fingerprint for ${remote.host}:${remote.port}',
      );
      throw StateError('RTP over QUIC needs a SHA-256 a=fingerprint');
    }
    final roq = _roq = RoqSession.client(
      server: (address: _remoteAddr!, port: remote.port),
      send: (d, a, p) => _rtpOut?.send(d, a, p),
      pinnedCertSha256: pin,
      clientCertificate: _roqCert,
    );
    roq
      ..onPacket = ((flow, p) {
        if (flow == 0) {
          _onRoqPacket(p);
        } else {
          _roqFlows[flow]?.call(p);
        }
      })
      ..onConnected = () {
        _packetTap?.call(
          RtpFlow.rtpOut,
          'roq CONNECTED ${remote.host}:${remote.port}',
        );
      }
      ..onClosed = (why) {
        _packetTap?.call(RtpFlow.rtpOut, 'roq CLOSED: $why');
      }
      ..start();
  }

  /// Moves RTP over QUIC to a new socket after the device's network
  /// changed: the server follows the connection to its new address
  /// (RFC 9000 §9), so the call's audio carries on. No-op for plain RTP,
  /// whose peer latches onto the new source by itself.
  Future<void> rebindNetwork() async {
    final roq = _roq;
    final old = _socket;
    if (roq == null || old == null) return;
    final socket = await RawDatagramSocket.bind(
      InternetAddress(_bindAddress),
      0,
    );
    if (!identical(_socket, old)) {
      socket.close();
      return;
    }
    await _socketSub?.cancel();
    _rtpOut?.clear();
    _socket = socket;
    _rtpOut = UdpSendQueue(socket);
    _socketSub = socket.listen(_onSocketEvent);
    old.close();
    roq.pathChanged();
  }

  /// Stop mic capture and close the RTP/RTCP sockets, sending RTCP BYE.
  Future<void> stop() async {
    _rtcpTimer?.cancel();
    _rtcpTimer = null;
    _jitterTick?.cancel();
    _jitterTick = null;
    final jitter = _jitter;
    _jitter = null;
    if (jitter != null) {
      await jitter.close();
    }
    await _micSub?.cancel();
    _micSub = null;
    final recorder = _recorder;
    _recorder = null;
    if (recorder != null) {
      try {
        await recorder.stop();
      } catch (_) {}
      try {
        await recorder.dispose();
      } catch (_) {}
    }
    try {
      await _sink.close();
    } catch (_) {}

    // Best-effort BYE before tearing down RTCP.
    try {
      _sendRtcpBye();
    } catch (_) {}

    _roq?.close();
    _roq = null;

    await _rtcpSub?.cancel();
    _rtcpSub = null;
    _rtcpOut?.clear();
    _rtcpOut = null;
    _rtcpSocket?.close();
    _rtcpSocket = null;

    await _socketSub?.cancel();
    _socketSub = null;
    _rtpOut?.clear();
    _rtpOut = null;
    _socket?.close();
    _socket = null;
    _remoteAddr = null;
    _remoteRtcpAddr = null;
    _remote = null;
    _signalled = null;
    _sourceSsrc = null;
    _staleSource = null;
    _latchedFrom = null;
    _state = null;
    _symmetricLocked = false;
    _pcmAccum.clear();
  }

  // ---------------------------------------------------------------------------
  // Mic → G.711 → RTP
  // ---------------------------------------------------------------------------

  void _onMicChunk(Uint8List bytes) {
    if (bytes.isEmpty) return;
    final samples = _bytesToInt16(bytes);
    final downsampled = _captureSampleRate == _g711ClockRate
        ? samples
        : _downsample(samples, _captureSampleRate, _g711ClockRate);

    _pcmAccum.addAll(downsampled);

    while (_pcmAccum.length >= _g711FrameSamples) {
      final frame = Int16List.fromList(_pcmAccum.sublist(0, _g711FrameSamples));
      _pcmAccum.removeRange(0, _g711FrameSamples);
      _emitFrame(frame);
    }
  }

  void _emitFrame(Int16List pcm) {
    if (muted) return;
    if (_dtmfActive) {
      // No audio while an event plays (RFC 4733 §2.5.1.1); its clock runs
      // on, so the next frame follows the event's end.
      _rtpTimestamp = (_rtpTimestamp + _g711FrameSamples) & 0xFFFFFFFF;
      return;
    }
    final payload = _codec == G711Variant.pcmu
        ? G711.encodeUlaw(pcm)
        : G711.encodeAlaw(pcm);

    final state = _state;
    final socket = _socket;
    final addr = _remoteAddr;
    final remote = _remote;
    if (state == null || socket == null || addr == null || remote == null) {
      return;
    }
    final pkt = makeRtpPacket(
      state,
      payload,
      _rtpTimestamp & 0xFFFFFFFF,
      marker: _markNextPacket,
    );
    _sendRtp(pkt, addr, remote.port);
    _maybeTapOutbound(state, payload.length, marker: _markNextPacket);
    _markNextPacket = false;
    stats.onSent(payload.length, _rtpTimestamp & 0xFFFFFFFF);
    _rtpTimestamp = (_rtpTimestamp + _g711FrameSamples) & 0xFFFFFFFF;
  }

  // ---------------------------------------------------------------------------
  // RTP receive
  // ---------------------------------------------------------------------------

  void _onSocketEvent(RawSocketEvent ev) {
    if (ev == RawSocketEvent.write) {
      _rtpOut?.flush();
      return;
    }
    if (ev != RawSocketEvent.read) return;
    final s = _socket;
    if (s == null) return;
    final dg = s.receive();
    if (dg == null) return;
    final roq = _roq;
    if (roq != null) {
      roq.receive(dg.data, dg.address, dg.port);
      return;
    }
    _onRtp(dg.data, dg.address, dg.port);
  }

  /// A packet from the RoQ connection: RTCP (RFC 5761 packet types) or
  /// RTP.
  void _onRoqPacket(Uint8List p) {
    final addr = _remoteAddr;
    final remote = _remote;
    if (addr == null || remote == null) return;
    if (p.length >= 8 && p[1] >= 192 && p[1] <= 223) {
      _onRtcp(p);
    } else {
      _onRtp(p, addr, remote.port);
    }
  }

  void _onRtp(Uint8List raw, InternetAddress from, int fromPort) {
    final dg = (data: raw, address: from, port: fromPort);
    final data = _unprotect(dg.data, rtcp: false);
    if (data == null) return;
    final pkt = parseRtp(data);
    if (pkt == null) return;
    final stale = _staleSource;
    if (stale != null &&
        pkt.ssrc == stale.ssrc &&
        dg.port == stale.port &&
        dg.address == stale.address) {
      return;
    }
    if (pkt.ssrc != _sourceSsrc) {
      if (_sourceSsrc != null) _jitter?.restart();
      _sourceSsrc = pkt.ssrc;
    }

    // Symmetric RTP: snap onto the actual source address/port observed for
    // the first valid inbound packet so NATs that rewrite the public port
    // are handled transparently (RFC 4961).
    if (!_symmetricLocked && _roq == null) {
      _remoteAddr = dg.address;
      final r = _remote;
      if (r != null && dg.port != r.port) {
        _remote = RtpEndpoint(
          host: r.host,
          port: dg.port,
          codec: r.codec,
          rtcpPort: r.rtcpPort,
          telephoneEventPt: r.telephoneEventPt,
        );
      }
      _remoteRtcpAddr = dg.address;
      _symmetricLocked = true;
      _latchedFrom = (address: dg.address, port: dg.port);
      _staleSource = null;
    }

    stats.onReceived(pkt, _g711ClockRate);
    _maybeTapInbound(pkt, dg.data.length);
    final variant = G711Variant.fromPayloadType(pkt.payloadType);
    if (variant == null) return; // ignore non-G.711 (e.g. DTMF telephone-event)
    final pcm = variant == G711Variant.pcmu
        ? G711.decodeUlaw(pkt.payload)
        : G711.decodeAlaw(pkt.payload);
    if (!_incomingPcmCtl.isClosed) {
      _incomingPcmCtl.add(pcm);
    }
    _jitter?.push(
      pkt.sequenceNumber,
      PcmFrame(pcm: pcm, sampleRate: _g711ClockRate, timestamp: pkt.timestamp),
    );
  }

  // ---------------------------------------------------------------------------
  // Helpers
  // ---------------------------------------------------------------------------

  void _sendRtp(Uint8List packet, InternetAddress addr, int port) {
    final s = srtp;
    final out = s == null ? packet : s.outbound.protectRtp(packet);
    final roq = _roq;
    if (roq != null) {
      roq.sendPacket(0, out);
      return;
    }
    _rtpOut!.send(out, addr, port);
  }

  void _sendRtcp(Uint8List packet, InternetAddress addr) {
    final s = srtp;
    final roq = _roq;
    if (roq != null) {
      roq.sendPacket(0, s == null ? packet : s.outbound.protectRtcp(packet));
      return;
    }
    _rtcpOut!.send(
      s == null ? packet : s.outbound.protectRtcp(packet),
      addr,
      _remoteRtcpPort,
    );
  }

  /// [data] as plain (S)RTP(C)P, or null when SRTP rejects it.
  Uint8List? _unprotect(Uint8List data, {required bool rtcp}) {
    final s = srtp;
    if (s == null) return data;
    final clear = rtcp
        ? s.inbound.unprotectRtcp(data)
        : s.inbound.unprotectRtp(data);
    if (clear == null) {
      if (_shouldTap(_srtpRejected, _packetTapHead, _packetTapEvery) &&
          data.length >= 12) {
        final bd = ByteData.sublistView(data);
        _packetTap?.call(
          rtcp ? RtpFlow.rtcpIn : RtpFlow.rtpIn,
          'srtp REJECT n=$_srtpRejected '
          '${rtcp ? 'ssrc=0x${bd.getUint32(4).toRadixString(16)}' : 'seq=${bd.getUint16(2)} ssrc=0x${bd.getUint32(8).toRadixString(16)}'} '
          'bytes=${data.length}',
        );
      }
      _srtpRejected++;
    }
    return clear;
  }

  /// Treat raw little-endian PCM bytes from `record` as Int16.
  static Int16List _bytesToInt16(Uint8List bytes) {
    final n = bytes.length & ~1; // drop trailing odd byte if any
    final out = Int16List(n ~/ 2);
    final bd = ByteData.sublistView(bytes, 0, n);
    for (var i = 0, j = 0; i < n; i += 2, j++) {
      out[j] = bd.getInt16(i, Endian.little);
    }
    return out;
  }

  /// Crude linear-interpolation downsampler (e.g. 16k/44.1k → 8k). Adequate
  /// for narrowband G.711 telephony; replace with a proper polyphase filter
  /// if you need higher fidelity.
  static List<int> _downsample(List<int> input, int srcRate, int dstRate) {
    if (srcRate == dstRate || input.isEmpty) return input;
    final ratio = srcRate / dstRate;
    final outLen = (input.length / ratio).floor();
    final out = List<int>.filled(outLen, 0);
    for (var i = 0; i < outLen; i++) {
      final srcIdx = i * ratio;
      final i0 = srcIdx.floor();
      final i1 = (i0 + 1).clamp(0, input.length - 1);
      final t = srcIdx - i0;
      final v = (input[i0] * (1 - t) + input[i1] * t).round();
      out[i] = v.clamp(-32768, 32767);
    }
    return out;
  }

  // ---------------------------------------------------------------------------
  // RTCP
  // ---------------------------------------------------------------------------

  /// RTCP port the peer is listening on. Either taken from SDP `a=rtcp:`,
  /// or RFC 3550 §11's default of `port + 1`.
  int get _remoteRtcpPort => _remote?.rtcpPort ?? 0;

  void _onRtcpEvent(RawSocketEvent ev) {
    if (ev == RawSocketEvent.write) {
      _rtcpOut?.flush();
      return;
    }
    if (ev != RawSocketEvent.read) return;
    final s = _rtcpSocket;
    if (s == null) return;
    final dg = s.receive();
    if (dg == null) return;
    _onRtcp(dg.data);
  }

  void _onRtcp(Uint8List raw) {
    final data = _unprotect(raw, rtcp: true);
    if (data == null) return;
    final packets = parseRtcp(data);
    _maybeTapRtcpInbound(packets, raw.length);
    for (final p in packets) {
      if (p is RtcpSr) {
        final mid = ntpMiddle32(p.report.ntpSeconds, p.report.ntpFraction);
        stats.onSenderReport(mid);
      }
      // RR / SDES / BYE are accepted silently; remote BYE means the peer
      // is tearing the call down — the SIP layer's BYE will handle the
      // session lifecycle, so no action needed here.
    }
  }

  void _sendRtcpReport() {
    final rtcp = _rtcpSocket;
    final addr = _remoteRtcpAddr ?? _remoteAddr;
    final state = _state;
    if (rtcp == null || addr == null || state == null) return;
    if (_remoteRtcpPort == 0) return;

    final ssrc = state.ssrc;
    final reports = <ReportBlock>[];
    if (stats.hasInbound && stats.remoteSsrc != null) {
      reports.add(
        ReportBlock(
          ssrc: stats.remoteSsrc!,
          fractionLost: stats.fractionLostSinceLastReport(),
          cumulativeLost: stats.cumulativeLost,
          extendedHighestSeq: stats.extendedHighestSeq,
          jitter: stats.jitter,
          lastSr: stats.lastSrMiddle32,
          delaySinceLastSr: stats.delaySinceLastSr,
        ),
      );
    }

    Uint8List head;
    if (stats.sentPackets > 0) {
      final ntp = unixMicrosToNtp(
        stats.lastSendUnixMicros == 0
            ? DateTime.now().microsecondsSinceEpoch
            : stats.lastSendUnixMicros,
      );
      head = SenderReport(
        ssrc: ssrc,
        ntpSeconds: ntp.seconds,
        ntpFraction: ntp.fraction,
        rtpTimestamp: stats.lastSentRtpTimestamp,
        packetCount: stats.sentPackets,
        octetCount: stats.sentOctets,
        reports: reports,
      ).toBytes();
    } else {
      head = ReceiverReport(ssrc: ssrc, reports: reports).toBytes();
    }

    final sdes = SourceDescription(
      chunks: [SdesChunk(ssrc: ssrc, cname: cname)],
    ).toBytes();

    final compound = Uint8List(head.length + sdes.length)
      ..setRange(0, head.length, head)
      ..setRange(head.length, head.length + sdes.length, sdes);
    _sendRtcp(compound, addr);
    _maybeTapRtcpOutbound(
      compound.length,
      sender: stats.sentPackets > 0,
      reportBlocks: reports.length,
    );
  }

  void _sendRtcpBye() {
    final rtcp = _rtcpSocket;
    final addr = _remoteRtcpAddr ?? _remoteAddr;
    final state = _state;
    if (rtcp == null || addr == null || state == null) return;
    if (_remoteRtcpPort == 0) return;
    final bye = GoodBye(sources: [state.ssrc]).toBytes();
    _sendRtcp(bye, addr);
  }

  // ---------------------------------------------------------------------------
  // RFC 4733 DTMF (telephone-event)
  // ---------------------------------------------------------------------------

  /// Send a DTMF digit to the peer if RFC 4733 was negotiated. The digit is
  /// streamed as `(duration / 20ms)` packets with the marker bit set on the
  /// first packet, then 3 end-of-event packets per RFC 4733 §2.5.1.3.
  ///
  /// `digit` accepts 0–9, *, #, and A–D. Throws [ArgumentError] otherwise.
  /// Silently no-ops if media isn't running or the peer didn't offer DTMF.
  Future<void> sendDtmf(
    String digit, {
    Duration duration = const Duration(milliseconds: 200),
    int volume = 10,
  }) async {
    final state = _state;
    final socket = _socket;
    final addr = _remoteAddr;
    final remote = _remote;
    if (state == null || socket == null || addr == null || remote == null) {
      return;
    }
    final pt = remote.telephoneEventPt;
    if (pt == null) return;

    final event = _dtmfEvent(digit);
    if (_dtmfActive) return; // one event at a time
    final totalSamples = (duration.inMilliseconds * _g711ClockRate ~/ 1000)
        .clamp(_dtmfTickSamples, 0xFFFF);
    final ticks = totalSamples ~/ _dtmfTickSamples;
    if (ticks <= 0) return;

    // The event's packets take the audio's next sequence numbers (one
    // sequence space, RFC 4733 §2.5); audio pauses meanwhile, so the two
    // never reuse a number.
    _dtmfActive = true;
    try {
      await _sendDtmfEvent(state, addr, remote.port, pt, event, ticks, volume);
    } finally {
      _dtmfActive = false;
    }
  }

  bool _dtmfActive = false;

  Future<void> _sendDtmfEvent(
    RtpState state,
    InternetAddress addr,
    int port,
    int pt,
    int event,
    int ticks,
    int volume,
  ) async {
    final dtmfState = RtpState(
      ssrc: state.ssrc,
      payloadType: pt,
      initialSequenceNumber: state.seq,
    );
    final startTs = _rtpTimestamp & 0xFFFFFFFF;

    for (var i = 1; i <= ticks; i++) {
      final samples = (i * _dtmfTickSamples).clamp(0, 0xFFFF);
      final marker = i == 1;
      final payload = _buildDtmfPayload(
        event: event,
        end: false,
        volume: volume,
        durationSamples: samples,
      );
      final pkt = makeRtpPacket(dtmfState, payload, startTs, marker: marker);
      _sendRtp(pkt, addr, port);
      state.seq = dtmfState.seq;
      // The payload type doesn't carry octet-counted audio, so don't
      // advance the audio RTP timestamp here.
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }

    // Three identical end packets for redundancy (§2.5.1.3).
    final endPayload = _buildDtmfPayload(
      event: event,
      end: true,
      volume: volume,
      durationSamples: (ticks * _dtmfTickSamples).clamp(0, 0xFFFF),
    );
    for (var i = 0; i < 3; i++) {
      final pkt = makeRtpPacket(dtmfState, endPayload, startTs);
      _sendRtp(pkt, addr, port);
    }
    state.seq = dtmfState.seq;
  }

  // ---------------------------------------------------------------------------
  // Packet tap (diagnostic logging)
  // ---------------------------------------------------------------------------

  void _maybeTapOutbound(
    RtpState state,
    int payloadLen, {
    required bool marker,
  }) {
    final tap = _packetTap;
    if (tap == null) return;
    final n = _rtpOutCount++;
    if (!_shouldTap(n, _packetTapHead, _packetTapEvery)) return;
    // state.seq has already been incremented by makeRtpPacket; subtract 1
    // to report the seq actually written on the wire.
    final wireSeq = (state.seq - 1) & 0xFFFF;
    tap(
      RtpFlow.rtpOut,
      'n=$n V=2 P=0 X=0 CC=0 M=${marker ? 1 : 0} '
      'PT=${state.payloadType} seq=$wireSeq '
      'ts=${(_rtpTimestamp & 0xFFFFFFFF).toRadixString(16)} '
      'ssrc=0x${state.ssrc.toRadixString(16).padLeft(8, '0')} '
      'payload=${payloadLen}B',
    );
  }

  void _maybeTapInbound(RtpPacket pkt, int datagramLen) {
    final tap = _packetTap;
    if (tap == null) return;
    final n = _rtpInCount++;
    if (!_shouldTap(n, _packetTapHead, _packetTapEvery)) return;
    tap(
      RtpFlow.rtpIn,
      'n=$n V=2 M=${pkt.marker ? 1 : 0} PT=${pkt.payloadType} '
      'seq=${pkt.sequenceNumber} '
      'ts=${pkt.timestamp.toRadixString(16)} '
      'ssrc=0x${pkt.ssrc.toRadixString(16).padLeft(8, '0')} '
      'datagram=${datagramLen}B payload=${pkt.payload.length}B',
    );
  }

  void _maybeTapRtcpOutbound(
    int byteLen, {
    required bool sender,
    required int reportBlocks,
  }) {
    final tap = _packetTap;
    if (tap == null) return;
    final n = _rtcpOutCount++;
    tap(
      RtpFlow.rtcpOut,
      'n=$n compound=${sender ? 'SR' : 'RR'}+SDES '
      'reports=$reportBlocks bytes=$byteLen '
      'sentPkts=${stats.sentPackets} sentOctets=${stats.sentOctets}',
    );
  }

  void _maybeTapRtcpInbound(List<RtcpPacket> packets, int byteLen) {
    final tap = _packetTap;
    if (tap == null) return;
    final n = _rtcpInCount++;
    final kinds = packets
        .map((p) {
          if (p is RtcpSr) {
            final r = p.report;
            return 'SR(ssrc=0x${r.ssrc.toRadixString(16)} '
                'pkts=${r.packetCount} oct=${r.octetCount} reports=${r.reports.length})';
          }
          if (p is RtcpRr) {
            final r = p.report;
            return 'RR(ssrc=0x${r.ssrc.toRadixString(16)} reports=${r.reports.length})';
          }
          if (p is RtcpSdes) return 'SDES';
          if (p is RtcpBye) return 'BYE(${p.bye.sources.length} src)';
          return 'PT?';
        })
        .join(',');
    tap(RtpFlow.rtcpIn, 'n=$n bytes=$byteLen [$kinds]');
  }

  static int _dtmfEvent(String digit) {
    switch (digit) {
      case '0':
        return 0;
      case '1':
        return 1;
      case '2':
        return 2;
      case '3':
        return 3;
      case '4':
        return 4;
      case '5':
        return 5;
      case '6':
        return 6;
      case '7':
        return 7;
      case '8':
        return 8;
      case '9':
        return 9;
      case '*':
        return 10;
      case '#':
        return 11;
      case 'A':
      case 'a':
        return 12;
      case 'B':
      case 'b':
        return 13;
      case 'C':
      case 'c':
        return 14;
      case 'D':
      case 'd':
        return 15;
    }
    throw ArgumentError.value(digit, 'digit', 'Not a DTMF digit');
  }

  static Uint8List _buildDtmfPayload({
    required int event,
    required bool end,
    required int volume,
    required int durationSamples,
  }) {
    final out = Uint8List(_dtmfPayloadBytes);
    out[0] = event & 0xFF;
    // E (1 bit) | R (1 bit, MUST be 0) | volume (6 bits, dBm0).
    out[1] = (end ? 0x80 : 0x00) | (volume & 0x3F);
    out[2] = (durationSamples >> 8) & 0xFF;
    out[3] = durationSamples & 0xFF;
    return out;
  }
}
