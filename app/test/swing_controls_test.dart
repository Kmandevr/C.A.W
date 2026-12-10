// The Swing controls at 360x800 (lib/ui/swing_control.dart): the song's slider in Tempo and timing (a drag is one
// undo step, the grid a step of its own), and the part sheet the track, clip and piano-roll menus open, with its
// "Match" reset giving the part back to what it follows.
import 'dart:convert';

import 'package:caw/model/app_state.dart';
import 'package:caw/model/project.dart';
import 'package:caw/model/settings.dart';
import 'package:caw/model/swing.dart';
import 'package:caw/ui/frame/tempo_panel.dart';
import 'package:caw/ui/swing_control.dart';
import 'package:flutter/gestures.dart' show kDoubleTapTimeout;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

ProjectDoc _song() => ProjectDoc(id: 'p', name: 'Song', bpm: 120, modules: [], layers: [
      LayerDoc(id: 'hats', name: 'Hats', color: 3),
    ]);

void main() {
  testWidgets('the song\'s swing field (in Tempo and timing) sets the swing; a drag is one undo step', (tester) async {
    final s = AppState(settings: Settings());
    s.project = _song();
    s.starting = false; // as after a project opens
    s.history.reset(jsonEncode(s.project.toJson()));
    await tester.binding.setSurfaceSize(const Size(360, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: SingleChildScrollView(
        child: ListenableBuilder(listenable: s, builder: (_, _) => TempoPanel(state: s))))));
    final field = find.descendant(of: find.byKey(const ValueKey('project-swing')), matching: find.byKey(const ValueKey('tempo-swing')));
    expect(field, findsOneWidget);
    expect(tester.getSize(field).width, greaterThan(150));  // room to drag on a phone
    expect(find.descendant(of: field, matching: find.text('Straight')), findsOneWidget);
    // A drag across: many moves, one step.
    final g = await tester.startGesture(tester.getCenter(field));
    for (var i = 1; i <= 10; i++) {
      await g.moveBy(const Offset(14, 0));
      await tester.pump();
    }
    await g.up();
    await tester.pumpAndSettle();
    final amount = s.project.swing.amount;
    expect(amount, inInclusiveRange(40, 80));
    expect(find.descendant(of: field, matching: find.text('$amount %')), findsOneWidget);
    // The grid: 1/8.
    await tester.tap(find.byKey(const ValueKey('tempo-swing-grid')));
    await tester.pump(kDoubleTapTimeout + const Duration(milliseconds: 20));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(CheckedPopupMenuItem<int>, '1/8'));
    await tester.pumpAndSettle();
    expect(s.project.swing, Swing(amount: amount, grid: 8));
    await tester.pump(const Duration(seconds: 10)); // the history settles
    expect(s.undo(), isTrue);  // the grid
    expect(s.project.swing, Swing(amount: amount));
    expect(s.undo(), isTrue);  // the whole drag
    expect(s.project.swing.on, isFalse);
    await tester.pump(const Duration(seconds: 10));
  });

  testWidgets('a track\'s swing sheet gives it its own swing and Match the song gives it back', (tester) async {
    final s = AppState(settings: Settings());
    s.project = _song()..swing = const Swing(amount: 60);
    await tester.binding.setSurfaceSize(const Size(360, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: Builder(builder: (context) => TextButton(
        onPressed: () => showSwingSheet(context, s, title: 'Swing · Hats',
            read: (p) => p.layers.single.swing, inherited: (p) => p.swing, write: (p, v) => p.layers.single.swing = v),
        child: const Text('open'))))));
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    // It follows the song, and says so.
    expect(find.text('Follows the song: 60 % 1/16'), findsOneWidget);
    expect(tester.widget<Slider>(find.byKey(const ValueKey('swing-amount'))).value, 60);
    // Dragged to the far left: straight, its own ("off": a hi-hat over a swung song).
    final box = tester.getRect(find.byKey(const ValueKey('swing-amount')));
    await tester.dragFrom(box.center, Offset(-box.width, 0));
    await tester.pumpAndSettle();
    expect(s.project.layers.single.swing, Swing.straight);
    expect(find.text('Straight'), findsOneWidget);
    // Match the song: back to following.
    await tester.tap(find.byKey(const ValueKey('swing-follow')));
    await tester.pumpAndSettle();
    expect(s.project.layers.single.swing, isNull);
    expect(find.text('Follows the song: 60 % 1/16'), findsOneWidget);
    expect(tester.takeException(), isNull);  // nothing overflows at 360 wide
    await tester.pump(const Duration(seconds: 10));
  });
}
