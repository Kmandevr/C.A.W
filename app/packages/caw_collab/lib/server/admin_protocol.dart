// The server admin protocol's wire format, shared by caw-server and the C.A.W app: JSON text messages on the host's
// TLS WebSocket at NetSettings.adminPath. The server greets with a fresh nonce; a device pairs (a pairing code or the
// admin password, with a signature by its key) or sends requests, each signed by an admin's device key over the
// server's certificate fingerprint and the exact request body, which carries the connection's nonce and a sequence
// number that must rise: a request can't be replayed on another connection, another server or twice.
import 'dart:convert';
import 'dart:typed_data';

import '../codec.dart' show parseJsonLimited;
import '../limits.dart' show CollabDecodeError;

/// This protocol's version.
const int adminProtocolVersion = 1;

/// The largest message a device may send the server, in characters.
const int maxAdminRequestChars = 64 * 1024;

/// The largest answer a device accepts, in characters.
const int maxAdminReplyChars = 2 * 1024 * 1024;

/// Why the server refused a message: stable codes, with a message for the person.
abstract final class AdminErrors {
  /// The message is malformed.
  static const invalid = 'invalid';

  /// Not signed, signed by a key that isn't an admin's, or the signature doesn't check.
  static const unauthorized = 'unauthorized';

  /// The pairing code is wrong.
  static const badCode = 'bad_code';

  /// No pairing code is live (expired, used, or none issued).
  static const noCode = 'no_code';

  /// The admin password is wrong.
  static const badPassword = 'bad_password';

  /// No admin password is set.
  static const noPassword = 'no_password';

  /// An unclaimed server takes pairing codes only from its own network (unless started with
  /// `--pair-from-anywhere`).
  static const notFromHere = 'not_from_here';

  /// Too many tries or requests: wait.
  static const rateLimited = 'rate_limited';

  /// The request's nonce is not this connection's, or its sequence number did not rise.
  static const replay = 'replay';
  static const unknownOp = 'unknown_op';

  /// An argument is missing, of the wrong type or out of range.
  static const badArgs = 'bad_args';

  /// The server can't do this yet (live projects before they are stored on the server).
  static const unavailable = 'unavailable';
  static const notFound = 'not_found';

  /// A limit is reached (sessions, admins, invites, storage).
  static const full = 'full';
  static const failed = 'failed';
}

/// A refusal from the server, or a request the server can't carry out.
class AdminError implements Exception {
  const AdminError(this.code, this.message);
  final String code;
  final String message;

  Map<String, Object?> toJson() => {'code': code, 'message': message};

  @override
  String toString() => 'AdminError($code): $message';
}

/// What a device signs to pair: the server's certificate fingerprint (it pinned), the connection's nonce and the
/// name it gives itself, so a pairing can't be replayed or relayed to another server.
Uint8List adminPairSigningBytes({required String fingerprint, required String nonce, required String name}) =>
    Uint8List.fromList(utf8.encode('caw-admin-pair/$adminProtocolVersion\n$fingerprint\n$nonce\n$name'));

/// What an admin signs for a request: the server's certificate fingerprint and the request body, exactly as sent.
Uint8List adminRequestSigningBytes({required String fingerprint, required String body}) =>
    Uint8List.fromList(utf8.encode('caw-admin/$adminProtocolVersion\n$fingerprint\n$body'));

/// One admin request's body, before it is encoded and signed: the connection's [nonce], a [seq] above every
/// earlier one on the connection, the operation and its arguments.
String adminRequestBody({required String nonce, required int seq, required String op, Map<String, Object?> args = const {}}) =>
    jsonEncode({'nonce': nonce, 'seq': seq, 'op': op, 'args': args});

/// A message from untrusted [text]: a JSON object of this protocol's version with a string `t`, or null.
Map<String, Object?>? decodeAdminMessage(String text, {required int maxChars, int maxDepth = 2}) {
  if (text.length > maxChars) return null;
  try {
    final v = parseJsonLimited(text, maxChars: maxChars, maxDepth: maxDepth);
    if (v is! Map || v['v'] != adminProtocolVersion || v['t'] is! String) return null;
    return v.cast<String, Object?>();
  } on CollabDecodeError {
    return null;
  }
}

/// The operations a request may name, each with what it needs. The arguments are checked by the server.
abstract final class AdminOps {
  /// Version, uptime, where it listens, reachability and port mapping, the AI connector, counts. No arguments.
  static const status = 'status';

  /// The settings as JSON. No arguments.
  static const settingsGet = 'settings.get';

  /// `{patch}`: the settings to change (the same shape as the settings, only the fields to change). Answers the new
  /// settings, what changed and what waits for a restart.
  static const settingsSet = 'settings.set';

  /// Restarts the server's listener and sessions with the saved settings (the answer comes first).
  static const restart = 'server.restart';

  /// The sessions with their members (online or not) and roles.
  static const sessionsList = 'sessions.list';

  /// `{id, owner, ownerToken, fileVersion, lobby?, password?}`: starts a session on the server, owned by member
  /// `owner`, whose device holds `ownerToken`.
  static const sessionsOpen = 'sessions.open';

  /// `{session}`: ends a session (everyone disconnected; its cache kept for the resume window).
  static const sessionsEnd = 'sessions.end';

  /// `{session, member, minutes?}`: disconnects a member and refuses its joins for `minutes` (default 10, 0 to 1440).
  static const membersKick = 'members.kick';

  /// `{session}`: the live invites (an id, the role, uses left, expiry).
  static const invitesList = 'invites.list';

  /// `{session, role?, uses?, minutes?}`: a new invite; the answer holds its link once.
  static const invitesCreate = 'invites.create';

  /// `{session, id}`: revokes an invite.
  static const invitesDelete = 'invites.delete';

  /// `{limit?}`: the most recent log lines, oldest first (1 to 1000, default 200).
  static const logsRead = 'logs.read';
  static const adminsList = 'admins.list';

  /// `{id}`: removes an admin (never the last).
  static const adminsRemove = 'admins.remove';

  /// A new one-time pairing code and its link, to add another device as an admin.
  static const adminsPairingCode = 'admins.pairingCode';

  /// `{password}`: sets the admin password (8 to 256 characters), or clears it with null.
  static const adminsSetPassword = 'admins.setPassword';

  /// The projects the server holds and whether each is live.
  static const projectsList = 'projects.list';

  /// `{project, live}`: marks a project live (joinable while its owner is offline) or not.
  static const projectsSetLive = 'projects.setLive';

  /// `{regenerateToken?, regenerateLink?}`: the AI connector's address, token, certificate fingerprint and, with
  /// `mcp.linkAccess`, the secret link's path.
  static const mcpInfo = 'mcp.info';

  static const all = {
    status, settingsGet, settingsSet, restart, sessionsList, sessionsOpen, sessionsEnd, membersKick, invitesList,
    invitesCreate, invitesDelete, logsRead, adminsList, adminsRemove, adminsPairingCode, adminsSetPassword, projectsList,
    projectsSetLive, mcpInfo,
  };
}
