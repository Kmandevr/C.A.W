// Layout fit: every main screen and sheet at a 360 dp phone, a phone with large text (1.3) and a tablet, with the
// system bars' safe area, must lay out without overflow or other layout errors. FIT_SHOTS=<dir> also runs a 384 dp
// phone, a desktop and the light theme, and writes screenshots and a report (truncated text, small tap targets).
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:ui' as ui;

import 'package:caw/engine/engine.dart';
import 'package:caw/engine/stress.dart';
import 'package:caw/model/collab/collab_flag.dart';
import 'package:caw/model/app_state.dart';
import 'package:caw/model/arrange_fx.dart';
import 'package:caw/model/background_playback.dart';
import 'package:caw/model/component_bench.dart';
import 'package:caw/model/cpp_component.dart';
import 'package:caw/model/music_video.dart';
import 'package:caw/model/music_video_edit.dart';
import 'package:caw/model/latency_comp.dart';
import 'package:caw/model/music_video_overlay.dart';
import 'package:caw/model/music_video_director.dart';
import 'package:caw/model/files_catalog.dart';
import 'package:caw/model/plugin_discovery.dart';
import 'package:caw/model/plugin_library.dart';
import 'package:caw/model/project.dart';
import 'package:caw/model/settings.dart';
import 'package:caw/model/startup_progress.dart';
import 'package:caw/model/storage.dart';
import 'package:caw/model/stress_runner.dart';
import 'package:caw/model/telemetry/device_probe.dart';
import 'package:caw_services/telemetry/relay_client.dart';
import 'package:caw/model/telemetry/telemetry.dart';
import 'package:caw_services/telemetry/telemetry_config.dart';
import 'package:caw_services/updates/releases.dart' hide AssetKind;
import 'package:caw/model/audio_clips.dart';
import 'package:caw/model/automation_curve.dart';
import 'package:caw/model/comping.dart';
import 'package:caw/engine/component_info.dart';
import 'package:caw/model/audio_edit.dart';
import 'package:caw/model/sample_edit.dart';
import 'package:caw/model/music_key.dart';
import 'package:caw/model/sample_library.dart';
import 'package:caw/model/sample_names.dart';
import 'package:caw/model/sample_use.dart';
import 'package:caw_services/updates/update_fetch.dart';
import 'package:caw/model/updates/update_service.dart';
import 'package:caw/platform/audio_route.dart';
import 'package:caw/ui/arrange/mixer_card.dart';
import 'package:caw/ui/arranger_screen.dart';
import 'package:caw/ui/benchmark/benchmark_screen.dart';
import 'package:caw/ui/benchmark/plugin_bench_screen.dart';
import 'package:caw/ui/background_playback_ui.dart';
import 'package:caw/ui/export_page.dart';
import 'package:caw/ui/file_manager_screen.dart';
import 'package:caw/ui/files/asset_picker.dart';
import 'package:caw/ui/frame/sections.dart';
import 'package:caw/ui/glass.dart';
import 'package:caw/ui/music_video/video_editor_page.dart';
import 'package:caw/ui/music_video/video_setup_sheet.dart';
import 'package:caw/ui/music_video/video_painter.dart';
import 'package:caw/ui/privacy/feedback_sheet.dart';
import 'package:caw/ui/privacy/privacy_pages.dart';
import 'package:caw/ui/settings/latency_settings.dart';
import 'package:caw/ui/settings/latency_sheet.dart';
import 'package:caw/ui/settings/settings_page.dart';
import 'package:caw/ui/settings/settings_registry.dart';
import 'package:caw/ui/settings/settings_deps.dart';
import 'package:caw/ui/settings/privacy_settings.dart';
import 'package:caw/ui/shell.dart';
import 'package:caw/ui/startup_screen.dart';
import 'package:caw/ui/theme.dart';
import 'package:caw/ui/updates/update_prompt.dart';
import 'package:caw/ui/whats_new.dart';
import 'package:caw/model/changelog.dart' show WhatsNewDue;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';

import 'tempo_golden_test.dart' show tempoSong;

import 'background_playback_test.dart' show FakePlaybackService;
import 'audio_fake.dart';
import 'latency_comp_test.dart' show FakeRoute, buds, mic;
import 'latency_comp_test.dart' as lat show device;
import 'sample_fake.dart';
import 'benchmark_test.dart' show FakeStress;
import 'component_bench_fake.dart';
import 'device_ui_fixture.dart';
import 'golden_util.dart';
import 'music_video_test_song.dart';
import 'updates_test.dart' show FakeTransport, FakeInstaller, ListSource, sample;

class _Size {
  const _Size(this.name, this.size, this.scale, this.pad);
  final String name;
  final Size size;
  final double scale;
  final EdgeInsets pad;
  bool get phone => size.width < 600;
}

const _sizes = [
  _Size('p360', Size(360, 800), 1, EdgeInsets.only(top: 28, bottom: 48)),
  _Size('s22', Size(384, 854), 1, EdgeInsets.only(top: 32, bottom: 16)),
  _Size('p412x13', Size(412, 915), 1.3, EdgeInsets.only(top: 32, bottom: 24)),
  _Size('tablet', Size(800, 1280), 1, EdgeInsets.only(top: 24, bottom: 24)),
  _Size('desktop', Size(1440, 900), 1, EdgeInsets.zero),
];

final _out = Platform.environment['FIT_SHOTS'] ?? '';
final _only = Platform.environment['FIT_ONLY'] ?? '';
final _onlySize = Platform.environment['FIT_SIZE'] ?? '';
final _lib = Platform.environment['CAW_LIB'] ?? '';

class _Ctx {
  _Ctx(this.tester, this.size, this.light);
  final WidgetTester tester;
  final _Size size;
  final bool light;
  final errors = <String>[];

  /// Every layout error of the test, for the assertion at its end.
  final all = <String>[];
  String name = '';

  Future<void> shot(String suffix) async {
    final tester = this.tester;
    // Truncated text: every paragraph that hit its line limit or got clipped.
    final cut = <String>[];
    for (final e in find.byType(RichText).evaluate()) {
      final r = e.renderObject;
      if (r is RenderParagraph && r.attached && r.hasSize && r.didExceedMaxLines) {
        final t = r.text.toPlainText();
        if (t.trim().isNotEmpty) cut.add(t.length > 60 ? '${t.substring(0, 60)}…' : t);
      }
    }
    final id = '$name${suffix.isEmpty ? '' : '_$suffix'}_${size.name}_${light ? 'light' : 'dark'}';
    final small = <String>[];
    if (size.phone && _out.isNotEmpty) {
      final ev = await const MinimumTapTargetGuideline(size: Size(48, 48), link: '').evaluate(tester);
      if (!ev.passed) {
        for (final line in ev.reason!.split('\n')) {
          if (line.trim().isEmpty || line.startsWith('See also')) continue;
          small.add(line.length > 160 ? line.substring(0, 160) : line);
        }
      }
    }
    final log = File('$_out/report.jsonl');
    if (_out.isNotEmpty) {
      log.writeAsStringSync('${jsonEncode({'id': id, 'errors': errors, 'truncated': cut, 'small': small})}\n',
          mode: FileMode.append);
    }
    errors.clear();
    if (_out.isEmpty) return;
    await _write(id);
  }

  /// Scrolls the biggest vertical list to its end and shoots that too (what the safe area leaves of the last row).
  Future<void> end(String suffix) async {
    ScrollableState? best;
    double area = 0;
    for (final e in find.byType(Scrollable).evaluate()) {
      final st = (e as StatefulElement).state as ScrollableState;
      if (st.axisDirection != AxisDirection.down) continue;
      final box = e.renderObject as RenderBox?;
      if (box == null || !box.hasSize) continue;
      final a = box.size.width * box.size.height;
      if (a > area && st.position.maxScrollExtent > 0) {
        area = a;
        best = st;
      }
    }
    if (best == null) return;
    best.position.jumpTo(best.position.maxScrollExtent);
    await tester.pump(const Duration(milliseconds: 300));
    await shot(suffix.isEmpty ? 'end' : '${suffix}_end');
  }

  Future<void> _write(String id) async {
    final el = find.byKey(goldenKey).evaluate().single;
    final bytes = await tester.runAsync(() async {
      final image = await captureImage(el);
      final b = await image.toByteData(format: ui.ImageByteFormat.png);
      image.dispose();
      return b!;
    });
    File('$_out/$id.png').writeAsBytesSync(bytes!.buffer.asUint8List());
  }
}

/// Pumps [child] like the app (theme, glass backdrop, the view's text scale and safe area).
Future<void> _pump(_Ctx c, Widget child) async {
  final tester = c.tester;
  await loadAppFonts(tester);
  imageCache
    ..clear()
    ..clearLiveImages();
  tester.view.physicalSize = c.size.size;
  tester.view.devicePixelRatio = 1;
  tester.view.padding = FakeViewPadding(top: c.size.pad.top, bottom: c.size.pad.bottom);
  tester.view.viewPadding = FakeViewPadding(top: c.size.pad.top, bottom: c.size.pad.bottom);
  tester.platformDispatcher.textScaleFactorTestValue = c.size.scale;
  addTearDown(tester.view.reset);
  addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
  // A Settings made by the screen's fixture puts its own theme in force: set the look last.
  Neon.active = c.light ? calmNeon.shown(true) : calmNeon;
  await tester.pumpWidget(MaterialApp(
    debugShowCheckedModeBanner: false,
    theme: Neon.theme(),
    builder: (context, ch) => RepaintBoundary(key: goldenKey, child: GlassBackdrop(child: ch ?? const SizedBox.shrink())),
    home: child,
  ));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 500));
}

Future<void> _settle(WidgetTester tester) async {
  try {
    await tester.pumpAndSettle(const Duration(milliseconds: 100), EnginePhase.sendSemanticsUpdate,
        const Duration(seconds: 4));
  } catch (_) {
    await tester.pump(const Duration(seconds: 1));
  }
}

void _sweep(String name, Future<void> Function(_Ctx c) body, {bool engine = false}) {
  if (_only.isNotEmpty && !_only.split(',').any(name.startsWith)) return;
  for (final size in _sizes) {
    if (_onlySize.isNotEmpty && !_onlySize.split(',').contains(size.name)) continue;
    // The suite's run: the small phone, large text and a tablet, dark; the screenshot sweep adds the rest.
    if (_out.isEmpty && !const ['p360', 'p412x13', 'tablet'].contains(size.name)) continue;
    for (final light in _out.isEmpty ? const [false] : const [false, true]) {
      testWidgets('$name ${size.name} ${light ? 'light' : 'dark'}', (tester) async {
        final c = _Ctx(tester, size, light)..name = name;
        final handle = tester.ensureSemantics();
        Neon.active = light ? calmNeon.shown(true) : calmNeon;
        final prev = FlutterError.onError;
        FlutterError.onError = (d) {
          final s = d.exceptionAsString().split('\n').first;
          final where = d.toString().split('\n').where((l) => l.contains('file:///') || l.contains('created by')).take(2);
          c.errors.add('$s ${where.join(' ')}');
          c.all.add(c.errors.last);
        };
        try {
          await body(c);
        } catch (e, st) {
          c.errors.add('THREW: $e ${st.toString().split('\n').take(3).join(' | ')}');
          c.all.add(c.errors.last);
          try {
            await c.shot('threw');
          } catch (_) {}
        } finally {
          FlutterError.onError = prev;
          Neon.active = calmNeon;
          Glass.enabled = true;
          handle.dispose();
        }
        await tester.pumpWidget(const SizedBox());
        await tester.pump(const Duration(seconds: 2));
        expect(c.all, isEmpty);
      }, skip: engine && _lib.isEmpty);
    }
  }
}

// --- fixtures ---

const _lead = ComponentBenchTarget(name: 'Lead', componentId: 'com.me.lead', libraryPath: '/b/lead.so', instrument: true);
const _fuzz = ComponentBenchTarget(name: 'Fuzz', componentId: 'com.me.fuzz', libraryPath: '/b/fuzz.so', instrument: false);

class _FitBluetooth implements BluetoothSettings {
  @override
  bool get canOpen => true;
  @override
  Future<bool> open() async => true;
  @override
  Future<DeveloperOptions> openDeveloperOptions() async => DeveloperOptions.opened;
}

class _Relay implements RelayHttp {
  @override
  Future<RelayResponse> send(String method, Uri url, {required Map<String, String> headers, String? body}) async =>
      const RelayResponse(202);
}

class _Probe implements DeviceProbe {
  @override
  Future<DeviceFacts> read() async => const DeviceFacts(
      platform: 'android', osVersion: '14', cpu: 'SM8450', big: 4, little: 4, other: 0, maxClockMHz: [3000, 1800], ramGB: 8);
}

Future<Telemetry> _telemetry(WidgetTester tester) async {
  final t = Telemetry(
    config: TelemetryConfig.parse(channel: 'beta', relayUrl: 'https://relay.example.dev', appKey: 'k'),
    store: MemoryTelemetryStore(),
    http: _Relay(),
    probe: _Probe(),
    now: () => DateTime.utc(2026, 11, 12, 10),
    random: Random(3),
  );
  t.app
    ..appVersion = '1.0.0-alpha.1'
    ..engineVersion = '1.0.0-alpha.1'
    ..capiVersion = 23;
  await tester.runAsync(() async {
    await t.load();
    await t.acceptFirstRun();
  });
  return t;
}

Future<UpdateService> _updates(WidgetTester tester) async {
  final dir = Directory.systemTemp.createTempSync('caw-fit-upd');
  addTearDown(() => dir.deleteSync(recursive: true));
  final s = UpdateService(
    source: ListSource(parseGitHubReleases(sample)),
    fetcher: UpdateFetcher(transport: FakeTransport()),
    installer: FakeInstaller(dir),
    version: '1.0.0-alpha.1',
    build: '',
  );
  await tester.runAsync(() => s.check());
  return s;
}

Future<AppState> _engineState(WidgetTester tester, {bool distortion = false}) async {
  final s = AppState();
  s.engine = Engine.create();
  s.project = s.demoProject();
  if (distortion) s.project.layers.first.components.add(ComponentUseDoc('org.caw.distortion'));
  s.selectedModuleId = s.project.modules.first.id;
  s.ready = true;
  s.starting = false;
  await tester.runAsync(() async {
    s.info = await s.engine!.setProject(s.project.toEngineJson());
    s.componentCatalog.set(await s.engine!.nativeComponents());
  });
  addTearDown(s.dispose);
  return s;
}

SectionController _sections(WidgetTester tester) => SectionController.of(tester.element(find.byType(Scaffold).first));

BuildContext _navCtx(WidgetTester tester) => tester.element(find.byType(Scaffold).first);

class _HangJob implements StressJob {
  final _c = Completer<Map<String, dynamic>>();
  @override
  Future<Map<String, dynamic>> get result => _c.future;
  @override
  StressProgress progress() => const StressProgress(fraction: 0.4, load: 0.45);
  @override
  List<double> takeHistory() => const [0.3, 0.4, 0.5, 0.45];
  @override
  void cancel() {}
}

class _HangStress extends FakeStress {
  @override
  StressJob start(StressRequest r) => _HangJob();
}

MusicVideoDoc _video() => MusicVideoDoc(
      timeline: VideoTimeline([
        VideoCut(id: 's1', start: 0, length: 64, effects: [VideoEffect(kind: VideoEffectKind.glow, drive: VideoDrive.beat)]),
        VideoCut(id: 's2', start: 64, length: 64, layout: VideoLayout(preset: VideoLayoutPreset.bigStrip),
            transition: VideoTransition.wipe, transitionSteps: 4, texts: [VideoText(id: 't1', kind: VideoTextKind.title)]),
        VideoCut(id: 's3', start: 128, length: 128, layout: VideoLayout.single(VideoShot.falling)),
      ]),
      texts: [VideoText(id: 't2', text: 'Out now', y: 0.85)],
    );

void main() {
  if (_out.isNotEmpty) Directory(_out).createSync(recursive: true);

  // --- startup, first run, update prompt ---
  _sweep('startup', (c) async {
    final p = StartupProgress()
      ..finish(StartupStep.engine)
      ..finish(StartupStep.components)
      ..begin(StartupStep.projects);
    addTearDown(p.dispose);
    await _pump(c, StartupScreen(progress: p, version: '1.0.1-alpha.1', updateLine: 'Update available: v1.0.1-alpha.2'));
    await c.tester.pump(revealDuration);
    await c.shot('');
  });

  _sweep('firstrun', (c) async {
    await _pump(c, FirstRunPage(telemetryOn: true, onContinue: () {}));
    await _settle(c.tester);
    await c.shot('');
    await c.end('');
  });

  _sweep('updateprompt', (c) async {
    final svc = await _updates(c.tester);
    final state = AppState(settings: Settings());
    addTearDown(state.dispose);
    await _pump(c, UpdatePromptHost(state: state, service: svc, busy: () => false, settle: const Duration(milliseconds: 10),
        child: const Scaffold(body: SizedBox.expand())));
    state.ready = true;
    state.clipSelectionChanged();
    await c.tester.pump(const Duration(milliseconds: 50));
    await _settle(c.tester);
    await c.shot('');
    // Its text shows: on a phone the dialog is a sheet as tall as its content, buttons in one row.
    final body = c.tester.getRect(find.textContaining('Updating is up to you'));
    expect(body.height, greaterThan(10));
    expect(body.bottom, lessThanOrEqualTo(c.tester.getRect(find.byKey(const ValueKey('update-never'))).top));
  });

  // What's new: the sheet after an update (the real changelog's 1.0.1 entry, the longest) and the page.
  Future<String> changelog(String _) async => File('assets/CHANGELOG.md').readAsStringSync();
  _sweep('whatsnew-sheet', (c) async {
    await _pump(c, const Scaffold(body: SizedBox.expand()));
    unawaited(showWhatsNew(_navCtx(c.tester), Settings(), WhatsNewDue.show, version: '1.0.1-alpha.1', load: changelog));
    await _settle(c.tester);
    await c.shot('');
    // Its last button clears the system navigation bar, and the title stays above the buttons.
    final close = find.byKey(const ValueKey('whats-new-close'));
    await c.tester.ensureVisible(close);
    await _settle(c.tester);
    expect(c.tester.getRect(close).bottom, lessThanOrEqualTo(c.size.size.height - c.size.pad.bottom));
    expect(c.tester.getRect(find.text("What's new in v1.0.1-alpha.1")).bottom,
        lessThanOrEqualTo(c.tester.getRect(close).top));
    await c.end('');
  });
  _sweep('whatsnew', (c) async {
    await _pump(c, WhatsNewPage(load: changelog));
    await _settle(c.tester);
    await c.shot('');
    await c.end('');
  });

  // --- Settings ---
  for (final sec in SettingsSection.values) {
    _sweep('settings-${sec.name}', (c) async {
      // Collaboration is behind its flag: on for its own sweep.
      if (sec == SettingsSection.collab) {
        CollabFlag.debugOverride = true;
        addTearDown(() => CollabFlag.debugOverride = null);
      }
      final t = await _telemetry(c.tester);
      Telemetry.current = t;
      addTearDown(() => Telemetry.current = null);
      final svc = await _updates(c.tester);
      UpdateService.running = svc;
      addTearDown(() => UpdateService.running = null);
      await _pump(c, SettingsPage(settings: Settings(), initial: sec));
      await _settle(c.tester);
      if (c.size.size.width < 700) {
        await c.tester.scrollUntilVisible(find.text(sec.title), 200, scrollable: find.descendant(of: find.byKey(const ValueKey('settings-list')), matching: find.byType(Scrollable)).first);
        await c.tester.tap(find.text(sec.title).first);
        await _settle(c.tester);
      }
      // Every folded group opened (2026-12-10), so its rows are checked too.
      for (final card in sec.cards) {
        if (find.byKey(ValueKey('fold-${card.name}'), skipOffstage: false).evaluate().isNotEmpty) continue;
        final heading = find.byKey(ValueKey('group-${card.name}'));
        if (heading.evaluate().isEmpty) continue;
        await c.tester.ensureVisible(heading.first);
        await c.tester.tap(heading.first);
        await _settle(c.tester);
      }
      await c.shot('');
      await c.end('');
    });
  }
  _sweep('settings-list', (c) async {
    await _pump(c, SettingsPage(settings: Settings()));
    await _settle(c.tester);
    await c.shot('');
    await c.end('');
  });
  _sweep('privacy', (c) async {
    final t = await _telemetry(c.tester);
    Telemetry.current = t;
    addTearDown(() => Telemetry.current = null);
    await _pump(c, PrivacyPage(deps: SettingsDeps(settings: Settings())));
    await _settle(c.tester);
    await c.shot('');
    await c.end('');
  });

  // --- Benchmark ---
  _sweep('bench', (c) async {
    await _pump(c, BenchmarkScreen(runner: StressRunner(backend: FakeStress(), readDeviceName: () async => 'Samsung SM-S906B'),
        saveJson: (_) async => true, share: (_) async => true, plugins: const [_lead, _fuzz]));
    await _settle(c.tester);
    await c.shot('idle');
    await c.tester.tap(find.byKey(const ValueKey('bench-quick')));
    await _settle(c.tester);
    await c.shot('results');
    // A scenario row and the raw numbers open.
    final raw = find.byKey(const ValueKey('bench-raw-toggle'));
    await Scrollable.ensureVisible(raw.evaluate().single, alignment: 0.5);
    await _settle(c.tester);
    await c.tester.tap(raw);
    await _settle(c.tester);
    final row = find.byKey(const ValueKey('bench-scn-song32_heavy-false'));
    await Scrollable.ensureVisible(row.evaluate().single, alignment: 0.5);
    await _settle(c.tester);
    await c.tester.tap(row);
    await _settle(c.tester);
    await c.shot('open');
    await c.end('results');
  });
  for (final part in const ['devices', 'sends']) {
    _sweep('bench-part-$part', (c) async {
      await _pump(c, BenchmarkScreen(runner: StressRunner(backend: FakeStress()), saveJson: (_) async => true,
          share: (_) async => true));
      await c.tester.tap(find.byKey(const ValueKey('bench-quick')));
      await _settle(c.tester);
      final bar = find.byKey(ValueKey('bench-part-$part'));
      await Scrollable.ensureVisible(bar.evaluate().single, alignment: 0.5);
      await _settle(c.tester);
      await c.tester.tap(bar);
      await _settle(c.tester);
      await c.shot('');
      await c.end('');
    });
  }
  for (final t in const [_lead, _fuzz]) {
    _sweep('bench-plugin-${t.kind}', (c) async {
      await _pump(c, PluginBenchScreen(target: t, runner: ComponentBenchRunner(backend: FakeComponentBench())));
      await _settle(c.tester);
      await c.shot('');
      final curves = find.byKey(const ValueKey('pbench-curves-toggle'));
      await Scrollable.ensureVisible(curves.evaluate().single, alignment: 0.5);
      await _settle(c.tester);
      await c.tester.tap(curves);
      await _settle(c.tester);
      await c.end('curves');
    });
  }
  _sweep('bench-running', (c) async {
    await _pump(c, BenchmarkScreen(runner: StressRunner(backend: _HangStress()), saveJson: (_) async => true,
        share: (_) async => true));
    await c.tester.tap(find.byKey(const ValueKey('bench-quick')));
    await c.tester.pump(const Duration(milliseconds: 600));
    await c.tester.pump(const Duration(milliseconds: 600));
    await c.shot('');
  });

  // --- feedback, background hint ---
  _sweep('feedback', (c) async {
    final t = await _telemetry(c.tester);
    await _pump(c, const Scaffold(body: SizedBox.expand()));
    unawaited(showFeedbackSheet(_navCtx(c.tester), t));
    await _settle(c.tester);
    await c.shot('');
    // A sheet's last button clears the system navigation bar.
    final send = find.text('Send');
    await c.tester.ensureVisible(send);
    await _settle(c.tester);
    expect(c.tester.getRect(send).bottom, lessThanOrEqualTo(c.size.size.height - c.size.pad.bottom));
    await c.end('');
  });

  // The latency sheet (#236) on Bluetooth with a learned suggestion and a re-check: every card at once; and the page.
  Future<AppState> latencyState(WidgetTester tester) async {
    var outMs = 20.0;
    final s = AppState(settings: Settings(), audioRoute: FakeRoute(const AudioRouteInfo(output: buds, input: mic)));
    s.latency.readDevice = () => lat.device(outMs: outMs);
    Future<void> settle() async {
      for (var i = 0; i < LatencyComp.settleRuns; i++) {
        await tester.runAsync(() => s.latency.refresh()); // the timestamps settle
      }
    }

    await settle();
    s.latency.setOutputTotalMs(212);
    outMs = 60;
    await settle();
    for (var i = 0; i < 3; i++) {
      s.latency.learnFromTake(List.filled(10, 18.0));
    }
    addTearDown(s.dispose);
    return s;
  }

  _sweep('latency-sheet', (c) async {
    final s = await latencyState(c.tester);
    BluetoothSettings.current = _FitBluetooth();
    addTearDown(() => BluetoothSettings.current = const NoBluetoothSettings());
    await _pump(c, const Scaffold(body: SizedBox.expand()));
    unawaited(showLatencySheet(_navCtx(c.tester), s, settings: () {}));
    await _settle(c.tester);
    expect(find.byKey(const ValueKey('latency-suggestion')), findsOneWidget);
    expect(find.byKey(const ValueKey('latency-recheck')), findsOneWidget);
    await c.shot('');
    final last = find.byKey(const ValueKey('latency-sheet-settings'));
    await c.tester.ensureVisible(last);
    await _settle(c.tester);
    expect(c.tester.getRect(last).bottom, lessThanOrEqualTo(c.size.size.height - c.size.pad.bottom));
    await c.end('');
  });
  _sweep('latency-page', (c) async {
    final s = await latencyState(c.tester);
    await _pump(c, LatencyPage(state: s));
    await _settle(c.tester);
    await c.shot('');
    await c.end('');
  });

  // --- music video (no engine) ---
  for (final tab in VideoTab.values) {
    _sweep('video-${tab.name}', (c) async {
      clearVideoTextCache();
      final s = AppState(settings: Settings());
      addTearDown(s.dispose);
      s.project = videoTestSong()..musicVideo = _video().toJson();
      await _pump(c, const Scaffold(body: SizedBox.expand()));
      unawaited(showMusicVideoSheet(_navCtx(c.tester), s));
      await _settle(c.tester);
      final lane = find.byKey(const ValueKey('video-lane-shot-s2'));
      if (lane.evaluate().isNotEmpty) await c.tester.tap(lane.first, warnIfMissed: false);
      await c.tester.tap(find.byKey(ValueKey('video-tab-${tab.name}')).first);
      await _settle(c.tester);
      await c.shot('');
      await c.end('');
    });
  }
  _sweep('video-editor', (c) async {
    clearVideoTextCache();
    final s = AppState(settings: Settings());
    addTearDown(s.dispose);
    s.project = videoTestSong();
    await _pump(c, Scaffold(body: MusicVideoEditorPage(state: s, doc: _video())));
    await _settle(c.tester);
    await c.shot('');
  });

  // --- device UIs (no engine) ---
  for (final id in ['org.caw.synth.flagship', 'org.caw.drums', 'org.caw.eq', 'org.caw.compressor', 'org.caw.reverb.pro',
    'org.caw.multiband', 'org.caw.delay.pro']) {
    _sweep('device-${id.substring(8)}', (c) async {
      final s = stateWith(id, make: PreviewState.new);
      addTearDown(s.dispose);
      await _pump(c, const Scaffold(body: SizedBox.expand()));
      openDevice(_navCtx(c.tester), s, id);
      await _settle(c.tester);
      await c.shot('');
      await c.end('');
    });
  }
  _sweep('fxbrowser', (c) async {
    final s = await _engineState(c.tester);
    await c.tester.runAsync(s.refreshNativeCatalog);
    // Two installed plug-ins: one file loaded (an effect and an instrument), one not loaded yet.
    final acme = PluginFile(path: '/plugins/Acme.clap', format: PluginFormat.clap, size: 2, modified: 2);
    final lib = PluginLibrary(cache: PluginCache(null), load: (path, {required format, required trust, sha256}) async =>
        PluginLoadResult(ok: true, sha256: 'ab', plugins: const [
          LoadedPlugin(id: 'com.acme.delay', name: 'Acme Delay', role: 'effect', format: 'clap'),
          LoadedPlugin(id: 'com.acme.synth', name: 'Acme Synth', role: 'instrument', format: 'clap'),
        ]));
    addTearDown(lib.dispose);
    lib.files = [
      PluginFile(path: '/plugins/Fresh Verb.clap', format: PluginFormat.clap, size: 1, modified: 1),
      // A VST3 bundle tagged from its moduleinfo.json sub categories.
      PluginFile(path: '/plugins/Echo Pro.vst3', format: PluginFormat.vst3, size: 1, modified: 1,
          classes: const [ModuleClass(name: 'Echo Pro', subCategories: ['Fx', 'Delay', 'Spatial'])]),
      acme,
    ];
    await lib.loadFile(acme, NativeComponentTrust.trusted);
    s.plugins = lib;
    await _pump(c, const Scaffold(body: SizedBox.expand()));
    unawaited(showAssetPicker(_navCtx(c.tester), s, kinds: {AssetKind.nativeEffect}));
    await _settle(c.tester);
    await c.shot('');
    await c.end('');
    // A search that finds nothing.
    await c.tester.enterText(find.byKey(const ValueKey('fx-browser-search')), 'zzzz');
    await _settle(c.tester);
    await c.shot('nomatch');
    // The tag editor, from a plug-in row's hold menu, with a tag of the user's own.
    await c.tester.enterText(find.byKey(const ValueKey('fx-browser-search')), 'echo');
    await _settle(c.tester);
    await c.tester.longPress(find.text('Echo Pro'));
    await _settle(c.tester);
    await c.tester.tap(find.byKey(const ValueKey('menu-item-Edit tags…')));
    await _settle(c.tester);
    await c.tester.enterText(find.byKey(const ValueKey('tag-add-field')), 'tape echo');
    await c.tester.tap(find.byKey(const ValueKey('tag-add')));
    await _settle(c.tester);
    await c.shot('tags');
  }, engine: true);

  // --- Files with a library (no engine) ---
  _sweep('files', (c) async {
    final root = Directory.systemTemp.createTempSync('caw-fit-files');
    addTearDown(() => root.deleteSync(recursive: true));
    final storage = ProjectStorage(root);
    late AppState s;
    await c.tester.runAsync(() async {
      for (final (id, name, n) in [('alpha', 'Alpha jam', 3), ('beta', 'Beta sketch with a rather long name', 2),
        ('gamma', 'Old gamma', 1)]) {
        File('${root.path}/$id.json').writeAsStringSync(jsonEncode(ProjectDoc(id: id, name: name, bpm: 120, layers: [
          for (var i = 0; i < n; i++) LayerDoc(id: 'l$i', name: 'T$i', color: i),
        ]).toJson()));
      }
      await storage.setLastOpened('alpha');
      s = AppState();
      await s.openStorage(storage);
      final folder = storage.library.createFolder('Drafts');
      storage.library.moveProjects(['gamma'], folder.id);
      await storage.library.refresh();
    });
    addTearDown(s.dispose);
    await _pump(c, SectionScope(controller: SectionController(),
        child: Scaffold(body: FileManagerScreen(state: s, folder: 'projects'))));
    await _settle(c.tester);
    await c.shot('projects');
    final beta = find.text('Beta sketch with a rather long name');
    if (beta.evaluate().isNotEmpty) {
      await c.tester.longPress(beta.first);
      await _settle(c.tester);
      await c.shot('select');
    }
  });

  // --- Files › Samples (#229): linked folders' samples with filters and the preview strip (no engine) ---
  _sweep('samples', (c) async {
    final s = AppState(settings: Settings());
    addTearDown(s.dispose);
    s.audioIo = FakeAudioIo();
    s.samplePreview = FakePreview();
    final lib = SampleLibrary(access: FakeFolderAccess());
    s.sampleLibrary = lib;
    SampleEntry e(String rel, {double? bpm, MusicalKey? key, SampleKind? kind, SampleInstrument? inst, double secs = 2,
            ValueSource from = ValueSource.name}) =>
        SampleEntry(root: 'lf1', rel: rel)
          ..bpm = bpm
          ..bpmFrom = bpm == null ? null : from
          ..key = key
          ..keyFrom = key == null ? null : from
          ..kind = kind
          ..instrument = inst
          ..seconds = secs;
    lib.debugSet(LinkedFolder(id: 'lf1', name: 'My sample library with a long name', location: '/lib'), [
      e('Loops/Drums/Amen break chopped and resampled 174bpm.wav', bpm: 174, kind: SampleKind.loop, inst: SampleInstrument.drums, secs: 5.52),
      e('Loops/Keys/Rhodes chords Am 92bpm.wav', bpm: 92, key: const MusicalKey(9, minor: true), kind: SampleKind.loop, secs: 10.4),
      e('Loops/Pads/Warm.wav', bpm: 120, key: const MusicalKey(6, minor: true), kind: SampleKind.loop, from: ValueSource.detected, secs: 64),
      e('One shots/Kick 01.wav', kind: SampleKind.oneShot, inst: SampleInstrument.kick, secs: 0.42),
      e('One shots/Snare Tight.wav', kind: SampleKind.oneShot, inst: SampleInstrument.snare, secs: 0.3),
    ]);
    await _pump(c, SectionScope(controller: SectionController(),
        child: Scaffold(body: FileManagerScreen(state: s, folder: 'samples'))));
    await _settle(c.tester);
    await c.shot('');
  });

  // --- Arrange with a tempo map, signature changes, sections and a marker (#207; no engine) ---
  _sweep('arrange-tempo', (c) async {
    final s = AppState(settings: Settings());
    addTearDown(s.dispose);
    s.project = tempoSong();
    await _pump(c, Scaffold(body: ListenableBuilder(listenable: s, builder: (_, _) => ArrangerScreen(state: s))));
    await _settle(c.tester);
    await c.shot('');
  });

  // Freeze (1.0.5, #209): a frozen track's snowflake on its header, then its dimmed devices in the focus view.
  _sweep('arrange-frozen', (c) async {
    final s = AppState(settings: Settings());
    addTearDown(s.dispose);
    final p = ProjectDoc(id: 'p', name: 'Frozen', bpm: 120, assets: [
      AudioAssetDoc(id: 'fz', path: '/abs/frozen_a.wav', name: 'Frozen · Lead', seconds: 8, channels: 2,
          sourceRate: 48000),
    ], layers: [
      LayerDoc(id: 'a', name: 'A frozen lead with a long name', color: 1,
          instrument: ComponentUseDoc('org.caw.synth.flagship'), components: [ComponentUseDoc('org.caw.delay.pro')]),
      LayerDoc(id: 'b', name: 'Bass', color: 2, instrument: ComponentUseDoc('org.caw.synth.flagship')),
    ]);
    p.layers.first
      ..frozenAsset = 'fz'
      ..frozenContext = p.freezeContext;
    s.project = p;
    final sections = SectionController();
    addTearDown(sections.dispose);
    await _pump(c, SectionScope(controller: sections, child: Scaffold(body: ListenableBuilder(listenable: s,
        builder: (_, _) => ArrangerScreen(state: s)))));
    await _settle(c.tester);
    await c.shot('');
    sections.focusLayer('a');
    await _settle(c.tester);
    await c.shot('devices');
  });

  // Automation lanes open under a track (#230): curves, the tool row, a selection box, and the Automate picker.
  _sweep('arrange-automation', (c) async {
    final s = AppState(settings: Settings());
    addTearDown(s.dispose);
    s.componentCatalog.set(const [NativeComponentInfo(id: 'org.caw.chorus', name: 'Chorus with a long name',
        role: 'effect', builtin: true, parameters: [
          ComponentParameterInfo(id: 'mix', name: 'Mix', defaultValue: 0.5, min: 0, max: 1),
          ComponentParameterInfo(id: 'rate', name: 'Rate of the modulation', defaultValue: 1, min: 0.1, max: 8),
        ])]);
    s.project = ProjectDoc(id: 'p', name: 'Lanes', layers: [
      LayerDoc(id: 'a', name: 'Keys with a long name', color: 0, components: [ComponentUseDoc('org.caw.chorus')],
          showLanes: true, automation: [
        AutomationLaneDoc(target: 'volume', points: [
          AutomationPointDoc(step: 0, value: 0.2, curve: AutomationCurve.slow),
          AutomationPointDoc(step: 16, value: 1, curve: AutomationCurve.sCurve, tension: 0.5),
          AutomationPointDoc(step: 32, value: 0.5, curve: AutomationCurve.step),
          AutomationPointDoc(step: 48, value: 0.9),
        ]),
        AutomationLaneDoc(target: 'pan', height: 90, points: [AutomationPointDoc(step: 0, value: 0)]),
      ]),
    ]);
    s.project.automation.add(ProjectAutomationLaneDoc(targetType: 'component', target: 'rate', layerId: 'a',
        component: 0, points: [AutomationPointDoc(step: 0, value: 1), AutomationPointDoc(step: 64, value: 6)]));
    s.project.recentAutomation.add(automationKey('component', 'rate', layerId: 'a', component: 0));
    await _pump(c, Scaffold(body: ListenableBuilder(listenable: s, builder: (_, _) => ArrangerScreen(state: s))));
    await _settle(c.tester);
    await c.shot('');
    final add = find.byKey(const ValueKey('lane-add-a'));
    if (add.evaluate().isNotEmpty) {
      await c.tester.tap(add.first);
      await _settle(c.tester);
      await c.shot('picker');
    }
  });

  // Take lanes open under two tracks (#209, comping): a MIDI clip's three takes with a comp, an audio clip's two
  // with a comp and its crossfade, and a lane's hold menu.
  _sweep('arrange-take-lanes', (c) async {
    final s = AppState(settings: Settings());
    addTearDown(s.dispose);
    const take = '---\nkind: pattern\nlength: 16\n---\n0 C4 2 1\n4 E4 2 0.8\n8 G4 2 0.7\n12 C5 2 0.9\n';
    s.project = ProjectDoc(id: 'p', name: 'Takes', bpm: 120, modules: [
      for (final id in ['t1', 't2', 't3', 'comp']) ModuleDoc(id: id, name: id == 'comp' ? 'Comp' : 'Take with a long name $id', source: take),
    ], assets: [
      for (final id in ['a1', 'a2']) AudioAssetDoc(id: id, path: '/abs/$id.wav', name: 'Vocal take $id', seconds: 4,
          channels: 1, sourceRate: 48000, recorded: true),
    ], layers: [
      LayerDoc(id: 'm', name: 'Keys with a long name', color: 0, showTakes: true, clips: [
        ClipDoc(id: 'c1', patternId: 'comp', startSteps: 0, lengthSteps: 16, takes: ['t1', 't2', 't3'],
            comp: [const CompPartDoc('t1', 0), const CompPartDoc('t3', 6)]),
      ]),
      LayerDoc(id: 'v', name: 'Vocal', color: 2, showTakes: true, input: AudioInputDoc(), audioClips: [
        AudioClipDoc(id: 'ac1', assetId: 'a1', startSteps: 4, lengthSeconds: 3, takes: ['a1', 'a2'],
            comp: [const CompPartDoc('a1', 0), const CompPartDoc('a2', 1.5)]),
      ]),
    ]);
    s.audioIo = FakeAudioIo();
    await _pump(c, Scaffold(body: ListenableBuilder(listenable: s, builder: (_, _) => ArrangerScreen(state: s))));
    await _settle(c.tester);
    await c.shot('');
    final name = find.byKey(const ValueKey('take-name-m-1'));
    if (name.evaluate().isNotEmpty) {
      await c.tester.longPress(name.first);
      await _settle(c.tester);
      await c.shot('menu');
    } else {
      c.errors.add('the take lanes\' headers aren\'t there');
      c.all.add(c.errors.last);
    }
  });

  // The sample editor (batch 1.0.4) in the focus view's Clip tab, with Slice to MIDI's panel open.
  _sweep('arrange-sample-editor', (c) async {
    final s = AppState(settings: Settings());
    addTearDown(s.dispose);
    s.project = ProjectDoc(id: 'p', name: 'Audio', bpm: 120, assets: [
      AudioAssetDoc(id: 'a1', path: '/abs/beat.wav', name: 'A drum loop with a long file name', seconds: 4,
          channels: 2, sourceRate: 44100),
    ], layers: [
      LayerDoc(id: 't1', name: 'Beat', color: 2, input: AudioInputDoc(), audioClips: [
        AudioClipDoc(id: 'c1', assetId: 'a1', startSteps: 4, lengthSeconds: 3, offsetSeconds: 0.5, fadeIn: 0.3,
            fadeOut: 0.6, loop: true, loopStart: 1, loopEnd: 2.5, stretchRatio: 1.25),
      ]),
    ]);
    s.audioIo = FakeAudioIo();
    s.audioAnalysis = FakeAudioAnalysis();
    final sections = SectionController();
    addTearDown(sections.dispose);
    await _pump(c, SectionScope(controller: sections, child: Scaffold(body: ListenableBuilder(listenable: s,
        builder: (_, _) => ArrangerScreen(state: s)))));
    s.selectAudioClip(s.project.layers.first, s.project.layers.first.audioClips.first);
    sections.focusClip('t1');
    await _settle(c.tester);
    await c.shot('');
    final slice = find.byKey(const ValueKey('sample-tool-slice'));
    if (slice.evaluate().isNotEmpty) {
      await c.tester.ensureVisible(slice);
      await _settle(c.tester);
      await c.tester.tap(slice);
      await _settle(c.tester);
      await c.shot('slice');
    } else {
      c.errors.add('the sample editor\'s tool row isn\'t there');
      c.all.add(c.errors.last);
    }
  });

  // --- engine screens: Shell sections, mixer, export ---
  _sweep('shell-arrange', (c) async {
    final s = await _engineState(c.tester);
    await _pump(c, Shell(state: s));
    await _settle(c.tester);
    await c.shot('');
  }, engine: true);
  _sweep('shell-build', (c) async {
    final s = await _engineState(c.tester);
    final doc = CppComponentDoc.blankEffect(id: 'cpp1', name: 'Fuzz');
    s.project.cppComponents.add(doc);
    await _pump(c, Shell(state: s));
    _sections(c.tester).openBuild(BuildTab(BuildTabKind.cpp, doc.componentId));
    await _settle(c.tester);
    await c.shot('cpp');
    _sections(c.tester).openBuild(BuildTab(BuildTabKind.pattern, s.project.modules.firstWhere((m) => s.isPattern(m.id)).id));
    await _settle(c.tester);
    await c.shot('roll');
  }, engine: true);
  _sweep('shell-files', (c) async {
    final s = await _engineState(c.tester);
    await _pump(c, Shell(state: s));
    _sections(c.tester).show(Section.files);
    await _settle(c.tester);
    await c.shot('');
  }, engine: true);
  _sweep('shell-focus', (c) async {
    final s = await _engineState(c.tester, distortion: true);
    await _pump(c, Shell(state: s));
    _sections(c.tester).focusLayer(s.project.layers.first.id);
    await _settle(c.tester);
    await c.shot('');
  }, engine: true);
  _sweep('hint', (c) async {
    final s = AppState(settings: Settings());
    addTearDown(s.dispose);
    s.project = ProjectDoc(id: 'p', name: 'P');
    s.audioIo = FakeAudioIo();
    final b = BackgroundPlayback(s, FakePlaybackService());
    addTearDown(b.dispose);
    await _pump(c, Scaffold(body: BackgroundHintFeedback(playback: b, child: const SizedBox.expand())));
    b.hint.value = true;
    await _settle(c.tester);
    await c.shot('');
  });
  _sweep('mixer', (c) async {
    final s = await _engineState(c.tester);
    await _pump(c, Scaffold(body: MixerCard(state: s, onClose: () {})));
    await _settle(c.tester);
    await c.shot('');
  }, engine: true);
  _sweep('export', (c) async {
    final s = await _engineState(c.tester);
    await _pump(c, const Scaffold(body: SizedBox.expand()));
    unawaited(showExportPage(_navCtx(c.tester), s));
    await _settle(c.tester);
    await c.shot('');
    await c.end('');
  }, engine: true);
}
