// A byte channel over a dart:io RawSocket (a RawSecureSocket once TLS is up), with a bounded write queue, so a
// connection can be ended at any point: closing the RawSocket aborts even a TLS handshake in progress.
//
// Fact (checked 2026-12-03 with the Dart 3.13.5 SDK, by experiment): destroying a Socket handed to
// SecureSocket.secureServer does not end a TLS handshake that the peer never finishes, while closing the RawSocket
// handed to RawSecureSocket.secureServer does; so the transport works on RawSockets.
import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:typed_data';

/// The most bytes a channel queues for a peer that does not read, by default; past it the channel is dropped. A
/// host sets its own, smaller bounds (`NetSettings.maxQueuedBytesBeforeWelcome` and `maxQueuedBytesAfterWelcome`).
const int maxQueuedBytes = 160 * 1024 * 1024;

/// One connection's bytes in and out.
class ByteChannel {
  ByteChannel(this._raw) {
    _raw.writeEventsEnabled = false;
    _sub = _raw.listen(_event, onError: (Object _) => _finish(), onDone: _finish);
  }

  final RawSocket _raw;
  late final StreamSubscription<RawSocketEvent> _sub;
  final _out = ListQueue<Uint8List>();
  int _offset = 0, _queued = 0;
  bool _closingWrite = false, _done = false;

  /// Bytes that arrived.
  void Function(Uint8List data)? onData;

  /// The peer closed, the connection failed or it was destroyed; called once.
  void Function()? onDone;

  String get remoteAddress {
    try {
      return _raw.remoteAddress.address;
    } catch (_) {
      return '';
    }
  }

  bool get isDone => _done;

  /// The most bytes this channel queues for a peer that does not read; past it the channel is dropped. A host
  /// keeps it small until the peer is a welcomed member, and about a catch-up's size after.
  int maxQueued = maxQueuedBytes;

  /// The bytes queued and not yet handed to the socket.
  int get queued => _queued;

  void _event(RawSocketEvent e) {
    switch (e) {
      case RawSocketEvent.read:
        final d = _raw.read();
        if (d != null && !_done) onData?.call(d);
      case RawSocketEvent.write:
        _pump();
      case RawSocketEvent.readClosed:
      case RawSocketEvent.closed:
        _finish();
    }
  }

  /// Queues [bytes] for the peer.
  void add(List<int> bytes) {
    if (_done || _closingWrite || bytes.isEmpty) return;
    _out.add(bytes is Uint8List ? bytes : Uint8List.fromList(bytes));
    _queued += bytes.length;
    if (_queued > maxQueued) return destroy();
    _pump();
  }

  void _pump() {
    try {
      while (_out.isNotEmpty) {
        final b = _out.first;
        final n = _raw.write(b, _offset);
        _offset += n;
        _queued -= n;
        if (_offset < b.length) {
          _raw.writeEventsEnabled = true;
          return;
        }
        _out.removeFirst();
        _offset = 0;
      }
      _raw.writeEventsEnabled = false;
      if (_closingWrite) _raw.shutdown(SocketDirection.send);
    } catch (_) {
      destroy();
    }
  }

  /// Sends what is queued, then closes the sending side; the peer's own close ends the channel.
  void closeWrite() {
    if (_done || _closingWrite) return;
    _closingWrite = true;
    _pump();
  }

  /// Closes the connection at once.
  void destroy() {
    try {
      _raw.close();
    } catch (_) {}
    _finish();
  }

  void _finish() {
    if (_done) return;
    _done = true;
    _out.clear();
    unawaited(_sub.cancel().catchError((Object _) {}));
    try {
      _raw.close();
    } catch (_) {}
    onDone?.call();
  }
}
