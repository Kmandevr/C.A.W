// NAT-PMP (RFC 6886): the gateway's external IPv4 address (opcode 0) and port mappings (opcode 1 UDP, 2 TCP) over
// UDP to the gateway's port 5351, answers checked against the request before they are believed.
import 'dart:io';
import 'dart:typed_data';

import 'address.dart';
import 'udp.dart';

/// NAT-PMP's default server port (RFC 6886 section 3.1), shared with PCP.
const natPmpPort = 5351;

/// A NAT-PMP client for one gateway.
class NatPmpClient {
  NatPmpClient({required this.gateway, required this.local, this.port = natPmpPort, required this.timeout});

  final InternetAddress gateway;
  final InternetAddress local;
  final int port;
  final Duration timeout;

  /// The gateway's external address (RFC 6886 section 3.2): 12-byte answer, version 0, opcode 128.
  Future<({InternetAddress? address, MapAttempt? failure})> externalAddress() async {
    final reply = await udpExchange(
      local: local,
      server: gateway,
      port: port,
      request: Uint8List.fromList([0, 0]),
      timeout: timeout,
      accept: (d) => d.length >= 4 && d[0] == 0 && (d[1] == 128 || _isUnsupportedVersion(d)),
    );
    final d = reply.data;
    if (d == null) return (address: null, failure: _silent(reply));
    final code = d[2] << 8 | d[3];
    if (code != 0) return (address: null, failure: _resultFailure(code));
    if (d.length < 12) return (address: null, failure: const MapAttempt.fail(MapFailureKind.malformed, 'short NAT-PMP answer'));
    return (address: InternetAddress.fromRawAddress(Uint8List.fromList(d.sublist(8, 12))), failure: null);
  }

  /// Asks for a mapping of [internalPort] (RFC 6886 section 3.3), suggesting [externalPort]; a [lifetime] of zero
  /// deletes it (section 3.4, the suggested port then 0). The answer must echo the opcode and internal port.
  /// [externalAddress] goes into the result as NAT-PMP's mapping answer has no address.
  Future<MapAttempt> map({
    required MapProtocol protocol,
    required int internalPort,
    required int externalPort,
    required Duration lifetime,
    required InternetAddress externalAddress,
  }) async {
    final op = protocol == MapProtocol.udp ? 1 : 2;
    final seconds = lifetime.inSeconds;
    final req = ByteData(12)
      ..setUint8(0, 0)
      ..setUint8(1, op)
      ..setUint16(4, internalPort)
      ..setUint16(6, seconds == 0 ? 0 : externalPort)
      ..setUint32(8, seconds);
    final reply = await udpExchange(
      local: local,
      server: gateway,
      port: port,
      request: req.buffer.asUint8List(),
      timeout: timeout,
      accept: (d) =>
          _isUnsupportedVersion(d) ||
          (d.length >= 16 && d[0] == 0 && d[1] == 128 + op && (d[8] << 8 | d[9]) == internalPort) ||
          (d.length >= 4 && d[0] == 0 && d[1] == 128 + op && (d[2] << 8 | d[3]) != 0),
    );
    final d = reply.data;
    if (d == null) return _silent(reply);
    final code = d[2] << 8 | d[3];
    if (code != 0) return _resultFailure(code);
    final b = ByteData.sublistView(d);
    final granted = b.getUint32(12);
    final ext = b.getUint16(10);
    if (seconds != 0 && (granted == 0 || ext == 0)) {
      return const MapAttempt.fail(MapFailureKind.malformed, 'NAT-PMP granted a mapping with no port or lifetime');
    }
    return MapAttempt.success(Mapping(
      method: MapMethod.natPmp,
      protocol: protocol,
      internalAddress: local,
      internalPort: internalPort,
      externalAddress: externalAddress,
      externalPort: ext,
      lifetime: Duration(seconds: granted),
      grantedAt: DateTime.now(),
    ));
  }

  static bool _isUnsupportedVersion(Uint8List d) => d.length >= 8 && d[0] == 0 && d[2] == 0 && d[3] == 1;

  static MapAttempt _silent(UdpReply r) => r.error != null
      ? MapAttempt.fail(MapFailureKind.network, r.error!)
      : const MapAttempt.fail(MapFailureKind.unsupported, 'no NAT-PMP answer');

  /// RFC 6886 section 3.5's result codes.
  static MapAttempt _resultFailure(int code) => switch (code) {
        1 => const MapAttempt.fail(MapFailureKind.unsupported, 'NAT-PMP: unsupported version'),
        2 => const MapAttempt.fail(MapFailureKind.refused, 'NAT-PMP: not authorized or refused'),
        3 => const MapAttempt.fail(MapFailureKind.noExternalAddress, 'NAT-PMP: network failure'),
        4 => const MapAttempt.fail(MapFailureKind.noResources, 'NAT-PMP: out of resources'),
        5 => const MapAttempt.fail(MapFailureKind.unsupported, 'NAT-PMP: unsupported opcode'),
        _ => MapAttempt.fail(MapFailureKind.refused, 'NAT-PMP: result code $code'),
      };
}
