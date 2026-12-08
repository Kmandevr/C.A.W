// The AI connector's secrets: the bearer token and the link secret (each 256 random bits as text), and a comparison
// that takes the same time wherever two secrets differ.
import 'dart:convert';
import 'dart:math';

/// The prefix every connector token starts with, so a leaked one is recognisable (and secret scanners can match it).
const String agentTokenPrefix = 'caw_mcp_';

final _tokenShape = RegExp(r'^caw_mcp_[A-Za-z0-9_-]{43}$');

/// A new token: [agentTokenPrefix] and 32 bytes from a secure random source as unpadded base64url (43 characters).
String newAgentToken([Random? random]) {
  final r = random ?? Random.secure();
  final bytes = List<int>.generate(32, (_) => r.nextInt(256));
  return agentTokenPrefix + base64Url.encode(bytes).replaceAll('=', '');
}

/// Whether [token] has the shape [newAgentToken] makes.
bool isAgentToken(String token) => _tokenShape.hasMatch(token);

/// The prefix of a link secret, the path segment of a secret link (`/mcp/<link secret>`); never a token's prefix, so
/// one is not mistaken for the other.
const String linkSecretPrefix = 'caw_link_';

final _linkShape = RegExp(r'^caw_link_[A-Za-z0-9_-]{43}$');

/// A new link secret: [linkSecretPrefix] and 32 bytes from a secure random source as unpadded base64url. Made apart
/// from the token, so knowing one says nothing about the other.
String newLinkSecret([Random? random]) {
  final r = random ?? Random.secure();
  final bytes = List<int>.generate(32, (_) => r.nextInt(256));
  return linkSecretPrefix + base64Url.encode(bytes).replaceAll('=', '');
}

/// Whether [secret] has the shape [newLinkSecret] makes.
bool isLinkSecret(String secret) => _linkShape.hasMatch(secret);

/// Whether [presented] equals [expected], in time that depends only on their lengths: every byte is compared even
/// after a difference, so the time taken says nothing about how much of a guess was right.
bool tokensEqual(String presented, String expected) {
  final a = utf8.encode(presented), b = utf8.encode(expected);
  var diff = a.length ^ b.length;
  final n = a.length > b.length ? a.length : b.length;
  for (var i = 0; i < n; i++) {
    diff |= (i < a.length ? a[i] : 0) ^ (i < b.length ? b[i] : 0);
  }
  return diff == 0;
}
