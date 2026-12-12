import 'package:flutter_sip_ua/sip/audio/media_session.dart';
import 'package:flutter_sip_ua/sip/sdp.dart';
import 'package:flutter_sip_ua/sip/video/video_types.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('SDP', () {
    test('buildG711Offer advertises PCMU, telephone-event and rtcp', () {
      final sdp = buildG711Offer(
        username: '6001',
        localHost: '10.0.0.5',
        localPort: 40000,
        rtcpPort: 40001,
      );
      expect(sdp, contains('m=audio 40000 RTP/AVP 0 8 101'));
      expect(sdp, contains('a=rtpmap:0 PCMU/8000'));
      expect(sdp, contains('a=rtpmap:8 PCMA/8000'));
      expect(sdp, contains('a=rtpmap:101 telephone-event/8000'));
      expect(sdp, contains('a=fmtp:101 0-15'));
      expect(sdp, contains('a=rtcp:40001'));
      expect(sdp, contains('a=ptime:20'));
      expect(sdp, contains('a=sendrecv'));
      expect(sdp, contains('c=IN IP4 10.0.0.5'));
    });

    test('buildG711Offer respects direction and omits rtcp when null', () {
      final sdp = buildG711Offer(
        username: 'x',
        localHost: '0.0.0.0',
        localPort: 5004,
        direction: SdpDirection.sendonly,
      );
      expect(sdp, contains('a=sendonly'));
      expect(sdp, isNot(contains('a=rtcp:')));
    });

    test('parseSdpAudio reads a typical Asterisk PCMU offer', () {
      const body = '''v=0\r
o=root 1 1 IN IP4 192.168.1.10\r
s=-\r
c=IN IP4 192.168.1.10\r
t=0 0\r
m=audio 12000 RTP/AVP 0 8 101\r
a=rtpmap:0 PCMU/8000\r
a=rtpmap:8 PCMA/8000\r
a=rtpmap:101 telephone-event/8000\r
a=fmtp:101 0-16\r
a=rtcp:12001\r
a=ptime:20\r
a=sendrecv\r
''';
      final parsed = parseSdpAudio(body);
      expect(parsed, isNotNull);
      expect(parsed!.host, '192.168.1.10');
      expect(parsed.port, 12000);
      expect(parsed.codec, G711Variant.pcmu);
      expect(parsed.rtcpPort, 12001);
      expect(parsed.effectiveRtcpPort, 12001);
      expect(parsed.direction, SdpDirection.sendrecv);
      expect(parsed.telephoneEventPt, 101);
    });

    test('parseSdpAudio falls back to port+1 when a=rtcp is absent', () {
      const body = '''v=0
o=- 1 1 IN IP4 1.2.3.4
c=IN IP4 1.2.3.4
t=0 0
m=audio 30000 RTP/AVP 8
a=rtpmap:8 PCMA/8000
a=recvonly
''';
      final parsed = parseSdpAudio(body);
      expect(parsed, isNotNull);
      expect(parsed!.codec, G711Variant.pcma);
      expect(parsed.rtcpPort, isNull);
      expect(parsed.effectiveRtcpPort, 30001);
      expect(parsed.direction, SdpDirection.recvonly);
      expect(parsed.telephoneEventPt, isNull);
    });

    test('parseSdpAudio returns null on malformed bodies', () {
      expect(parseSdpAudio(''), isNull);
      expect(parseSdpAudio('v=0\r\nbroken'), isNull);
    });

    test('toEndpoint propagates rtcpPort and DTMF PT', () {
      final ep = SdpAudio(
        host: '1.1.1.1',
        port: 4000,
        codec: G711Variant.pcmu,
        rtcpPort: 4002,
        telephoneEventPt: 96,
      ).toEndpoint();
      expect(ep.rtcpPort, 4002);
      expect(ep.telephoneEventPt, 96);
    });

    test('parseSdpAudio captures telephone-event fmtp range', () {
      const body =
          'v=0\r\n'
          'o=- 1 1 IN IP4 1.2.3.4\r\n'
          'c=IN IP4 1.2.3.4\r\n'
          't=0 0\r\n'
          'm=audio 5000 RTP/AVP 8 101\r\n'
          'a=rtpmap:8 PCMA/8000\r\n'
          'a=rtpmap:101 telephone-event/8000\r\n'
          'a=fmtp:101 0-16\r\n';
      final parsed = parseSdpAudio(body);
      expect(parsed, isNotNull);
      expect(parsed!.telephoneEventPt, 101);
      expect(parsed.telephoneEventRange, '0-16');
    });

    test('buildG711Answer emits codec intersection only', () {
      // Peer offered PCMA + DTMF on PT 101 with an extended range.
      final remote = SdpAudio(
        host: '10.0.0.1',
        port: 30000,
        codec: G711Variant.pcma,
        telephoneEventPt: 101,
        telephoneEventRange: '0-16',
      );
      final answer = buildG711Answer(
        username: '7000',
        localHost: '10.0.0.5',
        localPort: 40000,
        remoteOffer: remote,
        rtcpPort: 40001,
      );
      // Only PCMA + DTMF, never PCMU.
      expect(answer, contains('m=audio 40000 RTP/AVP 8 101'));
      expect(answer, isNot(contains('a=rtpmap:0 PCMU/8000')));
      expect(answer, contains('a=rtpmap:8 PCMA/8000'));
      // Mirrored DTMF range from the offer.
      expect(answer, contains('a=fmtp:101 0-16'));
      expect(answer, contains('a=rtcp:40001'));
      expect(answer, contains('a=sendrecv'));
    });

    test('buildG711Offer with explicit sessionId / version is stable', () {
      final a = buildG711Offer(
        username: 'x',
        localHost: '1.1.1.1',
        localPort: 5000,
        sessionId: 12345,
        sessionVersion: 12345,
      );
      final b = buildG711Offer(
        username: 'x',
        localHost: '1.1.1.1',
        localPort: 5000,
        sessionId: 12345,
        sessionVersion: 12346,
      );
      expect(a, contains('o=x 12345 12345 IN IP4 1.1.1.1'));
      expect(b, contains('o=x 12345 12346 IN IP4 1.1.1.1'));
    });
  });

  group('SDES-SRTP', () {
    final keys = SrtpKeyMaterial.random();
    final offerCrypto = [
      SdpCrypto(tag: 1, suite: SrtpSuite.aesCm128HmacSha1_80, keys: keys),
      SdpCrypto(
        tag: 2,
        suite: SrtpSuite.aesCm128HmacSha1_32,
        keys: SrtpKeyMaterial.random(),
      ),
    ];

    test('an offer carries a=crypto lines that parse back', () {
      final sdp = buildG711Offer(
        username: 'a',
        localHost: '10.0.0.5',
        localPort: 40000,
        crypto: offerCrypto,
      );

      expect(sdp, contains('m=audio 40000 RTP/AVP 0 8 101'));
      expect(
        sdp,
        contains('a=crypto:1 AES_CM_128_HMAC_SHA1_80 inline:${keys.inline}'),
      );
      final parsed = parseSdpAudio(sdp)!;
      expect(parsed.profile, sdpProfileRtp);
      expect(parsed.crypto.map((c) => (c.tag, c.suite, c.keys)), [
        for (final c in offerCrypto) (c.tag, c.suite, c.keys),
      ]);
    });

    test('a secure offer uses RTP/SAVP and the answer mirrors it', () {
      final offer = parseSdpAudio(
        buildG711Offer(
          username: 'a',
          localHost: '10.0.0.5',
          localPort: 40000,
          crypto: offerCrypto,
          secure: true,
        ),
      )!;
      expect(offer.profile, sdpProfileSrtp);

      final chosen = SdpCrypto(
        tag: 2,
        suite: SrtpSuite.aesCm128HmacSha1_32,
        keys: SrtpKeyMaterial.random(),
      );
      final answer = buildG711Answer(
        username: 'b',
        localHost: '10.0.0.6',
        localPort: 50000,
        remoteOffer: offer,
        crypto: chosen,
      );

      expect(answer, contains('m=audio 50000 RTP/SAVP 0 101'));
      expect(answer, contains(chosen.attribute));
      expect('a=crypto'.allMatches(answer), hasLength(1));
    });

    test(
      'lifetimes are accepted; MKIs, unknown suites and bad keys are not',
      () {
        final inline = keys.inline;
        SdpCrypto? parse(String rest) => SdpCrypto.tryParse('a=crypto:$rest');

        expect(parse('7 AES_CM_128_HMAC_SHA1_80 inline:$inline|2^31')?.tag, 7);
        expect(
          parse('1 AES_CM_128_HMAC_SHA1_80 inline:$inline|2^31|1:4'),
          isNull,
        );
        expect(parse('1 AES_CM_128_HMAC_SHA1_80 inline:$inline|1:4'), isNull);
        expect(parse('1 AEAD_AES_256_GCM inline:$inline'), isNull);
        expect(parse('1 AES_CM_128_HMAC_SHA1_80 inline:c2hvcnQ='), isNull);
        expect(
          parse('1 AES_CM_128_HMAC_SHA1_80 inline:$inline UNENCRYPTED_SRTP'),
          isNull,
        );
      },
    );
  });

  group('RTP over QUIC SDP', () {
    const fp =
        'sha-256 6B:8B:22:0C:44:1E:E1:D8:D9:2B:0F:0C:6E:6E:9D:0E:'
        '2A:6B:73:44:2E:D3:62:5E:12:76:0B:5D:A7:13:0D:EE';

    test('an offer dials: port 9, QUIC/RTP/AVP, setup:active, no keys', () {
      final sdp = buildG711Offer(
        username: '6001',
        localHost: '10.0.0.5',
        localPort: 40000,
        rtcpPort: 40001,
        roq: true,
      );
      expect(sdp, contains('m=audio 9 QUIC/RTP/AVP 0 8 101\r\n'));
      expect(sdp, contains('a=setup:active\r\n'));
      expect(sdp, contains('a=connection:new\r\n'));
      expect(sdp, contains('a=rtcp-mux\r\n'));
      expect(sdp, isNot(contains('a=rtcp:')));
      expect(sdp, isNot(contains('a=crypto')));
    });

    test("the PBX's answer gives the server and its fingerprint", () {
      const answer =
          'v=0\r\no=pbx 1 1 IN IP4 203.0.113.5\r\ns=-\r\n'
          'c=IN IP4 203.0.113.5\r\nt=0 0\r\n'
          'm=audio 20000 QUIC/RTP/AVP 0 101\r\n'
          'a=rtpmap:0 PCMU/8000\r\na=rtpmap:101 telephone-event/8000\r\n'
          'a=setup:passive\r\na=connection:new\r\n'
          'a=fingerprint:$fp\r\na=rtcp-mux\r\n';
      final audio = parseSdpAudio(answer)!;
      expect(audio.profile, sdpProfileRoq);
      expect(audio.fingerprint, fp);
      final to = audio.toEndpoint();
      expect(to.roq, isTrue);
      expect(to.roqFingerprint, fp);
      expect((to.host, to.port), ('203.0.113.5', 20000));
    });

    test('an answer to a RoQ offer dials too', () {
      final offer = parseSdpAudio(
        'v=0\r\no=pbx 1 1 IN IP4 203.0.113.5\r\ns=-\r\n'
        'c=IN IP4 203.0.113.5\r\nt=0 0\r\n'
        'm=audio 20000 QUIC/RTP/AVP 8\r\na=setup:passive\r\n'
        'a=fingerprint:$fp\r\n',
      )!;
      final sdp = buildG711Answer(
        username: '6001',
        localHost: '10.0.0.5',
        localPort: 40000,
        rtcpPort: 40001,
        remoteOffer: offer,
      );
      expect(sdp, contains('m=audio 9 QUIC/RTP/AVP 8\r\n'));
      expect(sdp, contains('a=setup:active\r\n'));
      expect(sdp, isNot(contains('a=rtcp:')));
    });

    test('our offer names the certificate we will present', () {
      final sdp = buildG711Offer(
        username: '6001',
        localHost: '10.0.0.5',
        localPort: 40000,
        roq: true,
        roqFingerprint: fp,
      );
      expect(sdp, contains('a=fingerprint:$fp\r\n'));
    });

    test('video rides the audio connection as flow 1', () {
      final sdp = buildAvOffer(
        username: '6001',
        localHost: '10.0.0.5',
        audioPort: 40000,
        videoPort: 40002,
        roq: true,
        roqFingerprint: fp,
      );
      expect(sdp, contains('m=audio 9 QUIC/RTP/AVP'));
      expect(sdp, contains('m=video 9 QUIC/RTP/AVP 96\r\n'));
      expect(sdp, contains('a=connection:new\r\n'));
      expect(sdp, contains('a=connection:existing\r\n'));
      final video = parseSdp(
        sdp
            .replaceAll('m=audio 9 ', 'm=audio 20000 ')
            .replaceAll('m=video 9 ', 'm=video 20000 '),
      ).video!;
      final to = VideoEndpoint.fromSdp(video);
      expect(to.roq, isTrue);
      expect(to.roqFlow, 1);
    });

    test('plain RTP endpoints are not RoQ', () {
      final audio = parseSdpAudio(
        'v=0\r\no=- 1 1 IN IP4 10.0.0.1\r\ns=-\r\nc=IN IP4 10.0.0.1\r\n'
        't=0 0\r\nm=audio 4000 RTP/AVP 0\r\n',
      )!;
      expect(audio.toEndpoint().roq, isFalse);
    });
  });
}
