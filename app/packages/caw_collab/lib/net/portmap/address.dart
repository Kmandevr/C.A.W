// Port mapping's shared types and address helpers: protocols and methods, what a gateway granted, and the address
// classes that tell a usable public address from carrier-grade NAT (100.64/10) and a private (double-NAT) one.
import 'dart:io';
import 'dart:typed_data';

/// The transport protocol a mapping forwards.
enum MapProtocol {
  tcp(6, 'TCP'),
  udp(17, 'UDP');

  const MapProtocol(this.ianaNumber, this.upnpName);

  /// The IANA protocol number PCP carries (RFC 6887 section 11.1: 6 for TCP, 17 for UDP).
  final int ianaNumber;

  /// The name UPnP's `NewProtocol` argument takes.
  final String upnpName;
}

/// How a mapping was made.
enum MapMethod { pcp, natPmp, upnp }

/// What a gateway granted: [externalAddress]:[externalPort] forwards to [internalAddress]:[internalPort] until
/// [lifetime] after [grantedAt]. A delete's answer has a zero [lifetime]; a granted mapping never has.
class Mapping {
  const Mapping({
    required this.method,
    required this.protocol,
    required this.internalAddress,
    required this.internalPort,
    required this.externalAddress,
    required this.externalPort,
    required this.lifetime,
    required this.grantedAt,
  });

  final MapMethod method;
  final MapProtocol protocol;
  final InternetAddress internalAddress;
  final int internalPort;
  final InternetAddress externalAddress;
  final int externalPort;
  final Duration lifetime;
  final DateTime grantedAt;

  /// When the gateway drops it unless renewed.
  DateTime get expiresAt => grantedAt.add(lifetime);

  @override
  String toString() => 'Mapping(${method.name} ${protocol.name} ${externalAddress.address}:$externalPort -> '
      '${internalAddress.address}:$internalPort, ${lifetime.inSeconds}s)';
}

/// Why one method did not produce a mapping.
enum MapFailureKind {
  /// Nothing answered, or the answer said the gateway doesn't speak this protocol or version.
  unsupported,

  /// The gateway answered and said no (switched off, not authorised).
  refused,

  /// The external port is held by another mapping.
  conflict,

  /// The gateway is out of mappings or the user's quota is spent.
  noResources,

  /// The gateway offers only permanent mappings (UPnP error 725), which this package refuses to make.
  permanentOnly,

  /// The gateway has no external address (no uplink yet).
  noExternalAddress,

  /// An answer that broke the protocol or this package's limits.
  malformed,

  /// A local network error (no route, socket refused).
  network,
}

/// One method's outcome: a [mapping] or a [failure] with a short English [detail].
class MapAttempt {
  const MapAttempt.success(Mapping this.mapping)
      : failure = null,
        detail = '';
  const MapAttempt.fail(MapFailureKind this.failure, this.detail) : mapping = null;

  final Mapping? mapping;
  final MapFailureKind? failure;
  final String detail;

  bool get ok => mapping != null;

  @override
  String toString() => ok ? 'MapAttempt($mapping)' : 'MapAttempt(${failure!.name}: $detail)';
}

/// The class of an external address a gateway reports.
enum ExternalClass {
  /// Reachable from the internet as far as this device can tell.
  public,

  /// Shared address space (100.64.0.0/10, RFC 6598): the ISP's carrier-grade NAT sits beyond the router.
  cgnat,

  /// A private or local address: another NAT sits beyond the router.
  private,

  /// The all-zeros address: the gateway has no external address.
  unspecified,
}

/// Classifies [a]. IPv4: 0.0.0.0 is unspecified; 100.64/10 carrier-grade NAT; 10/8, 172.16/12, 192.168/16, 169.254/16
/// and 127/8 private. IPv6: :: is unspecified; fc00::/7 (unique local), fe80::/10 (link-local) and ::1 private; an
/// IPv4-mapped address is classified as its IPv4 address.
ExternalClass classifyExternal(InternetAddress a) {
  final b = a.rawAddress;
  if (b.length == 16 && isV4Mapped(b)) return _classifyV4(b.sublist(12));
  if (b.length == 4) return _classifyV4(b);
  if (b.every((x) => x == 0)) return ExternalClass.unspecified;
  if ((b[0] & 0xfe) == 0xfc) return ExternalClass.private;
  if (b[0] == 0xfe && (b[1] & 0xc0) == 0x80) return ExternalClass.private;
  if (a.isLoopback) return ExternalClass.private;
  return ExternalClass.public;
}

ExternalClass _classifyV4(List<int> b) {
  if (b.every((x) => x == 0)) return ExternalClass.unspecified;
  if (b[0] == 100 && (b[1] & 0xc0) == 64) return ExternalClass.cgnat;
  if (b[0] == 10 || b[0] == 127) return ExternalClass.private;
  if (b[0] == 172 && (b[1] & 0xf0) == 16) return ExternalClass.private;
  if (b[0] == 192 && b[1] == 168) return ExternalClass.private;
  if (b[0] == 169 && b[1] == 254) return ExternalClass.private;
  return ExternalClass.public;
}

/// Whether the 16 bytes [b] hold an IPv4-mapped IPv6 address (::ffff:0:0/96), checking all 96 prefix bits as
/// RFC 6887 section 5 requires.
bool isV4Mapped(List<int> b) {
  if (b.length != 16) return false;
  for (var i = 0; i < 10; i++) {
    if (b[i] != 0) return false;
  }
  return b[10] == 0xff && b[11] == 0xff;
}

/// [a] in PCP's 128-bit address field: an IPv6 address as it is, an IPv4 one IPv4-mapped (RFC 6887 section 5).
Uint8List pcpAddressBytes(InternetAddress a) {
  final raw = a.rawAddress;
  if (raw.length == 16) return Uint8List.fromList(raw);
  return Uint8List(16)
    ..[10] = 0xff
    ..[11] = 0xff
    ..setRange(12, 16, raw);
}

/// PCP's all-zeros address for [type]: :: for IPv6, ::ffff:0:0 for IPv4 (RFC 6887 section 5).
Uint8List pcpAllZeros(InternetAddressType type) =>
    type == InternetAddressType.IPv6 ? Uint8List(16) : pcpAddressBytes(InternetAddress('0.0.0.0'));

/// Reads PCP's 128-bit address field back: an IPv4-mapped one as IPv4.
InternetAddress pcpAddressFrom(List<int> b16) {
  if (isV4Mapped(b16)) return InternetAddress.fromRawAddress(Uint8List.fromList(b16.sublist(12)));
  return InternetAddress.fromRawAddress(Uint8List.fromList(b16), type: InternetAddressType.IPv6);
}

/// Whether [a] and [b] are the same address (scope ignored).
bool sameAddress(InternetAddress a, InternetAddress b) {
  final x = a.rawAddress, y = b.rawAddress;
  if (x.length != y.length) return false;
  for (var i = 0; i < x.length; i++) {
    if (x[i] != y[i]) return false;
  }
  return true;
}

/// Whether [a] lies in the network [net]/[prefixLength] (both the same family).
bool inSubnet(InternetAddress a, InternetAddress net, int prefixLength) {
  final x = a.rawAddress, y = net.rawAddress;
  if (x.length != y.length || prefixLength < 0 || prefixLength > x.length * 8) return false;
  var bits = prefixLength;
  for (var i = 0; i < x.length && bits > 0; i++, bits -= 8) {
    final mask = bits >= 8 ? 0xff : (0xff << (8 - bits)) & 0xff;
    if ((x[i] & mask) != (y[i] & mask)) return false;
  }
  return true;
}

/// Whether [a] is an IPv6 link-local address (fe80::/10).
bool isLinkLocalV6(InternetAddress a) {
  final b = a.rawAddress;
  return b.length == 16 && b[0] == 0xfe && (b[1] & 0xc0) == 0x80;
}
