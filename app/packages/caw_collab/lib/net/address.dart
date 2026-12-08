// What kind of network a peer's address is on (this device, a private network or the internet), the group the
// host's per-address limits count against, and the printable form of an IPv4-mapped IPv6 address.
import 'dart:io';
import 'dart:typed_data';

/// Where an address is, as the host's admission policy sees it.
enum NetAddressClass {
  /// This device: 127/8 and ::1.
  loopback,

  /// A private or link-local network: IPv4 10/8, 172.16/12, 192.168/16 and 169.254/16, IPv6 link-local fe80::/10,
  /// and an IPv6 unique local address (fc00::/7) inside a prefix this device holds itself ([NetPrefix]).
  private,

  /// Shared address space 100.64/10 (RFC 6598: carrier-grade NAT, and the overlay VPNs that borrow it), and any
  /// other unique local IPv6 address (overlay networks such as Tailscale's fd7a:115c:a1e0::/48, ZeroTier and CJDNS's
  /// fc00::/8 hand these out across the internet). Many strangers can share it, so admission treats it as [public]:
  /// a host on such a network would otherwise be reachable by everyone else on it. (An overlay network's peers get
  /// in under `NetAdmission.internetInvited`.)
  shared,

  /// Anything else: public addresses, and multicast, broadcast or unspecified ones (which never open a connection).
  public,
}

/// The IPv4 address inside an IPv4-mapped IPv6 address (::ffff:a.b.c.d), or null when [b] is not one.
Uint8List? _unmapped(Uint8List b) {
  if (b.length != 16 || b[10] != 0xff || b[11] != 0xff) return null;
  for (var i = 0; i < 10; i++) {
    if (b[i] != 0) return null;
  }
  return b.sublist(12);
}

/// An IPv6 network this device has an address in: its first [bits] bits of [bytes].
class NetPrefix {
  NetPrefix(List<int> bytes, int bits)
      : bytes = Uint8List.fromList(bytes),
        bits = bits.clamp(0, bytes.length * 8);
  final Uint8List bytes;
  final int bits;

  /// The shortest prefix taken from an interface: a shorter one (CJDNS puts all of fc00::/8 on its interface) would
  /// make a whole overlay network local, so it is narrowed to /64.
  static const minInterfaceBits = 48;

  /// The prefix of an interface address [a] whose prefix length is [prefixLength] (/64 when the platform gives none),
  /// narrowed to /64 when shorter than [minInterfaceBits].
  factory NetPrefix.ofInterface(InternetAddress a, int? prefixLength) {
    final n = prefixLength ?? 64;
    return NetPrefix(a.rawAddress, n < minInterfaceBits ? 64 : n);
  }

  bool contains(InternetAddress a) {
    final b = a.rawAddress;
    if (b.length != bytes.length) return false;
    for (var i = 0; i < bits; i++) {
      final m = 0x80 >> (i % 8);
      if ((b[i ~/ 8] & m) != (bytes[i ~/ 8] & m)) return false;
    }
    return true;
  }
}

bool _isUla(Uint8List b) => b.length == 16 && (b[0] & 0xfe) == 0xfc;

/// Whether [a] is a unique local IPv6 address (fc00::/7), wherever it is.
bool isUniqueLocal(InternetAddress a) => _isUla(a.rawAddress);

/// The prefixes of this device's own unique local IPv6 addresses ([NetPrefix.ofInterface], with the prefix length
/// `dart:io` reports for each), or none when the platform can't list its interfaces.
Future<List<NetPrefix>> localUlaPrefixes() async {
  try {
    final out = <NetPrefix>[];
    for (final i in await NetworkInterface.list(includeLoopback: false, type: InternetAddressType.IPv6)) {
      for (final a in i.addresses) {
        if (_isUla(a.rawAddress)) out.add(NetPrefix.ofInterface(a, a.prefixLength));
      }
    }
    return out;
  } on Object {
    return const [];
  }
}

/// The class of [a] ([NetAddressClass]); an IPv4-mapped IPv6 address counts as its IPv4 address. A unique local
/// IPv6 address is [NetAddressClass.private] only inside one of [local] (this device's own: [localUlaPrefixes]).
NetAddressClass netAddressClass(InternetAddress a, {Iterable<NetPrefix> local = const []}) {
  var b = a.rawAddress;
  if (b.length == 16) {
    final v4 = _unmapped(b);
    if (v4 == null) {
      var isLoop = b[15] == 1;
      for (var i = 0; i < 15 && isLoop; i++) {
        isLoop = b[i] == 0;
      }
      if (isLoop) return NetAddressClass.loopback;
      if (b[0] == 0xfe && (b[1] & 0xc0) == 0x80) return NetAddressClass.private; // fe80::/10
      if (_isUla(b)) return local.any((p) => p.contains(a)) ? NetAddressClass.private : NetAddressClass.shared; // fc00::/7
      return NetAddressClass.public;
    }
    b = v4;
  }
  if (b.length != 4) return NetAddressClass.public;
  if (b[0] == 127) return NetAddressClass.loopback;
  if (b[0] == 10) return NetAddressClass.private;
  if (b[0] == 172 && (b[1] & 0xf0) == 16) return NetAddressClass.private;
  if (b[0] == 192 && b[1] == 168) return NetAddressClass.private;
  if (b[0] == 169 && b[1] == 254) return NetAddressClass.private;
  if (b[0] == 100 && (b[1] & 0xc0) == 64) return NetAddressClass.shared; // 100.64/10
  return NetAddressClass.public;
}

/// Whether [a] is this device (only with [loopback]) or on a private network ([NetAddressClass.private], a unique
/// local address only inside [local]); shared address space ([NetAddressClass.shared]) is not.
bool isLanAddress(InternetAddress a, {bool loopback = true, Iterable<NetPrefix> local = const []}) =>
    switch (netAddressClass(a, local: local)) {
      NetAddressClass.loopback => loopback,
      NetAddressClass.private => true,
      NetAddressClass.shared || NetAddressClass.public => false,
    };

/// Whether a peer from an address of class [c] is off the host's network, as admission sees it: public or shared
/// address space.
bool isOffNetwork(NetAddressClass c) => c == NetAddressClass.public || c == NetAddressClass.shared;

/// Whether [a] is in the shared address space 100.64/10 (an IPv4-mapped IPv6 address as its IPv4 address).
bool isSharedAddressSpace(InternetAddress a) {
  final b = a.rawAddress.length == 16 ? _unmapped(a.rawAddress) : a.rawAddress;
  return b != null && b.length == 4 && b[0] == 100 && (b[1] & 0xc0) == 64;
}

/// [address] with an IPv4-mapped IPv6 address (what a dual-stack listener reports for an IPv4 peer) written as
/// its IPv4 address; anything else unchanged.
String netAddressText(String address) {
  final a = InternetAddress.tryParse(address);
  if (a == null || a.type != InternetAddressType.IPv6) return address;
  final v4 = _unmapped(a.rawAddress);
  return v4 == null ? address : v4.join('.');
}

/// What a connection's address counts as for the per-address limits: an IPv4 address itself (an IPv4-mapped IPv6
/// address as that IPv4 address), and an IPv6 address's network of [ipv6Bits] (16 to 64; /64 by default), since one
/// device can hold a whole /64 and pick a fresh address in it for each connection, and a subscriber is often given
/// a /56 or a /48. Anything unparsable stays as it is.
String netAddressGroup(String address, {int ipv6Bits = 64}) {
  final a = InternetAddress.tryParse(address);
  if (a == null || a.type != InternetAddressType.IPv6) return address;
  final b = a.rawAddress;
  if (b.length != 16) return address;
  final v4 = _unmapped(b);
  if (v4 != null) return v4.join('.');
  final bits = ipv6Bits.clamp(16, 64);
  final net = Uint8List(8);
  for (var i = 0; i < 8; i++) {
    final keep = (bits - i * 8).clamp(0, 8);
    net[i] = b[i] & (0xff << (8 - keep)) & 0xff;
  }
  return '${[for (var i = 0; i < 8; i += 2) ((net[i] << 8) | net[i + 1]).toRadixString(16)].join(':')}::/$bits';
}
