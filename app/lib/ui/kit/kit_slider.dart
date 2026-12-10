// The control kit's slider (owner, 2026-12-10: "some can be sliders"): for a felt amount (a volume, a strength, a
// mix), a thin track with its caption and value over it in a 48 dp target; a drag follows the finger, a double-tap
// resets, the arrow keys step it; one undo step per gesture through start/changed/end.
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../haptics.dart';
import '../motion.dart';
import '../theme.dart';
import '../tokens.dart';
import 'kit_button.dart' show kitTarget;

/// A slider for an amount you feel rather than type (exact numbers take a [KitValueField]). A drag anywhere on it
/// moves the thumb under the finger at once; a double-tap goes back to [defaultValue]; focused, the arrow keys move
/// it by [step] (Shift: a tenth when free; one division when [divisions] is set), holding one is one gesture ended on
/// release, and Backspace resets. [onChangeStart] gets the value before a gesture, [onChanged]
/// each value while it moves, [onChangeEnd] the value after, once.
class KitSlider extends StatefulWidget {
  const KitSlider({
    super.key,
    required this.label,
    required this.value,
    required this.onChanged,
    this.onChangeStart,
    this.onChangeEnd,
    this.min = 0,
    this.max = 1,
    this.divisions,
    this.defaultValue,
    required this.format,
    this.color,
  });

  /// The caption, and its accessible name.
  final String label;
  final double value, min, max;

  /// Null: shown, not changeable.
  final ValueChanged<double>? onChanged;
  final ValueChanged<double>? onChangeStart, onChangeEnd;

  /// Snaps to this many steps over the range; free when null.
  final int? divisions;

  /// Where a double-tap (or Backspace) puts it back; null: no reset.
  final double? defaultValue;

  /// The value as shown ('35%', 'Off').
  final String Function(double value) format;

  /// The track's colour ([Roles.accent] when null).
  final Color? color;

  double get step => (max - min) / (divisions ?? 100);

  @override
  State<KitSlider> createState() => _KitSliderState();
}

class _KitSliderState extends State<KitSlider> {
  final _focus = FocusNode(debugLabel: 'KitSlider');
  bool _dragging = false;

  @override
  void initState() {
    super.initState();
    // A key released after the focus moved away never reaches [_key]: end its gesture here.
    _focus.addListener(() {
      if (!_focus.hasFocus) _endHeld();
    });
  }

  @override
  void dispose() {
    _focus.dispose();
    super.dispose();
  }

  bool get _enabled => widget.onChanged != null;

  double _snap(double v) {
    final w = widget;
    final c = v.clamp(w.min, w.max).toDouble();
    if (w.divisions == null) return c;
    return (w.min + ((c - w.min) / w.step).round() * w.step).clamp(w.min, w.max).toDouble();
  }

  double _at(double dx, double width) =>
      _snap(widget.min + (dx / (width <= 0 ? 1 : width)).clamp(0, 1) * (widget.max - widget.min));

  void _set(double v) {
    if (v != widget.value) widget.onChanged?.call(v);
  }

  /// A gesture of one step: start, the new value, end.
  void _once(double v) {
    if (!_enabled) return;
    final s = _snap(v);
    widget.onChangeStart?.call(widget.value);
    _set(s);
    widget.onChangeEnd?.call(s);
  }

  void _reset() {
    final d = widget.defaultValue;
    if (d == null || !_enabled) return;
    Haptics.tap();
    _once(d);
  }

  /// The arrow key held down, if any: its first press starts one gesture, repeats only change the value, and its
  /// release ends it, so holding an arrow is one undo step and one save.
  LogicalKeyboardKey? _held;

  void _endHeld() {
    if (_held == null) return;
    _held = null;
    widget.onChangeEnd?.call(widget.value);
  }

  KeyEventResult _key(FocusNode _, KeyEvent e) {
    final k = e.logicalKey;
    final up = k == LogicalKeyboardKey.arrowRight || k == LogicalKeyboardKey.arrowUp;
    final down = k == LogicalKeyboardKey.arrowLeft || k == LogicalKeyboardKey.arrowDown;
    if (e is KeyUpEvent) {
      if (k != _held) return KeyEventResult.ignored;
      _endHeld();
      return KeyEventResult.handled;
    }
    if (!_enabled) return KeyEventResult.ignored;
    if (up || down) {
      // Shift is fine: a tenth of a step on a free slider; a divided one can't hold a tenth, so it moves one division.
      final fine = HardwareKeyboard.instance.isShiftPressed && widget.divisions == null;
      final step = fine ? widget.step / 10 : widget.step;
      if (_held != k) {
        _endHeld();
        _held = k;
        widget.onChangeStart?.call(widget.value);
      }
      _set(_snap(widget.value + (up ? step : -step)));
      return KeyEventResult.handled;
    }
    if (e is KeyDownEvent && (k == LogicalKeyboardKey.backspace || k == LogicalKeyboardKey.delete)) {
      _endHeld();
      _reset();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) {
    final w = widget;
    final level = Motion.usabilityOf(context);
    final c = w.color ?? Roles.accent;
    final t = w.max == w.min ? 0.0 : ((w.value - w.min) / (w.max - w.min)).clamp(0.0, 1.0);
    return Semantics(
      slider: true,
      label: w.label,
      value: w.format(w.value),
      increasedValue: w.format((w.value + w.step).clamp(w.min, w.max).toDouble()),
      decreasedValue: w.format((w.value - w.step).clamp(w.min, w.max).toDouble()),
      enabled: _enabled,
      onIncrease: _enabled ? () => _once(w.value + w.step) : null,
      onDecrease: _enabled ? () => _once(w.value - w.step) : null,
      child: Focus(
        focusNode: _focus,
        onKeyEvent: _key,
        child: LayoutBuilder(builder: (context, box) {
          // The track's inset on each side, so the thumb's middle reaches both ends.
          const inset = 8.0;
          final width = box.maxWidth - 2 * inset;
          return GestureDetector(
            behavior: HitTestBehavior.opaque,
            onDoubleTap: _enabled && w.defaultValue != null ? _reset : null,
            onHorizontalDragStart: !_enabled
                ? null
                : (d) {
                    setState(() => _dragging = true);
                    w.onChangeStart?.call(w.value);
                    _set(_at(d.localPosition.dx - inset, width));
                  },
            onHorizontalDragUpdate: !_enabled ? null : (d) => _set(_at(d.localPosition.dx - inset, width)),
            onHorizontalDragEnd: !_enabled
                ? null
                : (_) {
                    setState(() => _dragging = false);
                    Haptics.tap();
                    w.onChangeEnd?.call(w.value);
                  },
            dragStartBehavior: DragStartBehavior.down,
            child: ListenableBuilder(
              listenable: _focus,
              builder: (context, _) => AnimatedOpacity(
                opacity: _enabled ? 1 : 0.4,
                duration: Motion.fade(Motion.standard, level),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(minHeight: kitTarget + 8),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: inset),
                    child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                      const SizedBox(height: 6),
                      Row(crossAxisAlignment: CrossAxisAlignment.end, children: [
                        Expanded(
                          child: Text(w.label,
                              style: const TextStyle(fontSize: TypeScale.label, color: Neon.dim, fontWeight: FontWeight.w600)),
                        ),
                        const SizedBox(width: Space.s),
                        Text(w.format(w.value),
                            key: const ValueKey('kit-slider-value'), style: TypeScale.number(color: _dragging ? c : Neon.text)),
                      ]),
                      SizedBox(
                        height: 26,
                        child: CustomPaint(
                          painter: _TrackPainter(t: t, color: c, focused: _focus.hasFocus, active: _dragging),
                        ),
                      ),
                    ]),
                  ),
                ),
              ),
            ),
          );
        }),
      ),
    );
  }
}

class _TrackPainter extends CustomPainter {
  _TrackPainter({required this.t, required this.color, required this.focused, required this.active});
  final double t;
  final Color color;
  final bool focused, active;

  @override
  void paint(Canvas canvas, Size size) {
    final y = size.height / 2;
    final x = t * size.width;
    final track = Paint()
      ..strokeWidth = 3
      ..strokeCap = StrokeCap.round;
    canvas.drawLine(Offset(0, y), Offset(size.width, y), track..color = Neon.line.withValues(alpha: 0.35));
    canvas.drawLine(Offset(0, y), Offset(x, y), track..color = color);
    if (focused) {
      canvas.drawCircle(Offset(x, y), 11, Paint()..color = KeyRing.accent.withValues(alpha: 0.35));
    }
    canvas.drawCircle(Offset(x, y), active ? 8 : 7, Paint()..color = color);
    canvas.drawCircle(Offset(x, y), active ? 3.5 : 3, Paint()..color = Neon.bg);
  }

  @override
  bool shouldRepaint(_TrackPainter old) =>
      old.t != t || old.color != color || old.focused != focused || old.active != active;
}
