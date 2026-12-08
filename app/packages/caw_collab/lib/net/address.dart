// What kind of network a peer's address is on (this device, a private network or the internet), the group the
// host's per-address limits count against, and the printable form of an IPv4-mapped IPv6 address.
import 'dart:io';
import 'dart:typed_data';

/// Where an address is, as the host's admission policy sees it.
enum NetAddressClass {
  /// This device: 127/8 and ::1.
  loopback,

  /// A private or link-local network: IPv4 10/8, 172.16/12, 192.168/16 and 169.254/16, IPv6 unique local
  /// fc00::/7 and link-local fe80::/10.
  private,

  /// Shared address space 100.64/10 (RFC 6598): carrier-grade NAT, and the overlay VPNs that borrow it. A carrier
  /// hands it to many subscribers, so admission treats it as [public]: a host on such a network would otherwise be
  /// reachable by the carrier's other customers. (An overlay VPN's peers get in under `NetAdmission.internetInvited`.)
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

/// The class of [a] ([NetAddressClass]); an IPv4-mapped IPv6 address counts as its IPv4 address.
NetAddressClass netAddressClass(InternetAddress a) {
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
      if ((b[0] & 0xfe) == 0xfc) return NetAddressClass.private; // fc00::/7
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

/// Whether [a] is this device (only with [loopback]) or on a private network ([NetAddressClass.private]); shared
/// address space ([NetAddressClass.shared]) is not.
bool isLanAddress(InternetAddress a, {bool loopback = true}) => switch (netAddressClass(a)) {
      NetAddressClass.loopback => loopback,
      NetAddressClass.private => true,
      NetAddressClass.shared || NetAddressClass.public => false,
    };

/// Whether a peer from an address of class [c] is off the host's network, as admission sees it: public or shared
/// address space.
bool isOffNetwork(NetAddressClass c) => c == NetAddressClass.public || c == NetAddressClass.shared;

/// Whether [a] is in the shared address space 100.64/10 (an IPv4-mapped IPv6 address as its IPv4 address):
/// [NetAddressClass.shared].
bool isSharedAddressSpace(InternetAddress a) => netAddressClass(a) == NetAddressClass.shared;

/// [address] with an IPv4-mapped IPv6 address (what a dual-stack listener reports for an IPv4 peer) written as
/// its IPv4 address; anything else unchanged.
String netAddressText(String address) {
  final a = InternetAddress.tryParse(address);
  if (a == null || a.type != InternetAddressType.IPv6) return address;
  final v4 = _unmapped(a.rawAddress);
  return v4 == null ? address : v4.join('.');
}

/// What a connection's address counts as for the per-address limits: an IPv4 address itself (an IPv4-mapped IPv6
/// address as that IPv4 address), and an IPv6 address's /64 network, since one device can hold a whole /64 and
/// pick a fresh address in it for each connection. Anything unparsable stays as it is.
String netAddressGroup(String address) {
  final a = InternetAddress.tryParse(address);
  if (a == null || a.type != InternetAddressType.IPv6) return address;
  final b = a.rawAddress;
  if (b.length != 16) return address;
  final v4 = _unmapped(b);
  if (v4 != null) return v4.join('.');
  return '${[for (var i = 0; i < 8; i += 2) ((b[i] << 8) | b[i + 1]).toRadixString(16)].join(':')}::/64';
}
