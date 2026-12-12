import 'transport.dart';

SipTransport createQuicTransport({
  required String remoteHost,
  required int remotePort,
}) => throw UnsupportedError(
  'QUIC SIP transport is not supported on this platform',
);
