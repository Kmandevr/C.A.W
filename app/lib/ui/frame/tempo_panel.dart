// "Tempo and timing" (owner, 2026-12-08): BPM, tap tempo, time signature and swing in one panel, and its openers.
import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../model/app_state.dart';
import '../../model/arrange_tempo.dart';
import '../../model/tempo_map.dart';
import '../adaptive_sheet.dart' show sheetBelowWidth;
import '../egg_layer.dart' show TempoLeet;
import '../glass.dart';
import '../haptics.dart';
import '../kit/controls.dart';
import '../motion.dart';
import '../panel_motion.dart' show popupTransition;
import '../theme.dart';
import '../tokens.dart';
import '../widgets.dart' show LiveIsland;

/// A typed tempo: a finite number, clamped to the engine's 20 to 400 BPM and rounded to 0.1; null if not.
double? parseBpm(String text) {
  final v = double.tryParse(text.trim().replaceAll(',', '.'));
  if (v == null || !v.isFinite) return null;
  return double.parse(v.clamp(20.0, 400.0).toStringAsFixed(1));
}

/// [bpm] as the readouts show it: "120", "97.5".
String bpmText(double bpm) {
  final v = double.parse(bpm.toStringAsFixed(1));
  return v.toStringAsFixed(v == v.roundToDouble() ? 0 : 1);
}

/// The beat (quarter notes) the tempo controls act on: the playhead's.
double _here(AppState s) => s.playheadStep / 4;

/// The tempo the controls show and set: the song's one tempo, or with a tempo map (#207) the change in effect at the
/// playhead (it moves while playing).
double tempoHere(AppState s) {
  final p = s.project;
  return p.tempoMap.length > 1 ? p.tempo.bpmAt(_here(s)) : p.bpm;
}

/// Sets [tempoHere] to [bpm]: the song's tempo, or the tempo change in effect at the playhead. Not an undo step of
/// its own: a gesture wraps its calls in [AppState.endUndoStep].
void setTempoHere(AppState s, double bpm) {
  final p = s.project;
  final v = roundBpm(bpm.clamp(20.0, 400.0).toDouble());
  if (p.tempoMap.length > 1) {
    s.moveTempoPoint(p.tempo.indexAt(_here(s)), bpm: v);
  } else if (v != p.bpm) {
    s.editProject((p) => p.bpm = v);
  }
}

/// The signature in effect at the playhead: what the panel's time signature shows and sets.
TimeSignature signatureHere(AppState s) => s.project.bars.signatureAt(_here(s));

/// Sets the signature from bar [bar] on to [num]/[den] (a change there is made if a drag's earlier step matched the
/// bars before and so dropped it). Not an undo step of its own.
void _setSignatureAt(AppState s, int bar, int num, int den) {
  final sigs = s.project.timeSignatures;
  if (sigs.any((x) => x.bar == bar && x.num == num && x.den == den)) return;
  s.editProject((p) => p.timeSignatures = [
        for (final x in sigs) if (x.bar != bar) x,
        TimeSignature(bar, 0, num, den),
      ]);
}

/// The tempo and signature as one line: "120 BPM · 4/4".
/// A typed swing amount: "56", "56 %" or "straight" (0); null when it isn't one.
double? parseSwing(String text) {
  final t = text.trim().toLowerCase();
  if (t == 'straight' || t == 'off') return 0;
  final v = double.tryParse(t.replaceAll('%', '').trim());
  return v == null || !v.isFinite ? null : v.clamp(0, 100).toDouble();
}

String tempoSummary(AppState s) {
  final sig = signatureHere(s);
  return '${bpmText(tempoHere(s))} BPM · ${sig.num}/${sig.den}';
}

/// Opens "Tempo and timing": a glass bottom sheet on a phone, a popover under [anchor] (the control that opened it)
/// on a wider screen.
Future<void> showTempoPanel(BuildContext context, AppState state) {
  if (MediaQuery.sizeOf(context).width < sheetBelowWidth) {
    return showGlassSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (sheet) => SafeArea(
        top: false,
        child: ConstrainedBox(
          constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(sheet).height * 0.85),
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(Space.l, 0, Space.l, Space.l),
            child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
              const Padding(
                padding: EdgeInsets.only(bottom: Space.m),
                child: Text('Tempo and timing', style: TextStyle(fontSize: TypeScale.title, fontWeight: FontWeight.w700)),
              ),
              TempoPanel(state: state),
            ]),
          ),
        ),
      ),
    );
  }
  final box = context.findRenderObject() as RenderBox?;
  final anchor = box != null && box.hasSize ? box.localToGlobal(Offset.zero) & box.size : null;
  Motion.tick();
  return showGeneralDialog<void>(
    context: context,
    barrierDismissible: true,
    barrierLabel: 'Close Tempo and timing',
    barrierColor: Colors.transparent,
    transitionDuration: Motion.fade(Motion.small, Motion.of(context)),
    transitionBuilder: (context, animation, _, child) => popupTransition(context, animation, child),
    pageBuilder: (context, _, _) => _Popover(anchor: anchor, child: TempoPanel(state: state)),
  );
}

/// The panel on a wide screen: [_width] wide, under its anchor (above it when there is no room below), on screen.
class _Popover extends StatelessWidget {
  const _Popover({required this.anchor, required this.child});
  final Rect? anchor;
  final Widget child;

  static const _width = 380.0;

  @override
  Widget build(BuildContext context) {
    final screen = MediaQuery.sizeOf(context);
    final a = anchor ?? Rect.fromCenter(center: screen.center(Offset.zero), width: 0, height: 0);
    final left = (a.center.dx - _width / 2).clamp(8.0, math.max(8.0, screen.width - _width - 8)).toDouble();
    final below = a.bottom + 6, room = screen.height - below - 8;
    final up = room < 360 && a.top > room;
    return CallbackShortcuts(
      bindings: {const SingleActivator(LogicalKeyboardKey.escape): () => Navigator.maybePop(context)},
      child: Stack(children: [
        Positioned(
          left: left,
          width: _width,
          top: up ? null : below,
          bottom: up ? screen.height - a.top + 6 : null,
          child: ConstrainedBox(
            constraints: BoxConstraints(maxHeight: up ? a.top - 14 : room),
            child: GlassOverlay(
              key: const ValueKey('tempo-popover'),
              radius: Radii.m,
              padding: const EdgeInsets.all(Space.m),
              child: Material(
                type: MaterialType.transparency,
                child: SingleChildScrollView(child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                  Padding(
                    padding: const EdgeInsets.only(bottom: Space.s),
                    child: Text('Tempo and timing'.toUpperCase(), style: TypeScale.heading()),
                  ),
                  child,
                ])),
              ),
            ),
          ),
        ),
      ]),
    );
  }
}

/// The panel's controls: BPM (a value field) and tap tempo side by side, the time signature as two value fields, a
/// live line with the beats of the bar and the tempo playing now, and the song's swing. Every drag, typed value,
/// reset and tap series is one undo step. T taps while it is open (it is outside the key router).
class TempoPanel extends StatefulWidget {
  const TempoPanel({super.key, required this.state});
  final AppState state;

  @override
  State<TempoPanel> createState() => _TempoPanelState();
}

class _TempoPanelState extends State<TempoPanel> {
  Timer? _series; // a tap series: the history is held open until two seconds after its last tap
  int _taps = 0;

  AppState get s => widget.state;

  // The signature a gesture on the time signature edits, held from its start: a step that matches the bars before
  // drops the change, and the next step puts it back at the same bar.
  int? _sigBar, _sigNum, _sigDen;

  void _sigStart(TimeSignature sig) {
    _gestureStart();
    _sigBar = sig.bar;
    _sigNum = sig.num;
    _sigDen = sig.den;
  }

  void _sigEnd() {
    s.endUndoStep();
    _sigBar = _sigNum = _sigDen = null;
  }

  /// A field's gesture starts: a tap series still open ends first (while the history is held, a step can't end), so
  /// the gesture is an undo step of its own.
  void _gestureStart() {
    if (_series != null) {
      _endSeries();
      setState(() => _taps = 0);
    }
    s.endUndoStep();
  }

  @override
  void dispose() {
    // Closing mid-series: the hold is released after this frame, since releasing it tells the app's listeners while
    // the tree is locked.
    final held = _series != null;
    _series?.cancel();
    _series = null;
    if (held) {
      final state = s;
      WidgetsBinding.instance.addPostFrameCallback((_) => state.holdHistory(false));
    }
    super.dispose();
  }

  void _endSeries() {
    final t = _series;
    if (t == null) return;
    t.cancel();
    _series = null;
    s.holdHistory(false);
  }

  void _tap() {
    Haptics.tap();
    if (_series == null) {
      s.holdHistory(true); // the whole series is one undo step
      _taps = 0;
    }
    _series?.cancel();
    _series = Timer(const Duration(seconds: 2), () {
      _endSeries();
      if (mounted) setState(() => _taps = 0);
    });
    s.tapTempo();
    setState(() => _taps++);
  }

  @override
  Widget build(BuildContext context) => CallbackShortcuts(
        bindings: {const SingleActivator(LogicalKeyboardKey.keyT): _tap},
        // Focus inside the panel, so its keys work as soon as it opens (no text field is focused: no keyboard pops up).
        child: Focus(autofocus: true, child: ListenableBuilder(
          listenable: s,
          builder: (context, _) {
            final p = s.project;
            final mapped = p.tempoMap.length > 1;
            final sig = signatureHere(s);
            final several = p.timeSignatures.length > 1;
            final den = kSignatureDens.indexOf(sig.den);
            return Column(
              key: const ValueKey('tempo-panel'),
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Expanded(child: KitValueField(
                    key: const ValueKey('tempo-bpm'),
                    label: mapped ? 'BPM here' : 'BPM',
                    value: tempoHere(s),
                    min: 20,
                    max: 400,
                    defaultValue: s.settings.newProjectBpm,
                    step: 0.1,
                    coarseStep: 1,
                    decimals: 1,
                    unit: 'BPM',
                    format: bpmText,
                    parse: parseBpm,
                    onChangeStart: (_) => _gestureStart(),
                    onChanged: (v) => setTempoHere(s, v),
                    onChangeEnd: (_) => s.endUndoStep(),
                  )),
                  const SizedBox(width: Space.s),
                  Expanded(child: _TapButton(taps: _taps, onTap: _tap)),
                ]),
                Padding(
                  padding: const EdgeInsets.fromLTRB(0, Space.m, 0, Space.s),
                  child: KitHeading(several ? 'Time signature from bar ${sig.bar + 1}' : 'Time signature'),
                ),
                Row(children: [
                  Expanded(child: KitValueField(
                    key: const ValueKey('tempo-sig-num'),
                    label: 'Beats',
                    value: sig.num.toDouble(),
                    min: 1,
                    max: 32,
                    defaultValue: 4,
                    perPixel: 1 / kitChoicePixels,
                    onChangeStart: (_) => _sigStart(sig),
                    onChanged: (v) => _setSignatureAt(s, _sigBar ?? sig.bar, v.round(), _sigDen ?? sig.den),
                    onChangeEnd: (_) => _sigEnd(),
                  )),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: Space.s),
                    child: Text('/', style: TypeScale.number(size: 16, color: Neon.dim)),
                  ),
                  Expanded(child: KitValueField.choice(
                    key: const ValueKey('tempo-sig-den'),
                    label: 'Note',
                    options: [for (final d in kSignatureDens) '$d'],
                    index: den < 0 ? 2 : den,
                    defaultIndex: 2,
                    onChangeStart: (_) => _sigStart(sig),
                    onChanged: (i) => _setSignatureAt(s, _sigBar ?? sig.bar, _sigNum ?? sig.num, kSignatureDens[i.round()]),
                    onChangeEnd: (_) => _sigEnd(),
                  )),
                ]),
                _LiveLine(state: s),
                // The song's swing: every pattern clip plays with it unless its track, pattern or clip has its own.
                Row(key: const ValueKey('project-swing'), crossAxisAlignment: CrossAxisAlignment.center, children: [
                  Expanded(child: KitValueField(
                    key: const ValueKey('tempo-swing'),
                    label: 'Swing',
                    value: p.swing.amount.toDouble(),
                    min: 0,
                    max: 100,
                    defaultValue: 0,
                    perPixel: 0.5,
                    format: (v) => v.round() == 0 ? 'Straight' : '${v.round()} %',
                    parse: parseSwing,
                    onChangeStart: (_) => _gestureStart(),
                    onChanged: (v) => s.editProject((p) => p.swing = p.swing.copyWith(amount: v.round())),
                    onChangeEnd: (_) => s.endUndoStep(),
                  )),
                  const SizedBox(width: Space.s),
                  // A choice field, not a row of buttons (owner, 2026-12-10: "the buttons clutter the UI too much").
                  SizedBox(width: 112, child: KitValueField.choice(
                    key: const ValueKey('tempo-swing-grid'),
                    label: 'Grid',
                    options: const ['1/8', '1/16'],
                    index: p.swing.grid == 8 ? 0 : 1,
                    defaultIndex: 1,
                    onChangeStart: (_) => _gestureStart(),
                    onChanged: (i) => s.editProject((p) => p.swing = p.swing.copyWith(grid: i.round() == 0 ? 8 : 16)),
                    onChangeEnd: (_) => s.endUndoStep(),
                  )),
                ]),
              ],
            );
          },
        )),
      );
}

/// Tap tempo (the mockup's .tapbtn): tap in time; from the second tap the tempo follows the last five, and a pause of
/// over two seconds starts again. It flashes on each tap.
class _TapButton extends StatefulWidget {
  const _TapButton({required this.taps, required this.onTap});
  final int taps;
  final VoidCallback onTap;

  @override
  State<_TapButton> createState() => _TapButtonState();
}

class _TapButtonState extends State<_TapButton> {
  bool _down = false;

  @override
  Widget build(BuildContext context) {
    final level = Motion.usabilityOf(context);
    final hint = switch (widget.taps) {
      0 => 'tap 4 times',
      1 => 'keep tapping',
      final n => '$n taps',
    };
    return Semantics(
      button: true,
      label: 'Tap tempo',
      hint: hint,
      excludeSemantics: true,
      child: AnimatedContainer(
        duration: Motion.fade(Motion.small, level),
        height: 58,
        decoration: ShapeDecoration(
          color: Neon.blue.withValues(alpha: _down ? 0.35 : 0.1),
          shape: Corners.shape(Radii.m, extent: 58, side: BorderSide(color: Neon.blue.withValues(alpha: 0.6))),
        ),
        child: Material(
          type: MaterialType.transparency,
          child: InkWell(
            key: const ValueKey('tempo-tap'),
            customBorder: Corners.shape(Radii.m, extent: 58),
            // On the finger's down: a tap tempo measures when the tap lands, not when it lifts.
            onTapDown: (_) {
              setState(() => _down = true);
              widget.onTap();
            },
            onTapUp: (_) => setState(() => _down = false),
            onTapCancel: () => setState(() => _down = false),
            onTap: () {},
            child: Center(child: Column(mainAxisSize: MainAxisSize.min, children: [
              const Text('Tap', style: TextStyle(fontSize: TypeScale.body, fontWeight: FontWeight.w700, color: Neon.blue)),
              AnimatedSwitcher(
                duration: Motion.fade(Motion.small, level),
                child: Text(hint, key: ValueKey(hint), style: TypeScale.number(size: 11, color: Neon.dim)),
              ),
            ])),
          ),
        ),
      ),
    );
  }
}

/// The beats of the bar at the playhead (the first in yellow), lit as they play, with the tempo playing now and where.
class _LiveLine extends StatelessWidget {
  const _LiveLine({required this.state});
  final AppState state;

  @override
  Widget build(BuildContext context) => Container(
        margin: const EdgeInsets.symmetric(vertical: Space.s),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        decoration: BoxDecoration(color: Neon.bg.withValues(alpha: 0.4), border: Border.all(color: Neon.line)),
        // About 30 times a second while playing: a live island (widgets.dart).
        child: LiveIsland(child: ValueListenableBuilder<int>(
          valueListenable: state.tick,
          builder: (context, _, _) {
            final p = state.project;
            final beat = _here(state);
            final sig = p.bars.signatureAt(beat);
            final at = p.bars.barBeatAt(beat);
            final playing = state.meters.playing;
            final level = Motion.of(context);
            return Wrap(spacing: Space.m, runSpacing: Space.xs, crossAxisAlignment: WrapCrossAlignment.center, children: [
              Row(mainAxisSize: MainAxisSize.min, children: [
                for (var i = 0; i < math.min(sig.num, 16); i++)
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 2.5),
                    child: Transform.rotate(angle: math.pi / 4, child: AnimatedContainer(
                      key: ValueKey('tempo-beat-$i'),
                      duration: Motion.fade(Motion.small, level),
                      width: 9,
                      height: 9,
                      decoration: BoxDecoration(
                        color: playing && at.beat.floor() == i ? (i == 0 ? Neon.yellow : Neon.green) : Colors.transparent,
                        border: Border.all(color: playing && at.beat.floor() == i ? (i == 0 ? Neon.yellow : Neon.green) : Neon.line),
                      ),
                    )),
                  ),
              ]),
              Text('Now ${p.tempo.bpmAt(beat).toStringAsFixed(1)} BPM',
                  key: const ValueKey('tempo-now'), style: TypeScale.number(size: 12)),
              Text('bar ${p.bars.label(beat)}', style: TypeScale.number(size: 12, color: Neon.dim)),
            ]);
          },
        )),
      );
}

/// The tempo readout that opens [showTempoPanel] (the mockup's tempo chip): "120 BPM 4/4" in a 48 dp target. The
/// phone's status row has it; the tempo at the playhead moves while playing with a tempo map.
class TempoChip extends StatelessWidget {
  const TempoChip({super.key, required this.state});
  final AppState state;

  @override
  Widget build(BuildContext context) {
    Widget text() {
      final sig = signatureHere(state);
      return Text.rich(
        TextSpan(children: [
          TextSpan(text: bpmText(tempoHere(state)), style: TypeScale.number(size: 13, color: Neon.blue)),
          TextSpan(text: ' BPM ${sig.num}/${sig.den}', style: TypeScale.number(size: 12, color: Neon.dim)),
        ]),
        key: const ValueKey('transport-tempo-text'),
        maxLines: 1,
        softWrap: false,
      );
    }

    final mapped = state.project.tempoMap.length > 1;
    return Semantics(
      button: true,
      label: 'Tempo and timing, ${tempoSummary(state)}',
      excludeSemantics: true,
      child: Tooltip(
        message: 'Tempo and timing (T taps the tempo)',
        child: InkWell(
          key: const ValueKey('transport-tempo'),
          onTap: () => showTempoPanel(context, state),
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: kitTarget, minWidth: kitTarget),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: Space.xs),
              child: Center(
                widthFactor: 1,
                child: mapped
                    ? LiveIsland(child: ValueListenableBuilder<int>(valueListenable: state.tick, builder: (_, _, _) => text()))
                    : TempoLeet(bpm: tempoHere(state), style: TypeScale.number(size: 13, color: Neon.blue), child: text()),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// The wide transport's tempo (the mockup's PC transport): BPM as a compact value field (drag, type, double-tap
/// reset) and the time signature, which opens [showTempoPanel].
class TransportTempo extends StatelessWidget {
  const TransportTempo({super.key, required this.state});
  final AppState state;

  /// About how wide it is: the 132 dp field, a gap and the signature (a wide one such as 12/16).
  static const double width = 200;

  @override
  Widget build(BuildContext context) {
    final sig = signatureHere(state);
    final mapped = state.project.tempoMap.length > 1;
    Widget field() => KitValueField(
          key: const ValueKey('transport-bpm'),
          label: 'BPM',
          compact: true,
          value: tempoHere(state),
          min: 20,
          max: 400,
          defaultValue: state.settings.newProjectBpm,
          step: 0.1,
          coarseStep: 1,
          decimals: 1,
          unit: '', // the caption says BPM already
          format: bpmText,
          parse: parseBpm,
          onChangeStart: (_) => state.endUndoStep(),
          onChanged: (v) => setTempoHere(state, v),
          onChangeEnd: (_) => state.endUndoStep(),
        );
    return Row(mainAxisSize: MainAxisSize.min, children: [
      SizedBox(
        width: 132,
        // With a tempo map the tempo at the playhead moves while playing: a live island (widgets.dart).
        child: mapped
            ? LiveIsland(child: ValueListenableBuilder<int>(valueListenable: state.tick, builder: (_, _, _) => field()))
            : field(),
      ),
      const SizedBox(width: 2),
      Tooltip(
        message: 'Tempo and timing',
        child: Builder(builder: (context) => InkWell(
          key: const ValueKey('transport-signature'),
          customBorder: Corners.shape(Radii.s, extent: kitTarget),
          onTap: () => showTempoPanel(context, state),
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: kitTarget, minWidth: kitTarget),
            child: Center(widthFactor: 1, child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 10),
              child: Text('${sig.num}/${sig.den}', style: TypeScale.number(size: 13)),
            )),
          ),
        )),
      ),
    ]);
  }
}

/// A row for a settings list (Arrange's project settings, the track cards' Project sheet): the tempo, signature and
/// swing in one line, opening [showTempoPanel] (the one place they are set).
class TempoSettingsRow extends StatelessWidget {
  const TempoSettingsRow({super.key, required this.state});
  final AppState state;

  @override
  Widget build(BuildContext context) {
    final swing = state.project.swing;
    return KitRow(
      key: const ValueKey('project-tempo'),
      icon: Icons.speed,
      iconColor: Neon.blue,
      title: 'Tempo and timing',
      subtitle: '${tempoSummary(state)} · ${swing.on ? 'swing ${swing.label}' : 'straight'}',
      trailing: const Icon(Icons.chevron_right, color: Neon.dim),
      onTap: () => showTempoPanel(context, state),
    );
  }
}
