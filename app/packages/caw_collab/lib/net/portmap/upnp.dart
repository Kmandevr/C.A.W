// UPnP Internet Gateway Device control: SSDP M-SEARCH, the device description, and SOAP AddPortMapping (or
// AddAnyPortMapping on v2), DeletePortMapping and GetExternalIPAddress on a WANIPConnection (v1, v2) or
// WANPPPConnection (v1) service. IPv4 only. Answers are untrusted: SSDP replies are taken only from the gateway
// (or, when the gateway is a guess, from its subnet), and the description and control URLs are followed only to
// that same address over plain http, through a bounded HTTP client and XML reader.
//
// Error codes are those of the UPnP Forum's WANIPConnection:1 service template (1.01, 2001) and WANIPConnection:2
// (2010), read 2026-12-08.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'address.dart';
import 'gateway.dart';
import 'http.dart';
import 'xml.dart';

/// The SSDP multicast group and port.
final ssdpGroup = InternetAddress('239.255.255.250');
const ssdpDefaultPort = 1900;

const _searchTargets = [
  'urn:schemas-upnp-org:device:InternetGatewayDevice:2',
  'urn:schemas-upnp-org:device:InternetGatewayDevice:1',
  'urn:schemas-upnp-org:service:WANIPConnection:2',
  'urn:schemas-upnp-org:service:WANIPConnection:1',
  'urn:schemas-upnp-org:service:WANPPPConnection:1',
];

/// Services in order of preference.
const _serviceTypes = [
  'urn:schemas-upnp-org:service:WANIPConnection:2',
  'urn:schemas-upnp-org:service:WANIPConnection:1',
  'urn:schemas-upnp-org:service:WANPPPConnection:1',
];

const _maxSsdpBytes = 2048;
const _soapLimits = XmlLimits(maxBytes: 16 * 1024, maxDepth: 8, maxElements: 128, maxTextChars: 1024);

/// A WAN connection service on the gateway.
class UpnpService {
  const UpnpService({required this.host, required this.port, required this.controlPath, required this.serviceType});

  final InternetAddress host;
  final int port;
  final String controlPath;
  final String serviceType;

  bool get isV2 => serviceType.endsWith(':2');

  @override
  String toString() => 'UpnpService($serviceType at ${host.address}:$port$controlPath)';
}

/// A UPnP IGD client for one gateway.
class UpnpClient {
  UpnpClient({
    required this.gateway,
    InternetAddress? ssdpAddress,
    this.ssdpPort = ssdpDefaultPort,
    this.searchTime = const Duration(milliseconds: 1500),
    this.httpTimeout = const Duration(seconds: 3),
    this.descriptionLimits = const XmlLimits(),
  }) : ssdpAddress = ssdpAddress ?? ssdpGroup;

  final Gateway gateway;
  final InternetAddress ssdpAddress;
  final int ssdpPort;
  final Duration searchTime;
  final Duration httpTimeout;
  final XmlLimits descriptionLimits;

  /// Finds the gateway's WAN connection service. Never throws.
  Future<({UpnpService? service, MapAttempt? failure})> discover() async {
    if (gateway.address.type != InternetAddressType.IPv4) {
      return (service: null, failure: const MapAttempt.fail(MapFailureKind.unsupported, 'UPnP is used for IPv4 only'));
    }
    final locations = await _search();
    if (locations.error != null) {
      return (service: null, failure: MapAttempt.fail(MapFailureKind.network, locations.error!));
    }
    if (locations.found.isEmpty) {
      return (service: null, failure: const MapAttempt.fail(MapFailureKind.unsupported, 'no UPnP gateway answered'));
    }
    var last = const MapAttempt.fail(MapFailureKind.unsupported, 'no WAN connection service');
    for (final (device, location) in locations.found) {
      final r = await _describe(device, location);
      if (r.service != null) return r;
      last = r.failure!;
    }
    return (service: null, failure: last);
  }

  /// Whether [from] may stand for the gateway: the gateway itself, or when that is a guess, another host on the
  /// local subnet.
  bool _isGateway(InternetAddress from) {
    if (sameAddress(from, gateway.address)) return true;
    if (!gateway.guessed || sameAddress(from, gateway.local)) return false;
    return inSubnet(from, gateway.local, gateway.localPrefixLength ?? 24);
  }

  Future<({List<(InternetAddress, Uri)> found, String? error})> _search() async {
    RawDatagramSocket socket;
    try {
      socket = await RawDatagramSocket.bind(gateway.local, 0);
    } catch (e) {
      return (found: <(InternetAddress, Uri)>[], error: 'cannot open a UDP socket for SSDP: $e');
    }
    final found = <(InternetAddress, Uri)>[];
    final seen = <String>{};
    final sub = socket.listen((event) {
      if (event != RawSocketEvent.read) return;
      Datagram? d;
      while ((d = socket.receive()) != null) {
        final g = d!;
        if (g.data.length > _maxSsdpBytes || !_isGateway(g.address)) continue;
        final location = parseSsdpLocation(g.data);
        if (location == null) continue;
        final host = InternetAddress.tryParse(location.host);
        if (host == null || !sameAddress(host, g.address)) continue;
        if (seen.add(location.toString())) found.add((g.address, location));
      }
    });
    void send() {
      for (final st in _searchTargets) {
        final msg = 'M-SEARCH * HTTP/1.1\r\n'
            'HOST: 239.255.255.250:1900\r\n'
            'MAN: "ssdp:discover"\r\n'
            'MX: 1\r\n'
            'ST: $st\r\n\r\n';
        try {
          socket.send(ascii.encode(msg), ssdpAddress, ssdpPort);
        } catch (_) {}
      }
    }

    send();
    final third = searchTime ~/ 3;
    await Future<void>.delayed(third);
    if (found.isEmpty) send();
    final end = DateTime.now().add(searchTime - third);
    while (found.isEmpty && DateTime.now().isBefore(end)) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    await sub.cancel();
    socket.close();
    return (found: found, error: null);
  }

  Future<({UpnpService? service, MapAttempt? failure})> _describe(InternetAddress device, Uri location) async {
    MapAttempt fail(String why) => MapAttempt.fail(MapFailureKind.malformed, 'UPnP description: $why');
    final reply = await httpRequest(
      host: device,
      port: location.port,
      method: 'GET',
      path: _pathOf(location),
      maxBytes: descriptionLimits.maxBytes + 8192,
      timeout: httpTimeout,
    );
    if (!reply.ok) return (service: null, failure: fail(reply.error!));
    if (reply.status != 200) return (service: null, failure: fail('HTTP ${reply.status}'));
    XmlElement root;
    try {
      root = parseXml(reply.body!, limits: descriptionLimits);
    } on XmlError catch (e) {
      return (service: null, failure: fail(e.message));
    }
    final services = root.descendants('service').toList();
    final base = root.childText('URLBase');
    for (final type in _serviceTypes) {
      for (final s in services) {
        if (s.childText('serviceType') != type) continue;
        final control = s.childText('controlURL');
        if (control == null || control.isEmpty) continue;
        final url = resolveControlUrl(location, base, control, device);
        if (url == null) {
          return (service: null, failure: fail('control URL leaves the gateway or is not plain http'));
        }
        return (
          service: UpnpService(host: device, port: url.port, controlPath: _pathOf(url), serviceType: type),
          failure: null
        );
      }
    }
    return (service: null, failure: const MapAttempt.fail(MapFailureKind.unsupported, 'no WAN connection service'));
  }

  /// GetExternalIPAddress.
  Future<({InternetAddress? address, MapAttempt? failure})> externalAddress(UpnpService s) async {
    final r = await _soap(s, 'GetExternalIPAddress', const []);
    if (r.failure != null) return (address: null, failure: r.failure);
    final text = r.body!.childText('NewExternalIPAddress') ?? '';
    final a = InternetAddress.tryParse(text);
    if (text.isEmpty) return (address: InternetAddress('0.0.0.0'), failure: null);
    if (a == null || a.type != InternetAddressType.IPv4) {
      return (address: null, failure: const MapAttempt.fail(MapFailureKind.malformed, 'UPnP: bad external address'));
    }
    return (address: a, failure: null);
  }

  /// Adds a mapping of [internalPort] on [externalPort]: AddAnyPortMapping on a v2 service (the gateway may pick
  /// another port), else AddPortMapping, trying up to [attempts] ports on a conflict (718), the internal port
  /// when the gateway needs both the same (724). A gateway that offers only permanent leases (725) is refused: a
  /// permanent mapping outlives an app killed without stop() and would forward the port to whichever device gets
  /// this address next.
  Future<MapAttempt> add(
    UpnpService s, {
    required MapProtocol protocol,
    required InternetAddress internalClient,
    required int internalPort,
    required int externalPort,
    required Duration lease,
    required String description,
    required InternetAddress externalAddress,
    int attempts = 3,
    Random? random,
  }) async {
    final rnd = random ?? Random.secure();
    var port = externalPort;
    final seconds = lease.inSeconds.clamp(1, 604800);
    var useAny = s.isV2;
    var triedSame = false;
    MapAttempt last = const MapAttempt.fail(MapFailureKind.conflict, 'UPnP: port mapping conflict');
    for (var i = 0; i < attempts + 2; i++) {
      final action = useAny ? 'AddAnyPortMapping' : 'AddPortMapping';
      final r = await _soap(s, action, [
        ('NewRemoteHost', ''),
        ('NewExternalPort', '$port'),
        ('NewProtocol', protocol.upnpName),
        ('NewInternalPort', '$internalPort'),
        ('NewInternalClient', internalClient.address),
        ('NewEnabled', '1'),
        ('NewPortMappingDescription', description),
        ('NewLeaseDuration', '$seconds'),
      ]);
      if (r.failure == null) {
        var granted = port;
        if (useAny) {
          final reserved = int.tryParse(r.body!.childText('NewReservedPort') ?? '');
          if (reserved == null || reserved < 1 || reserved > 65535) {
            return const MapAttempt.fail(MapFailureKind.malformed, 'UPnP: bad NewReservedPort');
          }
          granted = reserved;
        }
        return MapAttempt.success(Mapping(
          method: MapMethod.upnp,
          protocol: protocol,
          internalAddress: internalClient,
          internalPort: internalPort,
          externalAddress: externalAddress,
          externalPort: granted,
          lifetime: Duration(seconds: seconds),
          grantedAt: DateTime.now(),
        ));
      }
      last = r.failure!;
      switch (r.code) {
        case 401 when useAny: // Invalid Action: the v2 service lacks AddAnyPortMapping after all.
          useAny = false;
        case 718:
          if (i + 1 >= attempts) return last;
          port = 1024 + rnd.nextInt(65535 - 1024);
        case 724 when !triedSame:
          triedSame = true;
          port = internalPort;
        case 725:
          return const MapAttempt.fail(MapFailureKind.permanentOnly, 'the router only offers permanent mappings');
        default:
          return last;
      }
    }
    return last;
  }

  /// DeletePortMapping. Returns whether the gateway said yes (or that there was nothing to delete).
  Future<bool> delete(UpnpService s, {required MapProtocol protocol, required int externalPort}) async {
    final r = await _soap(s, 'DeletePortMapping', [
      ('NewRemoteHost', ''),
      ('NewExternalPort', '$externalPort'),
      ('NewProtocol', protocol.upnpName),
    ]);
    return r.failure == null || r.code == 714;
  }

  Future<({XmlElement? body, MapAttempt? failure, int? code})> _soap(
      UpnpService s, String action, List<(String, String)> args) async {
    final sb = StringBuffer('<?xml version="1.0"?>'
        '<s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" '
        's:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/"><s:Body>'
        '<u:$action xmlns:u="${s.serviceType}">');
    for (final (k, v) in args) {
      sb.write('<$k>${_escape(v)}</$k>');
    }
    sb.write('</u:$action></s:Body></s:Envelope>');
    final reply = await httpRequest(
      host: s.host,
      port: s.port,
      method: 'POST',
      path: s.controlPath,
      headers: {
        'Content-Type': 'text/xml; charset="utf-8"',
        'SOAPAction': '"${s.serviceType}#$action"',
      },
      body: utf8.encode(sb.toString()),
      maxBytes: _soapLimits.maxBytes + 8192,
      timeout: httpTimeout,
    );
    if (!reply.ok) return (body: null, failure: MapAttempt.fail(MapFailureKind.network, 'UPnP $action: ${reply.error}'), code: null);
    XmlElement? root;
    try {
      root = parseXml(reply.body!, limits: _soapLimits);
    } on XmlError catch (e) {
      if (reply.status == 200) {
        return (body: null, failure: MapAttempt.fail(MapFailureKind.malformed, 'UPnP $action: ${e.message}'), code: null);
      }
    }
    if (reply.status == 200) {
      final body = root!.descendants('${action}Response').firstOrNull;
      if (body == null) {
        return (body: null, failure: MapAttempt.fail(MapFailureKind.malformed, 'UPnP $action: no response element'), code: null);
      }
      return (body: body, failure: null, code: null);
    }
    final code = int.tryParse(root?.descendants('errorCode').firstOrNull?.text ?? '');
    return (body: null, failure: upnpFailure(action, reply.status, code), code: code);
  }

  static String _escape(String v) =>
      v.replaceAll('&', '&amp;').replaceAll('<', '&lt;').replaceAll('>', '&gt;').replaceAll('"', '&quot;');
}

/// The failure for a UPnP error [code] (or an HTTP [status] with none).
MapAttempt upnpFailure(String action, int status, int? code) {
  final kind = switch (code) {
    606 => MapFailureKind.refused, // Action not authorized
    718 || 729 => MapFailureKind.conflict, // ConflictInMappingEntry, ConflictWithOtherMechanisms
    728 => MapFailureKind.noResources, // NoPortMapsAvailable
    401 => MapFailureKind.unsupported, // Invalid Action
    _ => MapFailureKind.refused,
  };
  return MapAttempt.fail(kind, 'UPnP $action: ${code != null ? 'error $code' : 'HTTP $status'}');
}

/// The LOCATION of an SSDP answer (`HTTP/1.1 200` and a `LOCATION: http://...` header), or null. Exposed for tests.
Uri? parseSsdpLocation(Uint8List data) {
  final String text;
  try {
    text = ascii.decode(data, allowInvalid: false);
  } on FormatException {
    return null;
  }
  final lines = text.split('\r\n');
  if (!RegExp(r'^HTTP/1\.[01] 200\b').hasMatch(lines.first)) return null;
  for (final line in lines.skip(1)) {
    final colon = line.indexOf(':');
    if (colon <= 0 || line.substring(0, colon).trim().toLowerCase() != 'location') continue;
    final uri = Uri.tryParse(line.substring(colon + 1).trim());
    if (uri == null || uri.scheme != 'http' || uri.host.isEmpty || uri.userInfo.isNotEmpty) return null;
    return _safePath(uri) && isAllowedUpnpPort(uri.port) ? uri : null;
  }
  return null;
}

/// Resolves a control URL against the description's URLBase (if any) or its LOCATION, and returns it only when it
/// is plain http to [device] itself. Exposed for tests.
Uri? resolveControlUrl(Uri location, String? urlBase, String control, InternetAddress device) {
  try {
    final base = (urlBase != null && urlBase.isNotEmpty) ? Uri.parse(urlBase) : location;
    final url = base.resolve(control);
    final host = InternetAddress.tryParse(url.host);
    if (url.scheme != 'http' || host == null || !sameAddress(host, device) || url.userInfo.isNotEmpty) return null;
    if (!isAllowedUpnpPort(url.port) || !_safePath(url)) return null;
    return url;
  } on FormatException {
    return null;
  }
}

/// Whether a gateway's description or control URL may use [port]: only unprivileged ports (1025 to 65535), so a
/// forged SSDP answer can't aim this client's requests at the gateway's well-known services (its web admin on 80
/// or 443, telnet, SSH). Assumption (not surveyed): IGDs serve UPnP on such ports (1900, 5000, 49152 and up are
/// the values usually seen); one on port 80 is not used.
bool isAllowedUpnpPort(int port) => port > 1024 && port <= 65535;

/// Whether [u]'s request target is printable ASCII without spaces, so it can't break the request line.
bool _safePath(Uri u) => _pathOf(u).length <= 1024 && !_pathOf(u).codeUnits.any((c) => c <= 0x20 || c >= 0x7f);

String _pathOf(Uri u) {
  final p = u.path.isEmpty ? '/' : u.path;
  return u.hasQuery ? '$p?${u.query}' : p;
}
