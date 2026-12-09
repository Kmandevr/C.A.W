// The control kit's value field (lib/ui/kit/kit_value_field.dart): goldens of it idle, dragged with its bubble,
// typed into, compact and bipolar at 360x800 and 1280x800, and its behaviour: one start/changed/end per drag, fine
// steps, tap to type (commit, cancel, a parse function), double-tap reset, arrow keys, clamping, choices and semantics.
import 'package:caw/ui/kit/controls.dart';
import 'package:flutter/gestures.dart' show kDoubleTapTimeout;
import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'golden_util.dart';

String _pan(double v) => v == 0 ? 'C' : '${v < 0 ? 'L' : 'R'}${v.abs().round()}';

double? _readPan(String s) {
  final t = s.trim().toUpperCase();
  if (t == 'C' || t == '0') return 0;
  final n = double.tryParse(t.replaceAll(RegExp('[LR]'), ''));
  if (n == null) return null;
  return t.startsWith('L') ? -n : n;
}

/// What a field reported, gesture by gesture.
class _Log {
  int starts = 0, ends = 0;
  final changed = <double>[];
  double? endValue;
}

/// One field over [initial], kept up to date through its callbacks into [log].
Widget _host(_Log log, double initial, KitValueField Function(double value, ValueChanged<double> set, _Log log) make) {
  var value = initial;
  return MaterialApp(
    home: Scaffold(
      body: Center(
        child: SizedBox(
          width: 200,
          child: StatefulBuilder(builder: (context, setState) => make(value, (v) => setState(() => value = v), log)),
        ),
      ),
    ),
  );
}

KitValueField _bpm(double v, ValueChanged<double> set, _Log log, {bool compact = false}) => KitValueField(
  label: 'BPM',
  value: v,
  min: 20,
  max: 300,
  defaultValue: 120,
  step: 0.1,
  coarseStep: 1,
  decimals: 1,
  unit: 'BPM',
  compact: compact,
  onChangeStart: (_) => log.starts++,
  onChanged: (x) {
    log.changed.add(x);
    set(x);
  },
  onChangeEnd: (x) {
    log.ends++;
    log.endValue = x;
  },
);

KitValueField _panField(double v, ValueChanged<double> set, _Log log) => KitValueField(
  label: 'Pan',
  value: v,
  min: -50,
  max: 50,
  defaultValue: 0,
  perPixel: 0.4,
  format: _pan,
  parse: _readPan,
  bipolar: true,
  onChangeStart: (_) => log.starts++,
  onChanged: (x) {
    log.changed.add(x);
    set(x);
  },
  onChangeEnd: (x) {
    log.ends++;
    log.endValue = x;
  },
);

KitValueField _unit(double v, ValueChanged<double> set, _Log log) => KitValueField.choice(
  label: 'Unit',
  options: const ['2', '4', '8', '16'],
  index: v.round(),
  defaultIndex: 1,
  onChangeStart: (_) => log.starts++,
  onChanged: (x) {
    log.changed.add(x);
    set(x);
  },
  onChangeEnd: (x) {
    log.ends++;
    log.endValue = x;
  },
);

final _field = find.byType(KitValueField);

Future<void> _focusField(WidgetTester tester) async {
  tester.widget<Focus>(find.descendant(of: _field, matching: find.byType(Focus)).first).focusNode!.requestFocus();
  await tester.pump();
}

// Taps the field and waits out the double-tap window, so the tap opens the entry.
Future<void> _tapToType(WidgetTester tester) async {
  await tester.tap(_field);
  await tester.pump(kDoubleTapTimeout + const Duration(milliseconds: 20));
  await tester.pumpAndSettle();
}

/// The golden sheet: a card of fields, as a screen would lay them out.
Widget _sheet() {
  var bpm = 120.0, swing = 12.0, gain = -3.5, pan = -12.0, unit = 1.0;
  return Scaffold(
    backgroundColor: Colors.transparent,
    body: Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 480),
        child: StatefulBuilder(
          builder: (context, set) => ListView(
            padding: const EdgeInsets.fromLTRB(16, 72, 16, 16),
            children: [
              KitCard(
                heading: 'Value fields',
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: KitValueField(
                          key: const ValueKey('bpm'),
                          label: 'BPM',
                          value: bpm,
                          min: 20,
                          max: 300,
                          defaultValue: 120,
                          step: 0.1,
                          decimals: 1,
                          unit: 'BPM',
                          onChanged: (v) => set(() => bpm = v),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: KitValueField(
                          key: const ValueKey('swing'),
                          label: 'Swing',
                          value: swing,
                          max: 75,
                          unit: '%',
                          onChanged: (v) => set(() => swing = v),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  Row(
                    children: [
                      Expanded(
                        child: KitValueField(
                          label: 'Gain',
                          value: gain,
                          min: -60,
                          max: 12,
                          step: 0.1,
                          coarseStep: 0.5,
                          decimals: 1,
                          unit: 'dB',
                          onChanged: (v) => set(() => gain = v),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: KitValueField(
                          label: 'Pan',
                          value: pan,
                          min: -50,
                          max: 50,
                          format: _pan,
                          parse: _readPan,
                          bipolar: true,
                          onChanged: (v) => set(() => pan = v),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  Row(
                    children: [
                      Expanded(
                        child: KitValueField.choice(
                          label: 'Unit',
                          options: const ['2', '4', '8', '16'],
                          index: unit.round(),
                          onChanged: (v) => set(() => unit = v),
                        ),
                      ),
                      const SizedBox(width: 8),
                      const Expanded(child: KitValueField(label: 'Disabled', value: 40, onChanged: null)),
                    ],
                  ),
                  const SizedBox(height: 8),
                  KitValueField(
                    label: 'BPM',
                    value: bpm,
                    min: 20,
                    max: 300,
                    step: 0.1,
                    decimals: 1,
                    unit: 'BPM',
                    compact: true,
                    onChanged: (v) => set(() => bpm = v),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    ),
  );
}

void main() {
  setUp(() => EditableText.debugDeterministicCursor = true);
  tearDown(() => EditableText.debugDeterministicCursor = false);

  const sizes = {'phone': Size(360, 800), 'desktop': Size(1280, 800)};
  for (final MapEntry(key: name, value: size) in sizes.entries) {
    testWidgets('value fields idle, compact and bipolar, $name', (tester) async {
      await pumpGolden(tester, _sheet(), size);
      await expectLater(goldenScreen, matchesGoldenFile('goldens/kit_value_idle_$name.png'));
    });

    testWidgets('a value field dragged, with its bubble, $name', (tester) async {
      await pumpGolden(tester, _sheet(), size);
      final g = await tester.startGesture(tester.getCenter(find.byKey(const ValueKey('bpm'))));
      await g.moveBy(const Offset(20, 0));
      await g.moveBy(const Offset(40, 0));
      await tester.pumpAndSettle();
      await expectLater(goldenScreen, matchesGoldenFile('goldens/kit_value_drag_$name.png'));
      await g.up();
      await tester.pumpAndSettle();
    });

    testWidgets('a value field typed into, $name', (tester) async {
      await pumpGolden(tester, _sheet(), size);
      await tester.tap(find.byKey(const ValueKey('swing')));
      await tester.pump(kDoubleTapTimeout + const Duration(milliseconds: 20));
      await tester.pumpAndSettle();
      await expectLater(goldenScreen, matchesGoldenFile('goldens/kit_value_edit_$name.png'));
    });
  }

  testWidgets('a drag scrubs in coarse steps, calling start and end once and changed as it goes', (tester) async {
    final log = _Log();
    await tester.pumpWidget(_host(log, 120, _bpm));
    final g = await tester.startGesture(tester.getCenter(_field));
    await g.moveBy(const Offset(20, 0));
    await g.moveBy(const Offset(40, 0));
    await g.moveBy(const Offset(40, 0));
    await tester.pump();
    expect(find.text('fine'), findsNothing);
    // The bubble shows the value and unit above the field.
    expect(find.textContaining(' BPM'), findsOneWidget);
    await g.up();
    await tester.pumpAndSettle();
    expect(log.starts, 1);
    expect(log.ends, 1);
    expect(log.changed, isNotEmpty);
    expect(log.endValue, log.changed.last);
    // 80 px past the slop at 0.25 a pixel, on whole numbers.
    expect(log.endValue, greaterThanOrEqualTo(140));
    expect(log.endValue, lessThanOrEqualTo(145));
    expect(log.endValue! % 1, 0);
    expect(find.text(log.endValue!.toStringAsFixed(1)), findsOneWidget);

    // Dragged left it goes down.
    final before = log.endValue!;
    await tester.drag(_field, const Offset(-60, 0));
    await tester.pumpAndSettle();
    expect(log.starts, 2);
    expect(log.ends, 2);
    expect(log.endValue, lessThan(before));
  });

  testWidgets('Shift scrubs in fine steps and says so', (tester) async {
    final log = _Log();
    await tester.pumpWidget(_host(log, 120, _bpm));
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    final g = await tester.startGesture(tester.getCenter(_field));
    await g.moveBy(const Offset(20, 0));
    await g.moveBy(const Offset(30, 0));
    await tester.pump();
    expect(find.text('fine'), findsOneWidget);
    await g.up();
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await tester.pumpAndSettle();
    expect(find.text('fine'), findsNothing);
    // 30 px at a tenth of 0.25 a pixel, in 0.1 steps: under one whole step.
    expect(log.endValue, greaterThan(120));
    expect(log.endValue, lessThan(121.5));
    expect(log.ends, 1);
  });

  testWidgets('a second finger held on the field scrubs in fine steps', (tester) async {
    final log = _Log();
    await tester.pumpWidget(_host(log, 120, _bpm));
    final c = tester.getCenter(_field);
    final g = await tester.startGesture(c, pointer: 1);
    await g.moveBy(const Offset(20, 0));
    final held = await tester.startGesture(c + const Offset(30, 0), pointer: 2);
    await tester.pump();
    final at = log.changed.isEmpty ? 120.0 : log.changed.last;
    await g.moveBy(const Offset(40, 0));
    await tester.pump();
    expect(find.text('fine'), findsOneWidget);
    await held.up();
    await g.up();
    await tester.pumpAndSettle();
    expect(log.starts, 1);
    expect(log.ends, 1);
    expect(log.endValue! - at, inInclusiveRange(0.5, 1.5));
  });

  testWidgets('a tap types a value: Enter commits, Escape and focus loss cancel', (tester) async {
    final log = _Log();
    await tester.pumpWidget(_host(log, 120, _bpm));
    await _tapToType(tester);
    expect(find.byType(TextField), findsOneWidget);
    await tester.enterText(find.byType(TextField), '140.5');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    expect(find.byType(TextField), findsNothing);
    expect(log.changed, [140.5]);
    expect((log.starts, log.ends), (1, 1));
    expect(find.text('140.5'), findsOneWidget);

    await _tapToType(tester);
    await tester.enterText(find.byType(TextField), '90');
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.byType(TextField), findsNothing);
    expect(log.changed, [140.5]);

    await _tapToType(tester);
    await tester.enterText(find.byType(TextField), '90');
    FocusManager.instance.primaryFocus?.unfocus();
    await tester.pumpAndSettle();
    expect(find.byType(TextField), findsNothing);
    expect(log.changed, [140.5]);

    // Text that doesn't read changes nothing; a number out of range is clamped.
    await _tapToType(tester);
    await tester.enterText(find.byType(TextField), 'fast');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    expect(log.changed, [140.5]);
    await _tapToType(tester);
    await tester.enterText(find.byType(TextField), '999');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    expect(log.changed.last, 300);
  });

  testWidgets('a parse function reads pan values', (tester) async {
    final log = _Log();
    await tester.pumpWidget(_host(log, 0, _panField));
    expect(find.text('C'), findsOneWidget);
    await _tapToType(tester);
    await tester.enterText(find.byType(TextField), 'L12');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    expect(log.changed.last, -12);
    expect(find.text('L12'), findsOneWidget);
    await _tapToType(tester);
    await tester.enterText(find.byType(TextField), 'r30');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    expect(find.text('R30'), findsOneWidget);
  });

  testWidgets('a double-tap resets to the default as one change', (tester) async {
    final log = _Log();
    await tester.pumpWidget(_host(log, 150, _bpm));
    await tester.tap(_field);
    await tester.pump(const Duration(milliseconds: 60));
    await tester.tap(_field);
    await tester.pumpAndSettle();
    expect(find.byType(TextField), findsNothing);
    expect(log.changed, [120]);
    expect((log.starts, log.ends), (1, 1));
  });

  testWidgets('arrow keys step it (Shift: fine), Enter types, Backspace resets, all clamped', (tester) async {
    final log = _Log();
    await tester.pumpWidget(_host(log, 299.5, _bpm));
    await _focusField(tester);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pump();
    expect(log.changed.last, 300);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await tester.pump();
    expect(log.changed, [300], reason: 'clamped at the top: no change');
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pump();
    expect(log.changed.last, 299);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await tester.pump();
    expect(log.changed.last, 298.9);
    await tester.sendKeyEvent(LogicalKeyboardKey.backspace);
    await tester.pump();
    expect(log.changed.last, 120);
    expect(log.starts, log.changed.length);
    expect(log.ends, log.changed.length);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(find.byType(TextField), findsOneWidget);
  });

  testWidgets('a drag stops at the ends of the range', (tester) async {
    final log = _Log();
    await tester.pumpWidget(_host(log, 290, _bpm));
    await tester.drag(_field, const Offset(400, 0));
    await tester.pumpAndSettle();
    expect(log.endValue, 300);
    await tester.drag(_field, const Offset(-2000, 0));
    await tester.pumpAndSettle();
    expect(log.endValue, 20);
  });

  testWidgets('a choice field moves one option per 28 px and a tap opens the list', (tester) async {
    final log = _Log();
    await tester.pumpWidget(_host(log, 1, _unit));
    expect(find.text('4'), findsOneWidget);
    final g = await tester.startGesture(tester.getCenter(_field));
    await g.moveBy(const Offset(20, 0));
    await g.moveBy(const Offset(kitChoicePixels * 2, 0));
    await g.up();
    await tester.pumpAndSettle();
    expect(log.endValue, 3);
    expect(find.text('16'), findsOneWidget);
    await tester.tap(_field);
    await tester.pump(kDoubleTapTimeout + const Duration(milliseconds: 20));
    await tester.pumpAndSettle();
    expect(find.byType(CheckedPopupMenuItem<int>), findsNWidgets(4));
    await tester.tap(find.widgetWithText(CheckedPopupMenuItem<int>, '8'));
    await tester.pumpAndSettle();
    expect(log.changed.last, 2);
    expect(find.text('8'), findsOneWidget);
  });

  testWidgets('it is a slider to accessibility, with increase and decrease', (tester) async {
    final handle = tester.ensureSemantics();
    final log = _Log();
    await tester.pumpWidget(_host(log, -12, _panField));
    expect(
      tester.getSemantics(_field),
      isSemantics(
        label: 'Pan',
        value: 'L12',
        increasedValue: 'L11',
        decreasedValue: 'L13',
        isSlider: true,
        hasIncreaseAction: true,
        hasDecreaseAction: true,
      ),
    );
    final id = tester.getSemantics(_field).id;
    tester.getSemantics(_field).owner!.performAction(id, SemanticsAction.increase);
    await tester.pumpAndSettle();
    expect(log.changed.last, -11);
    expect((log.starts, log.ends), (1, 1));
    handle.dispose();
  });

  testWidgets('both sizes are at least 48 dp tall; a disabled field does nothing', (tester) async {
    final log = _Log();
    await tester.pumpWidget(_host(log, 120, _bpm));
    expect(tester.getSize(_field).height, 58);
    await tester.pumpWidget(_host(log, 120, (v, s, l) => _bpm(v, s, l, compact: true)));
    // The same field turning compact animates to its new height.
    await tester.pumpAndSettle();
    expect(tester.getSize(_field).height, kitTarget);
    expect(tester.getSize(_field).width, greaterThanOrEqualTo(kitTarget));

    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: Center(
            child: SizedBox(width: 200, child: KitValueField(label: 'Off', value: 3, onChanged: null)),
          ),
        ),
      ),
    );
    await tester.drag(_field, const Offset(80, 0));
    await tester.tap(_field);
    await tester.pumpAndSettle();
    expect(find.byType(TextField), findsNothing);
    expect(find.text('3'), findsOneWidget);
  });
}
