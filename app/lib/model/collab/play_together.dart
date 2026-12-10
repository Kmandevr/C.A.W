// Play together on this device (protocol 1.3; owner, 2026-12-09): ties the session's play-together side (PlayLink)
// to the transport. It keeps the clock estimate to the host fresh with one-shot pings only while play together
// concerns this device (no timer otherwise); leading, it schedules each Play (and a scrub while playing) a margin
// ahead on the host's clock, starts it here at that moment and sends it, and passes Stop, pause and a scrub while stopped on; following, it turns each of
// the leader's commands into this engine's own clock (a scheduled start, playAtTime) and keeps this device's own
// transport controls off. The AI member has no part in it: there is no `as` on play messages and no MCP tool.
import 'dart:async';
import 'dart:math';

import 'package:caw_collab/caw_collab.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;

import '../app_state.dart';
import 'link.dart';

/// What play together needs of the transport (AppState through [AppPlayTransport]; a fake in tests).
abstract interface class PlayTransport {
  /// The engine's steady clock (ns; the MIDI clock playAtTime is on), or null without an engine.
  int? get clockNs;

  /// The output's latency (ns): a start meant to be heard at T is scheduled this much before.
  int get outputLatencyNs;
  bool get transportOn;

  /// Where the engine renders now, and where a stopped transport would start (steps).
  double get leadStepNow;
  double get stoppedStep;
  double stepAfter(double step, double seconds);
  bool scheduledStart(double step, int timeNs);
  void followStop(double step);
  void followLocate(double step);
  set transportLead(TransportLead? lead);

  /// The transport's controls changed whether they are on (following began or ended).
  void transportChanged();
}

/// [PlayTransport] over the app's state.
class AppPlayTransport implements PlayTransport {
  AppPlayTransport(this.state);
  final AppState state;

  @override
  int? get clockNs => state.engine?.midiClockNs;
  @override
  int get outputLatencyNs => state.outputLatencyNs;
  @override
  bool get transportOn => state.transportOn;
  @override
  double get leadStepNow => state.leadStepNow;
  @override
  double get stoppedStep => state.pausedStep ?? 0;
  @override
  double stepAfter(double step, double seconds) => state.stepAfter(step, seconds);
  @override
  bool scheduledStart(double step, int timeNs) => state.scheduledStart(step, timeNs);
  @override
  void followStop(double step) => state.followStop(step);
  @override
  void followLocate(double step) => state.followLocate(step);
  @override
  set transportLead(TransportLead? lead) => state.transportLead = lead;
  @override
  // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
  void transportChanged() => state.notifyListeners();
}

class PlayTogether implements TransportLead {
  PlayTogether(this.link, this.transport, {required this.changes});

  final PlayLink link;
  final PlayTransport transport;

  /// Each change of the session (the link's).
  final Stream<void> changes;

  /// Pings go every [burstEvery] while the estimate has fewer than [burst] samples, then every [pingEvery].
  static const burst = 8;
  static const burstEvery = Duration(milliseconds: 250);
  static const pingEvery = Duration(seconds: 2);

  /// A start this close (µs) or already past on arrival is moved this far ahead, the step moved on to match.
  static const minLeadUs = 20 * 1000, catchUpUs = 40 * 1000;

  /// A start further ahead of the host's clock (µs) than the host itself allows is dropped, as is one further
  /// behind than [maxBehindUs] plus a round trip (PlaySettings' defaults: a host can't be trusted to keep its own).
  static const maxAheadUs = 10 * 1000 * 1000, maxBehindUs = 2 * 1000 * 1000;

  /// A follower reports its round trip at most this often, when it moved by a quarter.
  static const rttEveryUs = 5 * 1000 * 1000;

  // Where nothing can be measured (no engine): a time that makes any sample's round trip negative, so it is dropped.
  static const _noClock = -(1 << 60);

  StreamSubscription<void>? _sub;
  Timer? _ping;
  int _lastRttSentUs = -(1 << 60);
  int? _seenSample;
  int? _rttSent;
  bool _wasFollowing = false, _wasLeading = false, _started = false;
  Set<String> _followers = const {};

  // Leading: followers that haven't been sent a start for the song now playing (the clock wasn't ready, or the
  // send failed); a join goes to them once it can.
  final _unstarted = <String>{};

  PlayClient? get _c => link.playClient;

  /// Whether a ping is scheduled (only while play together concerns this device).
  @visibleForTesting
  bool get pinging => _ping != null;

  /// Sends the next ping now (tests, instead of waiting for the timer).
  @visibleForTesting
  void pingNow() => _sendPing();

  int get _nowUs {
    final ns = transport.clockNs;
    return ns != null ? ns ~/ 1000 : _noClock;
  }

  void attach() {
    link.playClockUs = () => _nowUs;
    link.onPlayCommand = _command;
    transport.transportLead = this;
    _sub = changes.listen((_) => _changed());
    _changed();
  }

  void dispose() {
    _sub?.cancel();
    _ping?.cancel();
    _ping = null;
    if (link.onPlayCommand == _command) link.onPlayCommand = null;
    transport.transportLead = null;
  }

  @override
  bool get following => _c?.following ?? false;
  @override
  bool get leading => _c?.leading ?? false;

  /// Sends a ping now and schedules the next (one-shot): every [burstEvery] until [burst] samples, then every
  /// [pingEvery]; nothing while play together doesn't concern this device or there is no engine to time it on.
  void _sendPing() {
    _ping?.cancel();
    _ping = null;
    final c = _c;
    if (c == null || !c.involved || transport.clockNs == null) return;
    link.sendPlay(c.ping);
    _ping = Timer(c.clock.samples.length < burst ? burstEvery : pingEvery, _sendPing);
  }

  void _changed() {
    final c = _c;
    final f = c?.following ?? false, l = c?.leading ?? false;
    if (f != _wasFollowing || l != _wasLeading) {
      if (!f) _started = false;
      if (!l) _unstarted.clear();
      if (f && !_wasFollowing) _rttSent = c?.clock.rttUs;
      _wasFollowing = f;
      _wasLeading = l;
      transport.transportChanged();
    }
    // The clock is kept only while play together concerns this device.
    if (c != null && c.involved) {
      if (_ping == null) _sendPing();
    } else {
      _ping?.cancel();
      _ping = null;
    }
    // A pong that was kept: the newest sample changed.
    final samples = c?.clock.samples ?? const <ClockSample>[];
    final last = samples.isEmpty ? null : samples.last.backUs;
    if (c != null && last != null && last != _seenSample) _sample(c);
    _seenSample = last;
    // Leading, new followers start in with the song where it is (or stopped where it stands).
    final now = l ? c!.state.followers.keys.toSet() : const <String>{};
    final fresh = now.difference(_followers);
    _unstarted.retainAll(now);
    _followers = now;
    if (l && fresh.isNotEmpty) {
      if (transport.transportOn) {
        _unstarted.addAll(fresh);
        _joinUnstarted();
      } else {
        link.sendPlay((e) => c!.stop(e, transport.stoppedStep));
      }
    }
  }

  /// A pong came: a follower reports its round trip when it moved by a quarter (at most every [rttEveryUs]); a
  /// leader whose clock just became ready starts the followers still waiting.
  void _sample(PlayClient c) {
    final now = _nowUs;
    final rtt = c.clock.rttUs, sent = _rttSent;
    if (c.following && rtt != null && now - _lastRttSentUs >= rttEveryUs && (sent == null || (rtt - sent).abs() * 4 > sent)) {
      _lastRttSentUs = now;
      _rttSent = rtt;
      link.sendPlay(c.rtt);
    }
    if (c.leading) _joinUnstarted();
  }

  void _joinUnstarted() {
    if (_unstarted.isEmpty || !transport.transportOn) return;
    if (_sendStart(transport.leadStepNow, join: true)) _unstarted.clear();
  }

  int get _marginUs {
    final c = _c!;
    return playStartMarginUs(leaderRttUs: c.clock.rttUs, followerRttUs: c.state.followers.values);
  }

  // A join: the step the leader will be heard at when the followers start, the leader itself playing on.
  bool _sendStart(double step, {bool join = false}) {
    final c = _c;
    final now = _nowUs;
    if (c == null || !c.clock.ready || now == _noClock) return false;
    final margin = _marginUs;
    final atLocal = now + margin;
    final atHost = c.clock.toHost(atLocal)!;
    if (atHost < 0 || atHost > maxPlayClockUs) return false;
    final from = join ? transport.stepAfter(step, (margin * 1000 - transport.outputLatencyNs) / 1e9) : step;
    if (!join && !transport.scheduledStart(from, atLocal * 1000 - transport.outputLatencyNs)) return false;
    final sent = link.sendPlay((e) => c.start(e, from, atHost, join: join));
    if (!join) {
      // Everyone gets this start, or (not sent) a join once the link is back.
      _unstarted
        ..clear()
        ..addAll(sent ? const <String>{} : _followers);
      return true;
    }
    return sent;
  }

  @override
  bool leadStart(double step) {
    if (!leading) return false;
    final c = _c!;
    if (!c.clock.ready) {
      // Plays here as usual; the followers get a join once the clock is ready.
      _unstarted.addAll(_followers);
      if (_ping == null) _sendPing();
      return false;
    }
    return _sendStart(step);
  }

  @override
  void leadStop(double step) {
    final c = _c;
    if (c == null || !c.leading) return;
    _unstarted.clear();
    link.sendPlay((e) => c.stop(e, step));
  }

  @override
  void leadLocate(double step) {
    final c = _c;
    if (c != null && c.leading) link.sendPlay((e) => c.locate(e, step));
  }

  void _command(PlayCommandNotice cmd) {
    final c = _c;
    if (c == null || !c.following) return;
    switch (cmd.kind) {
      case PlayCue.start:
        if (cmd.join && _started) return; // already playing along
        _started = false; // until this start is scheduled here
        // Never from too few samples: wait for the next start or a join (the pings are on while following).
        final now = _nowUs;
        final hostNow = c.clock.ready && now != _noClock ? c.clock.toHost(now) : null;
        if (hostNow == null) return;
        // A host's time far from its own clock is dropped: no step or time is worked out from it.
        final at = cmd.at!;
        if (at > hostNow + maxAheadUs || at < hostNow - maxBehindUs - (c.clock.rttUs ?? 0)) return;
        var atLocal = c.clock.toLocal(at)!;
        var step = cmd.step;
        if (atLocal < now + minLeadUs) {
          // Late (a slow link, a stall): start a moment from now, further into the song by as much.
          final late = now + catchUpUs - atLocal;
          step = transport.stepAfter(step, late / 1e6);
          atLocal = now + catchUpUs;
        }
        _started = transport.scheduledStart(max(0, step), atLocal * 1000 - transport.outputLatencyNs);
      case PlayCue.stop:
        _started = false; // stopped with the leader: its next start or a join starts this device
        transport.followStop(cmd.step);
      case PlayCue.locate:
        transport.followLocate(cmd.step);
    }
  }
}
