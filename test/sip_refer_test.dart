import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_sip_ua/sip/sip_message.dart';
import 'package:flutter_sip_ua/sip/sip_user_agent.dart';
import 'package:flutter_sip_ua/sip/transport.dart';
import 'package:flutter_test/flutter_test.dart';

const _peerSdp =
    'v=0\r\no=- 1 1 IN IP4 127.0.0.1\r\ns=-\r\nc=IN IP4 127.0.0.1\r\n'
    't=0 0\r\nm=audio 4000 RTP/AVP 0\r\na=rtpmap:0 PCMU/8000\r\n';

class FakeTransport implements SipTransport {
  final _state = StreamController<TransportState>.broadcast();
  final _messages = StreamController<SipMessage>.broadcast();
  final sent = <SipMessage>[];
  bool _connected = false;

  @override
  Stream<TransportState> get state => _state.stream;
  @override
  Stream<SipMessage> get messages => _messages.stream;
  @override
  bool get isConnected => _connected;
  @override
  String get protocol => 'TCP';
  @override
  String get localHost => '127.0.0.1';
  @override
  int get localPort => 5060;

  @override
  Future<void> connect() async => _connected = true;

  @override
  Future<void> close() async {
    _connected = false;
    await _state.close();
    await _messages.close();
  }

  @override
  void send(SipMessage message) => sent.add(message);
  @override
  void sendRaw(String raw) {}

  Future<void> receive(SipMessage msg) async {
    _messages.add(msg);
    await pumpEventQueue();
  }

  List<SipMessage> drain() {
    final out = [...sent];
    sent.clear();
    return out;
  }

  SipMessage request(String method, {String? callId}) => sent.firstWhere(
    (m) => m.method == method && (callId == null || m.callId == callId),
    orElse: () => throw StateError('no $method sent; have ${_summary()}'),
  );

  SipMessage response(int code, {String? callId}) => sent.firstWhere(
    (m) => m.statusCode == code && (callId == null || m.callId == callId),
    orElse: () => throw StateError('no $code sent; have ${_summary()}'),
  );

  bool has(String method, {String? callId}) => sent.any(
    (m) => m.method == method && (callId == null || m.callId == callId),
  );

  String _summary() =>
      sent.map((m) => m.isRequest ? m.method : '${m.statusCode}').join(', ');
}

/// Peer-side response to one of our requests.
SipMessage reply(
  SipMessage req,
  int code,
  String reason, {
  String? toTag,
  String contact = '<sip:peer@10.0.0.2:5060;transport=tcp>',
  Map<String, String> extra = const {},
  String body = '',
}) {
  var to = req.header('To')!;
  if (toTag != null && !to.contains('tag=')) to = '$to;tag=$toTag';
  final m = SipMessage.response(code: code, reason: reason, body: body)
    ..addHeader('Via', req.header('Via')!)
    ..addHeader('From', req.header('From')!)
    ..addHeader('To', to)
    ..addHeader('Call-ID', req.callId!)
    ..addHeader('CSeq', req.cseq!)
    ..addHeader('Contact', contact);
  extra.forEach(m.addHeader);
  if (body.isNotEmpty) m.addHeader('Content-Type', 'application/sdp');
  return m;
}

/// Peer-side in-dialog request against an established outgoing call.
SipMessage inDialog(
  String method,
  SipMessage ourInvite,
  String remoteTag, {
  int cseq = 10,
  Map<String, String> extra = const {},
  String body = '',
}) {
  final m =
      SipMessage.request(
          method,
          'sip:alice@127.0.0.1:5060;transport=tcp',
          body: body,
        )
        ..addHeader(
          'Via',
          'SIP/2.0/TCP 10.0.0.2:5060;branch=z9hG4bK$method$cseq',
        )
        ..addHeader('From', '<${ourInvite.requestUri}>;tag=$remoteTag')
        ..addHeader('To', ourInvite.header('From')!)
        ..addHeader('Call-ID', ourInvite.callId!)
        ..addHeader('CSeq', '$cseq $method')
        ..addHeader('Contact', '<sip:peer@10.0.0.2:5060;transport=tcp>');
  extra.forEach(m.addHeader);
  return m;
}

SipMessage notify(
  SipMessage ourInvite,
  String remoteTag,
  String sipfrag, {
  bool terminated = false,
  int cseq = 11,
}) => inDialog(
  'NOTIFY',
  ourInvite,
  remoteTag,
  cseq: cseq,
  extra: {
    'Event': 'refer',
    'Subscription-State': terminated
        ? 'terminated;reason=noresource'
        : 'active;expires=60',
    'Content-Type': 'message/sipfrag;version=2.0',
  },
  body: '$sipfrag\r\n',
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  // No microphone under `flutter test`: make the recorder plugin answer so
  // media start fails cleanly instead of raising an unhandled async error.
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockMethodCallHandler(
        const MethodChannel('com.llfbandit.record/messages'),
        (call) async => call.method == 'hasPermission' ? false : null,
      );

  late FakeTransport tx;
  late SipUserAgent ua;
  final events = <SipCall>[];

  setUp(() async {
    tx = FakeTransport();
    ua = SipUserAgent(transportFactory: (_) => tx);
    events.clear();
    ua.callStream.listen(events.add);
    await ua.start(
      SipAccount(
        username: 'alice',
        password: 'pw',
        domain: 'example.com',
        serverUri: Uri.parse('sip:10.0.0.2;transport=tcp'),
      ),
    );
    tx.drain();
  });

  tearDown(() async {
    for (final c in events.toSet()) {
      ua.hangup(c.id);
    }
    await ua.stop();
  });

  /// Place an outgoing call and answer it from the peer side. Returns the
  /// call plus the INVITE we sent and the tag the peer picked.
  Future<(SipCall, SipMessage, String)> connectedCall(String target) async {
    final call = (await ua.makeCall(target))!;
    final invite = tx.request('INVITE', callId: call.id);
    final tag = 'peer-${call.id.substring(0, 6)}';
    await tx.receive(reply(invite, 200, 'OK', toTag: tag, body: _peerSdp));
    expect(call.state, CallState.active);
    expect(tx.has('ACK', callId: call.id), isTrue);
    tx.drain();
    return (call, invite, tag);
  }

  group('blind transfer (transferor)', () {
    test('sends an in-dialog REFER and hangs up on NOTIFY 200', () async {
      final (call, invite, tag) = await connectedCall('bob');

      expect(ua.transfer(call.id, '200'), isTrue);
      final refer = tx.request('REFER');
      expect(refer.requestUri, 'sip:peer@10.0.0.2:5060;transport=tcp');
      expect(refer.header('Refer-To'), '<sip:200@example.com>');
      expect(refer.header('Referred-By'), '<sip:alice@example.com>');
      expect(refer.toTag, tag);
      expect(refer.fromTag, invite.fromTag);
      expect(refer.cseqMethod, 'REFER');
      expect(call.transfer, TransferState.pending);
      expect(call.transferTarget, 'sip:200@example.com');
      tx.drain();

      await tx.receive(reply(refer, 202, 'Accepted'));
      await tx.receive(notify(invite, tag, 'SIP/2.0 100 Trying'));
      expect(tx.response(200).cseqMethod, 'NOTIFY');
      expect(call.transfer, TransferState.pending);
      expect(tx.has('BYE'), isFalse);
      tx.drain();

      await tx.receive(
        notify(invite, tag, 'SIP/2.0 200 OK', terminated: true, cseq: 12),
      );
      expect(tx.response(200).cseqMethod, 'NOTIFY');
      expect(call.transfer, TransferState.completed);
      expect(tx.has('BYE', callId: call.id), isTrue);
      expect(call.state, CallState.ended);
      expect(ua.callById(call.id), isNull);
    });

    test('keeps the call when the peer reports failure', () async {
      final (call, invite, tag) = await connectedCall('bob');
      ua.transfer(call.id, '200');
      final refer = tx.request('REFER');
      tx.drain();
      await tx.receive(reply(refer, 202, 'Accepted'));
      await tx.receive(
        notify(invite, tag, 'SIP/2.0 486 Busy Here', terminated: true),
      );
      expect(call.transfer, TransferState.failed);
      expect(call.state, CallState.active);
      expect(tx.has('BYE'), isFalse);
    });

    test('fails when the REFER itself is rejected', () async {
      final (call, _, _) = await connectedCall('bob');
      ua.transfer(call.id, '200');
      final refer = tx.request('REFER');
      tx.drain();
      await tx.receive(reply(refer, 603, 'Decline'));
      expect(call.transfer, TransferState.failed);
      expect(call.state, CallState.active);
      expect(tx.has('BYE'), isFalse);
    });

    test('refuses calls that are not active', () async {
      final call = (await ua.makeCall('bob'))!;
      expect(ua.transfer(call.id, '200'), isFalse);
      expect(ua.transfer('nope', '200'), isFalse);
      expect(tx.has('REFER'), isFalse);
    });
  });

  group('attended transfer (transferor)', () {
    test('holds, consults, then REFERs with Replaces and drops both', () async {
      final (a, aInvite, aTag) = await connectedCall('bob');

      final b = (await ua.startAttendedTransfer(a.id, 'carol'))!;
      expect(a.held, isTrue);
      expect(b.consultFor, a.id);
      final hold = tx.request('INVITE', callId: a.id);
      expect(hold.body, contains('a=sendonly'));
      final bInvite = tx.request('INVITE', callId: b.id);
      expect(bInvite.requestUri, 'sip:carol@example.com');
      tx.drain();

      await tx.receive(reply(hold, 200, 'OK', toTag: aTag, body: _peerSdp));
      await tx.receive(
        reply(bInvite, 200, 'OK', toTag: 'carol-tag', body: _peerSdp),
      );
      expect(b.state, CallState.active);
      tx.drain();

      expect(ua.attendedTransfer(a.id, b.id), isTrue);
      final refer = tx.request('REFER', callId: a.id);
      final target = parseReferTo(refer.header('Refer-To')!);
      expect(target.uri, 'sip:carol@example.com');
      final replaces = Replaces.parse(target.headers['replaces']!)!;
      expect(replaces.callId, b.id);
      expect(replaces.toTag, 'carol-tag');
      expect(replaces.fromTag, bInvite.fromTag);
      tx.drain();

      await tx.receive(reply(refer, 202, 'Accepted'));
      await tx.receive(
        notify(aInvite, aTag, 'SIP/2.0 200 OK', terminated: true),
      );
      expect(a.transfer, TransferState.completed);
      expect(tx.has('BYE', callId: a.id), isTrue);
      expect(tx.has('BYE', callId: b.id), isTrue);
      expect(a.state, CallState.ended);
      expect(b.state, CallState.ended);
    });

    test('requires both calls to be active', () async {
      final (a, _, _) = await connectedCall('bob');
      final b = (await ua.startAttendedTransfer(a.id, 'carol'))!;
      expect(ua.attendedTransfer(a.id, b.id), isFalse);
      expect(tx.has('REFER'), isFalse);
    });
  });

  group('inbound REFER (transferee)', () {
    test('accepts, notifies progress, and places the referred call', () async {
      final (a, aInvite, aTag) = await connectedCall('bob');

      await tx.receive(
        inDialog(
          'REFER',
          aInvite,
          aTag,
          extra: {
            'Refer-To': '<sip:carol@example.com>',
            'Referred-By': '<sip:bob@example.com>',
          },
        ),
      );
      expect(tx.response(202).cseqMethod, 'REFER');
      expect(a.transfer, TransferState.pending);
      expect(a.transferTarget, 'sip:carol@example.com');

      final trying = tx.request('NOTIFY', callId: a.id);
      expect(trying.header('Event'), 'refer');
      expect(trying.header('Subscription-State'), startsWith('active'));
      expect(trying.header('Content-Type'), 'message/sipfrag;version=2.0');
      expect(trying.body, 'SIP/2.0 100 Trying\r\n');
      expect(trying.toTag, aTag);

      final bInvite = tx.request('INVITE');
      expect(bInvite.requestUri, 'sip:carol@example.com');
      expect(bInvite.header('Referred-By'), '<sip:bob@example.com>');
      expect(bInvite.header('Replaces'), isNull);
      final b = ua.callById(bInvite.callId!)!;
      expect(b.replacesCallId, a.id);
      tx.drain();

      await tx.receive(reply(bInvite, 180, 'Ringing', toTag: 'c1'));
      final ringing = tx.request('NOTIFY', callId: a.id);
      expect(ringing.body, 'SIP/2.0 180 Ringing\r\n');
      expect(ringing.header('Subscription-State'), startsWith('active'));
      tx.drain();

      await tx.receive(reply(bInvite, 200, 'OK', toTag: 'c1', body: _peerSdp));
      final done = tx.request('NOTIFY', callId: a.id);
      expect(done.body, 'SIP/2.0 200 OK\r\n');
      expect(done.header('Subscription-State'), startsWith('terminated'));
      expect(b.state, CallState.active);
      expect(a.transfer, TransferState.completed);
      expect(a.state, CallState.active);
      expect(tx.has('BYE'), isFalse);
    });

    test('copies an embedded Replaces into the new INVITE', () async {
      final (_, aInvite, aTag) = await connectedCall('bob');
      await tx.receive(
        inDialog(
          'REFER',
          aInvite,
          aTag,
          extra: {
            'Refer-To':
                '<sip:carol@example.com?Replaces=x%40h%3Bto-tag%3D1%3Bfrom-tag%3D2>',
          },
        ),
      );
      final bInvite = tx.request('INVITE');
      expect(bInvite.requestUri, 'sip:carol@example.com');
      expect(bInvite.header('Replaces'), 'x@h;to-tag=1;from-tag=2');
    });

    test('reports a failed referred call and keeps the original', () async {
      final (a, aInvite, aTag) = await connectedCall('bob');
      await tx.receive(
        inDialog(
          'REFER',
          aInvite,
          aTag,
          extra: {'Refer-To': '<sip:carol@example.com>'},
        ),
      );
      final bInvite = tx.request('INVITE');
      tx.drain();
      await tx.receive(reply(bInvite, 486, 'Busy Here', toTag: 'c1'));
      final done = tx.request('NOTIFY', callId: a.id);
      expect(done.body, 'SIP/2.0 486 Busy Here\r\n');
      expect(done.header('Subscription-State'), startsWith('terminated'));
      expect(a.transfer, TransferState.failed);
      expect(a.state, CallState.active);
      expect(ua.callById(bInvite.callId!), isNull);
    });

    test('rejects REFER outside an active dialog', () async {
      final orphan = SipMessage.request('REFER', 'sip:alice@127.0.0.1')
        ..addHeader('Via', 'SIP/2.0/TCP 10.0.0.2;branch=z9hG4bKx')
        ..addHeader('From', '<sip:bob@example.com>;tag=b')
        ..addHeader('To', '<sip:alice@example.com>')
        ..addHeader('Call-ID', 'unknown')
        ..addHeader('CSeq', '1 REFER')
        ..addHeader('Refer-To', '<sip:carol@example.com>');
      await tx.receive(orphan);
      expect(tx.response(481).cseqMethod, 'REFER');
      expect(tx.has('INVITE'), isFalse);
    });

    test('rejects REFER without Refer-To', () async {
      final (_, aInvite, aTag) = await connectedCall('bob');
      await tx.receive(inDialog('REFER', aInvite, aTag));
      expect(tx.response(400).cseqMethod, 'REFER');
      expect(tx.has('INVITE'), isFalse);
    });
  });

  group('inbound INVITE with Replaces (transfer target)', () {
    SipMessage replacingInvite(String replaces) =>
        SipMessage.request('INVITE', 'sip:alice@127.0.0.1:5060', body: _peerSdp)
          ..addHeader('Via', 'SIP/2.0/TCP 10.0.0.3:5060;branch=z9hG4bKrep')
          ..addHeader('From', '<sip:bob@example.com>;tag=bob-new')
          ..addHeader('To', '<sip:alice@example.com>')
          ..addHeader('Call-ID', 'replacing-call')
          ..addHeader('CSeq', '1 INVITE')
          ..addHeader('Contact', '<sip:bob@10.0.0.3:5060;transport=tcp>')
          ..addHeader('Content-Type', 'application/sdp')
          ..addHeader('Replaces', replaces);

    test('auto-answers and hangs up the replaced dialog', () async {
      final (consult, invite, tag) = await connectedCall('carol');
      final replaces = Replaces(
        callId: consult.id,
        toTag: invite.fromTag!,
        fromTag: tag,
      );
      await tx.receive(replacingInvite(replaces.encode()));
      await pumpEventQueue();

      expect(tx.response(100).cseqMethod, 'INVITE');
      final ok = tx.response(200, callId: 'replacing-call');
      expect(ok.cseqMethod, 'INVITE');
      expect(ok.body, contains('m=audio'));
      expect(tx.sent.any((m) => m.statusCode == 180), isFalse);
      expect(tx.has('BYE', callId: consult.id), isTrue);

      final replacing = ua.callById('replacing-call')!;
      expect(replacing.state, CallState.active);
      expect(replacing.replacesCallId, consult.id);
      expect(consult.state, CallState.ended);
    });

    test('answers 481 when the tags do not match', () async {
      final (consult, _, tag) = await connectedCall('carol');
      await tx.receive(
        replacingInvite('${consult.id};to-tag=wrong;from-tag=$tag'),
      );
      expect(tx.response(481).cseqMethod, 'INVITE');
      expect(ua.callById('replacing-call'), isNull);
      expect(consult.state, CallState.active);
      expect(tx.has('BYE'), isFalse);
    });

    test('answers 481 for an unknown dialog', () async {
      await tx.receive(replacingInvite('nope;to-tag=a;from-tag=b'));
      expect(tx.response(481).cseqMethod, 'INVITE');
    });
  });

  test('advertises REFER and replaces support', () async {
    final call = (await ua.makeCall('bob'))!;
    final invite = tx.request('INVITE', callId: call.id);
    expect(invite.header('Allow'), contains('REFER'));
    expect(invite.header('Supported'), contains('replaces'));
  });
}
