// The startup screen: steps tick off as loading reports them, one at a time and never ahead of it, the reveal on its own
// clock, the idle wave while loading outlasts it, it leaves when loading is done, a still logo without motion, no
// overflow at 360 dp or on a desktop window, and its goldens at phone and desktop sizes mid-reveal.
import 'dart:io';

import 'package:caw/model/app_state.dart';
import 'package:caw/model/settings.dart';
import 'package:caw/model/storage.dart';
import 'package:caw/model/startup_progress.dart';
import 'package:caw/ui/glass.dart';
import 'package:caw/ui/motion.dart';
import 'package:caw/ui/startup_screen.dart';
import 'package:caw/ui/theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'golden_util.dart';

Future<void> _pump(WidgetTester tester, Widget child, Size size) async {
  await loadAppFonts(tester);
  imageCache
    ..clear()
    ..clearLiveImages();
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(MaterialApp(
    debugShowCheckedModeBanner: false,
    theme: Neon.theme(),
    builder: (context, c) => RepaintBoundary(key: goldenKey, child: GlassBackdrop(child: c ?? const SizedBox.shrink())),
    home: child,
  ));
}

StartupScreen _screen(StartupProgress p) => StartupScreen(progress: p, version: '0.9.0-beta.1');

/// The reveal's clock starts once the first frames are on screen: the frame after the first, then its first tick.
Future<void> _startReveal(WidgetTester tester) async {
  await tester.pump();
  await tester.pump();
}

/// [d] of frames at 60 Hz, as a device draws them (the step list's pace restarts on a frame).
Future<void> _frames(WidgetTester tester, Duration d) async {
  const frame = Duration(microseconds: 16667);
  for (var t = Duration.zero; t < d; t += frame) {
    await tester.pump(frame);
  }
}

WaveformRevealPainter _revealPainter(WidgetTester tester) =>
    tester.widget<CustomPaint>(_painter).painter! as WaveformRevealPainter;

Finder get _painter => find.byWidgetPredicate((w) => w is CustomPaint && w.painter is WaveformRevealPainter);

void main() {
  tearDown(() {
    Motion.setting = MotionLevel.full;
    Motion.minimalProfile = false;
  });

  testWidgets('the steps appear as they begin and tick off as they end', (tester) async {
    final p = StartupProgress();
    addTearDown(p.dispose);
    await _pump(tester, _screen(p), const Size(390, 844));
    expect(find.text('v0.9.0-beta.1'), findsOneWidget);
    expect(find.text('Starting audio engine'), findsNothing);

    p.begin(StartupStep.engine);
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('Starting audio engine'), findsOneWidget);
    expect(find.byIcon(Icons.check_rounded), findsNothing);

    // Loading reports four changes at once; the list shows them one after another, a pace apart.
    p.finish(StartupStep.engine);
    p.finish(StartupStep.projects);
    p.begin(StartupStep.components);
    await tester.pump();
    expect(find.byIcon(Icons.check_rounded), findsNothing);
    await _frames(tester, stepPace + const Duration(milliseconds: 40));
    expect(find.byIcon(Icons.check_rounded), findsOneWidget); // the engine's tick
    expect(find.text('Reading saved projects'), findsNothing);
    await _frames(tester, stepPace * 4);
    expect(find.byIcon(Icons.check_rounded), findsNWidgets(2));
    expect(find.text('Loading C++ components'), findsOneWidget);

    p.finish(StartupStep.components, ok: false); // no compiler on this device
    p.begin(StartupStep.project, project: 'Mid tempo');
    await _frames(tester, stepPace * 3);
    expect(find.byIcon(Icons.close_rounded), findsOneWidget);
    expect(find.byIcon(Icons.check_rounded), findsNWidgets(2));
    expect(find.text('Opening Mid tempo'), findsOneWidget);

    p.finish(StartupStep.project);
    await tester.pumpAndSettle();
    expect(find.byIcon(Icons.check_rounded), findsNWidgets(3));
  });

  testWidgets('the reveal runs on a Ticker and ends by itself', (tester) async {
    final p = StartupProgress();
    addTearDown(p.dispose);
    await _pump(tester, _screen(p), const Size(390, 844));
    expect(_painter, findsOneWidget);
    expect(_revealPainter(tester).reveal.value, 0);
    await _startReveal(tester);
    // The logo decodes for real (off the fake clock): wait for it here, or a slow runner finishes it after the last
    // pump and its arrival schedules a frame the check below reads as the reveal not ending (Main's CI, 2026-12-10).
    await tester.runAsync(() => precacheImage(const AssetImage('assets/logo/caw_mark.png'), tester.element(_painter)));
    await tester.pump(const Duration(milliseconds: 600));
    expect(tester.binding.hasScheduledFrame, isTrue); // still revealing, frame by frame
    await tester.pump(revealDuration);
    await tester.pump();
    // Done, and nothing waiting on loading: no Ticker asks for frames. A running Ticker registers a frame callback
    // (a transient callback) every frame; real work off the fake clock (an image decode, an asset read) can still
    // schedule one plain frame at any time on a slow runner, so `hasScheduledFrame` failed Main's CI three times on
    // 2026-12-10 however long the test waited, while no Ticker ran. Counting the Tickers' callbacks tests the claim.
    expect(tester.binding.transientCallbackCount, 0);
  });

  testWidgets('the reveal keeps its own clock whatever loading reports', (tester) async {
    final p = StartupProgress();
    addTearDown(p.dispose);
    await _pump(tester, _screen(p), const Size(390, 844));
    await _startReveal(tester);
    await _frames(tester, const Duration(milliseconds: 1000));
    final before = _revealPainter(tester).reveal.value;
    for (final step in StartupStep.values) {
      p
        ..begin(step)
        ..finish(step);
    }
    await tester.pump(const Duration(milliseconds: 17));
    final after = _revealPainter(tester).reveal.value;
    expect(after - before, closeTo(17 / revealDuration.inMilliseconds, 0.002)); // one frame on, no jump
    expect(before, closeTo(1000 / revealDuration.inMilliseconds, 0.01));
  });

  testWidgets('a launch slower than the reveal idles the wave behind the crow until loading is done', (tester) async {
    final p = StartupProgress()..begin(StartupStep.engine);
    addTearDown(p.dispose);
    Widget screen(bool waiting) => StartupScreen(progress: p, version: '1', waiting: waiting);
    await _pump(tester, screen(true), const Size(390, 844));
    await _startReveal(tester);
    await tester.pump(revealDuration + const Duration(milliseconds: 17)); // the reveal's last frame
    await tester.pump();
    Finder idle() => find.byWidgetPredicate((w) => w is CustomPaint && w.painter is IdleWavePainter);
    expect(idle(), findsOneWidget);
    await tester.pump(const Duration(seconds: 2));
    expect(tester.binding.hasScheduledFrame, isTrue); // breathing, never frozen
    final painter = tester.widget<CustomPaint>(idle()).painter! as IdleWavePainter;
    expect(painter.fadeIn.value, 1);
    await tester.pumpWidget(const SizedBox()); // the gate removes it once loading is done: no timer outlives it
  });

  testWidgets('motion leaving Full before the reveal starts, or while the wave idles, stops them for good',
      (tester) async {
    final p = StartupProgress()..begin(StartupStep.engine);
    addTearDown(p.dispose);
    // The system's reduce-motion switch, which the screen hears through MediaQuery (Motion.of).
    final reduce = ValueNotifier(false);
    addTearDown(reduce.dispose);
    Widget screen() => ValueListenableBuilder<bool>(
        valueListenable: reduce,
        builder: (context, r, _) => MediaQuery(
            data: MediaQuery.of(context).copyWith(disableAnimations: r),
            child: StartupScreen(progress: p, version: '1', waiting: true)));
    await _pump(tester, screen(), const Size(390, 844));
    reduce.value = true; // within the two frames before the reveal's clock starts
    await tester.pumpAndSettle();
    expect(_painter, findsNothing);
    expect(tester.binding.hasScheduledFrame, isFalse); // no reveal ticking unseen, no idle

    reduce.value = false; // back to Full: the logo stays, the wait breathes, the reveal never replays
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.byWidgetPredicate((w) => w is CustomPaint && w.painter is IdleWavePainter), findsOneWidget);
    final logo = tester.widget<FadeTransition>(
        find.ancestor(of: find.bySemanticsLabel('C.A.W.'), matching: find.byType(FadeTransition)).first);
    expect(logo.opacity.value, 1);

    reduce.value = true; // leaving Full stops the idle
    await tester.pumpAndSettle();
    expect(tester.binding.hasScheduledFrame, isFalse);
  });

  testWidgets('with reduced motion nothing idles while loading waits', (tester) async {
    Motion.setting = MotionLevel.reduced;
    final p = StartupProgress()..begin(StartupStep.engine);
    addTearDown(p.dispose);
    await _pump(tester, StartupScreen(progress: p, version: '1', waiting: true), const Size(390, 844));
    await tester.pumpAndSettle();
    expect(find.byWidgetPredicate((w) => w is CustomPaint && w.painter is IdleWavePainter), findsNothing);
  });

  testWidgets('by default the reveal plays to its end before the screen leaves', (tester) async {
    final s = AppState(settings: Settings());
    addTearDown(s.dispose);
    await _pump(tester, StartupGate(state: s, child: const Scaffold(body: Text('the app'))), const Size(390, 844));
    await _startReveal(tester);
    await tester.pump(const Duration(milliseconds: 200)); // mid-reveal

    s.ready = true;
    s.clipSelectionChanged(); // any notification
    await tester.pump();
    // Still in front and taking the touches until the reveal has ended.
    IgnorePointer gate() => tester.widget<IgnorePointer>(
        find.ancestor(of: find.byType(StartupScreen), matching: find.byType(IgnorePointer)).first);
    expect(gate().ignoring, isFalse);
    await tester.pump(revealDuration - const Duration(milliseconds: 300));
    expect(find.byType(StartupScreen), findsOneWidget);
    expect(gate().ignoring, isFalse);
    expect(find.text('the app'), findsNothing); // not built under the reveal: it takes no frame from it

    await tester.pump(const Duration(milliseconds: 117)); // the reveal ends, a frame past its length
    await tester.pump(); // its post-frame callback builds the app under the screen
    expect(gate().ignoring, isTrue);
    expect(find.text('the app'), findsOneWidget);
    expect(tester.widget<FadeTransition>(
        find.ancestor(of: find.byType(StartupScreen), matching: find.byType(FadeTransition)).first).opacity.value, 1);
    await tester.pump(); // the app's first frame is drawn: the fade starts on the next
    await tester.pump(startupFadeDuration ~/ 2);
    expect(find.byType(StartupScreen), findsOneWidget); // fading
    await tester.pump(startupFadeDuration ~/ 2 + const Duration(milliseconds: 20));
    expect(find.byType(StartupScreen), findsNothing);
    expect(find.text('the app'), findsOneWidget);
  });

  testWidgets('with the reveal over, the screen waits for the list to show loading\'s last steps', (tester) async {
    final s = AppState(settings: Settings());
    addTearDown(s.dispose);
    await _pump(tester, StartupGate(state: s, child: const Scaffold(body: Text('the app'))), const Size(390, 844));
    await _startReveal(tester);
    s.startup.begin(StartupStep.engine);
    await tester.pump(revealDuration + const Duration(milliseconds: 17));
    await tester.pump();
    // Loading ends in a burst after the reveal: the list shows it a (quicker) pace at a time before the screen goes.
    for (final step in StartupStep.values) {
      s.startup.finish(step);
    }
    s.ready = true;
    s.clipSelectionChanged();
    await tester.pump();
    expect(find.text('the app'), findsNothing);
    await _frames(tester, stepPace * 2); // 7 changes still to show, half a pace (and a frame) each after the reveal
    expect(find.text('the app'), findsNothing);
    await _frames(tester, stepPace * 3);
    expect(find.byIcon(Icons.check_rounded), findsNWidgets(4));
    expect(find.text('the app'), findsOneWidget);
    await _frames(tester, startupFadeDuration + const Duration(milliseconds: 40));
    expect(find.byType(StartupScreen), findsNothing);
  });

  testWidgets('with Full startup animation off the screen leaves the moment loading is done', (tester) async {
    final s = AppState(settings: Settings()..fullStartupAnimation = false);
    addTearDown(s.dispose);
    await _pump(tester, StartupGate(state: s, child: const Scaffold(body: Text('the app'))), const Size(390, 844));
    expect(find.byType(StartupScreen), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 200)); // mid-reveal

    s.ready = true;
    s.clipSelectionChanged();
    await tester.pump();
    // The app takes input at once; the screen fades out over it in the standard fade.
    expect(tester.widget<IgnorePointer>(
        find.ancestor(of: find.byType(StartupScreen), matching: find.byType(IgnorePointer)).first).ignoring, isTrue);
    await tester.pump(); // the fade starts after the app's first frame
    await tester.pump(startupFadeDuration + const Duration(milliseconds: 20));
    expect(find.byType(StartupScreen), findsNothing);
  });

  test('the full startup animation setting is saved', () {
    final j = (Settings()..fullStartupAnimation = false).toJson();
    expect((Settings()..fromJson(j)).fullStartupAnimation, isFalse);
    expect(Settings().fullStartupAnimation, isTrue);
  });

  testWidgets('with motion off the screen goes at once', (tester) async {
    final s = AppState(settings: Settings());
    addTearDown(s.dispose);
    Motion.setting = MotionLevel.off;
    await _pump(tester, StartupGate(state: s, child: const Scaffold(body: Text('the app'))), const Size(390, 844));
    s.ready = true;
    s.clipSelectionChanged();
    await tester.pump();
    expect(find.byType(StartupScreen), findsNothing);
  });

  test('launch never sticks behind the screen: a failing signal read before the engine still ends ready', () async {
    final s = AppState(settings: Settings())
      ..readPressure = (() => throw StateError('no signals'))
      ..createEngine = ((_) => throw StateError('no engine here'));
    addTearDown(s.dispose);
    await s.init();
    expect(s.ready, isTrue);
    expect(s.startup.failed(StartupStep.engine), isTrue);
  });

  test('C++ components are reported failed when the engine did not load', () async {
    final root = await Directory.systemTemp.createTemp('caw-startup');
    addTearDown(() => root.delete(recursive: true));
    final s = AppState(settings: Settings()); // no engine
    addTearDown(s.dispose);
    await s.openStorage(ProjectStorage(root));
    expect(s.startup.done(StartupStep.components), isTrue);
    expect(s.startup.failed(StartupStep.components), isTrue);
    expect(s.startup.failed(StartupStep.project), isFalse);
  });

  test('each launch step begins when its work does and ends when that is done, with real counts', () async {
    final root = await Directory.systemTemp.createTemp('caw-startup');
    addTearDown(() => root.delete(recursive: true));
    final storage = ProjectStorage(root);
    final maker = AppState(settings: Settings());
    addTearDown(maker.dispose);
    for (final name in ['One', 'Two', 'Three']) {
      final p = maker.demoProject()..name = name;
      await storage.save(p);
      await storage.setLastOpened(p.id);
    }
    final s = AppState(settings: Settings()); // no engine: C++ components fail, the rest opens
    addTearDown(s.dispose);
    final seen = <String>[];
    String row(StartupStep step) =>
        '${s.startup.label(step)}${s.startup.done(step) ? ' done' : s.startup.begun(step) ? ' running' : ''}';
    s.startup.addListener(() => seen.add([for (final step in s.startup.shown) row(step)].join(' | ')));
    await s.openStorage(ProjectStorage(root));
    expect(seen, [
      'Reading saved projects running',
      'Reading saved projects 3 running', // the count once the list is read, while the last project still loads
      'Reading saved projects 3 done',
      'Reading saved projects 3 done | Loading C++ components running',
      'Reading saved projects 3 done | Loading C++ components done',
      'Reading saved projects 3 done | Loading C++ components done | Opening Three running',
      'Reading saved projects 3 done | Loading C++ components done | Opening Three done',
    ]);
    expect(s.startup.failed(StartupStep.components), isTrue);
    expect(s.project.name, 'Three');
  });

  test('a row says its count: n of a known total, or how many were found', () {
    final p = StartupProgress();
    addTearDown(p.dispose);
    expect(p.label(StartupStep.components), 'Loading C++ components');
    p.count(StartupStep.components, 3, 7);
    expect(p.label(StartupStep.components), 'Loading C++ components 3/7');
    p.count(StartupStep.projects, 12);
    expect(p.label(StartupStep.projects), 'Reading saved projects 12');
    p.begin(StartupStep.project, project: 'Mid tempo');
    expect(p.label(StartupStep.project), 'Opening Mid tempo');
    var heard = 0;
    p.addListener(() => heard++);
    p.count(StartupStep.components, 3, 7); // unchanged: nothing to redraw
    expect(heard, 0);
  });

  testWidgets('the components row counts up as each loads', (tester) async {
    final p = StartupProgress()
      ..finish(StartupStep.engine)
      ..finish(StartupStep.projects)
      ..begin(StartupStep.components)
      ..count(StartupStep.components, 0, 3);
    addTearDown(p.dispose);
    await _pump(tester, _screen(p), const Size(390, 844));
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('Loading C++ components 0/3'), findsOneWidget);
    p.count(StartupStep.components, 2, 3);
    await tester.pump();
    expect(find.text('Loading C++ components 2/3'), findsOneWidget);
    expect(find.byIcon(Icons.check_rounded), findsNWidgets(2));
    p
      ..count(StartupStep.components, 3, 3)
      ..finish(StartupStep.components);
    await tester.pumpAndSettle();
    expect(find.byIcon(Icons.check_rounded), findsNWidgets(3));
  });

  testWidgets('a launch that hangs shows the app after the safety timeout, the stuck step marked and why', (tester) async {
    final s = AppState(settings: Settings());
    // Disposed in the test: its meter poller's timer must stop before the test ends.
    s.startup
      ..finish(StartupStep.engine)
      ..finish(StartupStep.projects)
      ..begin(StartupStep.components); // and never finishes
    await _pump(tester, StartupGate(state: s, child: const Scaffold(body: Text('the app'))), const Size(390, 844));
    await _startReveal(tester);
    await tester.pump(const Duration(seconds: 9));
    expect(s.ready, isFalse);
    expect(find.byType(StartupScreen), findsOneWidget);
    await tester.pump(const Duration(seconds: 1, milliseconds: 100));
    await tester.pump();
    await tester.pump(startupFadeDuration + const Duration(milliseconds: 20));
    expect(s.ready, isTrue);
    expect(find.byType(StartupScreen), findsNothing);
    expect(s.startup.failed(StartupStep.components), isTrue);
    expect(s.startup.failed(StartupStep.engine), isFalse);
    expect(s.openError, contains('Loading C++ components'));
    await tester.pumpWidget(const SizedBox());
    s.dispose();
  });

  testWidgets('the version, the open-beta notice and the copyright fit at 360 dp', (tester) async {
    final p = StartupProgress();
    addTearDown(p.dispose);
    await _pump(tester, _screen(p), const Size(360, 640));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    for (final line in ['v0.9.0-beta.1', 'Open alpha: expect rough edges and unexpected issues.', '© 2026 AutoStacc']) {
      final f = find.text(line);
      expect(f, findsOneWidget, reason: line);
      final r = tester.getRect(f);
      expect(r.left, greaterThanOrEqualTo(0), reason: line);
      expect(r.right, lessThanOrEqualTo(360), reason: line);
      expect(r.bottom, lessThanOrEqualTo(640), reason: line);
    }
  });

  for (final (name, set) in [
    ('motion off', () => Motion.setting = MotionLevel.off),
    ('reduced motion', () => Motion.setting = MotionLevel.reduced),
    ('the Minimal profile', () => Motion.minimalProfile = true),
  ]) {
    testWidgets('$name shows the still logo with the steps', (tester) async {
      set();
      final p = StartupProgress()..begin(StartupStep.engine);
      addTearDown(p.dispose);
      await _pump(tester, _screen(p), const Size(390, 844));
      expect(_painter, findsNothing);
      expect(find.bySemanticsLabel('C.A.W.'), findsOneWidget);
      expect(find.text('Starting audio engine'), findsOneWidget);
      await tester.pumpAndSettle(); // Reduced still fades the row in
      expect(_painter, findsNothing);
    });
  }

  for (final size in const [Size(360, 640), Size(640, 360), Size(1280, 800), Size(1920, 1080)]) {
    testWidgets('no overflow at ${size.width.toInt()}x${size.height.toInt()}', (tester) async {
      final p = StartupProgress();
      addTearDown(p.dispose);
      for (final step in StartupStep.values) {
        p.begin(step, project: step == StartupStep.project ? 'A very long project name that does not fit' : null);
      }
      await _pump(tester, _screen(p), size);
      await tester.pump(const Duration(milliseconds: 700));
      expect(tester.takeException(), isNull);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });
  }

  for (final (name, size) in [('phone', goldenSizes['phone']!), ('desktop', goldenSizes['desktop']!)]) {
    testWidgets('golden: startup screen mid-reveal on $name', (tester) async {
      final p = StartupProgress()
        ..finish(StartupStep.engine)
        ..count(StartupStep.projects, 12)
        ..finish(StartupStep.projects)
        ..begin(StartupStep.components)
        ..count(StartupStep.components, 3, 7);
      addTearDown(p.dispose);
      await _pump(tester, _screen(p), size);
      await _startReveal(tester);
      await tester.pump(revealDuration * 0.62); // the outline mostly traced, the wave calming
      await expectLater(goldenScreen, matchesGoldenFile('goldens/startup_$name.png'));
    });
  }
}
