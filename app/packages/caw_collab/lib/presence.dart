// Presence in a session: who is here and what they are doing (an avatar, a selection, live knob values, soft locks
// and recording), never stored. The host side (PresenceHub) bounds, rate-limits and fans it out and holds the soft
// locks; the member side (PresenceView, PresenceSender) keeps others' presence and coalesces its own.
import 'dart:math';

import 'host/messages.dart';
import 'ids.dart';
import 'limits.dart';
import 'ops.dart';

/// How many avatar colours there are (an index into the app's palette).
const int presenceColors = 16;

/// The longest avatar name, in characters, after cleaning.
const int maxAvatarName = 32;

/// The most node ids one selection may name.
const int maxSelection = 64;

/// The most knob values one presence message may carry.
const int maxKnobsPerMessage = 16;

/// A member's face in the session: a display name and a colour index.
class Avatar {
  const Avatar(this.name, this.color);
  final String name;
  final int color;

  Map<String, Object?> toJson() => {'name': name, 'color': color};

  @override
  bool operator ==(Object other) => other is Avatar && other.name == name && other.color == color;
  @override
  int get hashCode => Object.hash(name, color);

  /// An avatar from untrusted JSON: the name cleaned ([cleanAvatarName]), the colour in range.
  static Avatar fromJson(Object? v) {
    if (v is! Map || v['name'] is! String || v['color'] is! int) throw const CollabDecodeError('an avatar is malformed');
    final raw = v['name'] as String;
    if (raw.length > maxAvatarName * 4) throw const CollabDecodeError('an avatar name is too long');
    final color = v['color'] as int;
    if (color < 0 || color >= presenceColors) throw const CollabDecodeError('an avatar colour is out of range');
    return Avatar(cleanAvatarName(raw), color);
  }
}

/// [name] without control, format or direction characters, trimmed and cut to [maxAvatarName] characters.
String cleanAvatarName(String name) {
  final out = StringBuffer();
  for (final r in name.runes) {
    if (r < 0x20 || (r >= 0x7f && r < 0xa0) || (r >= 0x200b && r <= 0x200f) || (r >= 0x202a && r <= 0x202e) ||
        (r >= 0x2066 && r <= 0x2069) || r == 0xfeff) {
      continue;
    }
    out.writeCharCode(r);
  }
  final runes = out.toString().trim().runes;
  return String.fromCharCodes(runes.take(maxAvatarName)).trim();
}

/// A live value of one field while someone turns it: never stored; the gesture's end commits a `set` op.
class KnobValue {
  const KnobValue(this.node, this.field, this.value);
  final String node;
  final String field;
  final double value;

  String get key => '$node.$field';

  List<Object?> toJson() => [node, field, value];

  static KnobValue fromJson(Object? v) {
    if (v is! List || v.length != 3 || v[0] is! String || v[1] is! String || v[2] is! num) {
      throw const CollabDecodeError('a knob value is malformed');
    }
    final node = v[0] as String, field = v[1] as String, value = (v[2] as num).toDouble();
    if (!NodeIds.isValid(node) || !isValidName(field) || !value.isFinite) throw const CollabDecodeError('a knob value is malformed');
    return KnobValue(node, field, value);
  }
}

/// The colour the host gives [member]: the same on every host and device, so a peer can't choose another's.
int presenceColorOf(String member) {
  var h = 0x811c9dc5;
  for (final c in member.codeUnits) {
    h = ((h ^ c) * 0x01000193) & 0xffffffff;
  }
  return h % presenceColors;
}

/// The host's presence bounds.
///
/// Assumption: the design gives 30 Hz for knob streams and a 30 s lease for soft locks; the burst, the lock caps,
/// the longest hold and its cooldown, and the lock-epoch memory are this package's own choices.
class PresenceSettings {
  const PresenceSettings({
    this.perSecond = 30,
    this.burst = 10,
    this.maxPendingKnobs = 64,
    this.maxPendingLocks = 16,
    this.lockLeaseMs = 30 * 1000,
    this.maxLockHoldMs = 10 * 60 * 1000,
    this.lockCooldownMs = 30 * 1000,
    this.maxLocksPerMember = 8,
    this.maxLocks = 256,
    this.lockMemory = 1024,
    this.rateMemoryMs = 2 * 60 * 1000,
  });

  /// Each member's presence notices and lock requests per second, and how many may go at once: anything faster
  /// is coalesced (the newest value of each knob, and the newest request for each node, kept) until the member's
  /// next turn.
  final int perSecond;
  final int burst;

  /// The most distinct knobs, and lock requests, a member's coalesced update may hold; the oldest go first.
  final int maxPendingKnobs;
  final int maxPendingLocks;

  /// How long a soft lock lasts unless it is taken again (renewed).
  final int lockLeaseMs;

  /// The longest one member may hold one lock from its first take, however often renewed, and how long that member
  /// then waits before taking it again (others may take it at once).
  final int maxLockHoldMs;
  final int lockCooldownMs;

  /// The most soft locks one member, and the whole session, may hold.
  final int maxLocksPerMember;
  final int maxLocks;

  /// How many nodes' last lock epoch and holder the host remembers to refuse a stale `text` op.
  final int lockMemory;

  /// How long a member's rate is remembered after it leaves, so reconnecting doesn't refill it.
  final int rateMemoryMs;
}

/// What the host's presence asks the host core about the session.
class PresenceRules {
  const PresenceRules({required this.exists, required this.mayEdit, required this.mayBreak});

  /// Whether the tree holds [node], visible.
  final bool Function(String node) exists;

  /// Whether [member] may edit at [node] (knob values, recording and locks need it).
  final bool Function(String member, String node) mayEdit;

  /// Whether [member] may break another member's lock (the owner, or whoever manages access).
  final bool Function(String member) mayBreak;
}

/// What a presence call gives the host core to send: messages for one member's connections, and notices for every
/// member but the one they are about.
class PresenceOut {
  final direct = <(String, HostMessage)>[];
  final fanOut = <PresenceNotice>[];
  bool get isEmpty => direct.isEmpty && fanOut.isEmpty;
}

class _Member {
  _Member(this.tokens, this.at);
  Avatar? avatar;
  List<String> selection = const [];
  String? recording;
  int clientCounter = -1;
  int counter = 0;
  bool dirty = false;
  final knobs = <String, KnobValue>{};
  final pendingLocks = <String, LockRequest>{};
  double tokens;
  int at;

  bool get isEmpty => avatar == null && selection.isEmpty && recording == null;
}

class _Lock {
  _Lock(this.holder, this.epoch, this.expiresAt, this.since);
  final String holder;
  final int epoch;
  int expiresAt;

  /// When this holder first took it.
  final int since;
}

/// The host's presence: each connected member's state, fanned out as [PresenceNotice]s, and the session's soft
/// locks. Each member's updates and lock requests share one rate ([PresenceSettings.perSecond]); past it they are
/// coalesced and go at the member's next turn ([flush], [flushAll]). It sends nothing itself: the host core passes
/// on what its calls return ([PresenceOut]). Nothing here is stored; a restarted host starts with no presence and
/// no locks. The host sets each member's avatar colour ([presenceColorOf]), and every notice names the member the
/// host admitted, so a peer can't pass for another.
class PresenceHub {
  PresenceHub([this.settings = const PresenceSettings()]);
  final PresenceSettings settings;
  final _members = <String, _Member>{};
  final _locks = <String, _Lock>{};
  // Each node's last lock epoch and holder, oldest first.
  final _epochs = <String, (int, String)>{};
  // A member who held a node for the longest time waits until then: node -> (member, until).
  final _cooldowns = <String, (String, int)>{};
  // Rates of members who left: member -> (tokens, at).
  final _rates = <String, (double, int)>{};

  /// The members with presence.
  Iterable<String> get members => _members.keys;

  /// [member]'s avatar as it shows now, or null.
  Avatar? avatarOf(String member) => _members[member]?.avatar;

  /// The nodes [member] holds a live lock on.
  Set<String> locksOf(String member, int now) {
    _expire(now);
    return {for (final e in _locks.entries) if (e.value.holder == member) e.key};
  }

  /// Who holds a live lock on [node], or null.
  String? lockHolder(String node, int now) {
    _expire(now);
    return _locks[node]?.holder;
  }

  _Member _of(String member, int now) {
    final had = _members[member];
    if (had != null) return had;
    final r = _rates.remove(member);
    return _members[member] = r == null ? _Member(settings.burst.toDouble(), now) : _Member(r.$1, r.$2);
  }

  bool _take(_Member m, int now) {
    m.tokens = min(settings.burst.toDouble(), m.tokens + (now - m.at) * settings.perSecond / 1000);
    m.at = now;
    if (m.tokens < 1) return false;
    m.tokens -= 1;
    return true;
  }

  /// [member]'s update: stale ones (a counter not above the last) are dropped; node ids the tree doesn't hold are
  /// left out, and knob values and recording also need edit permission at the node. It goes out now when the
  /// member's rate allows, else it waits, coalesced, for [flush].
  PresenceOut update(int epoch, String member, PresenceSend m, int now, PresenceRules rules) {
    final s = _of(member, now);
    if (m.counter <= s.clientCounter) return PresenceOut();
    s.clientCounter = m.counter;
    if (m.avatar != null) s.avatar = Avatar(cleanAvatarName(m.avatar!.name), presenceColorOf(member));
    if (m.selection != null) {
      s.selection = List.unmodifiable({for (final id in m.selection!.take(maxSelection)) if (rules.exists(id)) id});
    }
    if (m.setsRecording) {
      final r = m.recording;
      s.recording = r != null && rules.exists(r) && rules.mayEdit(member, r) ? r : null;
    }
    for (final k in m.knobs.take(maxKnobsPerMessage)) {
      if (!rules.exists(k.node) || !rules.mayEdit(member, k.node)) continue;
      s.knobs.remove(k.key);
      s.knobs[k.key] = k;
      while (s.knobs.length > settings.maxPendingKnobs) {
        s.knobs.remove(s.knobs.keys.first);
      }
    }
    s.dirty = true;
    return flush(epoch, member, now, rules);
  }

  /// A soft lock taken (renewed, or broken by one who may) or given back, under the member's rate: past it the
  /// newest request for each node waits for [flush].
  PresenceOut lock(int epoch, String member, LockRequest r, int now, PresenceRules rules) {
    final s = _of(member, now);
    s.pendingLocks.remove(r.node);
    s.pendingLocks[r.node] = r;
    while (s.pendingLocks.length > settings.maxPendingLocks) {
      s.pendingLocks.remove(s.pendingLocks.keys.first);
    }
    return flush(epoch, member, now, rules);
  }

  /// [member]'s coalesced update and lock requests, when any wait and its rate allows them now (one turn).
  PresenceOut flush(int epoch, String member, int now, PresenceRules rules) {
    final out = PresenceOut();
    final s = _members[member];
    if (s == null || (!s.dirty && s.pendingLocks.isEmpty) || !_take(s, now)) return out;
    final requests = s.pendingLocks.values.toList();
    s.pendingLocks.clear();
    for (final r in requests) {
      if (_lockOne(epoch, member, r, now, rules, out)) s.dirty = true;
    }
    if (s.dirty) out.fanOut.add(_notice(epoch, member, s, now));
    return out;
  }

  /// Every member's waiting update whose rate allows it now.
  PresenceOut flushAll(int epoch, int now, PresenceRules rules) {
    final out = PresenceOut();
    for (final m in _members.keys.toList()) {
      final o = flush(epoch, m, now, rules);
      out.direct.addAll(o.direct);
      out.fanOut.addAll(o.fanOut);
    }
    return out;
  }

  PresenceNotice _notice(int epoch, String member, _Member s, int now, {bool gone = false}) {
    s.dirty = false;
    s.counter++;
    final knobs = s.knobs.values.toList();
    s.knobs.clear();
    final locks = gone ? <String>[] : (locksOf(member, now).toList()..sort());
    return PresenceNotice(
        epoch: epoch, member: member, counter: s.counter, avatar: gone ? null : s.avatar, selection: gone ? const [] : s.selection,
        recording: gone ? null : s.recording, locks: locks, knobs: gone ? const [] : knobs, gone: gone);
  }

  // One lock request; answers go in [out]. Returns whether [member]'s own locks changed.
  bool _lockOne(int epoch, String member, LockRequest r, int now, PresenceRules rules, PresenceOut out) {
    _expire(now);
    final held = _locks[r.node];
    void answer(bool granted, {String? reason}) => out.direct.add((
          member,
          LockAnswer(
              epoch: epoch, node: r.node, granted: granted, holder: _locks[r.node]?.holder, lockEpoch: _epochs[r.node]?.$1 ?? 0,
              leaseMs: granted ? _locks[r.node]!.expiresAt - now : 0, reason: reason)
        ));
    if (!r.take) {
      if (held == null || held.holder != member) {
        answer(false, reason: LockAnswer.notHeld);
        return false;
      }
      _locks.remove(r.node);
      answer(false, reason: LockAnswer.released);
      return true;
    }
    if (!rules.exists(r.node)) {
      answer(false, reason: LockAnswer.unknownNode);
      return false;
    }
    if (!rules.mayEdit(member, r.node)) {
      answer(false, reason: LockAnswer.permission);
      return false;
    }
    if (held != null && held.holder != member) {
      if (!r.force || !rules.mayBreak(member)) {
        answer(false, reason: LockAnswer.held);
        return false;
      }
      // Broken by the owner or a manager: the holder is told, and everyone sees its locks change.
      _locks.remove(r.node);
      out.direct.add((
        held.holder,
        LockAnswer(epoch: epoch, node: r.node, granted: false, holder: member, lockEpoch: held.epoch, leaseMs: 0, reason: LockAnswer.broken)
      ));
      final h = _members[held.holder];
      if (h != null) out.fanOut.add(_notice(epoch, held.holder, h, now));
    } else if (held != null) {
      final limit = held.since + settings.maxLockHoldMs;
      if (now >= limit) {
        _locks.remove(r.node);
        _cooldowns[r.node] = (member, now + settings.lockCooldownMs);
        answer(false, reason: LockAnswer.tooLong);
        return true;
      }
      held.expiresAt = min(now + settings.lockLeaseMs, limit);
      answer(true);
      return false;
    }
    final cool = _cooldowns[r.node];
    if (cool != null && cool.$1 == member && cool.$2 > now) {
      answer(false, reason: LockAnswer.cooldown);
      return false;
    }
    if (_locks.values.where((l) => l.holder == member).length >= settings.maxLocksPerMember || _locks.length >= settings.maxLocks) {
      answer(false, reason: LockAnswer.tooMany);
      return false;
    }
    final e = (_epochs.remove(r.node)?.$1 ?? 0) + 1;
    _epochs[r.node] = (e, member);
    while (_epochs.length > settings.lockMemory) {
      _epochs.remove(_epochs.keys.first);
    }
    _locks[r.node] = _Lock(member, e, now + min(settings.lockLeaseMs, settings.maxLockHoldMs), now);
    answer(true);
    return true;
  }

  // Drops expired leases (a lock that reached its longest hold starts its holder's cooldown); returns their holders.
  Set<String> _expire(int now) {
    final gone = <String>{};
    _locks.removeWhere((node, l) {
      if (l.expiresAt > now) return false;
      if (l.expiresAt >= l.since + settings.maxLockHoldMs) _cooldowns[node] = (l.holder, l.expiresAt + settings.lockCooldownMs);
      gone.add(l.holder);
      return true;
    });
    _cooldowns.removeWhere((_, c) => c.$2 <= now);
    return gone;
  }

  /// Leases that ran out since the last call, and rates past their memory: a notice for each holder whose locks
  /// changed.
  List<PresenceNotice> expire(int epoch, int now) {
    _rates.removeWhere((_, r) => now - r.$2 >= settings.rateMemoryMs);
    return [
      for (final m in _expire(now))
        if (_members[m] case final s?) _notice(epoch, m, s, now),
    ];
  }

  /// [member] left (its last connection closed, or it was removed): its presence goes and its locks are released;
  /// its rate is remembered for [PresenceSettings.rateMemoryMs]. Returns the notice that says so, or null.
  PresenceNotice? leave(int epoch, String member, int now) {
    final s = _members.remove(member);
    _locks.removeWhere((_, l) => l.holder == member);
    if (s == null) return null;
    _rates[member] = (s.tokens, s.at);
    return _notice(epoch, member, s, now, gone: true);
  }

  /// Everyone's current presence but [except]'s, for a member who just joined (knob values are not repeated).
  List<PresenceNotice> snapshot(int epoch, int now, {String? except}) => [
        for (final e in _members.entries)
          if (e.key != except && (!e.value.isEmpty || locksOf(e.key, now).isNotEmpty))
            PresenceNotice(
                epoch: epoch, member: e.key, counter: e.value.counter, avatar: e.value.avatar, selection: e.value.selection,
                recording: e.value.recording, locks: locksOf(e.key, now).toList()..sort(), knobs: const []),
      ];

  /// Why [op] may not change its node's text under the soft locks, or null when it may: another member holds a
  /// live lease on the node, or the op names an older lock epoch than the node's newest, which another member took.
  String? textProblem(TextOp op, int now) {
    _expire(now);
    final l = _locks[op.node];
    if (l != null && l.holder != op.author) return 'Someone else is editing this text.';
    final last = _epochs[op.node];
    if (last != null && last.$2 != op.author && op.lockEpoch < last.$1) return 'Someone else edited this text after your lock.';
    return null;
  }

  /// Forgets everything (the session ended).
  void clear() {
    _members.clear();
    _locks.clear();
    _epochs.clear();
    _cooldowns.clear();
    _rates.clear();
  }
}

// -----------------------------------------------------------------------------------------------------------------
// The member's side

/// Another member's presence as this member sees it.
class MemberPresence {
  MemberPresence(this.member);
  final String member;
  int counter = 0;
  Avatar? avatar;
  List<String> selection = const [];
  String? recording;
  List<String> locks = const [];

  /// Live knob values by `node.field`, with when they arrived.
  final knobs = <String, (KnobValue, int)>{};
}

/// Others' presence, from the host's [PresenceNotice]s (untrusted: bounded, and older notices dropped).
class PresenceView {
  PresenceView({this.self, this.maxMembers = 64, this.knobLiveMs = 1000, this.maxKnobsPerMember = 64, int Function()? clock})
      : clock = clock ?? _wall;

  /// This member's own id: notices about it are ignored.
  final String? self;
  final int maxMembers;

  /// How long a live knob value counts after it arrived ("Kim is turning this").
  final int knobLiveMs;
  final int maxKnobsPerMember;
  final int Function() clock;
  final _members = <String, MemberPresence>{};

  /// Called after a notice changed something.
  void Function(String member)? onChange;

  static int _wall() => DateTime.now().millisecondsSinceEpoch;

  Map<String, MemberPresence> get members => Map.unmodifiable(_members);

  /// Takes a notice: one about [self], or not newer than the last from that member, changes nothing.
  void apply(PresenceNotice n) {
    if (n.member == self || !AuthorIds.isValid(n.member)) return;
    final had = _members[n.member];
    if (had != null && n.counter <= had.counter) return;
    if (n.gone) {
      if (_members.remove(n.member) != null) onChange?.call(n.member);
      return;
    }
    if (had == null && _members.length >= maxMembers) return;
    final p = had ?? (_members[n.member] = MemberPresence(n.member));
    final now = clock();
    p
      ..counter = n.counter
      ..avatar = n.avatar
      ..selection = List.unmodifiable(n.selection.take(maxSelection))
      ..recording = n.recording
      ..locks = List.unmodifiable(n.locks.take(maxSelection));
    for (final k in n.knobs.take(maxKnobsPerMessage)) {
      p.knobs.remove(k.key);
      p.knobs[k.key] = (k, now);
      while (p.knobs.length > maxKnobsPerMember) {
        p.knobs.remove(p.knobs.keys.first);
      }
    }
    onChange?.call(n.member);
  }

  /// Who is turning [field] of [node] now, with the live value (the newest), or null.
  (String, double)? liveValue(String node, String field) {
    final now = clock();
    (String, double, int)? best;
    for (final p in _members.values) {
      final k = p.knobs['$node.$field'];
      if (k == null || now - k.$2 >= knobLiveMs) continue;
      if (best == null || k.$2 > best.$3) best = (p.member, k.$1.value, k.$2);
    }
    return best == null ? null : (best.$1, best.$2);
  }

  /// Who holds the soft lock on [node], as the host last said, or null.
  String? lockHolder(String node) {
    for (final p in _members.values) {
      if (p.locks.contains(node)) return p.member;
    }
    return null;
  }

  /// Who is recording on [track].
  List<String> recordingOn(String track) => [for (final p in _members.values) if (p.recording == track) p.member];

  /// Who has [node] selected.
  List<String> selecting(String node) => [for (final p in _members.values) if (p.selection.contains(node)) p.member];

  /// Forgets everyone (the session ended or the connection is new: the host sends everyone again).
  void clear() => _members.clear();
}

/// This member's own presence, coalesced: changes accumulate and [next] gives at most one message per
/// [minIntervalMs] (30 Hz by default), carrying the newest value of each knob. It also keeps the soft locks the host
/// granted this member.
class PresenceSender {
  PresenceSender({this.minIntervalMs = 34, int Function()? clock}) : clock = clock ?? PresenceView._wall;
  final int minIntervalMs;
  final int Function() clock;
  int _counter = 0;
  int _last = -(1 << 30);
  Avatar? _avatar;
  List<String>? _selection;
  bool _setsRecording = false;
  String? _recording;
  final _knobs = <String, KnobValue>{};
  final _locks = <String, (int, int)>{};

  bool get dirty => _avatar != null || _selection != null || _setsRecording || _knobs.isNotEmpty;

  /// The name to show; the host sets the colour ([presenceColorOf]), whatever is sent.
  void setAvatar(String name) => _avatar = Avatar(cleanAvatarName(name), 0);

  void select(Iterable<String> nodes) => _selection = [for (final n in nodes.take(maxSelection)) if (NodeIds.isValid(n)) n];

  /// A live value while a gesture runs.
  void knob(String node, String field, double value) {
    if (!NodeIds.isValid(node) || !isValidName(field) || !value.isFinite) return;
    final k = KnobValue(node, field, value);
    _knobs.remove(k.key);
    _knobs[k.key] = k;
    while (_knobs.length > maxKnobsPerMessage) {
      _knobs.remove(_knobs.keys.first);
    }
  }

  /// Recording on [track] now, or stopped (null).
  void recording(String? track) {
    _setsRecording = true;
    _recording = track;
  }

  /// The message to send now, or null (nothing changed, or the last went under [minIntervalMs] ago).
  PresenceSend? next(int epoch) {
    final now = clock();
    if (!dirty || now - _last < minIntervalMs) return null;
    _last = now;
    final m = PresenceSend(
        epoch: epoch, counter: ++_counter, avatar: _avatar, selection: _selection, setsRecording: _setsRecording,
        recording: _recording, knobs: _knobs.values.toList());
    _avatar = null;
    _selection = null;
    _setsRecording = false;
    _recording = null;
    _knobs.clear();
    return m;
  }

  /// Asks for (or renews) the soft lock on [node]; with [force], breaks another member's (the owner or a manager).
  LockRequest take(int epoch, String node, {bool force = false}) => LockRequest(epoch: epoch, node: node, take: true, force: force);

  /// Gives the soft lock on [node] back.
  LockRequest release(int epoch, String node) {
    _locks.remove(node);
    return LockRequest(epoch: epoch, node: node, take: false);
  }

  /// The host's answer to a lock request.
  void answer(LockAnswer a) {
    if (a.granted) {
      _locks[a.node] = (a.lockEpoch, clock() + a.leaseMs);
    } else {
      _locks.remove(a.node);
    }
  }

  /// Whether this member holds a lease on [node] that hasn't run out, as far as it knows.
  bool holds(String node) => (_locks[node]?.$2 ?? 0) > clock();

  /// The lock epoch a `text` op on [node] carries (0 when this member holds no lock there).
  int lockEpochFor(String node) => holds(node) ? _locks[node]!.$1 : 0;

  /// Nodes whose lease runs out within [withinMs]: renew those still being edited.
  List<String> renewDue({int withinMs = 10000}) {
    final now = clock();
    return [for (final e in _locks.entries) if (e.value.$2 - now <= withinMs) e.key];
  }
}
