// A member's AI agents in a session (protocol 1.1): each brought in through this member's connection with an
// attestation its device key signs, registered again after every reconnect, with its own presence; the session's
// agents as everyone sees them (each attestation checked against its owner's key); and undo by author requests.
import 'dart:async';

import '../host/agents.dart';
import '../host/author_undo.dart' show maxUndoSeqs;
import '../host/messages.dart';
import '../net/device_key.dart';
import '../ops.dart';
import '../presence.dart';
import 'sync_client.dart';

/// Where one of this member's agents stands with the host.
enum AgentStatus {
  /// Not sent yet (not joined, or waiting for the host's answer).
  waiting,

  /// In the session.
  joined,

  /// The host is a 1.0 host: it knows nothing of agents, so nothing is sent.
  unsupported,

  /// The host refused it, or took it out ([LocalAgent.reason]).
  refused,
}

/// One of this member's agents.
class LocalAgent {
  LocalAgent._(this.localId, this.name, this.grants, this.id);

  /// The connector identity's id, and the agent's id in every session of this member ([agentIdOf]).
  final String localId, id;
  String name;

  /// The most it may do, as its owner set it (null: as much as the owner).
  List<Grant>? grants;
  AgentStatus status = AgentStatus.waiting;

  /// What it may do now, as the host last said (its owner's grants, narrowed and capped).
  List<Grant> effective = const [];
  String? reason, message;

  /// Its own presence (selection, knobs), sent as its own member's.
  final presence = PresenceSender();
}

/// An agent in the session as this member sees it.
class SessionAgent {
  SessionAgent(this.attestation, this.grants);
  final AgentAttestation attestation;
  List<Grant> grants;

  /// Whether its owner's signature checked (null: being checked). One that fails is never shown.
  bool? verified;

  String get id => attestation.agent;
  String get owner => attestation.owner;
  String get name => attestation.name;
}

/// What came of an undo request.
class UndoOutcome {
  const UndoOutcome({required this.done, this.seqs = const [], this.reason, this.message});
  final bool done;

  /// The seqs the inverses were confirmed as.
  final List<int> seqs;
  final String? reason, message;
}

/// "Claude (Kim's AI)": how an agent is named wherever members are listed.
String agentLabel(String name, String ownerName) => '$name ($ownerName\'s AI)';

/// One member's agents and the session's, over its [SyncClient]. The app calls [joined] from the client's
/// `onJoined`, [receive] with each side message, and [tick] now and then (presence).
class AgentMembers {
  AgentMembers({required this.client, required this.key}) {
    if (key.memberId != client.member) throw ArgumentError('the device key is not this member\'s');
  }

  final SyncClient client;
  final DeviceKey key;

  final _mine = <String, LocalAgent>{};
  final _roster = <String, SessionAgent>{};
  final _undos = <int, ({UndoRequest request, Completer<UndoOutcome> done})>{};

  /// Called after anything here changed.
  void Function()? onChange;

  /// This member's agents, by local id.
  Map<String, LocalAgent> get mine => Map.unmodifiable(_mine);

  /// The session's agents whose attestation checked (this member's included), by agent id.
  Map<String, SessionAgent> get roster => {for (final e in _roster.entries) if (e.value.verified == true) e.key: e.value};

  /// The owner of agent [id], when it is one here.
  String? ownerOf(String id) => roster[id]?.owner;

  /// The session id of this member's agent [localId] ([agentIdOf]).
  String idOf(String localId) => agentIdOf(client.member, localId);

  /// Brings agent [localId] named [name] into the session (or updates its name and grants), as far as [grants]
  /// (null: as far as this member). Its ops may then be made with `client.edit(op, as: agent.id)`.
  Future<LocalAgent> bring(String localId, String name, {List<Grant>? grants}) async {
    if (!isValidAgentLocalId(localId)) throw ArgumentError.value(localId, 'localId');
    final a = _mine[localId] ??= LocalAgent._(localId, cleanAvatarName(name), grants, idOf(localId));
    a
      ..name = cleanAvatarName(name)
      ..grants = grants
      ..presence.setAvatar(a.name);
    if (a.name.isEmpty) throw ArgumentError.value(name, 'name', 'Empty once cleaned');
    client.addAgent(a.id);
    await _send(a);
    return a;
  }

  /// Takes agent [localId] out of the session; its ops stay, with its id as their author.
  void leave(String localId) {
    final a = _mine.remove(localId);
    if (a == null) return;
    client.removeAgent(a.id);
    client.sendSide((epoch) => AgentLeave(epoch: epoch, localId: localId));
    _roster.remove(a.id);
    onChange?.call();
  }

  Future<void> _send(LocalAgent a) async {
    final session = client.sessionId;
    if (!client.joined || session == null) {
      a.status = AgentStatus.waiting;
      onChange?.call();
      return;
    }
    if (!client.hostSupportsAgents) {
      a
        ..status = AgentStatus.unsupported
        ..reason = AgentAnswer.unsupported
        ..message = 'The session\'s host runs an older C.A.W that can\'t take AI members: its edits are not sent.';
      onChange?.call();
      return;
    }
    final att = await AgentAttestation.sign(key, sessionId: session, localId: a.localId, name: a.name, grants: a.grants);
    a.status = AgentStatus.waiting;
    client.sendSide((epoch) => AgentJoin(epoch: epoch, attestation: att));
    onChange?.call();
  }

  /// The client was welcomed (first join or a reconnect): every agent registers again, and unanswered undo requests
  /// go again under their op ids (the host answers a repeat from what it did).
  Future<void> joined() async {
    _roster.clear();
    for (final a in _mine.values) {
      await _send(a);
    }
    for (final u in _undos.values) {
      client.sendSide((epoch) => UndoRequest(epoch: epoch, author: u.request.author, seqs: u.request.seqs, clientSeq: u.request.clientSeq, as: u.request.as));
    }
  }

  /// A side message from the host: agent notices and answers, and undo answers.
  void receive(HostMessage m) {
    switch (m) {
      case AgentAnswer():
        final a = _mine[m.localId];
        if (a == null || a.id != m.agent) return;
        a
          ..status = m.accepted ? AgentStatus.joined : AgentStatus.refused
          ..effective = m.grants
          ..reason = m.reason
          ..message = m.message;
        if (!m.accepted && m.reason != AgentAnswer.left) client.removeAgent(a.id);
        onChange?.call();
      case AgentNotice():
        if (m.gone) {
          if (_roster.remove(m.agent) != null) onChange?.call();
          return;
        }
        final had = _roster[m.agent];
        if (had != null && _same(had.attestation, m.attestation)) {
          had.grants = m.grants;
          final mine = _mine[m.attestation.localId];
          if (mine != null && mine.id == m.agent) mine.effective = m.grants;
          onChange?.call();
          return;
        }
        final s = _roster[m.agent] = SessionAgent(m.attestation, m.grants);
        unawaited(_verify(s));
      case UndoAnswer():
        final u = _undos.remove(m.clientSeq);
        u?.done.complete(UndoOutcome(done: m.done, seqs: m.seqs, reason: m.reason, message: m.message));
      default:
    }
  }

  static bool _same(AgentAttestation a, AgentAttestation b) =>
      a.owner == b.owner && a.localId == b.localId && a.name == b.name && a.sessionId == b.sessionId;

  Future<void> _verify(SessionAgent s) async {
    final session = client.sessionId;
    final problem = session == null ? 'no session' : await s.attestation.problem(session: session, member: s.owner);
    if (!identical(_roster[s.id], s)) return;
    s.verified = problem == null;
    if (problem != null) _roster.remove(s.id);
    onChange?.call();
  }

  /// Sends what each of this member's agents' presence holds (call it now and then; it coalesces as a member's does).
  void tick() {
    if (!client.joined || !client.hostSupportsAgents) return;
    for (final a in _mine.values) {
      if (a.status != AgentStatus.joined) continue;
      final p = a.presence.next(client.epoch);
      if (p == null) continue;
      client.sendSide((epoch) => PresenceSend(
          epoch: epoch, counter: p.counter, avatar: p.avatar, selection: p.selection, setsRecording: p.setsRecording,
          recording: p.recording, knobs: p.knobs, as: a.id));
    }
  }

  /// Undoes confirmed ops [seqs] by [author]: as this member, or as its agent [asAgent] (which may undo only its
  /// own). The host refuses it when this member may not undo that author's ops (only its own, its agents', or
  /// anyone's as the session's owner or a member who manages access) or a later change depends on one of them.
  /// All of it goes in or none; at most [maxUndoSeqs] changes at once.
  Future<UndoOutcome> undo({required String author, required List<int> seqs, String? asAgent}) {
    if (seqs.isEmpty) return Future.value(const UndoOutcome(done: false, reason: UndoAnswer.invalid, message: 'Nothing to undo.'));
    if (seqs.length > maxUndoSeqs) {
      return Future.value(const UndoOutcome(done: false, reason: UndoAnswer.invalid, message: 'At most $maxUndoSeqs changes in one undo.'));
    }
    if (!client.joined) return Future.value(const UndoOutcome(done: false, reason: UndoAnswer.invalid, message: 'Not connected to the session.'));
    if (!client.hostSupportsAgents) {
      return Future.value(const UndoOutcome(
          done: false, reason: AgentAnswer.unsupported, message: 'The session\'s host runs an older C.A.W without undo by author.'));
    }
    if (asAgent != null && !client.agents.contains(asAgent)) throw ArgumentError.value(asAgent, 'asAgent');
    final cs = client.reserveClientSeqs(seqs.length);
    final done = Completer<UndoOutcome>();
    final req = UndoRequest(epoch: client.epoch, author: author, seqs: List.unmodifiable(seqs), clientSeq: cs, as: asAgent);
    _undos[cs] = (request: req, done: done);
    client.sendSide((epoch) => UndoRequest(epoch: epoch, author: author, seqs: req.seqs, clientSeq: cs, as: asAgent));
    return done.future;
  }

  /// Gives up every unanswered undo request (the session ended).
  void close() {
    for (final u in _undos.values) {
      u.done.complete(const UndoOutcome(done: false, reason: UndoAnswer.invalid, message: 'The session ended.'));
    }
    _undos.clear();
    _roster.clear();
  }
}
