// Invite links and their QR payload: where to reach the host (typed address candidates), the session id, a 128-bit
// secret and the host certificate's fingerprint, in a compact versioned string parsed as untrusted input with strict
// limits.
import 'dart:io' show InternetAddress, InternetAddressType;
import 'dart:math';
import 'dart:typed_data';

import '../host/session.dart';
import 'address.dart';
import 'der.dart';

/// Why an invite string was refused.
class InviteFormatError implements Exception {
  const InviteFormatError(this.message);
  final String message;
  @override
  String toString() => 'InviteFormatError: $message';
}

final _label = RegExp(r'^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?$');
final _value = RegExp(r'^[A-Za-z0-9._:,-]*$');
final _terms = RegExp(r'^[a-z]{1,16}$');

/// Whether [a] is an IP literal (no zone) or a DNS name of at most 253 characters.
bool isValidInviteAddress(String a) {
  if (a.isEmpty || a.length > 253) return false;
  if (a.contains(':')) return InternetAddress.tryParse(a) != null;
  if (RegExp(r'^[0-9.]+$').hasMatch(a)) return InternetAddress.tryParse(a) != null;
  return a.split('.').every(_label.hasMatch);
}

/// What kind of route to the host an [InviteCandidate] is, in the order a device tries them.
enum InviteCandidateKind {
  /// An address on the host's local network.
  lan,

  /// A global IPv6 address of the host.
  v6,

  /// An address outside the host's network that leads to it: a public IPv4 address, a mapped router port or a
  /// DNS name.
  ext,

  /// A forwarder the host's owner runs (their own server), which passes the connection through to the host: the
  /// TLS handshake still ends at the host, pinned as any other.
  relay,
}

/// One way to reach the host: a [kind], a [host] (an IP literal or a DNS name, [isValidInviteAddress]) and a
/// [port]. Its string form is `<kind>:<host>:<port>` (an IPv6 literal unbracketed: the port is after the last
/// colon).
class InviteCandidate {
  InviteCandidate(this.kind, this.host, this.port) {
    if (!isValidInviteAddress(host)) throw ArgumentError('invite: an address is not an IP literal or a host name');
    if (port < 1 || port > 65535) throw ArgumentError('invite: the port is out of range');
  }

  /// A candidate for [host] whose kind follows from the address itself: a private or loopback IP literal is
  /// [InviteCandidateKind.lan], another IPv6 literal [InviteCandidateKind.v6], anything else
  /// [InviteCandidateKind.ext] (shared address space 100.64/10 included). How a version 1 invite's addresses are
  /// read.
  factory InviteCandidate.inferred(String host, int port) => InviteCandidate(inferKind(host), host, port);

  final InviteCandidateKind kind;
  final String host;
  final int port;

  /// The kind [InviteCandidate.inferred] gives [host].
  static InviteCandidateKind inferKind(String host) {
    final a = InternetAddress.tryParse(host);
    if (a == null) return InviteCandidateKind.ext;
    final c = netAddressClass(a);
    if (c == NetAddressClass.loopback || c == NetAddressClass.private) return InviteCandidateKind.lan;
    return a.type == InternetAddressType.IPv6 ? InviteCandidateKind.v6 : InviteCandidateKind.ext;
  }

  String encode() => '${kind.name}:$host:$port';

  static final _kindText = RegExp(r'^[a-z0-9]{1,8}$');
  static final _portDigits = RegExp(r'^[0-9]{1,5}$');

  /// Reads one encoded candidate ([encode]) from untrusted [text] (at most 280 characters): null when it is
  /// malformed, and [unknownKind] when its kind is one this build does not know (a later build may add kinds).
  static Object? tryParse(String text) {
    if (text.length > 280) return null;
    final first = text.indexOf(':'), last = text.lastIndexOf(':');
    if (first <= 0 || last <= first + 1 || last == text.length - 1) return null;
    final kindName = text.substring(0, first), portText = text.substring(last + 1);
    if (!_kindText.hasMatch(kindName) || !_portDigits.hasMatch(portText)) return null;
    final kind = InviteCandidateKind.values.where((k) => k.name == kindName).firstOrNull;
    if (kind == null) return unknownKind;
    try {
      return InviteCandidate(kind, text.substring(first + 1, last), int.parse(portText));
    } on ArgumentError {
      return null;
    }
  }

  /// What [tryParse] returns for a well-formed candidate of a kind this build does not know.
  static const unknownKind = #unknownKind;

  @override
  String toString() => encode();

  @override
  bool operator ==(Object other) => other is InviteCandidate && other.kind == kind && other.host == host && other.port == port;

  @override
  int get hashCode => Object.hash(kind, host, port);
}

/// One invite: where to reach the host, which session, the secret that lets a device knock, and the certificate
/// fingerprint the device pins. It is also the QR code's payload. Two string forms:
///
/// - version 2, `caw://join?v=2&s=<session>&c=<candidate>[,<candidate>...]&k=<secret>&f=<fingerprint>[&t=<terms>]`,
///   with 1 to [maxCandidates] typed candidates ([InviteCandidate.encode]), each with its own port;
/// - version 1, `caw://join?v=1&s=<session>&a=<address>[,<address>...]&p=<port>&k=<secret>&f=<fingerprint>[&t=<terms>]`,
///   1 to [maxAddresses] addresses sharing one port, whose kinds are inferred ([InviteCandidate.inferred]).
///
/// [encode] writes version 1 whenever the invite fits it, so builds that read only version 1 can still join; both
/// are parsed. The secret (16 bytes) and the fingerprint (32 bytes) are unpadded base64url. The optional [terms] is
/// the host's word for the session's contribution rights, shown to the person invited before they join; it is the
/// host's statement only (what a member may keep comes from its grants).
///
/// Assumption: the scheme, the field letters and the limits ([maxLength], [maxAddresses], [maxCandidates]) are this
/// package's own choices. The secret is a bearer credential until the invite is used or expires: share the string
/// only with the person invited, and never log it.
class InviteLink {
  /// An invite to [candidates], or (version 1 style) to [addresses] on one [port]; give one or the other.
  InviteLink(
      {List<String>? addresses,
      int? port,
      List<InviteCandidate>? candidates,
      required this.sessionId,
      required this.secret,
      required this.fingerprint,
      this.terms})
      : candidates = List.unmodifiable(candidates ?? _fromAddresses(addresses, port)) {
    if (candidates != null && (addresses != null || port != null)) throw ArgumentError('invite: candidates or addresses, not both');
    final p = _problem();
    if (p != null) throw ArgumentError('invite: $p');
  }

  static List<InviteCandidate> _fromAddresses(List<String>? addresses, int? port) {
    if (addresses == null || port == null) throw ArgumentError('invite: addresses and a port, or candidates');
    if (addresses.length > maxAddresses) throw ArgumentError('invite: 1 to $maxAddresses addresses');
    return [for (final a in addresses) InviteCandidate.inferred(a, port)];
  }

  /// A new invite with a fresh secret from a secure random source.
  factory InviteLink.create(
      {List<String>? addresses,
      int? port,
      List<InviteCandidate>? candidates,
      required String sessionId,
      required String fingerprint,
      String? terms,
      Random? random}) {
    final r = random ?? Random.secure();
    return InviteLink(
        addresses: addresses, port: port, candidates: candidates, sessionId: sessionId, fingerprint: fingerprint, terms: terms,
        secret: b64u(Uint8List.fromList(List.generate(16, (_) => r.nextInt(256)))));
  }

  /// The newest version this build writes and reads; [legacyVersion] is read too.
  static const version = 2;
  static const legacyVersion = 1;
  static const prefix = 'caw://join?';
  static const maxLength = 2048;

  /// The most addresses a version 1 invite holds.
  static const maxAddresses = 4;

  /// The most candidates a version 2 invite holds.
  static const maxCandidates = 16;

  /// Where to reach the host, in the order the host listed them (a device races them, local ones first:
  /// `NetClientLink.connect`).
  final List<InviteCandidate> candidates;
  final String sessionId;

  /// 16 random bytes as 22 base64url characters: the invite's secret, sent in the join (the host keeps only its
  /// hash, [secretHash]).
  final String secret;

  /// The host certificate's SHA-256 as 64 lowercase hex digits ([certificateFingerprint]).
  final String fingerprint;

  /// The host's contribution-rights word (1 to 16 lowercase letters), or null when the invite names none.
  final String? terms;

  /// The candidates' hosts, in order, each once.
  List<String> get addresses => {for (final c in candidates) c.host}.toList();

  /// The first candidate's port (a version 1 invite has only one).
  int get port => candidates.first.port;

  /// The hash the host registers the invite under ([inviteSecretHash]).
  String get secretHash => inviteSecretHash(secret);

  String? _problem() {
    if (candidates.isEmpty || candidates.length > maxCandidates) return '1 to $maxCandidates candidates';
    if (candidates.toSet().length != candidates.length) return 'a repeated candidate';
    if (!isValidSessionId(sessionId)) return 'the session id is malformed';
    final s = fromB64u(secret);
    if (s == null || s.length != 16 || secret.length != 22) return 'the secret is not 16 bytes of base64url';
    if (fromHex(fingerprint)?.length != 32) return 'the fingerprint is not 64 hex digits';
    if (terms != null && !_terms.hasMatch(terms!)) return 'the terms are not 1 to 16 lowercase letters';
    if (encode().length > maxLength) return 'over $maxLength characters';
    return null;
  }

  /// Whether the version 1 form says everything: at most [maxAddresses] distinct hosts on one port, each of the
  /// kind version 1 would infer.
  bool get _fitsLegacy =>
      candidates.length <= maxAddresses &&
      candidates.every((c) => c.port == port && c.kind == InviteCandidate.inferKind(c.host)) &&
      addresses.length == candidates.length;

  @override
  String toString() => 'InviteLink($sessionId, ${candidates.join(',')})'; // never the secret

  /// The string form (the QR payload): version 1 when the invite fits it, else version 2.
  String encode() {
    final where = _fitsLegacy
        ? 'v=$legacyVersion&s=$sessionId&a=${addresses.join(',')}&p=$port'
        : 'v=$version&s=$sessionId&c=${candidates.map((c) => c.encode()).join(',')}';
    return '$prefix$where&k=$secret&f=${b64u(fromHex(fingerprint)!)}${terms == null ? '' : '&t=$terms'}';
  }

  static final _portText = RegExp(r'^[0-9]{1,5}$');

  /// Parses an untrusted invite string (version 1 or 2), refusing anything over [maxLength], with an unknown,
  /// missing or repeated field, another version, too many addresses or candidates, or a malformed value; throws
  /// [InviteFormatError] and nothing else. A version 2 candidate of a kind this build does not know is skipped
  /// (a later build may add kinds), but at least one must be known.
  static InviteLink parse(String text) {
    Never bad(String why) => throw InviteFormatError(why);
    if (text.length > maxLength) bad('over $maxLength characters');
    if (!text.startsWith(prefix)) bad('not a C.A.W invite');
    final fields = <String, String>{};
    final parts = text.substring(prefix.length).split('&');
    if (parts.length > 8) bad('unknown field');
    for (final part in parts) {
      final eq = part.indexOf('=');
      if (eq <= 0) bad('a field is malformed');
      final k = part.substring(0, eq), v = part.substring(eq + 1);
      if (!const {'v', 's', 'a', 'p', 'c', 'k', 'f', 't'}.contains(k)) bad('unknown field');
      if (fields.containsKey(k)) bad('a repeated field');
      if (!_value.hasMatch(v)) bad('a value has characters an invite never uses');
      fields[k] = v;
    }
    final v = fields['v'];
    final List<String> where;
    if (v == '$legacyVersion') {
      where = const ['a', 'p'];
    } else if (v == '$version') {
      where = const ['c'];
    } else {
      bad(v == null ? 'a field is missing' : 'an invite of another version: update C.A.W');
    }
    for (final k in ['v', 's', ...where, 'k', 'f']) {
      if (!fields.containsKey(k)) bad('a field is missing');
    }
    if (fields.length != 4 + where.length + (fields.containsKey('t') ? 1 : 0)) bad('unknown field');
    final f = fields['f']!.length == 43 ? fromB64u(fields['f']!) : null;
    if (f == null || f.length != 32) bad('the fingerprint is malformed');
    try {
      if (v == '$legacyVersion') {
        final port = _portText.hasMatch(fields['p']!) ? int.parse(fields['p']!) : -1;
        final addresses = fields['a']!.split(',');
        if (addresses.length > maxAddresses) bad('too many addresses');
        return InviteLink(
            addresses: addresses, port: port, sessionId: fields['s']!, secret: fields['k']!, fingerprint: hexOf(f), terms: fields['t']);
      }
      final items = fields['c']!.split(',');
      if (items.length > maxCandidates) bad('too many candidates');
      final candidates = <InviteCandidate>[];
      for (final item in items) {
        final c = InviteCandidate.tryParse(item);
        if (c == InviteCandidate.unknownKind) continue;
        if (c is! InviteCandidate) bad('a candidate is malformed');
        candidates.add(c);
      }
      if (candidates.isEmpty) bad('no candidate this build can use: update C.A.W');
      return InviteLink(candidates: candidates, sessionId: fields['s']!, secret: fields['k']!, fingerprint: hexOf(f), terms: fields['t']);
    } on ArgumentError catch (e) {
      bad('${e.message}');
    }
  }
}
