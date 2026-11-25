/// Loss-free sending for [RawDatagramSocket]s.
library;

import 'dart:collection';
import 'dart:io';

/// Sends datagrams in order without losing the ones the socket can't take
/// yet.
///
/// [RawDatagramSocket.send] is non-blocking and returns 0 when the socket
/// can't accept a datagram right now. The datagram is then simply not
/// sent. On Windows that happens for most back-to-back sends, e.g. the
/// several 20 ms RTP frames cut from one microphone chunk, or the three
/// RFC 4733 end packets. Such datagrams wait here and go out when the
/// socket reports [RawSocketEvent.write]; route that event to [flush].
///
/// Real-time media goes stale, so at most [maxQueued] datagrams wait; the
/// oldest are dropped beyond that.
class UdpSendQueue {
  UdpSendQueue(this.socket, {this.maxQueued = 25});

  final RawDatagramSocket socket;
  final int maxQueued;

  final Queue<_Datagram> _queue = Queue<_Datagram>();

  /// Datagrams dropped because the queue was full.
  int dropped = 0;

  int get pending => _queue.length;

  void send(List<int> data, InternetAddress address, int port) {
    _queue.add(_Datagram(data, address, port));
    if (_queue.length > maxQueued) {
      _queue.removeFirst();
      dropped++;
    }
    if (_queue.length == 1) flush();
  }

  /// Send as many queued datagrams as the socket accepts.
  void flush() {
    while (_queue.isNotEmpty) {
      final d = _queue.first;
      final int written;
      try {
        written = socket.send(d.data, d.address, d.port);
      } catch (_) {
        // Socket closed or unreachable destination: drop this one.
        _queue.removeFirst();
        continue;
      }
      if (written == 0) {
        socket.writeEventsEnabled = true;
        return;
      }
      _queue.removeFirst();
    }
  }

  void clear() => _queue.clear();
}

class _Datagram {
  _Datagram(this.data, this.address, this.port);
  final List<int> data;
  final InternetAddress address;
  final int port;
}
