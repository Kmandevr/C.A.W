// Play together in a live session (protocol 1.3; owner, 2026-12-09): one member asks to lead playback, each other
// member accepts or declines, and while it is on the leader's Play, Stop and position drive every follower's. The
// host holds who leads, who follows and the open request (PlayHub), stamps every request and transport command with
// the member it admitted, checks and rate-limits them, answers clock pings with its own steady clock, and ends play
// together when its leader leaves. A member's side (PlayClient) keeps the state the host sent and estimates its
// offset to the host's clock (ClockSync), so a start the leader schedules at a host-clock time lands on every
// device's own clock. Like chat, nothing of it is stored: not in the log, a snapshot or the project.
import 'dart:collection';
import 'dart:math';

import 'host/messages.dart';
import 'ids.dart';
import 'limits.dart' show CollabDecodeError;

/// The most members a play-together state names in one list (a session holds far fewer: HostSettings.maxMembers).
const int maxPlayMembers = 64;

/// The furthest step a command may name (sixteenth steps: about 39 hours at 120 BPM).
const double maxPlayStep = 1e7;

/// The longest round trip a member may report or a clock sample may have, in microseconds.
const int maxPlayRttUs = 10 * 1000 * 1000;

/// The latest host-clock time (µs) a pong or a start may name: 2^53, about 285 years of a steady clock, so a time
/// times 1000 (ns) and any sum with a device's clock stay well inside 64 bits, and a double holds it exactly.
const int maxPlayClockUs = 1 << 53;

/// How far a new clock sample's offset may stray from the estimate beyond its own round trip (µs): drift and
/// rounding. Past it the sample is a lie or a new host's, and is dropped.
const int playOffsetSlackUs = 2000;

/// What a member asks or answers ([PlaySend.kind]).
enum PlayAsk {
  /// Ask the others to follow this member's transport (again while leading: the ones not following yet).
  ask,

  /// Follow the member who asked ([PlaySend.leader]).
  accept,

  /// Don't follow the member who asked.
  decline,

  /// Stop leading (everyone stops following), stop following, or take an open request back.
  end,

  /// A follower's current round trip to the host ([PlaySend.rtt]), for the leader's start margin.
  rtt;

  static PlayAsk? byWire(String w) => values.where((v) => v.name == w).firstOrNull;
}

/// A leader's transport command ([PlayCommandSend.kind]).
enum PlayCue {
  /// Play from [PlayCommandSend.step] at host-clock time [PlayCommandSend.at] (also a jump while playing).
  start,

  /// Stop, the playhead left at the step.
  stop,

  /// Stopped, the next play starts at the step.
  locate;

  static PlayCue? byWire(String w) => values.where((v) => v.name == w).firstOrNull;
}

/// Why play together ended or a request closed, as a [PlayNotice] names it.
abstract final class PlayWhy {
  /// The leader stopped leading.
  static const ended = 'ended';

  /// The leader left the session.
  static const left = 'left';

  /// Everyone asked declined.
  static const declined = 'declined';

  /// Nobody answered in time.
  static const expired = 'expired';

  /// The member who asked took it back.
  static const cancelled = 'cancelled';

  /// The last follower stopped following.
  static const alone = 'alone';

  static const all = {ended, left, declined, expired, cancelled, alone};
}

/// Play together as the host holds it: who leads ([leader], null: off), who follows with the round trip each last
/// reported ([followers], µs; null before one did), the open request ([asker], who still has to answer it ([asked])
/// and for how long ([askLeftMs]), and who declined it ([declined])), and the connected members whose C.A.W is too
/// old for play together ([unsupported]).
class PlayState {
  const PlayState({
    this.leader,
    this.followers = const {},
    this.asker,
    this.asked = const [],
    this.declined = const [],
    this.unsupported = const [],
    this.askLeftMs,
  });

  static const off = PlayState();

  final String? leader;
  final Map<String, int?> followers;
  final String? asker;
  final List<String> asked, declined, unsupported;
  final int? askLeftMs;

  /// Whether someone leads now.
  bool get on => leader != null;

  /// Whether anything is going on (a leader or an open request).
  bool get active => leader != null || asker != null;

  Map<String, Object?> toJson() => {
        if (leader != null) 'leader': leader,
        if (followers.isNotEmpty) 'followers': [for (final e in followers.entries) {'member': e.key, if (e.value != null) 'rtt': e.value}],
        if (asker != null) 'asker': asker,
        if (asked.isNotEmpty) 'asked': asked,
        if (declined.isNotEmpty) 'declined': declined,
        if (unsupported.isNotEmpty) 'unsupported': unsupported,
        if (askLeftMs != null) 'askLeftMs': askLeftMs,
      };

  /// A state from untrusted JSON: every id an author id, every list bounded, the round trips in range.
  static PlayState fromJson(Object? v) {
    if (v is! Map) throw const CollabDecodeError('a play state is malformed');
    String? id(String k) {
      final x = v[k];
      if (x == null) return null;
      if (x is! String || !AuthorIds.isValid(x)) throw CollabDecodeError('play $k is not an author id');
      return x;
    }

    List<String> ids(String k) {
      final x = v[k];
      if (x == null) return const [];
      if (x is! List || x.length > maxPlayMembers) throw CollabDecodeError('play $k is malformed');
      return [for (final m in x) if (m is String && AuthorIds.isValid(m)) m else throw CollabDecodeError('play $k names a malformed member')];
    }

    final f = v['followers'];
    final followers = <String, int?>{};
    if (f != null) {
      if (f is! List || f.length > maxPlayMembers) throw const CollabDecodeError('play followers are malformed');
      for (final x in f) {
        if (x is! Map || x['member'] is! String || !AuthorIds.isValid(x['member'] as String)) {
          throw const CollabDecodeError('a play follower is malformed');
        }
        final rtt = x['rtt'];
        if (rtt != null && (rtt is! int || rtt < 0 || rtt > maxPlayRttUs)) throw const CollabDecodeError('a play follower\'s rtt is out of range');
        followers[x['member'] as String] = rtt as int?;
      }
    }
    final left = v['askLeftMs'];
    if (left != null && (left is! int || left < 0 || left > 24 * 60 * 60 * 1000)) throw const CollabDecodeError('play askLeftMs is out of range');
    return PlayState(
        leader: id('leader'), followers: followers, asker: id('asker'), asked: ids('asked'), declined: ids('declined'),
        unsupported: ids('unsupported'), askLeftMs: left as int?);
  }
}

/// The host's play-together bounds.
///
/// Assumption: these numbers are this package's own choices: a person tapping never reaches the rates, a flood does;
/// a request stays open a minute; a start may be scheduled up to 10 s ahead and arrive up to 2 s late.
class PlaySettings {
  const PlaySettings({
    this.perSecond = 2,
    this.burst = 8,
    this.commandsPerSecond = 10,
    this.commandBurst = 20,
    this.pingsPerSecond = 10,
    this.pingBurst = 20,
    this.askMs = 60 * 1000,
    this.maxAheadUs = 10 * 1000 * 1000,
    this.maxBehindUs = 2 * 1000 * 1000,
    this.rateMemoryMs = 2 * 60 * 1000,
  });

  /// Requests and answers ([PlaySend]) per member per second, and how many may go at once.
  final num perSecond;
  final int burst;

  /// The leader's transport commands per second, and their burst.
  final num commandsPerSecond;
  final int commandBurst;

  /// Clock pings per member per second, and their burst (past it a ping goes unanswered).
  final num pingsPerSecond;
  final int pingBurst;

  /// How long a request waits for answers.
  final int askMs;

  /// How far ahead of the host's clock (µs) a start may be scheduled, and how far behind it may already be.
  final int maxAheadUs, maxBehindUs;

  /// How long a member's rates are remembered after it was last heard.
  final int rateMemoryMs;

  String? get problem => perSecond <= 0 || burst < 1 || commandsPerSecond <= 0 || commandBurst < 1 || pingsPerSecond <= 0 ||
          pingBurst < 1 || askMs < 1 || maxAheadUs < 1 || maxBehindUs < 0
      ? 'a play-together setting is out of range'
      : null;
}

/// What a play-together message gives the host core to send: the [notice] for every member who speaks 1.3, the
/// [command] for the followers only, the [refused] answer for the sender.
class PlayOut {
  const PlayOut({this.notice, this.command, this.refused});
  final PlayNotice? notice;
  final PlayCommandNotice? command;
  final PlayRefused? refused;

  static const none = PlayOut();
}

class _Rate {
  _Rate(this.tokens, this.at);
  double tokens;
  int at;
}

/// The host's play together: who leads, who follows, the open request, and each member's rates. It sends nothing
/// itself: the host core passes on what each call returns. [capable] is every connected member who speaks 1.3 and
/// [unsupported] every other connected member, as the host core counts them at the call.
class PlayHub {
  PlayHub([this.settings = const PlaySettings()]);
  final PlaySettings settings;

  String? _leader, _asker;
  final _followers = <String, int?>{};
  final _asked = <String>{};
  final _declined = <String>[];
  int? _askUntil;
  List<String> _unsupported = const [];
  final _rates = <String, _Rate>{}, _commandRates = <String, _Rate>{}, _pingRates = <String, _Rate>{};

  /// The state now ([now]: the host's clock, ms).
  PlayState state(int now) => PlayState(
      leader: _leader,
      followers: Map.unmodifiable(_followers),
      asker: _asker,
      asked: List.unmodifiable(_asked),
      declined: List.unmodifiable(_declined),
      unsupported: _unsupported,
      askLeftMs: _askUntil == null ? null : max(0, _askUntil! - now));

  String? get leader => _leader;
  Set<String> get followers => _followers.keys.toSet();
  bool get active => _leader != null || _asker != null;

  bool _take(Map<String, _Rate> rates, String member, int now, num perSecond, int burst) {
    final r = rates[member] ??= _Rate(burst.toDouble(), now);
    r.tokens = min(burst.toDouble(), r.tokens + max(0, now - r.at) * perSecond / 1000);
    r.at = now;
    if (r.tokens < 1) return false;
    r.tokens -= 1;
    return true;
  }

  PlayOut _notice(int epoch, int now, [String? why]) => PlayOut(notice: PlayNotice(epoch: epoch, state: state(now), why: why));

  PlayOut _refuse(int epoch, int counter, String reason, String message) =>
      PlayOut(refused: PlayRefused(epoch: epoch, counter: counter, reason: reason, message: message));

  void _closeAsk() {
    _asker = null;
    _asked.clear();
    _askUntil = null;
  }

  void _clear() {
    _leader = null;
    _followers.clear();
    _declined.clear();
    _closeAsk();
  }

  /// [member]'s request or answer.
  PlayOut play(int epoch, String member, PlaySend m, int now, {required Set<String> capable, required List<String> unsupported}) {
    _unsupported = List.unmodifiable(unsupported.take(maxPlayMembers));
    if (!_take(_rates, member, now, settings.perSecond, settings.burst)) {
      return _refuse(epoch, m.counter, PlayRefused.rate, 'Too many play-together requests: wait a moment.');
    }
    switch (m.kind) {
      case PlayAsk.ask:
        if (_asker != null && _asker != member) {
          return _refuse(epoch, m.counter, PlayRefused.busy, 'Someone else is asking to lead: answer them first.');
        }
        if (_leader != null && _leader != member) {
          return _refuse(epoch, m.counter, PlayRefused.busy, 'Someone else leads playback now.');
        }
        final targets = {for (final c in capable) if (c != member && !_followers.containsKey(c)) c};
        if (targets.isEmpty) {
          return _refuse(epoch, m.counter, PlayRefused.alone,
              unsupported.isEmpty ? 'Nobody else here can follow yet.' : 'Nobody else here can follow: their C.A.W is older.');
        }
        _asker = member;
        _asked
          ..clear()
          ..addAll(targets.take(maxPlayMembers));
        _declined.clear();
        _askUntil = now + settings.askMs;
        return _notice(epoch, now);
      case PlayAsk.accept || PlayAsk.decline:
        if (_asker == null || _asker != m.leader || !_asked.contains(member)) {
          return _refuse(epoch, m.counter, PlayRefused.stale, 'That request is over.');
        }
        _asked.remove(member);
        if (m.kind == PlayAsk.accept) {
          _followers[member] = m.rtt;
          _leader = _asker;
        } else {
          if (_declined.length < maxPlayMembers) _declined.add(member);
        }
        String? why;
        if (_asked.isEmpty) {
          _closeAsk();
          if (_leader == null) why = PlayWhy.declined;
        }
        return _notice(epoch, now, why);
      case PlayAsk.end:
        if (member == _leader) {
          _clear();
          return _notice(epoch, now, PlayWhy.ended);
        }
        if (_followers.containsKey(member)) {
          _followers.remove(member);
          return _afterFollowerWent(epoch, now);
        }
        if (member == _asker) {
          _closeAsk();
          return _notice(epoch, now, PlayWhy.cancelled);
        }
        if (_asked.remove(member)) {
          if (_declined.length < maxPlayMembers) _declined.add(member);
          if (_asked.isEmpty) {
            _closeAsk();
            return _notice(epoch, now, _leader == null ? PlayWhy.declined : null);
          }
          return _notice(epoch, now);
        }
        return PlayOut.none;
      case PlayAsk.rtt:
        if (!_followers.containsKey(member)) return PlayOut.none;
        if (_followers[member] == m.rtt) return PlayOut.none;
        _followers[member] = m.rtt;
        return _notice(epoch, now);
    }
  }

  PlayOut _afterFollowerWent(int epoch, int now) {
    if (_followers.isEmpty && _asker == null) {
      _clear();
      return _notice(epoch, now, PlayWhy.alone);
    }
    return _notice(epoch, now);
  }

  /// The leader's transport command, stamped with [member]; [hostUs] is the host's steady clock now (µs).
  PlayOut command(int epoch, String member, PlayCommandSend m, int now, int hostUs) {
    if (!_take(_commandRates, member, now, settings.commandsPerSecond, settings.commandBurst)) {
      return _refuse(epoch, m.counter, PlayRefused.rate, 'Too many transport commands: wait a moment.');
    }
    if (member != _leader) return _refuse(epoch, m.counter, PlayRefused.notLeader, 'You don\'t lead playback now.');
    if (m.kind == PlayCue.start) {
      final at = m.at;
      if (at == null || at > hostUs + settings.maxAheadUs || at < hostUs - settings.maxBehindUs) {
        return _refuse(epoch, m.counter, PlayRefused.invalid, 'That start is too far from now.');
      }
    }
    if (_followers.isEmpty) return PlayOut.none;
    return PlayOut(
        command: PlayCommandNotice(epoch: epoch, from: member, kind: m.kind, step: m.step, at: m.kind == PlayCue.start ? m.at : null, join: m.join));
  }

  /// Whether [member]'s clock ping is answered (within its rate).
  bool ping(String member, int now) => _take(_pingRates, member, now, settings.pingsPerSecond, settings.pingBurst);

  /// [member] left the session (its last connection closed): a leader's leaving ends play together.
  PlayOut left(int epoch, String member, int now, {required List<String> unsupported}) {
    _unsupported = List.unmodifiable(unsupported.take(maxPlayMembers));
    if (member == _leader) {
      _clear();
      return _notice(epoch, now, PlayWhy.left);
    }
    if (_followers.containsKey(member)) {
      _followers.remove(member);
      return _afterFollowerWent(epoch, now);
    }
    if (member == _asker) {
      _closeAsk();
      return _notice(epoch, now, PlayWhy.cancelled);
    }
    if (_asked.remove(member)) {
      if (_asked.isEmpty) {
        _closeAsk();
        return _notice(epoch, now, _leader == null ? PlayWhy.expired : null);
      }
      return _notice(epoch, now);
    }
    return PlayOut.none;
  }

  /// Closes a request nobody finished answering in time, and forgets rates past their memory.
  PlayOut expire(int epoch, int now) {
    for (final r in [_rates, _commandRates, _pingRates]) {
      r.removeWhere((_, x) => now - x.at >= settings.rateMemoryMs);
    }
    final until = _askUntil;
    if (until == null || now < until) return PlayOut.none;
    _closeAsk();
    if (_leader == null) return _notice(epoch, now, PlayWhy.expired);
    return _notice(epoch, now);
  }

  /// Forgets everything (the session ended).
  void clear() {
    _clear();
    _unsupported = const [];
    _rates.clear();
    _commandRates.clear();
    _pingRates.clear();
  }
}

// -----------------------------------------------------------------------------------------------------------------
// The member's side

/// One clock sample: when the ping left ([sentUs]) and its answer came back ([backUs]) on this device's clock, and
/// the host's clock when it answered ([hostUs]).
class ClockSample {
  const ClockSample(this.sentUs, this.hostUs, this.backUs);
  final int sentUs, hostUs, backUs;

  int get rttUs => backUs - sentUs;

  /// The host's clock minus this device's, assuming the answer took as long as the ping (NTP's estimate).
  double get offsetUs => hostUs - (sentUs + backUs) / 2;
}

/// This device's offset to the host's clock from NTP-style pings: of the samples of the last [maxAgeUs] (at most
/// [keep]), the [best] with the shortest round trips, their offsets averaged. A short round trip bounds how
/// unevenly it can have been split, so its offset errs by at most half of it (the queueing that makes a round trip
/// long is what makes an offset wrong). Older samples age out, so a drift between the two clocks is followed.
class ClockSync {
  ClockSync({this.keep = 24, this.best = 3, this.maxAgeUs = 60 * 1000 * 1000});
  final int keep, best, maxAgeUs;
  final _samples = ListQueue<ClockSample>();

  /// The samples kept, oldest first.
  List<ClockSample> get samples => List.unmodifiable(_samples);

  /// Takes a sample, or drops it (returning false): a negative or over-long round trip, a time outside
  /// [0, [maxPlayClockUs]] on either clock, or, once [ready], an offset further from the estimate than its own round
  /// trip plus [playOffsetSlackUs] (an honest host's answer can't be: the true offset lies within half a round trip
  /// of each sample's). Samples older than [maxAgeUs] behind this one go.
  bool add(ClockSample s) {
    if (s.rttUs < 0 || s.rttUs > maxPlayRttUs) return false;
    if (s.sentUs < 0 || s.backUs > maxPlayClockUs || s.hostUs < 0 || s.hostUs > maxPlayClockUs) return false;
    // Aged samples go first, so a refused run can't keep a stale estimate alive past [maxAgeUs].
    while (_samples.isNotEmpty && s.backUs - _samples.first.backUs > maxAgeUs) {
      _samples.removeFirst();
    }
    final o = ready ? offsetUs : null;
    if (o != null && (s.offsetUs - o).abs() > s.rttUs + playOffsetSlackUs) return false;
    _samples.addLast(s);
    while (_samples.length > keep) {
      _samples.removeFirst();
    }
    return true;
  }

  List<ClockSample> get _best => (_samples.toList()..sort((a, b) => a.rttUs.compareTo(b.rttUs))).take(best).toList();

  /// The host's clock minus this device's (µs), or null before any sample.
  int? get offsetUs {
    final b = _best;
    if (b.isEmpty) return null;
    return (b.map((s) => s.offsetUs).reduce((a, x) => a + x) / b.length).round();
  }

  /// The shortest round trip kept (µs), or null before any sample.
  int? get rttUs => _samples.isEmpty ? null : _samples.map((s) => s.rttUs).reduce(min);

  /// Whether there are enough samples to schedule by: at least [best].
  bool get ready => _samples.length >= best;

  /// [localUs] on the host's clock, or null without an estimate.
  int? toHost(int localUs) {
    final o = offsetUs;
    return o == null ? null : localUs + o;
  }

  /// [hostUs] on this device's clock, or null without an estimate.
  int? toLocal(int hostUs) {
    final o = offsetUs;
    return o == null ? null : hostUs - o;
  }

  void clear() => _samples.clear();
}

/// This member's view of play together: the host's latest [state], why it last ended or closed ([why]), the host's
/// last refusal ([problem]), its clock offset to the host ([clock]) and the leader's commands as they arrive
/// ([onCommand], already checked: from the leader this member follows). [nowUs] is this device's steady clock (the
/// engine's, so a start lands on it).
class PlayClient {
  PlayClient({required this.self, required this.nowUs, ClockSync? clock}) : clock = clock ?? ClockSync();

  /// This member's id.
  final String self;
  int Function() nowUs;
  final ClockSync clock;

  PlayState state = PlayState.off;
  String? why, problem;

  /// Called after the state, a refusal or the clock estimate moved.
  void Function()? onChange;

  /// Called with each command from the leader this member follows.
  void Function(PlayCommandNotice command)? onCommand;

  int _n = 0, _pingN = 0;
  final _pings = <int, int>{};

  bool get leading => state.leader == self;
  bool get following => state.leader != null && state.followers.containsKey(self);

  /// The member this one follows, or null.
  String? get followed => following ? state.leader : null;

  /// The member asking this one to follow, while it hasn't answered.
  String? get askedBy => state.asker != null && state.asked.contains(self) ? state.asker : null;

  /// Whether this member's own request is open.
  bool get asking => state.asker == self;

  /// Whether play together concerns this member now (it leads, follows, asks or is asked): its clock is then kept.
  bool get involved => leading || following || asking || askedBy != null;

  /// Takes a host message; returns whether it was play together's.
  bool receive(HostMessage m) {
    switch (m) {
      case PlayNotice():
        state = m.state;
        if (m.why != null) why = m.why;
        if (state.active) problem = null;
        onChange?.call();
        return true;
      case PlayCommandNotice():
        if (m.from == state.leader && following) onCommand?.call(m);
        return true;
      case PlayRefused():
        problem = m.message;
        onChange?.call();
        return true;
      case ClockPong():
        final sent = _pings.remove(m.counter);
        if (sent == null) return true;
        clock.add(ClockSample(sent, m.at, nowUs()));
        onChange?.call();
        return true;
      default:
        return false;
    }
  }

  /// A clock ping to send now.
  ClockPing ping(int epoch) {
    final n = ++_pingN;
    _pings[n] = nowUs();
    while (_pings.length > 32) {
      _pings.remove(_pings.keys.first);
    }
    return ClockPing(epoch: epoch, counter: n);
  }

  PlaySend _send(int epoch, PlayAsk kind, {String? leader, int? rtt}) {
    if (kind != PlayAsk.rtt) problem = null;
    return PlaySend(epoch: epoch, counter: ++_n, kind: kind, leader: leader, rtt: rtt);
  }

  PlaySend ask(int epoch) => _send(epoch, PlayAsk.ask);
  PlaySend accept(int epoch, String leader) => _send(epoch, PlayAsk.accept, leader: leader, rtt: _rtt);
  PlaySend decline(int epoch, String leader) => _send(epoch, PlayAsk.decline, leader: leader);
  PlaySend end(int epoch) => _send(epoch, PlayAsk.end);
  PlaySend rtt(int epoch) => _send(epoch, PlayAsk.rtt, rtt: _rtt);

  int? get _rtt => clock.rttUs?.clamp(0, maxPlayRttUs);

  /// The leader's command: play from [step] at host-clock [atHostUs]; [join] for a start meant only for followers
  /// not playing yet (one who already plays along keeps going).
  PlayCommandSend start(int epoch, double step, int atHostUs, {bool join = false}) =>
      PlayCommandSend(epoch: epoch, counter: ++_n, kind: PlayCue.start, step: step, at: atHostUs, join: join);
  PlayCommandSend stop(int epoch, double step) => PlayCommandSend(epoch: epoch, counter: ++_n, kind: PlayCue.stop, step: step);
  PlayCommandSend locate(int epoch, double step) => PlayCommandSend(epoch: epoch, counter: ++_n, kind: PlayCue.locate, step: step);

  /// Forgets the state (joined again, or left): the host sends its own after a welcome. The clock goes too, since a
  /// new host has another.
  void reset() {
    state = PlayState.off;
    why = null;
    problem = null;
    _pings.clear();
    clock.clear();
    onChange?.call();
  }
}

/// Whether [step] is a step a command may carry.
bool isPlayStep(double step) => step.isFinite && step >= 0 && step <= maxPlayStep;

/// The safety the leader adds to the start margin (µs): the UI isolate, the engine's command queue and a late
/// clock sample's error. Assumption, unmeasured: 150 ms covers them on a phone.
const int playSafetyUs = 150 * 1000;

/// The round trip assumed for a member that reported none yet (µs).
const int playUnknownRttUs = 250 * 1000;

/// How far ahead (µs) the leader schedules a start: its own one-way time to the host plus the slowest follower's
/// from it (each half its round trip, [playUnknownRttUs] when unknown) and [playSafetyUs], between 150 ms and 2 s,
/// so the command reaches every follower before the start.
int playStartMarginUs({int? leaderRttUs, Iterable<int?> followerRttUs = const []}) {
  final lead = (leaderRttUs ?? playUnknownRttUs) ~/ 2;
  var far = 0;
  for (final r in followerRttUs) {
    far = max(far, (r ?? playUnknownRttUs) ~/ 2);
  }
  return (lead + far + playSafetyUs).clamp(playSafetyUs, 2 * 1000 * 1000);
}
