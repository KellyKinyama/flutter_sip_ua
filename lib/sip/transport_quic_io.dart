/// SIP over QUIC (`dart:io`): dart_sip's mapping, as dart-pbx serves it
/// on UDP 443 with ALPN `sip`.
///
/// * One bidirectional QUIC stream per SIP transaction, messages framed by
///   Content-Length as over TCP. A request opens a stream; its responses
///   come back on it. A non-INVITE request goes with FIN; an INVITE's
///   stream stays open until its final response (after a non-2xx the ACK
///   goes on it).
/// * A QUIC PING every 25 s keeps the connection and NAT bindings alive.
/// * **Network changes don't drop the connection** (RFC 9000 §9): the
///   server follows the client to its new address by connection ID. When
///   the device's addresses change, or the socket fails, the transport
///   moves to a new socket and announces itself with a PING; calls and
///   registrations carry on. Platforms with network-change events can
///   call [SipQuicTransport.rebind] themselves.
/// * The server's certificate is validated against the operating
///   system's roots (not on iOS, where only its validity is checked) and
///   its host name, unless `verifyCertificate` is off.
library;

import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:dart_quiche/dart_quiche.dart' as q;

import 'sip_message.dart';
import 'transport.dart';

SipTransport createQuicTransport({
  required String remoteHost,
  required int remotePort,
}) => SipQuicTransport(remoteHost: remoteHost, remotePort: remotePort);

class SipQuicTransport implements SipTransport, NetworkAwareTransport {
  SipQuicTransport({
    required this.remoteHost,
    required this.remotePort,
    bool? verifyCertificate,
    this.trustStore,
    this.keepAliveInterval = const Duration(seconds: 25),
    this.networkCheckInterval = const Duration(seconds: 5),
    this.handshakeTimeout = const Duration(seconds: 10),
    this.idleTimeout = const Duration(minutes: 5),
  }) : verifyCertificate = verifyCertificate ?? verifyByDefault;

  static const alpn = 'sip';

  final String remoteHost;
  final int remotePort;

  /// Validate the server's certificate (chain to an OS root, host name,
  /// validity). Off only for test servers with self-signed certificates.
  final bool verifyCertificate;

  /// [verifyCertificate] for transports built without it (as
  /// [SipTransport.forUri] builds them): tests against a self-signed
  /// server turn it off.
  static bool verifyByDefault = true;

  /// Roots to validate against instead of the operating system's.
  final q.TrustStore? trustStore;
  final Duration keepAliveInterval;

  /// How often to look for a change of the device's addresses (a move
  /// between Wi-Fi and mobile data); `null`: only on [rebind].
  final Duration? networkCheckInterval;
  final Duration handshakeTimeout;
  final Duration idleTimeout;

  static const _cidLength = 8;

  final _stateCtl = StreamController<TransportState>.broadcast();
  final _messageCtl = StreamController<SipMessage>.broadcast();
  final Random _rng = Random.secure();

  RawDatagramSocket? _socket;
  InternetAddress? _server;
  q.Connection? _conn;
  q.TlsClientDriver? _tls;
  String? _localHost;
  int? _localPort;
  Timer? _timer;
  Timer? _keepAlive;
  Timer? _netWatch;
  String? _netSnapshot;
  Future<void>? _rebinding;

  @override
  void Function()? onRebound;
  Completer<void>? _ready;
  var _connected = false;
  var _closed = false;

  final Map<int, _Stream> _streams = {};
  final Set<int> _retired = {};
  final Map<String, int> _byTransaction = {};
  final Map<String, DateTime> _finished = {};
  var _nextStream = 0;
  final Uint8List _scratch = Uint8List(16384);

  @override
  Stream<TransportState> get state => _stateCtl.stream;
  @override
  Stream<SipMessage> get messages => _messageCtl.stream;
  @override
  bool get isConnected => _connected;
  @override
  String get protocol => 'QUIC';

  /// What the agent advertises (Via, Contact): where the connection was
  /// made. It stays through [rebind], since the server reaches the phone
  /// over the connection, not that address, and a Contact that changed
  /// with the network would leave the registrar a second binding to fork
  /// calls to.
  @override
  String get localHost => _localHost ?? '0.0.0.0';
  @override
  int get localPort => _localPort ?? _socket?.port ?? 0;

  @override
  Future<void> connect() async {
    if (_conn != null) return;
    _closed = false;
    _stateCtl.add(TransportState.connecting);
    try {
      final addrs = await InternetAddress.lookup(remoteHost);
      final server = addrs.firstWhere(
        (a) => a.type == InternetAddressType.IPv4,
        orElse: () => addrs.first,
      );
      _server = server;
      final trust =
          trustStore ??
          (verifyCertificate ? await q.loadSystemTrustStoreAsync() : null);
      _attach(await _bind(server));
      _localPort = _socket!.port;
      _localHost = await _discoverLocalAddress(server);

      final dcid = _cid();
      final conn =
          q.Connection(localCid: _cid(), isServer: false, peerCid: dcid)
            ..spaces.installInitialKeys(
              cid: dcid,
              version: q.protocolVersionV1,
              isServer: false,
            );
      conn.setLocalMaxIdleTimeout(idleTimeout.inMilliseconds);
      final named = InternetAddress.tryParse(remoteHost) == null;
      final tls = q.TlsClientDriver(
        conn: conn,
        hostname: remoteHost,
        verifyHostname: verifyCertificate && named,
        verifyValidity: verifyCertificate,
        trustStore: trust,
        alpns: const [alpn],
      );
      _conn = conn;
      _tls = tls;
      final ready = _ready = Completer<void>();
      tls.start();
      _drive();
      await ready.future.timeout(handshakeTimeout);
      if (tls.negotiatedAlpn != alpn) {
        throw StateError('server speaks ALPN "${tls.negotiatedAlpn}"');
      }
      _connected = true;
      _keepAlive = Timer.periodic(keepAliveInterval, (_) => _ping());
      final every = networkCheckInterval;
      if (every != null) {
        _netWatch = Timer.periodic(every, (_) => _checkNetwork());
      }
      _stateCtl.add(TransportState.connected);
    } catch (_) {
      _teardown();
      _stateCtl.add(TransportState.disconnected);
      rethrow;
    }
  }

  static Future<RawDatagramSocket> _bind(InternetAddress server) =>
      RawDatagramSocket.bind(
        server.type == InternetAddressType.IPv6
            ? InternetAddress.anyIPv6
            : InternetAddress.anyIPv4,
        0,
      );

  void _attach(RawDatagramSocket socket) {
    _socket = socket;
    void lost([Object? _]) {
      // The network went away under the socket: take a new one.
      if (identical(_socket, socket) && !_closed && _conn != null) {
        unawaited(_safeRebind());
      }
    }

    socket.listen(
      (e) {
        if (e == RawSocketEvent.closed) return lost();
        if (e != RawSocketEvent.read) return;
        Datagram? d;
        while ((d = socket.receive()) != null) {
          _onDatagram(d!);
        }
      },
      onError: lost,
      onDone: lost,
    );
  }

  /// Moves to a new UDP socket (a new local port, and whichever network
  /// the device now routes through). The server sees the connection
  /// arrive from a new address and follows it (RFC 9000 §9), so
  /// registrations and calls survive. Called automatically when the
  /// device's addresses change or the socket fails.
  @override
  Future<void> rebind() {
    if (_conn == null || _closed) return Future.value();
    return _rebinding ??= _rebind().whenComplete(() => _rebinding = null);
  }

  Future<void> _rebind() async {
    final old = _socket;
    final socket = await _bind(_server!);
    if (_closed) {
      socket.close();
      return;
    }
    _attach(socket);
    old?.close();
    // A connection ID the old address never used (RFC 9000 §9.5).
    _conn?.switchPeerConnectionId();
    _conn?.resetCongestionForNewPath();
    _ping();
    onRebound?.call();
  }

  Future<void> _safeRebind() async {
    try {
      await rebind();
    } catch (_) {
      // No network right now: the next change tries again.
    }
  }

  Future<void> _checkNetwork() async {
    try {
      final interfaces = await NetworkInterface.list();
      final now = [
        for (final i in interfaces)
          for (final a in i.addresses) '${i.name}/${a.address}',
      ]..sort();
      final snapshot = now.join(',');
      final before = _netSnapshot;
      _netSnapshot = snapshot;
      if (before != null && before != snapshot) await _safeRebind();
    } catch (_) {
      // Interfaces unreadable this time.
    }
  }

  static Future<String> _discoverLocalAddress(InternetAddress remote) async {
    if (remote.isLoopback) return remote.address;
    try {
      final ifaces = await NetworkInterface.list(
        includeLoopback: false,
        includeLinkLocal: false,
        type: InternetAddressType.IPv4,
      );
      for (final iface in ifaces) {
        for (final a in iface.addresses) {
          if (!a.isLoopback) return a.address;
        }
      }
    } catch (_) {}
    return '0.0.0.0';
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    try {
      _conn?.closeApplication(reason: 'bye');
      _flush();
    } catch (_) {}
    // Let the CONNECTION_CLOSE leave.
    await Future<void>.delayed(const Duration(milliseconds: 20));
    _teardown();
    _stateCtl.add(TransportState.disconnected);
  }

  void _teardown() {
    _timer?.cancel();
    _keepAlive?.cancel();
    _netWatch?.cancel();
    _socket?.close();
    _socket = null;
    _localPort = null;
    _conn = null;
    _tls = null;
    _connected = false;
    _streams.clear();
    _retired.clear();
    _byTransaction.clear();
    _finished.clear();
    _nextStream = 0;
    final ready = _ready;
    if (ready != null && !ready.isCompleted) {
      ready.completeError(StateError('QUIC connection closed'));
      ready.future.ignore();
    }
  }

  void _lost() {
    if (_conn == null) return;
    final was = _connected;
    _teardown();
    if (was) _stateCtl.add(TransportState.disconnected);
  }

  // ------------------------------------------------------------------ in

  void _onDatagram(Datagram d) {
    final conn = _conn;
    if (conn == null) return;
    try {
      conn.recvDatagram(d.data);
    } catch (_) {
      // Not ours, or undecryptable: dropped.
    }
    _drive();
  }

  void _drive() {
    final conn = _conn;
    final tls = _tls;
    if (conn == null || tls == null) return;
    try {
      while (tls.poll()) {}
    } catch (e) {
      final ready = _ready;
      if (ready != null && !ready.isCompleted) ready.completeError(e);
      return _lost();
    }
    if (tls.handshakeComplete) {
      final ready = _ready;
      if (ready != null && !ready.isCompleted) ready.complete();
      _read(conn);
      // Spare connection IDs for the server to switch to when it
      // follows us (we keep one connection, so no routing by them).
      conn.takeRetiredLocalConnectionIds();
      conn.issueSpareConnectionIds(_cid);
    }
    _flush();
    if (conn.isDraining || conn.isClosing) return _lost();
    _arm(conn);
  }

  void _read(q.Connection conn) {
    if (_retired.length > 256) _retired.retainAll(conn.streamIds.toSet());
    for (final id in conn.readableStreamIds.toList(growable: false)) {
      if (_retired.contains(id)) {
        _drain(conn, id);
        continue;
      }
      final s = _streams[id] ??= _Stream(id);
      try {
        while (conn.streamReadable(id)) {
          final (n, fin) = conn.streamRecv(id, _scratch);
          if (n > 0) _receive(s, Uint8List.sublistView(_scratch, 0, n));
          if (fin) s.finReceived = true;
          if (n == 0) break;
        }
      } catch (_) {
        // Reset by the server: its transaction is abandoned.
        _retire(s);
        continue;
      }
      if (s.finReceived && !s.local && s.method == null) {
        _finish(s);
        _retire(s);
      }
    }
  }

  void _drain(q.Connection conn, int id) {
    try {
      while (conn.streamReadable(id)) {
        final (n, _) = conn.streamRecv(id, _scratch);
        if (n == 0) break;
      }
    } catch (_) {}
  }

  void _receive(_Stream s, Uint8List chunk) {
    for (final raw in s.framer.add(chunk)) {
      final SipMessage msg;
      try {
        msg = SipMessage.parse(raw);
      } catch (_) {
        continue;
      }
      if (msg.isRequest) {
        final key = _requestKey(msg);
        if (key != null) {
          _byTransaction[key] = s.id;
          s.keys.add(key);
        }
        if (msg.method == 'ACK') {
          _finish(s);
          _retire(s);
        } else {
          s.method ??= msg.method;
        }
      } else {
        final code = msg.statusCode!;
        if (code >= 200 && s.local) {
          if (!s.invite) {
            _retire(s);
          } else if (code < 300) {
            // The ACK of a 2xx is a transaction of its own.
            _finish(s);
            _retire(s);
          }
        }
      }
      _messageCtl.add(msg);
    }
  }

  // ----------------------------------------------------------------- out

  @override
  void send(SipMessage message) {
    if (_conn == null || !_connected) {
      throw StateError('transport not connected');
    }
    final data = Uint8List.fromList(utf8.encode(message.encode()));
    if (message.isRequest) {
      final key = _requestKey(message);
      final existing = key == null ? null : _byTransaction[key];
      final s = (existing == null ? null : _streams[existing]) ?? _open(key);
      if (message.method == 'INVITE') s.invite = true;
      _write(s, data, fin: message.method != 'INVITE');
      if (message.method == 'ACK') _retire(s);
    } else {
      final code = message.statusCode!;
      final key = _responseKey(message);
      final id = key == null ? null : _byTransaction[key];
      // A final response repeated after its transaction ended: QUIC
      // already delivered the first.
      if (id == null && key != null && _finished.containsKey(key)) return;
      final s = (id == null ? null : _streams[id]) ?? _open(null);
      final last = code >= 200;
      _write(s, data, fin: last);
      if (last && (s.method != 'INVITE' || code < 300)) _retire(s);
    }
    _flush();
    _arm(_conn!);
  }

  /// A CRLF keep-alive (RFC 5626) becomes a QUIC PING.
  @override
  void sendRaw(String raw) {
    if (raw.trim().isEmpty) return _ping();
    send(SipMessage.parse(raw));
  }

  void _ping() {
    final conn = _conn;
    if (conn == null || !_connected) return;
    conn.ping();
    _flush();
    _arm(conn);
  }

  _Stream _open(String? key) {
    final s = _Stream(_nextStream)..local = true;
    _nextStream += 4;
    _streams[s.id] = s;
    if (key != null) {
      _byTransaction[key] = s.id;
      s.keys.add(key);
    }
    return s;
  }

  void _write(_Stream s, Uint8List data, {required bool fin}) {
    if (s.finSent) return;
    _conn!.streamSend(s.id, data, fin: fin);
    if (fin) s.finSent = true;
  }

  void _finish(_Stream s) {
    if (s.finSent) return;
    try {
      _conn?.streamSend(s.id, Uint8List(0), fin: true);
    } catch (_) {}
    s.finSent = true;
  }

  void _retire(_Stream s) {
    _streams.remove(s.id);
    _retired.add(s.id);
    final now = DateTime.now();
    _finished.removeWhere((_, at) => now.difference(at) > _finishedFor);
    for (final k in s.keys) {
      _finished[k] = now;
      if (_byTransaction[k] == s.id) _byTransaction.remove(k);
    }
  }

  /// 64*T1: as long as a UAS repeats a 2xx (RFC 3261 §13.3.1.4).
  static const _finishedFor = Duration(seconds: 32);

  void _flush() {
    final conn = _conn;
    final socket = _socket;
    final server = _server;
    if (conn == null || socket == null || server == null) return;
    while (true) {
      final Uint8List? d;
      try {
        d = conn.sendNext();
      } catch (_) {
        return;
      }
      if (d == null) return;
      try {
        socket.send(d, server, remotePort);
      } catch (_) {
        // No route right now: QUIC retransmits once there is.
      }
    }
  }

  void _arm(q.Connection conn) {
    _timer?.cancel();
    final times = [
      conn.recovery.lossDetectionTimer,
      conn.idleTimeoutDeadline(),
    ].whereType<DateTime>();
    if (times.isEmpty) return;
    final at = times.reduce((a, b) => a.isBefore(b) ? a : b);
    var wait = at.difference(DateTime.now());
    if (wait.isNegative) wait = Duration.zero;
    _timer = Timer(wait, () {
      if (!identical(_conn, conn)) return;
      conn.onTimeout(DateTime.now());
      _drive();
    });
  }

  Uint8List _cid() =>
      Uint8List.fromList(List.generate(_cidLength, (_) => _rng.nextInt(256)));

  static final _branch = RegExp(r'branch=([^;,\s]+)', caseSensitive: false);

  static String? _topBranch(SipMessage m) {
    final via = m.headersAll('Via');
    if (via.isEmpty) return null;
    return _branch.firstMatch(via.first.split(',').first)?.group(1);
  }

  /// A transaction on the connection: its branch and method (an ACK
  /// belongs to its INVITE).
  static String? _requestKey(SipMessage r) {
    final branch = _topBranch(r);
    if (branch == null) return null;
    return '$branch ${r.method == 'ACK' ? 'INVITE' : r.method}';
  }

  static String? _responseKey(SipMessage r) {
    final branch = _topBranch(r);
    final method = r.cseqMethod;
    if (branch == null || method == null) return null;
    return '$branch $method';
  }
}

final class _Stream {
  _Stream(this.id);

  final int id;
  final _Framer framer = _Framer();
  final List<String> keys = [];
  var local = false;
  var invite = false;
  String? method;
  var finSent = false;
  var finReceived = false;
}

/// SIP messages out of a byte stream, framed by Content-Length (RFC 3261
/// §18.3); CRLFs between messages are skipped.
final class _Framer {
  final Queue<int> _buf = Queue();

  static final _contentLength = RegExp(
    r'^(?:Content-Length|l)[ \t]*:[ \t]*(\d+)',
    caseSensitive: false,
    multiLine: true,
  );

  Iterable<String> add(Uint8List chunk) sync* {
    _buf.addAll(chunk);
    while (true) {
      while (_buf.length >= 2 &&
          _buf.first == 0x0d &&
          _buf.elementAt(1) == 0x0a) {
        _buf
          ..removeFirst()
          ..removeFirst();
      }
      final bytes = Uint8List.fromList(_buf.toList(growable: false));
      var end = -1;
      for (var i = 0; i + 3 < bytes.length; i++) {
        if (bytes[i] == 0x0d &&
            bytes[i + 1] == 0x0a &&
            bytes[i + 2] == 0x0d &&
            bytes[i + 3] == 0x0a) {
          end = i + 4;
          break;
        }
      }
      if (end < 0) return;
      final head = latin1.decode(Uint8List.sublistView(bytes, 0, end));
      final m = _contentLength.firstMatch(head);
      final length = m == null ? 0 : int.parse(m.group(1)!);
      if (bytes.length < end + length) return;
      for (var i = 0; i < end + length; i++) {
        _buf.removeFirst();
      }
      yield utf8.decode(
        Uint8List.sublistView(bytes, 0, end + length),
        allowMalformed: true,
      );
    }
  }
}
