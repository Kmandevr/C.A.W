// Tests Settings on the control kit (owner, 2026-12-08; controls by meaning, 2026-12-10): on a 360x800 phone and a
// 1280x800 desktop every section's page, every group unfolded, has no tap target under 48 dp and no cut-off text; and
// each kind of row (switch, choice field, value field, slider, the drawn velocity curve) changes its saved setting
// through the shipped gestures (tap, sideways drag, tap to choose or type, double-tap to reset).
import 'package:caw/model/settings.dart';
import 'package:caw/ui/kit/controls.dart';
import 'package:caw/ui/settings/settings_page.dart';
import 'package:caw/ui/settings/settings_registry.dart';
import 'package:caw/ui/settings/settings_widgets.dart';
import 'package:caw/ui/theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter/gestures.dart' show kDoubleTapTimeout;
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';

import 'golden_util.dart';

const _phone = Size(360, 800);
const _desktop = Size(1280, 800);

Future<void> _pump(WidgetTester tester, Settings s, Size size, {SettingsSection? initial}) async {
  await loadAppFonts(tester);
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(MaterialApp(
    theme: Neon.theme(),
    home: SettingsPage(settings: s, initial: initial, onEditKeys: (_) async {}),
  ));
  await tester.pumpAndSettle();
}

/// Opens [section]'s page (a tap in the list on a phone; the initial pane on a desktop) with every group unfolded.
Future<void> _open(WidgetTester tester, SettingsSection section, Size size) async {
  if (size.width < settingsTwoPaneWidth) {
    final tile = find.byKey(ValueKey('section-${section.name}'));
    await tester.scrollUntilVisible(tile, 100, scrollable: find.descendant(of: find.byKey(const ValueKey('settings-list')), matching: find.byType(Scrollable)).first);
    await tester.ensureVisible(tile);
    await tester.pumpAndSettle();
    await tester.tap(tile);
    await tester.pumpAndSettle();
  }
  for (final card in section.cards) {
    if (find.byKey(ValueKey('fold-${card.name}'), skipOffstage: false).evaluate().isNotEmpty) continue;
    final heading = find.byKey(ValueKey('group-${card.name}'));
    if (heading.evaluate().isEmpty) continue;
    await tester.ensureVisible(heading.first);
    await tester.pumpAndSettle();
    await tester.tap(heading.first);
    await tester.pumpAndSettle();
  }
}

/// Picks [option] from the choice field [key]'s list (a tap opens it).
Future<void> _choose(WidgetTester tester, String key, String option) async {
  final field = find.byKey(ValueKey(key));
  await tester.ensureVisible(field);
  await tester.pumpAndSettle();
  await tester.tap(field);
  await tester.pumpAndSettle();
  await tester.tap(find.descendant(of: find.byType(CheckedPopupMenuItem<int>), matching: find.text(option)).last);
  await tester.pumpAndSettle();
}

/// Every text on screen that hit its line limit (cut off with an ellipsis or clipped).
List<String> _cut(WidgetTester tester) => [
      for (final e in find.byType(RichText, skipOffstage: false).evaluate())
        if (e.renderObject case final RenderParagraph r when r.attached && r.hasSize && r.didExceedMaxLines)
          r.text.toPlainText(),
    ];

/// The tap targets under 48 dp on [section]'s page, scrolled from top to bottom (the guideline checks what shows).
Future<Set<String>> _small(WidgetTester tester, SettingsSection section) async {
  final page = find.byKey(ValueKey('section-page-${section.name}'));
  final position = tester.state<ScrollableState>(find.descendant(of: page, matching: find.byType(Scrollable)).first).position;
  final out = <String>{};
  for (var at = 0.0;; at += 300) {
    position.jumpTo(at.clamp(0, position.maxScrollExtent));
    await tester.pump();
    final ev = await const MinimumTapTargetGuideline(size: Size(48, 48), link: '').evaluate(tester);
    if (!ev.passed) {
      for (final line in ev.reason!.split('\n')) {
        if (line.trim().isEmpty || line.startsWith('See also')) continue;
        // The same node at another scroll position is the same target: keep its label and size, not its place.
        final label = RegExp(r'label: "([^"]*)"').firstMatch(line)?.group(1) ?? line;
        final rect = RegExp(r'Rect.fromLTRB\(([^)]*)\)').firstMatch(line)?.group(1)?.split(', ').map(double.parse).toList();
        out.add(rect == null ? label : '$label ${(rect[2] - rect[0]).round()}x${(rect[3] - rect[1]).round()}');
      }
    }
    if (at >= position.maxScrollExtent) break;
  }
  position.jumpTo(0);
  await tester.pump();
  return out;
}

/// Every control on [section]'s page whose touch area is under 48 dp on a side: ink responses (rows, buttons,
/// segments), switches, sliders, drop-downs and kit value fields, by their text or type.
List<String> _smallControls(WidgetTester tester) {
  final out = <String>[];
  // A Material button's or switch row's own box (its padded touch area), not the ink inside it.
  final wrapped = find.byWidgetPredicate((w) => w is ButtonStyleButton || w is IconButton || w is SwitchListTile,
      skipOffstage: false);
  final inner = {
    for (final e in find.descendant(of: wrapped, matching: find.byType(InkResponse), skipOffstage: false).evaluate()) e.widget,
    for (final e in find.descendant(of: wrapped, matching: find.byType(InkWell), skipOffstage: false).evaluate()) e.widget,
    for (final e in find.descendant(of: wrapped, matching: find.byType(Switch), skipOffstage: false).evaluate()) e.widget,
  };
  bool control(Widget w) =>
      (w is InkResponse && (w.onTap != null || w.onLongPress != null) && !inner.contains(w)) ||
      w is ButtonStyleButton ||
      w is IconButton ||
      (w is Switch && !inner.contains(w)) ||
      w is Slider ||
      w is DropdownButton ||
      w is KitValueField ||
      w is KitSwitch;
  for (final e in find.byWidgetPredicate(control, skipOffstage: false).evaluate()) {
    final box = e.renderObject;
    if (box is! RenderBox || !box.hasSize) continue;
    if (box.size.width >= 47.5 && box.size.height >= 47.5) continue;
    final text = find.descendant(of: find.byWidget(e.widget), matching: find.byType(RichText), skipOffstage: false);
    final label = text.evaluate().isEmpty
        ? e.widget.runtimeType.toString()
        : (text.evaluate().first.widget as RichText).text.toPlainText();
    out.add('$label ${box.size.width.round()}x${box.size.height.round()}');
  }
  return out;
}

/// Settings that keep what each save wrote (`toJson` at the save), so a test checks the saved value, not only the
/// one shown.
class _Saved extends Settings {
  final saved = <Map<String, Object?>>[];

  @override
  Future<void> save() {
    saved.add(Map.of(toJson()));
    return super.save();
  }

  Object? last(String key) => saved.isEmpty ? null : saved.last[key];
}

void main() {
  for (final (name, size) in [('phone', _phone), ('desktop', _desktop)]) {
    testWidgets('$name: a switch row, a choice field, a pair and a value field change and save their settings',
        (tester) async {
      final s = _Saved();
      await _pump(tester, s, size, initial: SettingsSection.arrange);
      await _open(tester, SettingsSection.arrange, size);

      // A switch: a tap on its row (the whole row is the target) turns it off and saves.
      final follow = find.byKey(const ValueKey('setting-editing.follow'));
      await tester.ensureVisible(follow);
      await tester.pumpAndSettle();
      expect(tester.getSize(follow).height, greaterThanOrEqualTo(48));
      await tester.tap(find.text(settingEntry('editing.follow')!.title));
      await tester.pumpAndSettle();
      expect(s.followPlayhead, isFalse);
      expect(s.last('follow_playhead'), false);
      // ...and a tap on the switch itself back on.
      await tester.tap(find.byKey(const ValueKey('switch-editing.follow')));
      await tester.pumpAndSettle();
      expect(s.last('follow_playhead'), true);

      await tester.pumpWidget(const SizedBox());
      await _pump(tester, s, size, initial: SettingsSection.roll);
      await _open(tester, SettingsSection.roll, size);

      // A few choices are a choice field, never a row of buttons (owner, 2026-12-10): a tap opens the list...
      expect(find.byType(KitSegmented<StartTool>), findsNothing);
      await _choose(tester, 'choice-editing.tool', 'Select');
      expect(s.rollTool, StartTool.select);
      expect(s.last('roll_tool'), 'select');
      // ...and a sideways drag steps back, applied once when the finger lifts.
      final tool = find.byKey(const ValueKey('choice-editing.tool'));
      final saves0 = s.saved.length;
      final t = await tester.startGesture(tester.getCenter(tool));
      await t.moveBy(const Offset(-20, 0));
      await t.moveBy(const Offset(-kitChoicePixels, 0));
      await tester.pump();
      expect(s.rollTool, StartTool.select, reason: 'not applied while the finger is down');
      await t.up();
      await tester.pumpAndSettle();
      expect(s.rollTool, StartTool.draw);
      expect(s.saved.length, saves0 + 1, reason: 'one save for the gesture');

      // The grid and snapping are a pair: side by side where the page is wide enough, else one over the other.
      final grid = find.byKey(const ValueKey('dropdown-editing.grid'));
      final snap = find.byKey(const ValueKey('setting-editing.snap'));
      await tester.ensureVisible(grid);
      await tester.pumpAndSettle();
      final pairWide = tester.getSize(find.byType(SettingPair).first).width >= settingPairWidth;
      if (pairWide) {
        expect((tester.getTopLeft(snap).dy - tester.getTopLeft(find.byKey(const ValueKey('setting-editing.grid'))).dy).abs(),
            lessThan(40), reason: 'side by side');
      } else {
        expect(tester.getTopLeft(snap).dy, greaterThan(tester.getBottomLeft(grid).dy), reason: 'one over the other');
      }
      // A choice field (the grid): a sideways drag steps through the choices, applied once, when the finger lifts.
      final before = s.rollGrid, saves = s.saved.length;
      final g = await tester.startGesture(tester.getCenter(grid));
      await g.moveBy(const Offset(20, 0));
      await g.moveBy(const Offset(kitChoicePixels, 0));
      await tester.pump();
      expect(s.rollGrid, before, reason: 'not applied while the finger is down');
      await g.up();
      await tester.pumpAndSettle();
      final next = Settings.rollGrids[Settings.rollGrids.indexOf(before) + 1];
      expect(s.rollGrid, next);
      expect(s.last('roll_grid'), next);
      expect(s.saved.length, saves + 1, reason: 'one save for the gesture');

      // A value field (the piano roll's row height): a sideways drag shows it moving and saves once at the end.
      final rows = find.byKey(const ValueKey('slider-editing.rowHeight'));
      await tester.ensureVisible(rows);
      await tester.pumpAndSettle();
      final h0 = s.roll.rowHeight, n0 = s.saved.length;
      final d = await tester.startGesture(tester.getCenter(rows));
      await d.moveBy(const Offset(20, 0));
      await d.moveBy(const Offset(40, 0));
      await tester.pump();
      expect(s.roll.rowHeight, greaterThan(h0), reason: 'shown while dragging');
      expect(s.saved.length, n0, reason: 'not saved while dragging');
      await d.up();
      await tester.pumpAndSettle();
      expect(s.saved.length, n0 + 1);
      expect((s.saved.last['roll']! as Map)['row_height'], s.roll.rowHeight);
      expect(s.roll.rowHeight, greaterThan(h0));
      // A tap types a value.
      await tester.tap(rows);
      await tester.pump(kDoubleTapTimeout + const Duration(milliseconds: 20));
      await tester.pumpAndSettle();
      await tester.enterText(find.descendant(of: rows, matching: find.byType(TextField)), '30');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pumpAndSettle();
      expect(s.roll.rowHeight, 30);
      // A double-tap puts back the default.
      await tester.tap(rows);
      await tester.pump(const Duration(milliseconds: 60));
      await tester.tap(rows);
      await tester.pumpAndSettle();
      expect(s.roll.rowHeight, const RollLook().rowHeight);
      expect(tester.takeException(), isNull);
    });

    testWidgets('$name: a felt amount is a slider: a drag follows the finger and saves once, a double-tap resets',
        (tester) async {
      final s = _Saved();
      await _pump(tester, s, size, initial: SettingsSection.recording);
      await _open(tester, SettingsSection.recording, size);
      final vol = find.byKey(const ValueKey('amount-recording.clickVolume'));
      await tester.ensureVisible(vol);
      await tester.pumpAndSettle();
      expect(tester.getSize(vol).height, greaterThanOrEqualTo(48));
      expect(find.descendant(of: vol, matching: find.text('100%')), findsOneWidget, reason: 'the value shows');
      final n0 = s.saved.length;
      final r = tester.getRect(vol);
      // The drag starts at the finger: the thumb jumps to it, then follows.
      final g = await tester.startGesture(Offset(r.left + r.width * 0.5, r.center.dy + 10));
      await g.moveBy(const Offset(-30, 0));
      await tester.pump();
      expect(s.clickVolume, lessThan(0.6), reason: 'shown while dragging');
      expect(s.saved.length, n0, reason: 'not saved while dragging');
      await g.up();
      await tester.pumpAndSettle();
      expect(s.saved.length, n0 + 1, reason: 'one save for the gesture');
      expect(s.last('click_volume'), s.clickVolume);
      expect(find.descendant(of: vol, matching: find.text('${(s.clickVolume * 100).round()}%')), findsOneWidget);
      // A double-tap puts back the default (full volume).
      await tester.tap(vol);
      await tester.pump(const Duration(milliseconds: 60));
      await tester.tap(vol);
      await tester.pumpAndSettle();
      expect(s.clickVolume, 1);
      expect(s.last('click_volume'), 1);
      expect(tester.takeException(), isNull);
    });

    testWidgets('$name: the velocity curve is drawn and dragged; Fixed opens its slider inside the row',
        (tester) async {
      final s = _Saved();
      await _pump(tester, s, size, initial: SettingsSection.midi);
      await _open(tester, SettingsSection.midi, size);
      final picture = find.byKey(const ValueKey('velocity-curve-picture'));
      await tester.ensureVisible(picture);
      await tester.pumpAndSettle();
      expect(tester.getSize(picture).height, greaterThanOrEqualTo(48));
      // A vertical drag that starts on the picture is the page's scroll: the page moves, the curve doesn't.
      final page = tester.state<ScrollableState>(find
          .descendant(of: find.byKey(const ValueKey('section-page-midi')), matching: find.byType(Scrollable))
          .first).position;
      final before = page.pixels;
      s.saved.clear(); // the groups unfolded to get here
      expect(before, greaterThan(0), reason: 'scrolled down to the picture, so it can scroll back');
      await tester.drag(picture, const Offset(0, 120));
      await tester.pumpAndSettle();
      expect(page.pixels, lessThan(before), reason: 'the page scrolled');
      expect(s.velocityCurve, VelocityCurve.linear);
      expect(s.saved, isEmpty, reason: 'nothing changed, nothing saved');
      await tester.ensureVisible(picture);
      await tester.pumpAndSettle();
      // Sideways: right is softer, left is harder, a step per 28 px, shown while moving and saved once at the end.
      await tester.drag(picture, const Offset(50, 0));
      await tester.pumpAndSettle();
      expect(s.velocityCurve, VelocityCurve.soft);
      expect(s.saved, hasLength(1));
      expect(s.last('velocity_curve'), 'soft');
      await tester.drag(picture, const Offset(-90, 0));
      await tester.pumpAndSettle();
      expect(s.velocityCurve, VelocityCurve.hard);
      expect(s.saved, hasLength(2), reason: 'two steps in one drag, one save');
      expect(s.last('velocity_curve'), 'hard');
      // Fixed, from the choice field, opens its velocity inside the row.
      final fixed = find.byKey(const ValueKey('amount-midi.fixedVelocity'));
      expect(fixed, findsNothing);
      await _choose(tester, 'choice-midi.velocity', 'Fixed');
      expect(s.last('velocity_curve'), 'fixed');
      expect(find.descendant(of: find.byKey(const ValueKey('setting-midi.velocity')), matching: fixed), findsOneWidget);
      await tester.ensureVisible(fixed);
      await tester.pumpAndSettle();
      await tester.drag(fixed, const Offset(-80, 0));
      await tester.pumpAndSettle();
      expect(s.midiFixedVelocity, lessThan(0.8));
      expect(s.last('midi_fixed_velocity'), s.midiFixedVelocity);
      // With Fixed, dragging the drawn line sideways moves the one velocity, saved when the drag ends.
      final v0 = s.midiFixedVelocity;
      await tester.ensureVisible(picture);
      await tester.pumpAndSettle();
      await tester.drag(picture, const Offset(60, 0));
      await tester.pumpAndSettle();
      expect(s.midiFixedVelocity, greaterThan(v0));
      expect(s.last('midi_fixed_velocity'), s.midiFixedVelocity);
    });
  }

  for (final (kind, divisions) in [('divided', 19), ('free', null)]) {
    testWidgets('a $kind kit slider: Shift+arrow moves it, holding an arrow is one gesture ended on release',
        (tester) async {
      var value = 0.6;
      var starts = 0, changes = 0, ends = 0;
      await tester.pumpWidget(MaterialApp(
        theme: Neon.theme(),
        home: Scaffold(
          body: StatefulBuilder(
            builder: (context, setState) => KitSlider(
              key: const ValueKey('slider'),
              label: 'Velocity',
              format: (v) => '${(v * 100).round()}%',
              value: value,
              min: 0.05,
              max: 1,
              divisions: divisions,
              onChangeStart: (_) => starts++,
              onChanged: (v) => setState(() {
                changes++;
                value = v;
              }),
              onChangeEnd: (_) => ends++,
            ),
          ),
        ),
      ));
      tester
          .widget<Focus>(find.descendant(of: find.byKey(const ValueKey('slider')), matching: find.byType(Focus)).first)
          .focusNode!
          .requestFocus();
      await tester.pump();
      value = 0.6;
      starts = changes = ends = 0;
      final step = (1 - 0.05) / (divisions ?? 100);
      // Shift is fine: a tenth of a step when free, one division when divided (a tenth would snap back).
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.pump();
      final moved = value - 0.6;
      expect(moved, greaterThan(0), reason: 'Shift+Right moved it');
      expect(moved, closeTo(divisions == null ? step / 10 : step, divisions == null ? 1e-9 : step / 2));
      expect((starts, ends), (1, 1));
      // Holding Right: one start, a change per repeat, one end on release.
      starts = changes = ends = 0;
      await tester.sendKeyDownEvent(LogicalKeyboardKey.arrowRight);
      for (var i = 0; i < 5; i++) {
        await tester.sendKeyRepeatEvent(LogicalKeyboardKey.arrowRight);
      }
      expect((starts, ends), (1, 0), reason: 'nothing ends while the key is held');
      await tester.sendKeyUpEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump();
      expect((starts, changes, ends), (1, 6, 1));
    });
  }

  testWidgets('the page is titled App settings, never just Settings (owner, 2026-12-08)', (tester) async {
    final s = _Saved();
    await _pump(tester, s, _phone);
    expect(find.text('App settings'), findsOneWidget);
    await _pump(tester, s, _desktop, initial: SettingsSection.roll);
    expect(find.text('App settings · Piano roll'), findsOneWidget);
  });

  for (final (name, size) in [('phone', _phone), ('desktop', _desktop)]) {
    for (final section in SettingsSection.values.where((s) => s.available)) {
      testWidgets('$name: ${section.title} has every target at least 48 dp and no cut-off text', (tester) async {
        final handle = tester.ensureSemantics();
        await _pump(tester, Settings(), size, initial: section);
        expect(_cut(tester), isEmpty, reason: 'the list');
        await _open(tester, section, size);
        expect(tester.takeException(), isNull);
        expect(_cut(tester), isEmpty);
        final controls = _smallControls(tester);
        // ignore: avoid_print
        print('fit ${section.name} $name controls=${controls.length} $controls');
        expect(controls, isEmpty);
        final small = await _small(tester, section);
        // ignore: avoid_print
        print('fit ${section.name} $name small=${small.length} $small');
        expect(small, isEmpty);
        handle.dispose();
      });
    }
  }
}
