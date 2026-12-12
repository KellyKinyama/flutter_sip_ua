# flutter_sip_ua

Pure-Dart SIP user agent and Flutter client for the dart-pbx server. The UI is
modelled on [InnovateAsterisk Browser-Phone](https://github.com/InnovateAsterisk/Browser-Phone)
with a Riverpod-driven state layer and a modular widget tree.

**Repository:** <https://github.com/KellyKinyama/flutter_sip_ua>

## Features

- Pure-Dart SIP signalling stack (`lib/sip/`) — registration, calls, MESSAGE,
  digest auth, SDP, RTP/RTCP helpers.
- Pure-Dart media path — G.711 codec, RTP packetizer, jitter buffer. No
  `flutter_webrtc`, no libwebrtc binary.
- Multiple transports out of the box: **WS/WSS**, **UDP**, **TCP/TLS**,
  **SIP over QUIC** (calls survive network changes), and optional
  **RTP-over-QUIC datagrams** (`pure_dart_quic`).
- Riverpod-based state management (`lib/providers/sip_providers.dart`).
- Browser-Phone-style UI:
  - Two-pane shell with buddy sidebar + active stream.
  - Modular call screen (`lib/ui/widgets/call/`).
  - Dialer sheet, message composer, transfer sheet.
- Light **and** dark themes that mirror `phone.light.css` / `phone.dark.css`.
  Theme choice is persisted via SharedPreferences and toggled from the sidebar
  toolbar (system → light → dark).

## Why not `dart-sip-ua` + `flutter_webrtc`?

[`dart-sip-ua`](https://github.com/cloudwebrtc/dart-sip-ua) is a JsSIP port that
delegates all media to [`flutter_webrtc`](https://github.com/flutter-webrtc/flutter-webrtc),
which bundles **libwebrtc** — roughly 10M lines of C++ extracted from Chromium,
shipped as tens of megabytes of native binaries per platform. `flutter_sip_ua`
keeps the entire stack — signalling, transport, RTP, codecs — in **pure Dart**,
targeting the same capability surface as
[`dart-webrtc`](https://github.com/flutter-webrtc/dart-webrtc) without the
native dependency.

| | `dart-sip-ua` + `flutter_webrtc` | `flutter_sip_ua` |
| --- | --- | --- |
| Language end-to-end | Dart + ~10M LOC C++ (libwebrtc) | Pure Dart |
| Binary footprint | Tens of MB of native libs per ABI/platform | Kilobytes |
| Native toolchain | NDK / CocoaPods / MSVC / depot_tools | None |
| Web support | Browser's WebRTC (different impl) | Same Dart SIP stack; media in the browser's own WebRTC |
| Transports | WS / WSS only | WS / WSS / UDP / TCP / TLS / SIP over QUIC, QUIC datagrams |
| Memory safety | C++ attack surface | Dart, memory-safe |
| Debuggability | RTC_LOG + Chromium source | Set a breakpoint |

### Transports beyond WebSockets

`dart-sip-ua` is effectively WebSocket-only — a browser-era constraint
inherited from JsSIP. `flutter_sip_ua` ships:

- **WS / WSS** via `web_socket_channel` (works on `dart:io` and web).
- **UDP** via `RawDatagramSocket` (`lib/sip/transport_udp_io.dart`) — talk
  directly to Asterisk / FreeSWITCH / Kamailio on `:5060` with no WS gateway.
- **SIP over QUIC** via [`dart_quiche`](https://github.com/KellyKinyama/dart-quiche)
  (`lib/sip/transport_quic_io.dart`): `sip:host;transport=quic` (UDP 443,
  ALPN `sip`, as dart-pbx serves it). One QUIC stream per transaction, the
  server's certificate checked against the OS roots, and **connection
  migration**: moving between Wi-Fi and mobile data keeps the connection,
  the registration and calls. The transport rebinds by itself when the
  device's addresses change; apps with a connectivity listener can call
  `SipUserAgent.networkChanged()`.
- **RTP over QUIC** (draft-ietf-avtcore-rtp-over-quic-14, `QUIC/RTP/AVP`)
  with SIP over QUIC: the call's audio rides one QUIC connection to the
  PBX's media port (its certificate pinned by the SDP fingerprint), which
  survives network changes like the signalling does. On by default with
  `transport=quic` (`SipAccount.rtpOverQuic`); a 488 falls back to RTP.
  Video rides the same connection (its own flow); the phone proves it is
  the party the PBX expects with a certificate named in its SDP
  (`a=fingerprint`, mutual TLS); a `RateAdaptiveEncoder` follows the
  connection's congestion-controlled rate. `videoSessionOf(callId)` gives
  a call's video.
- **RTP-over-QUIC datagrams** via `pure_dart_quic` — multiplexed,
  congestion-controlled, NAT/firewall-friendly.
- A pluggable transport interface so **TCP**, **TLS**, **SCTP**, or
  **WebTransport** can be added without native plugin work.

### Current state vs. roadmap

Today: G.711 audio, RTP/RTCP, jitter buffer, SIP REGISTER / INVITE / MESSAGE,
RFC 2617 digest, WS/WSS/UDP/TCP/TLS, SIP over QUIC, optional QUIC datagrams.

**In a browser** (the web build) the same `SipUserAgent` signals over
WS/WSS, and a call's media is the browser's own `RTCPeerConnection`
(`lib/sip/webrtc`): ICE, DTLS-SRTP, Opus or G.711, echo cancellation, the
microphone, the far end played out. Its SDP goes into SIP whole (no
trickle). Calls out, answers (including INVITEs without SDP), hold and
resume (re-offers both ways), mute, DTMF (`RTCDTMFSender`), and
`webRtcStats(callId)` for call quality. `SipAccount.iceServers` gives it
STUN/TURN servers (TURN REST credentials). The other end must speak
WebRTC: a PBX that terminates it (dart-pbx with `srtp: dtls` on the
browser's extension) or another WebRTC client; an offer of plain RTP is
refused with 488. Audio only on web so far. Tested end to end against
dart-pbx in headless Chrome/Edge (dart_pabx
`interop/flutter_sip_ua/test/web_interop_test.dart`).

Planned (pure-Dart parity with `dart-webrtc`): ICE / STUN / TURN, DTLS-SRTP,
Opus, video codecs (VP8 / H.264), data channels, AEC / AGC.

`dart-sip-ua` + `flutter_webrtc` is more battle-tested *today* because it
inherits everything from libwebrtc. `flutter_sip_ua` is the better fit when you
want a small, auditable, web-friendly client that speaks to a real SIP server
without dragging a Chromium-derived binary into your app.

## Getting started

```sh
flutter pub get
flutter run -d windows   # or chrome / android / ios / linux / macos
```

Tests:

```sh
flutter test
```

## Project layout

```
lib/
  main.dart
  providers/sip_providers.dart   # Riverpod facade over the SIP UA + UI state
  sip/                           # Pure-Dart SIP UA, SDP, transport, audio/video
  ui/
    theme.dart                   # Light/dark ThemeData built from BP palette
    bp_palette.dart              # Browser-Phone color tokens + ThemeExtension
    home_page.dart               # Two-pane shell + dialer sheet
    call_page.dart               # Slim call orchestrator
    widgets/
      buddy_sidebar.dart         # Left rail incl. theme toggle
      dial_pad.dart
      dialer_action_row.dart
      call/                      # Modular call UI pieces
```

## Links

- Source: <https://github.com/KellyKinyama/flutter_sip_ua>
- Issues: <https://github.com/KellyKinyama/flutter_sip_ua/issues>
- Browser-Phone reference: <https://github.com/InnovateAsterisk/Browser-Phone>
