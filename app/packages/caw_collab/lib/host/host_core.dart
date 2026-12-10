// The transport-agnostic session host: admission (versions, member tokens, lobby password, invites, caps), the op
// pipeline (dedupe, size, rate, structure, permission, schema and cycle checks, seq, WAL, fsync before ack,
// broadcast), catch-up and resume, snapshots, epochs and fencing for host migration, and the session cache.
import 'dart:async';
import 'dart:convert';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import '../blobs.dart';
import '../codec.dart';
import '../ids.dart';
import '../limits.dart';
import '../ops.dart';
import '../chat.dart';
import '../play.dart';
import '../presence.dart';
import '../schema.dart';
import '../tree.dart';
import '../values.dart';
import 'agents.dart';
import 'author_undo.dart';
import 'messages.dart';
import 'password.dart';
import 'permissions.dart';
import 'session.dart';
import 'settings.dart';
import 'storage.dart';
import 'versions.dart';

part 'host_agents.dart';

/// Where the host sends messages: one implementation per transport.
abstract interface class HostOutbox {
  void send(String connection, HostMessage message);

  /// Ends [connection] after the messages already sent.
  void close(String connection, String reason);
}

/// The points of the op pipeline (and of a snapshot) where a test can inject a crash.
enum PipelineStep { received, validated, appended, synced, acked, broadcast, snapshotWritten, walReset }

/// What a fault hook throws to stop the host where it stands, as a crash would.
class SimulatedCrash implements Exception {
  const SimulatedCrash(this.step);
  final PipelineStep step;
  @override
  String toString() => 'SimulatedCrash at ${step.name}';
}

/// Checks a password against its hash; the default runs the slow hash on another isolate so the host keeps
/// ordering ops meanwhile.
typedef PasswordCheck = Future<bool> Function(PasswordHash hash, String password);

Future<bool> isolatePasswordCheck(PasswordHash hash, String password) => Isolate.run(() => hash.verify(password));

/// [PasswordHash.create] on another isolate, under this isolate's [PasswordHash.floor] (which tests lower).
Future<PasswordHash> isolatePasswordCreate(String password, int iterations) {
  final floor = PasswordHash.floor;
  return Isolate.run(() {
    PasswordHash.floor = floor;
    return PasswordHash.create(password, iterations: iterations);
  });
}

/// The host's lifecycle.
enum HostState {
  running,

  /// Another host holds a newer epoch: this one accepts nothing, for good.
  fenced,

  /// The session ended; its cache waits out the resume window.
  ended,

  /// Storage failed or a crash was simulated: throw this object away and [HostCore.recover].
  failed,

  /// The cache is deleted.
  purged,
}

/// Op reject reasons the host adds to the tree's ([OpRejected]).
abstract final class HostReject {
  static const permission = 'permission';
  static const rateLimited = 'rate_limited';
  static const staleEpoch = 'stale_epoch';
  static const duplicate = 'duplicate';
  static const wrongAuthor = 'wrong_author';
  static const unsupported = 'unsupported';
  static const limit = 'limit';
  static const locked = 'locked';
}

const _recOp = 1, _recMeta = 2;

/// The shortest member token a member may propose at its first hello (32 characters: 128 bits as hex).
const int minProposedToken = 32;

// The key a resent op's ack names when the outcome is rebuilt from a confirmed op: the key it was confirmed with.
String? _keyOf(Op op) => switch (op) {
      InsertOp() => op.key,
      MoveOp() => op.key,
      _ => null,
    };
const _snapshotFormat = 1;

class _Outcome {
  const _Outcome.ack(this.seq, this.key) : reason = null, message = null;
  const _Outcome.reject(this.reason, this.message) : seq = null, key = null;
  final int? seq;
  final String? key;
  final String? reason, message;

  Map<String, Object?> toJson() => seq != null ? {'seq': seq, if (key != null) 'key': key} : {'reason': reason, 'message': message};

  static _Outcome fromJson(Map m) =>
      m['seq'] is int ? _Outcome.ack(m['seq'] as int, m['key'] as String?) : _Outcome.reject(m['reason'] as String, m['message'] as String);
}

// One member's recent (clientSeq -> outcome), oldest first; every clientSeq at or below floor is long handled.
class _Seen {
  int floor = 0;
  final recent = <int, _Outcome>{};

  void record(int cs, _Outcome o, int memory) {
    recent[cs] = o;
    while (recent.length > memory) {
      final first = recent.keys.first;
      recent.remove(first);
      if (first > floor) floor = first;
    }
  }
}

class _Bucket {
  _Bucket(this.tokens, this.at);
  double tokens;
  int at;

  /// Takes [n] tokens at once from a bucket of [burst] that refills [perSecond]; false (taking none) when it
  /// holds fewer.
  bool take(int now, int burst, num perSecond, [int n = 1]) {
    tokens = min(burst.toDouble(), tokens + (now - at) * perSecond / 1000);
    at = now;
    if (tokens < n) return false;
    tokens -= n;
    return true;
  }
}

class _Conn {
  _Conn(this.address, this.identity, int now, int burst) : messages = _Bucket(burst.toDouble(), now);
  final String address;

  /// The transport's identity for the peer (a relay's forwarded client key, say), or null.
  final String? identity;

  /// The transport checks invites itself ([HostCore.connect]); [invite] is the one it let this connection in with.
  bool invitesChecked = false;
  String? invite;
  String? member;
  bool pending = false;
  final _Bucket messages;

  /// The protocol the member's hello named: agent messages go only to 1.1 and later ([supportsAgents]).
  ProtocolVersion? protocol;

  /// What admission limits are counted against: the transport's identity, or else the address.
  String get limitKey => identity != null ? 'id:$identity' : 'addr:$address';
}

// Times within the last minute, pruned as they are read.
class _Window {
  final _times = <int>[];

  int count(int now) {
    _times.removeWhere((t) => now - t >= 60000);
    return _times.length;
  }

  void add(int now) => _times.add(now);
  bool get isEmpty => _times.isEmpty;
}

/// One session's host. It is driven entirely by calls ([connect], [receive], [disconnect], [tick]) and answers
/// through its [HostOutbox], so any transport can carry it; it does nothing on its own.
///
/// Durability: an op is acked only after its log record is synced; a snapshot replaces the log every
/// [HostSettings.snapshotEveryOps] ops or [HostSettings.snapshotEveryMs]. In memory the tree runs ahead of the
/// disk while a batch is being written; any storage failure moves the host to [HostState.failed] and the caller
/// recovers a new one from storage, so nothing unsynced is ever acked or broadcast.
///
/// Identity: until device keys exist, a member id is bound at its first admission to a member token (and the
/// host keeps only its hash); every later hello must carry it. The token is the one the member proposed in that
/// hello when it has at least [minProposedToken] characters, else one the host issues in the welcome. The owner's
/// token is given at [create], so the owner role is never granted from the wire. A public session still admits
/// anyone under a new id, as a public lobby does. Access is given only to ids that have joined. Ids that never
/// did anything are forgotten after [HostSettings.idleIdPruneMs].
///
/// Assumption (until device keys, G14): tokens travel in the clear inside the session's channel, which the
/// transport step wraps in TLS; per-epoch proofs signed with device keys replace them then. The migration secret
/// is replaced at every new epoch, whenever a member leaves the set of possible successors (removed, demoted, or
/// a stricter [HostSettings.whoMayHost] at a restart), and eligible members get the current one whenever they
/// connect.
class HostCore {
  HostCore._({
    required this.config,
    required this.schema,
    required this.storage,
    required this.outbox,
    required this.settings,
    required this.policy,
    required this.clock,
    required this.passwordCheck,
    required this.random,
    this.faults,
  }) : tree = CollabTree(schema, opLimits: settings.limits) {
    final p = settings.problem;
    if (p != null) throw ArgumentError('host settings: $p');
  }

  final SessionConfig config;
  final Schema schema;
  final HostStorage storage;
  final HostOutbox outbox;
  final HostSettings settings;
  final PermissionPolicy policy;
  final PasswordCheck passwordCheck;

  /// Where member tokens and migration secrets come from (a secure source unless a test gives a seeded one).
  final Random random;

  /// Called at each [PipelineStep]; throw [SimulatedCrash] to stop the host there.
  final void Function(PipelineStep step)? faults;

  /// Milliseconds since the epoch.
  final int Function() clock;

  /// The host's tree: every confirmed op applied, in seq order.
  CollabTree tree;
  final permissions = Permissions();

  /// Who is here and what they are doing, and the soft locks (never stored).
  late final presence = PresenceHub(settings.presence);

  /// The session's text chat: the recent messages in memory only (never stored, cleared when the session ends).
  late final chat = ChatHub(settings.chat, random);

  /// Play together: who leads, who follows and the open request, in memory only (play.dart).
  late final play = PlayHub(settings.play);

  /// The host's steady clock (µs) that clock pings are answered with and starts are scheduled on: a monotonic
  /// stopwatch, never the wall clock (tests set their own).
  int Function() playClockUs = _steadyUs;
  static final _steady = Stopwatch()..start();
  static int _steadyUs() => _steady.elapsedMicroseconds;

  /// Chunked blob uploads and fetches.
  late final blobTransfer = BlobHost(settings.blobTransfer);

  /// Members' AI agents (host_agents.dart), and the recent ops' inverses for undo by author.
  final agents = AgentRegistry();
  final undoLog = UndoLog();

  late final _rules = PresenceRules(exists: _exists, mayEdit: _mayEdit, mayBreak: mayBreakLocks);

  HostState _state = HostState.running;
  int _epoch = 1, _epochStartSeq = 0, _seq = 0, _lsn = 0;
  int _snapshotSeq = 0, _snapshotLsn = 0, _lastSnapshotAt = 0, _lastActive = 0;
  int? _endedAt;
  String? _fence;
  int _treeBytes = 0;
  Map<String, Object?> _snapshotTree = const {};
  final _tail = <Op>[];
  final _seen = <String, _Seen>{};
  final _tokens = <String, String>{};
  final _lastSeen = <String, int>{};
  final _active = <String>{};
  final _granted = <String>{};
  String _eligibility = '';
  final _conns = <String, _Conn>{};
  final _scores = <String, double>{};
  final _buckets = <String, _Bucket>{};
  final _resumes = <String, _Window>{};
  final _invitesMade = <String, _Window>{};

  /// Agent joins and undo requests per member in the last minute (each costs a signature check or a tree copy).
  final _agentAsks = <String, _Window>{};
  final _tries = <String, _Window>{};
  final _triesAll = _Window();
  final _joins = <String, _Window>{};
  int _checksRunning = 0;
  final _checkQueue = <Completer<void>>[];

  HostState get state => _state;
  int get epoch => _epoch;
  int get seq => _seq;

  /// The seq of the latest snapshot; ops after it are in [tail].
  int get snapshotSeq => _snapshotSeq;
  List<Op> get tail => List.unmodifiable(_tail);

  /// The tree's size as counted against [HostSettings.maxTreeBytes].
  int get treeBytes => _treeBytes;

  /// The members connected now.
  Set<String> get connectedMembers => {for (final c in _conns.values) if (c.member != null) c.member!};

  /// Every member the session has admitted (removed ones included).
  Set<String> get knownMembers => _tokens.keys.toSet();

  VersionInfo get version => hostVersion(config, schema.hash);

  // -------------------------------------------------------------------------------------------------------------
  // Starting

  /// Starts a new session over empty [storage], from [initial] (the owner's project at the start; an empty tree
  /// when null). The owner gets the owner role, bound to [ownerToken], a secret of at least 128 random bits that
  /// the owner's device keeps and sends in its hello; the owner role is never granted from the wire.
  static HostCore create({
    required SessionConfig config,
    required Schema schema,
    required HostStorage storage,
    required HostOutbox outbox,
    required String ownerToken,
    CollabTree? initial,
    HostSettings settings = const HostSettings(),
    PermissionPolicy policy = PermissionPolicy.standard,
    int Function()? clock,
    PasswordCheck passwordCheck = isolatePasswordCheck,
    Random? random,
    void Function(PipelineStep)? faults,
  }) {
    if (!storage.isEmpty) throw StateError('storage already holds a session: recover it or purge it');
    if (ownerToken.length < minProposedToken || ownerToken.length > 256) {
      throw ArgumentError('the owner token must be $minProposedToken to 256 characters');
    }
    if (config.lobby == Lobby.private && config.password == null && config.invites.isEmpty) {
      throw ArgumentError('a private session needs a password or an invite');
    }
    if (config.password != null && config.password!.iterations < PasswordHash.floor) throw ArgumentError('the password hash is too weak');
    if (config.invites.length > settings.maxInvites) throw ArgumentError('over ${settings.maxInvites} invites');
    final h = HostCore._(
        config: config, schema: schema, storage: storage, outbox: outbox, settings: settings, policy: policy,
        clock: clock ?? _wallClock, passwordCheck: passwordCheck, random: random ?? Random.secure(), faults: faults);
    if (initial != null) {
      if (initial.schema.hash != schema.hash) throw ArgumentError('the initial tree has another schema');
      h.tree = CollabTree.fromSnapshot(schema, jsonDecode(jsonEncode(initial.snapshot())), opLimits: settings.limits);
    }
    h._treeBytes = h._measureTree();
    if (h._treeBytes > settings.maxTreeBytes) throw ArgumentError('the project is over ${settings.maxTreeBytes} bytes');
    final now = h._now;
    for (final inv in config.invites.values) {
      inv.expiresAt ??= now + settings.inviteTtlMs;
      inv.usesLeft = inv.usesLeft.clamp(1, settings.maxInviteUses);
    }
    h.permissions.set(config.owner, Role.owner.grants);
    h._tokens[config.owner] = secretHash(ownerToken);
    h._lastSeen[config.owner] = now;
    h._eligibility = settings.whoMayHost.name;
    h._lastActive = now;
    h.blobTransfer.start(h.storage.blobs);
    h._writeSnapshot();
    return h;
  }

  /// Continues a session as its next host, from this device's replica: [replica] is its tree at [seq], its last
  /// confirmed seq, and [state] is what the previous host sent it as a successor. The new host starts epoch
  /// `state.epoch + 1` with a proof of it ([fenceProof]) that its welcome carries, so members can fence the old
  /// host off. [recentOps] (confirmed ops this replica holds) let it answer resends of ops it already has.
  ///
  /// A successor that was not given the lobby's secrets (it may not manage access) keeps a private session
  /// private by admitting only members it knows and invites made from now on.
  static HostCore continueSession({
    required SessionState state,
    required Schema schema,
    required CollabTree replica,
    required int seq,
    required HostStorage storage,
    required HostOutbox outbox,
    required String hostApp,
    String? hostMember,
    List<Op> recentOps = const [],
    HostSettings settings = const HostSettings(),
    PermissionPolicy policy = PermissionPolicy.standard,
    int Function()? clock,
    PasswordCheck passwordCheck = isolatePasswordCheck,
    Random? random,
    void Function(PipelineStep)? faults,
  }) {
    if (!storage.isEmpty) throw StateError('storage already holds a session');
    if (replica.schema.hash != schema.hash) throw ArgumentError('the replica has another schema');
    final config = SessionConfig.fromJson(state.config.toJson(), hostApp: hostApp, hostMember: hostMember, keepHostMember: false, maxInvites: settings.maxInvites);
    final h = HostCore._(
        config: config, schema: schema, storage: storage, outbox: outbox, settings: settings, policy: policy,
        clock: clock ?? _wallClock, passwordCheck: passwordCheck, random: random ?? Random.secure(), faults: faults);
    h.tree = CollabTree.fromSnapshot(schema, jsonDecode(jsonEncode(replica.snapshot())), opLimits: settings.limits);
    h._treeBytes = h._measureTree();
    // Members, and at most one host's cap per member's agents (host_agents.dart).
    if (state.grants.length > 2 * settings.maxKnownMembers) throw ArgumentError('over ${settings.maxKnownMembers} members');
    for (final e in state.grants.entries) {
      h.permissions.set(e.key, e.value);
    }
    h._tokens.addAll(state.tokens);
    for (final e in state.agents.entries) {
      h.agents.remember(e.key, e.value);
    }
    for (final m in state.tokens.keys) {
      h._lastSeen[m] = h._now;
      // Members the previous host knew keep their standing: nothing here says they were never active.
      h._granted.add(m);
    }
    if (!h.permissions.isKnown(config.owner)) h.permissions.set(config.owner, Role.owner.grants);
    h._epoch = state.epoch + 1;
    // The proof uses the secret the previous host knows; this epoch then gets a secret of its own, so one leak
    // doesn't cover every later epoch.
    h._fence = fenceProof(config.migrationSecret, config.sessionId, h._epoch);
    config.migrationSecret = randomSecret(h.random);
    h._eligibility = settings.whoMayHost.name;
    h._seq = seq;
    h._epochStartSeq = seq;
    for (final op in recentOps) {
      if (op.seq != null && op.seq! <= seq && (h._tokens.containsKey(op.author) || h.agents.ownerOf(op.author) != null)) {
        h._seenOf(op.author).record(op.clientSeq, _Outcome.ack(op.seq!, _keyOf(op)), settings.dedupeMemory);
      }
    }
    h._lastActive = h._now;
    h.blobTransfer.start(h.storage.blobs);
    h._writeSnapshot();
    return h;
  }

  /// Rebuilds a host from [storage] after a crash or a restart: the latest snapshot, then every log record after
  /// it (a torn tail is cut).
  static HostCore recover({
    required Schema schema,
    required HostStorage storage,
    required HostOutbox outbox,
    HostSettings settings = const HostSettings(),
    PermissionPolicy policy = PermissionPolicy.standard,
    String? hostApp,
    int Function()? clock,
    PasswordCheck passwordCheck = isolatePasswordCheck,
    Random? random,
    void Function(PipelineStep)? faults,
  }) {
    final bytes = storage.snapshots.read();
    if (bytes == null) throw StateError('no session snapshot is stored');
    final Map s;
    try {
      final v = parseJsonLimited(utf8.decode(bytes), maxChars: maxSnapshotBytes, maxDepth: settings.limits.maxDepth + 8);
      if (v is! Map || v['v'] != _snapshotFormat) throw const FormatException('not a host snapshot');
      s = v;
    } on Object catch (e) {
      throw StateError('the stored snapshot is unreadable: $e');
    }
    final SessionConfig config;
    try {
      config = SessionConfig.fromJson(s['config'], hostApp: hostApp, maxInvites: settings.maxInvites);
    } on FormatException catch (e) {
      throw StateError('the stored session config is unreadable: ${e.message}');
    }
    final h = HostCore._(
        config: config, schema: schema, storage: storage, outbox: outbox, settings: settings, policy: policy,
        clock: clock ?? _wallClock, passwordCheck: passwordCheck, random: random ?? Random.secure(), faults: faults);
    h._loadSnapshot(s);
    for (final r in storage.wal.recover()) {
      h._replay(r);
    }
    h._lastActive = h._now;
    h.blobTransfer.start(h.storage.blobs);
    if (h._eligibility != settings.whoMayHost.name && h._state == HostState.running) {
      // Who may host changed: members who were eligible may no longer be, so they lose the secret.
      h._rotateSecret();
      h._sync();
    }
    return h;
  }

  static int _wallClock() => DateTime.now().millisecondsSinceEpoch;
  int get _now => clock();

  // -------------------------------------------------------------------------------------------------------------
  // Connections

  /// A transport opened [connection] from [address] (the peer's network address). [identity] is what the
  /// transport knows of the peer beyond its address (behind a relay many peers share one address): admission
  /// limits count against it when given, and against the address otherwise.
  ///
  /// With [invitesChecked] the transport admits invited newcomers itself (the network host's knock, which the
  /// owner answers): a newcomer's invite then counts only when it is [invite], the one the transport let this
  /// connection in with, and a hello naming another invite (or one at all, when the connection came in without
  /// one) is refused, so a hello can't carry an invite past the knock.
  void connect(String connection, {required String address, String? identity, bool invitesChecked = false, String? invite}) {
    _conns[connection] = _Conn(address, identity, _now, settings.messageBurst)
      ..invitesChecked = invitesChecked
      ..invite = invite;
    _lastActive = _now;
  }

  /// Whether [connection]'s hello is waiting on its password check (running, or queued behind at most
  /// [HostSettings.passwordChecksAtOnce] running and [HostSettings.passwordQueue] waiting checks), so a transport
  /// does not count that wait against the device.
  bool checkingPassword(String connection) => _conns[connection]?.pending ?? false;

  /// The transport lost [connection].
  void disconnect(String connection) {
    final c = _conns.remove(connection);
    _lastActive = _now;
    final m = c?.member;
    if (m != null) {
      if (!connectedMembers.contains(m)) _scores.remove(m);
      if (_state == HostState.running) {
        _left(m);
        _sendSessionUpdates();
      }
    }
  }

  /// [member]'s connection closed: when it was its last, its presence goes and its soft locks are released.
  void _left(String member) {
    if (connectedMembers.contains(member)) return;
    final n = presence.leave(_epoch, member, _now);
    if (n != null) _fanOut(n);
    _agentsOffline(member);
    _sendPlay(null, play.left(_epoch, member, _now, unsupported: _playMembers().$2));
  }

  /// The connected members who speak 1.3 (play together's), and the others.
  (Set<String>, List<String>) _playMembers() {
    final capable = <String>{}, others = <String>{};
    for (final c in _conns.values) {
      final m = c.member;
      if (m == null) continue;
      (supportsPlay(c.protocol) ? capable : others).add(m);
    }
    others.removeAll(capable);
    return (capable, others.toList());
  }

  /// Sends what play together gave: a refusal to [connection], the notice to every member who speaks 1.3, a command
  /// to the followers only.
  void _sendPlay(String? connection, PlayOut out) {
    if (out.refused != null && connection != null) outbox.send(connection, out.refused!);
    final n = out.notice, cmd = out.command;
    if (n == null && cmd == null) return;
    final followers = play.followers;
    for (final e in _conns.entries) {
      final m = e.value.member;
      if (m == null || !supportsPlay(e.value.protocol)) continue;
      if (n != null) outbox.send(e.key, n);
      if (cmd != null && followers.contains(m)) outbox.send(e.key, cmd);
    }
  }

  /// Sends what presence gave: messages to one member's connections, notices to everyone but their member.
  void _deliver(PresenceOut out) {
    for (final (member, message) in out.direct) {
      for (final e in _conns.entries) {
        if (e.value.member == member) outbox.send(e.key, message);
      }
    }
    for (final n in out.fanOut) {
      _fanOut(n, except: n.member);
    }
  }

  /// Sends [message] to every joined connection but [except]'s member's.
  void _fanOut(HostMessage message, {String? except}) {
    // A 1.0 member never hears of agents (host_agents.dart).
    final agentOnly = message is AgentNotice || (message is PresenceNotice && agents.ownerOf(message.member) != null);
    for (final e in _conns.entries) {
      final m = e.value.member;
      if (m != null && m != except && (!agentOnly || supportsAgents(e.value.protocol))) outbox.send(e.key, message);
    }
  }

  bool _exists(String node) => tree.node(node) != null && tree.isVisible(node);

  bool _mayEdit(String member, String node) =>
      _allows(member, Capability.editContent, node) ||
      _allows(member, Capability.editCode, node) ||
      _allows(member, Capability.routingSettings, node);

  /// Whether [who] (a member, or an agent within its owner's grants) may use [capability] at [node].
  bool _allows(String who, Capability capability, String? node) => agents.ownerOf(who) != null
      ? agents.allows(permissions, tree, who, capability, node)
      : permissions.allows(tree, who, capability, node);

  /// A message arrived as text: decoded with the limits; a malformed one ends the connection.
  Future<void> receiveText(String connection, String text) async {
    final ClientMessage m;
    try {
      m = decodeClientMessage(text, settings.limits);
    } on CollabDecodeError catch (e) {
      _refuse(connection, Refused.invalid, 'Unreadable message: ${e.message}');
      return;
    }
    await receive(connection, m);
  }

  /// A message arrived. Only a hello can wait (on the password check); everything else is handled at once.
  Future<void> receive(String connection, ClientMessage message) async {
    final c = _conns[connection];
    if (c == null) return;
    final now = _now;
    _lastActive = now;
    if (_state == HostState.failed) throw StateError('the host failed: recover it from storage');
    if (!c.messages.take(now, settings.messageBurst, settings.messagesPerSecond)) {
      return _refuse(connection, Refused.rateLimited, 'Too many messages: reconnect shortly.');
    }
    if (message is FenceNotice) return _fenceNotice(connection, message);
    if (message.epoch > _epoch) {
      // A claim alone proves nothing: only a fence notice with the successor's proof stops this host.
      if (_conns.containsKey(connection)) {
        _refuse(connection, Refused.epochAhead, 'You know a newer host (epoch ${message.epoch}): send its proof, or join it.');
      }
      return;
    }
    if (_state != HostState.running) {
      if (_conns.containsKey(connection)) _refuse(connection, _closedReason, _closedMessage);
      return;
    }
    switch (message) {
      case Hello():
        await _hello(connection, c, message);
      case Submit():
        if (c.member == null) return _refuse(connection, Refused.notJoined, 'Join the session first.');
        _submit(connection, c.member!, message);
      case Resume():
        if (c.member == null) return _refuse(connection, Refused.notJoined, 'Join the session first.');
        final w = _resumes[c.member!] ??= _Window();
        if (w.count(now) >= settings.resumesPerMinute) return;
        w.add(now);
        _catchup(connection, message.fromSeq, message.epoch);
      case CreateInvite():
        if (c.member == null) return _refuse(connection, Refused.notJoined, 'Join the session first.');
        _invite(c.member!, message);
      case Bye():
        _conns.remove(connection);
        outbox.close(connection, 'bye');
        if (c.member != null) {
          _left(c.member!);
          _sendSessionUpdates();
        }
      case FenceNotice():
        break;
      case PresenceSend():
        final m = c.member;
        if (m == null) return _refuse(connection, Refused.notJoined, 'Join the session first.');
        final who = message.as == null ? m : _ownAgent(m, message.as!);
        if (who != null) _deliver(presence.update(_epoch, who, message, now, _rules));
      case LockRequest():
        final m = c.member;
        if (m == null) return _refuse(connection, Refused.notJoined, 'Join the session first.');
        _deliver(presence.lock(_epoch, m, message, now, _rules));
      case ChatSend():
        final m = c.member;
        if (m == null) return _refuse(connection, Refused.notJoined, 'Join the session first.');
        _chat(connection, c, m, message, now);
      case PlaySend():
        final m = c.member;
        if (m == null) return _refuse(connection, Refused.notJoined, 'Join the session first.');
        if (!supportsPlay(c.protocol)) return;
        final (capable, unsupported) = _playMembers();
        _sendPlay(connection, play.play(_epoch, m, message, now, capable: capable, unsupported: unsupported));
      case PlayCommandSend():
        final m = c.member;
        if (m == null) return _refuse(connection, Refused.notJoined, 'Join the session first.');
        if (!supportsPlay(c.protocol)) return;
        _sendPlay(connection, play.command(_epoch, m, message, now, playClockUs()));
      case ClockPing():
        final m = c.member;
        if (m == null) return _refuse(connection, Refused.notJoined, 'Join the session first.');
        if (!supportsPlay(c.protocol) || !play.ping(m, now)) return;
        outbox.send(connection, ClockPong(epoch: _epoch, counter: message.counter, at: playClockUs()));
      case BlobQuery():
        final m = c.member;
        if (m == null) return _refuse(connection, Refused.notJoined, 'Join the session first.');
        outbox.send(connection, blobTransfer.query(_epoch, message, store: storage.blobs, declared: tree.blobs[message.hash], mayView: permissions.canView(m)));
      case BlobPut():
        final m = c.member;
        if (m == null) return _refuse(connection, Refused.notJoined, 'Join the session first.');
        final (answer, done) = blobTransfer.put(_epoch, m, message, now,
            store: storage.blobs, declared: tree.blobs[message.hash], mayUpload: permissions.holdsAnywhere(m, Capability.editContent),
            maxBlobBytes: settings.maxBlobBytes);
        outbox.send(connection, answer);
        if (done != null) _fanOut(done, except: m);
      case AgentJoin():
        if (c.member == null) return _refuse(connection, Refused.notJoined, 'Join the session first.');
        await _agentJoin(connection, c, message);
      case AgentLeave():
        if (c.member == null) return _refuse(connection, Refused.notJoined, 'Join the session first.');
        _agentLeave(connection, c.member!, message);
      case UndoRequest():
        if (c.member == null) return _refuse(connection, Refused.notJoined, 'Join the session first.');
        _undo(connection, c.member!, message);
      case BlobGet():
        final m = c.member;
        if (m == null) return _refuse(connection, Refused.notJoined, 'Join the session first.');
        final o = outbox;
        outbox.send(connection, blobTransfer.get(_epoch, m, message, now,
            store: storage.blobs, declared: tree.blobs[message.hash], mayView: permissions.canView(m),
            backlog: o is HostBacklog ? (o as HostBacklog).queuedBytes(connection) : null));
    }
  }

  String get _closedReason => switch (_state) {
        HostState.fenced => Refused.staleHost,
        HostState.ended => Refused.sessionEnded,
        _ => Refused.noSession,
      };

  String get _closedMessage => switch (_state) {
        HostState.fenced => 'This host was replaced by a newer one: reconnect to the session\'s current host.',
        HostState.ended => 'The session has ended.',
        _ => 'There is no such session here.',
      };

  void _refuse(String connection, String reason, String message) {
    outbox.send(connection, Refused(epoch: _epoch, reason: reason, message: message));
    outbox.close(connection, reason);
    final c = _conns.remove(connection);
    if (c?.member != null && _state == HostState.running) {
      _left(c!.member!);
      _sendSessionUpdates();
    }
  }

  // -------------------------------------------------------------------------------------------------------------
  // Admission

  bool _tokenMatches(String member, String? token) {
    final want = _tokens[member];
    if (want == null || token == null) return false;
    return constantTimeEquals(utf8.encode(secretHash(token)), utf8.encode(want));
  }

  /// The live invite for [secret], or null (an expired one is dropped).
  (String, Invite)? _liveInvite(String? secret) {
    if (secret == null) return null;
    final hash = inviteSecretHash(secret);
    final inv = config.invites[hash];
    if (inv == null) return null;
    if ((inv.expiresAt ?? 0) <= _now) {
      config.invites.remove(hash);
      return null;
    }
    return (hash, inv);
  }

  Future<void> _hello(String connection, _Conn c, Hello h) async {
    // A repeated hello (a duplicate on the wire) changes nothing; another member on the same connection is refused.
    if (c.member == h.member || c.pending) return;
    if (c.member != null) return _refuse(connection, Refused.invalid, 'Another member already joined on this connection.');
    final v = versionRefusal(version, h.version);
    if (v != null) return _refuse(connection, v.reason, v.message);
    final m = h.member;
    if (isAgentId(m)) return _refuse(connection, Refused.invalid, 'That id is an AI agent\'s: an agent joins through its owner.');
    final known = _tokens.containsKey(m);
    if (permissions.isKnown(m) && !permissions.canView(m)) return _refuse(connection, Refused.removed, 'You were removed from this session.');
    if (known && !_tokenMatches(m, h.token)) {
      return _refuse(connection, Refused.unauthorized, 'This member id belongs to someone who joined before: join with its token.');
    }
    final others = connectedMembers..remove(m);
    if (others.length >= settings.maxMembers && m != config.owner) {
      return _refuse(connection, Refused.sessionFull, 'The session is full (${settings.maxMembers} members).');
    }
    if (known) return _admit(connection, c, h, null, null);

    // A member the session doesn't know yet.
    final now = _now;
    if (_tokens.length >= settings.maxKnownMembers) _pruneIdle();
    if (_tokens.length >= settings.maxKnownMembers) {
      return _refuse(connection, Refused.sessionFull, 'The session has admitted its most members (${settings.maxKnownMembers}).');
    }
    final joins = _joins[c.limitKey] ??= _Window();
    if (joins.count(now) >= settings.joinsPerMinute) {
      return _refuse(connection, Refused.rateLimited, 'Too many joins from here: wait a minute and try again.');
    }
    if (c.invitesChecked && h.invite != null && h.invite != c.invite) {
      return _refuse(connection, Refused.unauthorized, 'An invite counts only when the host let you in with it: join with the invite.');
    }
    final invite = _liveInvite(c.invitesChecked ? c.invite : h.invite);
    if (invite == null && config.lobby == Lobby.private) {
      final pw = h.password, hash = config.password;
      if (hash == null) return _refuse(connection, Refused.locked, 'This session is private: join with an invite.');
      if (pw == null) return _refuse(connection, Refused.wrongPassword, 'This session is private: it needs its password or an invite.');
      final tries = _tries[c.limitKey] ??= _Window();
      if (tries.count(now) >= settings.passwordTriesPerMinute || _triesAll.count(now) >= settings.passwordTriesPerMinuteGlobal) {
        return _refuse(connection, Refused.rateLimited, 'Too many password tries: wait a minute and try again.');
      }
      if (_checksRunning >= settings.passwordChecksAtOnce && _checkQueue.length >= settings.passwordQueue) {
        return _refuse(connection, Refused.busy, 'The host is busy checking passwords: try again shortly.');
      }
      tries.add(now);
      _triesAll.add(now);
      c.pending = true;
      final ok = await _checkPassword(hash, pw);
      c.pending = false;
      if (!identical(_conns[connection], c) || _state != HostState.running) return;
      if (!ok) return _refuse(connection, Refused.wrongPassword, 'Wrong password.');
      if (_tokens.containsKey(m)) {
        return _refuse(connection, Refused.unauthorized, 'This member id joined meanwhile: join with its token.');
      }
    }
    joins.add(now);
    _admit(connection, c, h, invite?.$2.role ?? settings.defaultRole, invite?.$1);
  }

  // At most passwordChecksAtOnce slow checks run; the rest wait their turn in a bounded queue.
  Future<bool> _checkPassword(PasswordHash hash, String password) async {
    if (_checksRunning >= settings.passwordChecksAtOnce) {
      final turn = Completer<void>();
      _checkQueue.add(turn);
      await turn.future;
    }
    _checksRunning++;
    try {
      return await passwordCheck(hash, password);
    } finally {
      _checksRunning--;
      if (_checkQueue.isNotEmpty) _checkQueue.removeAt(0).complete();
    }
  }

  /// Admits [h] on [connection]: a known member (its token checked) with its grants, or a new one with [role],
  /// a fresh member token and, when [inviteHash] admitted it, one use of that invite.
  void _admit(String connection, _Conn c, Hello h, Role? role, String? inviteHash) {
    final m = h.member;
    String? issued;
    if (role != null) {
      // The member's own proposed token binds the id when it sent one long enough, so a lost welcome can't lock
      // the id out; otherwise the host issues one in the welcome.
      final proposed = h.token;
      final String token;
      if (proposed != null && proposed.length >= minProposedToken) {
        token = proposed;
      } else {
        token = issued = randomSecret(random);
      }
      final without = [for (final g in role.grants) if (g.capability != Capability.renderExport) g];
      final grants = m == config.owner
          ? role.grants
          : switch (settings.memberCopies) {
              MemberCopies.byRole => role.grants,
              MemberCopies.none => without,
              MemberCopies.everyone => [...without, const Grant(Capability.renderExport, rootId)],
            };
      permissions.set(m, grants);
      _tokens[m] = secretHash(token);
      _lastSeen[m] = _now;
      // One record: the member and the invite use it spent, so a torn write can't admit without spending.
      _appendMeta({
        'k': 'member',
        'member': m,
        'grants': [for (final g in grants) g.toJson()],
        'token': _tokens[m],
        'at': _now,
        'invite': ?inviteHash,
      });
      if (inviteHash != null) _useInvite(inviteHash);
      _sync();
    }
    for (final e in _conns.entries.toList()) {
      if (e.key != connection && e.value.member == m) {
        outbox.send(e.key, Refused(epoch: _epoch, reason: Refused.replaced, message: 'You joined from another connection.'));
        outbox.close(e.key, Refused.replaced);
        _conns.remove(e.key);
      }
    }
    c.member = m;
    c.protocol = h.version.protocol;
    _lastSeen[m] = _now;
    final score = h.score.isFinite ? h.score : 0.0;
    _scores[m] = score.clamp(0, settings.maxScore).toDouble();
    outbox.send(connection, Welcome(
        epoch: _epoch, sessionId: config.sessionId, seq: _seq, grants: permissions.grantsOf(m), owner: config.owner,
        token: issued, fence: _fence, lastClientSeq: _lastHandled(m), terms: settings.terms,
        copies: settings.memberCopies.wire, protocol: collabProtocol));
    _catchup(connection, h.lastSeq, h.epoch);
    for (final n in presence.snapshot(_epoch, _now, except: m)) {
      // A 1.0 member never hears of agents: their presence would name members it can't place.
      if (supportsAgents(c.protocol) || agents.ownerOf(n.member) == null) outbox.send(connection, n);
    }
    _agentSnapshot(connection, c);
    if (supportsChat(c.protocol)) {
      final history = chat.snapshot(_epoch);
      if (history != null) outbox.send(connection, history);
    }
    if (supportsPlay(c.protocol) && play.active) outbox.send(connection, PlayNotice(epoch: _epoch, state: play.state(_now)));
    _sendSessionUpdates();
  }

  /// A chat message from [member] (or its agent): anyone admitted may chat, viewers included (owner: every member
  /// of the session); stamped with the member the host admitted and fanned out to every member who speaks 1.2, the
  /// sender too. Kept in memory only: never in the log, a snapshot or the meta records.
  void _chat(String connection, _Conn c, String member, ChatSend m, int now) {
    if (!supportsChat(c.protocol)) return;
    final who = m.as == null ? member : _ownAgent(member, m.as!);
    if (who == null || (who == member && !permissions.canView(member))) {
      outbox.send(connection, ChatRefused(
          epoch: _epoch, counter: m.counter, reason: ChatRefused.permission, message: 'You can\'t chat as that member.'));
      return;
    }
    final name = presence.avatarOf(who)?.name ?? agents[who]?.name;
    // A member's AIs share its rate: they can't multiply it.
    final out = chat.post(_epoch, who, m, now, name: name == null || name.isEmpty ? null : name, rateKey: agents.ownerOf(who) ?? who);
    if (out.refused != null) outbox.send(connection, out.refused!);
    final n = out.notice;
    if (n == null) return;
    for (final e in _conns.entries) {
      if (e.value.member != null && supportsChat(e.value.protocol)) outbox.send(e.key, n);
    }
  }

  void _useInvite(String hash) {
    final inv = config.invites[hash];
    if (inv == null) return;
    inv.usesLeft--;
    if (inv.usesLeft <= 0) config.invites.remove(hash);
  }

  void _pruneInvites() {
    final now = _now;
    config.invites.removeWhere((_, inv) => (inv.expiresAt ?? 0) <= now);
  }

  void _invite(String member, CreateInvite m) {
    final now = _now;
    final w = _invitesMade[member] ??= _Window();
    if (w.count(now) >= settings.invitesPerMinute) return;
    w.add(now);
    if (!permissions.allows(tree, member, Capability.invite, rootId) || !permissions.covers(member, m.role.grants)) return;
    _pruneInvites();
    if (config.invites.length >= settings.maxInvites || config.invites.containsKey(m.secretHash)) return;
    final ttl = min(m.ttlMs ?? settings.inviteTtlMs, settings.inviteTtlMs);
    final inv = Invite(role: m.role, usesLeft: min(m.maxUses, settings.maxInviteUses), expiresAt: now + ttl, createdBy: member);
    config.invites[m.secretHash] = inv;
    _appendMeta({'k': 'invite', 'hash': m.secretHash, 'invite': inv.toJson()});
    _sync();
  }

  /// Registers an invite made by the host's operator rather than a member (the standalone host's `--invite`): the
  /// hash of its secret, the [role] it gives and its lifetime and uses, capped by the settings as a member's are.
  /// Returns false when the invite table is full or the hash is already there.
  bool addInvite(String secretHash, {Role? role, int uses = 1, int? ttlMs}) {
    if (_state != HostState.running) return false;
    _pruneInvites();
    if (config.invites.length >= settings.maxInvites || config.invites.containsKey(secretHash)) return false;
    final ttl = min(ttlMs ?? settings.inviteTtlMs, settings.inviteTtlMs);
    final inv = Invite(role: role ?? settings.defaultRole, usesLeft: min(uses, settings.maxInviteUses), expiresAt: _now + ttl);
    config.invites[secretHash] = inv;
    _appendMeta({'k': 'invite', 'hash': secretHash, 'invite': inv.toJson()});
    _sync();
    return true;
  }

  /// Sets the lobby and its password from the host's operator (the in-app host applies its request over a
  /// recovered session, so what it asks for now wins over what was stored). Logged, so a later recovery has it.
  void setLobby(Lobby lobby, {PasswordHash? password}) {
    if (password != null && password.iterations < PasswordHash.floor) throw ArgumentError('the password hash is too weak');
    config.lobby = lobby;
    config.password = password;
    _appendMeta({'k': 'lobby', 'lobby': lobby.name, 'password': ?password?.encoded});
    _sync();
  }

  /// Revokes every live invite whose secret hash is not in [keep], from the host's operator; returns how many
  /// went. Logged, so a later recovery has it.
  int revokeInvitesExcept(Set<String> keep) {
    final gone = [for (final h in config.invites.keys) if (!keep.contains(h)) h];
    if (gone.isEmpty) return 0;
    config.invites.removeWhere((h, _) => !keep.contains(h));
    _appendMeta({'k': 'revoked', 'hashes': gone});
    _sync();
    return gone.length;
  }

  // -------------------------------------------------------------------------------------------------------------
  // Catch-up

  /// Sends [connection] what follows [fromSeq]: the tail when the latest snapshot covers it, otherwise the
  /// snapshot and the tail. A member from an older epoch that is past where this epoch began gets the snapshot
  /// too, since its later ops may not be this host's.
  void _catchup(String connection, int? fromSeq, int memberEpoch) {
    final crossed = memberEpoch < _epoch && fromSeq != null && fromSeq > _epochStartSeq;
    if (fromSeq != null && !crossed && fromSeq >= _snapshotSeq && fromSeq <= _seq) {
      if (fromSeq == _seq) return;
      outbox.send(connection, Catchup(epoch: _epoch, ops: [for (final o in _tail) if (o.seq! > fromSeq) o]));
      return;
    }
    outbox.send(connection, Catchup(epoch: _epoch, snapshotSeq: _snapshotSeq, snapshot: _snapshotTree, ops: List.of(_tail)));
  }

  // -------------------------------------------------------------------------------------------------------------
  // The op pipeline

  _Seen _seenOf(String member) => _seen[member] ??= _Seen();

  /// The highest clientSeq handled from [member] that the host still dedupes against (0 for none).
  int _lastHandled(String member) {
    var most = 0;
    // A member's agents use op ids from the member's own counter, so they count too.
    for (final id in [member, ...agents.idsOf(member)]) {
      final s = _seen[id];
      if (s != null) most = max(most, s.recent.keys.fold(s.floor, max));
    }
    return most;
  }

  /// Takes [n] of [member]'s op tokens, all or none.
  bool _takeToken(String member, [int n = 1]) {
    final now = _now;
    final b = _buckets[member] ??= _Bucket(settings.opBurst.toDouble(), now);
    return b.take(now, settings.opBurst, settings.opsPerSecond, n);
  }

  void _step(PipelineStep s) {
    final f = faults;
    if (f == null) return;
    try {
      f(s);
    } on SimulatedCrash {
      _state = HostState.failed;
      rethrow;
    }
  }

  static int _valueBytes(Object? v) => v == null ? 0 : utf8Length(jsonEncode(v));

  /// How much [op] would grow the tree, counted as its snapshot JSON (an estimate that never undercounts by more
  /// than a node's fixed overhead, which [HostSettings.worstSnapshotBytes] leaves room for).
  int _bytesDelta(Op op) {
    switch (op) {
      case SetOp():
        final old = tree.node(op.node)?.fields[op.field];
        return (op.value == null ? 0 : op.field.length + 4 + _valueBytes(op.value)) - (old == null ? 0 : op.field.length + 4 + _valueBytes(old));
      case TextOp():
        final old = tree.node(op.node)?.fields[op.field];
        return op.field.length + 4 + _valueBytes(op.value) - (old == null ? 0 : op.field.length + 4 + _valueBytes(old));
      case InsertOp():
        var n = 160 + op.node.length * 2 + op.parent.length + op.list.length + op.key.length + op.kind.length;
        for (final e in op.fields.entries) {
          if (e.value != null) n += e.key.length + 4 + _valueBytes(e.value);
        }
        return n;
      case MoveOp():
        return op.key.length + op.list.length;
      case BlobOp():
        return 256;
      case DeleteOp() || ReviveOp() || AccessOp() || CheckpointOp() || RestoreOp():
        return 0;
    }
  }

  int _measureTree() => utf8Length(jsonEncode(tree.snapshot()));

  /// Orders [msg]'s ops from [member] (or its agents) and returns those accepted. [prepaid]: the caller took the
  /// rate tokens for the whole batch (an undo, all or nothing).
  List<Op> _submit(String connection, String member, Submit msg, {bool prepaid = false}) {
    _step(PipelineStep.received);
    final replies = <HostMessage>[];
    void reject(int cs, String reason, String message, {bool record = true}) {
      replies.add(Reject(epoch: _epoch, clientSeq: cs, reason: reason, message: message));
      if (record) _seenOf(member).record(cs, _Outcome.reject(reason, message), settings.dedupeMemory);
    }

    if (msg.epoch < _epoch) {
      for (final op in msg.ops) {
        reject(op.clientSeq, HostReject.staleEpoch, 'Sent to an older host (epoch ${msg.epoch}); this is epoch $_epoch.', record: false);
      }
      for (final r in replies) {
        outbox.send(connection, r);
      }
      return const [];
    }
    if (msg.ops.length > settings.limits.maxBatchOps) {
      for (final op in msg.ops) {
        reject(op.clientSeq, HostReject.limit, 'Over ${settings.limits.maxBatchOps} ops in one batch.', record: false);
      }
      for (final r in replies) {
        outbox.send(connection, r);
      }
      return const [];
    }
    final accepted = <Op>[];
    final kicked = <String>{};
    var sessionChanged = false;
    final eligibleBefore = _eligibleIds();
    for (final op in msg.ops) {
      if (op.author != member && _ownAgent(member, op.author) == null) {
        reject(op.clientSeq, HostReject.wrongAuthor, 'An op must carry its sender (or one of its agents here) as author.', record: false);
        continue;
      }
      // Each author's op ids are deduped apart (an agent's come from its owner's counter, so they still grow).
      final seen = _seenOf(op.author);
      final had = seen.recent[op.clientSeq];
      if (had != null) {
        replies.add(had.seq != null
            ? Ack(epoch: _epoch, clientSeq: op.clientSeq, seq: had.seq!, key: had.key)
            : Reject(epoch: _epoch, clientSeq: op.clientSeq, reason: had.reason!, message: had.message!));
        continue;
      }
      if (op.clientSeq <= seen.floor) {
        reject(op.clientSeq, HostReject.duplicate, 'Already handled long ago.', record: false);
        continue;
      }
      final size = encodeOpBinary(op).length;
      if (size > settings.limits.maxOpBytes) {
        reject(op.clientSeq, HostReject.limit, 'Over ${settings.limits.maxOpBytes} bytes.');
        continue;
      }
      if (!prepaid && !_takeToken(member)) {
        reject(op.clientSeq, HostReject.rateLimited, 'Too many changes at once: resend shortly.', record: false);
        continue;
      }
      final problem = opProblem(op, settings.limits);
      if (problem != null) {
        reject(op.clientSeq, OpRejected.invalid, problem);
        continue;
      }
      final denied = _permissionProblem(op.author, op);
      if (denied != null) {
        reject(op.clientSeq, HostReject.permission, denied);
        continue;
      }
      if (op is TextOp) {
        final locked = presence.textProblem(op, _now);
        if (locked != null) {
          reject(op.clientSeq, HostReject.locked, locked);
          continue;
        }
      }
      if (op is RestoreOp) {
        reject(op.clientSeq, HostReject.unsupported, 'Restore is not available in sessions yet.');
        continue;
      }
      final delta = _bytesDelta(op);
      if (_treeBytes + delta > settings.maxTreeBytes) {
        reject(op.clientSeq, HostReject.limit, 'The project would pass ${settings.maxTreeBytes} bytes.');
        continue;
      }
      var stamped = op.withHeader(seq: _seq + 1, time: _now);
      String? newKey;
      if (stamped is InsertOp) {
        final k = tree.resolveKey(stamped.parent, stamped.list, stamped.key, member);
        if (k != stamped.key) stamped = stamped.withKey(newKey = k);
      } else if (stamped is MoveOp) {
        final n = tree.node(stamped.node);
        final same = n != null && n.parent == stamped.parent && n.list == stamped.list && n.key == stamped.key;
        final k = same ? stamped.key : tree.resolveKey(stamped.parent, stamped.list, stamped.key, member);
        if (k != stamped.key) {
          stamped = MoveOp(
              node: stamped.node, parent: stamped.parent, list: stamped.list, key: newKey = k, author: stamped.author,
              clientSeq: stamped.clientSeq, baseSeq: stamped.baseSeq, seq: stamped.seq, time: stamped.time);
        }
      }
      final Op? inverse;
      try {
        inverse = tree.apply(stamped);
      } on OpRejected catch (e) {
        reject(op.clientSeq, e.reason, e.message);
        continue;
      }
      _seq++;
      undoLog.record(stamped, inverse, opBytes: size);
      _treeBytes += delta + (newKey == null ? 0 : newKey.length);
      if (stamped is AccessOp) {
        if (_applyAccess(stamped)) kicked.add(stamped.member);
        sessionChanged = true;
      }
      _active.add(member);
      _tail.add(stamped);
      seen.record(op.clientSeq, _Outcome.ack(_seq, newKey), settings.dedupeMemory);
      replies.add(Ack(epoch: _epoch, clientSeq: op.clientSeq, seq: _seq, key: newKey));
      accepted.add(stamped);
    }
    _step(PipelineStep.validated);
    if (accepted.isNotEmpty) {
      for (final op in accepted) {
        _append(_recOp, encodeOpBinary(op));
      }
      // Anyone who left the eligible set (removed, demoted) may hold the migration secret: a new one goes to the
      // remaining successors now and to eligible members when they rejoin.
      if (kicked.isNotEmpty || (sessionChanged && eligibleBefore.difference(_eligibleIds()).isNotEmpty)) _rotateSecret();
      _step(PipelineStep.appended);
      _sync();
      _step(PipelineStep.synced);
    }
    for (final r in replies) {
      outbox.send(connection, r);
    }
    _step(PipelineStep.acked);
    if (accepted.isNotEmpty) {
      for (final e in _conns.entries) {
        if (e.key != connection && e.value.member != null) outbox.send(e.key, Ops(epoch: _epoch, ops: accepted));
      }
      _step(PipelineStep.broadcast);
    }
    for (final e in _conns.entries.toList()) {
      if (kicked.contains(e.value.member)) {
        outbox.send(e.key, Refused(epoch: _epoch, reason: Refused.removed, message: 'You were removed from this session.'));
        outbox.close(e.key, Refused.removed);
        _conns.remove(e.key);
      }
    }
    for (final k in kicked) {
      _left(k);
      blobTransfer.removed(k, storage.blobs);
    }
    if (sessionChanged || kicked.isNotEmpty) _sendSessionUpdates();
    if (_seq - _snapshotSeq >= settings.snapshotEveryOps) _writeSnapshot();
    return accepted;
  }

  /// Applies a confirmed access change; returns whether it removed the member (no `view` left), in which case
  /// the invites that member made are revoked too.
  bool _applyAccess(AccessOp op) {
    permissions.set(op.member, op.grants);
    final owner = agents.ownerOf(op.member);
    if (owner != null) {
      // The host's cap on an agent holds for every agent of its owner: it is kept on this id alone ([capOf]), so
      // a new local id can't get round a cap or a removal. It never kicks a connection (an agent has none).
      for (final id in agents.idsOf(owner)) {
        if (id != op.member) permissions.remove(id);
      }
      for (final r in agents.agentsOf(owner)) {
        _agentCapped(r.id);
      }
      return false;
    }
    _granted.add(op.member);
    if (permissions.canView(op.member)) return false;
    config.invites.removeWhere((_, inv) => inv.createdBy == op.member);
    return true;
  }

  /// Why [member] may not make [op], or null when it may.
  String? _permissionProblem(String member, Op op) {
    for (final (cap, node) in policy.required(op, tree)) {
      if (!_allows(member, cap, node)) {
        return node == null ? 'You need ${cap.wire} here.' : 'You need ${cap.wire} on ${node == rootId ? 'the project' : node}.';
      }
    }
    if (op is AccessOp) {
      if (op.member == config.owner && member != config.owner) return 'Only the owner can change the owner\'s access.';
      if (op.grants.length > settings.maxGrantsPerMember) return 'Over ${settings.maxGrantsPerMember} grants for one member.';
      if (!permissions.coversAt(tree, member, op.grants)) return 'You can give only what you have yourself.';
      // A grant to an id that hasn't joined would go to whoever first says hello with it: grant after they join. An
      // agent the session knows can be capped (its owner gives it grants with its attestation instead).
      if (!_tokens.containsKey(op.member) && agents.ownerOf(op.member) == null) {
        return 'Only members who have joined can be given access: grant it after they join.';
      }
      if (isAgentId(member)) return 'An AI agent can\'t change access.';
    }
    return null;
  }

  // -------------------------------------------------------------------------------------------------------------
  // Blobs

  /// Stores a declared blob a member uploaded: null when stored, or why not. The blob must be declared by a
  /// confirmed `blob` op with the same size.
  String? putBlob(String connection, String hash, Uint8List bytes) {
    final m = _conns[connection]?.member;
    if (m == null || _state != HostState.running) return Refused.notJoined;
    if (!permissions.holdsAnywhere(m, Capability.editContent)) return HostReject.permission;
    final declared = tree.blobs[hash];
    if (declared == null) return 'undeclared';
    if (declared.size != bytes.length) return BlobRefused.hashMismatch;
    if (bytes.length > settings.maxBlobBytes) return BlobRefused.tooLarge;
    try {
      storage.blobs.put(hash, bytes);
    } on BlobRefused catch (e) {
      return e.reason;
    }
    return null;
  }

  /// A stored blob for a member who can see the project, or null.
  Uint8List? getBlob(String connection, String hash) {
    final m = _conns[connection]?.member;
    if (m == null || !permissions.canView(m)) return null;
    return storage.blobs.get(hash);
  }

  // -------------------------------------------------------------------------------------------------------------
  // Successors, epochs and fencing

  bool _eligible(String member) => switch (settings.whoMayHost) {
        HostEligibility.anyone => permissions.canView(member),
        HostEligibility.editors => permissions.holds(member, Capability.editContent, rootId),
        HostEligibility.managers => permissions.holds(member, Capability.manageAccess, rootId),
      };

  Set<String> _eligibleIds() => {for (final m in _tokens.keys) if (m != config.hostMember && _eligible(m)) m};

  void _rotateSecret() {
    config.migrationSecret = randomSecret(random);
    _eligibility = settings.whoMayHost.name;
    _appendMeta({'k': 'secret', 'value': config.migrationSecret, 'whoMayHost': _eligibility});
  }

  /// Forgets ids that were never active: not the owner, not connected, never given access by an access change,
  /// no confirmed op, no AI the host capped or removed, and unseen for [HostSettings.idleIdPruneMs]. Their agent
  /// ids go with them. Returns how many it forgot.
  int _pruneIdle() {
    final now = _now, online = connectedMembers;
    final gone = [
      for (final m in _tokens.keys)
        if (m != config.owner && !online.contains(m) && !_granted.contains(m) && !_active.contains(m) &&
            agents.ownerCap(permissions, m) == null &&
            now - (_lastSeen[m] ?? 0) >= settings.idleIdPruneMs)
          m,
    ];
    if (gone.isEmpty || _state != HostState.running) return 0;
    _forget(gone);
    _appendMeta({'k': 'pruned', 'members': gone});
    _sync();
    return gone.length;
  }

  void _forget(Iterable<String> ids) {
    for (final m in ids) {
      // Its agents go with it (an owner forgotten never acted, so neither did they).
      for (final a in agents.forgetOwner(m)) {
        permissions.remove(a);
        _seen.remove(a);
      }
      _tokens.remove(m);
      permissions.remove(m);
      _lastSeen.remove(m);
      _seen.remove(m);
      _buckets.remove(m);
      _scores.remove(m);
    }
  }

  bool _manages(String member) => member == config.owner || permissions.holds(member, Capability.manageAccess, rootId);

  /// Whether [member] may break another member's lock: the owner or a member who manages access; an agent only
  /// within its owner's grants and the host's cap ([AgentRegistry.allows]), never by its cap alone.
  bool mayBreakLocks(String member) => agents.ownerOf(member) != null
      ? agents.allows(permissions, tree, member, Capability.manageAccess, rootId)
      : _manages(member);

  // Role first, so a self-reported score never lifts a member over the owner or a manager.
  int _tier(String member) => member == config.owner
      ? 3
      : _manages(member)
          ? 2
          : permissions.holds(member, Capability.editContent, rootId)
              ? 1
              : 0;

  /// The ranked successors: connected, eligible members other than the hosting device, by role (the owner, then
  /// managers, then editors), then by capability score (clamped to [HostSettings.maxScore]), then by key id;
  /// empty when migration is off.
  List<Successor> get successors {
    if (!settings.migration) return const [];
    final ms = [for (final m in connectedMembers) if (m != config.hostMember && _eligible(m)) m];
    ms.sort((a, b) {
      final t = _tier(b).compareTo(_tier(a));
      if (t != 0) return t;
      final c = (_scores[b] ?? 0).compareTo(_scores[a] ?? 0);
      return c != 0 ? c : a.compareTo(b);
    });
    return [for (final m in ms) Successor(m, _scores[m] ?? 0)];
  }

  /// What [member] would continue from as a successor: the lobby's secrets (the password hash and the invites)
  /// only for the owner or a member who manages access.
  SessionState stateFor(String member) => SessionState(
      config: _manages(member) ? config : config.withoutLobbySecrets(),
      grants: permissions.all,
      tokens: Map.of(_tokens),
      agents: agents.owners,
      epoch: _epoch,
      seq: _seq);

  void _sendSessionUpdates() {
    final list = successors;
    final names = {for (final s in list) s.member};
    for (final e in _conns.entries) {
      final m = e.value.member;
      if (m == null) continue;
      outbox.send(e.key, SessionUpdate(epoch: _epoch, successors: list, state: names.contains(m) ? stateFor(m) : null));
    }
  }

  void _fenceNotice(String connection, FenceNotice n) {
    if (n.epoch <= _epoch || _state == HostState.purged) return;
    final want = fenceProof(config.migrationSecret, config.sessionId, n.epoch);
    if (!constantTimeEquals(utf8.encode(n.proof), utf8.encode(want))) {
      return _refuse(connection, Refused.invalid, 'That is not a proof of a newer host.');
    }
    if (_state == HostState.fenced) return;
    _state = HostState.fenced;
    try {
      _appendMeta({'k': 'fenced', 'epoch': n.epoch});
      _sync();
    } on Object {
      // A failed log leaves the host failed; it accepts nothing either way.
    }
    for (final id in _conns.keys.toList()) {
      outbox.send(id, Refused(epoch: _epoch, reason: Refused.staleHost, message: _closedMessage));
      outbox.close(id, Refused.staleHost);
    }
    _conns.clear();
    chat.clear();
    play.clear();
  }

  // -------------------------------------------------------------------------------------------------------------
  // Time, the session's end and the cache

  /// Housekeeping, called now and then: a snapshot after [HostSettings.snapshotEveryMs] with ops since the last
  /// one, pruning of expired invites and rate-limit windows, and the purge of a cache left idle or ended past
  /// the resume window. Returns whether it purged.
  bool tick() {
    final now = _now;
    if (_state == HostState.running && _seq > _snapshotSeq && now - _lastSnapshotAt >= settings.snapshotEveryMs) {
      _writeSnapshot();
    }
    _pruneInvites();
    if (_state == HostState.running) {
      _pruneIdle();
      for (final n in presence.expire(_epoch, now)) {
        _fanOut(n, except: n.member);
      }
      _deliver(presence.flushAll(_epoch, now, _rules));
      chat.expire(now);
      _sendPlay(null, play.expire(_epoch, now));
      blobTransfer.sweep(now);
    }
    for (final m in [_tries, _joins, _resumes, _invitesMade, _agentAsks]) {
      m.removeWhere((_, w) => w.count(now) == 0);
    }
    if (expired) {
      purge();
      return true;
    }
    return false;
  }

  /// Rate-limit windows held now (for tests of their pruning).
  int get windowCount => _tries.length + _joins.length + _resumes.length + _invitesMade.length;

  /// Whether the cache has outlived the resume window: ended, or with nobody connected, for that long.
  bool get expired {
    if (_state == HostState.purged || _state == HostState.failed) return false;
    final since = _state == HostState.ended ? (_endedAt ?? _lastActive) : _lastActive;
    return (_state == HostState.ended || _conns.isEmpty) && _now - since >= settings.resumeWindowMs;
  }

  /// Ends the session: a final snapshot, everyone disconnected, the cache kept for the resume window.
  void end() {
    if (_state != HostState.running) return;
    _endedAt = _now;
    _appendMeta({'k': 'ended', 'at': _endedAt});
    _sync();
    _state = HostState.ended;
    presence.clear();
    chat.clear();
    play.clear();
    agents.clear();
    blobTransfer.clear();
    _writeSnapshot();
    for (final id in _conns.keys.toList()) {
      outbox.send(id, Refused(epoch: _epoch, reason: Refused.sessionEnded, message: 'The session has ended.'));
      outbox.close(id, Refused.sessionEnded);
    }
    _conns.clear();
  }

  /// Disconnects every connection of [member] (the server's admin removing it for a while) with [Refused.kicked].
  /// Its access is unchanged: whether it may come back is the transport's call. Returns how many connections closed.
  int disconnectMember(String member, {String message = 'The host removed you from the session for a while.'}) {
    final ids = [for (final e in _conns.entries) if (e.value.member == member) e.key];
    for (final id in ids) {
      outbox.send(id, Refused(epoch: _epoch, reason: Refused.kicked, message: message));
      outbox.close(id, Refused.kicked);
      _conns.remove(id);
    }
    if (ids.isNotEmpty && _state == HostState.running) {
      _left(member);
      _sendSessionUpdates();
    }
    return ids.length;
  }

  /// Opens an ended session again within its resume window.
  void reopen() {
    if (_state != HostState.ended) throw StateError('the session has not ended');
    _endedAt = null;
    _state = HostState.running;
    _appendMeta({'k': 'reopened'});
    _sync();
    _lastActive = _now;
  }

  /// Deletes the session's cache (its snapshot, log and blobs) and closes every connection.
  void purge() {
    for (final id in _conns.keys.toList()) {
      outbox.send(id, Refused(epoch: _epoch, reason: Refused.noSession, message: 'The session is over.'));
      outbox.close(id, Refused.noSession);
    }
    _conns.clear();
    storage.purge();
    presence.clear();
    chat.clear();
    play.clear();
    blobTransfer.clear();
    _state = HostState.purged;
  }

  // -------------------------------------------------------------------------------------------------------------
  // Storage

  void _append(int type, List<int> body) {
    _lsn++;
    final rec = Uint8List(9 + body.length);
    rec[0] = type;
    ByteData.sublistView(rec).setUint64(1, _lsn, Endian.little);
    rec.setRange(9, rec.length, body);
    try {
      storage.wal.append(rec);
    } on Object {
      _state = HostState.failed;
      rethrow;
    }
  }

  void _appendMeta(Map<String, Object?> meta) => _append(_recMeta, utf8.encode(jsonEncode(meta)));

  void _sync() {
    try {
      storage.wal.sync();
    } on Object {
      _state = HostState.failed;
      rethrow;
    }
  }

  void _writeSnapshot() {
    final treeSnap = jsonDecode(jsonEncode(tree.snapshot())) as Map<String, Object?>;
    final snap = {
      'v': _snapshotFormat,
      'config': config.toJson(),
      'epoch': _epoch,
      'epochStartSeq': _epochStartSeq,
      if (_fence != null) 'fence': _fence,
      'seq': _seq,
      'lsn': _lsn,
      'state': _state.name,
      if (_endedAt != null) 'endedAt': _endedAt,
      'grants': {for (final e in permissions.all.entries) e.key: [for (final g in e.value) g.toJson()]},
      'tokens': _tokens,
      'lastSeen': _lastSeen,
      'active': _active.toList(),
      'granted': _granted.toList(),
      'whoMayHost': _eligibility,
      'agents': agents.owners,
      'seen': {
        for (final e in _seen.entries)
          e.key: {'floor': e.value.floor, 'recent': {for (final r in e.value.recent.entries) '${r.key}': r.value.toJson()}},
      },
      'tree': treeSnap,
    };
    try {
      storage.snapshots.write(Uint8List.fromList(utf8.encode(jsonEncode(snap))));
    } on Object {
      _state = HostState.failed;
      rethrow;
    }
    _step(PipelineStep.snapshotWritten);
    _snapshotSeq = _seq;
    _snapshotLsn = _lsn;
    _snapshotTree = treeSnap;
    _treeBytes = _measureTree();
    _tail.clear();
    _lastSnapshotAt = _now;
    try {
      storage.wal.reset();
    } on Object {
      _state = HostState.failed;
      rethrow;
    }
    _step(PipelineStep.walReset);
  }

  void _loadSnapshot(Map s) {
    try {
      final treeSnap = s['tree'];
      tree = CollabTree.fromSnapshot(schema, treeSnap, opLimits: settings.limits);
      _snapshotTree = jsonDecode(jsonEncode(treeSnap)) as Map<String, Object?>;
      _treeBytes = _measureTree();
      _epoch = s['epoch'] as int;
      _epochStartSeq = s['epochStartSeq'] as int;
      _fence = s['fence'] as String?;
      _seq = _snapshotSeq = s['seq'] as int;
      _lsn = _snapshotLsn = s['lsn'] as int;
      _state = HostState.values.byName(s['state'] as String);
      _endedAt = s['endedAt'] as int?;
      final grants = grantsFromJson(s['grants'] as Map);
      if (grants.length > 2 * settings.maxKnownMembers) throw const FormatException('too many members');
      for (final e in grants.entries) {
        permissions.set(e.key, e.value);
      }
      for (final e in (s['tokens'] as Map).entries) {
        _tokens[e.key as String] = e.value as String;
      }
      for (final e in (s['lastSeen'] as Map).entries) {
        _lastSeen[e.key as String] = e.value as int;
      }
      _active.addAll((s['active'] as List).cast<String>());
      _granted.addAll((s['granted'] as List).cast<String>());
      _eligibility = s['whoMayHost'] as String;
      for (final e in ((s['agents'] as Map?) ?? const {}).entries) {
        agents.remember(e.key as String, e.value as String);
      }
      for (final e in (s['seen'] as Map).entries) {
        final v = e.value as Map;
        final seen = _seenOf(e.key as String)..floor = v['floor'] as int;
        for (final r in (v['recent'] as Map).entries) {
          seen.record(int.parse(r.key as String), _Outcome.fromJson(r.value as Map), settings.dedupeMemory);
        }
      }
    } on Object catch (e) {
      throw StateError('the stored snapshot is malformed: $e');
    }
    _lastSnapshotAt = _now;
  }

  void _replay(Uint8List r) {
    if (r.length < 9) throw StateError('a log record is too short');
    final lsn = ByteData.sublistView(r).getUint64(1, Endian.little);
    if (lsn <= _snapshotLsn) return;
    _lsn = lsn;
    final body = Uint8List.sublistView(r, 9);
    switch (r[0]) {
      case _recOp:
        final op = decodeOpBinary(body, settings.limits);
        if (op.seq != _seq + 1) throw StateError('the log skips from seq $_seq to ${op.seq}');
        final delta = _bytesDelta(op);
        undoLog.record(op, tree.apply(op));
        _treeBytes += delta;
        _seq = op.seq!;
        if (op is AccessOp) _applyAccess(op);
        _active.add(op.author);
        _tail.add(op);
        _seenOf(op.author).record(op.clientSeq, _Outcome.ack(op.seq!, _keyOf(op)), settings.dedupeMemory);
      case _recMeta:
        final m = jsonDecode(utf8.decode(body)) as Map;
        switch (m['k']) {
          case 'member':
            final id = m['member'] as String;
            permissions.set(id, [for (final g in m['grants'] as List) grantFromJson(g)]);
            _tokens[id] = m['token'] as String;
            _lastSeen[id] = m['at'] as int;
            if (m['invite'] != null) _useInvite(m['invite'] as String);
          case 'invite':
            config.invites[m['hash'] as String] = Invite.fromJson(m['invite']);
          case 'lobby':
            config.lobby = Lobby.values.byName(m['lobby'] as String);
            final pw = m['password'];
            config.password = pw == null ? null : PasswordHash.parse(pw as String);
            if (pw != null && config.password == null) throw StateError('a logged lobby password is malformed or too weak');
          case 'revoked':
            for (final h in m['hashes'] as List) {
              config.invites.remove(h);
            }
          case 'secret':
            config.migrationSecret = m['value'] as String;
            _eligibility = m['whoMayHost'] as String;
          case 'pruned':
            _forget((m['members'] as List).cast<String>());
          case 'fenced':
            _state = HostState.fenced;
          case 'ended':
            _state = HostState.ended;
            _endedAt = m['at'] as int;
          case 'reopened':
            _state = HostState.running;
            _endedAt = null;
          case 'agent':
            agents.remember(m['agent'] as String, m['owner'] as String);
        }
      default:
        throw StateError('an unknown log record ${r[0]}');
    }
  }
}
