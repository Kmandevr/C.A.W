// The Performance page (owner, 2026-12-01): the CPU readout's dot shows only with a suggestion, the page renders at
// phone and desktop sizes with fake readings, a section expands, and each Do button performs its one action (nothing
// changes without the tap); goldens of the page at 360x800 and 1280x800.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:caw/engine/engine.dart';
import 'package:caw/engine/execution.dart';
import 'package:caw/model/app_state.dart';
import 'package:caw/model/freeze.dart';
import 'package:caw/model/freeze_hint.dart';
import 'package:caw/model/performance_report.dart';
import 'package:caw/model/project.dart';
import 'package:caw/model/settings.dart';
import 'package:caw/model/song_export.dart';
import 'package:caw/ui/frame/performance_page.dart';
import 'package:caw/ui/frame/performance_status.dart';
import 'package:caw/ui/motion.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'golden_util.dart';

const _riff = '---\nkind: pattern\nlength: 16\n---\n0 A2 2 1\n';

ProjectDoc _project() => ProjectDoc(id: 'pperf', name: 'Heavy', bpm: 120, loopBars: 1,
    modules: [ModuleDoc(id: 'riff', name: 'Riff', source: _riff)],
    layers: [
      LayerDoc(id: 'a', name: 'Pad', color: 1, instrument: ComponentUseDoc('org.caw.synth.flagship'),
          components: [ComponentUseDoc('org.caw.reverb.pro')],
          clips: [ClipDoc(id: 'c1', patternId: 'riff', startSteps: 0, lengthSteps: 16)]),
      LayerDoc(id: 'b', name: 'Bass', color: 2, instrument: ComponentUseDoc('org.caw.synth.flagship'),
          clips: [ClipDoc(id: 'c2', patternId: 'riff', startSteps: 0, lengthSteps: 16)]),
    ]);

/// A render that writes a small file where the request says and reports it, as the engine does.
class _FakeRender implements SongRenderHandle {
  _FakeRender(String requestJson) {
    final request = jsonDecode(requestJson) as Map<String, dynamic>;
    final path = '${request['out_dir']}/${request['pattern']}.wav';
    scheduleMicrotask(() {
      File(path).writeAsBytesSync(Uint8List(64));
      _done.complete(jsonEncode({'ok': true, 'error': '', 'files': [
        {'path': path, 'name': 'x.wav', 'kind': 'track', 'layer': 'a', 'region': '', 'frames': 48000}]}));
    });
  }
  final _done = Completer<String?>();
  @override
  double get progress => 0.5;
  @override
  void cancel() {}
  @override
  Future<String?> get result => _done.future;
}

class _FakeSource implements PerformanceSource {
  int reads = 0;
  @override
  PerformanceReading read() {
    reads++;
    return PerformanceReading(
      audio: const AudioStatus(running: true, backend: 'AAudio', device: 'Phone speaker', sampleRate: 48000,
          periodFrames: 192, periods: 2, lowLatency: true, modesReadBack: true),
      latencyMs: 14.2,
      ahead: const AheadStats(tracks: 3, underruns: 1, drops: 4),
      aheadLoad: 0.06,
      rssBytes: 412 << 20,
      budgetMiB: 2048,
      aheadBytes: 9 << 20,
      core: const CoreReading(cpu: 7, kind: 'big', clockKhz: 2400000, maxKhz: 2995200, workers: 3, activeWorkers: 2,
          cores: 8, fastCores: 4, waitShare: 0.02),
      tracks: const [CostItem('Pad', 0.18, id: 'a'), CostItem('Bass', 0.06, id: 'b')],
      devices: const [
        CostItem('Flagship', 0.12, track: 'Pad'),
        CostItem('Reverb Pro', 0.06, track: 'Pad'),
        CostItem('Flagship', 0.06, track: 'Bass'),
      ],
    );
  }
}

/// A graph's worth of live readings: a song that climbs into trouble.
final _history = [for (var i = 0; i < 120; i++) 0.35 + 0.5 * (i / 119) + (i % 7 == 0 ? 0.12 : 0) * (i / 119)];

void main() {
  late AppState s;
  late int now;
  setUp(() {
    Motion.setting = MotionLevel.off;
    now = 1000000000;
    trackRenderStarter = (projectJson, requestJson) => _FakeRender(requestJson);
    s = AppState(settings: Settings(), clockUs: () => now);
    s.project = _project();
    s.starting = false;
  });
  tearDown(() {
    trackRenderStarter = startNativeSongRender;
    s.dispose();
  });

  /// [n] dropouts heard now, while playing (as the meter poll reads the platform's underruns).
  void dropouts(int n) {
    s.dropouts.poll(now, playing: true, read: () => 0);
    now += 1000001;
    s.dropouts.poll(now, playing: true, read: () => n);
  }

  /// The app in trouble: playing at 92%, 3 dropouts, a chosen buffer of 128 frames, Balanced.
  void trouble() {
    s.meters = const EngineMeters(cpu: 0.92, playing: true);
    s.settings.bufferFrames = 128;
    dropouts(3);
  }

  Future<void> pumpPage(WidgetTester tester, Size size, {_FakeSource? source}) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(
        home: PerformancePage(state: s, source: source ?? _FakeSource(), history: _history)));
    await tester.pumpAndSettle();
  }

  group('the dot', () {
    Future<void> pumpReadout(WidgetTester tester) => tester.pumpWidget(MaterialApp(home: Scaffold(
        body: Column(children: [PerformanceStatus(state: s, child: const Text('CPU 0%')),
          const Expanded(child: SizedBox())]))));
    Finder dot() => find.byKey(const ValueKey('performance-dot'));

    testWidgets('shows only while there is a suggestion; heat and the CPU figure alone never mark it',
        (tester) async {
      await pumpReadout(tester);
      expect(dot(), findsNothing);
      // A high CPU figure is no suggestion (owner, 2026-11-24: never the CPU figure alone), nor is heat.
      s.meters = const EngineMeters(cpu: 0.97, playing: true);
      s.pressure.value = EnginePressure.thermalCritical;
      now += 600000;
      s.tick.value++;
      await tester.pumpAndSettle();
      expect(dot(), findsNothing);
      expect(performanceSuggestions(s), isEmpty);
      // Dropouts bring suggestions, and the dot with them.
      dropouts(2);
      now += 600000;
      s.tick.value++;
      await tester.pumpAndSettle();
      expect(performanceSuggestions(s), isNotEmpty);
      expect(dot(), findsOneWidget);
      expect(find.byType(PerformancePage), findsNothing, reason: 'nothing pops up over the work');
      // Once playback has been clean for the window, the suggestions and the dot go.
      now += recentDropoutWindow.inMicroseconds + 1;
      s.tick.value++;
      await tester.pumpAndSettle();
      expect(dot(), findsNothing);
    });

    testWidgets('stopped (no meter ticks), the dot still goes when the newest dropout leaves the window',
        (tester) async {
      await pumpReadout(tester);
      dropouts(2);
      s.freezeHint.suggestion.value = const FreezeSuggestion(layerId: 'a', name: 'Pad');  // forces a check
      await tester.pumpAndSettle();
      expect(dot(), findsOneWidget);
      // The transport stops: no tick comes again. The clock moves past the window and the one-shot timer fires.
      now += recentDropoutWindow.inMicroseconds + 1000;
      await tester.pump(recentDropoutWindow + const Duration(seconds: 1));
      await tester.pumpAndSettle();
      expect(dot(), findsNothing);
    });

    testWidgets('a tap opens the page', (tester) async {
      await pumpReadout(tester);
      await tester.tap(find.byKey(const ValueKey('performance-status')));
      await tester.pumpAndSettle();
      expect(find.byType(PerformancePage), findsOneWidget);
      expect(find.text('Performance'), findsWidgets);
    });
  });

  group('the page', () {
    test('smart freeze\'s pick is used only while its track can still be frozen', () {
      trouble();
      s.freezeHint.suggestion.value = const FreezeSuggestion(layerId: 'gone', name: 'Deleted', share: 0.4);
      final freeze = performanceSuggestions(s).where((p) => p.kind == SuggestionKind.freeze).single;
      expect(freeze.layerId, 'a', reason: 'falls back to the heaviest candidate');
      expect(freeze.text, isNot(contains('Deleted')));
      s.freezeHint.suggestion.value = const FreezeSuggestion(layerId: 'b', name: 'Bass', share: 0.2);
      expect(performanceSuggestions(s).first.layerId, 'b');
    });

    for (final (name, size) in [('phone', const Size(360, 800)), ('desktop', const Size(1280, 800))]) {
      testWidgets('renders every section with fake readings at $name size', (tester) async {
        trouble();
        await pumpPage(tester, size);
        expect(tester.takeException(), isNull);
        expect(find.text('Struggling · 92% live · 3 dropouts'), findsOneWidget);
        for (final t in ['CPU', 'AUDIO', 'MEMORY', 'HEAT', 'TOP COSTS', 'CORE']) {
          expect(find.text(t), findsOneWidget, reason: t);
        }
        expect(find.text('Pad 18% · Bass 6.0%'), findsOneWidget);
        expect(find.text('192 frames · 14.2 ms'), findsOneWidget);
        expect(find.text('Fast core · 2.40 GHz'), findsOneWidget);
        for (final k in SuggestionKind.values) {
          expect(find.byKey(ValueKey('suggestion-do-${k.name}')), findsOneWidget, reason: k.name);
        }
      });
    }

    testWidgets('all is well: Running well and no suggestions', (tester) async {
      s.meters = const EngineMeters(cpu: 0.04, playing: true);
      await pumpPage(tester, const Size(360, 800));
      expect(find.text('Running well · 4% live'), findsOneWidget);
      expect(find.text('No suggestions.'), findsOneWidget);
      for (final k in SuggestionKind.values) {
        expect(find.byKey(ValueKey('suggestion-do-${k.name}')), findsNothing);
      }
    });

    testWidgets('a section expands to its detail and collapses again', (tester) async {
      await pumpPage(tester, const Size(360, 800));
      expect(find.byKey(const ValueKey('section-core-detail')), findsNothing);
      await tester.tap(find.byKey(const ValueKey('section-core')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('section-core-detail')), findsOneWidget);
      expect(find.text('core 7'), findsOneWidget);
      expect(find.text('2 of 3 working'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('section-core')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('section-core-detail')), findsNothing);
    });

    testWidgets('the CPU section shows live, ahead, worst and the graph', (tester) async {
      trouble();
      await pumpPage(tester, const Size(360, 800));
      await tester.tap(find.byKey(const ValueKey('section-cpu')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('performance-graph')), findsOneWidget);
      expect(find.text('6.0% of a core'), findsOneWidget);
      expect(find.text('3 in 2 min · 3 in all'), findsOneWidget);
    });

    testWidgets('the CPU section switches play-ahead off and on, saved in the settings', (tester) async {
      await pumpPage(tester, const Size(360, 800));
      await tester.tap(find.byKey(const ValueKey('section-cpu')));
      await tester.pumpAndSettle();
      final sw = find.byKey(const ValueKey('performance-play-ahead'));
      await tester.ensureVisible(sw);
      await tester.pumpAndSettle();
      expect(s.settings.playAhead, isTrue);
      await tester.tap(sw);
      await tester.pumpAndSettle();
      expect(s.settings.playAhead, isFalse);
      expect(find.text('Off: every track renders live, as before 1.1.3'), findsOneWidget);
      expect(s.settings.toJson()['play_ahead'], isFalse);
      await tester.tap(sw);
      await tester.pumpAndSettle();
      expect(s.settings.playAhead, isTrue);
    });

    testWidgets('each section holds the settings changed while a project runs', (tester) async {
      await pumpPage(tester, const Size(1280, 3000));  // tall: every open section on screen
      for (final id in ['cpu', 'audio', 'heat', 'core']) {
        await tester.tap(find.byKey(ValueKey('section-$id')));
        await tester.pumpAndSettle();
      }
      for (final title in ['Play-ahead', 'Performance profile', 'Frame rate', 'Buffer size', 'Buffer mode',
        'Keep the screen awake', 'Benchmark']) {
        expect(find.text(title), findsWidgets, reason: title);
      }
      // A choice field since 2026-12-10: a tap opens its list.
      final field = find.byKey(const ValueKey('choice-performance.keepAwake'));
      await tester.ensureVisible(field);
      await tester.pumpAndSettle();
      await tester.tap(field);
      await tester.pumpAndSettle();
      await tester.tap(find.text(KeepAwake.always.label).last);
      await tester.pumpAndSettle();
      expect(s.settings.keepAwake, KeepAwake.always);
    });

    testWidgets('it polls only while open', (tester) async {
      final source = _FakeSource();
      await pumpPage(tester, const Size(360, 800), source: source);
      await tester.pump(const Duration(seconds: 2));
      final seen = source.reads;
      expect(seen, greaterThan(1));
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 3));
      expect(source.reads, seen);
    });

    testWidgets('nothing changes without a tap; Do switches to Lightweight', (tester) async {
      trouble();
      final before = jsonEncode(s.settings.toJson());
      await pumpPage(tester, const Size(360, 800));
      await tester.pump(const Duration(seconds: 2));
      expect(jsonEncode(s.settings.toJson()), before);
      expect(s.project.layers.every((l) => !l.frozen), isTrue);
      await tester.tap(find.byKey(const ValueKey('suggestion-do-lightweight')));
      await tester.pumpAndSettle();
      expect(s.settings.performanceMode, PerformanceMode.lightweight);
      expect(find.byKey(const ValueKey('suggestion-do-lightweight')), findsNothing, reason: 'done, so it goes');
    });

    testWidgets('Do raises the buffer one size', (tester) async {
      trouble();
      await pumpPage(tester, const Size(360, 800));
      expect(find.textContaining('Raise the buffer to 192 frames (4.0 ms)'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('suggestion-do-buffer')));
      await tester.pumpAndSettle();
      expect(s.settings.bufferFrames, 192);
    });

    testWidgets('Do freezes smart freeze\'s track', (tester) async {
      trouble();
      s.freezeHint.suggestion.value = const FreezeSuggestion(layerId: 'a', name: 'Pad', share: 0.18);
      await pumpPage(tester, const Size(360, 800));
      expect(find.textContaining('Freeze Pad, the heaviest track (18% of a core)'), findsOneWidget);
      await tester.runAsync(() async {
        await tester.tap(find.byKey(const ValueKey('suggestion-do-freeze')));
        for (var k = 0; k < 20 && !s.project.layers.first.frozen; k++) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
          await tester.pump();
        }
      });
      await tester.pumpAndSettle();
      expect(s.project.layers.first.frozen, isTrue);
      expect(s.freezeHint.done, isTrue);
      // The next heaviest is offered instead (by its measured share).
      expect(find.textContaining('Freeze Bass'), findsOneWidget);
    });
  });

  group('goldens', () {
    testWidgets('the page, phone (sections collapsed)', (tester) async {
      trouble();
      await pumpGolden(tester, PerformancePage(state: s, source: _FakeSource(), history: _history),
          const Size(360, 800));
      await expectLater(goldenScreen, matchesGoldenFile('goldens/performance_phone_collapsed.png'));
    });

    testWidgets('the page, phone (CPU open)', (tester) async {
      trouble();
      await pumpGolden(tester, PerformancePage(state: s, source: _FakeSource(), history: _history),
          const Size(360, 800));
      await tester.tap(find.byKey(const ValueKey('section-cpu')));
      await tester.pumpAndSettle();
      await expectLater(goldenScreen, matchesGoldenFile('goldens/performance_phone.png'));
    });

    testWidgets('the page, desktop (CPU and the right column open)', (tester) async {
      trouble();
      await pumpGolden(tester, PerformancePage(state: s, source: _FakeSource(), history: _history),
          const Size(1280, 800));
      for (final id in ['heat', 'top', 'core', 'cpu']) {
        await tester.tap(find.byKey(ValueKey('section-$id')));
        await tester.pumpAndSettle();
      }
      await expectLater(goldenScreen, matchesGoldenFile('goldens/performance_desktop.png'));
    });
  });
}
