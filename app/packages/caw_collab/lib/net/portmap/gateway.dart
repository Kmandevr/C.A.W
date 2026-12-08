// Finds the default gateway and this device's address toward it. dart:io has no routing-table API, so: Linux and
// Android read /proc/net/route and /proc/net/ipv6_route; Windows runs `route print` (bounded by a timeout); anything
// else, or a failure, falls back to a guess from an interface's subnet. Every step fails quietly to "none found".
//
// Assumption (not checked on a device, 2026-12-08): Android may deny apps /proc/net/* under SELinux on newer
// versions; the subnet guess then stands in. The `route print` parsing follows its usual English layout of numeric
// columns and has not been run on Windows here.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'address.dart';

/// A default gateway and the local address on its network.
class Gateway {
  const Gateway(
      {required this.address, required this.local, this.interfaceName, this.guessed = false, this.localPrefixLength});

  /// The router (an IPv6 link-local one carries its scope, e.g. `fe80::1%wlan0`).
  final InternetAddress address;

  /// This device's address on the router's network, which requests are sent from.
  final InternetAddress local;
  final String? interfaceName;

  /// True when [address] is only the subnet's first host, guessed for want of a routing table. A PortMapper sends
  /// nothing to it until the user confirms it; UPnP then accepts a responder on the same subnet in its place.
  final bool guessed;

  /// The prefix length of [local]'s network when known (the guessed case's subnet check uses it).
  final int? localPrefixLength;

  @override
  String toString() => 'Gateway(${address.address} via ${local.address}${guessed ? ', guessed' : ''})';
}

/// Finds gateways for one address family. The seam tests replace.
abstract interface class GatewayFinder {
  /// The candidates, best first; empty when none can be found. Never throws.
  Future<List<Gateway>> find(InternetAddressType type);
}

/// A route read from a routing table: the gateway and, when the table names it, the interface or local address.
typedef RouteEntry = ({InternetAddress gateway, String? interfaceName, InternetAddress? local, int metric});

/// The system's gateways (see the file comment).
class SystemGatewayFinder implements GatewayFinder {
  const SystemGatewayFinder({this.timeout = const Duration(seconds: 3)});

  final Duration timeout;

  @override
  Future<List<Gateway>> find(InternetAddressType type) async {
    try {
      return await _find(type).timeout(timeout, onTimeout: () => const []);
    } catch (_) {
      return const [];
    }
  }

  Future<List<Gateway>> _find(InternetAddressType type) async {
    final v6 = type == InternetAddressType.IPv6;
    final interfaces =
        await NetworkInterface.list(includeLoopback: false, includeLinkLocal: true, type: type);
    var routes = <RouteEntry>[];
    if (Platform.isLinux || Platform.isAndroid) {
      routes = await _readRoutes(v6 ? '/proc/net/ipv6_route' : '/proc/net/route', v6);
    } else if (Platform.isWindows) {
      final out = await _run('route', ['print', v6 ? '-6' : '-4']);
      if (out != null) routes = v6 ? parseWindowsRoutePrint6(out) : parseWindowsRoutePrint4(out);
    }
    final found = resolveGateways(routes, interfaces);
    if (found.isNotEmpty || v6) return found;
    return guessGateways(interfaces);
  }

  Future<List<RouteEntry>> _readRoutes(String path, bool v6) async {
    try {
      final f = File(path);
      if (await f.length() > 1 << 20) return const [];
      final text = await f.readAsString();
      return v6 ? parseProcIpv6Route(text) : parseProcNetRoute(text);
    } catch (_) {
      return const [];
    }
  }

  Future<String?> _run(String exe, List<String> args) async {
    Process p;
    try {
      p = await Process.start(exe, args, runInShell: false);
    } catch (_) {
      return null;
    }
    final out = StringBuffer();
    var size = 0;
    final sub = p.stdout.transform(const SystemEncoding().decoder).listen((s) {
      size += s.length;
      if (size <= 256 * 1024) out.write(s);
    });
    unawaited(p.stderr.drain<void>().catchError((_) {}));
    final code = await p.exitCode.timeout(timeout, onTimeout: () {
      p.kill();
      return -1;
    });
    await sub.cancel();
    return code == 0 ? out.toString() : null;
  }
}

/// Parses Linux's /proc/net/route: default routes (destination and mask 0, the RTF_GATEWAY flag 0x2) with their
/// gateway, lowest metric first. Fields are hex in host byte order, which is little-endian on the platforms C.A.W
/// targets (an assumption for any big-endian one).
List<RouteEntry> parseProcNetRoute(String text) {
  final out = <RouteEntry>[];
  for (final line in const LineSplitter().convert(text).skip(1)) {
    final f = line.trim().split(RegExp(r'\s+'));
    if (f.length < 8) continue;
    final dest = int.tryParse(f[1], radix: 16), gw = int.tryParse(f[2], radix: 16);
    final flags = int.tryParse(f[3], radix: 16), metric = int.tryParse(f[6]), mask = int.tryParse(f[7], radix: 16);
    if (dest != 0 || mask != 0 || gw == null || gw == 0 || flags == null || flags & 0x2 == 0 || metric == null) {
      continue;
    }
    final raw = Uint8List.fromList([gw & 0xff, (gw >> 8) & 0xff, (gw >> 16) & 0xff, (gw >> 24) & 0xff]);
    out.add((gateway: InternetAddress.fromRawAddress(raw), interfaceName: f[0], local: null, metric: metric));
  }
  out.sort((a, b) => a.metric.compareTo(b.metric));
  return out;
}

/// Parses Linux's /proc/net/ipv6_route: default routes (::/0) with a non-zero next hop, lowest metric first. A
/// link-local next hop gets its interface as scope.
List<RouteEntry> parseProcIpv6Route(String text) {
  final out = <RouteEntry>[];
  for (final line in const LineSplitter().convert(text)) {
    final f = line.trim().split(RegExp(r'\s+'));
    if (f.length < 10 || f[0].length != 32 || f[4].length != 32) continue;
    if (f[0] != '0' * 32 || f[1] != '00' || f[4] == '0' * 32) continue;
    final metric = int.tryParse(f[5], radix: 16);
    final raw = Uint8List(16);
    for (var i = 0; i < 16; i++) {
      final v = int.tryParse(f[4].substring(i * 2, i * 2 + 2), radix: 16);
      if (v == null) break;
      raw[i] = v;
    }
    if (metric == null) continue;
    var gw = InternetAddress.fromRawAddress(raw, type: InternetAddressType.IPv6);
    if (isLinkLocalV6(gw)) gw = InternetAddress.tryParse('${gw.address}%${f[9]}') ?? gw;
    out.add((gateway: gw, interfaceName: f[9], local: null, metric: metric));
  }
  out.sort((a, b) => a.metric.compareTo(b.metric));
  return out;
}

/// Parses `route print -4`: Active Routes lines `0.0.0.0 0.0.0.0 <gateway> <interface address> <metric>`; an
/// "On-link" gateway or the persistent-routes lines (no interface column) don't match.
List<RouteEntry> parseWindowsRoutePrint4(String text) {
  final out = <RouteEntry>[];
  final re = RegExp(r'^\s*0\.0\.0\.0\s+0\.0\.0\.0\s+(\S+)\s+(\S+)\s+(\d+)\s*$');
  for (final line in const LineSplitter().convert(text)) {
    final m = re.firstMatch(line);
    if (m == null) continue;
    final gw = InternetAddress.tryParse(m[1]!), local = InternetAddress.tryParse(m[2]!);
    if (gw == null || gw.type != InternetAddressType.IPv4) continue;
    out.add((gateway: gw, interfaceName: null, local: local, metric: int.parse(m[3]!)));
  }
  out.sort((a, b) => a.metric.compareTo(b.metric));
  return out;
}

/// Parses `route print -6`: Active Routes lines `<if> <metric> ::/0 <gateway>`; a link-local gateway gets the
/// interface index as its scope.
List<RouteEntry> parseWindowsRoutePrint6(String text) {
  final out = <RouteEntry>[];
  final re = RegExp(r'^\s*(\d+)\s+(\d+)\s+::/0\s+(\S+)\s*$');
  for (final line in const LineSplitter().convert(text)) {
    final m = re.firstMatch(line);
    if (m == null) continue;
    var gw = InternetAddress.tryParse(m[3]!);
    if (gw == null || gw.type != InternetAddressType.IPv6) continue;
    if (isLinkLocalV6(gw) && !m[3]!.contains('%')) gw = InternetAddress.tryParse('${gw.address}%${m[1]}') ?? gw;
    out.add((gateway: gw, interfaceName: m[1], local: null, metric: int.parse(m[2]!)));
  }
  out.sort((a, b) => a.metric.compareTo(b.metric));
  return out;
}

/// Pairs each route with a local address: the one the table names, else an address of the route's interface
/// (for IPv6 a global one, never link-local, since a pinhole is for a reachable address) whose subnet holds an
/// IPv4 gateway. Routes with no local address are dropped.
List<Gateway> resolveGateways(List<RouteEntry> routes, List<NetworkInterface> interfaces) {
  final out = <Gateway>[];
  for (final r in routes) {
    var local = r.local;
    if (local == null) {
      for (final iface in interfaces) {
        if (r.interfaceName != null && iface.name != r.interfaceName && '${iface.index}' != r.interfaceName) continue;
        for (final a in iface.addresses) {
          if (a.type != r.gateway.type || a.isLoopback) continue;
          if (a.type == InternetAddressType.IPv6) {
            if (isLinkLocalV6(a)) continue;
          } else if (!inSubnet(r.gateway, a, a.prefixLength)) {
            continue;
          }
          local = a;
          break;
        }
        if (local != null) break;
      }
    }
    if (local == null) continue;
    out.add(Gateway(
        address: r.gateway,
        local: local,
        interfaceName: r.interfaceName,
        localPrefixLength: local is InterfaceAddress ? local.prefixLength : null));
  }
  return out;
}

/// Guesses an IPv4 gateway per private interface address as its subnet's first host (e.g. 192.168.1.1 for
/// 192.168.1.23/24). A convention many home routers follow, not a rule; [Gateway.guessed] says so.
List<Gateway> guessGateways(List<NetworkInterface> interfaces) {
  final out = <Gateway>[];
  for (final iface in interfaces) {
    for (final a in iface.addresses) {
      if (a.type != InternetAddressType.IPv4 || a.isLoopback || a.prefixLength < 8 || a.prefixLength > 30) continue;
      if (classifyExternal(a) != ExternalClass.private && classifyExternal(a) != ExternalClass.cgnat) continue;
      final b = a.rawAddress;
      final v = (b[0] << 24 | b[1] << 16 | b[2] << 8 | b[3]) & (0xffffffff << (32 - a.prefixLength)) & 0xffffffff;
      final first = v + 1;
      if (first == (b[0] << 24 | b[1] << 16 | b[2] << 8 | b[3])) continue;
      final raw = Uint8List.fromList([first >> 24 & 0xff, first >> 16 & 0xff, first >> 8 & 0xff, first & 0xff]);
      out.add(Gateway(
          address: InternetAddress.fromRawAddress(raw),
          local: a,
          interfaceName: iface.name,
          guessed: true,
          localPrefixLength: a.prefixLength));
    }
  }
  return out;
}
