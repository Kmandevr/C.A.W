// One UDP request and its answer for NAT-PMP and PCP: sends from the chosen local address, retransmits on a
// doubling schedule until a deadline, and accepts only datagrams from the server's address and port, within a size cap.
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'address.dart';

/// The answer to [udpExchange]: the accepted datagram, or why there is none.
class UdpReply {
  const UdpReply(this.data) : error = null;
  const UdpReply.none(this.error) : data = null;

  final Uint8List? data;

  /// Null when nothing answered in time; else a local socket error.
  final String? error;
}

/// Sends [request] from [local] (port chosen by the system) to [server]:[port] and returns the first datagram from
/// exactly that address and port, no longer than [maxBytes], that [accept] takes. It retransmits after [initial],
/// doubling each time, until [timeout]. Never throws.
///
/// The doubling from 250 ms is RFC 6886 section 3.1's schedule for NAT-PMP; PCP (RFC 6887 section 8.1.1)
/// recommends 3 s and no end, which suits a client with nowhere else to go, but this package wants an answer within
/// [timeout] so that it can fall back to the next method, so it uses the shorter schedule for both.
Future<UdpReply> udpExchange({
  required InternetAddress local,
  required InternetAddress server,
  required int port,
  required Uint8List request,
  required bool Function(Uint8List data) accept,
  required Duration timeout,
  Duration initial = const Duration(milliseconds: 250),
  int maxBytes = 1100,
}) async {
  RawDatagramSocket socket;
  try {
    socket = await RawDatagramSocket.bind(local, 0).timeout(timeout);
  } catch (e) {
    return UdpReply.none('cannot open a UDP socket on ${local.address}: ${_short(e)}');
  }
  final done = Completer<UdpReply>();
  Timer? resend;
  final deadline = Timer(timeout, () {
    if (!done.isCompleted) done.complete(const UdpReply.none(null));
  });
  var wait = initial;
  void send() {
    if (done.isCompleted) return;
    try {
      socket.send(request, server, port);
    } catch (e) {
      if (!done.isCompleted) done.complete(UdpReply.none('cannot send to ${server.address}: ${_short(e)}'));
      return;
    }
    resend = Timer(wait, send);
    wait *= 2;
  }

  final sub = socket.listen((event) {
    if (event != RawSocketEvent.read || done.isCompleted) return;
    Datagram? d;
    while ((d = socket.receive()) != null) {
      final g = d!;
      if (g.port != port || !sameAddress(g.address, server) || g.data.length > maxBytes) continue;
      bool ok;
      try {
        ok = accept(g.data);
      } catch (_) {
        ok = false;
      }
      if (ok && !done.isCompleted) {
        done.complete(UdpReply(g.data));
        return;
      }
    }
  }, onError: (Object e) {
    if (!done.isCompleted) done.complete(UdpReply.none('socket error: ${_short(e)}'));
  });
  send();
  final reply = await done.future;
  deadline.cancel();
  resend?.cancel();
  await sub.cancel();
  socket.close();
  return reply;
}

String _short(Object e) => e is SocketException ? (e.osError?.message ?? e.message) : '$e';
