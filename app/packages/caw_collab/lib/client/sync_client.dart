// The member-side sync engine: local ops applied at once over the last host-confirmed state (the shadow), a
// persisted queue of unconfirmed changes and drafts, per-change statuses, one submit in flight, resume and resend
// after a disconnect, and host messages checked as untrusted input.
import 'dart:collection';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import '../codec.dart';
import '../diagnostics.dart';
import '../fractional_key.dart';
import '../ids.dart';
import '../limits.dart';
import '../ops.dart';
import '../schema.dart';
import '../tree.dart';
import '../values.dart';
import '../host/host_core.dart' show HostReject, minProposedToken;
import '../host/agents.dart' show isAgentId, maxAgentsPerOwner;
import '../host/messages.dart';
import '../host/settings.dart' show MemberCopies;
import '../host/versions.dart';
import 'changes.dart';
import 'client_store.dart';

export 'changes.dart';

/// The member's end of one connection to the host: one implementation per transport.
abstract interface class ClientTransport {
  void send(ClientMessage message);

  /// Ends the connection from this side; the client has already forgotten it.
  void close();
}

class _Entry {
  _Entry(this.id, this.op, this.status, this.clientSeq);
  final int id;
  Op op;
  ChangeStatus status;
  int? clientSeq;
  int? seq;
  String? reason, message;

  /// The host has handled this op id (its welcome said so) but its answer hasn't come: the op is already in the
  /// confirmed state or was refused, so the view leaves it out until the answer settles it.
  bool handled = false;

  /// The op's size as JSON, counted against [ClientSettings.maxLocalBytes].
  late int bytes = jsonEncode(op.toJson()).length;

  Change get change => Change(id: id, status: status, op: op, clientSeq: clientSeq, seq: seq, reason: reason, message: message);
}

const _queueFormat = 1;
const _shadowFormat = 1;

/// One member's sync engine for one session. It does nothing on its own: the app calls [connect] with a
/// transport, hands it what arrives ([receive], [receiveText], [closed]), calls [tick] now and then, and makes
/// changes with [edit].
///
/// State: [confirmed] is the tree as the host confirmed it up to [confirmedSeq], applied strictly in seq order
/// (ops that arrive early wait in a bounded buffer); [view] is that tree with every local change not yet in it
/// applied on top, in the order they were made. A local change that no longer applies over newer confirmed state
/// is left out of [view] until the host answers it.
///
/// Delivery: a change is written to the [ClientStore] before it is sent. One submit is in flight at a time, so
/// the host orders a member's ops as they were made; an unanswered submit is sent again after
/// [ClientSettings.resendAfterMs], and after a reconnect every change the host hasn't answered is sent again under
/// its old op id (member, clientSeq), which the host dedupes. The member's own ops are recognised by that id in
/// the confirmed stream too, so a lost ack costs nothing.
///
/// Untrusted input: a host message that fails to decode, breaks the protocol (an op without a seq, a malformed
/// key) or carries a snapshot that fails its checks is dropped whole and counted in [malformed]; a confirmed op
/// that doesn't apply to [confirmed] means the shadow can no longer follow the host, so the engine drops the
/// connection and asks for a whole snapshot at the next [connect].
class SyncClient {
  SyncClient._({
    required this.schema,
    required this.member,
    required this.store,
    required this.version,
    required this.settings,
    required this.clock,
    required this.token,
    this.password,
    this.invite,
    this.score = 0,
  }) {
    final p = settings.problem;
    if (p != null) throw ArgumentError('client settings: $p');
  }

  /// A new member over an empty [store]. [token] is the member token (the owner's, given when the session was
  /// made); when null, one of 128 random bits is made and proposed at the first hello.
  static SyncClient create({
    required Schema schema,
    required String member,
    required ClientStore store,
    required VersionInfo version,
    String? token,
    String? password,
    String? invite,
    double score = 0,
    ClientSettings settings = const ClientSettings(),
    int Function()? clock,
    Random? random,
  }) {
    if (!AuthorIds.isValid(member)) throw ArgumentError.value(member, 'member', 'Not an author id');
    if (store.hasQueue) throw StateError('the store already holds a member (readable or not): restore it or clear it');
    final r = random ?? Random.secure();
    final t = token ?? List.generate(32, (_) => r.nextInt(16).toRadixString(16)).join();
    if (t.length < minProposedToken || t.length > 256) throw ArgumentError('the token must be $minProposedToken to 256 characters');
    final c = SyncClient._(
        schema: schema, member: member, store: store, version: version, settings: settings, clock: clock ?? _wallClock,
        token: t, password: password, invite: invite, score: score);
    c._persistQueue();
    return c;
  }

  /// The member kept in [store], or null when it holds none. Throws [CollabDecodeError] when the stored records
  /// are unreadable or inconsistent.
  static SyncClient? restore({
    required Schema schema,
    required ClientStore store,
    required VersionInfo version,
    String? password,
    String? invite,
    double score = 0,
    ClientSettings settings = const ClientSettings(),
    int Function()? clock,
  }) {
    final q = store.readQueue();
    if (q == null) {
      // A damaged queue is not an empty one: starting fresh would forget drafts and unanswered changes.
      if (store.hasQueue) throw const CollabDecodeError('the stored queue is damaged');
      return null;
    }
    final limits = settings.limits;
    final v = _decodeRecord(q, limits, 0);
    if (v['v'] != _queueFormat) throw const CollabDecodeError('not a client queue');
    final member = _field<String>(v, 'member');
    final token = _field<String>(v, 'token');
    if (!AuthorIds.isValid(member) || token.length < minProposedToken || token.length > 256) throw const CollabDecodeError('the member is malformed');
    final c = SyncClient._(
        schema: schema, member: member, store: store, version: version, settings: settings, clock: clock ?? _wallClock,
        token: token, password: password, invite: invite, score: score);
    c.sessionId = _optField<String>(v, 'sessionId');
    c._epoch = _count(v, 'epoch');
    c._nextCs = _count(v, 'nextClientSeq');
    c._nextId = _count(v, 'nextId');
    if (c._nextCs < 1 || c._nextId < 1) throw const CollabDecodeError('a counter is under 1');
    final ag = _optField<List>(v, 'agents') ?? const [];
    if (ag.length > maxAgentsPerOwner) throw const CollabDecodeError('too many agents');
    for (final a in ag) {
      if (a is! String || !isAgentId(a)) throw const CollabDecodeError('an agent id is malformed');
      c._agents.add(a);
    }
    final entries = _field<List>(v, 'entries');
    if (entries.length > settings.maxLocalChanges) throw const CollabDecodeError('too many changes');
    for (final e in entries) {
      if (e is! Map) throw const CollabDecodeError('a change is malformed');
      final id = _count(e, 'id');
      final status = switch (e['status']) { 'pending' => ChangeStatus.pending, 'draft' => ChangeStatus.draft, _ => null };
      final op = opFromJson(e['op'], limits);
      if (status == null || id >= c._nextId || c._local.containsKey(id) || !c._mine(op.author) || op.seq != null) {
        throw const CollabDecodeError('a change is malformed');
      }
      final pending = status == ChangeStatus.pending;
      if (pending && (op.clientSeq < 1 || op.clientSeq >= c._nextCs || c._byCs.containsKey(op.clientSeq))) {
        throw const CollabDecodeError('a change has a bad op id');
      }
      final entry = _Entry(id, op, status, pending ? op.clientSeq : null)
        ..reason = _optField<String>(e, 'reason')
        ..message = _optField<String>(e, 'message');
      c._local[id] = entry;
      c._localBytes += entry.bytes;
      if (pending) c._byCs[op.clientSeq] = id;
      if (!pending) c._drafts++;
    }
    final s = store.readShadow();
    if (s != null) {
      final sv = _decodeRecord(s, limits, 8);
      if (sv['v'] != _shadowFormat) throw const CollabDecodeError('not a client shadow');
      final sid = sv['sessionId'];
      // A shadow from another member or session (or written before the welcome named the session) is not used:
      // the next join asks for a whole snapshot.
      if (sv['member'] == member && sid != null && sid == c.sessionId) {
        c._shadow = CollabTree.fromSnapshot(schema, sv['snapshot'], opLimits: limits);
        c._applied = _count(sv, 'seq');
        c._shadowEpoch = _count(sv, 'epoch');
      }
    }
    return c;
  }

  static int _wallClock() => DateTime.now().millisecondsSinceEpoch;

  static Map _decodeRecord(Uint8List bytes, CollabLimits limits, int extraDepth) {
    final Object? v;
    try {
      v = parseJsonLimited(utf8.decode(bytes), maxChars: bytes.length, maxDepth: limits.maxDepth + 8 + extraDepth);
    } on FormatException catch (e) {
      throw CollabDecodeError('not UTF-8: ${e.message}');
    }
    if (v is! Map) throw const CollabDecodeError('a record is not an object');
    return v;
  }

  static T _field<T>(Map m, String k) {
    final v = m[k];
    if (v is! T) throw CollabDecodeError('$k is missing or malformed');
    return v;
  }

  static T? _optField<T>(Map m, String k) {
    final v = m[k];
    if (v != null && v is! T) throw CollabDecodeError('$k is malformed');
    return v as T?;
  }

  static int _count(Map m, String k) {
    final v = _field<int>(m, k);
    if (v < 0) throw CollabDecodeError('$k is negative');
    return v;
  }

  final Schema schema;
  final String member;
  final ClientStore store;
  final VersionInfo version;
  final ClientSettings settings;
  final int Function() clock;
  String? password, invite;
  double score;

  /// The member token, sent in every hello.
  String token;

  /// The session this member joined (from the first welcome), kept with the queue.
  String? sessionId;

  /// The project owner's member id, as the latest welcome named it.
  String? owner;

  /// The session's contribution terms word and which members get the copy grant, as the latest welcome named them
  /// (null from an older host): the host's own say, which the invite's unsigned word is checked against.
  String? terms;
  MemberCopies? copies;

  /// The member's grants: from the latest welcome, then from confirmed `access` ops naming it.
  List<Grant> grants = const [];

  /// The newest host's proof of its epoch, from its welcome.
  String? fence;

  /// The host's protocol, from its welcome (null: a 1.0 host, which knows nothing of agents or undo by author).
  ProtocolVersion? hostProtocol;

  /// Whether the host takes agent members and undo requests ([supportsAgents]).
  bool get hostSupportsAgents => supportsAgents(hostProtocol);

  /// Whether the host relays text chat ([supportsChat]).
  bool get hostSupportsChat => supportsChat(hostProtocol);

  /// Whether the host holds play together and answers clock pings ([supportsPlay]).
  bool get hostSupportsPlay => supportsPlay(hostProtocol);

  /// Who would host next, from the latest session update.
  List<Successor> successors = const [];

  /// The latest refusal the host sent (why the connection ended), or null.
  Refused? lastRefusal;

  /// Where counts and fixed-list codes (never names or content) go for anonymous telemetry; null: nowhere.
  CollabDiagnostics? diagnostics;
  bool _everJoined = false;

  /// Host messages dropped as malformed, and why the latest was.
  int malformed = 0;
  String? lastProblem;

  /// Called whenever a change moves on (made, sent again as a draft, confirmed, rejected, discarded).
  void Function(Change change)? onChange;

  /// Called with each presence, chat and blob message from the host (for a PresenceView, a BlobFetcher, a BlobUploader).
  void Function(HostMessage message)? onSideMessage;

  /// Called after each welcome, when presence and blob transfers may (re)start.
  void Function()? onJoined;

  /// Called when the confirmed state moves on: confirmed ops applied (anyone's), or a snapshot taken.
  void Function()? onConfirmed;

  /// Sends a presence or blob message built for the current epoch; false when not joined.
  bool sendSide(ClientMessage Function(int epoch) build) {
    final t = _transport;
    if (t == null || !_joined) return false;
    t.send(build(_epoch));
    return true;
  }

  CollabTree? _shadow;
  int _applied = 0, _shadowEpoch = 0, _epoch = 0;
  bool _acceptSnapshot = false, _fullResync = false, _gap = false;
  final _buffer = SplayTreeMap<int, Op>();
  final _local = <int, _Entry>{};
  final _byCs = <int, int>{};
  int _drafts = 0, _localBytes = 0;
  final _history = ListQueue<Change>();
  int _nextCs = 1, _nextId = 1;
  ClientTransport? _transport;

  /// The connection [connect] replaced, open until the new one is welcomed or ends.
  ClientTransport? _retiring;

  /// The connection gone back to after a move failed ([_revert]): a `replaced` refusal on it means the host had
  /// already moved the member, a lost connection rather than the end of the session.
  ClientTransport? _reverted;

  /// A move from a joined connection to another is under way ([connect]).
  bool _moving = false;

  void _retire() {
    final r = _retiring;
    _retiring = null;
    r?.close();
  }
  bool _joined = false;
  int _connectedAt = 0, _sentAt = 0, _lastResume = 0, _opsSinceShadow = 0;
  final _inFlight = <int>{};
  bool _backoff = false;
  CollabTree? _view;
  final _agents = <String>{};
  final _recent = ListQueue<(int, String)>();

  /// How many confirmed ops [recentBy] remembers (seq and author only).
  static const recentMemory = 2048;

  // -------------------------------------------------------------------------------------------------------------
  // State

  /// Whether a confirmed state is here (from the host or the store).
  bool get hasState => _shadow != null;

  /// The tree as the host confirmed it, up to [confirmedSeq]. Read it; never apply ops to it.
  CollabTree get confirmed => _shadow ?? (throw StateError('no confirmed state yet'));
  int get confirmedSeq => _applied;

  /// The host epoch this member last knew.
  int get epoch => _epoch;

  /// [confirmed] with every local change not yet in it applied on top. Read it; never apply ops to it.
  CollabTree get view => _ensureView();

  /// Whether a connection is open, and whether the host welcomed this member on it.
  bool get connected => _transport != null;
  bool get joined => _joined;

  /// Whether [transport] is this client's current connection.
  bool usesTransport(ClientTransport transport) => identical(_transport, transport);

  /// The drafts and unconfirmed changes, in the order they were made.
  List<Change> get changes => [for (final e in _local.values) e.change];
  List<Change> get drafts => [for (final e in _local.values) if (e.status == ChangeStatus.draft) e.change];

  /// Changes the host has not answered yet.
  int get pendingCount => _byCs.length;

  /// The latest settled changes, oldest first (at most [ClientSettings.historySize]).
  List<Change> get history => List.unmodifiable(_history);

  /// Change [id] as it stands, or null when it is neither local nor in [history].
  Change? change(int id) {
    final e = _local[id];
    if (e != null) return e.change;
    for (final c in _history) {
      if (c.id == id) return c;
    }
    return null;
  }

  // -------------------------------------------------------------------------------------------------------------
  // Agents (protocol 1.1)

  bool _mine(String author) => author == member || _agents.contains(author);

  /// The agent ids this member may author ops as ([edit]'s `as`): its own agents (client/agents.dart).
  Set<String> get agents => Set.unmodifiable(_agents);

  /// Lets [edit] author ops as agent [agent]; its op ids come from this member's own counter.
  void addAgent(String agent) {
    if (!isAgentId(agent)) throw ArgumentError.value(agent, 'agent');
    if (_agents.add(agent)) _persistQueue();
  }

  /// Takes [agent] off; changes it made that are still waiting stay as they are.
  void removeAgent(String agent) {
    if (_agents.remove(agent)) _persistQueue();
  }

  /// Keeps [count] op ids for ops the host will make on this member's behalf (an undo's inverses); returns the
  /// first. They are never used for a change of this device's own.
  int reserveClientSeqs(int count) {
    if (count < 1) throw ArgumentError.value(count, 'count');
    final first = _nextCs;
    _nextCs += count;
    _persistQueue();
    return first;
  }

  /// The seqs of [author]'s confirmed ops this member has seen recently (at most [recentMemory] in all), oldest
  /// first: what an undo by author can name.
  List<int> recentBy(String author) => [for (final (s, a) in _recent) if (a == author) s];

  /// Whether nothing is left to do: every change answered and in [confirmed], no draft, nothing waiting.
  bool get settled => _local.isEmpty && _buffer.isEmpty && _inFlight.isEmpty && !_gap;

  // -------------------------------------------------------------------------------------------------------------
  // Local changes

  /// Makes a change: [op] (its header is replaced by this member's) is checked, applied to [view] and queued, and
  /// sent when the member is joined. It becomes a draft while other drafts wait, or while not joined with
  /// [ClientSettings.holdOfflineEdits] (moving to another connection does not count: [connect]). Throws [OpRejected] when it doesn't apply to [view] or is malformed or over
  /// a limit (nothing changes), [ClientFull] when the queue is full, and [StateError] before any state is here.
  Change edit(Op op, {String? as}) {
    if (!hasState) throw StateError('no state yet: join the session first');
    if (as != null && !_agents.contains(as)) throw ArgumentError.value(as, 'as', 'Not an agent of this member');
    if (_local.length >= settings.maxLocalChanges) throw ClientFull('${settings.maxLocalChanges} changes are waiting');
    final draft = _drafts > 0 || (!_joined && !_moving && settings.holdOfflineEdits);
    final stamped = op.withHeader(author: as ?? member, clientSeq: draft ? 0 : _nextCs, baseSeq: _applied);
    if (stamped.seq != null || stamped.time != null) throw const OpRejected(OpRejected.invalid, 'a local op carries no seq or time');
    final problem = opProblem(stamped, settings.limits);
    if (problem != null) throw OpRejected(OpRejected.invalid, problem);
    final bytes = jsonEncode(stamped.toJson()).length;
    if (bytes > settings.limits.maxOpBytes || encodeOpBinary(stamped).length > settings.limits.maxOpBytes) {
      throw OpRejected(OpRejected.limit, 'over ${settings.limits.maxOpBytes} bytes');
    }
    if (_localBytes + bytes > settings.maxLocalBytes) throw ClientFull('${settings.maxLocalBytes} bytes of changes are waiting');
    _ensureView().apply(stamped);
    final e = _Entry(_nextId++, stamped, draft ? ChangeStatus.draft : ChangeStatus.pending, draft ? null : _nextCs++)..bytes = bytes;
    _local[e.id] = e;
    _localBytes += bytes;
    if (draft) {
      _drafts++;
    } else {
      _byCs[e.clientSeq!] = e.id;
    }
    _persistQueue();
    _notify(e);
    _pump();
    return e.change;
  }

  /// Sends every draft, in the order they were made, under new op ids.
  List<Change> publishDrafts() {
    final out = <Change>[];
    for (final e in _local.values) {
      if (e.status != ChangeStatus.draft) continue;
      final cs = _nextCs++;
      e
        ..op = e.op.withHeader(clientSeq: cs, baseSeq: _applied)
        ..status = ChangeStatus.pending
        ..clientSeq = cs
        ..reason = null
        ..message = null;
      _byCs[cs] = e.id;
      out.add(e.change);
    }
    if (out.isEmpty) return out;
    _drafts = 0;
    _persistQueue();
    for (final c in out) {
      onChange?.call(c);
    }
    _pump();
    return out;
  }

  /// Drops every draft (or only draft [id]) from the queue and the view; each becomes rejected as
  /// [Change.discarded].
  void discardDrafts([int? id]) {
    final gone = [for (final e in _local.values) if (e.status == ChangeStatus.draft && (id == null || e.id == id)) e];
    if (gone.isEmpty) return;
    for (final e in gone) {
      _local.remove(e.id);
      _localBytes -= e.bytes;
      _drafts--;
      e
        ..status = ChangeStatus.rejected
        ..reason = Change.discarded
        ..message = 'Discarded on this device.';
    }
    _view = null;
    _persistQueue();
    for (final e in gone) {
      _record(e);
      _notify(e);
    }
  }

  /// Writes the confirmed state to the store now (it is also written every [ClientSettings.shadowEveryOps] ops).
  void checkpoint() {
    if (hasState) _persistShadow();
  }

  // -------------------------------------------------------------------------------------------------------------
  // Connection

  /// Starts a connection over [transport] (dropping any other) with a hello that asks to resume after
  /// [confirmedSeq], or for a whole snapshot when no usable state is here. The connection it replaces is closed
  /// once the new one is welcomed (make before break: the host moves the member to the new connection when the
  /// hello reaches it, so it never sees the member leave); whatever still arrives on it is ignored.
  void connect(ClientTransport transport) {
    final old = _transport;
    _retire();
    if (old != null && !identical(old, transport)) _retiring = old;
    // Moving from a live, joined connection is not going offline: edits made until the welcome stay pending.
    _moving = _retiring != null && _joined;
    _transport = transport;
    _joined = false;
    _inFlight.clear();
    _connectedAt = _lastResume = clock();
    final resume = hasState && !_fullResync;
    _acceptSnapshot = !resume;
    transport.send(Hello(
        epoch: _epoch, member: member, version: version, password: password, invite: invite, token: token,
        lastSeq: resume ? _applied : null, score: score));
  }

  /// Ends the connection from this side.
  void disconnect() {
    final t = _transport;
    if (t == null) return;
    _closed();
    t.close();
  }

  /// The transport lost [transport] (or the host ended it).
  void closed(ClientTransport transport, String reason) {
    if (identical(transport, _retiring)) {
      _retiring = null; // the old connection ended during a move: nothing to go back to
      return;
    }
    if (identical(transport, _transport)) {
      if (_revert()) return;
      _closed();
      notifyDiagnostics(diagnostics, (d) => d.dropped(reason == 'the host went quiet' ? CollabCodes.idle : CollabCodes.lost));
    }
  }

  /// A move whose new connection ended (or got no welcome) goes back to the connection it replaced, still joined at
  /// the host unless the new hello reached it (the host then closes the old one, which ends as any drop): what the
  /// old one carried meanwhile was ignored, so the client asks for it again, and unacked ops go again (deduplicated
  /// by clientSeq). False when there is nothing to go back to.
  bool _revert() {
    final back = _retiring;
    if (back == null || !_moving || _joined) return false;
    _retiring = null;
    _moving = false;
    _reverted = back;
    _transport = back;
    _joined = true;
    _inFlight.clear();
    _connectedAt = clock();
    resync();
    _pump();
    return true;
  }

  void _closed() {
    _retire();
    _moving = false;
    _transport = null;
    _joined = false;
    _inFlight.clear();
  }

  /// Housekeeping, called now and then (every second suits): sends an unanswered submit again, asks for what a
  /// gap (or a quiet spell) may hide, drops a connection that never got its welcome or its state, and sends
  /// what waits.
  void tick() {
    final now = clock();
    _backoff = false;
    final t = _transport;
    if (t == null) return;
    if (_moving && !_joined && now - _connectedAt >= settings.joinTimeoutMs) {
      // The move's new connection got no welcome in time: back to the old one.
      if (_revert()) {
        t.close();
        return;
      }
    }
    if ((!_joined || !hasState || _fullResync) && now - _connectedAt >= settings.joinTimeoutMs) {
      // No welcome (lost, or refused without word), or no state to resume from: a fresh connection asks again.
      if (!hasState) _fullResync = true;
      notifyDiagnostics(diagnostics, (d) => d.syncFailed(CollabCodes.joinTimeout));
      disconnect();
      return;
    }
    if (!_joined) return;
    if (_inFlight.isNotEmpty && now - _sentAt >= settings.resendAfterMs) {
      final ops = [for (final cs in _inFlight) if (_local[_byCs[cs]] case final e?) e.op];
      _inFlight.removeWhere((cs) => !_byCs.containsKey(cs));
      if (ops.isNotEmpty) {
        t.send(Submit(epoch: _epoch, ops: ops));
        _sentAt = now;
      }
    }
    final waited = now - _lastResume;
    if (((_gap || _buffer.isNotEmpty) && waited >= settings.resendAfterMs) || waited >= settings.syncEveryMs) resync();
    _pump();
  }

  /// Asks the host now for everything after [confirmedSeq].
  void resync() {
    final t = _transport;
    if (t == null || !_joined || !hasState) return;
    _lastResume = clock();
    _gap = false;
    t.send(Resume(epoch: _epoch, fromSeq: _applied));
  }

  void _send(ClientMessage m) => _transport?.send(m);

  /// Sends the next batch when joined, nothing is in flight and the host hasn't asked to slow down.
  void _pump() {
    if (!_joined || _transport == null || _inFlight.isNotEmpty || _backoff) return;
    final ops = <Op>[];
    var chars = 0;
    for (final e in _local.values) {
      if (e.status != ChangeStatus.pending || e.seq != null) continue;
      if (ops.length >= settings.maxBatchOps || (ops.isNotEmpty && chars + e.bytes > settings.limits.maxOpBytes)) break;
      ops.add(e.op);
      chars += e.bytes + 1;
    }
    if (ops.isEmpty) return;
    _inFlight.addAll([for (final o in ops) o.clientSeq]);
    _sentAt = clock();
    _send(Submit(epoch: _epoch, ops: ops));
  }

  // -------------------------------------------------------------------------------------------------------------
  // Host messages

  /// A host message arrived as untrusted text.
  void receiveText(String text, [ClientTransport? via]) {
    if (via != null && !identical(via, _transport)) return;
    final HostMessage m;
    try {
      m = decodeHostMessage(text, limits: settings.limits, maxChars: settings.maxHostMessageChars);
    } on CollabDecodeError catch (e) {
      _malformed(e.message);
      return;
    }
    receive(m, via);
  }

  /// A host message arrived (on [via], when given: messages from an old connection are ignored).
  void receive(HostMessage m, [ClientTransport? via]) {
    if (_transport == null || (via != null && !identical(via, _transport))) return;
    try {
      _handle(m);
    } on CollabDecodeError catch (e) {
      _malformed(e.message);
    } on OpRejected catch (e) {
      _malformed(e.message);
    }
  }

  void _malformed(String why, {String code = CollabCodes.malformed}) {
    malformed++;
    lastProblem = why;
    notifyDiagnostics(diagnostics, (d) => d.syncFailed(code));
  }

  void _handle(HostMessage m) {
    if (m is Refused) {
      if (!(m.reason == Refused.replaced && identical(_transport, _reverted))) lastRefusal = m;
      _joined = false;
      return;
    }
    if (m.epoch < _epoch) return;
    switch (m) {
      case Welcome():
        final was = _joined;
        _welcome(m);
        if (!was && _joined) onJoined?.call();
      case Catchup():
        _catchup(m);
      case Ops():
        _checkConfirmed(m.ops);
        _takeConfirmed(m.ops);
        _drain();
      case Ack():
        _ack(m);
      case Reject():
        _reject(m);
      case SessionUpdate():
        successors = m.successors;
      case Refused():
        break;
      case PresenceNotice() || LockAnswer() || BlobStatus() || BlobData() || BlobError() || AgentNotice() || AgentAnswer() || UndoAnswer() ||
          ChatNotice() || ChatRefused() || PlayNotice() || PlayCommandNotice() || PlayRefused() || ClockPong():
        if (_joined) onSideMessage?.call(m);
    }
    if (m.epoch > _epoch) _epoch = m.epoch;
    if (_inFlight.isEmpty) _pump();
  }

  void _welcome(Welcome m) {
    _retire();
    _moving = false;
    _reverted = null;
    if (_joined) return;
    final t = m.token;
    if (t != null && (t.length < minProposedToken || t.length > 256)) throw const CollabDecodeError('the issued token is malformed');
    if (sessionId != null && m.sessionId != sessionId) {
      lastProblem = 'the host serves another session (${m.sessionId})';
      disconnect();
      return;
    }
    sessionId = m.sessionId;
    owner = m.owner;
    terms = m.terms;
    copies = MemberCopies.byWire(m.copies);
    if (t != null) token = t;
    fence = m.fence ?? fence;
    grants = m.grants;
    hostProtocol = m.protocol;
    _joined = true;
    notifyDiagnostics(diagnostics, (d) => _everJoined ? d.reconnected() : d.sessionJoined());
    _everJoined = true;
    _backoff = false;
    _epoch = max(_epoch, m.epoch);
    // A host behind this state, or a newer host, sends a snapshot that replaces it even when it is older.
    if (hasState && (_applied > m.seq || m.epoch > _shadowEpoch)) _acceptSnapshot = true;
    final last = m.lastClientSeq;
    if (last != null) {
      if (last >= _nextCs) {
        // This member's counter is behind the host's: its store was lost or is older than what the host has from
        // this member (a reinstall, a restored backup, another device with the same token). Every op id up to
        // [last] may name another op at the host, so the unanswered changes become drafts for the person to check,
        // and new op ids start above it.
        _burnIds(last);
      } else {
        for (final e in _local.values) {
          final cs = e.clientSeq;
          e.handled = e.status == ChangeStatus.pending && e.seq == null && cs != null && cs <= last;
        }
        _view = null;
      }
    }
    _persistQueue();
  }

  /// Moves op ids past [last]: every unanswered change whose id is at or below it becomes a draft.
  void _burnIds(int last) {
    _nextCs = max(_nextCs, last + 1);
    for (final e in _local.values) {
      final cs = e.clientSeq;
      if (e.status != ChangeStatus.pending || e.seq != null || cs == null || cs > last) continue;
      _byCs.remove(cs);
      _inFlight.remove(cs);
      e
        ..status = ChangeStatus.draft
        ..clientSeq = null
        ..handled = false
        ..reason = Change.storeBehind
        ..message = 'This device\'s saved changes are older than what the host has from you: check them and publish again.';
      _drafts++;
      _notify(e);
    }
    _view = null;
  }

  void _catchup(Catchup m) {
    _checkConfirmed(m.ops);
    final snap = m.snapshot;
    if (snap != null) {
      final s = m.snapshotSeq;
      if (s == null) throw const CollabDecodeError('a snapshot without its seq');
      if (!hasState || s > _applied || _acceptSnapshot) {
        final tree = CollabTree.fromSnapshot(schema, snap, opLimits: settings.limits);
        _shadow = tree;
        _applied = s;
        _shadowEpoch = m.epoch;
        _fullResync = false;
        _buffer.removeWhere((k, _) => k <= s);
        _view = null;
        _acceptSnapshot = false;
        _takeConfirmed(m.ops);
        _drain();
        _sweep();
        _persistShadow();
        onConfirmed?.call();
        return;
      }
    } else if (!hasState) {
      return;
    }
    _acceptSnapshot = false;
    _takeConfirmed(m.ops);
    _drain();
  }

  void _checkConfirmed(List<Op> ops) {
    for (final o in ops) {
      final s = o.seq;
      if (s == null || s < 1) throw const CollabDecodeError('a confirmed op without a seq');
    }
  }

  void _takeConfirmed(List<Op> ops) {
    for (final o in ops) {
      final s = o.seq!;
      if (s <= _applied) continue;
      if (_buffer.length >= settings.maxBuffered && !_buffer.containsKey(s)) {
        _gap = true;
        continue;
      }
      _buffer[s] = o;
    }
  }

  /// Applies buffered confirmed ops while the next seq is here.
  void _drain() {
    final shadow = _shadow;
    if (shadow == null) return;
    var any = false;
    // With nothing local the view is the shadow: confirmed ops go to both instead of a rebuild.
    var incremental = _local.isEmpty && _view != null;
    for (var op = _buffer.remove(_applied + 1); op != null; op = _buffer.remove(_applied + 1)) {
      try {
        shadow.apply(op);
      } on OpRejected catch (e) {
        // The host and this replica disagree: start over from a whole snapshot.
        _malformed('confirmed op ${op.seq} does not apply: ${e.message}', code: CollabCodes.diverged);
        _fullResync = true;
        _buffer.clear();
        _view = null;
        disconnect();
        return;
      }
      _applied++;
      _opsSinceShadow++;
      any = true;
      if (incremental) {
        try {
          _view!.apply(op);
        } on OpRejected {
          incremental = false;
        }
      }
      if (op is AccessOp && op.member == member) grants = op.grants;
      _recent.add((op.seq!, op.author));
      if (_recent.length > recentMemory) _recent.removeFirst();
      if (_mine(op.author)) {
        final id = _byCs[op.clientSeq];
        final e = id == null ? null : _local[id];
        if (e != null && _sameChange(e.op, op)) {
          _byCs.remove(op.clientSeq);
          _inFlight.remove(op.clientSeq);
          e
            ..status = ChangeStatus.confirmed
            ..seq = op.seq
            ..op = op;
          _notify(e);
        } else if (e != null || op.clientSeq >= _nextCs) {
          // The host ordered another op under one of this member's op ids: the ids were reused.
          _burnIds(max(op.clientSeq, _nextCs - 1));
          _persistQueue();
        }
      }
    }
    _buffer.removeWhere((k, _) => k <= _applied);
    if (!any) return;
    if (!incremental) _view = null;
    _sweep();
    if (_opsSinceShadow >= settings.shadowEveryOps) _persistShadow();
    onConfirmed?.call();
  }

  /// Drops the changes the confirmed state now holds.
  void _sweep() {
    final done = [for (final e in _local.values) if (e.seq != null && e.seq! <= _applied) e];
    if (done.isEmpty) return;
    for (final e in done) {
      _local.remove(e.id);
      _localBytes -= e.bytes;
      _record(e);
    }
    _view = null;
  }

  /// Whether confirmed [b] is local [a] as the host ordered it (only an insert's or move's key may differ).
  static bool _sameChange(Op a, Op b) {
    if (a.type != b.type) return false;
    Map<String, Object?> body(Op o) => {...o.bodyJson()}..remove(o is InsertOp || o is MoveOp ? 'key' : '');
    return canonicalJson(body(a)) == canonicalJson(body(b));
  }

  void _ack(Ack m) {
    final key = m.key;
    if (m.seq < 1) throw const CollabDecodeError('an ack without a seq');
    if (key != null && !FractionalKeys.isValid(key, maxLength: settings.limits.maxKeyLength)) {
      throw const CollabDecodeError('an ack with a malformed key');
    }
    final id = _byCs[m.clientSeq];
    final e = id == null ? null : _local[id];
    if (e == null) return;
    var op = e.op.withHeader(seq: m.seq);
    if (key != null && op is InsertOp) op = op.withKey(key);
    if (key != null && op is MoveOp) {
      op = MoveOp(node: op.node, parent: op.parent, list: op.list, key: key, author: op.author, clientSeq: op.clientSeq, baseSeq: op.baseSeq, seq: op.seq);
    }
    _byCs.remove(m.clientSeq);
    _inFlight.remove(m.clientSeq);
    e
      ..status = ChangeStatus.confirmed
      ..seq = m.seq
      ..op = op;
    _takeConfirmed([op]);
    _persistQueue();
    _notify(e);
    _drain();
    if (e.seq! <= _applied && _local.remove(e.id) != null) {
      // Already in the confirmed state (a snapshot covered it).
      _localBytes -= e.bytes;
      _view = null;
      _record(e);
    }
  }

  void _reject(Reject m) {
    final id = _byCs[m.clientSeq];
    final e = id == null ? null : _local[id];
    if (e == null) return;
    _inFlight.remove(m.clientSeq);
    switch (m.reason) {
      case HostReject.rateLimited:
        // Not recorded by the host: sent again once the host has had time to refill.
        _backoff = true;
        return;
      case HostReject.staleEpoch:
        return;
    }
    _byCs.remove(m.clientSeq);
    e
      ..reason = m.reason
      ..message = m.message;
    if (m.reason == HostReject.duplicate) {
      // The host settled this op id so long ago it no longer knows how; the confirmed state holds whatever it did.
      e.status = ChangeStatus.unknown;
      _local.remove(e.id);
      _localBytes -= e.bytes;
      _record(e);
    } else if (m.reason == HostReject.permission && settings.draftOnPermission) {
      e
        ..status = ChangeStatus.draft
        ..clientSeq = null;
      _drafts++;
    } else {
      e.status = ChangeStatus.rejected;
      _local.remove(e.id);
      _localBytes -= e.bytes;
      _record(e);
    }
    _view = null;
    _persistQueue();
    _notify(e);
  }

  // -------------------------------------------------------------------------------------------------------------
  // Views, history, persistence

  CollabTree _ensureView() {
    final v = _view;
    if (v != null) return v;
    final shadow = confirmed;
    final out = CollabTree.fromSnapshot(schema, jsonDecode(jsonEncode(shadow.snapshot())), opLimits: settings.limits);
    for (final e in _local.values) {
      if ((e.seq != null && e.seq! <= _applied) || e.handled) continue;
      try {
        out.apply(e.op);
      } on OpRejected {
        // It no longer fits the newer confirmed state; the host's answer settles it.
      }
    }
    return _view = out;
  }

  void _notify(_Entry e) => onChange?.call(e.change);

  void _record(_Entry e) {
    if (settings.historySize == 0) return;
    _history.add(e.change);
    while (_history.length > settings.historySize) {
      _history.removeFirst();
    }
  }

  void _persistQueue() {
    store.writeQueue(utf8.encode(jsonEncode({
      'v': _queueFormat,
      'member': member,
      'token': token,
      'sessionId': sessionId,
      'epoch': _epoch,
      'nextClientSeq': _nextCs,
      'nextId': _nextId,
      if (_agents.isNotEmpty) 'agents': _agents.toList(),
      'entries': [
        for (final e in _local.values)
          if (e.status == ChangeStatus.draft || (e.status == ChangeStatus.pending && e.seq == null))
            {
              'id': e.id,
              'status': e.status.name,
              'reason': ?e.reason,
              'message': ?e.message,
              'op': e.op.toJson(),
            },
      ],
    })));
  }

  void _persistShadow() {
    store.writeShadow(utf8.encode(jsonEncode({
      'v': _shadowFormat,
      'member': member,
      'sessionId': sessionId,
      'seq': _applied,
      'epoch': _shadowEpoch,
      'snapshot': confirmed.snapshot(),
    })));
    _opsSinceShadow = 0;
  }
}
