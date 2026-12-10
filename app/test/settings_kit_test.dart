// Tests Settings on the control kit (owner, 2026-12-08): on a 360x800 phone and a 1280x800 desktop every section's
// page, every More fold open, has no tap target under 48 dp and no cut-off text; and each kind of row (switch, choice,
// value field, list) changes its saved setting through the shipped gestures (tap, sideways drag, tap to type,
// double-tap to reset).
import 'package:caw/model/settings.dart';
import 'package:caw/ui/kit/controls.dart';
import 'package:caw/ui/settings/settings_page.dart';
import 'package:caw/ui/settings/settings_registry.dart';
import 'package:caw/ui/theme.dart';
import 'package:flutter/material.dart';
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

/// Opens [section]'s page (a tap in the list on a phone; the initial pane on a desktop) with every More fold open.
Future<void> _open(WidgetTester tester, SettingsSection section, Size size) async {
  if (size.width < settingsTwoPaneWidth) {
    final tile = find.byKey(ValueKey('section-${section.name}'));
    await tester.scrollUntilVisible(tile, 100, scrollable: find.byType(Scrollable).first);
    await tester.tap(tile);
    await tester.pumpAndSettle();
  }
  for (final card in section.cards) {
    final more = find.byKey(ValueKey('more-${card.name}'));
    if (more.evaluate().isEmpty) continue;
    await tester.ensureVisible(more.first);
    await tester.pumpAndSettle();
    await tester.tap(more.first);
    await tester.pumpAndSettle();
  }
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

Finder _in(String key, Finder f) => find.descendant(of: find.byKey(ValueKey(key)), matching: f);

void main() {
  for (final (name, size) in [('phone', _phone), ('desktop', _desktop)]) {
    testWidgets('$name: a switch row, segments, a value field and a choice field change and save their settings',
        (tester) async {
      final s = _Saved();
      await _pump(tester, s, size, initial: SettingsSection.editing);
      await _open(tester, SettingsSection.editing, size);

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

      // Segments: a tap on one.
      final select = _in('choice-editing.tool', find.text('Select'));
      await tester.ensureVisible(select);
      await tester.pumpAndSettle();
      await tester.tap(select);
      await tester.pumpAndSettle();
      expect(s.rollTool, StartTool.select);
      expect(s.last('roll_tool'), 'select');

      // A choice field (the grid): a sideways drag steps through the choices, applied once, when the finger lifts.
      final grid = find.byKey(const ValueKey('dropdown-editing.grid'));
      await tester.ensureVisible(grid);
      await tester.pumpAndSettle();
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
      // A tap opens the list; a pick applies it.
      await tester.tap(grid);
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(CheckedPopupMenuItem<int>, '1/${Settings.rollGrids.first}'));
      await tester.pumpAndSettle();
      expect(s.last('roll_grid'), Settings.rollGrids.first);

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

    testWidgets('$name: the Fixed velocity opens inside the velocity curve row, and its field saves', (tester) async {
      final s = _Saved();
      await _pump(tester, s, size, initial: SettingsSection.sound);
      await _open(tester, SettingsSection.sound, size);
      final fixed = find.byKey(const ValueKey('slider-midi.fixedVelocity'));
      expect(fixed, findsNothing);
      final chip = _in('choice-midi.velocity', find.text('Fixed'));
      await tester.ensureVisible(chip);
      await tester.pumpAndSettle();
      await tester.tap(chip);
      await tester.pumpAndSettle();
      expect(s.last('velocity_curve'), 'fixed');
      expect(find.descendant(of: find.byKey(const ValueKey('setting-midi.velocity')), matching: fixed), findsOneWidget);
      await tester.ensureVisible(fixed);
      await tester.pumpAndSettle();
      await tester.drag(fixed, const Offset(-80, 0));
      await tester.pumpAndSettle();
      expect(s.midiFixedVelocity, lessThan(0.8));
      expect(s.last('midi_fixed_velocity'), s.midiFixedVelocity);
    });
  }

  testWidgets('the page is titled App settings, never just Settings (owner, 2026-12-08)', (tester) async {
    final s = _Saved();
    await _pump(tester, s, _phone);
    expect(find.text('App settings'), findsOneWidget);
    await _pump(tester, s, _desktop, initial: SettingsSection.editing);
    expect(find.text('App settings · Editing'), findsOneWidget);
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
