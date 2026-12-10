// The startup screen (owner's "waveform reveal", 2026-11-12): the crow draws itself from a moving waveform line on its
// own clock, the real loading steps tick off under it, the version shows, and it fades away once loading is done.
import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';

import '../model/app_state.dart';
import '../model/easter_eggs.dart';
import '../model/startup_progress.dart';
import '../model/updates/update_service.dart';
import '../version.dart';
import 'app_prompts.dart';
import 'motion.dart';
import 'theme.dart';

/// The startup screen's background, the same in every theme: the native splash (Android's launch theme, the Windows
/// and Linux window) is this colour, so the first Flutter frame shows no flash. Neon's dark background.
const Color startupBackground = Color(0xFF07070B);

// The startup screen's own colours (fixed, like the background): Neon's dark text and the logo's sheen and eye.
const Color _text = Color(0xFFE9E9F2);
const Color _dim = Color(0xFF8C8CA3);
const Color _green = Color(0xFF39FF14);
const Color _cyan = Color(0xFF1FD8FF);
const Color _violet = Color(0xFFB46CFF);
const Color _pink = Color(0xFFFF2BD6);

/// How long the reveal takes: the wave runs in, the crow's outline traces, the logo fades in (owner, 2026-12-02: 3 to 5
/// s is fine, smooth over fast). It runs on its own clock, never driven by loading, and plays to its end unless
/// Settings › Look and feel › Motion › Full startup animation is off, when loading that ends sooner cuts it short
/// ([StartupGate]).
const Duration revealDuration = Duration(milliseconds: 3400);

/// The shortest time between two changes the step list shows (a row appearing, a row ticking off): loading reports
/// its steps in bursts (the last three often within a frame or two), and the list shows them one after another,
/// never ahead of loading. Half this once the reveal has ended, so a launch that is waiting catches up promptly.
const Duration stepPace = Duration(milliseconds: 260);

/// The screen's fade out over the app at Full and Reduced motion (none with motion Off).
const Duration startupFadeDuration = Duration(milliseconds: 420);

/// One breath of the waveform that idles behind the crow when the reveal has ended and loading has not.
const Duration idleBreath = Duration(milliseconds: 6000);

/// The crow logo, precached as the reveal starts.
const AssetImage _logoImage = AssetImage('assets/logo/caw_mark.png');

/// The open-alpha notice and the copyright under the version (owner, 2026-11-12).
const String openAlphaNotice = 'Open alpha: expect rough edges and unexpected issues.';
const String copyrightLine = '© 2026 AutoStacc';

/// Shows [child] (the app) with the startup screen in front until [state] is ready and, with
/// [Settings.fullStartupAnimation] on (the default), the reveal has played to its end and the step list has caught up
/// (the screen is at rest, [StartupScreen.onRest]); then fades the screen out over
/// the app, which takes input from the moment the fade starts. The app is built only then, under the screen, so its
/// first build and every rebuild while loading never take a frame from the reveal; the fade starts on the frame after.
/// A launch still loading after [timeout] shows the app anyway ([AppState.startupTimedOut] says which step stuck).
class StartupGate extends StatefulWidget {
  const StartupGate({super.key, required this.state, required this.child, this.timeout = const Duration(seconds: 10)});
  final AppState state;
  final Widget child;
  final Duration timeout;

  @override
  State<StartupGate> createState() => _StartupGateState();
}

class _StartupGateState extends State<StartupGate> with SingleTickerProviderStateMixin {
  late bool _ready = widget.state.ready;
  late bool _shown = !_ready;
  late bool _buildChild = _ready; // the app is built once the screen starts to leave
  bool _atRest = false;
  bool _leaving = false;
  late final AnimationController _fade = AnimationController(vsync: this, value: 1)
    ..addStatusListener((status) {
      if (status == AnimationStatus.dismissed && mounted) _hide();
    });

  // Eases out of the screen: the app shows through gently, then the last of the crow goes.
  late final Animation<double> _fadeCurve = CurvedAnimation(parent: _fade, curve: Curves.easeInOutCubic);

  Timer? _limit;

  @override
  void initState() {
    super.initState();
    widget.state.addListener(_changed);
    if (!_ready) _limit = Timer(widget.timeout, widget.state.startupTimedOut);
    AppPrompts.startupInFront.value = _shown; // the first-run page and update prompts wait until it has gone
  }

  void _hide() {
    setState(() => _shown = false);
    AppPrompts.startupInFront.value = false;
  }

  @override
  void dispose() {
    _limit?.cancel();
    widget.state.removeListener(_changed);
    _fade.dispose();
    AppPrompts.startupInFront.value = false;
    super.dispose();
  }

  void _changed() {
    if (_ready == widget.state.ready || !mounted) return;
    setState(() => _ready = widget.state.ready);
    if (_ready) _limit?.cancel();
    _maybeLeave();
  }

  void _rest(bool atRest) {
    _atRest = atRest;
    if (mounted) _maybeLeave();
  }

  // Leaves once loading is done and, when the full animation is asked for, the screen is at rest too.
  void _maybeLeave() {
    if (!_ready || !_shown || _leaving) return;
    if (widget.state.settings.fullStartupAnimation && !_atRest) return;
    setState(() {
      _leaving = true;
      _buildChild = true;
    });
    final d = Motion.fade(startupFadeDuration, Motion.of(context));
    if (d == Duration.zero) {
      _hide();
    } else {
      // The app's first frame (its heaviest) is drawn under the still screen; the fade starts on the next one, so
      // it runs smoothly from its first step.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        _fade
          ..duration = d
          ..reverse();
      });
    }
  }

  @override
  Widget build(BuildContext context) => Stack(fit: StackFit.passthrough, children: [
        _buildChild ? widget.child : const ColoredBox(color: startupBackground, child: SizedBox.expand()),
        if (_shown)
          Positioned.fill(
            child: IgnorePointer(
              ignoring: _leaving,
              child: FadeTransition(
                  opacity: _fadeCurve,
                  child: StartupScreen(
                      progress: widget.state.startup,
                      version: appVersion,
                      waiting: !_ready,
                      onRest: _rest,
                      updateLine: UpdateService.running?.startupLine)),
            ),
          ),
      ]);
}

/// The startup screen itself: the logo (revealed from a waveform at Full motion, still otherwise), the loading
/// steps as [progress] reports them, and [version].
class StartupScreen extends StatefulWidget {
  const StartupScreen({super.key, required this.progress, required this.version, this.updateLine, this.onRest,
      this.waiting = false, this.now, this.blink});
  final StartupProgress progress;
  final String version;

  /// Called when the screen comes to rest (true: the reveal has ended, at once when motion shows the still logo, and
  /// the step list shows every change loading has reported) and when a later step moves it again (false).
  final ValueChanged<bool>? onRest;

  /// Loading is still going ([StartupGate]): once the reveal has ended, the waveform idles behind the crow, breathing,
  /// so a slow launch never looks frozen.
  final bool waiting;

  /// "Update available: vX" when an earlier launch's check found one (startup never waits on the network).
  final String? updateLine;

  /// The date the crow dresses for, and whether it blinks this launch (null: today, and now and then); for tests.
  final DateTime? now;
  final bool? blink;

  @override
  State<StartupScreen> createState() => _StartupScreenState();
}

class _StartupScreenState extends State<StartupScreen> with TickerProviderStateMixin {
  // A Ticker, so the reveal runs at the display's real rate on its own clock; it stops when the reveal ends.
  late final AnimationController _reveal = AnimationController(vsync: this, duration: revealDuration)
    ..addStatusListener((status) {
      if (status == AnimationStatus.completed) _done();
    });
  bool _told = false, _ended = false, _caughtUp = true;
  bool? _restTold;

  // The waveform breathing behind the crow while loading outlasts the reveal: its phase (repeating) and its fade in.
  late final AnimationController _breath = AnimationController(vsync: this, duration: idleBreath);
  late final AnimationController _breathIn = AnimationController(vsync: this, duration: const Duration(milliseconds: 900));

  /// The crow's dress today, and its rare blink (an eyelid 0 to 1, after the reveal).
  late final CrowSeason _season = crowSeasonOn(widget.now ?? DateTime.now());
  late final bool _blinks = widget.blink ?? startupBlinks(math.Random());
  // A short wait, the lid down and up again: on the controller, so no timer outlives the screen.
  late final AnimationController _lid = AnimationController(vsync: this, duration: const Duration(milliseconds: 500));

  void _done() {
    if (_told) return;
    _told = true;
    if (_blinks && _moving == true) _lid.forward(from: 0);
    _ended = true; // the list's pace quickens; the idle may start
    // From the reveal's last tick, a rebuild; from didChangeDependencies (no motion) the build that follows has it.
    if (mounted && SchedulerBinding.instance.schedulerPhase != SchedulerPhase.persistentCallbacks) setState(() {});
    _idle();
    _tellRest();
  }

  void _caught(bool caughtUp) {
    _caughtUp = caughtUp;
    _tellRest();
  }

  // Tells the gate when the screen comes to rest or moves again: at once (loading's change has to reach it before
  // loading's end does), or after this frame when it is building or laying out, where the gate's setState can't run.
  void _tellRest() {
    final rest = _told && _caughtUp;
    if (rest == _restTold) return;
    _restTold = rest;
    if (SchedulerBinding.instance.schedulerPhase != SchedulerPhase.persistentCallbacks) {
      widget.onRest?.call(rest);
      return;
    }
    SchedulerBinding.instance.addPostFrameCallback((_) {
      if (mounted && _restTold == rest) widget.onRest?.call(rest);
    });
    SchedulerBinding.instance.ensureVisualUpdate();
  }

  // The breathing wave, at Full motion only, while loading is still going once the reveal has ended.
  void _idle() {
    if (!_ended || _moving != true || !widget.waiting || _breath.isAnimating) return;
    _breathIn.forward();
    _breath.repeat();
  }

  @override
  void didUpdateWidget(StartupScreen old) {
    super.didUpdateWidget(old);
    _idle();
  }
  late final Animation<double> _logo = CurvedAnimation(parent: _reveal, curve: const Interval(0.7, 1, curve: Curves.easeOut));
  bool? _moving;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // Full motion reveals; Reduced, Off and the Minimal profile show the still logo (owner's D3).
    final moving = Motion.of(context) == MotionLevel.full;
    if (moving == _moving) return;
    // The logo decodes while the wave runs (off the UI isolate), so it is ready when it fades in at 70%.
    if (_moving == null) unawaited(precacheImage(_logoImage, context).catchError((Object _) {}));
    _moving = moving;
    if (moving && _told) {
      _idle(); // the reveal has ended (or was skipped): it never plays again, but the wait may breathe
    } else if (moving) {
      // The reveal's clock starts once the first frames are on screen: the first frame is the launch's slowest (the
      // engine's first pipelines, the fonts, the logo decoding), and a clock started on it would jump past the gap.
      // Motion may leave Full within those frames (the still logo is then shown, and the reveal counts as ended).
      _afterFrames(2, () {
        if (_moving == true && !_told) _reveal.forward(from: 0);
      });
    } else {
      _reveal.value = 1; // stops a reveal under way
      _breath.stop();
      _breathIn.value = 0;
      _done();
    }
  }

  void _afterFrames(int frames, VoidCallback then) {
    SchedulerBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (frames <= 1) return then();
      SchedulerBinding.instance.scheduleFrame();
      _afterFrames(frames - 1, then);
    });
  }

  @override
  void dispose() {
    _lid.dispose();
    _reveal.dispose();
    _breath.dispose();
    _breathIn.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Material(
        color: startupBackground,
        child: SafeArea(
          child: LayoutBuilder(builder: (context, box) {
            final logo = math.min(box.maxWidth * 0.36, box.maxHeight * 0.24).clamp(64.0, 148.0);
            final listWidth = math.min(280.0, box.maxWidth - 32);
            final plain = Image(
                image: _logoImage, width: logo, height: logo, filterQuality: FilterQuality.medium, semanticLabel: 'C.A.W.');
            // The seasonal dress and the blink draw over the logo; the logo itself is never redrawn.
            final image = _season == CrowSeason.none && !_blinks
                ? plain
                : SizedBox.square(
                    dimension: logo,
                    child: CustomPaint(
                        key: ValueKey('startup-crow-${_season.name}'),
                        foregroundPainter: CrowDressPainter(season: _season, lid: _lid),
                        child: plain));
            return Column(children: [
              const Spacer(flex: 5),
              // Layers of their own: the reveal repaints every frame without the steps and lines, and a step that
              // changes repaints none of the reveal.
              RepaintBoundary(
                child: SizedBox(
                  width: box.maxWidth,
                  height: logo,
                  child: _moving == true
                      ? CustomPaint(
                          // After the reveal the reveal's painter draws nothing; the idle wave takes its place.
                          painter: _ended
                              ? IdleWavePainter(_breath, _breathIn, logoSize: logo)
                              : WaveformRevealPainter(_reveal, logoSize: logo),
                          child: Center(child: FadeTransition(opacity: _logo, child: image)),
                        )
                      : Center(child: image),
                ),
              ),
              const SizedBox(height: 28),
              RepaintBoundary(
                  child: SizedBox(
                      width: listWidth,
                      child: _StepList(progress: widget.progress, fast: _ended, onCaughtUp: _caught))),
              const Spacer(flex: 6),
              // The version (and an update an earlier check found), the open-alpha notice and the copyright: small
              // and quiet, fading in with the steps.
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: _Appear(
                  child: Column(children: [
                    for (final line in [
                      'v${widget.version}',
                      ?widget.updateLine,
                      openAlphaNotice,
                      copyrightLine,
                    ])
                      Padding(
                        padding: const EdgeInsets.only(top: 2),
                        child: Text(line,
                            textAlign: TextAlign.center,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                                fontFamily: Neon.mono, fontSize: 11, height: 1.3, color: _dim, letterSpacing: 0.5)),
                      ),
                  ]),
                ),
              ),
              const SizedBox(height: 16),
            ]);
          }),
        ),
      );
}

/// The startup crow's seasonal dress (a scarf, a party hat, a pumpkin beside it) and its eyelid, drawn over the logo
/// in the logo's own coordinates ([WaveformRevealPainter._svg]).
class CrowDressPainter extends CustomPainter {
  CrowDressPainter({required this.season, required this.lid}) : super(repaint: lid);
  final CrowSeason season;
  final Animation<double> lid;

  @override
  void paint(Canvas canvas, Size size) {
    final k = size.width / 512;
    Offset at(double x, double y) => WaveformRevealPainter._svg((x, y)) * k;
    switch (season) {
      case CrowSeason.scarf:
        final band = Paint()
          ..color = const Color(0xFFE0304E)
          ..style = PaintingStyle.stroke
          ..strokeWidth = 26 * k
          ..strokeCap = StrokeCap.round;
        canvas.drawLine(at(170, 392), at(300, 356), band);
        canvas.drawLine(at(205, 384), at(190, 450), band..strokeWidth = 20 * k);
        final stripe = Paint()
          ..color = const Color(0xFFF2F2F7)
          ..strokeWidth = 5 * k;
        canvas.drawLine(at(240, 365), at(246, 389), stripe);
        canvas.drawLine(at(272, 357), at(278, 381), stripe);
      case CrowSeason.partyHat:
        final hat = Path()
          ..moveTo(at(190, 158).dx, at(190, 158).dy)
          ..lineTo(at(240, 40).dx, at(240, 40).dy)
          ..lineTo(at(285, 156).dx, at(285, 156).dy)
          ..close();
        canvas.drawPath(hat, Paint()..color = _violet);
        canvas.drawPath(hat, Paint()
          ..color = _cyan
          ..style = PaintingStyle.stroke
          ..strokeWidth = 4 * k);
        canvas.drawCircle(at(240, 40), 12 * k, Paint()..color = const Color(0xFFFFE81F));
      case CrowSeason.pumpkin:
        final c = at(60, 420);
        final body = Paint()..color = const Color(0xFFFF8A1F);
        for (final dx in [-16.0, 0.0, 16.0]) {
          canvas.drawOval(Rect.fromCenter(center: c + Offset(dx * k, 0), width: 34 * k, height: 50 * k), body);
        }
        canvas.drawLine(c + Offset(0, -24 * k), c + Offset(4 * k, -38 * k), Paint()
          ..color = _green
          ..strokeWidth = 6 * k
          ..strokeCap = StrokeCap.round);
      case CrowSeason.none:
        break;
    }
    // The controller's first half waits; then the lid closes and opens.
    final v = lid.value;
    final t = v < 0.5 ? 0.0 : (v < 0.75 ? (v - 0.5) / 0.25 : (1 - v) / 0.25);
    if (t > 0) {
      // The eyelid: the face's dark closing over the pink eye from above.
      final eye = WaveformRevealPainter._svg(WaveformRevealPainter._eye) * k;
      final r = WaveformRevealPainter._eyeRadius * 1.9 * k;
      canvas.save();
      canvas.clipRect(Rect.fromLTRB(eye.dx - r, eye.dy - r, eye.dx + r, eye.dy - r + 2 * r * t));
      canvas.drawCircle(eye, r, Paint()..color = const Color(0xFF1B1C25));
      canvas.restore();
    }
  }

  @override
  bool shouldRepaint(CrowDressPainter old) => old.season != season || old.lid != lid;
}

/// The steps begun so far, each appearing as it starts and ticking off as it ends, one change at a time: loading's
/// changes in order (a step beginning, then ending), shown no closer together than [stepPace] (half that when [fast])
/// at Full motion, never ahead of loading and never backwards; Reduced and Off show each change at once. A row's
/// count and name are always loading's own.
class _StepList extends StatefulWidget {
  const _StepList({required this.progress, this.fast = false, this.onCaughtUp});
  final StartupProgress progress;
  final bool fast;

  /// Called when the list catches up with loading (true) or falls behind it (false).
  final ValueChanged<bool>? onCaughtUp;

  @override
  State<_StepList> createState() => _StepListState();
}

class _StepListState extends State<_StepList> with SingleTickerProviderStateMixin {
  // The changes shown: 2 per step (begun, ended) in step order; loading's are counted the same way.
  int _shown = 0;
  // The gap after each change shown; while it runs, later changes wait.
  late final AnimationController _gap = AnimationController(vsync: this)
    ..addStatusListener((status) {
      if (status == AnimationStatus.completed) _advance();
    });
  bool _paced = true;
  bool? _toldCaughtUp;

  /// How far loading has come in that order: one past its furthest change. A step still running behind a later one
  /// shows its row unticked ([_StepRow] reads loading's own state for the tick).
  int get _real {
    var n = 0;
    for (final (i, step) in StartupStep.values.indexed) {
      if (widget.progress.begun(step)) n = 2 * i + 1;
      if (widget.progress.done(step)) n = 2 * i + 2;
    }
    return n;
  }

  @override
  void initState() {
    super.initState();
    _shown = _real; // what loading had done before the screen showed, at once
    widget.progress.addListener(_changed);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _paced = Motion.of(context) == MotionLevel.full;
    if (!_paced) _shown = _real;
    _gap.duration = widget.fast ? stepPace ~/ 2 : stepPace;
    if (_shown < _real && !_gap.isAnimating) _gap.forward(from: 0);
    _report();
  }

  @override
  void didUpdateWidget(_StepList old) {
    super.didUpdateWidget(old);
    if (old.progress != widget.progress) {
      old.progress.removeListener(_changed);
      widget.progress.addListener(_changed);
    }
    _gap.duration = widget.fast ? stepPace ~/ 2 : stepPace;
  }

  @override
  void dispose() {
    widget.progress.removeListener(_changed);
    _gap.dispose();
    super.dispose();
  }

  void _changed() {
    if (!mounted) return;
    if (!_paced) {
      setState(() => _shown = _real);
    } else if (!_gap.isAnimating && _shown < _real) {
      _advance(); // the last change was shown long enough ago: this one shows now
    } else {
      setState(() {}); // a count or a name, shown live
    }
    _report();
  }

  void _advance() {
    if (!mounted) return;
    if (_shown < _real) {
      setState(() => _shown++);
      _gap.forward(from: 0);
    }
    _report();
  }

  void _report() {
    final caughtUp = _shown >= _real;
    if (caughtUp == _toldCaughtUp) return;
    _toldCaughtUp = caughtUp;
    widget.onCaughtUp?.call(caughtUp);
  }

  @override
  Widget build(BuildContext context) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        // Room for every step from the start, so the logo never moves as steps appear.
        children: [
          for (final (i, step) in StartupStep.values.indexed)
            SizedBox(
              height: 24,
              child: _shown > 2 * i
                  ? _Appear(
                      key: ValueKey(step),
                      child: _StepRow(step: step, progress: widget.progress, ended: _shown > 2 * i + 1))
                  : null,
            ),
        ],
      );
}

/// A step's mark changing (the ring to a tick) and its text dimming.
const Duration _markFade = Duration(milliseconds: 240);

class _StepRow extends StatelessWidget {
  const _StepRow({required this.step, required this.progress, required this.ended});
  final StartupStep step;
  final StartupProgress progress;

  /// The list has shown this step's end ([_StepList]'s pace); loading's own state says how it ended.
  final bool ended;

  @override
  Widget build(BuildContext context) {
    final level = Motion.of(context);
    final done = ended && progress.done(step), failed = ended && progress.failed(step);
    final label = progress.label(step); // with its count, as the work goes ("Loading C++ components 3/7")
    final Widget mark = failed
        ? const Icon(Icons.close_rounded, key: ValueKey('failed'), size: 14, color: _pink)
        : done
            ? const Icon(Icons.check_rounded, key: ValueKey('done'), size: 14, color: _green)
            : const _Pending(key: ValueKey('pending'));
    return Row(children: [
      SizedBox(
        width: 22,
        child: AnimatedSwitcher(
          duration: Motion.fade(_markFade, level),
          // The tick pops a touch past its size and settles; it fades in faster than it grows.
          transitionBuilder: (child, a) => level == MotionLevel.full
              ? FadeTransition(
                  opacity: a.drive(CurveTween(curve: Curves.easeOut)),
                  child: ScaleTransition(scale: a.drive(CurveTween(curve: Curves.easeOutBack)), child: child))
              : FadeTransition(opacity: a, child: child),
          child: mark,
        ),
      ),
      Expanded(
        child: AnimatedDefaultTextStyle(
          duration: Motion.fade(_markFade, level),
          // Tabular figures: a count going up doesn't shift the row.
          style: Theme.of(context).textTheme.bodyMedium!.copyWith(
              fontSize: 13, color: done ? _dim : _text, height: 1.2, fontFeatures: const [FontFeature.tabularFigures()]),
          child: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis),
        ),
      ),
    ]);
  }
}

/// The mark of a step still running: a small hollow ring.
class _Pending extends StatelessWidget {
  const _Pending({super.key});

  @override
  Widget build(BuildContext context) => Center(
        child: Container(
          width: 7,
          height: 7,
          decoration: BoxDecoration(shape: BoxShape.circle, border: Border.all(color: _cyan, width: 1.4)),
        ),
      );
}

/// A row appearing: a fade (Reduced too) and a short rise (Full only); Off shows it at once.
class _Appear extends StatefulWidget {
  const _Appear({super.key, required this.child});
  final Widget child;

  @override
  State<_Appear> createState() => _AppearState();
}

class _AppearState extends State<_Appear> with SingleTickerProviderStateMixin {
  late final AnimationController _in = AnimationController(vsync: this);
  late final Animation<double> _curve = CurvedAnimation(parent: _in, curve: Curves.easeOutCubic);
  MotionLevel _level = MotionLevel.full;
  bool _started = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _level = Motion.of(context);
    if (_started) return;
    _started = true;
    final d = Motion.fade(const Duration(milliseconds: 360), _level);
    if (d == Duration.zero) {
      _in.value = 1;
    } else {
      _in
        ..duration = d
        ..forward();
    }
  }

  @override
  void dispose() {
    _in.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => FadeTransition(
        opacity: _curve,
        child: _level == MotionLevel.full
            ? AnimatedBuilder(
                animation: _curve,
                builder: (context, child) => Transform.translate(offset: Offset(0, 6 * (1 - _curve.value)), child: child),
                child: widget.child,
              )
            : widget.child,
      );
}

/// Paints the reveal at [reveal]'s value (0 to 1) across its whole width, with the crow's [logoSize] square at the
/// centre: a waveform runs in from the left edge to the crow's back, its energy flows into the crow's outline
/// (traced edge by edge, a bright point at the pen), then the outline fades as the logo itself fades in (drawn by
/// [StartupScreen] over this). The outline is the logo's own drawing (`assets/logo/caw_mark.svg`), unchanged.
class WaveformRevealPainter extends CustomPainter {
  WaveformRevealPainter(this.reveal, {required this.logoSize}) : super(repaint: reveal);
  final Animation<double> reveal;
  final double logoSize;

  // The outline's edges in the SVG's own coordinates (its 512 viewBox, before its transforms), in drawing order:
  // the head from the back of the skull round, the beak, the two facet lines, the beak's line. The eye follows.
  static const List<List<(double, double)>> _edges = [
    [(108, 262), (172, 151), (300, 151), (336, 184), (319, 334), (338, 370), (300, 373), (160, 414), (108, 262)],
    [(336, 184), (413, 254), (319, 334), (276, 262), (336, 184)],
    [(172, 151), (226, 282), (300, 151)],
    [(108, 262), (226, 282), (160, 414)],
    [(276, 262), (407, 254)],
  ];
  static const _eye = (251.36, 210.8), _eyeRadius = 13.0;

  /// A point of the SVG's drawing in the 512 viewBox: the inner `translate(-10 -14) rotate(-12 256 256)`, then the
  /// outer `translate(256 256) scale(1.18) translate(-262 -250)`.
  static Offset _svg((double, double) p) {
    const a = -12 * math.pi / 180;
    final dx = p.$1 - 256, dy = p.$2 - 256;
    final x = 256 + dx * math.cos(a) - dy * math.sin(a) - 10;
    final y = 256 + dx * math.sin(a) + dy * math.cos(a) - 14;
    return Offset(256 + 1.18 * (x - 262), 256 + 1.18 * (y - 250));
  }

  // The outline at one size, measured once (the size only changes with the window): each edge's points scaled to
  // the logo and the length along it at every point, so a frame walks the polyline without measuring or extracting.
  static _Outline? _outlineCache;

  static _Outline _outline(double size) {
    final c = _outlineCache;
    if (c != null && c.size == size) return c;
    final k = size / 512;
    final edges = <List<Offset>>[];
    final lengths = <List<double>>[];
    var total = 0.0;
    for (final edge in _edges) {
      final points = [for (final p in edge) _svg(p) * k];
      final at = <double>[0];
      for (var i = 1; i < points.length; i++) {
        at.add(at.last + (points[i] - points[i - 1]).distance);
      }
      total += at.last;
      edges.add(points);
      lengths.add(at);
    }
    return _outlineCache = _Outline(size, edges, lengths, total);
  }

  static double _span(double t, double from, double to) => ((t - from) / (to - from)).clamp(0.0, 1.0);

  /// Paths the painter has made since the app started (a test checks a frame makes none once warmed up).
  @visibleForTesting
  static int debugPathsMade = 0;

  // What every frame reuses: the two paths (reset and refilled; a canvas copies a path when it records it), the
  // paints, the outline's sheen (per logo size), its glow's blur and the wave's gradient (per tip and height).
  static final Path _wave = _newPath(), _drawn = _newPath();
  static Path _newPath() {
    debugPathsMade++;
    return Path();
  }

  static final Paint _wavePaint = Paint()
    ..style = PaintingStyle.stroke
    ..strokeJoin = StrokeJoin.round;
  static final Paint _glowPaint = Paint()
    ..style = PaintingStyle.stroke
    ..strokeJoin = StrokeJoin.round;
  static final Paint _linePaint = Paint()
    ..style = PaintingStyle.stroke
    ..strokeJoin = StrokeJoin.round
    ..strokeCap = StrokeCap.round;
  static final Paint _dotPaint = Paint();
  static (Rect, Shader)? _sheen, _waveShader;
  static (double, MaskFilter)? _blur;

  static Shader _sheenFor(Rect rect) {
    final c = _sheen;
    if (c != null && c.$1 == rect) return c.$2;
    final shader = const LinearGradient(begin: Alignment.topLeft, end: Alignment.bottomRight, colors: [_green, _cyan, _violet])
        .createShader(rect);
    _sheen = (rect, shader);
    return shader;
  }

  static Shader _waveShaderFor(Rect rect) {
    final c = _waveShader;
    if (c != null && c.$1 == rect) return c.$2;
    final shader = const LinearGradient(colors: [_violet, _cyan, _green]).createShader(rect);
    _waveShader = (rect, shader);
    return shader;
  }

  static MaskFilter _blurFor(double sigma) {
    final c = _blur;
    if (c != null && c.$1 == sigma) return c.$2;
    final blur = MaskFilter.blur(BlurStyle.normal, sigma);
    _blur = (sigma, blur);
    return blur;
  }

  @override
  void paint(Canvas canvas, Size size) {
    final t = reveal.value;
    if (t >= 1) return; // the logo alone
    final box = Offset((size.width - logoSize) / 2, (size.height - logoSize) / 2);
    final k = logoSize / 512;
    final start = box + _svg(_edges.first.first) * k; // the back of the skull, where the wave flows in
    final stroke = math.max(1.4, logoSize / 80);

    // The waveform: its tip runs in from the left edge to the crow (0 to 0.35), then it calms and fades (to 0.75).
    final run = Curves.easeOutCubic.transform(_span(t, 0, 0.35));
    final calm = 1 - _span(t, 0.3, 0.75);
    if (run > 0 && calm > 0) {
      final tip = start.dx * run;
      final amp = logoSize * 0.17 * (0.25 + 0.75 * calm);
      final phase = t * math.pi * 7;
      final wave = _wave
        ..reset()
        ..moveTo(0, start.dy);
      final steps = math.max(96, tip ~/ 2); // about one point every 2 px
      for (var i = 1; i <= steps; i++) {
        final u = i / steps;
        final x = tip * u;
        // An audio-like line: two partials and a beat, swelling in the middle and meeting the crow at zero.
        final env = math.sin(math.pi * u) * (0.6 + 0.4 * math.sin(u * 9 + phase * 0.5));
        final y = math.sin(x / logoSize * 22 - phase) * 0.65 + math.sin(x / logoSize * 57 + phase * 1.6) * 0.35;
        wave.lineTo(x, start.dy + y * amp * env);
      }
      canvas.drawPath(
          wave,
          _wavePaint
            ..strokeWidth = stroke
            ..shader = _waveShaderFor(Rect.fromLTWH(0, start.dy - logoSize / 2, math.max(tip, 1), logoSize))
            ..color = Color.fromRGBO(255, 255, 255, calm));
    }

    // The outline traces (0.3 to 0.8), then fades as the logo fades in (0.8 to 1).
    final trace = Curves.easeInOutCubic.transform(_span(t, 0.3, 0.8));
    final fadeOut = 1 - _span(t, 0.8, 1);
    if (trace <= 0 || fadeOut <= 0) return;
    final outline = _outline(logoSize);
    // The pen goes by length along the whole outline (the same speed on every edge), the edges in drawing order.
    var left = trace * outline.total;
    final drawn = _drawn..reset();
    Offset? pen;
    for (var e = 0; e < outline.edges.length && left > 0; e++) {
      final points = outline.edges[e], at = outline.lengths[e];
      drawn.moveTo(box.dx + points[0].dx, box.dy + points[0].dy);
      for (var i = 1; i < points.length; i++) {
        if (left >= at[i] - 1e-6) { // whole (the edges' lengths may sum a hair under the total)
          drawn.lineTo(box.dx + points[i].dx, box.dy + points[i].dy);
          continue;
        }
        final p = box + Offset.lerp(points[i - 1], points[i], (left - at[i - 1]) / (at[i] - at[i - 1]))!;
        drawn.lineTo(p.dx, p.dy);
        pen = p;
        break;
      }
      left -= at.last;
    }
    final sheen = _sheenFor(box & Size.square(logoSize));
    canvas.drawPath(
        drawn,
        _glowPaint
          ..strokeWidth = stroke * 3
          ..shader = sheen
          ..color = Color.fromRGBO(255, 255, 255, 0.18 * fadeOut)
          ..maskFilter = _blurFor(stroke * 2));
    canvas.drawPath(
        drawn,
        _linePaint
          ..strokeWidth = stroke
          ..shader = sheen
          ..color = Color.fromRGBO(255, 255, 255, fadeOut));
    if (pen != null) {
      canvas.drawCircle(pen, stroke * 1.6, _dotPaint..color = Color.fromRGBO(255, 255, 255, 0.9 * fadeOut));
    }
    // The pink eye lights once the outline is whole.
    final eye = _span(t, 0.78, 0.86) * fadeOut;
    if (eye > 0) {
      canvas.drawCircle(box + _svg(_eye) * k, _eyeRadius * 1.18 * k, _dotPaint..color = _pink.withValues(alpha: eye));
    }
  }

  @override
  bool shouldRepaint(WaveformRevealPainter old) => old.reveal != reveal || old.logoSize != logoSize;
}

/// The waveform idling behind the crow once the reveal has ended and loading has not (Full motion): a quiet line from
/// the left edge to the back of the crow's head, drifting and breathing on [breath] (0 to 1, repeating; every term
/// is whole cycles over it, so the loop has no seam), faded in on [fadeIn].
class IdleWavePainter extends CustomPainter {
  IdleWavePainter(this.breath, this.fadeIn, {required this.logoSize}) : super(repaint: Listenable.merge([breath, fadeIn]));
  final Animation<double> breath, fadeIn;
  final double logoSize;

  static final Path _path = Path();
  static final Paint _paint = Paint()
    ..style = PaintingStyle.stroke
    ..strokeJoin = StrokeJoin.round
    ..strokeCap = StrokeCap.round;

  @override
  void paint(Canvas canvas, Size size) {
    final level = Curves.easeInOut.transform(fadeIn.value);
    if (level <= 0) return;
    final box = Offset((size.width - logoSize) / 2, (size.height - logoSize) / 2);
    final k = logoSize / 512;
    final start = box + WaveformRevealPainter._svg(WaveformRevealPainter._edges.first.first) * k;
    final tip = start.dx;
    if (tip <= 1) return;
    final b = breath.value * 2 * math.pi;
    // A slow swell (two breaths a loop) and a drift (five phases a loop: the 1.6 partial stays whole, 8 cycles).
    final swell = 0.55 + 0.45 * math.sin(2 * b - math.pi / 2);
    final amp = logoSize * 0.07 * swell;
    final phase = 5 * b;
    final steps = math.max(64, tip ~/ 3);
    final wave = _path
      ..reset()
      ..moveTo(0, start.dy);
    for (var i = 1; i <= steps; i++) {
      final u = i / steps;
      final x = tip * u;
      final env = math.sin(math.pi * u) * (0.7 + 0.3 * math.sin(u * 7 + b));
      final y = math.sin(x / logoSize * 22 - phase) * 0.65 + math.sin(x / logoSize * 57 + phase * 1.6) * 0.35;
      wave.lineTo(x, start.dy + y * amp * env);
    }
    canvas.drawPath(
        wave,
        _paint
          ..strokeWidth = math.max(1.2, logoSize / 110)
          ..shader = WaveformRevealPainter._waveShaderFor(Rect.fromLTWH(0, start.dy - logoSize / 2, tip, logoSize))
          ..color = Color.fromRGBO(255, 255, 255, 0.5 * level));
  }

  @override
  bool shouldRepaint(IdleWavePainter old) =>
      old.breath != breath || old.fadeIn != fadeIn || old.logoSize != logoSize;
}

/// The crow's outline at one logo size: each edge's points, the length along it at each point, and the total.
class _Outline {
  _Outline(this.size, this.edges, this.lengths, this.total);
  final double size;
  final List<List<Offset>> edges;
  final List<List<double>> lengths;
  final double total;
}
