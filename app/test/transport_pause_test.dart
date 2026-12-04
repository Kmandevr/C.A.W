// Tests play, pause and stop on the real engine (needs CAW_LIB; owner, 2026-12-04): a pause freezes the engine and
// resumes the same sample, a stop keeps the cursor where it stopped (⏮ goes back to the start), and Space and
// Shift+Space do the same.
import 'dart:io';

import 'package:caw/actions/actions.dart';
import 'package:caw/engine/engine.dart';
import 'package:caw/model/app_state.dart';
import 'package:caw/ui/key_router.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final lib = Platform.environment['CAW_LIB'];
  final skip = lib == null || lib.isEmpty;

  AppState app() {
    final s = AppState();
    s.engine = Engine.create();
    s.project = s.demoProject();
    s.ready = true;
    s.starting = false;
    s.useAudioDevice = false;
    return s;
  }

  // What AppState sends the engine, sent here at once instead of after its short debounce.
  Future<void> send(AppState s) async => s.info = await s.engine!.setProject(s.project.toEngineJson());

  /// Samples per sixteenth step in the engine's loop now.
  double stepLen(AppState s) {
    final m = s.engine!.meters();
    return m.loopLength / s.project.engineLoopSteps;
  }

  test('a pause freezes and resumes the same sample; a stop keeps the cursor where it stopped', () async {
    final s = app();
    addTearDown(s.dispose);
    await send(s);
    final e = s.engine!;
    s.togglePlay();
    e.pullForTest(24000);
    s.togglePlay(); // pause
    expect(s.transportOn, isFalse);
    expect(s.paused, isTrue);
    final paused = s.pausedStep!;
    expect(paused * stepLen(s), closeTo(24000, 512));
    e.pullForTest(48000); // the ~2 ms fade, then frozen
    expect(e.meters().playing, isFalse);
    expect(e.paused, isTrue);
    final frozen = e.meters().position;
    expect(frozen, greaterThan(paused * stepLen(s)), reason: 'it froze a short fade after the press');
    s.pollForTest(); // the app takes the cursor from where the engine froze
    expect(s.pausedStep! * stepLen(s), closeTo(frozen, 1));
    e.pullForTest(4800);
    expect(e.meters().position, frozen, reason: 'frozen: the position holds');
    expect(s.playheadStep * stepLen(s), closeTo(frozen, 1), reason: 'the cursor stays');

    s.togglePlay(); // resume: the frozen sample
    expect(s.paused, isFalse);
    expect(s.pausedStep, isNull);
    e.pullForTest(512);
    expect(e.paused, isFalse);
    expect(e.meters().position, frozen + 512);

    final before = e.meters().position;
    s.stopPlayback();
    expect(s.paused, isFalse);
    expect(s.pausedStep! * stepLen(s), closeTo(before, 1), reason: 'stopped where it was');
    e.pullForTest(48000);
    expect(e.meters().playing, isFalse);
    expect(e.meters().position, before, reason: 'the engine stopped there too, at once');
    s.pollForTest();
    expect(s.pausedStep! * stepLen(s), closeTo(before, 1), reason: 'the engine\'s own stop position');
    expect(s.playheadStep * stepLen(s), closeTo(before, 1));
    s.togglePlay();
    e.pullForTest(512);
    expect(e.meters().position, closeTo(before + 512, 1), reason: 'after a stop, play starts where it stopped');
    s.stopPlayback();
    s.backToStart();
    expect(s.pausedStep ?? 0, 0, reason: '⏮ is the way back to the start');
    s.togglePlay();
    e.pullForTest(512);
    expect(e.meters().position, 512);
  }, skip: skip);

  test('a quick second press pauses even before the engine has started', () async {
    final s = app();
    addTearDown(s.dispose);
    await send(s);
    s.togglePlay();
    s.togglePlay(); // no audio block in between
    expect(s.transportOn, isFalse);
    expect(s.paused, isTrue);
    expect(s.pausedStep, isNotNull);
    s.engine!.pullForTest(4800);
    expect(s.engine!.meters().playing, isFalse);
    s.togglePlay(); // resumes (from the frozen sample, or from the step had the engine not taken the pause)
    s.engine!.pullForTest(4800);
    expect(s.engine!.meters().playing, isTrue);
    s.stopPlayback(); // likewise for a stop right after a play
    s.engine!.pullForTest(4800);
    expect(s.engine!.meters().playing, isFalse);
    expect(s.paused, isFalse);
  }, skip: skip);

  test('a stop while paused keeps the cursor; a seek while paused plays from the new step', () async {
    final s = app();
    addTearDown(s.dispose);
    await send(s);
    final e = s.engine!;
    s.togglePlay();
    e.pullForTest(24000);
    s.togglePlay();
    e.pullForTest(4800);
    final at = s.pausedStep!;
    s.stopPlayback();
    e.pullForTest(4800);
    expect(e.paused, isFalse);
    expect(s.paused, isFalse);
    expect(s.pausedStep, at, reason: 'stopping a pause keeps where it was');
    s.togglePlay();
    e.pullForTest(4800);
    s.togglePlay();
    e.pullForTest(4800);
    s.seekTo(8);
    expect(s.paused, isTrue);
    s.togglePlay();
    e.pullForTest(512);
    expect(e.meters().position, closeTo(8 * stepLen(s) + 512, 1));
  }, skip: skip);

  test('a tempo change while paused resumes on the same beat', () async {
    final s = app();
    addTearDown(s.dispose);
    await send(s);
    final e = s.engine!;
    s.togglePlay();
    e.pullForTest(30000);
    s.togglePlay();
    final paused = s.pausedStep!;
    e.pullForTest(4800);
    s.project.bpm = s.project.bpm / 2;
    await send(s);
    s.togglePlay();
    e.pullForTest(64);
    // The freeze lands after the pause's ~2 ms fade (128 frames), then 64 frames play: the same beat within those,
    // where keeping the sample would be at about half the step.
    expect(e.meters().position / stepLen(s), closeTo(paused, 0.05));
  }, skip: skip);

  testWidgets('Space plays and pauses, Shift+Space stops', (tester) async {
    final s = app();
    await tester.runAsync(() => send(s));
    await tester.pumpWidget(MaterialApp(home: KeyRouter(state: s, screenArea: Area.arranger, onView: (_) {},
      child: const Scaffold(body: Focus(autofocus: true, child: SizedBox.expand())))));
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    expect(s.transportOn, isTrue);
    s.engine!.pullForTest(4096);
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    expect(s.paused, isTrue);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    expect(s.paused, isFalse);
    expect(s.pausedStep, isNotNull, reason: 'a stop keeps the cursor');
    expect(s.transportOn, isFalse);
    s.dispose(); // its meter poller stops before the test's timers are checked
    await tester.pump(const Duration(milliseconds: 100));
  }, skip: skip);
}
