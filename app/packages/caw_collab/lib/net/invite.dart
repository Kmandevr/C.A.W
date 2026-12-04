// Invite links and their QR payload: the host's address(es) and port, the session id, a 128-bit secret and the
// host certificate's fingerprint, in a compact versioned string parsed as untrusted input with strict limits.
import 'dart:io' show InternetAddress;
import 'dart:math';
import 'dart:typed_data';

import '../host/session.dart';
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

/// One invite: where the host listens, which session, the secret that lets a device knock, and the certificate
/// fingerprint the device pins. The string form is
/// `caw://join?v=1&s=<session>&a=<address>[,<address>...]&p=<port>&k=<secret>&f=<fingerprint>[&t=<terms>]`, the
/// secret (16 bytes) and the fingerprint (32 bytes) in unpadded base64url. It is also the QR code's payload. The
/// optional [terms] is the host's word for the session's contribution rights, shown to the person invited before
/// they join; it is the host's statement only (what a member may keep comes from its grants).
///
/// Assumption: the scheme, the field letters and the limits ([maxLength], [maxAddresses]) are this package's own
/// choices. The secret is a bearer credential until the invite is used or expires: share the string only with
/// the person invited, and never log it.
class InviteLink {
  InviteLink(
      {required List<String> addresses, required this.port, required this.sessionId, required this.secret, required this.fingerprint, this.terms})
      : addresses = List.unmodifiable(addresses) {
    final p = _problem();
    if (p != null) throw ArgumentError('invite: $p');
  }

  /// A new invite with a fresh secret from a secure random source.
  factory InviteLink.create(
      {required List<String> addresses, required int port, required String sessionId, required String fingerprint, String? terms, Random? random}) {
    final r = random ?? Random.secure();
    return InviteLink(
        addresses: addresses, port: port, sessionId: sessionId, fingerprint: fingerprint, terms: terms,
        secret: b64u(Uint8List.fromList(List.generate(16, (_) => r.nextInt(256)))));
  }

  static const version = 1;
  static const prefix = 'caw://join?';
  static const maxLength = 1024;
  static const maxAddresses = 4;

  /// Where to reach the host, tried in order (LAN first, say).
  final List<String> addresses;
  final int port;
  final String sessionId;

  /// 16 random bytes as 22 base64url characters: the invite's secret, sent in the join (the host keeps only its
  /// hash, [secretHash]).
  final String secret;

  /// The host certificate's SHA-256 as 64 lowercase hex digits ([certificateFingerprint]).
  final String fingerprint;

  /// The host's contribution-rights word (1 to 16 lowercase letters), or null when the invite names none.
  final String? terms;

  /// The hash the host registers the invite under ([inviteSecretHash]).
  String get secretHash => inviteSecretHash(secret);

  String? _problem() {
    if (addresses.isEmpty || addresses.length > maxAddresses) return '1 to $maxAddresses addresses';
    if (!addresses.every(isValidInviteAddress)) return 'an address is not an IP literal or a host name';
    if (port < 1 || port > 65535) return 'the port is out of range';
    if (!isValidSessionId(sessionId)) return 'the session id is malformed';
    final s = fromB64u(secret);
    if (s == null || s.length != 16 || secret.length != 22) return 'the secret is not 16 bytes of base64url';
    if (fromHex(fingerprint)?.length != 32) return 'the fingerprint is not 64 hex digits';
    if (terms != null && !_terms.hasMatch(terms!)) return 'the terms are not 1 to 16 lowercase letters';
    return null;
  }

  @override
  String toString() => 'InviteLink($sessionId, ${addresses.join(',')}:$port)'; // never the secret

  /// The string form (the QR payload).
  String encode() =>
      '${prefix}v=$version&s=$sessionId&a=${addresses.join(',')}&p=$port&k=$secret&f=${b64u(fromHex(fingerprint)!)}'
      '${terms == null ? '' : '&t=$terms'}';

  /// Parses an untrusted invite string, refusing anything over [maxLength], with an unknown, missing or repeated
  /// field, another version, or a malformed value; throws [InviteFormatError] and nothing else.
  static InviteLink parse(String text) {
    Never bad(String why) => throw InviteFormatError(why);
    if (text.length > maxLength) bad('over $maxLength characters');
    if (!text.startsWith(prefix)) bad('not a C.A.W invite');
    final fields = <String, String>{};
    for (final part in text.substring(prefix.length).split('&')) {
      final eq = part.indexOf('=');
      if (eq <= 0) bad('a field is malformed');
      final k = part.substring(0, eq), v = part.substring(eq + 1);
      if (!const {'v', 's', 'a', 'p', 'k', 'f', 't'}.contains(k)) bad('unknown field');
      if (fields.containsKey(k)) bad('a repeated field');
      if (!_value.hasMatch(v)) bad('a value has characters an invite never uses');
      fields[k] = v;
    }
    if (fields.length != (fields.containsKey('t') ? 7 : 6)) bad('a field is missing');
    if (fields['v'] != '$version') bad('an invite of another version: update C.A.W');
    final port = RegExp(r'^[0-9]{1,5}$').hasMatch(fields['p']!) ? int.parse(fields['p']!) : -1;
    final f = fields['f']!.length == 43 ? fromB64u(fields['f']!) : null;
    if (f == null || f.length != 32) bad('the fingerprint is malformed');
    final addresses = fields['a']!.split(',');
    if (addresses.length > maxAddresses) bad('too many addresses');
    try {
      return InviteLink(
          addresses: addresses, port: port, sessionId: fields['s']!, secret: fields['k']!, fingerprint: hexOf(f), terms: fields['t']);
    } on ArgumentError catch (e) {
      bad('${e.message}');
    }
  }
}
