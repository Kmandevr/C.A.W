// The host's side of AI agents as members and of undo by author (protocol 1.1): an owner registers an agent with
// its signed attestation, the agent acts through its owner's connection within its owner's grants (and the host's
// cap, which holds for every agent of that owner), its presence and notices reach only 1.1 members, and an undo
// request turns chosen ops of one author into their inverses when the sender may undo them and nothing later depends
// on them: all of them go in, or none (checked on the tree, then rolled back, before any is ordered).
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
    if ((had != null && had != member) || _tokens.containsKey(id)) {
      return _agentAnswer(connection, a, accepted: false, reason: AgentAnswer.taken, message: 'That agent id is taken.');
    }
    // A removal (a cap without `view`) on any of this member's AIs holds for all of them, new local ids included.
    if (agents.removed(permissions, id, owner: member)) {
      return _agentAnswer(connection, a, accepted: false, reason: AgentAnswer.removed, message: 'The host removed this AI from the session.');
    }
    if (had == null && agents.idsOf(member).length >= maxAgentIdsPerOwner) {
      return _agentAnswer(connection, a, accepted: false, reason: AgentAnswer.tooMany,
          message: 'At most $maxAgentIdsPerOwner different AIs per member in one session.');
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

  /// An `access` op set the host's cap on [agent] (or another agent of its owner): without `view` it is removed,
  /// else everyone hears its grants.
  void _agentCapped(String agent) {
    final r = agents[agent];
    if (r == null) return;
    if (agents.removed(permissions, agent)) {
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
    // A repeated request (a lost answer) is answered from what the host did then: an undo is recorded only once all
    // of it went in, so a record means it was done.
    final seen = _seenOf(actor);
    if (m.clientSeq <= seen.floor) return answer(done: false, reason: UndoAnswer.invalid, message: 'Already handled long ago.');
    if (seen.recent[m.clientSeq] != null) {
      final outs = [for (var i = 0; i < m.seqs.length; i++) seen.recent[m.clientSeq + i]];
      final done = outs.every((o) => o?.seq != null);
      return answer(done: done, seqs: [for (final o in outs) if (o?.seq != null) o!.seq!],
          reason: done ? null : UndoAnswer.refused, message: done ? null : 'Those op ids were used for something else.');
    }
    if (m.seqs.length > maxUndoSeqs) {
      return answer(done: false, reason: UndoAnswer.invalid, message: 'At most $maxUndoSeqs changes in one undo.');
    }
    if (m.epoch < _epoch) {
      return answer(done: false, reason: UndoAnswer.refused, message: 'Sent to an older host (epoch ${m.epoch}); this is epoch $_epoch.');
    }
    for (var i = 1; i < m.seqs.length; i++) {
      if (seen.recent.containsKey(m.clientSeq + i)) {
        return answer(done: false, reason: UndoAnswer.invalid, message: 'Those op ids were used for something else.');
      }
    }
    if (!_mayAsk(member)) return answer(done: false, reason: UndoAnswer.invalid, message: 'Too many undo requests: wait a minute and try again.');
    final target = m.author;
    final mayUndo = target == actor || (m.as == null && (agents.ownerOf(target) == member || _manages(member)));
    if (!mayUndo) {
      return answer(done: false, reason: UndoAnswer.notAllowed,
          message: 'Only its author, the owner of an AI, the session\'s owner or a member who manages access can undo that.');
    }
    final found = undoLog.targets(target, m.seqs);
    if (found.problem != null) return answer(done: false, reason: UndoAnswer.conflict, message: found.problem);
    final ops = [
      for (var i = 0; i < found.targets.length; i++)
        found.targets[i].inverse!.withHeader(author: actor, clientSeq: m.clientSeq + i, baseSeq: _seq),
    ];
    // Permission first, on the tree as it is (cheap), before any planning.
    for (final op in ops) {
      final denied = _permissionProblem(actor, op);
      if (denied != null) return answer(done: false, reason: UndoAnswer.refused, message: denied);
    }
    final problem = undoLog.dependents(found.targets, tree);
    if (problem != null) return answer(done: false, reason: UndoAnswer.conflict, message: problem);
    if (ops.length > settings.limits.maxBatchOps) {
      return answer(done: false, reason: UndoAnswer.invalid, message: 'Over ${settings.limits.maxBatchOps} ops in one batch.');
    }
    // All or nothing: the rate tokens for the whole batch, then every check the pipeline makes, on the tree in turn
    // (rolled back after), before any goes in.
    if (!_takeToken(member, ops.length)) {
      return answer(done: false, reason: UndoAnswer.refused, message: 'Too many changes at once: resend shortly.');
    }
    final refused = _undoTrial(actor, ops);
    if (refused != null) {
      final r = refused.reason;
      return answer(done: false, reason: r == HostReject.permission || r == HostReject.locked || r == HostReject.limit ? UndoAnswer.refused : UndoAnswer.conflict,
          message: refused.message);
    }
    final accepted = _submit(connection, member, Submit(epoch: _epoch, ops: ops), prepaid: true);
    // The sender made none of these itself: it hears of them as confirmed ops, as everyone else does.
    if (accepted.isNotEmpty && _conns.containsKey(connection)) outbox.send(connection, Ops(epoch: _epoch, ops: accepted));
    if (accepted.length == ops.length) return answer(done: true, seqs: [for (final o in accepted) o.seq!]);
    // The trial passed, so this is a fault in the host, not something the sender did.
    answer(done: false, seqs: [for (final o in accepted) o.seq!], reason: UndoAnswer.refused,
        message: 'Only ${accepted.length} of ${ops.length} inverses were taken.');
  }

  /// Why the pipeline would refuse one of [ops] (each [actor]'s, in turn), or null when it would take them all:
  /// size, form, permission, the text lock and the tree's size, checked on the tree as each op leaves it, which
  /// is then put back exactly as it was.
  OpRejected? _undoTrial(String actor, List<Op> ops) {
    var bytes = _treeBytes;
    try {
      tree.trial(ops, check: (op) {
        if (encodeOpBinary(op).length > settings.limits.maxOpBytes) {
          throw OpRejected(HostReject.limit, 'Over ${settings.limits.maxOpBytes} bytes.');
        }
        final problem = opProblem(op, settings.limits);
        if (problem != null) throw OpRejected(OpRejected.invalid, problem);
        final denied = _permissionProblem(actor, op);
        if (denied != null) throw OpRejected(HostReject.permission, denied);
        if (op is TextOp) {
          final locked = presence.textProblem(op, _now);
          if (locked != null) throw OpRejected(HostReject.locked, locked);
        }
        // A move's key may grow by the host's tie-break: counted at its longest.
        bytes += _bytesDelta(op) + (op is MoveOp ? settings.limits.maxKeyLength : 0);
        if (bytes > settings.maxTreeBytes) throw OpRejected(HostReject.limit, 'The project would pass ${settings.maxTreeBytes} bytes.');
      });
    } on OpRejected catch (e) {
      return e;
    }
    return null;
  }
}
