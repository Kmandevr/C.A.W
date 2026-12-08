// The transport's own messages before a member reaches the host core: the host's challenge, the device's signed
// join, the knock, admission and refusal, and the settings both ends hold the connection to.
import 'dart:convert';
import 'dart:typed_data';

import '../codec.dart';
import '../host/session.dart';
import '../ids.dart';
import '../limits.dart';
import 'der.dart';
import 'device_key.dart';

/// The transport's version, in the WebSocket path and in every join message.
const int netProtocolVersion = 1;

/// The port a host listens on when it uses a fixed one and the port a join by address assumes when none is given:
/// the standalone host's default too (`bin/src/config.dart`). Assumption: this package's own choice.
const int netDefaultPort = 7420;

/// The bounds and timers of a connection. Assumption: every number here is this package's own choice.
class NetSettings {
  const NetSettings({
    this.handshakeTimeout = const Duration(seconds: 10),
    this.idleTimeout = const Duration(seconds: 60),
    this.pingInterval = const Duration(seconds: 15),
    this.knockTimeout = const Duration(minutes: 5),
    this.admissionTimeout = const Duration(seconds: 30),
    this.helloTimeout = const Duration(seconds: 10),
    this.maxConnections = 32,
    this.maxConnectionsPerAddress = 4,
    this.maxUnjoined = 8,
    this.maxUnjoinedPerAddress = 2,
    this.maxOffNetworkConnections = 24,
    this.maxUnjoinedOffNetwork = 8,
    this.offNetworkIPv6GroupBits = 56,
    this.offNetworkFirstByteTimeout = const Duration(seconds: 2),
    this.forwarders = const [],
    this.maxKnocks = 8,
    this.maxKnocksPerInvite = 2,
    this.maxKnocksPerAddress = 2,
    this.maxQueuedMessages = 256,
    this.maxJoinBytes = 4096,
    this.maxHelloBytes = 16 * 1024,
    this.maxQueuedBytesBeforeWelcome = 64 * 1024,
    this.maxHostInboundBytes = 3 * (8 * 1024 * 1024 + 65536),
    this.maxClientInboundBytes = 64 * 1024 * 1024,
    this.newConnectionsPerSecond = 10,
    this.newConnectionBurst = 32,
    this.newLanConnectionsPerSecond = 10,
    this.newLanConnectionBurst = 32,
    this.attemptDelay = const Duration(milliseconds: 250),
    this.connectTimeout = const Duration(seconds: 20),
    this.statusAnswersPerSecond = 2,
    this.statusAnswerBurst = 8,
    this.statusAnswersPerGroupPerSecond = 0.2,
    this.statusAnswerGroupBurst = 3,
    this.offNetworkPasswordTriesPerMinute = 10,
    this.passwordFailuresBeforeLockout = 5,
    this.passwordLockout = const Duration(minutes: 1),
    this.maxPasswordLockout = const Duration(hours: 1),
  });

  /// From the first byte to admission or a knock: TLS, the WebSocket upgrade and the signed join (a slow-loris
  /// peer is dropped when it passes).
  final Duration handshakeTimeout;

  /// A connection that has sent nothing for this long is dropped. Pings and pongs count once the host core has
  /// welcomed the member (a quiet member only pings) and while it knocks, but not before: there only whole
  /// messages do.
  final Duration idleTimeout;

  /// How often a member pings the host, so a quiet but live connection stays under [idleTimeout].
  final Duration pingInterval;

  /// How long a knock waits for the owner before it is refused.
  final Duration knockTimeout;

  /// From the device's hello reaching the host core to the host core's welcome (a password check that is still
  /// running or queued in the host core holds it: `NetHost`). A device that never gets a welcome is dropped when it
  /// passes.
  final Duration admissionTimeout;

  /// From the transport letting a device in (at once, or when its knock is admitted) to its hello reaching the
  /// host core, at most [admissionTimeout]: a device that says nothing loses its slot well before the admission
  /// deadline.
  final Duration helloTimeout;

  /// The most connections the host holds at once, and from one address group (an IPv4 address, or an IPv6 /64,
  /// since one device can hold a whole /64: `netAddressGroup`).
  final int maxConnections;
  final int maxConnectionsPerAddress;

  /// The most connections at once that are neither welcomed members nor knocks (still opening, or let in by the
  /// transport and waiting for the host core), so they can't fill every slot: [maxUnjoined] from this device and
  /// private networks, [maxUnjoinedOffNetwork] from off the network (public and shared addresses, and
  /// [forwarders]), each a pool of its own so peers from outside can't take a LAN peer's place, and
  /// [maxUnjoinedPerAddress] from one address group (so a few addresses can't hold every unjoined slot).
  final int maxUnjoined;
  final int maxUnjoinedOffNetwork;
  final int maxUnjoinedPerAddress;

  /// The most connections at once from off the network, below [maxConnections] so the rest stay for this device
  /// and private networks.
  final int maxOffNetworkConnections;

  /// The IPv6 network an off-network peer's address is counted by for the per-address limits (`netAddressGroup`;
  /// 16 to 64): a subscriber is often given a /56 or a /48, so a /64 each would let one of them hold many groups.
  final int offNetworkIPv6GroupBits;

  /// How long an off-network peer has from connecting to sending its first byte (the TLS ClientHello), so silent
  /// connections from outside can't hold their slots for the whole [handshakeTimeout].
  final Duration offNetworkFirstByteTimeout;

  /// IP addresses whose connections carry other people's (a relay, a tunnel's end or a local proxy forwarding to
  /// the host): every connection from one counts as off the network, whatever the address, since the host can't
  /// see where it really comes from.
  final List<String> forwarders;

  /// The most knocks waiting at once, in all, for one invite and from one address group.
  final int maxKnocks;
  final int maxKnocksPerInvite;
  final int maxKnocksPerAddress;

  /// The most messages one connection may have waiting for the host core (behind a password check).
  final int maxQueuedMessages;

  /// The largest message before admission (the join), and after it in each direction, in bytes. A member's
  /// message holds at most one batch (8 MiB plus 64 KiB of UTF-16 code units, up to 3 bytes each in UTF-8); a
  /// host's catch-up holds a snapshot.
  final int maxJoinBytes;
  final int maxHostInboundBytes;

  /// The largest message from a device the transport let in but the host core has not welcomed yet (its hello:
  /// a password of up to 1024 characters, JSON-escaped, and the other fields).
  final int maxHelloBytes;

  /// The most bytes the host queues for a connection the host core has not welcomed yet; past it the connection
  /// is dropped (a welcomed member gets [maxQueuedBytesAfterWelcome]).
  final int maxQueuedBytesBeforeWelcome;

  /// The largest message a member accepts from the host: a catch-up holds a snapshot.
  final int maxClientInboundBytes;

  /// New connections the host starts a TLS handshake for from off its network (public and shared addresses), all
  /// together: [newConnectionsPerSecond] on average and [newConnectionBurst] at once (a token bucket,
  /// `NetRateLimit`), on top of the per-address limits; past it a connection is closed before TLS.
  final double newConnectionsPerSecond;
  final int newConnectionBurst;

  /// The same from this device and private networks, in a bucket of their own, so a flood from outside can't
  /// hold back a LAN join.
  final double newLanConnectionsPerSecond;
  final int newLanConnectionBurst;

  /// A member trying a host's addresses starts the next one this long after the last (or at once when the last
  /// fails), all racing to the pinned TLS handshake (`NetClientLink.connect`).
  final Duration attemptDelay;

  /// How long a member races a host's addresses before it gives up as unreachable (each attempt also has
  /// [handshakeTimeout]).
  final Duration connectTimeout;

  /// Status answers ([NetSettings.statusPath]) the host gives, all askers together: [statusAnswersPerSecond] on
  /// average and [statusAnswerBurst] at once; past it an asker is refused as busy. On top of the connection limits.
  final double statusAnswersPerSecond;
  final int statusAnswerBurst;

  /// Status answers to one address group (`NetHost`'s password group: an IPv4 /24 off the network, else the
  /// connection's group), under the global ceiling above.
  final double statusAnswersPerGroupPerSecond;
  final int statusAnswerGroupBurst;

  /// Password tries from off the network, all addresses together, that the transport passes to the host core per
  /// minute: below the host core's own global limit (`HostSettings.passwordTriesPerMinuteGlobal`, 30), so strangers
  /// can't use up the tries of devices on the host's network.
  final int offNetworkPasswordTriesPerMinute;

  /// After this many wrong passwords from one address group within a lockout's length, the group's password tries
  /// are refused for [passwordLockout], doubling with each further lockout up to [maxPasswordLockout].
  final int passwordFailuresBeforeLockout;
  final Duration passwordLockout;
  final Duration maxPasswordLockout;

  /// The most bytes the host queues for a welcomed member that does not read; past it the connection is dropped
  /// (the member catches up when it rejoins): its catch-up ([maxClientInboundBytes]) plus one member-sized message
  /// ([maxHostInboundBytes]) of margin.
  int get maxQueuedBytesAfterWelcome => maxClientInboundBytes + maxHostInboundBytes;

  /// The WebSocket path's prefix; a member asks for `<pathPrefix><session id>`, which names its session.
  static const pathPrefix = '/caw/$netProtocolVersion/';

  /// The admin endpoint's WebSocket path (the standalone server's admin protocol). What follows [pathPrefix] holds a
  /// slash, so it is never a session id.
  static const adminPath = '${pathPrefix}admin/1';

  /// The WebSocket path for [sessionId].
  static String pathFor(String sessionId) => '$pathPrefix$sessionId';

  /// The WebSocket path of the host's status answer (`address_join.dart`): never a session's, since a session id
  /// has no '/'.
  static const statusPath = '${pathPrefix}_/status';
}

/// Why the transport refused a join (alongside the host core's [Refused] reasons, which reuse the same message).
abstract final class NetRefusal {
  /// The join was malformed or its signature did not check.
  static const invalid = 'invalid';

  /// The invite secret is wrong, used up or expired.
  static const badInvite = 'bad_invite';

  /// Too many connections or knocks.
  static const busy = 'busy';

  /// The owner refused the knock.
  static const notAdmitted = 'not_admitted';

  /// The owner did not answer the knock in time.
  static const knockExpired = 'knock_expired';

  /// The host is shutting down.
  static const closing = 'closing';

  /// The host serves no such session (or its host is not running).
  static const noSession = 'no_session';

  /// The device came from outside the host's network without an invite, into a session that takes such devices
  /// only with one or its password (`NetAdmission.internetInvited`).
  static const offNetwork = 'off_network';

  /// Another connection from the same device replaced this knock.
  static const replaced = 'replaced';

  /// The server's admin removed this member from the session for a while.
  static const kicked = 'kicked';
}

/// What the device signs: the session, the host certificate it pinned and the host's fresh nonce, so a join can't
/// be replayed or relayed to another host.
Uint8List joinSigningBytes({required String sessionId, required String fingerprint, required String nonce}) =>
    Uint8List.fromList(utf8.encode('caw-join/$netProtocolVersion\n$sessionId\n$fingerprint\n$nonce'));

Map<String, Object?> challengeMessage(String sessionId, String nonce) =>
    {'t': 'challenge', 'v': netProtocolVersion, 'session': sessionId, 'nonce': nonce};

Map<String, Object?> joinMessage({required List<int> publicKey, required List<int> signature, String? invite}) =>
    {'t': 'join', 'v': netProtocolVersion, 'key': b64u(publicKey), 'sig': b64u(signature), 'invite': ?invite};

Map<String, Object?> knockMessage() => {'t': 'knock', 'v': netProtocolVersion};
Map<String, Object?> admittedMessage(String member) => {'t': 'admitted', 'v': netProtocolVersion, 'member': member};
Map<String, Object?> refusedMessage(String reason, String message) =>
    {'t': 'refused', 'v': netProtocolVersion, 'reason': reason, 'message': message};

/// A join message, decoded.
class JoinRequest {
  const JoinRequest(this.publicKey, this.signature, this.invite);
  final Uint8List publicKey;
  final Uint8List signature;
  final String? invite;
  String get member => memberIdOf(publicKey);
}

/// One transport message from untrusted [text], or null when it is malformed, over [maxChars] or not
/// [netProtocolVersion].
Map<String, Object?>? decodeNetMessage(String text, {int maxChars = 4096}) {
  try {
    final v = parseJsonLimited(text, maxChars: maxChars, maxDepth: 2);
    if (v is! Map || v['v'] != netProtocolVersion || v['t'] is! String) return null;
    for (final e in v.values) {
      if (e is String && e.length > 1024) return null;
    }
    return v.cast<String, Object?>();
  } on CollabDecodeError {
    return null;
  }
}

/// A join from a decoded message, or null when a field is malformed.
JoinRequest? parseJoin(Map<String, Object?> m) {
  if (m['t'] != 'join' || m['key'] is! String || m['sig'] is! String) return null;
  final key = fromB64u(m['key'] as String), sig = fromB64u(m['sig'] as String);
  final invite = m['invite'];
  if (key == null || key.length != 32 || sig == null || sig.length != 64) return null;
  if (invite != null && (invite is! String || invite.isEmpty || invite.length > 256)) return null;
  return JoinRequest(key, sig, invite as String?);
}

/// A challenge from a decoded message, or null when a field is malformed.
({String session, String nonce})? parseChallenge(Map<String, Object?> m) {
  final s = m['session'], n = m['nonce'];
  if (m['t'] != 'challenge' || s is! String || n is! String || !isValidSessionId(s)) return null;
  if (fromB64u(n)?.length != 32) return null;
  return (session: s, nonce: n);
}

/// Whether [id] could be a member id from a device key.
bool isDeviceMemberId(String id) => AuthorIds.isValid(id) && RegExp(r'^[0-9a-f]{32}$').hasMatch(id);
