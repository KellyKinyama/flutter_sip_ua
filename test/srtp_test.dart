import 'dart:typed_data';

import 'package:flutter_sip_ua/sip/srtp/srtp.dart';
import 'package:flutter_test/flutter_test.dart';

Uint8List _hex(String s) => Uint8List.fromList([
  for (var i = 0; i < s.length; i += 2)
    int.parse(s.substring(i, i + 2), radix: 16),
]);

String _toHex(List<int> b) =>
    b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();

// RFC 3711 Appendix B.3 master key/salt, also used by libsrtp's test vectors.
final _keys = SrtpKeyMaterial(
  _hex('e1f97a0d3e018be0d64fa32c06de4139'),
  _hex('0ec675ad498afeebb6960b3aabe6'),
);

// libsrtp srtp_driver plaintext: seq 0x1234, SSRC 0xcafebabe, 16 × 0xab.
final _rtp = _hex('800f1234decafbadcafebabe${'ab' * 16}');

Uint8List _rtpWithSeq(int seq, {int ssrc = 0xcafebabe}) {
  final p = Uint8List.fromList(_rtp);
  ByteData.sublistView(p)
    ..setUint16(2, seq)
    ..setUint32(8, ssrc);
  return p;
}

void main() {
  group('known answers', () {
    test('AES_CM_128_HMAC_SHA1_80 matches the libsrtp vector', () {
      final ctx = SrtpContext(SrtpSuite.aesCm128HmacSha1_80, _keys);

      expect(
        _toHex(ctx.protectRtp(_rtp)),
        '800f1234decafbadcafebabe4e55dc4ce79978d88ca4d215949d2402'
        'b78d6acc99ea179b8dbb',
      );
    });

    test('AES_CM_128_HMAC_SHA1_32 truncates the tag to 4 bytes', () {
      final ctx = SrtpContext(SrtpSuite.aesCm128HmacSha1_32, _keys);

      expect(
        _toHex(ctx.protectRtp(_rtp)),
        '800f1234decafbadcafebabe4e55dc4ce79978d88ca4d215949d2402b78d6acc',
      );
    });

    test('SRTCP encrypts after the first 8 bytes and appends E|index', () {
      final ctx = SrtpContext(SrtpSuite.aesCm128HmacSha1_80, _keys);
      final rr = _hex('81c90007cafebabe${'deadbeef' * 6}');

      ctx.protectRtcp(rr); // index 0
      expect(
        _toHex(ctx.protectRtcp(rr)), // index 1
        '81c90007cafebabe042e161f9181acf9cbfe85058c71b0eca0e9adc5'
        '1fb993c8800000017f06e14960c45c426401',
      );
    });

    test('the sender rolls the ROC over when the sequence wraps', () {
      final sender = SrtpContext(SrtpSuite.aesCm128HmacSha1_80, _keys);
      final receiver = SrtpContext(SrtpSuite.aesCm128HmacSha1_80, _keys);

      for (final seq in [0xfffe, 0xffff, 0x0000, 0x0001]) {
        final clear = _rtpWithSeq(seq);
        expect(
          receiver.unprotectRtp(sender.protectRtp(clear)),
          clear,
          reason: 'seq $seq',
        );
      }
    });
  });

  group('round trip', () {
    for (final suite in SrtpSuite.values) {
      test('${suite.sdpName} RTP and RTCP', () {
        final keys = SrtpKeyMaterial.random();
        final tx = SrtpContext(suite, keys);
        final rx = SrtpContext(suite, keys);
        final rtcp = _hex('80c80006cafebabe${'01' * 20}');

        for (var seq = 100; seq < 110; seq++) {
          final clear = _rtpWithSeq(seq);
          final wire = tx.protectRtp(clear);
          expect(wire.length, clear.length + suite.rtpTagLength);
          expect(wire.sublist(12, clear.length), isNot(clear.sublist(12)));
          expect(rx.unprotectRtp(wire), clear);
        }
        expect(rx.unprotectRtcp(tx.protectRtcp(rtcp)), rtcp);
      });
    }

    test('handles CSRCs and a header extension', () {
      final tx = SrtpContext(SrtpSuite.aesCm128HmacSha1_80, _keys);
      final rx = SrtpContext(SrtpSuite.aesCm128HmacSha1_80, _keys);
      // CC=1, X=1, one-word extension, then 4 payload bytes.
      final clear = _hex(
        '9100000100000000cafebabe11111111bede000122334455aabbccdd',
      );

      final wire = tx.protectRtp(clear);

      expect(
        wire.sublist(0, 24),
        clear.sublist(0, 24),
        reason: 'header stays in clear',
      );
      expect(rx.unprotectRtp(wire), clear);
    });
  });

  group('rejects', () {
    late SrtpContext tx;
    late SrtpContext rx;
    setUp(() {
      tx = SrtpContext(SrtpSuite.aesCm128HmacSha1_80, _keys);
      rx = SrtpContext(SrtpSuite.aesCm128HmacSha1_80, _keys);
    });

    test('a tampered packet', () {
      final wire = tx.protectRtp(_rtp);
      wire[20] ^= 1;

      expect(rx.unprotectRtp(wire), isNull);
    });

    test('the wrong key', () {
      final other = SrtpContext(
        SrtpSuite.aesCm128HmacSha1_80,
        SrtpKeyMaterial.random(),
      );

      expect(other.unprotectRtp(tx.protectRtp(_rtp)), isNull);
    });

    test('a replayed RTP packet, but not a late one inside the window', () {
      final first = tx.protectRtp(_rtpWithSeq(10));
      final second = tx.protectRtp(_rtpWithSeq(11));
      final third = tx.protectRtp(_rtpWithSeq(12));

      expect(rx.unprotectRtp(first), isNotNull);
      expect(rx.unprotectRtp(third), isNotNull);
      expect(rx.unprotectRtp(second), isNotNull, reason: 'late, not replayed');
      expect(rx.unprotectRtp(third), isNull, reason: 'replay');
    });

    test('a packet older than the 64-packet window', () {
      final old = tx.protectRtp(_rtpWithSeq(1));
      for (var seq = 2; seq < 70; seq++) {
        rx.unprotectRtp(tx.protectRtp(_rtpWithSeq(seq)));
      }

      expect(rx.unprotectRtp(old), isNull);
    });

    test('a replayed RTCP packet', () {
      final wire = tx.protectRtcp(_hex('80c80006cafebabe${'01' * 20}'));

      expect(rx.unprotectRtcp(wire), isNotNull);
      expect(rx.unprotectRtcp(wire), isNull);
    });
  });

  test('key material round-trips through an inline key parameter', () {
    final keys = SrtpKeyMaterial.random();

    expect(SrtpKeyMaterial.fromInline(keys.inline), keys);
    expect(SrtpKeyMaterial.fromInline('dG9vIHNob3J0'), isNull);
    expect(SrtpKeyMaterial.fromInline('not base64!'), isNull);
  });
}
