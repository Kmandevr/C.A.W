// Fake routers on loopback for caw_collab's port mapping tests: one UDP server speaking PCP and NAT-PMP (each
// switchable, with set results, lifetimes and external addresses) and a UPnP IGD (SSDP responder and HTTP server
// for the description and SOAP control) that records what it was asked.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:caw_collab/net/portmap/portmap.dart';

final loopback = InternetAddress.loopbackIPv4;

/// A [GatewayFinder] that returns fixed gateways (or throws, to test that nothing escapes).
class FixedGateways implements GatewayFinder {
  FixedGateways(this.gateways, {this.fail = false});
  final List<Gateway> gateways;
  final bool fail;
  @override
  Future<List<Gateway>> find(InternetAddressType type) async {
    if (fail) throw StateError('finder broke');
    return gateways;
  }
}

final loopbackGateway = FixedGateways([Gateway(address: loopback, local: loopback)]);

/// One PCP or NAT-PMP request the fake received.
class PmpRequest {
  PmpRequest(this.bytes);
  final Uint8List bytes;
  bool get isPcp => bytes[0] == 2;
  int get lifetime => isPcp ? ByteData.sublistView(bytes).getUint32(4) : ByteData.sublistView(bytes).getUint32(8);
  Uint8List get nonce => bytes.sublist(24, 36);
  int get suggestedPort => isPcp ? (bytes[42] << 8 | bytes[43]) : (bytes[6] << 8 | bytes[7]);
  int get natPmpOp => bytes[1];
  int get internalPort => isPcp ? (bytes[40] << 8 | bytes[41]) : (bytes[4] << 8 | bytes[5]);
}

/// A UDP server answering PCP (version 2) and NAT-PMP (version 0).
class FakePmpRouter {
  late RawDatagramSocket _socket;
  bool pcp = true;
  bool natPmp = true;
  bool silent = false;

  /// When set, answers go out from this socket (another port) instead of the server's.
  RawDatagramSocket? replyVia;
  InternetAddress external = InternetAddress('203.0.113.7');
  int grantSeconds = 7200;
  int? forcePort;
  int pcpResult = 0;
  int natPmpResult = 0;

  /// When set, answers every request with what it returns (null: no answer).
  Uint8List? Function(Uint8List request)? override;
  final requests = <PmpRequest>[];
  final _epoch = DateTime.now();

  int get port => _socket.port;
  List<PmpRequest> get pcpRequests => requests.where((r) => r.isPcp).toList();
  List<PmpRequest> get natPmpRequests => requests.where((r) => !r.isPcp).toList();

  Future<void> start() async {
    _socket = await RawDatagramSocket.bind(loopback, 0);
    _socket.listen((e) {
      if (e != RawSocketEvent.read) return;
      final d = _socket.receive();
      if (d == null) return;
      requests.add(PmpRequest(d.data));
      if (silent) return;
      final reply = override != null ? override!(d.data) : _answer(d.data);
      if (reply != null) (replyVia ?? _socket).send(reply, d.address, d.port);
    });
  }

  void close() => _socket.close();

  int get _seconds => DateTime.now().difference(_epoch).inSeconds;

  Uint8List? _answer(Uint8List q) {
    if (q.isEmpty) return null;
    if (q[0] == 2) {
      if (!pcp) {
        if (!natPmp) return null;
        // A NAT-PMP-only gateway: Unsupported Version in NAT-PMP's format (RFC 6886 section 3.5).
        return (ByteData(8)
              ..setUint8(0, 0)
              ..setUint8(1, 0)
              ..setUint16(2, 1)
              ..setUint32(4, _seconds))
            .buffer
            .asUint8List();
      }
      final r = Uint8List(60);
      final b = ByteData.sublistView(r);
      final asked = ByteData.sublistView(q).getUint32(4);
      r[0] = 2;
      r[1] = 0x80 | q[1];
      r[3] = pcpResult;
      b.setUint32(4, asked == 0 ? 0 : grantSeconds);
      b.setUint32(8, _seconds);
      r.setRange(24, 60, q.sublist(24, 60));
      if (asked != 0 && pcpResult == 0) {
        final suggested = q[42] << 8 | q[43];
        b.setUint16(42, forcePort ?? (suggested != 0 ? suggested : 40000));
        r.setRange(44, 60, pcpAddressBytes(external));
      }
      return r;
    }
    if (q[0] != 0 || !natPmp) return null;
    final op = q[1];
    if (op == 0) {
      final b = ByteData(12)
        ..setUint8(1, 128)
        ..setUint16(2, natPmpResult)
        ..setUint32(4, _seconds);
      final r = b.buffer.asUint8List()..setRange(8, 12, external.rawAddress);
      return r;
    }
    final asked = ByteData.sublistView(q).getUint32(8);
    final suggested = q[6] << 8 | q[7];
    return (ByteData(16)
          ..setUint8(1, 128 + op)
          ..setUint16(2, natPmpResult)
          ..setUint32(4, _seconds)
          ..setUint16(8, q[4] << 8 | q[5])
          ..setUint16(10, asked == 0 ? 0 : (forcePort ?? suggested))
          ..setUint32(12, asked == 0 ? 0 : grantSeconds))
        .buffer
        .asUint8List();
  }
}

/// A SOAP call the fake UPnP gateway received.
class SoapCall {
  SoapCall(this.action, this.args);
  final String action;
  final Map<String, String> args;
  @override
  String toString() => '$action $args';
}

/// A UPnP IGD: an SSDP responder (unicast, on loopback) and an HTTP server for the description and control URL.
class FakeUpnpRouter {
  late RawDatagramSocket _ssdp;
  RawDatagramSocket? _ssdpFrom;
  late HttpServer _http;
  String serviceType = 'urn:schemas-upnp-org:service:WANIPConnection:1';
  String external = '203.0.113.9';

  /// Answer SSDP from this address instead (to test that only the gateway is believed).
  InternetAddress? answerFrom;

  /// Replaces the LOCATION header's URL.
  String? location;

  /// Replaces the description document.
  String? description;

  /// The controlURL put in the description.
  String controlUrl = '/ctl/IPConn';

  /// UPnP error codes returned, in order, to AddPortMapping / AddAnyPortMapping before they succeed.
  final addErrors = <int>[];
  int reservedPort = 41000;
  final calls = <SoapCall>[];
  var searches = 0;
  var descriptionFetches = 0;

  int get ssdpPort => _ssdp.port;
  int get httpPort => _http.port;
  List<SoapCall> callsOf(String action) => calls.where((c) => c.action == action).toList();

  Future<void> start() async {
    _http = await HttpServer.bind(loopback, 0);
    _http.listen(_serve);
    _ssdp = await RawDatagramSocket.bind(loopback, 0);
    if (answerFrom != null) _ssdpFrom = await RawDatagramSocket.bind(answerFrom!, 0);
    _ssdp.listen((e) {
      if (e != RawSocketEvent.read) return;
      final d = _ssdp.receive();
      if (d == null) return;
      final text = ascii.decode(d.data, allowInvalid: true);
      if (!text.startsWith('M-SEARCH')) return;
      searches++;
      final loc = location ?? 'http://127.0.0.1:$httpPort/desc.xml';
      final reply = ascii.encode('HTTP/1.1 200 OK\r\nCACHE-CONTROL: max-age=120\r\nLOCATION: $loc\r\n'
          'ST: urn:schemas-upnp-org:device:InternetGatewayDevice:1\r\nEXT:\r\n\r\n');
      (_ssdpFrom ?? _ssdp).send(reply, d.address, d.port);
    });
  }

  Future<void> close() async {
    _ssdp.close();
    _ssdpFrom?.close();
    await _http.close(force: true);
  }

  String get _description => description ??
      '<?xml version="1.0"?>\n<root xmlns="urn:schemas-upnp-org:device-1-0"><specVersion><major>1</major></specVersion>'
          '<device><deviceType>urn:schemas-upnp-org:device:InternetGatewayDevice:1</deviceType>'
          '<friendlyName>Fake &amp; Router</friendlyName><deviceList><device>'
          '<deviceType>urn:schemas-upnp-org:device:WANDevice:1</deviceType><deviceList><device>'
          '<deviceType>urn:schemas-upnp-org:device:WANConnectionDevice:1</deviceType><serviceList>'
          '<service><serviceType>urn:schemas-upnp-org:service:WANCommonInterfaceConfig:1</serviceType>'
          '<controlURL>/ctl/CmnIfCfg</controlURL></service>'
          '<service><serviceType>$serviceType</serviceType><serviceId>urn:upnp-org:serviceId:WANIPConn1</serviceId>'
          '<controlURL>$controlUrl</controlURL><SCPDURL>/scpd.xml</SCPDURL></service>'
          '</serviceList></device></deviceList></device></deviceList></device></root>';

  Future<void> _serve(HttpRequest req) async {
    final res = req.response;
    if (req.method == 'GET' && req.uri.path == '/desc.xml') {
      descriptionFetches++;
      res.headers.contentType = ContentType('text', 'xml');
      res.write(_description);
      await res.close();
      return;
    }
    final body = await utf8.decodeStream(req);
    final action = RegExp(r'<u:(\w+) ').firstMatch(body)?[1] ?? '?';
    final args = {for (final m in RegExp(r'<(New\w+)>([^<]*)</\1>').allMatches(body)) m[1]!: m[2]!};
    calls.add(SoapCall(action, args));
    String? out;
    var errorCode = 0;
    switch (action) {
      case 'GetExternalIPAddress':
        out = '<NewExternalIPAddress>$external</NewExternalIPAddress>';
      case 'AddPortMapping' || 'AddAnyPortMapping':
        if (addErrors.isNotEmpty) {
          errorCode = addErrors.removeAt(0);
        } else {
          out = action == 'AddAnyPortMapping' ? '<NewReservedPort>$reservedPort</NewReservedPort>' : '';
        }
      case 'DeletePortMapping':
        out = '';
      default:
        errorCode = 401;
    }
    if (errorCode != 0) {
      res.statusCode = 500;
      res.write('<?xml version="1.0"?><s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/"><s:Body>'
          '<s:Fault><faultcode>s:Client</faultcode><faultstring>UPnPError</faultstring><detail>'
          '<UPnPError xmlns="urn:schemas-upnp-org:control-1-0"><errorCode>$errorCode</errorCode>'
          '<errorDescription>x</errorDescription></UPnPError></detail></s:Fault></s:Body></s:Envelope>');
    } else {
      res.write('<?xml version="1.0"?><s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/"><s:Body>'
          '<u:${action}Response xmlns:u="$serviceType">$out</u:${action}Response></s:Body></s:Envelope>');
    }
    await res.close();
  }
}
