// Remembers every router mapping a PortMapper makes, so a run that ended without stop() (Android kills apps
// freely) can delete its leftovers at the next start, before the router forwards the port to whichever device gets
// that address next. A store is local app data but read as untrusted: bounded, validated, and a bad file reads as
// empty.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'address.dart';

/// One mapping as stored.
class MappingRecord {
  const MappingRecord({
    required this.owner,
    required this.method,
    required this.protocol,
    required this.gateway,
    required this.internalAddress,
    required this.internalPort,
    required this.externalPort,
    required this.expiresAt,
    this.nonce,
  });

  /// The PortMapper instance that made it (random per instance), so live mappers in this process keep theirs.
  final String owner;
  final MapMethod method;
  final MapProtocol protocol;
  final InternetAddress gateway;
  final InternetAddress internalAddress;
  final int internalPort;
  final int externalPort;

  /// When the router drops it by itself; past this there is nothing left to delete.
  final DateTime expiresAt;

  /// PCP's mapping nonce, which a delete must repeat (RFC 6887 section 11.1).
  final Uint8List? nonce;

  Map<String, Object?> toJson() => {
        'owner': owner,
        'method': method.name,
        'protocol': protocol.name,
        'gateway': gateway.address,
        'internal': internalAddress.address,
        'internalPort': internalPort,
        'externalPort': externalPort,
        'expiresAt': expiresAt.millisecondsSinceEpoch,
        if (nonce != null) 'nonce': nonce!.map((b) => b.toRadixString(16).padLeft(2, '0')).join(),
      };

  /// Reads one record, or null when anything is missing or out of range.
  static MappingRecord? fromJson(Object? j) {
    if (j is! Map) return null;
    final owner = j['owner'], method = j['method'], protocol = j['protocol'];
    final ip = j['internalPort'], ep = j['externalPort'], exp = j['expiresAt'], nonce = j['nonce'];
    final gw = j['gateway'] is String ? InternetAddress.tryParse(j['gateway'] as String) : null;
    final internal = j['internal'] is String ? InternetAddress.tryParse(j['internal'] as String) : null;
    final m = MapMethod.values.where((v) => v.name == method).firstOrNull;
    final p = MapProtocol.values.where((v) => v.name == protocol).firstOrNull;
    if (owner is! String || owner.isEmpty || owner.length > 64 || m == null || p == null || gw == null) return null;
    if (internal == null || ip is! int || ep is! int || exp is! int) return null;
    if (ip < 1 || ip > 65535 || ep < 1 || ep > 65535) return null;
    Uint8List? n;
    if (nonce != null) {
      if (nonce is! String || !RegExp(r'^[0-9a-f]{24}$').hasMatch(nonce)) return null;
      n = Uint8List.fromList([for (var i = 0; i < 24; i += 2) int.parse(nonce.substring(i, i + 2), radix: 16)]);
    }
    if (m == MapMethod.pcp && n == null) return null;
    return MappingRecord(
      owner: owner,
      method: m,
      protocol: p,
      gateway: gw,
      internalAddress: internal,
      internalPort: ip,
      externalPort: ep,
      expiresAt: DateTime.fromMillisecondsSinceEpoch(exp),
      nonce: n,
    );
  }

  bool sameMapping(MappingRecord o) =>
      method == o.method &&
      protocol == o.protocol &&
      externalPort == o.externalPort &&
      internalPort == o.internalPort &&
      sameAddress(gateway, o.gateway);
}

/// Where mapping records live. Implementations never throw: a failed read is an empty list, a failed write is lost.
abstract interface class MappingStore {
  Future<List<MappingRecord>> read();
  Future<void> write(List<MappingRecord> records);
}

/// The most records a store keeps; older ones beyond it are dropped.
const maxMappingRecords = 32;

/// Records in memory: for tests, and for a caller with nowhere to write.
class MemoryMappingStore implements MappingStore {
  List<MappingRecord> records = [];
  @override
  Future<List<MappingRecord>> read() async => List.of(records);
  @override
  Future<void> write(List<MappingRecord> records) async => this.records = List.of(records);
}

/// Records in one JSON file, written atomically (a temporary file renamed over it). The app chooses the path.
class FileMappingStore implements MappingStore {
  FileMappingStore(this.path);

  final String path;
  static const maxBytes = 16 * 1024;

  @override
  Future<List<MappingRecord>> read() async {
    try {
      final f = File(path);
      if (!await f.exists() || await f.length() > maxBytes) return [];
      final j = jsonDecode(await f.readAsString());
      if (j is! Map || j['v'] != 1 || j['mappings'] is! List) return [];
      return [
        for (final r in (j['mappings'] as List).take(maxMappingRecords))
          if (MappingRecord.fromJson(r) case final rec?) rec
      ];
    } catch (_) {
      return [];
    }
  }

  @override
  Future<void> write(List<MappingRecord> records) async {
    try {
      final keep = records.length > maxMappingRecords ? records.sublist(records.length - maxMappingRecords) : records;
      final tmp = File('$path.tmp');
      await tmp.parent.create(recursive: true);
      await tmp.writeAsString(jsonEncode({'v': 1, 'mappings': [for (final r in keep) r.toJson()]}), flush: true);
      await tmp.rename(path);
    } catch (_) {}
  }
}
