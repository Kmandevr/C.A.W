// A STUN client (RFC 8489, compatible with RFC 5389): one Binding request over UDP to a public server, its answer
// parsed with strict bounds for the XOR-MAPPED-ADDRESS (or the older MAPPED-ADDRESS), and the user's consent
// gate in front of it: a public, third-party server learns this device's address, so nothing is sent until the
// user allows it (owner, 2026-12-08: STUN asks on first use).
//
// What it can tell: the public address and UDP port this device's traffic leaves from. The host listens on TCP,
// so the UDP port is not a way in; the address is what the host compares with its router mapping's (a different
// one means a second NAT or carrier-grade NAT beyond the router) and, when it is one of this device's own
// addresses, there is no NAT at all and the listening port is reachable as it is.
import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'invite.dart' show isValidInviteAddress;

/// RFC 8489 section 5: the fixed value in every STUN message's header.
const int stunMagicCookie = 0x2112A442;

/// The default STUN port (RFC 8489 section 18.6).
const int stunDefaultPort = 3478;

const _bindingRequest = 0x0001, _bindingSuccess = 0x0101;
const _attrMapped = 0x0001, _attrXorMapped = 0x0020;

/// The largest answer read: RFC 8489 section 6.1 keeps a STUN message over UDP within the path MTU; 1280 bytes
/// (IPv6's minimum MTU) bounds anything a Binding answer needs.
const int stunMaxMessageBytes = 1280;

/// The most attributes looked at in one answer.
const int stunMaxAttributes = 32;

/// One STUN server: a [host] (a DNS name or an IP literal) and a [port].
class StunServer {
  StunServer(this.host, [this.port = stunDefaultPort]) {
    if (!isValidInviteAddress(host)) throw ArgumentError.value(host, 'host', 'not an IP literal or a host name');
    if (port < 1 || port > 65535) throw ArgumentError.value(port, 'port');
  }

  final String host;
  final int port;

  /// `host`, `host:port` or `[v6]:port` (at most 260 characters); null when malformed.
  static StunServer? tryParse(String text) {
    final t = text.trim();
    if (t.isEmpty || t.length > 260) return null;
    String host;
    var port = stunDefaultPort;
    if (t.startsWith('[')) {
      final close = t.indexOf(']');
      if (close < 0) return null;
      host = t.substring(1, close);
      final rest = t.substring(close + 1);
      if (rest.isNotEmpty) {
        if (!rest.startsWith(':')) return null;
        final p = _port(rest.substring(1));
        if (p == null) return null;
        port = p;
      }
      if (InternetAddress.tryParse(host)?.type != InternetAddressType.IPv6) return null;
    } else if (':'.allMatches(t).length == 1) {
      final i = t.indexOf(':');
      host = t.substring(0, i);
      final p = _port(t.substring(i + 1));
      if (p == null) return null;
      port = p;
    } else {
      host = t; // a bare name, IPv4 or unbracketed IPv6 literal
    }
    try {
      return StunServer(host, port);
    } on ArgumentError {
      return null;
    }
  }

  static int? _port(String s) {
    if (!RegExp(r'^[0-9]{1,5}$').hasMatch(s)) return null;
    final p = int.parse(s);
    return p >= 1 && p <= 65535 ? p : null;
  }

  String encode() => host.contains(':') ? '[$host]:$port' : '$host:$port';

  @override
  String toString() => encode();

  @override
  bool operator ==(Object other) => other is StunServer && other.host == host && other.port == port;

  @override
  int get hashCode => Object.hash(host, port);
}

/// The servers asked when the user has not chosen any.
///
/// [Fact] Cloudflare documents a STUN service at stun.cloudflare.com, 3478/udp, and says it "is free and unlimited"
/// (developers.cloudflare.com/realtime/turn/ and its FAQ, read 2026-12-08). Google's well-known stun.l.google.com
/// has no primary source from Google, so it is not a default (a user may add it).
final List<StunServer> defaultStunServers = List.unmodifiable([StunServer('stun.cloudflare.com', 3478)]);

/// Whether the user lets this device ask a public STUN server for its address.
enum StunConsent {
  /// Not asked yet: nothing is sent; the controller reports that it needs consent.
  unknown,
  allowed,
  denied,
}

/// What a STUN server saw: the address and UDP port this device's packets came from.
class StunMapping {
  const StunMapping(this.address, this.port, this.server);
  final InternetAddress address;
  final int port;
  final StunServer server;

  @override
  String toString() => 'StunMapping(${address.address}:$port via $server)';
}

/// A Binding request (RFC 8489 section 6) with the 12-byte [transactionId] and no attributes.
Uint8List stunBindingRequest(Uint8List transactionId) {
  if (transactionId.length != 12) throw ArgumentError('the transaction id is 12 bytes');
  final b = ByteData(20)
    ..setUint16(0, _bindingRequest)
    ..setUint16(2, 0)
    ..setUint32(4, stunMagicCookie);
  final out = b.buffer.asUint8List();
  out.setRange(8, 20, transactionId);
  return out;
}

/// The mapped address in [data], a Binding success answer to [transactionId], or null when [data] is anything
/// else: over [stunMaxMessageBytes], not a STUN message, another transaction, a length that disagrees with the
/// datagram, an attribute that runs past the end, more than [stunMaxAttributes] attributes, or no usable address.
/// XOR-MAPPED-ADDRESS wins over MAPPED-ADDRESS (RFC 8489 section 14.2); never throws.
({InternetAddress address, int port})? parseStunBindingResponse(Uint8List data, Uint8List transactionId) {
  if (data.length < 20 || data.length > stunMaxMessageBytes || transactionId.length != 12) return null;
  final b = ByteData.sublistView(data);
  if (data[0] & 0xc0 != 0) return null; // the two top bits of every STUN message are zero
  if (b.getUint16(0) != _bindingSuccess || b.getUint32(4) != stunMagicCookie) return null;
  final length = b.getUint16(2);
  if (length % 4 != 0 || length + 20 != data.length) return null;
  for (var i = 0; i < 12; i++) {
    if (data[8 + i] != transactionId[i]) return null;
  }
  ({InternetAddress address, int port})? xor, plain;
  var at = 20, count = 0;
  while (at < data.length) {
    if (++count > stunMaxAttributes || at + 4 > data.length) return null;
    final type = b.getUint16(at), len = b.getUint16(at + 2);
    final start = at + 4, end = start + len;
    if (end > data.length) return null;
    if (type == _attrXorMapped) xor ??= _address(data, start, len, xored: true);
    if (type == _attrMapped) plain ??= _address(data, start, len, xored: false);
    at = end + ((4 - len % 4) % 4); // attributes are padded to 4 bytes
  }
  return xor ?? plain;
}

({InternetAddress address, int port})? _address(Uint8List data, int at, int len, {required bool xored}) {
  if (len < 4) return null;
  final family = data[at + 1];
  final size = family == 1 ? 4 : family == 2 ? 16 : 0;
  if (size == 0 || len != 4 + size) return null;
  var port = (data[at + 2] << 8) | data[at + 3];
  final raw = Uint8List.fromList(data.sublist(at + 4, at + 4 + size));
  if (xored) {
    port ^= stunMagicCookie >> 16;
    // The address is XORed with the cookie and then (IPv6) the transaction id: bytes 4..19 of the header.
    for (var i = 0; i < size; i++) {
      raw[i] ^= data[4 + i];
    }
  }
  try {
    return (address: InternetAddress.fromRawAddress(raw), port: port);
  } on ArgumentError {
    return null;
  }
}

/// Asks STUN servers for this device's public address over UDP. Each server gets the request up to [attempts]
/// times, waiting [firstWait] then twice as long each time (RFC 8489 section 6.2.1's doubling, with fewer tries),
/// and an answer from any other address, or for another transaction, is ignored.
class StunClient {
  StunClient(
      {this.firstWait = const Duration(milliseconds: 500),
      this.attempts = 3,
      Future<List<InternetAddress>> Function(String host)? lookup,
      Random? random})
      : _lookup = lookup ?? ((h) => InternetAddress.lookup(h)),
        _random = random ?? Random.secure();

  final Duration firstWait;
  final int attempts;
  final Future<List<InternetAddress>> Function(String host) _lookup;
  final Random _random;

  /// What [server] sees of this device, or null when it can't be reached or answers nothing usable. Never throws.
  /// Asks over [family] (IPv4 by default, the address a NAT hides).
  Future<StunMapping?> query(StunServer server, {InternetAddressType family = InternetAddressType.IPv4}) async {
    RawDatagramSocket? socket;
    try {
      final literal = InternetAddress.tryParse(server.host);
      final List<InternetAddress> found =
          literal != null ? [literal] : await _lookup(server.host).timeout(const Duration(seconds: 5));
      final to = found.where((a) => a.type == family).firstOrNull;
      if (to == null) return null;
      final s = socket = await RawDatagramSocket.bind(
          family == InternetAddressType.IPv6 ? InternetAddress.anyIPv6 : InternetAddress.anyIPv4, 0);
      final tx = Uint8List.fromList(List.generate(12, (_) => _random.nextInt(256)));
      final request = stunBindingRequest(tx);
      final answer = Completer<({InternetAddress address, int port})?>();
      s.listen((e) {
        if (e != RawSocketEvent.read || answer.isCompleted) return;
        final d = s.receive();
        if (d == null || d.address != to || d.port != server.port) return;
        final m = parseStunBindingResponse(d.data, tx);
        if (m != null) answer.complete(m);
      });
      var wait = firstWait;
      for (var i = 0; i < attempts && !answer.isCompleted; i++) {
        s.send(request, to, server.port);
        try {
          final m = await answer.future.timeout(wait);
          if (m != null) return StunMapping(m.address, m.port, server);
        } on TimeoutException {
          wait *= 2;
        }
      }
      return null;
    } on Object {
      return null;
    } finally {
      socket?.close();
    }
  }
}

/// Why a [StunGate] run found no address.
enum StunOutcome {
  /// An address was found ([StunGate.mapping]).
  found,

  /// The user has not been asked yet: nothing was sent.
  needsConsent,

  /// The user said no: nothing was sent.
  denied,

  /// STUN is switched off in the settings, or no server is set.
  off,

  /// No server answered.
  failed,
}

/// The consent gate in front of [StunClient]: [run] sends nothing unless [consent] is [StunConsent.allowed].
class StunGate {
  StunGate({required this.consent, required List<StunServer> servers, StunClient? client, this.enabled = true})
      : servers = List.unmodifiable(servers),
        _client = client ?? StunClient();

  StunConsent consent;
  final List<StunServer> servers;

  /// The settings' STUN switch: off sends nothing whatever [consent] says.
  final bool enabled;
  final StunClient _client;

  /// What the last [run] found.
  StunMapping? mapping;
  StunOutcome? last;

  /// Whether a screen should ask the user now (STUN is on, there are servers, and the user was never asked).
  bool get needsConsent => enabled && servers.isNotEmpty && consent == StunConsent.unknown;

  /// Asks the servers in order until one answers, if allowed. Never throws.
  Future<StunOutcome> run() async {
    mapping = null;
    if (!enabled || servers.isEmpty) return last = StunOutcome.off;
    if (consent == StunConsent.unknown) return last = StunOutcome.needsConsent;
    if (consent == StunConsent.denied) return last = StunOutcome.denied;
    for (final s in servers) {
      final m = await _client.query(s);
      if (m != null) {
        mapping = m;
        return last = StunOutcome.found;
      }
    }
    return last = StunOutcome.failed;
  }
}
