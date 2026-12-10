// "Tempo and timing" and the kit transport (lib/ui/frame/tempo_panel.dart, frame_widgets.dart) at 360x800 and
// 1280x800: every control driven with its shipped gesture (drag, tap to type, double-tap reset, tap tempo), the song
// changing and each gesture one undo step; the other tempo entry points opening the same panel; the phone
// transport's 48 dp targets, Stop going back to the start and Automate in Record's menu; and goldens.
import 'dart:convert';

import 'package:caw/model/app_state.dart';
import 'package:caw/model/automation_writer.dart';
import 'package:caw/model/live_midi.dart';
import 'package:caw/model/project.dart';
import 'package:caw/model/settings.dart';
import 'package:caw/model/tempo_map.dart';
import 'package:caw/ui/arrange/tempo_lane.dart';
import 'package:caw/ui/arranger_screen/project_settings.dart';
import 'package:caw/ui/frame/frame_widgets.dart';
import 'package:caw/ui/frame/tempo_panel.dart';
import 'package:caw/ui/kit/controls.dart';
import 'package:flutter/gestures.dart' show kDoubleTapTimeout;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'golden_util.dart';

const _phone = Size(360, 800), _desktop = Size(1280, 800);

AppState _state() {
  final s = AppState(settings: Settings()..newProjectBpm = 140);
  s.project = ProjectDoc(id: 'p', name: 'Song', bpm: 120, modules: [], layers: [LayerDoc(id: 'a', name: 'Keys', color: 3)]);
  s.starting = false; // as after a project opens
  s.history.reset(jsonEncode(s.project.toJson()));
  return s;
}

/// A screen with the transport at the bottom and the tempo chip at the top, as the phone's frame has them; wide, the
/// transport carries the BPM field and the signature as a phone's landscape and the desktop do.
Widget _screen(AppState s, {required bool wide, LiveMidi? midi, AutomationWriter? writer}) => Scaffold(
      backgroundColor: Colors.transparent,
      body: ListenableBuilder(
        listenable: s,
        builder: (context, _) => Column(children: [
          SizedBox(height: 48, child: Row(children: [
            const SizedBox(width: 12),
            const Expanded(child: Text('Song', style: TextStyle(fontWeight: FontWeight.w700))),
            if (!wide) TempoChip(state: s),
          ])),
          const Spacer(),
          BottomTransport(state: s, midi: midi, automation: writer, extras: [if (wide) TransportTempo(state: s)]),
        ]),
      ),
    );

Future<void> _pump(WidgetTester tester, AppState s, Size size, {LiveMidi? midi, AutomationWriter? writer}) =>
    pumpGolden(tester, _screen(s, wide: size.width >= 600, midi: midi, writer: writer), size);

/// Opens the panel from the transport's tempo readout: the chip on a phone, the signature on a wide screen.
Future<void> _open(WidgetTester tester, Size size) async {
  await tester.tap(find.byKey(ValueKey(size.width >= 600 ? 'transport-signature' : 'transport-tempo')));
  await tester.pumpAndSettle();
  expect(find.byKey(const ValueKey('tempo-panel')), findsOneWidget);
}

/// Settles the history's burst, so the next edit is a step of its own.
Future<void> _settle(WidgetTester tester) => tester.pump(const Duration(seconds: 3));

Finder _in(String key) => find.descendant(of: find.byKey(const ValueKey('tempo-panel')), matching: find.byKey(ValueKey(key)));

Future<void> _tapToType(WidgetTester tester, Finder field, String text) async {
  await tester.tap(field);
  await tester.pump(kDoubleTapTimeout + const Duration(milliseconds: 20));
  await tester.pumpAndSettle();
  await tester.enterText(find.byType(TextField), text);
  await tester.testTextInput.receiveAction(TextInputAction.done);
  await tester.pumpAndSettle();
}

Future<void> _doubleTap(WidgetTester tester, Finder field) async {
  await tester.tap(field);
  await tester.pump(const Duration(milliseconds: 60));
  await tester.tap(field);
  await tester.pumpAndSettle();
}

Future<void> _drag(WidgetTester tester, Finder field, double dx) async {
  final g = await tester.startGesture(tester.getCenter(field));
  for (var i = 0; i < 8; i++) {
    await g.moveBy(Offset(dx / 8, 0));
    await tester.pump();
  }
  await g.up();
  await tester.pumpAndSettle();
}

void main() {
  for (final (name, size) in [('phone', _phone), ('desktop', _desktop)]) {
    group('$name at ${size.width.toInt()}x${size.height.toInt()}', () {
      testWidgets('BPM: a drag, a typed value and a double-tap reset, each one undo step', (tester) async {
        final s = _state();
        await _pump(tester, s, size);
        await _open(tester, size);
        final bpm = _in('tempo-bpm');
        await _drag(tester, bpm, 48); // 0.25 BPM a pixel past the drag slop, in whole BPM
        final dragged = s.project.bpm;
        expect(dragged, allOf(greaterThan(125), lessThanOrEqualTo(132)));
        expect(dragged, dragged.roundToDouble());
        await _settle(tester);
        await _tapToType(tester, bpm, '97.5');
        expect(s.project.bpm, 97.5);
        await _settle(tester);
        await _doubleTap(tester, bpm);
        expect(s.project.bpm, 140, reason: 'back to the new-project tempo in Settings');
        await _settle(tester);
        expect(s.undo(), isTrue);
        expect(s.project.bpm, 97.5);
        expect(s.undo(), isTrue);
        expect(s.project.bpm, dragged);
        expect(s.undo(), isTrue);
        expect(s.project.bpm, 120, reason: 'the whole drag was one step');
        await _settle(tester);
      });

      testWidgets('tap tempo: a series of taps sets the tempo as one undo step; T taps too', (tester) async {
        final s = _state();
        var clock = DateTime(2026);
        s.tapClock = () => clock;
        await _pump(tester, s, size);
        await _open(tester, size);
        expect(find.text('tap 4 times'), findsOneWidget);
        for (var i = 0; i < 4; i++) {
          if (i > 0) clock = clock.add(const Duration(milliseconds: 400));
          await tester.tap(_in('tempo-tap'));
          await tester.pump(const Duration(milliseconds: 100));
        }
        expect(s.project.bpm, 150);
        expect(find.text('4 taps'), findsOneWidget);
        await tester.pump(const Duration(seconds: 3)); // the series ends
        expect(find.text('tap 4 times'), findsOneWidget);
        expect(s.undo(), isTrue);
        expect(s.project.bpm, 120, reason: 'four taps, one step');
        // T on a keyboard, with the panel open (it is outside the key router): 0.6 s apart is 100 BPM.
        clock = clock.add(const Duration(seconds: 5));
        await tester.sendKeyEvent(LogicalKeyboardKey.keyT);
        clock = clock.add(const Duration(milliseconds: 600));
        await tester.sendKeyEvent(LogicalKeyboardKey.keyT);
        await tester.pump();
        expect(s.project.bpm, 100);
        await _settle(tester);
      });

      testWidgets('time signature: beats dragged, the note picked from its list, a double-tap back to 4/4',
          (tester) async {
        final s = _state();
        await _pump(tester, s, size);
        await _open(tester, size);
        await _drag(tester, _in('tempo-sig-num'), kitChoicePixels * 3 + 10);
        expect((s.project.timeSignatures.single.num, s.project.timeSignatures.single.den), (7, 4));
        await _settle(tester);
        await tester.tap(_in('tempo-sig-den'));
        await tester.pump(kDoubleTapTimeout + const Duration(milliseconds: 20));
        await tester.pumpAndSettle();
        await tester.tap(find.widgetWithText(CheckedPopupMenuItem<int>, '8'));
        await tester.pumpAndSettle();
        expect(s.project.timeSignatures.single.den, 8);
        expect(find.text('Now 120.0 BPM'), findsOneWidget);
        await _settle(tester);
        await _doubleTap(tester, _in('tempo-sig-num'));
        expect(s.project.timeSignatures.single.num, 4);
        await _settle(tester);
        expect(s.undo(), isTrue);
        expect(s.project.timeSignatures.single.num, 7);
        expect(s.undo(), isTrue);
        expect(s.project.timeSignatures.single.den, 4);
        expect(s.undo(), isTrue);
        expect(s.project.timeSignatures.single.num, 4, reason: 'the drag was one step');
        await _settle(tester);
      });

      testWidgets('swing: the slider is in the panel, a drag one undo step', (tester) async {
        final s = _state();
        await _pump(tester, s, size);
        await _open(tester, size);
        final slider = find.descendant(of: _in('project-swing'), matching: find.byType(Slider));
        await tester.ensureVisible(slider);
        await tester.pumpAndSettle();
        final box = tester.getRect(slider);
        final g = await tester.startGesture(Offset(box.left + 24, box.center.dy));
        for (var i = 0; i < 6; i++) {
          await g.moveBy(Offset(box.width * 0.08, 0));
          await tester.pump();
        }
        await g.up();
        await tester.pumpAndSettle();
        expect(s.project.swing.on, isTrue);
        await _settle(tester);
        expect(s.undo(), isTrue);
        expect(s.project.swing.on, isFalse);
        await _settle(tester);
      });

      testWidgets('with a tempo map the panel sets the change at the playhead and the signature from its bar',
          (tester) async {
        final s = _state();
        s.project
          ..tempoMap = const [TempoPoint(0, 120), TempoPoint(8, 90)]
          ..timeSignatures = const [TimeSignature(0, 0, 4, 4), TimeSignature(2, 0, 3, 4)];
        s.seekTo(40); // beat 10: after the change to 90, in the 3/4 from bar 3
        await _pump(tester, s, size);
        await _open(tester, size);
        expect(find.text('BPM here'), findsOneWidget);
        expect(find.text('TIME SIGNATURE FROM BAR 3'), findsOneWidget);
        await _tapToType(tester, _in('tempo-bpm'), '100');
        expect(s.project.tempoMap.map((t) => t.bpm), [120, 100]);
        await _settle(tester);
        await _drag(tester, _in('tempo-sig-num'), kitChoicePixels * 2 + 10);
        expect(s.project.timeSignatures.map((t) => '${t.num}/${t.den}'), ['4/4', '5/4'], reason: 'bar 3\'s, not bar 1\'s');
        await _settle(tester);
      });
    });
  }

  testWidgets('wide: the transport\'s BPM field drags, types and resets, each one undo step', (tester) async {
    final s = _state();
    await _pump(tester, s, _desktop);
    final bpm = find.byKey(const ValueKey('transport-bpm'));
    expect(tester.getSize(bpm).height, greaterThanOrEqualTo(kitTarget));
    await _drag(tester, bpm, -48);
    final dragged = s.project.bpm;
    expect(dragged, allOf(greaterThanOrEqualTo(108), lessThan(115)));
    await _settle(tester);
    await _tapToType(tester, bpm, '128');
    expect(s.project.bpm, 128);
    await _settle(tester);
    await _doubleTap(tester, bpm);
    expect(s.project.bpm, 140);
    await _settle(tester);
    for (final v in [128.0, dragged, 120.0]) {
      expect(s.undo(), isTrue);
      expect(s.project.bpm, v);
    }
    await _settle(tester);
  });

  testWidgets('phone: every transport target is 48 dp, nothing overflows at 360, and ⏮ is on Stop', (tester) async {
    final s = _state();
    final midi = LiveMidi(s, null), w = AutomationWriter(s, pointers: false);
    addTearDown(midi.dispose);
    addTearDown(w.dispose);
    await _pump(tester, s, _phone, midi: midi, writer: w);
    expect(tester.takeException(), isNull);
    for (final key in ['transport-undo', 'transport-redo', 'transport-keys', 'transport-stop', 'transport-play',
        'transport-record', 'transport-tempo']) {
      final size = tester.getSize(find.byKey(ValueKey(key)));
      expect(size.width, greaterThanOrEqualTo(kitTarget), reason: key);
      expect(size.height, greaterThanOrEqualTo(kitTarget), reason: key);
    }
    expect(find.byKey(const ValueKey('transport-start')), findsNothing, reason: 'Stop does it on a phone');
    expect(find.byKey(const ValueKey('transport-automate')), findsNothing, reason: 'in Record\'s menu on a phone');
    // Stopped, Stop goes back to the loop start; a double tap on to the project start.
    s.project
      ..loopRange = true
      ..loopStartSteps = 16
      ..loopEndSteps = 64;
    s.seekTo(40);
    await tester.tap(find.byKey(const ValueKey('transport-stop')));
    await tester.pump(const Duration(milliseconds: 50));
    expect(s.playheadStep, 16);
    await tester.tap(find.byKey(const ValueKey('transport-stop')));
    await tester.pump(const Duration(milliseconds: 500));
    expect(s.playheadStep, 0);
    // Record's long-press offers Automate in each mode.
    await tester.longPress(find.byKey(const ValueKey('transport-record')));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('Automate: Latch'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Automate: Latch'));
    await tester.pumpAndSettle();
    expect((w.armed, w.mode), (true, AutomationMode.latch));
  });

  testWidgets('wide: ⏮ and Automate are back in the bar, every target 48 dp', (tester) async {
    final s = _state();
    final midi = LiveMidi(s, null), w = AutomationWriter(s, pointers: false);
    addTearDown(midi.dispose);
    addTearDown(w.dispose);
    await _pump(tester, s, _desktop, midi: midi, writer: w);
    for (final key in ['transport-undo', 'transport-redo', 'transport-start', 'transport-stop', 'transport-play',
        'transport-record', 'transport-automate', 'transport-keys', 'transport-signature']) {
      final size = tester.getSize(find.byKey(ValueKey(key)));
      expect(size.width, greaterThanOrEqualTo(kitTarget), reason: key);
      expect(size.height, greaterThanOrEqualTo(kitTarget), reason: key);
    }
  });

  testWidgets('Arrange\'s project settings and the tempo lane\'s name open the same panel', (tester) async {
    final s = _state();
    await pumpGolden(tester, Scaffold(body: ListenableBuilder(listenable: s, builder: (_, _) => Column(children: [
      SizedBox(height: 32, width: 120, child: TempoLaneHeader(state: s)),
      Expanded(child: SingleChildScrollView(child: ProjectSettingsSheet(state: s))),
    ]))), _phone);
    expect(find.text('120 BPM · 4/4 · straight'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('project-tempo')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('tempo-panel')), findsOneWidget);
    await tester.tapAt(const Offset(180, 20)); // outside the sheet
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('tempo-panel')), findsNothing);
    await tester.tap(find.byKey(const ValueKey('tempo-lane-header')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('tempo-panel')), findsOneWidget);
  });

  group('goldens', () {
    testWidgets('transport, phone', (tester) async {
      final s = _state();
      final midi = LiveMidi(s, null), w = AutomationWriter(s, pointers: false);
      addTearDown(midi.dispose);
      addTearDown(w.dispose);
      await _pump(tester, s, _phone, midi: midi, writer: w);
      await expectLater(goldenScreen, matchesGoldenFile('goldens/kit_transport_phone.png'));
    });

    testWidgets('transport, desktop', (tester) async {
      final s = _state();
      final midi = LiveMidi(s, null), w = AutomationWriter(s, pointers: false);
      addTearDown(midi.dispose);
      addTearDown(w.dispose);
      await _pump(tester, s, _desktop, midi: midi, writer: w);
      await expectLater(goldenScreen, matchesGoldenFile('goldens/kit_transport_desktop.png'));
    });

    for (final (name, size) in [('phone', _phone), ('desktop', _desktop)]) {
      testWidgets('tempo panel, $name', (tester) async {
        final s = _state();
        await _pump(tester, s, size);
        await _open(tester, size);
        await expectLater(goldenScreen, matchesGoldenFile('goldens/kit_tempo_panel_$name.png'));
      });
    }

    testWidgets('tempo panel with a tempo map and a signature change, phone', (tester) async {
      final s = _state();
      s.project
        ..tempoMap = const [TempoPoint(0, 120), TempoPoint(8, 90)]
        ..timeSignatures = const [TimeSignature(0, 0, 4, 4), TimeSignature(2, 0, 6, 8)];
      s.seekTo(40);
      await _pump(tester, s, _phone);
      await _open(tester, _phone);
      await expectLater(goldenScreen, matchesGoldenFile('goldens/kit_tempo_panel_map_phone.png'));
    });
  });
}
