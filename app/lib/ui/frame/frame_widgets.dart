// The frame's pieces: the section bar (phone portrait), the rail (landscape, tablet, desktop), the bottom transport
// (play, stop, record, undo; drag to scrub; 48 dp targets from 600 dp wide) and the slim top status row.
import 'dart:async';

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/gestures.dart' show kPrimaryButton;
import 'package:flutter/material.dart';

import '../../model/app_state.dart';
import '../../model/automation_writer.dart';
import '../../model/audio_record.dart';
import '../../model/live_midi.dart';
import '../../model/record_start.dart';
import '../audio_record_ui.dart';
import '../background_playback_ui.dart';
import '../feedback.dart';
import '../glass.dart';
import '../haptics.dart';
import '../motion.dart';
import '../theme.dart';
import '../key_router.dart';
import '../keyboard/key_area.dart';
import '../../actions/actions.dart';
import '../../actions/macro.dart' show ActionRef;
import '../widgets.dart' show LiveIsland;
import 'live_keys.dart';
import 'record_tools.dart';
import 'sections.dart';
import '../pointer_input.dart';

/// The icon and name of each section.
(IconData, String) sectionLook(Section s) => switch (s) {
      Section.build => (Icons.code, 'Build'),
      Section.files => (Icons.folder_open, 'Files'),
      Section.arrange => (Icons.view_timeline, 'Arrange'),
    };

/// The sections in the order the bar and the rail show them.
const sectionOrder = [Section.build, Section.files, Section.arrange];

BoxDecoration _barDecoration({required bool top}) {
  final edge = BorderSide(color: Glass.active ? Neon.ink.withValues(alpha: 0.08) : Neon.line);
  return BoxDecoration(
    color: Glass.active ? Neon.panel.withValues(alpha: 0.6) : Neon.panel,
    border: top ? Border(top: edge) : Border(bottom: edge),
  );
}

/// A top bar that tucks away upwards when [shown] turns false and slides back down when it turns true (a short
/// slide; at once when motion is reduced or off). While the bars' handle is pulled it follows the finger, fading as it
/// goes ([SectionController.barsPull]).
class TuckAway extends StatelessWidget {
  const TuckAway({super.key, required this.shown, required this.child});
  final bool shown;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final pull = SectionController.maybeOf(context)?.barsPull;
    Widget at(double? p) {
      final hidden = p ?? (shown ? 0.0 : 1.0);
      return ClipRect(
        child: AnimatedAlign(
          duration: p != null ? Duration.zero : Motion.move(Motion.standard, Motion.of(context)),
          curve: Curves.easeOutCubic,
          alignment: Alignment.bottomCenter,
          heightFactor: 1 - hidden,
          // An Opacity only while it fades: at 1 it would still cost a layer on every repaint of the bar.
          child: hidden > 0 ? Opacity(opacity: (1 - 0.7 * hidden).clamp(0.0, 1.0), child: child) : child,
        ),
      );
    }

    // A bar held open (the keyboard is up, a setting is showing) doesn't follow a pull.
    if (pull == null || shown && !(SectionController.maybeOf(context)?.barsShown.value ?? true)) return at(null);
    return ValueListenableBuilder<double?>(valueListenable: pull, builder: (context, p, _) => at(p));
  }
}

/// The phone's bottom bar: Build, Files, Arrange. A downward drag on it brings the top row within reach.
class SectionBar extends StatelessWidget {
  const SectionBar({super.key, required this.sections, this.onReach, this.bottomInset = 0});
  final SectionController sections;
  final VoidCallback? onReach;

  /// The system navigation bar's height: the bar's background reaches under it, its buttons stay above it.
  final double bottomInset;

  @override
  Widget build(BuildContext context) => GestureDetector(
        behavior: HitTestBehavior.translucent,
        onVerticalDragEnd: (d) {
          if ((d.primaryVelocity ?? 0) > 200) onReach?.call();
        },
        child: Container(
          height: 48 + bottomInset,
          padding: EdgeInsets.only(bottom: bottomInset),
          decoration: _barDecoration(top: true),
          child: SectionKeys(child: Row(children: [
            for (final s in sectionOrder)
              Expanded(child: _SectionButton(section: s, selected: sections.current == s, onTap: () => sections.show(s))),
          ])),
        ),
      );
}

class _SectionButton extends StatelessWidget {
  const _SectionButton({required this.section, required this.selected, required this.onTap, this.label = true});
  final Section section;
  final bool selected, label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final (icon, name) = sectionLook(section);
    final color = selected ? Neon.green : Neon.dim;
    final button = Semantics(
      button: true,
      selected: selected,
      label: name,
      excludeSemantics: true,
      child: InkWell(
        key: ValueKey('section-${section.name}'),
        onTap: () {
          Haptics.tap();
          onTap();
        },
        child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
          Pressable(radius: 12, child: AnimatedContainer(
            duration: const Duration(milliseconds: 150),
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 3),
            decoration: BoxDecoration(
              color: selected ? Neon.green.withValues(alpha: 0.16) : Colors.transparent,
              borderRadius: BorderRadius.circular(12),
            ),
            child: Icon(icon, size: label ? 19 : 18, color: color),
          )),
          if (label) ...[
            const SizedBox(height: 1),
            Text(name, style: TextStyle(fontSize: 10, color: color, fontWeight: selected ? FontWeight.w700 : null)),
          ],
        ]),
      ),
    );
    // Without its label the name shows on hold (or hover).
    return label ? button : Tooltip(message: name, child: button);
  }
}

/// The section bar's (or rail's) keys: the arrows and WASD step to the previous or next section and show it, Enter
/// goes into the section shown (its first area), Esc from an area comes back here.
class SectionKeys extends StatefulWidget {
  const SectionKeys({super.key, required this.child});
  final Widget child;

  @override
  State<SectionKeys> createState() => _SectionKeysState();
}

class _SectionKeysState extends State<SectionKeys> {
  final _area = GlobalKey<KeyAreaState>();

  bool _key(String id, int count, String? arg) {
    final a = _area.currentState;
    if (a == null) return false;
    switch (id) {
      case 'sections.prev' || 'sections.next':
        for (var i = 0; i < count; i++) {
          moveFocusIn(a.node, id == 'sections.prev' ? KeyMove.prev : KeyMove.next);
        }
        activateFocused();
      case 'sections.open':
        if (a.controlFocused) activateFocused();
        // Once the section is on screen, its first area takes the focus.
        WidgetsBinding.instance.addPostFrameCallback((_) => KeyRouterState.active.value?.focusFirstArea(except: a.node));
      default:
        return false;
    }
    return true;
  }

  @override
  Widget build(BuildContext context) =>
      KeyArea(key: _area, area: Area.sections, label: 'Sections', onAction: _key, child: widget.child);
}

/// The slim rail on the left in landscape, on tablets and on desktop.
class SectionRail extends StatelessWidget {
  const SectionRail({super.key, required this.current, required this.onSelect, this.top, this.bottom,
      this.compact = false, this.inset = EdgeInsets.zero});
  final Section? current;
  final ValueChanged<Section> onSelect;
  final Widget? top, bottom;

  /// Phone landscape (owner, 2026-11-10): a narrow rail of icons without labels (names on hold).
  final bool compact;

  /// The screen's edge insets on the rail's side (a camera cutout, the system bars): the rail's background reaches
  /// under them, its buttons stay clear.
  final EdgeInsets inset;

  @override
  Widget build(BuildContext context) => Container(
        width: (compact ? 44 : 56) + inset.left,
        padding: EdgeInsets.only(left: inset.left, top: inset.top, bottom: inset.bottom),
        decoration: BoxDecoration(
          color: Glass.active ? Neon.panel.withValues(alpha: 0.6) : Neon.panel,
          border: Border(right: BorderSide(color: Glass.active ? Neon.ink.withValues(alpha: 0.08) : Neon.line)),
        ),
        child: Column(children: [
          ?top,
          const SizedBox(height: 4),
          SectionKeys(child: Column(mainAxisSize: MainAxisSize.min, children: [
            for (final s in sectionOrder)
              SizedBox(height: compact ? 44 : 56,
                child: _SectionButton(section: s, selected: current == s, onTap: () => onSelect(s), label: !compact)),
          ])),
          const Spacer(),
          ?bottom,
        ]),
      );
}

/// Left-handed layout (Settings › Appearance and feel › Layout and sizes, #244): a bar's children in mirrored order,
/// so Play and Record sit under the left thumb.
List<Widget> handed(bool leftHanded, List<Widget> children) => leftHanded ? children.reversed.toList() : children;

/// Play, stop, record and undo within thumb reach. A sideways drag on it scrubs the playhead (one bar per 48 px).
/// Where the kit's bar doesn't fit (a phone in portrait, a small one in landscape): the phone's bar as it has always
/// been (owner, 2026-12-10): undo, redo, the position, [extras], the keys, ⏮, Stop (disabled when stopped), Play and
/// Record, with no Automate button (Record's long-press menu arms it, and Record shows a lit dot while it is armed).
/// From [wideTransport] and once its content fits (the control kit's, every target 48 dp): undo, redo, ⏮, Stop (which
/// also goes back to the start when stopped), Play, Record and Automate, the position, [extras] and the keys.
class BottomTransport extends StatefulWidget {
  const BottomTransport({super.key, required this.state, this.midi, this.automation, this.compact = false,
      this.extras = const [], this.extrasWidth = 0, this.inset = EdgeInsets.zero});
  final AppState state;
  final bool compact;

  /// More readouts after the position (phone landscape: the tempo and CPU, which have no status row there).
  final List<Widget> extras;

  /// About how wide [extras] are when shown, so the kit's bar is chosen only where it fits.
  final double extrasWidth;

  /// The screen's edge insets under and beside the bar: its background reaches under them, its buttons stay clear.
  final EdgeInsets inset;

  /// The MIDI keyboard input and the on-screen keys.
  final LiveMidi? midi;

  /// The Automate button's writer (AutomationWriter.current when omitted).
  final AutomationWriter? automation;

  /// From this width the bar has room for ⏮ and Automate (the kit mockup's 600 px).
  static const double wideTransport = 600;

  @override
  State<BottomTransport> createState() => _BottomTransportState();
}

class _BottomTransportState extends State<BottomTransport> {
  double? _scrubFrom, _scrubAt;
  double _dx = 0;

  AppState get s => widget.state;

  static const _pxPerBar = 48.0;
  static const _target = BoxConstraints.tightFor(width: 48, height: 48);

  void _start(DragStartDetails _) {
    _scrubFrom = s.playheadStep;
    _dx = 0;
    Haptics.grab();
  }

  void _update(DragUpdateDetails d) {
    final from = _scrubFrom;
    if (from == null) return;
    _dx += d.delta.dx;
    final bar = s.project.stepsPerBar.toDouble();
    // Whole bars while scrubbing, so the drop lands on a downbeat.
    final at = ((from + _dx / _pxPerBar * bar) / bar).round() * bar;
    final clamped = at.clamp(0.0, (s.project.engineLoopSteps - 1).toDouble()).toDouble();
    if (clamped != _scrubAt) {
      _scrubAt = clamped;
      Haptics.tick();
      setState(() {});
    }
  }

  void _end(DragEndDetails _) {
    final at = _scrubAt;
    _scrubFrom = _scrubAt = null;
    if (at != null) {
      s.seekTo(at);
      Haptics.drop();
    }
    setState(() {});
  }

  Widget _position(LiveMidi? midi) => LiveIsland(child: Center(
        // A live island (widgets.dart): the position changes about 30 times a second while playing.
        child: _scrubAt != null
            ? Text('→ ${(_scrubAt! ~/ s.project.stepsPerBar) + 1}.1', maxLines: 1, softWrap: false,
                style: Neon.code(size: 13, color: Neon.blue))
            : ValueListenableBuilder<int>(
                valueListenable: s.tick,
                builder: (context, _, _) => Text(midi != null && midi.countInLeft > 0 ? 'Count ${midi.countInLeft}' : _positionText(),
                    maxLines: 1, softWrap: false, style: Neon.code(size: 13, color: s.meters.playing ? Neon.text : Neon.dim)),
              ),
      ));

  @override
  Widget build(BuildContext context) {
    final playing = s.transportOn;
    final midi = widget.midi;
    final writer = widget.automation ?? AutomationWriter.current;
    Widget icon(String key, String tip, IconData glyph, VoidCallback? onPressed) => Pressable(child: IconButton(
          key: ValueKey(key),
          tooltip: tip,
          iconSize: 21,
          constraints: _target,
          color: Neon.text,
          icon: Icon(glyph),
          onPressed: onPressed,
        ));
    final undo = icon('transport-undo', 'Undo (Ctrl+Z)', Icons.undo, s.canUndo ? s.undo : null);
    final redo = icon('transport-redo', 'Redo (Ctrl+Shift+Z)', Icons.redo, s.canRedo ? s.redo : null);
    final stop = StopButton(state: s, constraints: _target);
    Widget play(double circle, double box) => Tooltip(
      message: playing ? 'Pause (Space)' : s.paused ? 'Resume (Space)' : 'Play (Space)',
      child: InkResponse(
        key: const ValueKey('transport-play'),
        radius: 24,
        // Following someone's transport (play together), Play is theirs.
        onTap: s.transportFollows
            ? null
            : () {
                Haptics.tap();
                s.togglePlay();
              },
        child: SizedBox.square(dimension: box, child: Center(child: Pressable(circle: true, child: AnimatedOpacity(
          opacity: s.transportFollows ? 0.4 : 1,
          duration: Motion.fade(Motion.small, Motion.of(context)),
          child: AnimatedContainer(
            duration: Motion.fade(Motion.small, Motion.of(context)),
            width: circle,
            height: circle,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: playing ? Neon.green : Colors.transparent,
              border: Border.all(color: Neon.green, width: 2),
              boxShadow: Neon.glow(Neon.green, strength: playing ? 0.6 : 0.2),
            ),
            child: Icon(playing ? Icons.pause : Icons.play_arrow, color: playing ? Neon.bg : Neon.green, size: 24),
          ),
        )))),
      ),
    );
    final keys = midi == null ? null : KeysButton(midi: midi, constraints: _target);
    Widget divider() => Container(width: 1, height: 24, color: Neon.line, margin: const EdgeInsets.symmetric(horizontal: 4));
    Widget scrub(Widget child) => GestureDetector(
          behavior: HitTestBehavior.translucent,
          onHorizontalDragStart: _start,
          onHorizontalDragUpdate: _update,
          onHorizontalDragEnd: _end,
          child: child,
        );
    final bar = LayoutBuilder(builder: (context, box) {
      // The kit's bar needs its 48 dp buttons, two dividers, room for the position and the extras.
      final content = box.maxWidth - widget.inset.left - widget.inset.right - 8;
      final needs = 6 * _target.minWidth + (writer != null ? _target.minWidth : 0) + (midi != null ? _target.minWidth : 0) +
          2 * 9 + 64 + widget.extrasWidth;
      final wide = box.maxWidth >= BottomTransport.wideTransport && content >= needs;
      // A phone's bar keeps the layout the owner is used to (owner, 2026-12-10: "The existing one already works pretty
      // well"); the wider bars are the kit's, at 48 dp.
      if (!wide) return scrub(_phoneBar(midi, writer, play(40, 40)));
      // Record plays a USB keyboard or the on-screen keys, and records the armed audio tracks (audio_record.dart).
      final record = RecordButton(midi: midi, state: s, constraints: _target);
      return scrub(Container(
        height: kitTargetBar(widget.compact) + widget.inset.bottom,
        padding: EdgeInsets.fromLTRB(4 + widget.inset.left, 0, 4 + widget.inset.right, widget.inset.bottom),
        decoration: _barDecoration(top: true),
        child: Row(children: handed(s.settings.leftHanded, [
                undo,
                redo,
                divider(),
                BackToStartButton(state: s, iconSize: 21, constraints: _target),
                stop,
                play(42, 48),
                record,
                if (writer != null) AutomateButton(writer: writer, state: s, size: 48),
                divider(),
                Expanded(child: SizedBox(height: 48, child: _position(midi))),
                ...widget.extras,
                ?keys,
              ])),
      ));
    });
    if (midi == null) return bar;
    return TakeToast(
      midi: midi,
      child: AudioRecordFeedback(state: s, child: BackgroundHintFeedback(child: Column(mainAxisSize: MainAxisSize.min, children: [
        LiveKeysPanel(midi: midi, state: s, compact: widget.compact),
        bar,
      ]))),
    );
  }

  /// A phone's bar as it has been since before the kit (Main at 9ac43f2): 40 dp buttons on a 50 dp bar (40 in a
  /// phone's landscape); after the position, the extras, keys, ⏮, Stop, Play and Record. No Automate button.
  Widget _phoneBar(LiveMidi? midi, AutomationWriter? writer, Widget play) {
    final playing = s.transportOn;
    const small = BoxConstraints(minWidth: 40, minHeight: 40);
    const narrow = BoxConstraints(minWidth: 34, minHeight: 40);
    return Container(
      height: (widget.compact ? 40 : 50) + widget.inset.bottom,
      padding: EdgeInsets.fromLTRB(6 + widget.inset.left, 0, 6 + widget.inset.right, widget.inset.bottom),
      decoration: _barDecoration(top: true),
      child: Row(children: handed(s.settings.leftHanded, [
        Pressable(child: IconButton(
          key: const ValueKey('transport-undo'),
          tooltip: 'Undo (Ctrl+Z)',
          iconSize: 19,
          constraints: small,
          color: Neon.text,
          icon: const Icon(Icons.undo),
          onPressed: s.canUndo ? s.undo : null,
        )),
        Pressable(child: IconButton(
          key: const ValueKey('transport-redo'),
          tooltip: 'Redo (Ctrl+Shift+Z)',
          iconSize: 19,
          constraints: small,
          color: Neon.text,
          icon: const Icon(Icons.redo),
          onPressed: s.canRedo ? s.redo : null,
        )),
        Expanded(
          // A live island (widgets.dart): the position changes about 30 times a second while playing.
          child: SizedBox.expand(child: LiveIsland(child: Center(
            child: _scrubAt != null
                ? Text('→ ${(_scrubAt! ~/ s.project.stepsPerBar) + 1}.1', style: Neon.code(size: 13, color: Neon.blue))
                : ValueListenableBuilder<int>(
                    valueListenable: s.tick,
                    builder: (context, _, _) => Text(midi != null && midi.countInLeft > 0 ? 'Count ${midi.countInLeft}' : _positionText(),
                        style: Neon.code(size: 13, color: s.meters.playing ? Neon.text : Neon.dim)),
                  ),
          ))),
        ),
        ...widget.extras,
        if (midi != null) KeysButton(midi: midi, constraints: narrow),
        BackToStartButton(state: s, iconSize: 21, constraints: narrow, dense: true),
        Pressable(child: IconButton(
          key: const ValueKey('transport-stop'),
          tooltip: 'Stop (Shift+Space)',
          iconSize: 21,
          constraints: small,
          color: Neon.green,
          icon: const Icon(Icons.stop),
          onPressed: (playing || s.paused) && !s.transportFollows ? s.stopPlayback : null, // following: the leader's
        )),
        const SizedBox(width: 4),
        play,
        const SizedBox(width: 4),
        // Record plays a USB keyboard or the on-screen keys, and records the armed audio tracks (audio_record.dart);
        // its hold menu also arms Automate.
        RecordButton(midi: midi, state: s, constraints: small, automation: writer),
      ])),
    );
  }

  String _positionText() {
    final m = s.meters;
    final p = s.project;
    final step = s.playheadStep.floor().clamp(0, p.engineLoopSteps - 1);
    final text = '${step ~/ p.stepsPerBar + 1}.${(step % p.stepsPerBar) ~/ 4 + 1}';
    return m.playing ? text : s.paused ? '$text ‖' : text;
  }
}

/// The bottom transport's height above the screen's inset: 48 dp targets with a little room (the kit mockup's
/// 56 px bar), a little less in a phone's landscape where the height is short.
double kitTargetBar(bool compact) => compact ? 52 : 56;

/// The transport's Stop (owner, 2026-12-08, the kit mockup: "Stop; again: back to start"): playing or paused, it
/// stops; stopped, it goes back to the start as ⏮ does (the loop start when a loop is on, a double tap the project
/// start). Shift+Space stops from the keyboard. Following someone's transport (play together), it is theirs.
class StopButton extends StatefulWidget {
  const StopButton({super.key, required this.state, this.constraints});
  final AppState state;
  final BoxConstraints? constraints;

  @override
  State<StopButton> createState() => _StopButtonState();
}

class _StopButtonState extends State<StopButton> {
  final _clicks = ClickCounter();
  bool _pointer = false; // a press by finger or mouse acts on its down; the button's own press is the keyboard's
  bool _stopped = false; // the last press stopped: the next one goes to the start, not on to the project start

  // The button's own press comes in the same pointer-up dispatch, so the flag clears once that dispatch is done: a
  // drag that started here (no press) doesn't swallow the next keyboard press.
  void _release() => scheduleMicrotask(() => _pointer = false);

  void _press({required bool twice}) {
    final s = widget.state;
    if (s.transportOn || s.paused) {
      s.stopPlayback();
      _stopped = true;
      return;
    }
    s.backToStart(projectStart: twice && !_stopped);
    _stopped = false;
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.state;
    final live = s.transportOn || s.paused;
    final follows = s.transportFollows;
    return Listener(
      onPointerDown: follows
          ? null
          : (e) {
              // The primary button or a finger only: a right or middle click doesn't stop.
              if ((e.buttons & kPrimaryButton) == 0) return;
              _pointer = true;
              _clicks.down(e, target: this);
              Haptics.tap();
              _press(twice: _clicks.twice);
            },
      onPointerUp: follows
          ? null
          : (e) {
              _clicks.up(e);
              _release();
            },
      onPointerCancel: follows ? null : (_) => _release(),
      child: Pressable(child: IconButton(
        key: const ValueKey('transport-stop'),
        tooltip: live ? 'Stop (Shift+Space)' : s.project.loopsRange ? 'Back to the loop start (double tap: the project start)'
            : 'Back to the start',
        iconSize: 21,
        constraints: widget.constraints,
        color: Neon.green,
        icon: const Icon(Icons.stop),
        onPressed: follows
            ? null
            : () {
                if (_pointer) {
                  _pointer = false;
                  return;
                }
                _press(twice: false);
              },
      )),
    );
  }
}

/// The transport's ⏮ (owner, 2026-11-11): one tap goes back to the loop start when a loop is on, else the project
/// start, at once; a second tap soon after goes on to the project start ([ClickCounter]), and the views follow
/// ([AppState.revealStartRequests]). Playing, play goes on from there; stopped, it only moves. Home and Ctrl+Home do
/// the same from the keyboard, and the tooltip names the keys in force.
class BackToStartButton extends StatefulWidget {
  const BackToStartButton({super.key, required this.state, this.iconSize = 22, this.constraints, this.dense = false});
  final AppState state;
  final double iconSize;
  final BoxConstraints? constraints;

  /// Compact density, as a phone's bottom bar has always had it.
  final bool dense;

  @override
  State<BackToStartButton> createState() => _BackToStartButtonState();
}

class _BackToStartButtonState extends State<BackToStartButton> {
  final _clicks = ClickCounter();
  bool _pointer = false; // a press by finger or mouse acts on its down; the button's own press is the keyboard's

  String _keys(String id, String fallback) {
    final r = KeyRouter.of(context) ?? KeyRouterState.active.value;
    final keys = r?.keymap.keysFor(Area.global, ActionRef.action(id)) ?? const [];
    return keys.isEmpty ? fallback : keys.first.format();
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.state;
    final loop = s.project.loopsRange;
    final tip = '${loop ? 'Back to the loop start' : 'Back to the start'} (${_keys('transport.toStart', 'Home')}) · '
        'double tap: the project start (${_keys('transport.toProjectStart', 'Ctrl+Home')})';
    return Listener(
      onPointerDown: (e) {
        _pointer = true;
        _clicks.down(e, target: this);
        Haptics.tap();
        // The first tap acts at once; the second adds the jump to the project start.
        s.backToStart(projectStart: _clicks.twice);
      },
      onPointerUp: _clicks.up,
      child: Pressable(child: IconButton(
        key: const ValueKey('transport-start'),
        tooltip: tip,
        iconSize: widget.iconSize,
        visualDensity: widget.dense ? VisualDensity.compact : null,
        constraints: widget.constraints ?? const BoxConstraints(minWidth: 48, minHeight: 48),
        color: Neon.green,
        icon: const Icon(Icons.skip_previous),
        onPressed: () {
          if (_pointer) {
            _pointer = false;
            return;
          }
          s.backToStart();
        },
      )),
    );
  }
}

/// Record pressed ("Record just works", owner 2026-11-17): with nothing armed it arms the selected track or makes one
/// ([RecordStart.pressRecord]); the first time it does, a tip says what the arm button is for. A microphone that
/// won't open says why in one line.
Future<void> pressRecordButton(BuildContext context, AppState state, LiveMidi midi) async {
  final messenger = ScaffoldMessenger.maybeOf(context);
  final plan = await state.pressRecord(midi, audio: AudioRecorder.current,
      say: (m) => messenger?.showSnackBar(SnackBar(content: Text(m))));
  if (plan == null || state.settings.recordTipShown) return;
  messenger?.showSnackBar(SnackBar(key: const ValueKey('record-tip'), duration: const Duration(seconds: 6),
    content: Text('${plan.created ? 'Recording on a new ${plan.audio ? 'audio' : 'MIDI'} track. ' : ''}'
        'Tip: the ● on a track\'s header arms it, and Record records the armed tracks.')));
  await state.settings.update((s) => s.recordTipShown = true);
}

/// Records into the armed (else selected) track from a USB keyboard or the on-screen keys, which open when no
/// keyboard is connected; a long-press sets the metronome and the count-in.
class RecordButton extends StatelessWidget {
  const RecordButton({super.key, required this.midi, this.state, this.constraints, this.automation});
  final LiveMidi? midi;
  final AppState? state;
  final BoxConstraints? constraints;

  /// Offered in the long-press menu (a phone's transport has no Automate button, owner 2026-12-10), with a small lit
  /// mark on Record while it is armed.
  final AutomationWriter? automation;

  @override
  Widget build(BuildContext context) {
    final m = midi;
    // The tooltip sits outside the long-press: inside it, its own long-press (a finger's tooltip) would win the
    // gesture and the menu would never open.
    Widget button(bool recording) => Tooltip(
          message: recording
              ? 'Stop recording'
              : 'Record into the selected track and the armed audio tracks (${PointerInput.hold}: metronome, count-in)',
          child: GestureDetector(
            onLongPressStart: m == null || state == null ? null : (d) => showRecordOptions(context, state!, m, d.globalPosition,
                automation: automation),
            onSecondaryTapUp: m == null || state == null ? null : (d) => showRecordOptions(context, state!, m, d.globalPosition,
                automation: automation),
            child: Pressable(glow: Neon.pink, child: IconButton(
              key: const ValueKey('transport-record'),
              iconSize: 19,
              constraints: constraints,
              color: Neon.pink,
              isSelected: recording,
              selectedIcon: const Icon(Icons.stop_circle),
              icon: const Icon(Icons.fiber_manual_record),
              onPressed: m == null
                  ? null
                  : () {
                      Haptics.tap();
                      if (state == null) return m.toggleRecord();
                      unawaited(pressRecordButton(context, state!, m));
                    },
            )),
          ),
        );
    final writer = automation;
    Widget marked(bool recording) => writer == null
        ? button(recording)
        : ListenableBuilder(listenable: writer, builder: (context, _) => Stack(clipBehavior: Clip.none, children: [
              button(recording),
              Positioned(top: 7, right: 7, child: IgnorePointer(child: Semantics(
                label: writer.armed ? 'Automate armed' : null,
                child: AnimatedOpacity(
                  key: const ValueKey('transport-record-automate'),
                  opacity: writer.armed ? 1 : 0,
                  duration: Motion.fade(Motion.small, Motion.of(context)),
                  child: Container(width: 7, height: 7, decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: Neon.pink,
                    border: Border.all(color: Neon.bg, width: 1),
                    boxShadow: Neon.glow(Neon.pink, strength: 0.6),
                  )),
                ),
              ))),
            ]));
    if (m == null) return marked(false);
    return ListenableBuilder(listenable: m, builder: (context, _) => marked(m.recording));
  }
}

/// The sections, one in front (an [IndexedStack], so each keeps its state). Switching shows the new one with a short
/// fade and a slight rise (owner, 2026-11-10: a transition when switching sections, snappy), an edit animation of
/// panels: that look with Subtle, longer with a small overshoot with Playful; a fade only when motion is reduced, and
/// nothing when it is off or panels are turned off.
class SectionSwitcher extends StatefulWidget {
  const SectionSwitcher({super.key, required this.index, required this.children});
  final int index;
  final List<Widget> children;

  @override
  State<SectionSwitcher> createState() => _SectionSwitcherState();
}

class _SectionSwitcherState extends State<SectionSwitcher> with SingleTickerProviderStateMixin {
  late final AnimationController _in = AnimationController(vsync: this, duration: Motion.standard, value: 1);
  late final Animation<double> _fade = CurvedAnimation(parent: _in, curve: Curves.easeOutCubic);
  late final Animation<Offset> _rise = Tween(begin: const Offset(0, 0.015), end: Offset.zero)
      .animate(CurvedAnimation(parent: _in, curve: _RiseCurve()));

  @override
  void didUpdateWidget(SectionSwitcher old) {
    super.didUpdateWidget(old);
    if (old.index == widget.index) return;
    final d = EditMotion.scaled(Motion.of(context), EditMotionKind.panels, Motion.standard);
    if (d == null) {
      _in.value = 1;
    } else {
      _in.duration = d;
      _in.forward(from: 0);
    }
  }

  @override
  void dispose() {
    _in.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // The sections behind keep their state but don't rebuild, and their animations stop, until they come forward.
    final stack = IndexedStack(index: widget.index, children: [
      for (var i = 0; i < widget.children.length; i++) Dormant(awake: i == widget.index, child: widget.children[i]),
    ]);
    final fade = FadeTransition(opacity: _fade, child: stack);
    return Motion.of(context) == MotionLevel.full ? SlideTransition(position: _rise, child: fade) : fade;
  }
}

/// The section switch's rise: the ease-out it always had (Subtle), or Playful's overshoot, read as it runs.
class _RiseCurve extends Curve {
  @override
  double transformInternal(double t) => EditMotion.curveOr(Curves.easeOutCubic).transform(t);
}

/// A part of the screen that is out of sight (a section behind, a dock tab not shown): while not [awake] it keeps
/// showing the child it last had, so an app-state change rebuilds only what is on screen, and its tickers stop.
/// Awake again, it takes the current child and catches up in one build.
class Dormant extends StatefulWidget {
  const Dormant({super.key, required this.awake, required this.child});
  final bool awake;
  final Widget child;

  @override
  State<Dormant> createState() => _DormantState();
}

class _DormantState extends State<Dormant> {
  late Widget _shown = widget.child;

  @override
  Widget build(BuildContext context) {
    // The same widget instance as last time is not rebuilt: that is what keeps a sleeping subtree still.
    if (widget.awake) _shown = widget.child;
    return TickerMode(enabled: widget.awake, child: _shown);
  }
}

/// Builds [builder] again only when [select] gives a different value: a frame bar rebuilt with the shell keeps its
/// last widget when nothing it shows changed (an app-state change elsewhere), so it doesn't rebuild at all. [select]
/// must cover everything [builder] reads from outside (the widgets built read the theme and the like themselves).
class Selected extends StatefulWidget {
  const Selected({super.key, required this.select, required this.builder});
  final Object? Function() select;
  final WidgetBuilder builder;

  @override
  State<Selected> createState() => _SelectedState();
}

class _SelectedState extends State<Selected> {
  Object? _value;
  Widget? _built;

  @override
  Widget build(BuildContext context) {
    final v = widget.select();
    if (_built == null || v != _value) {
      _value = v;
      _built = widget.builder(context);
    }
    return _built!;
  }
}

/// A [ListenableBuilder] that sleeps while its part of the screen is [Dormant] (its tickers off): a notification
/// then only marks it stale, and it rebuilds once when it is shown again. For screens that listen to the app state
/// themselves, so a section behind doesn't rebuild on every change.
class AwakeListenableBuilder extends StatefulWidget {
  const AwakeListenableBuilder({super.key, required this.listenable, required this.builder, this.child});
  final Listenable listenable;
  final TransitionBuilder builder;
  final Widget? child;

  @override
  State<AwakeListenableBuilder> createState() => _AwakeListenableBuilderState();
}

class _AwakeListenableBuilderState extends State<AwakeListenableBuilder> {
  ValueListenable<TickerModeData>? _awake;
  bool _stale = false;

  @override
  void initState() {
    super.initState();
    widget.listenable.addListener(_changed);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final awake = TickerMode.getValuesNotifier(context);
    if (awake == _awake) return;
    _awake?.removeListener(_woke);
    _awake = awake..addListener(_woke);
  }

  @override
  void didUpdateWidget(AwakeListenableBuilder old) {
    super.didUpdateWidget(old);
    if (old.listenable != widget.listenable) {
      old.listenable.removeListener(_changed);
      widget.listenable.addListener(_changed);
    }
  }

  @override
  void dispose() {
    widget.listenable.removeListener(_changed);
    _awake?.removeListener(_woke);
    super.dispose();
  }

  void _changed() {
    if (_awake?.value.enabled ?? true) {
      setState(() {});
    } else {
      _stale = true;
    }
  }

  void _woke() {
    if ((_awake?.value.enabled ?? true) && _stale) {
      _stale = false;
      setState(() {});
    }
  }

  @override
  Widget build(BuildContext context) => widget.builder(context, widget.child);
}

/// A panel that slides into place when it first appears: from [from] (a fraction of its own size), solid after a
/// slight fade ([SurfaceSlide]), over [Motion.panel] on an ease-out curve (owner, 2026-11-10: panels slide into place), an edit animation of panels
/// (longer with a small overshoot with Playful); a fade only with Reduced motion, nothing with Off or panels off.
class SlideIn extends StatefulWidget {
  const SlideIn({super.key, required this.child, this.from = const Offset(0, 0.1)});
  final Widget child;
  final Offset from;

  @override
  State<SlideIn> createState() => _SlideInState();
}

class _SlideInState extends State<SlideIn> with SingleTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(vsync: this, duration: Motion.panel);
  late final Animation<double> _slide = CurvedAnimation(parent: _c, curve: _RiseCurve());

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!_c.isDismissed) return;
    final d = EditMotion.scaled(Motion.of(context), EditMotionKind.panels, Motion.panel);
    if (d == null) {
      _c.value = 1;
    } else {
      _c.duration = d;
      _c.forward();
    }
  }

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return SurfaceSlide(animation: _c, from: widget.from, curve: _slide, level: Motion.of(context), child: widget.child);
  }
}

/// A horizontal scroller with soft fades at the edges that have more past them, so hidden buttons are findable.
class ScrollFade extends StatefulWidget {
  const ScrollFade({super.key, required this.child});
  final SingleChildScrollView child;

  @override
  State<ScrollFade> createState() => _ScrollFadeState();
}

class _ScrollFadeState extends State<ScrollFade> {
  bool _left = false, _right = false;

  bool _onMetrics(ScrollMetrics m) {
    final l = m.pixels > m.minScrollExtent + 1, r = m.pixels < m.maxScrollExtent - 1;
    if (l != _left || r != _right) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) setState(() { _left = l; _right = r; });
      });
    }
    return false;
  }

  @override
  Widget build(BuildContext context) {
    Widget fade(bool left) => Positioned(
          top: 0, bottom: 0, left: left ? 0 : null, right: left ? null : 0, width: 28,
          child: IgnorePointer(child: DecoratedBox(
            key: ValueKey(left ? 'scroll-fade-left' : 'scroll-fade-right'),
            decoration: BoxDecoration(gradient: LinearGradient(
              begin: left ? Alignment.centerRight : Alignment.centerLeft,
              end: left ? Alignment.centerLeft : Alignment.centerRight,
              colors: Neon.ramp([Neon.bg.withValues(alpha: 0), Neon.bg.withValues(alpha: 0.85)]),
            )),
            child: Align(
              alignment: left ? Alignment.centerLeft : Alignment.centerRight,
              child: Icon(left ? Icons.chevron_left : Icons.chevron_right, size: 14, color: Neon.dim),
            ),
          )),
        );
    return NotificationListener<ScrollMetricsNotification>(
      onNotification: (n) => _onMetrics(n.metrics),
      child: NotificationListener<ScrollNotification>(
        onNotification: (n) => _onMetrics(n.metrics),
        child: Stack(children: [
          widget.child,
          if (_left) fade(true),
          if (_right) fade(false),
        ]),
      ),
    );
  }
}
