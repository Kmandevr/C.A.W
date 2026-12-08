// The host's side of AI agents as members and of undo by author (protocol 1.1): an owner registers an agent with
// its signed attestation, the agent acts through its owner's connection within its owner's grants (and the host's
// cap), its presence and notices reach only 1.1 members, and an undo request turns chosen ops of one author into
// their inverses when the sender may undo them and nothing later depends on them.
part of 'host_core.dart';

/// The most agent joins and undo requests one member may send a minute (**[Assumption]** this package's number).
const int agentAsksPerMinute = 60;

extension _HostAgents on HostCore {
  /// Whether [member] may send another agent join or undo request now (one window for both).
  bool _mayAsk(String member) {
    final now = _now;
    final w = _agentAsks[member] ??= _Window();
    if (w.count(now) >= agentAsksPerMinute) return false;
    w.add(now);
    return true;
  }

  /// [agent] when it is one of [member]'s registered agents, else null.
  String? _ownAgent(String member, String agent) => agents[agent]?.owner == member ? agent : null;

  void _agentAnswer(String connection, AgentAttestation a, {required bool accepted, String? reason, String? message}) {
    final s = _seen[a.agent];
    outbox.send(connection, AgentAnswer(
        epoch: _epoch, localId: a.localId, agent: a.agent, accepted: accepted,
        grants: accepted ? agents.effectiveGrants(permissions, tree, a.agent) : const [],
        lastClientSeq: s == null ? 0 : s.recent.keys.fold(s.floor, max), reason: reason, message: message));
  }

  AgentNotice _notice(AgentRecord r, {bool gone = false}) =>
      AgentNotice(epoch: _epoch, attestation: r.attestation, grants: gone ? const [] : agents.effectiveGrants(permissions, tree, r.id), gone: gone);

  Future<void> _agentJoin(String connection, _Conn c, AgentJoin m) async {
    final member = c.member!;
    final a = m.attestation;
    if (!supportsAgents(c.protocol)) {
      return _agentAnswer(connection, a, accepted: false, reason: AgentAnswer.unsupported, message: 'Join with protocol 1.1 or later to bring an AI.');
    }
    if (!_mayAsk(member)) {
      return _agentAnswer(connection, a, accepted: false, reason: AgentAnswer.tooMany, message: 'Too many requests: wait a minute and try again.');
    }
    final problem = await a.problem(session: config.sessionId, member: member);
    if (!identical(_conns[connection], c) || _state != HostState.running) return;
    if (problem != null) return _agentAnswer(connection, a, accepted: false, reason: AgentAnswer.invalid, message: problem);
    final id = a.agent;
    final had = agents.ownerOf(id);
    if (had != null && had != member) return _agentAnswer(connection, a, accepted: false, reason: AgentAnswer.taken, message: 'That agent id is taken.');
    if (permissions.isKnown(id) && !permissions.canView(id)) {
      return _agentAnswer(connection, a, accepted: false, reason: AgentAnswer.removed, message: 'The host removed this AI from the session.');
    }
    final mine = agents.agentsOf(member).where((r) => r.id != id).length;
    if (mine >= maxAgentsPerOwner || (agents[id] == null && agents.records.length >= maxAgentsPerSession)) {
      return _agentAnswer(connection, a, accepted: false, reason: AgentAnswer.tooMany,
          message: 'At most $maxAgentsPerOwner AIs per member and $maxAgentsPerSession per session.');
    }
    final grants = a.grants;
    if (grants != null && (grants.length > settings.maxGrantsPerMember || !permissions.coversAt(tree, member, grants))) {
      return _agentAnswer(connection, a, accepted: false, reason: AgentAnswer.invalid, message: 'You can give your AI only what you have yourself.');
    }
    if (had == null) {
      agents.remember(id, member);
      _appendMeta({'k': 'agent', 'agent': id, 'owner': member});
      _sync();
    }
    final r = AgentRecord(a);
    agents.put(r);
    _agentAnswer(connection, a, accepted: true);
    _fanOut(_notice(r));
  }

  void _agentLeave(String connection, String member, AgentLeave m) {
    final r = agents[agentIdOf(member, m.localId)];
    if (r == null || r.owner != member) return;
    _agentGone(r);
    _agentAnswer(connection, r.attestation, accepted: false, reason: AgentAnswer.left, message: 'The AI left the session.');
  }

  void _agentGone(AgentRecord r) {
    agents.remove(r.id);
    final n = presence.leave(_epoch, r.id, _now);
    if (n != null) _fanOut(n);
    _fanOut(_notice(r, gone: true));
  }

  /// [owner] left: its agents leave with it (its client registers them again when it is back).
  void _agentsOffline(String owner) {
    for (final r in agents.agentsOf(owner)) {
      _agentGone(r);
    }
  }

  /// An `access` op set the host's cap on [agent]: without `view` it is removed, else everyone hears its grants.
  void _agentCapped(String agent) {
    final r = agents[agent];
    if (r == null) return;
    if (!permissions.canView(agent)) {
      _agentGone(r);
      for (final e in _conns.entries) {
        if (e.value.member == r.owner) {
          _agentAnswer(e.key, r.attestation, accepted: false, reason: AgentAnswer.removed, message: 'The host removed this AI from the session.');
        }
      }
      return;
    }
    _fanOut(_notice(r));
  }

  /// The agents here, for a member that just joined (1.1 and later only).
  void _agentSnapshot(String connection, _Conn c) {
    if (!supportsAgents(c.protocol)) return;
    for (final r in agents.records) {
      outbox.send(connection, _notice(r));
    }
  }

  // -------------------------------------------------------------------------------------------------------------
  // Undo by author

  void _undo(String connection, String member, UndoRequest m) {
    void answer({required bool done, List<int> seqs = const [], String? reason, String? message}) =>
        outbox.send(connection, UndoAnswer(epoch: _epoch, clientSeq: m.clientSeq, done: done, seqs: seqs, reason: reason, message: message));

    final actor = m.as == null ? member : _ownAgent(member, m.as!);
    if (actor == null) return answer(done: false, reason: UndoAnswer.invalid, message: 'That AI is not yours here.');
    // A repeated request (a lost answer) is answered from what the host did then.
    final seen = _seenOf(actor);
    if (m.clientSeq <= seen.floor) return answer(done: false, reason: UndoAnswer.invalid, message: 'Already handled long ago.');
    final first = seen.recent[m.clientSeq];
    if (first != null) {
      final outs = [for (var i = 0; i < m.seqs.length; i++) seen.recent[m.clientSeq + i]];
      final done = outs.every((o) => o?.seq != null);
      return answer(done: done, seqs: [for (final o in outs) if (o?.seq != null) o!.seq!],
          reason: done ? null : UndoAnswer.refused, message: done ? null : (first.message ?? 'Not all of it was taken.'));
    }
    if (!_mayAsk(member)) return answer(done: false, reason: UndoAnswer.invalid, message: 'Too many undo requests: wait a minute and try again.');
    final target = m.author;
    final mayUndo = target == actor || (m.as == null && (agents.ownerOf(target) == member || _manages(member)));
    if (!mayUndo) {
      return answer(done: false, reason: UndoAnswer.notAllowed,
          message: 'Only its author, the owner of an AI, the session\'s owner or a member who manages access can undo that.');
    }
    final plan = undoLog.plan(target, m.seqs, tree);
    if (plan.problem != null) return answer(done: false, reason: UndoAnswer.conflict, message: plan.problem);
    final ops = [
      for (var i = 0; i < plan.inverses.length; i++)
        plan.inverses[i].withHeader(author: actor, clientSeq: m.clientSeq + i, baseSeq: _seq),
    ];
    // All or nothing: each inverse must be the sender's to make and apply in turn before any goes in.
    final trial = CollabTree.fromSnapshot(schema, jsonDecode(jsonEncode(tree.snapshot())), opLimits: settings.limits);
    for (final op in ops) {
      final denied = _permissionProblem(actor, op);
      if (denied != null) return answer(done: false, reason: UndoAnswer.refused, message: denied);
      try {
        trial.apply(op);
      } on OpRejected catch (e) {
        return answer(done: false, reason: UndoAnswer.conflict, message: e.message);
      }
    }
    final accepted = _submit(connection, member, Submit(epoch: m.epoch, ops: ops));
    // The sender made none of these itself: it hears of them as confirmed ops, as everyone else does.
    if (accepted.isNotEmpty && _conns.containsKey(connection)) outbox.send(connection, Ops(epoch: _epoch, ops: accepted));
    if (accepted.length == ops.length) return answer(done: true, seqs: [for (final o in accepted) o.seq!]);
    answer(done: false, seqs: [for (final o in accepted) o.seq!], reason: UndoAnswer.refused,
        message: 'Only ${accepted.length} of ${ops.length} inverses were taken.');
  }
}
