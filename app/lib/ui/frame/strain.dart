// Lightens the glass while the audio is under strain: recent overruns, or the device hot or saving power (owner,
// 2026-11-09). It sets Glass.strained and redraws the app when that changes, and clears it once things calm down.
import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../engine/execution.dart';
import '../../model/app_state.dart';
import '../glass.dart';

class GlassStrainWatcher extends StatefulWidget {
  const GlassStrainWatcher({super.key, required this.state, required this.child});
  final AppState state;
  final Widget child;

  /// How long after the last overrun the blur stays off.
  static const calm = Duration(seconds: 20);

  /// Whether glass should be lightened now, given the last overrun and the device's pressure signal.
  static bool strainedNow({DateTime? lastOverrun, required DateTime now, required EnginePressure pressure}) =>
      (lastOverrun != null && now.difference(lastOverrun) < calm) ||
      pressure == EnginePressure.batterySaver ||
      pressure == EnginePressure.thermalHot ||
      pressure == EnginePressure.thermalCritical;

  @override
  State<GlassStrainWatcher> createState() => _GlassStrainWatcherState();
}

class _GlassStrainWatcherState extends State<GlassStrainWatcher> {
  int _overruns = 0;
  DateTime? _lastOverrun;
  DateTime _lastCheck = DateTime.fromMillisecondsSinceEpoch(0);

  // The meters stop ticking when the app is idle, so the strain is also checked every few seconds: the blur comes
  // back after a calm spell, and heat or battery saver are noticed while stopped. Only while the app is in front:
  // behind it, nothing shows the glass; it is checked at once on return.
  Timer? _timer;

  /// Whether the every-few-seconds check is scheduled (tests).
  @visibleForTesting
  bool get checking => _timer != null;

  @override
  void initState() {
    super.initState();
    _overruns = widget.state.meters.overloaded;
    widget.state.tick.addListener(_check);
    widget.state.foreground.addListener(_follow);
    _follow(now: false);  // (in initState: no rebuild of the tree from here)
  }

  @override
  void didUpdateWidget(GlassStrainWatcher old) {
    super.didUpdateWidget(old);
    if (old.state != widget.state) {
      old.state.tick.removeListener(_check);
      old.state.foreground.removeListener(_follow);
      widget.state.tick.addListener(_check);
      widget.state.foreground.addListener(_follow);
      _follow(now: false);  // (during a build)
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    widget.state.tick.removeListener(_check);
    widget.state.foreground.removeListener(_follow);
    super.dispose();
  }

  // The periodic check runs while the app is in front, and checks at once on coming back.
  void _follow({bool now = true}) {
    if (widget.state.foreground.value) {
      if (_timer != null) return;
      _timer = Timer.periodic(const Duration(seconds: 3), (_) => _check());
      if (now) _check();
    } else {
      _timer?.cancel();
      _timer = null;
    }
  }

  void _check() {
    final now = DateTime.now();
    final overruns = widget.state.meters.overloaded;
    if (overruns > _overruns) _lastOverrun = now;
    _overruns = overruns;
    // The meters tick often; once a second is plenty for this.
    if (now.difference(_lastCheck) < const Duration(seconds: 1)) return;
    _lastCheck = now;
    final strained = GlassStrainWatcher.strainedNow(
        lastOverrun: _lastOverrun, now: now, pressure: EngineExecutionPolicy.runtimePressure);
    if (strained == Glass.strained) return;
    Glass.strained = strained;
    // The glass reads Glass.blur when it builds: rebuild everything once so the change shows.
    void rebuild(Element e) {
      e.markNeedsBuild();
      e.visitChildren(rebuild);
    }

    if (mounted) (context as Element).visitChildren(rebuild);
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
