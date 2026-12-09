// AppState's side of play together (collab, lib/model/collab/play_together.dart): the transport's lead (who says
// what Play, Stop and a scrub do while it is on), a start scheduled on the engine's clock, a stop and a locate to a
// leader's step, and the step a playing song reaches after some seconds.
// ignore_for_file: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
part of '../app_state.dart';

/// Who decides the transport while play together is on ([AppState.transportLead]). Following, this device's Play,
/// Stop and scrub do nothing (the leader's drive it). Leading, a Play or a scrub while playing goes to [leadStart]
/// (which schedules it for everyone and starts it here with [AppStatePlayTogether.scheduledStart]); a stop, a pause
/// and a scrub while stopped happen here as always and are then passed on ([leadStop], [leadLocate]).
abstract interface class TransportLead {
  bool get following;
  bool get leading;

  /// Plays from [step] for everyone; false when it can't be scheduled (no clock estimate yet): then Play plays here
  /// as usual.
  bool leadStart(double step);
  void leadStop(double step);
  void leadLocate(double step);
}

extension AppStatePlayTogether on AppState {
  /// Whether this device's own transport controls are off (it follows someone's).
  bool get transportFollows => transportLead?.following ?? false;

  /// The output's whole latency in ns, whether or not compensation is on: a start meant to be heard at T is
  /// scheduled this much before T.
  int get outputLatencyNs => (latency.outputTotalMs * 1e6).round();

  /// Plays from [step] at [timeNs] on the engine's clock ([Engine.playAtTime], silent until then); false without an
  /// engine or a sound card. While playing, the engine stops first.
  bool scheduledStart(double step, int timeNs) {
    final e = engine;
    if (e == null) return false;
    if (useAudioDevice && !e.audioOn) {
      if (_openAudio(e) != null) {
        notifyListeners();
        return false;
      }
    }
    final at = step.clamp(0.0, math.max(0, project.engineLoopSteps - 1).toDouble()).toDouble();
    _markPlayStart(at);
    if (!e.playAtTime(at, timeNs)) return false; // the engine's queue stayed full: nothing changed
    pausedStep = null;
    _paused = false;
    _settleStop = false;
    _transportOn = true;
    meters = e.meters();
    _readPlayhead();
    _poller.wake();
    notifyListeners();
    return true;
  }

  /// Stops at once and leaves the playhead at the leader's [step].
  void followStop(double step) {
    final e = engine;
    _transportOn = false;
    _paused = false;
    pausedStep = step.clamp(0.0, math.max(0, project.engineLoopSteps - 1).toDouble()).toDouble();
    _settleStop = false; // where the leader stopped, not where this engine did
    if (e != null) {
      e.stop();
      meters = e.meters();
      _readPlayhead();
      _poller.wake();
    }
    notifyListeners();
  }

  /// Stopped, the next play starts at the leader's [step].
  void followLocate(double step) {
    final e = engine;
    if (_paused && e != null) e.stop();
    pausedStep = step.clamp(0.0, math.max(0, project.engineLoopSteps - 1).toDouble()).toDouble();
    _settleStop = false;
    notifyListeners();
  }

  /// Where the engine renders now, in sixteenth steps (stopped: where play starts).
  double get leadStepNow => renderStep;

  /// The step a song playing from [step] reaches [seconds] later, over the tempo map, wrapped over the loop (the
  /// loop range when on, else the song) as the engine wraps: in seconds with a modulo, so any time (a hostile
  /// host's, say) costs the same, and a tempo change across the loop is honoured. Non-finite input stays at [step].
  double stepAfter(double step, double seconds) {
    final p = project;
    if (!step.isFinite || !seconds.isFinite) return step.isFinite ? step : 0;
    final (from, to) = p.loopsRange ? (p.loopStartSteps.toDouble(), p.loopEndSteps.toDouble()) : (0.0, p.engineLoopSteps.toDouble());
    var t = p.secondsAtStep(step) + seconds;
    final start = p.secondsAtStep(from), end = p.secondsAtStep(to);
    final span = end - start;
    if (step < to && span > 0 && t >= end) t = start + (t - end) % span;
    final s = p.stepAtSeconds(t);
    return s.isFinite && s > 0 ? s : 0;
  }
}
