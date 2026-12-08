// PCP (RFC 6887) MAP requests over UDP to the gateway's port 5351, for IPv4 mappings and IPv6 firewall pinholes
// alike: a 24-byte header with the client's address, the 36-byte MAP payload with a nonce that every renewal and
// the delete repeat, and answers matched on opcode, nonce, protocol and internal port.
import 'dart:io';
import 'dart:typed_data';

import 'address.dart';
import 'nat_pmp.dart' show natPmpPort;
import 'udp.dart';

const _version = 2;
const _opMap = 1;

/// A PCP client for one server (the gateway) and one mapping nonce.
class PcpClient {
  PcpClient({
    required this.gateway,
    required this.local,
    required this.nonce,
    this.port = natPmpPort,
    required this.timeout,
  }) : assert(nonce.length == 12);

  final InternetAddress gateway;

  /// The client's own address: it goes into the header, and the request is sent from it, since a server answers
  /// ADDRESS_MISMATCH when the two differ (RFC 6887 section 8.1).
  final InternetAddress local;

  /// The 96-bit mapping nonce (RFC 6887 section 11.1); the same for the mapping's whole life.
  final Uint8List nonce;
  final int port;
  final Duration timeout;

  /// Builds a MAP request (RFC 6887 sections 7.1 and 11.1). Exposed for tests.
  Uint8List request({
    required MapProtocol protocol,
    required int internalPort,
    required int externalPort,
    required Duration lifetime,
    InternetAddress? externalAddress,
  }) {
    final b = Uint8List(60);
    final d = ByteData.sublistView(b);
    d.setUint8(0, _version);
    d.setUint8(1, _opMap);
    d.setUint32(4, lifetime.inSeconds);
    b.setRange(8, 24, pcpAddressBytes(local));
    b.setRange(24, 36, nonce);
    d.setUint8(36, protocol.ianaNumber);
    d.setUint16(40, internalPort);
    d.setUint16(42, externalPort);
    b.setRange(44, 60, externalAddress != null ? pcpAddressBytes(externalAddress) : pcpAllZeros(local.type));
    return b;
  }

  /// Asks for (or with a zero [lifetime], deletes) the mapping of [internalPort], suggesting [externalPort] and
  /// [externalAddress] (both may be unknown: 0 and the all-zeros address). A server that answers in NAT-PMP's
  /// version 0 doesn't speak PCP (RFC 6887 appendix A): that is [MapFailureKind.unsupported].
  Future<MapAttempt> map({
    required MapProtocol protocol,
    required int internalPort,
    int externalPort = 0,
    InternetAddress? externalAddress,
    required Duration lifetime,
  }) async {
    final reply = await udpExchange(
      local: local,
      server: gateway,
      port: port,
      request: request(
          protocol: protocol,
          internalPort: internalPort,
          externalPort: externalPort,
          lifetime: lifetime,
          externalAddress: externalAddress),
      timeout: timeout,
      accept: (d) => _isDowngrade(d) || _matches(d, protocol, internalPort),
    );
    final d = reply.data;
    if (d == null) {
      return reply.error != null
          ? MapAttempt.fail(MapFailureKind.network, reply.error!)
          : const MapAttempt.fail(MapFailureKind.unsupported, 'no PCP answer');
    }
    if (_isDowngrade(d)) return const MapAttempt.fail(MapFailureKind.unsupported, 'the gateway speaks NAT-PMP, not PCP');
    final code = d[3];
    if (code != 0) return _resultFailure(code);
    final b = ByteData.sublistView(d);
    final granted = b.getUint32(4);
    final ext = b.getUint16(42);
    final extAddr = pcpAddressFrom(d.sublist(44, 60));
    if (lifetime != Duration.zero && (granted == 0 || ext == 0)) {
      return const MapAttempt.fail(MapFailureKind.malformed, 'PCP granted a mapping with no port or lifetime');
    }
    if (lifetime != Duration.zero && extAddr.type != local.type) {
      return const MapAttempt.fail(MapFailureKind.malformed, 'PCP answered with another address family');
    }
    return MapAttempt.success(Mapping(
      method: MapMethod.pcp,
      protocol: protocol,
      internalAddress: local,
      internalPort: internalPort,
      externalAddress: extAddr,
      externalPort: ext,
      lifetime: Duration(seconds: granted),
      grantedAt: DateTime.now(),
    ));
  }

  /// A NAT-PMP server's Unsupported Version answer: version 0, result code 1, at least the 8 bytes of RFC 6886
  /// section 3.5's reply. Anything else starting with a zero byte is noise, not a reason to drop PCP.
  static bool _isDowngrade(Uint8List d) => d.length >= 8 && d[0] == 0 && d[2] == 0 && d[3] == 1;

  /// RFC 6887 section 8.3: 24 to 1100 octets, a multiple of 4, the R bit, the MAP opcode, and the MAP payload's
  /// nonce, protocol and internal port as sent. An answer too short for the payload is only taken for an
  /// UNSUPP_VERSION result.
  bool _matches(Uint8List d, MapProtocol protocol, int internalPort) {
    if (d.length < 24 || d.length > 1100 || d.length % 4 != 0) return false;
    if (d[0] != _version) return d[3] == 1;
    if (d[1] != (0x80 | _opMap)) return false;
    if (d.length < 60) return false;
    for (var i = 0; i < 12; i++) {
      if (d[24 + i] != nonce[i]) return false;
    }
    return d[36] == protocol.ianaNumber && (d[40] << 8 | d[41]) == internalPort;
  }

  /// RFC 6887 section 7.4's result codes.
  static MapAttempt _resultFailure(int code) => switch (code) {
        1 => const MapAttempt.fail(MapFailureKind.unsupported, 'PCP: unsupported version'),
        2 => const MapAttempt.fail(MapFailureKind.refused, 'PCP: not authorized'),
        3 => const MapAttempt.fail(MapFailureKind.malformed, 'PCP: the gateway called the request malformed'),
        4 => const MapAttempt.fail(MapFailureKind.unsupported, 'PCP: unsupported opcode'),
        5 || 6 => const MapAttempt.fail(MapFailureKind.malformed, 'PCP: option not supported or malformed'),
        7 => const MapAttempt.fail(MapFailureKind.noExternalAddress, 'PCP: network failure'),
        8 => const MapAttempt.fail(MapFailureKind.noResources, 'PCP: no resources'),
        9 => const MapAttempt.fail(MapFailureKind.unsupported, 'PCP: unsupported protocol'),
        10 => const MapAttempt.fail(MapFailureKind.noResources, 'PCP: user quota exceeded'),
        11 => const MapAttempt.fail(MapFailureKind.conflict, 'PCP: cannot provide the suggested external port'),
        12 => const MapAttempt.fail(MapFailureKind.refused, 'PCP: address mismatch (another NAT before the gateway)'),
        13 => const MapAttempt.fail(MapFailureKind.noResources, 'PCP: excessive remote peers'),
        _ => MapAttempt.fail(MapFailureKind.refused, 'PCP: result code $code'),
      };
}
