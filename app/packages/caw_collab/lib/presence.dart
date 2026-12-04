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

/// The host's presence bounds.
///
/// Assumption: the design gives 30 Hz for knob streams and a 30 s lease for soft locks; the burst, the lock caps
/// and the lock-epoch memory are this package's own choices.
class PresenceSettings {
  const PresenceSettings({
    this.perSecond = 30,
    this.burst = 10,
    this.maxPendingKnobs = 64,
    this.lockLeaseMs = 30 * 1000,
    this.maxLocksPerMember = 8,
    this.maxLocks = 256,
    this.lockMemory = 1024,
  });

  /// Each member's presence notices per second, and how many may go at once: anything faster is coalesced (the
  /// newest value of each knob kept) until the member's next turn.
  final int perSecond;
  final int burst;

  /// The most distinct knobs a member's coalesced update may hold; the oldest go first.
  final int maxPendingKnobs;

  /// How long a soft lock lasts unless it is taken again (renewed).
  final int lockLeaseMs;

  /// The most soft locks one member, and the whole session, may hold.
  final int maxLocksPerMember;
  final int maxLocks;

  /// How many nodes' last lock epoch and holder the host remembers to refuse a stale `text` op.
  final int lockMemory;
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
  double tokens;
  int at;

  bool get isEmpty => avatar == null && selection.isEmpty && recording == null;
}

class _Lock {
  _Lock(this.holder, this.epoch, this.expiresAt);
  final String holder;
  final int epoch;
  int expiresAt;
}

/// The host's presence: each connected member's state, fanned out as [PresenceNotice]s at most
/// [PresenceSettings.perSecond] a member, and the session's soft locks. It sends nothing itself: the host core
/// passes on what its calls return. Nothing here is stored; a restarted host starts with no presence and no locks.
class PresenceHub {
  PresenceHub([this.settings = const PresenceSettings()]);
  final PresenceSettings settings;
  final _members = <String, _Member>{};
  final _locks = <String, _Lock>{};
  // Each node's last lock epoch and holder, oldest first.
  final _epochs = <String, (int, String)>{};

  /// The members with presence.
  Iterable<String> get members => _members.keys;

  /// The node [member] holds a live lock on, by node.
  Set<String> locksOf(String member, int now) {
    _expire(now);
    return {for (final e in _locks.entries) if (e.value.holder == member) e.key};
  }

  /// Who holds a live lock on [node], or null.
  String? lockHolder(String node, int now) {
    _expire(now);
    return _locks[node]?.holder;
  }

  _Member _of(String member, int now) => _members[member] ??= _Member(settings.burst.toDouble(), now);

  bool _take(_Member m, int now) {
    m.tokens = min(settings.burst.toDouble(), m.tokens + (now - m.at) * settings.perSecond / 1000);
    m.at = now;
    if (m.tokens < 1) return false;
    m.tokens -= 1;
    return true;
  }

  /// [member]'s update: stale ones (a counter not above the last) are dropped; node ids the tree doesn't hold
  /// ([exists]) are left out, and knob values and recording also need [mayEdit] at the node. Returns the notice to
  /// fan out now, or null when the member is over its rate (the update waits, coalesced, for [flush]).
  PresenceNotice? update(int epoch, String member, PresenceSend m, int now,
      {required bool Function(String node) exists, required bool Function(String node) mayEdit}) {
    final s = _of(member, now);
    if (m.counter <= s.clientCounter) return null;
    s.clientCounter = m.counter;
    if (m.avatar != null) s.avatar = m.avatar;
    if (m.selection != null) {
      s.selection = List.unmodifiable({for (final id in m.selection!.take(maxSelection)) if (exists(id)) id});
    }
    if (m.setsRecording) {
      final r = m.recording;
      s.recording = r != null && exists(r) && mayEdit(r) ? r : null;
    }
    for (final k in m.knobs.take(maxKnobsPerMessage)) {
      if (!exists(k.node) || !mayEdit(k.node)) continue;
      s.knobs.remove(k.key);
      s.knobs[k.key] = k;
      while (s.knobs.length > settings.maxPendingKnobs) {
        s.knobs.remove(s.knobs.keys.first);
      }
    }
    s.dirty = true;
    return flush(epoch, member, now);
  }

  /// [member]'s coalesced update, when one waits and its rate allows it now.
  PresenceNotice? flush(int epoch, String member, int now) {
    final s = _members[member];
    if (s == null || !s.dirty || !_take(s, now)) return null;
    return _notice(epoch, member, s, now);
  }

  /// Every coalesced update whose member's rate allows it now.
  List<PresenceNotice> flushAll(int epoch, int now) => [
        for (final m in _members.keys.toList()) ?flush(epoch, m, now),
      ];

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

  /// A soft lock taken (or renewed) or released. Taking needs the node to exist and [mayEdit] there; a node
  /// another member holds a live lease on is refused with that holder. Returns the answer for [member] and the
  /// notice to fan out when its locks changed (null when they did not).
  (LockAnswer, PresenceNotice?) lock(int epoch, String member, LockRequest r, int now,
      {required bool Function(String node) exists, required bool Function(String node) mayEdit}) {
    _expire(now);
    final held = _locks[r.node];
    LockAnswer answer(bool granted, {String? reason}) => LockAnswer(
        epoch: epoch, node: r.node, granted: granted, holder: _locks[r.node]?.holder, lockEpoch: _epochs[r.node]?.$1 ?? 0,
        leaseMs: granted ? settings.lockLeaseMs : 0, reason: reason);
    if (!r.take) {
      if (held == null || held.holder != member) return (answer(false, reason: LockAnswer.notHeld), null);
      _locks.remove(r.node);
      return (answer(false, reason: LockAnswer.released), _changed(epoch, member, now));
    }
    if (!exists(r.node)) return (answer(false, reason: LockAnswer.unknownNode), null);
    if (!mayEdit(r.node)) return (answer(false, reason: LockAnswer.permission), null);
    if (held != null && held.holder != member) return (answer(false, reason: LockAnswer.held), null);
    if (held != null) {
      held.expiresAt = now + settings.lockLeaseMs;
      return (answer(true), null);
    }
    if (_locks.values.where((l) => l.holder == member).length >= settings.maxLocksPerMember || _locks.length >= settings.maxLocks) {
      return (answer(false, reason: LockAnswer.tooMany), null);
    }
    final e = (_epochs.remove(r.node)?.$1 ?? 0) + 1;
    _epochs[r.node] = (e, member);
    while (_epochs.length > settings.lockMemory) {
      _epochs.remove(_epochs.keys.first);
    }
    _locks[r.node] = _Lock(member, e, now + settings.lockLeaseMs);
    return (answer(true), _changed(epoch, member, now));
  }

  PresenceNotice _changed(int epoch, String member, int now) => _notice(epoch, member, _of(member, now), now);

  // Drops expired leases; returns their holders.
  Set<String> _expire(int now) {
    final out = <String>{};
    _locks.removeWhere((_, l) {
      if (l.expiresAt > now) return false;
      out.add(l.holder);
      return true;
    });
    return out;
  }

  /// Leases that ran out since the last call: a notice for each holder whose locks changed.
  List<PresenceNotice> expire(int epoch, int now) => [
        for (final m in _expire(now))
          if (_members[m] != null) _changed(epoch, m, now),
      ];

  /// [member] left (its last connection closed, or it was removed): its presence goes and its locks are released.
  /// Returns the notice that says so, or null when it had none.
  PresenceNotice? leave(int epoch, String member, int now) {
    final s = _members.remove(member);
    _locks.removeWhere((_, l) => l.holder == member);
    if (s == null) return null;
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

  void setAvatar(String name, int color) => _avatar = Avatar(cleanAvatarName(name), color.clamp(0, presenceColors - 1));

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

  /// Asks for (or renews) the soft lock on [node].
  LockRequest take(int epoch, String node) => LockRequest(epoch: epoch, node: node, take: true);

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
