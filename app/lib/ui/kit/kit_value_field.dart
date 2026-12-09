// The control kit's value field (owner, 2026-12-08: "a number field you can drag replaces rows of buttons. Drag to
// scrub, tap to type, double-tap to reset"; the kit mockup's .vf): a glass field with a caption, the value in the
// mono font and a bar showing where it sits in its range; one undo step per gesture through start/changed/end.
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../devices/kit/touch_engage.dart';
import '../glass.dart';
import '../haptics.dart';
import '../motion.dart';
import '../panel_motion.dart' show menuAnimation;
import '../pointer_input.dart' show WheelSteps;
import '../theme.dart';
import '../tokens.dart';
import 'kit_button.dart' show kitTarget;

/// How far a drag moves a choice field by one option, in logical pixels (the mockup's 28 px).
const double kitChoicePixels = 28;

/// A value field: drag it sideways to scrub ([perPixel] per pixel, snapping to [coarseStep]; a second finger held
/// down, or Shift, scrubs ten times finer in [step]s), tap it to type a value, double-tap it to go back to
/// [defaultValue]. Focused, the arrow keys step it (Shift: fine), Enter types and Backspace resets. How it takes a
/// drag follows the knobs' setting ([KnobDrag]): a quick up-and-down swipe still scrolls the page.
///
/// For one undo step per gesture: [onChangeStart] gets the value before, [onChanged] each new value (live while
/// dragging), [onChangeEnd] the value after, once. A typed value, a reset or a key press is a gesture of its own.
class KitValueField extends StatefulWidget {
  const KitValueField({
    super.key,
    required this.label,
    required this.value,
    required this.onChanged,
    this.onChangeStart,
    this.onChangeEnd,
    this.min = 0,
    this.max = 100,
    this.defaultValue,
    this.step = 1,
    this.coarseStep,
    this.perPixel = 0.25,
    this.decimals = 0,
    this.unit = '',
    this.format,
    this.parse,
    this.bipolar = false,
    this.compact = false,
  }) : options = null;

  /// A field choosing one of [options] (its value is the option's index): a drag moves one option per
  /// [kitChoicePixels], and a tap opens the list.
  KitValueField.choice({
    super.key,
    required this.label,
    required List<String> this.options,
    required int index,
    required this.onChanged,
    this.onChangeStart,
    this.onChangeEnd,
    int? defaultIndex,
    this.compact = false,
  }) : assert(options.isNotEmpty),
       value = index.toDouble(),
       min = 0,
       max = (options.length - 1).toDouble(),
       defaultValue = defaultIndex?.toDouble(),
       step = 1,
       coarseStep = 1,
       perPixel = 1 / kitChoicePixels,
       decimals = 0,
       unit = '',
       format = null,
       parse = null,
       bipolar = false;

  /// The caption over the value, and its accessible name.
  final String label;
  final double value;

  /// Null: shown, not changeable.
  final ValueChanged<double>? onChanged;
  final ValueChanged<double>? onChangeStart;
  final ValueChanged<double>? onChangeEnd;
  final double min, max;

  /// Where a double-tap (or Backspace) puts it back; null: no reset.
  final double? defaultValue;

  /// The fine step (typing, Shift and a second finger snap to it) and the coarse one a plain drag and the arrow keys
  /// snap to ([step] when null).
  final double step;
  final double? coarseStep;

  /// How much one logical pixel of drag moves the value.
  final double perPixel;

  /// Decimals shown when there is no [format].
  final int decimals;

  /// Shown dim after the value ('BPM', 'dB', '%').
  final String unit;

  /// The value as text (pan's 'L12', 'C', 'R30'); `toStringAsFixed(decimals)` when null.
  final String Function(double value)? format;

  /// Typed text back to a value (pan's 'L12'); null when it does not read. A number reader when null.
  final double? Function(String text)? parse;

  /// The bar fills from zero (pan's centre) instead of from the left.
  final bool bipolar;

  /// [kitTarget] tall with the caption and value in one row, instead of 58 dp with the caption on top.
  final bool compact;

  /// The choices of a [KitValueField.choice].
  final List<String>? options;

  @override
  State<KitValueField> createState() => _KitValueFieldState();
}

class _KitValueFieldState extends State<KitValueField> with SingleTickerProviderStateMixin {
  final _focus = FocusNode(debugLabel: 'kit value field');
  final _editFocus = FocusNode(debugLabel: 'kit value entry');
  final _link = LayerLink();
  final _bubble = OverlayPortalController();
  late final _bubbleFade = AnimationController(vsync: this);
  final Set<int> _pointers = {};
  TextEditingController? _edit;
  double? _live; // the value while a drag or a wheel burst runs
  double _raw = 0; // the drag's value before snapping
  bool _dragging = false, _fine = false, _focused = false;

  bool get _enabled => widget.onChanged != null;
  bool get _choice => widget.options != null;
  double get _shown => _live ?? widget.value;
  double get _coarse => widget.coarseStep ?? widget.step;
  bool get _fineHeld => !_choice && (_pointers.length >= 2 || HardwareKeyboard.instance.isShiftPressed);

  @override
  void initState() {
    super.initState();
    // Focus leaving the entry (a tap elsewhere) cancels it, as Esc does.
    _editFocus.addListener(() {
      if (!_editFocus.hasFocus && _edit != null) _finishEdit(false, refocus: false);
    });
  }

  @override
  void dispose() {
    _focus.dispose();
    _editFocus.dispose();
    _bubbleFade.dispose();
    _edit?.dispose();
    super.dispose();
  }

  // [v] in range, on the nearest multiple of [s], without float dust.
  double _snap(double v, double s) {
    var out = v.clamp(widget.min, widget.max).toDouble();
    if (s > 0) out = (out / s).roundToDouble() * s;
    return ((out * 1e6).roundToDouble() / 1e6).clamp(widget.min, widget.max).toDouble();
  }

  String _text(double v) {
    final o = widget.options;
    if (o != null) return o[v.round().clamp(0, o.length - 1)];
    return widget.format?.call(v) ?? v.toStringAsFixed(widget.decimals);
  }

  String _spoken(double v) => widget.unit.isEmpty ? _text(v) : '${_text(v)} ${widget.unit}';

  // One change that is a gesture of its own (typed, reset, a key, an accessibility action, a picked option).
  void _commit(double v) {
    final to = _snap(v, widget.step);
    if (!_enabled || to == widget.value) return;
    Haptics.tick();
    widget.onChangeStart?.call(widget.value);
    widget.onChanged!(to);
    widget.onChangeEnd?.call(to);
  }

  void _reset() {
    final d = widget.defaultValue;
    if (d != null) _commit(d);
  }

  // ---- The readout bubble over the field while it is scrubbed.

  void _showBubble() {
    _bubbleFade.duration = Motion.fade(Motion.small, Motion.usabilityOf(context));
    _bubble.show();
    _bubbleFade.forward();
  }

  void _hideBubble() {
    _bubbleFade.duration = Motion.fade(Motion.small, Motion.usabilityOf(context));
    _bubbleFade.reverse().whenCompleteOrCancel(() {
      if (mounted && _bubbleFade.isDismissed && _bubble.isShowing) _bubble.hide();
    });
  }

  // ---- Drag.

  void _dragStart(DragStartDetails _) {
    if (_edit != null) return;
    _raw = widget.value;
    Haptics.grab();
    widget.onChangeStart?.call(widget.value);
    setState(() {
      _live = widget.value;
      _dragging = true;
      _fine = _fineHeld;
    });
    _showBubble();
  }

  // [along] logical pixels along the drag (right, or up, is more).
  void _dragUpdate(double along) {
    if (!_dragging) return;
    final fine = _fineHeld;
    _raw = (_raw + along * widget.perPixel * (fine ? 0.1 : 1)).clamp(widget.min, widget.max).toDouble();
    final v = _snap(_raw, fine ? widget.step : _coarse);
    final moved = v != _live;
    if (fine == _fine && !moved) return;
    setState(() {
      _fine = fine;
      _live = v;
    });
    if (!moved) return;
    Haptics.tick();
    widget.onChanged?.call(v);
  }

  void _dragEnd() {
    if (!_dragging) return;
    final v = _shown;
    setState(() {
      _dragging = false;
      _fine = false;
      _live = null;
    });
    _hideBubble();
    Haptics.drop();
    widget.onChangeEnd?.call(v);
  }

  Map<Type, GestureRecognizerFactory> _gestures(BuildContext context) {
    final settings = MediaQuery.maybeGestureSettingsOf(context);
    // A held second finger counts nothing toward the drag, the moving one all of it.
    const strategy = MultitouchDragStrategy.sumAllPointers;
    if (KnobDrag.sideways) {
      return {
        EngageKnobPanRecognizer: GestureRecognizerFactoryWithHandlers<EngageKnobPanRecognizer>(
          () => EngageKnobPanRecognizer(debugOwner: this),
          (r) => r
            ..gestureSettings = settings
            ..multitouchDragStrategy = strategy
            ..onStart = _dragStart
            // As a knob: right or up is more.
            ..onUpdate = (d) {
              _dragUpdate(-EngageKnobDrag.folded(d).delta.dy);
            }
            ..onEnd = (_) {
              _dragEnd();
            }
            ..onCancel = _dragEnd,
        ),
      };
    }
    return {
      EngageVerticalDragRecognizer: GestureRecognizerFactoryWithHandlers<EngageVerticalDragRecognizer>(
        () => EngageVerticalDragRecognizer(debugOwner: this),
        (r) => r
          ..gestureSettings = settings
          ..multitouchDragStrategy = strategy
          ..onStart = _dragStart
          ..onUpdate = (d) {
            _dragUpdate(-d.delta.dy);
          }
          ..onEnd = (_) {
            _dragEnd();
          }
          ..onCancel = _dragEnd,
      ),
    };
  }

  void _pointerDown(PointerDownEvent e) {
    _pointers.add(e.pointer);
    if (_dragging && _fineHeld != _fine) setState(() => _fine = _fineHeld);
  }

  void _pointerUp(PointerEvent e) {
    _pointers.remove(e.pointer);
    if (_dragging && _fineHeld != _fine) setState(() => _fine = _fineHeld);
  }

  // ---- Mouse wheel: a burst of turns is one gesture.

  void _wheel(int dir, bool fine) {
    if (_dragging || _edit != null) return;
    if (_live == null) {
      widget.onChangeStart?.call(widget.value);
      _live = widget.value;
      _showBubble();
    }
    final v = _snap(_live! + dir * (fine && !_choice ? widget.step : _coarse), widget.step);
    setState(() {
      _fine = fine && !_choice;
      _live = v;
    });
    Haptics.tick();
    widget.onChanged?.call(v);
  }

  void _wheelEnd() {
    if (_dragging || _live == null) return;
    final v = _live!;
    setState(() {
      _live = null;
      _fine = false;
    });
    _hideBubble();
    widget.onChangeEnd?.call(v);
  }

  // ---- Typing (or, for a choice, the list).

  void _startEdit() {
    if (!_enabled || _dragging) return;
    Haptics.tap();
    if (_choice) {
      _pick();
      return;
    }
    final text = _text(widget.value);
    setState(
      () =>
          _edit = TextEditingController(text: text)
            ..selection = TextSelection(baseOffset: 0, extentOffset: text.length),
    );
  }

  void _finishEdit(bool ok, {bool refocus = true}) {
    final c = _edit;
    if (c == null) return;
    setState(() => _edit = null);
    if (ok) {
      final v = widget.parse != null ? widget.parse!(c.text) : _readNumber(c.text);
      if (v != null && v.isFinite) _commit(v);
    }
    WidgetsBinding.instance.addPostFrameCallback((_) => c.dispose());
    if (refocus) _focus.requestFocus();
  }

  static double? _readNumber(String text) =>
      double.tryParse(text.trim().replaceAll(',', '.').replaceAll(RegExp(r'[^0-9.+\-eE]'), ''));

  Future<void> _pick() async {
    final box = context.findRenderObject() as RenderBox?;
    final overlay = Overlay.maybeOf(context)?.context.findRenderObject() as RenderBox?;
    if (box == null || overlay == null) return;
    final at = box.localToGlobal(Offset(0, box.size.height + Space.xs), ancestor: overlay);
    final o = widget.options!;
    final i = await showMenu<int>(
      context: context,
      popUpAnimationStyle: menuAnimation(context),
      position: RelativeRect.fromLTRB(at.dx, at.dy, overlay.size.width - at.dx, overlay.size.height - at.dy),
      items: [
        for (var i = 0; i < o.length; i++)
          CheckedPopupMenuItem(value: i, checked: i == widget.value.round(), child: Text(o[i])),
      ],
    );
    if (i != null && mounted) _commit(i.toDouble());
  }

  // ---- Keys.

  KeyEventResult _key(FocusNode _, KeyEvent e) {
    if (!_enabled || _edit != null || (e is! KeyDownEvent && e is! KeyRepeatEvent)) return KeyEventResult.ignored;
    final s = HardwareKeyboard.instance.isShiftPressed && !_choice ? widget.step : _coarse;
    final k = e.logicalKey;
    if (k == LogicalKeyboardKey.arrowUp || k == LogicalKeyboardKey.arrowRight) {
      _commit(widget.value + s);
    } else if (k == LogicalKeyboardKey.arrowDown || k == LogicalKeyboardKey.arrowLeft) {
      _commit(widget.value - s);
    } else if (k == LogicalKeyboardKey.enter || k == LogicalKeyboardKey.numpadEnter) {
      if (e is KeyDownEvent) _startEdit();
    } else if ((k == LogicalKeyboardKey.backspace || k == LogicalKeyboardKey.delete) && widget.defaultValue != null) {
      _reset();
    } else {
      return KeyEventResult.ignored;
    }
    return KeyEventResult.handled;
  }

  // ---- Look.

  double _norm(double v) =>
      widget.max > widget.min ? ((v - widget.min) / (widget.max - widget.min)).clamp(0.0, 1.0) : 0;

  Widget _bar(MotionLevel level) => LayoutBuilder(
    builder: (context, box) {
      final w = box.maxWidth;
      final n = _norm(_shown);
      final from = widget.bipolar ? _norm(0) : 0.0;
      final left = (n < from ? n : from) * w;
      final width = (n - from).abs() * w;
      // A drag follows the finger with no lag; a change from elsewhere moves there.
      final d = _dragging ? Duration.zero : Motion.move(Motion.standard, level);
      return Stack(
        children: [
          const Positioned.fill(child: ColoredBox(color: Neon.line)),
          AnimatedPositioned(
            key: const ValueKey('kit-value-fill'),
            duration: d,
            curve: Curves.easeOutCubic,
            left: left,
            width: width,
            top: 0,
            bottom: 0,
            child: ColoredBox(color: Roles.accent.withValues(alpha: 0.75)),
          ),
        ],
      );
    },
  );

  Widget _bubbleView(BuildContext context) {
    final text = '${_spoken(_shown)}${_fine ? '  fine' : ''}';
    return Align(
      alignment: Alignment.topLeft,
      child: CompositedTransformFollower(
        link: _link,
        targetAnchor: Alignment.topCenter,
        followerAnchor: Alignment.bottomCenter,
        offset: const Offset(0, -6),
        child: IgnorePointer(
          child: FadeTransition(
            opacity: _bubbleFade,
            child: AnimatedContainer(
              key: const ValueKey('kit-value-bubble'),
              duration: Motion.fade(Motion.small, Motion.usabilityOf(context)),
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
              decoration: surfaceDecoration(Radii.s, color: _fine ? Roles.warning : Roles.selection, extent: 28),
              child: Text(
                text,
                maxLines: 1,
                style: TypeScale.number(size: 13, color: Neon.bg).copyWith(fontWeight: FontWeight.w600, height: 1.2),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _entry() => CallbackShortcuts(
    bindings: {const SingleActivator(LogicalKeyboardKey.escape): () => _finishEdit(false)},
    child: Container(
      key: const ValueKey('kit-value-entry'),
      padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
      decoration: BoxDecoration(
        color: Neon.bg.withValues(alpha: 0.8),
        border: Border.all(color: Roles.selection),
      ),
      child: TextField(
        controller: _edit,
        focusNode: _editFocus,
        autofocus: true,
        maxLines: 1,
        style: TypeScale.number(size: 15).copyWith(fontWeight: FontWeight.w600, height: 1.2),
        cursorColor: Roles.selection,
        keyboardType: widget.parse == null
            ? const TextInputType.numberWithOptions(decimal: true, signed: true)
            : TextInputType.text,
        textInputAction: TextInputAction.done,
        // None of the app's input look: the blue box around it is the edge.
        decoration: const InputDecoration(
          isCollapsed: true,
          filled: false,
          contentPadding: EdgeInsets.zero,
          border: InputBorder.none,
          enabledBorder: InputBorder.none,
          focusedBorder: InputBorder.none,
        ),
        // Enter commits here; the default would drop the focus first, which cancels.
        onEditingComplete: () {},
        onSubmitted: (_) => _finishEdit(true),
      ),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final use = Motion.usabilityOf(context);
    final fade = Motion.fade(Motion.standard, use);
    final enabled = _enabled;
    final editing = _edit != null;
    final ring = _focused && !editing && FocusManager.instance.highlightMode == FocusHighlightMode.traditional;
    final height = widget.compact ? kitTarget : 58.0;
    final edge = _dragging
        ? Roles.selection
        : ring
        ? KeyRing.color
        : Glass.active
        ? Neon.ink.withValues(alpha: 0.1)
        : Neon.line;
    final Gradient fill = _dragging
        ? LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: [Roles.selection.withValues(alpha: 0.14), Neon.panel.withValues(alpha: 0.8)],
            stops: const [0, 1],
          )
        : LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: Glass.active
                ? [
                    Color.lerp(Neon.panel, Colors.white, 0.05)!.withValues(alpha: 0.85),
                    Neon.panel.withValues(alpha: 0.75),
                  ]
                : [Neon.panel, Neon.panel],
            stops: const [0, 0.35],
          );

    final caption = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Flexible(
          child: Text(
            widget.label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(fontSize: TypeScale.caption, color: Neon.dim, letterSpacing: 0.6, height: 1.2),
          ),
        ),
        AnimatedSwitcher(
          duration: fade,
          child: _fine
              ? const Padding(
                  key: ValueKey('fine'),
                  padding: EdgeInsets.only(left: Space.xs),
                  child: Text(
                    'fine',
                    style: TextStyle(
                      fontSize: TypeScale.caption,
                      color: Roles.warning,
                      fontWeight: FontWeight.w700,
                      height: 1.2,
                    ),
                  ),
                )
              : const SizedBox.shrink(key: ValueKey('coarse')),
        ),
      ],
    );

    final value = Row(
      key: const ValueKey('kit-value-text'),
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.baseline,
      textBaseline: TextBaseline.alphabetic,
      children: [
        Flexible(
          child: AnimatedDefaultTextStyle(
            duration: fade,
            style: TypeScale.number(
              size: TypeScale.title,
              color: _dragging ? Roles.selection : Neon.text,
            ).copyWith(fontWeight: FontWeight.w600, height: 1.2),
            child: Text(_text(_shown), maxLines: 1, overflow: TextOverflow.clip, softWrap: false),
          ),
        ),
        if (widget.unit.isNotEmpty) ...[
          const SizedBox(width: Space.xs),
          Text(
            widget.unit,
            style: const TextStyle(fontSize: TypeScale.caption, color: Neon.dim),
          ),
        ],
      ],
    );
    final shown = AnimatedSwitcher(
      duration: fade,
      layoutBuilder: (current, previous) => Stack(alignment: Alignment.centerLeft, children: [...previous, ?current]),
      child: editing ? _entry() : value,
    );

    final body = widget.compact
        ? Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Flexible(child: caption),
                const SizedBox(width: 6),
                Flexible(flex: 2, child: shown),
              ],
            ),
          )
        : Padding(
            padding: const EdgeInsets.fromLTRB(10, 6, 10, 0),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [caption, const SizedBox(height: 1), shown],
            ),
          );

    final field = AnimatedOpacity(
      opacity: enabled ? 1 : 0.4,
      duration: fade,
      child: AnimatedContainer(
        duration: fade,
        height: height,
        constraints: const BoxConstraints(minWidth: kitTarget),
        decoration: surfaceDecoration(
          Radii.m,
          gradient: fill,
          side: BorderSide(color: edge),
          extent: height,
        ),
        child: Stack(
          alignment: widget.compact ? Alignment.centerLeft : Alignment.topLeft,
          children: [
            body,
            Positioned(left: 10, right: 10, bottom: widget.compact ? 4 : 6, height: 2, child: _bar(Motion.of(context))),
          ],
        ),
      ),
    );

    final live = enabled && !editing;
    return Semantics(
      slider: true,
      label: widget.label,
      value: _spoken(_shown),
      enabled: enabled,
      increasedValue: enabled ? _spoken(_snap(widget.value + _coarse, widget.step)) : null,
      decreasedValue: enabled ? _spoken(_snap(widget.value - _coarse, widget.step)) : null,
      onIncrease: enabled ? () => _commit(widget.value + _coarse) : null,
      onDecrease: enabled ? () => _commit(widget.value - _coarse) : null,
      child: ExcludeSemantics(
        excluding: !editing,
        child: Focus(
          focusNode: _focus,
          canRequestFocus: enabled,
          onKeyEvent: _key,
          onFocusChange: (f) => setState(() => _focused = f),
          child: Listener(
            onPointerDown: _pointerDown,
            onPointerUp: _pointerUp,
            onPointerCancel: _pointerUp,
            child: WheelSteps(
              enabled: live,
              onStep: _wheel,
              onEnd: _wheelEnd,
              cursor: !live
                  ? MouseCursor.defer
                  : KnobDrag.sideways
                  ? SystemMouseCursors.resizeLeftRight
                  : SystemMouseCursors.resizeUpDown,
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: live ? _startEdit : null,
                onDoubleTap: live && widget.defaultValue != null ? _reset : null,
                child: RawGestureDetector(
                  behavior: HitTestBehavior.opaque,
                  gestures: live ? _gestures(context) : const {},
                  child: CompositedTransformTarget(
                    link: _link,
                    child: OverlayPortal(controller: _bubble, overlayChildBuilder: _bubbleView, child: field),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
