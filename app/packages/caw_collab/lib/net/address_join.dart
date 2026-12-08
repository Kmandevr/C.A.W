// Joining by address, as on a game server: the address a person types (`host:port`, `[v6]:port` or a name), the
// host's unauthenticated status answer (name, members, versions and what a join needs; never an invite, token,
// owner or member id), the query that asks for it over TLS and records the certificate's fingerprint, and the
// saved servers that keep that fingerprint (trust on first use): a host whose key changed is refused until the
// user trusts it again.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../codec.dart';
import '../host/session.dart';
import '../host/versions.dart';
import '../limits.dart' show CollabDecodeError;
import 'address.dart' show netAddressText;
import 'certificate.dart';
import 'channel.dart';
import 'invite.dart';
import 'join.dart';
import 'websocket.dart';

/// Why an address or a status query failed.
class AddressJoinError implements Exception {
  const AddressJoinError(this.reason, this.message);
  final String reason;
  final String message;

  static const malformed = 'malformed';
  static const unreachable = 'unreachable';
  static const protocol = 'protocol';
  static const busy = 'busy';

  @override
  String toString() => 'AddressJoinError($reason): $message';
}

/// An address a person typed: [host] (an IP literal without zone, or a DNS name) and [port].
class HostAddress {
  HostAddress(this.host, [this.port = netDefaultPort]) {
    if (!isValidInviteAddress(host)) throw ArgumentError.value(host, 'host');
    if (port < 1 || port > 65535) throw ArgumentError.value(port, 'port');
  }

  final String host;
  final int port;

  /// The longest text [parse] reads.
  static const maxLength = 262;

  /// Reads `host`, `host:port`, `[v6]` or `[v6]:port` (an unbracketed IPv6 literal is taken whole, with the
  /// default port); white space around it is dropped. Throws [AddressJoinError.malformed].
  static HostAddress parse(String text) {
    Never bad(String why) => throw AddressJoinError(AddressJoinError.malformed, why);
    final t = text.trim();
    if (t.isEmpty) bad('Type an address.');
    if (t.length > maxLength) bad('That address is too long.');
    String host;
    var port = netDefaultPort;
    int readPort(String p) {
      if (!RegExp(r'^[0-9]{1,5}$').hasMatch(p)) bad('The port must be a number from 1 to 65535.');
      final n = int.parse(p);
      if (n < 1 || n > 65535) bad('The port must be a number from 1 to 65535.');
      return n;
    }

    if (t.startsWith('[')) {
      final close = t.indexOf(']');
      if (close < 0) bad('An IPv6 address in brackets needs its closing bracket.');
      host = t.substring(1, close);
      final rest = t.substring(close + 1);
      if (rest.isNotEmpty) {
        if (!rest.startsWith(':')) bad('Put the port after the bracket and a colon: [address]:port.');
        port = readPort(rest.substring(1));
      }
      if (InternetAddress.tryParse(host)?.type != InternetAddressType.IPv6) bad('That is not an IPv6 address.');
    } else if (':'.allMatches(t).length == 1) {
      final i = t.indexOf(':');
      host = t.substring(0, i);
      port = readPort(t.substring(i + 1));
    } else {
      host = t;
    }
    if (host.contains('%')) bad('Addresses with a zone (%) are not supported.');
    if (!isValidInviteAddress(host.toLowerCase())) bad('That is not an IP address or a host name.');
    return HostAddress(host.toLowerCase(), port);
  }

  /// The address's one written form, the key saved servers are kept under.
  String get key => host.contains(':') ? '[$host]:$port' : '$host:$port';

  /// The candidate a join tries: the kind follows from the address ([InviteCandidate.inferred]).
  InviteCandidate get candidate => InviteCandidate.inferred(host, port);

  @override
  String toString() => key;

  @override
  bool operator ==(Object other) => other is HostAddress && other.key == key;

  @override
  int get hashCode => key.hashCode;
}

/// What a join into one session needs from someone who is not a member yet.
enum HostAccess {
  /// Anyone who reaches it joins (a public session the host lets this asker into).
  open,

  /// The session's password.
  password,

  /// An invite: ask the host for one.
  invite;

  static HostAccess? byWire(Object? w) => values.where((v) => v.name == w).firstOrNull;
}

/// One session in a status answer. [sessionId] is given only when the session can be joined without an invite
/// ([HostAccess.open] or [HostAccess.password]); [name] and the member counts only when the host lists the session
/// or the asker is on its network.
class HostSessionStatus {
  const HostSessionStatus({required this.access, this.sessionId, this.name, this.members, this.maxMembers});
  final HostAccess access;
  final String? sessionId;
  final String? name;
  final int? members;
  final int? maxMembers;

  Map<String, Object?> toJson() =>
      {'access': access.name, 'session': ?sessionId, 'name': ?name, 'members': ?members, 'max': ?maxMembers};
}

/// A host's status answer, with the fingerprint of the certificate it was read over.
class HostStatus {
  const HostStatus(
      {required this.fingerprint,
      required this.appVersion,
      required this.protocol,
      required this.fileVersion,
      required this.schemaHash,
      required this.sessions,
      this.remoteAddress});

  /// The host certificate's SHA-256 (64 hex digits), as the TLS handshake presented it: not yet trusted.
  final String fingerprint;
  final String appVersion;
  final ProtocolVersion protocol;
  final int fileVersion;
  final String schemaHash;
  final List<HostSessionStatus> sessions;

  /// The IP address the query reached (a name resolved), for [KnownHosts.conflicts]; null when unknown.
  final String? remoteAddress;

  /// [fingerprint] in groups of four, to read out and compare with the host's own screen ([fingerprintText]).
  String get fingerprintText => formatFingerprint(fingerprint);

  /// Why [mine] can't join this host, or null when the versions fit ([versionRefusal]).
  VersionRefusal? versionFit(VersionInfo mine) => versionRefusal(
      VersionInfo(appVersion: appVersion, format: ProjectFormat(fileVersion: fileVersion, schemaHash: schemaHash), protocol: protocol),
      mine);
}

/// [fingerprint] (64 hex digits) as 16 groups of four, the form people compare out of band.
String formatFingerprint(String fingerprint) =>
    [for (var i = 0; i < fingerprint.length; i += 4) fingerprint.substring(i, i + 4 > fingerprint.length ? fingerprint.length : i + 4)].join(' ');

/// The most sessions one status answer names.
const int maxStatusSessions = 8;
const int _maxStatusChars = 4096;
final _hash = RegExp(r'^[0-9a-f]{64}$');
final _control = RegExp('[\\u0000-\\u001f\\u007f-\\u009f\\u200e\\u200f\\u2028\\u2029\\u202a-\\u202e\\u2066-\\u2069]');

/// The status message a host sends ([NetSettings.statusPath]).
Map<String, Object?> statusMessage(
        {required String appVersion,
        required ProtocolVersion protocol,
        required int fileVersion,
        required String schemaHash,
        required List<HostSessionStatus> sessions}) =>
    {
      't': 'status',
      'v': netProtocolVersion,
      'app': appVersion.length > 64 ? appVersion.substring(0, 64) : appVersion,
      'protocol': '$protocol',
      'fileVersion': fileVersion,
      'schema': schemaHash,
      'sessions': [for (final s in sessions.take(maxStatusSessions)) s.toJson()],
    };

/// A status answer from untrusted [text] read over a certificate with [fingerprint]; null when anything is
/// malformed or out of bounds. Names are stripped of control and direction characters and cut to 64 characters.
HostStatus? parseStatusMessage(String text, String fingerprint, {String? remoteAddress}) {
  try {
    final m = parseJsonLimited(text, maxChars: _maxStatusChars, maxDepth: 3);
    if (m is! Map || m['t'] != 'status' || m['v'] != netProtocolVersion) return null;
    final app = m['app'], proto = m['protocol'], fv = m['fileVersion'], schema = m['schema'], list = m['sessions'];
    if (app is! String || app.length > 64 || proto is! String || fv is! int || fv < 0 || schema is! String || !_hash.hasMatch(schema)) {
      return null;
    }
    final protocol = ProtocolVersion.parse(proto);
    if (protocol == null || list is! List || list.length > maxStatusSessions) return null;
    final sessions = <HostSessionStatus>[];
    for (final e in list) {
      if (e is! Map) return null;
      final access = HostAccess.byWire(e['access']);
      final session = e['session'], name = e['name'], members = e['members'], max = e['max'];
      if (access == null) return null;
      if (session != null && (session is! String || !isValidSessionId(session))) return null;
      if (name != null && (name is! String || name.length > 256)) return null;
      if (members != null && (members is! int || members < 0 || members > 1000)) return null;
      if (max != null && (max is! int || max < 0 || max > 1000)) return null;
      var clean = (name as String?)?.replaceAll(_control, '').trim();
      if (clean != null && clean.runes.length > 64) clean = String.fromCharCodes(clean.runes.take(64));
      sessions.add(HostSessionStatus(
          access: access, sessionId: session as String?, name: clean == null || clean.isEmpty ? null : clean,
          members: members as int?, maxMembers: max as int?));
    }
    return HostStatus(
        fingerprint: fingerprint, appVersion: app, protocol: protocol, fileVersion: fv, schemaHash: schema, sessions: sessions,
        remoteAddress: remoteAddress);
  } on CollabDecodeError {
    return null;
  }
}

/// Asks the host at [address] for its status: TLS 1.3 accepting whatever certificate it presents (its fingerprint
/// is recorded for trust on first use; nothing secret is sent), the WebSocket upgrade to [NetSettings.statusPath],
/// one answer. Throws [AddressJoinError].
Future<HostStatus> queryHostStatus(HostAddress address, {NetSettings settings = const NetSettings()}) async {
  RawSecureSocket? secure;
  WsConnection? ws;
  final deadline = Completer<void>();
  final timer = Timer(settings.handshakeTimeout, () => deadline.complete());
  try {
    final work = () async {
      final raw = await RawSocket.connect(address.host, address.port, timeout: settings.handshakeTimeout);
      String? ip;
      try {
        ip = netAddressText(raw.remoteAddress.address);
      } on Object {
        ip = null;
      }
      final ctx = SecurityContext(withTrustedRoots: false)..minimumTlsProtocolVersion = TlsProtocolVersion.tls1_3;
      String? seen;
      final s = secure = await RawSecureSocket.secure(raw, host: address.host, context: ctx, onBadCertificate: (cert) {
        seen = certificateFingerprint(cert.der);
        return true;
      });
      final cert = s.peerCertificate;
      final fp = cert == null ? seen : certificateFingerprint(cert.der);
      if (fp == null) throw const AddressJoinError(AddressJoinError.protocol, 'The host presented no certificate.');
      final w = ws = await WsConnection.open(ByteChannel(s), host: address.host, maxMessageBytes: _maxStatusChars, path: NetSettings.statusPath);
      final answer = Completer<String?>();
      w.onMessage = (t) {
        if (!answer.isCompleted) answer.complete(t);
      };
      w.onClose = (code, reason) {
        if (!answer.isCompleted) answer.complete(null);
      };
      final text = await answer.future;
      if (text == null) throw const AddressJoinError(AddressJoinError.protocol, 'The host closed the connection without an answer.');
      final refusal = decodeNetMessage(text);
      if (refusal != null && refusal['t'] == 'refused') {
        throw AddressJoinError(refusal['reason'] == NetRefusal.busy ? AddressJoinError.busy : AddressJoinError.protocol,
            refusal['reason'] == NetRefusal.busy ? 'The host is busy: try again shortly.' : 'The host does not answer status queries.');
      }
      final status = parseStatusMessage(text, fp, remoteAddress: ip);
      if (status == null) throw const AddressJoinError(AddressJoinError.protocol, 'The host\'s answer is malformed.');
      return status;
    }();
    final r = await Future.any<Object?>([work, deadline.future.then((_) => null)]);
    if (r == null) {
      unawaited(work.then((_) {}, onError: (Object _) {}));
      throw AddressJoinError(AddressJoinError.unreachable, 'No answer from ${address.key} in time.');
    }
    return r as HostStatus;
  } on AddressJoinError {
    rethrow;
  } on Object {
    throw AddressJoinError(AddressJoinError.unreachable, 'Could not reach ${address.key}.');
  } finally {
    timer.cancel();
    final w = ws;
    if (w != null) {
      w.close(WsClose.normal);
    } else {
      unawaited(secure?.close());
    }
  }
}

// -----------------------------------------------------------------------------------------------------------------
// Saved servers (trust on first use)

/// A server this device has trusted: the [address] typed, the [name] its status gave (or the user's), the
/// certificate [fingerprint] trusted for it and when it was [lastSeen].
class KnownHost {
  KnownHost({required this.address, required this.fingerprint, this.name, required this.lastSeen, this.ip}) {
    if (!_hash.hasMatch(fingerprint)) throw ArgumentError.value(fingerprint, 'fingerprint');
    if (ip != null && InternetAddress.tryParse(ip!) == null) throw ArgumentError.value(ip, 'ip');
  }

  final HostAddress address;
  final String fingerprint;
  final String? name;
  final DateTime lastSeen;

  /// The IP address [address] led to when it was last trusted or seen.
  final String? ip;

  KnownHost copyWith({String? fingerprint, String? name, DateTime? lastSeen, String? ip}) => KnownHost(
      address: address, fingerprint: fingerprint ?? this.fingerprint, name: name ?? this.name, lastSeen: lastSeen ?? this.lastSeen,
      ip: ip ?? this.ip);

  Map<String, Object?> toJson() => {
        'address': address.key, 'fingerprint': fingerprint, 'name': ?name, 'seen': lastSeen.toUtc().millisecondsSinceEpoch, 'ip': ?ip,
      };

  /// One from untrusted [j], or null when malformed.
  static KnownHost? fromJson(Object? j) {
    if (j is! Map) return null;
    final a = j['address'], f = j['fingerprint'], n = j['name'], seen = j['seen'], ip = j['ip'];
    if (a is! String || f is! String || !_hash.hasMatch(f) || seen is! int) return null;
    if (n != null && (n is! String || n.length > 64)) return null;
    if (ip != null && (ip is! String || ip.length > 64)) return null;
    try {
      return KnownHost(
          address: HostAddress.parse(a), fingerprint: f, name: n as String?,
          lastSeen: DateTime.fromMillisecondsSinceEpoch(seen, isUtc: true), ip: ip as String?);
    } on Object {
      return null;
    }
  }
}

/// What [KnownHosts.check] says about a fingerprint seen at an address.
enum HostTrust {
  /// Never seen: show the fingerprint and ask before trusting it.
  firstUse,

  /// The fingerprint trusted for this address.
  trusted,

  /// Another fingerprint than the one trusted: refused until the user trusts the new one ([KnownHosts.trust]).
  changed,
}

/// The saved servers, newest first, at most [maxHosts].
class KnownHosts {
  KnownHosts([Iterable<KnownHost> hosts = const []]) {
    for (final h in hosts) {
      _hosts.putIfAbsent(h.address.key, () => h);
    }
    _trim();
  }

  static const maxHosts = 64;
  final _hosts = <String, KnownHost>{};

  List<KnownHost> get all => (_hosts.values.toList()..sort((a, b) => b.lastSeen.compareTo(a.lastSeen)));

  KnownHost? operator [](HostAddress a) => _hosts[a.key];

  HostTrust check(HostAddress address, String fingerprint) {
    final h = _hosts[address.key];
    if (h == null) return HostTrust.firstUse;
    return h.fingerprint == fingerprint ? HostTrust.trusted : HostTrust.changed;
  }

  /// Trusts [fingerprint] for [address] (a first use, or the user accepting a changed key).
  void trust(HostAddress address, String fingerprint, {String? name, String? ip, DateTime? now}) {
    final old = _hosts[address.key];
    _hosts[address.key] = KnownHost(
        address: address, fingerprint: fingerprint, name: name ?? old?.name, lastSeen: now ?? DateTime.now(), ip: ip ?? old?.ip);
    _trim();
  }

  /// Records that the trusted host at [address] answered again (from [ip]).
  void seen(HostAddress address, {String? name, String? ip, DateTime? now}) {
    final h = _hosts[address.key];
    if (h != null) _hosts[address.key] = h.copyWith(name: name, lastSeen: now ?? DateTime.now(), ip: ip);
  }

  /// Saved servers under other addresses that last led to [ip] on the same port with another key than
  /// [fingerprint]: a warning sign for a first use (someone else answering where a known host was), shown with
  /// the fingerprint to compare out of band.
  List<KnownHost> conflicts(HostAddress address, String? ip, String fingerprint) => [
        if (ip != null)
          for (final h in _hosts.values)
            if (h.address != address && h.ip == ip && h.address.port == address.port && h.fingerprint != fingerprint) h,
      ];

  bool forget(HostAddress address) => _hosts.remove(address.key) != null;

  void _trim() {
    if (_hosts.length <= maxHosts) return;
    for (final h in all.skip(maxHosts)) {
      _hosts.remove(h.address.key);
    }
  }

  Map<String, Object?> toJson() => {'v': 1, 'hosts': [for (final h in all) h.toJson()]};

  /// From untrusted [j]: malformed entries are dropped, and anything past [maxHosts].
  static KnownHosts fromJson(Object? j) {
    if (j is! Map || j['v'] != 1 || j['hosts'] is! List) return KnownHosts();
    return KnownHosts([
      for (final e in (j['hosts'] as List).take(maxHosts * 2))
        ?KnownHost.fromJson(e),
    ]);
  }

  static String encode(KnownHosts k) => jsonEncode(k.toJson());
}
