// Engine integration over dart:ffi: needs CAW_LIB pointing at a desktop build of the engine library (CI sets it).
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:caw/engine/engine.dart';
import 'package:caw/engine/execution.dart';
import 'package:caw/model/pattern_templates.dart';
import 'package:caw/model/project.dart';
import 'package:caw/model/song_export.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final lib = Platform.environment['CAW_LIB'];
  final skip = lib == null || lib.isEmpty ? 'set CAW_LIB to the built engine library' : null;

  test('project sync, pattern results and render work through the C API', () async {
    final kick = PatternTemplate('kick', '---\nkind: pattern\nname: Kick\nlength: 4\n---\n0 C2 1 1\n');
    final e = Engine.create();
    final p = ProjectDoc(id: 'p', name: 'T', modules: [
      ModuleDoc(id: 'k', name: 'Kick', source: kick.source),
      ModuleDoc(id: 'x', name: 'Broken', source: 'sin('),
    ], layers: [
      LayerDoc(id: 'l', name: 'Kick', color: 0, instrument: ComponentUseDoc('org.caw.drums'), patternId: 'k'),
    ]);
    final result = await e.setProject(p.toEngineJson());
    expect(result['k']!.ok, isTrue);
    expect(result['k']!.isPattern, isTrue);
    expect(result['k']!.name, 'Kick');
    expect(result['x']!.ok, isFalse, reason: 'not a pattern: the .caw sound modules are gone (#160)');
    expect(result['x']!.line, 1);
    e.play();
    final m = e.meters();
    expect(m.loopLength, greaterThan(0));
    e.dispose();

    final dir = await Directory.systemTemp.createTemp('caw');
    final out = '${dir.path}/loop.wav';
    p.modules.removeLast();
    final job = RenderJob.start(RenderRequest(projectJson: p.toEngineJson(), kind: ExportKind.loop, outPath: out));
    expect(await job.result, isNull);
    final bytes = await File(out).readAsBytes();
    // 4 bars at 140 BPM, 48 kHz, stereo 24-bit: 329143 frames * 6 bytes plus headers.
    expect(bytes.length, greaterThan(329143 * 6));
    expect(String.fromCharCodes(bytes.sublist(0, 4)), 'RIFF');
    await dir.delete(recursive: true);
  }, skip: skip);

  test('native component loading requires an explicit trust choice', () async {
    final engine = Engine.create();
    late final NativeComponentLoadResult blocked;
    try {
      blocked = await engine.loadNativeComponent(
        artifactPath: '/not/opened/while/blocked.so',
        expectedComponentId: 'org.caw.tests.blocked',
        trust: NativeComponentTrust.blocked,
      );
    } catch (error, stack) {
      fail('Blocked native component load threw: $error\\n$stack');
    }
    expect(blocked.ok, isFalse);
    expect(blocked.error, contains('blocked'), reason: 'Blocked result: ${blocked.error}');
    // A blocked component is never listed; only the engine's built-in Library components are.
    final listed = await engine.nativeComponents();
    expect(listed.where((c) => c.id == 'org.caw.tests.blocked'), isEmpty);
    expect(listed.every((c) => c.builtin), isTrue);

    // Isolated is compiled in (CAW_ISOLATED_HOST): a missing file passes the trust gate and fails at the pre-load
    // scan's read, never as "Isolated is not part of this build". This proves the option only: the engine reads the
    // file before it looks for the host, so a real start of the host is engine/tests/isolated_module_test.cpp's
    // isolated_module_loads_through_the_engine (a real component, Isolated, through the C API).
    final isolated = await engine.loadNativeComponent(
      artifactPath: '/not/opened/while/isolated.so',
      expectedComponentId: 'org.caw.tests.isolated',
      trust: NativeComponentTrust.isolated,
    );
    expect(isolated.ok, isFalse);
    expect(isolated.errorCode, isNot(2), reason: 'Isolated must be compiled in: ${isolated.error}');  // IsolationUnavailable
    expect(isolated.error, contains('could not read the file'), reason: 'Isolated result: ${isolated.error}');

    final pending = engine.loadNativeComponent(
      artifactPath: '/not/opened/while/dispose-is-pending.so',
      expectedComponentId: 'org.caw.tests.dispose',
      trust: NativeComponentTrust.blocked,
    );
    engine.dispose();
    final afterDisposeRequest = await pending;
    expect(afterDisposeRequest.ok, isFalse);
    expect(afterDisposeRequest.error, contains('blocked'), reason: 'Disposed-engine result: ${afterDisposeRequest.error}');
  }, skip: skip);

  test('plug-in hosting is in the engine: a plug-in file loads only under an explicit trust, Isolated included', () async {
    final engine = Engine.create();
    final blocked = await engine.loadPlugin('/not/opened/while/blocked.clap',
        format: PluginFormat.clap, trust: NativeComponentTrust.blocked);
    expect(blocked.ok, isFalse);
    expect(blocked.errorCode, 1, reason: 'CAW_PLUGIN_ERROR_BLOCKED: ${blocked.error}');
    for (final format in PluginFormat.values) {
      for (final trust in [NativeComponentTrust.isolated, NativeComponentTrust.trusted]) {
        final path = format == PluginFormat.clap ? '/not/there/missing.clap' : '/not/there/missing.vst3';
        final r = await engine.loadPlugin(path, format: format, trust: trust);
        expect(r.ok, isFalse);
        expect(r.plugins, isEmpty);
        // Not "built without plug-in hosting" (12) nor "Isolated not part of this build" (2): the file itself fails
        // (4). The file is read before the host is looked for, so this does not prove the host is found.
        expect(r.errorCode, 4, reason: '${format.name} ${trust.name}: ${r.error}');
        expect(r.error, contains('could not read the plug-in'));
      }
    }
    expect(await engine.pluginIdle(), 0, reason: 'no plug-ins loaded: nothing changed (-1 would be no hosting)');
    final unloaded = await engine.unloadPlugin('/not/there/missing.clap');
    expect(unloaded['ok'], isFalse);
    expect(unloaded['errorCode'], 15, reason: 'CAW_PLUGIN_ERROR_NOT_LOADED: $unloaded');
    final scan = await engine.scanPlugin('/not/there/missing.clap', format: PluginFormat.clap);
    expect(scan.ok, isFalse);
    engine.dispose();
  }, skip: skip);

  test('a project cannot use a native component before an explicit trust load', () async {
    final engine = Engine.create();
    await expectLater(
      engine.setProject('{"caw_project":1,"master_components":["org.caw.tests.not-loaded"]}'),
      throwsA(predicate((error) => error is StateError && error.message.contains('not loaded'))),
    );
    engine.dispose();
  }, skip: skip);

  test('device MIDI (API 15): bytes and UMP words reach a track, an unknown track takes none, nothing drops', () async {
    final e = Engine.create();
    final p = ProjectDoc(id: 'p', name: 'T', layers: [LayerDoc(id: 'l', name: 'Keys', color: 0)])
      ..layers.first.instrument = ComponentUseDoc('org.caw.synth.flagship', {});
    await e.setProject(p.toEngineJson());
    final now = e.midiClockNs;
    expect(now, greaterThan(0));
    expect(e.midiBytes('l', [0x90, 60, 100, 0xA0, 60, 50, 0xC0, 3], now), 3);
    expect(e.midiUmp('l', [0x00200000, 0x40903C00, 0xFFFF0000], now), 1, reason: 'the JR timestamp is skipped');
    expect(e.midiBytes('nope', [0x90, 60, 100], 0), 0);
    e.setMidiOptions(mpe: true, bendRange: 12);
    e.midiRelease();
    expect(e.midiDropped, 0);
    expect(e.positionAt(now), -1, reason: 'stopped');
    e.dispose();
  }, skip: skip);

  test('an instrument plays the notes of a pattern, and a broken pattern says where', () async {
    final line = patternTemplates.firstWhere((t) => t.file == 'acid-line.caw');
    final p = ProjectDoc(id: 'p', name: 'T', modules: [
      ModuleDoc(id: 'n', name: 'Line', source: line.source),
      ModuleDoc(id: 'b', name: 'Broken', source: '---\nkind: pattern\n---\n0 H2 1'),
    ], layers: [
      LayerDoc(id: 'l', name: 'Acid', color: 0, instrument: ComponentUseDoc('org.caw.synth.flagship'), patternId: 'n'),
    ]);
    final e = Engine.create();
    final result = await e.setProject(p.toEngineJson());
    expect(result['n']!.ok, isTrue);
    expect(result['n']!.isPattern, isTrue);
    expect(result['n']!.noteCount, 11);
    expect(result['b']!.ok, isFalse);
    expect(result['b']!.line, 4);
    e.dispose();
    p.modules.removeLast();
    final dir = await Directory.systemTemp.createTemp('caw');
    final midiOut = '${dir.path}/acid.mid';
    final midiSource = line.source;
    final midiPath = midiOut;
    const midiBpm = 140.0;
    const midiBeatsPerBar = 4;
    final midiError = await Isolate.run(() => Engine.exportPattern(midiSource, midiPath, bpm: midiBpm, beatsPerBar: midiBeatsPerBar));
    expect(midiError, isNull);
    final midiBytes = await File(midiOut).readAsBytes();
    expect(String.fromCharCodes(midiBytes.sublist(0, 4)), 'MThd');
    final out = '${dir.path}/acid.wav';
    final job = RenderJob.start(RenderRequest(projectJson: p.toEngineJson(), kind: ExportKind.loop, outPath: out));
    expect(await job.result, isNull);
    expect(await File(out).length(), greaterThan(100000));
    await dir.delete(recursive: true);
  }, skip: skip);

  test('a C++ instrument plays a track\'s notes, takes knob moves live and exports', () async {
    final e = Engine.create();
    final list = await e.nativeComponents();
    final synth = list.firstWhere((c) => c.id == 'org.caw.synth.flagship');
    expect(synth.builtin, isTrue);
    expect(synth.role, 'instrument');
    expect(synth.isInstrument, isTrue);
    expect(list.where((c) => c.id == 'org.caw.chorus').single.isInstrument, isFalse);
    final p = ProjectDoc(id: 'p', name: 'T', modules: [
      ModuleDoc(id: 'n', name: 'Line', source: '---\nkind: pattern\nname: Line\nlength: 16\n---\n0 C3 4 1\n4 G3 4 0.8\n'),
    ], layers: [
      LayerDoc(id: 'l', name: 'Synth', color: 0, patternId: 'n')..setInstrument('org.caw.synth.flagship'),
    ]);
    p.layers.single.instrument!.params['flt1_cutoff'] = 900;
    final result = await e.setProject(p.toEngineJson(playableComponents: {'org.caw.synth.flagship'}));
    expect(result['n']!.ok, isTrue);
    expect(e.setComponentParam('l', ProjectDoc.instrumentIndex, 'flt1_cutoff', 1500), isTrue);
    expect(e.setComponentParam('l', 0, 'flt1_cutoff', 1500), isFalse, reason: 'index 0 names the inserts, which are empty');
    expect(e.setComponentBypass('l', ProjectDoc.instrumentIndex, false), isTrue);
    expect(e.componentStates('l').keys, contains(ProjectDoc.instrumentIndex));
    // Display data (#173): Flagship publishes none; there is no insert 0.
    final shown = Float32List(16);
    expect(e.componentDisplay('l', ProjectDoc.instrumentIndex, shown), 0);
    expect(e.componentDisplay('l', 0, shown), -1);
    e.dispose();
    final dir = await Directory.systemTemp.createTemp('caw');
    final out = '${dir.path}/synth.wav';
    final job = RenderJob.start(RenderRequest(projectJson: p.toEngineJson(), kind: ExportKind.loop, outPath: out));
    expect(await job.result, isNull);
    final bytes = await File(out).readAsBytes();
    expect(bytes.length, greaterThan(100000));
    // Not silent: some 32-bit or 16-bit sample past the header is non-zero.
    expect(bytes.skip(1000).any((b) => b != 0), isTrue);
    await dir.delete(recursive: true);
  }, skip: skip);

  test('every track meter in one call (API 25) reads what one call per track reads, into a buffer that grows', () async {
    final line = patternTemplates.firstWhere((t) => t.file == 'acid-line.caw');
    final p = ProjectDoc(id: 'p', name: 'T', modules: [ModuleDoc(id: 'n', name: 'Line', source: line.source)], layers: [
      for (var i = 0; i < 20; i++)
        LayerDoc(id: 'l$i', name: 'T$i', color: 0, instrument: ComponentUseDoc('org.caw.synth.flagship'),
            patternId: i.isEven ? 'n' : null),
    ]);
    final e = Engine.create();
    await e.setProject(p.toEngineJson());
    e.play();
    e.pullForTest(48000);
    final all = e.layerMeters(22); // two past the project's layers, past the first buffer's 16
    expect(all.length, 22);
    expect(all.take(20).every((m) => m.active), isTrue);
    expect(all[0].peak, greaterThan(0));
    expect(all[0].peak, closeTo(all[0].peakL > all[0].peakR ? all[0].peakL : all[0].peakR, 1e-6));
    expect(all.skip(20).every((m) => !m.active && m.peak == 0), isTrue, reason: 'no such layer: silent');
    expect(e.layerMeter(0).peak, 0, reason: 'read and reset, as a one-track read is');
    e.pullForTest(4800);
    final one = e.layerMeter(0).peak;
    e.pullForTest(4800);
    expect(e.layerMeters(1).single.peak, greaterThan(0));
    expect(one, greaterThan(0));
    expect(e.layerMeters(0), isEmpty);
    e.dispose();
  }, skip: skip);

  test('a scheduled start (API 56) is queued and reads not taken yet', () {
    final e = Engine.create();
    // No audio device runs here, so the command stays queued: the late reading is -1 until a callback takes it.
    expect(e.playAtTime(0, e.midiClockNs + 1000000000), isTrue);
    expect(e.playAtTimeLate, -1);
    expect(e.playAtTime(4.5, 0), isTrue, reason: 'a past time is accepted (it starts at once, late)');
    e.dispose();
  }, skip: skip);
  // The export gap (API 58): a render's engine is made from the project JSON alone, so it borrows the live engine's
  // loaded components. CAW_TEST_COMPONENT_PATH, else caw_test_component beside CAW_LIB (a CMake build dir).
  test('exports play a C++ component the live engine loaded, under its trust, until the engine goes', () async {
    final component = Platform.environment['CAW_TEST_COMPONENT_PATH'] ??
        '${File(lib!).parent.path}/caw_test_component${Platform.isWindows ? '.dll' : '.so'}';
    if (!File(component).existsSync()) {
      markTestSkipped('no test component at $component');
      return;
    }
    const gain = 'org.caw.tests.native-loader.gain';
    final e = Engine.create();
    addTearDown(e.dispose);  // ends the lending even when an expect fails (dispose runs once)
    var allowed = {gain};  // what the app counts as loaded and trusted (NativeComponentManager.exportable)
    e.lendComponentsToRenders(allowed: (_) => allowed);
    final loaded = await e.loadNativeComponent(
        artifactPath: component, expectedComponentId: gain, trust: NativeComponentTrust.trusted);
    expect(loaded.ok, isTrue, reason: loaded.error);
    final p = ProjectDoc(id: 'p', name: 'T', modules: [
      ModuleDoc(id: 'n', name: 'Hold', source: '---\nkind: pattern\nname: Hold\nlength: 16\n---\n0 C4 16 1\n'),
    ], layers: [
      LayerDoc(id: 'l', name: 'Synth', color: 0, patternId: 'n', components: [ComponentUseDoc(gain)])
        ..setInstrument('org.caw.synth.flagship'),
    ]);
    final json = p.toEngineJson();
    expect((await e.setProject(json))['n']!.ok, isTrue);
    final dir = await Directory.systemTemp.createTemp('caw');
    String request(String name) => '{"out_dir":"${dir.path.replaceAll('\\', '/')}","project":"$name","bit_depth":32}';

    // The Export sheet's, freeze's and the AI's path.
    final song = jsonDecode((await startNativeSongRender(json, request('Song')).result)!) as Map<String, dynamic>;
    expect(song['ok'], isTrue, reason: '${song['error']}');
    // The Export page's (loops, one-shots).
    final loop = RenderJob.start(RenderRequest(projectJson: json, kind: ExportKind.loop, outPath: '${dir.path}/loop.wav'));
    expect(await loop.result, isNull);

    // Blocked since it loaded: still in the live engine, but off the allow-list, so no render gets it.
    allowed = {};
    final blocked = await startNativeSongRender(json, request('Blocked')).result;
    expect(blocked, contains('is not loaded'));
    allowed = {gain};
    // Withheld (what a Block does): not lent even while the allow-list still names it.
    expect(await e.withholdNativeComponent(gain), isTrue);
    final withheld = await startNativeSongRender(json, request('Withheld')).result;
    expect(withheld, contains('is not loaded'));
    // Ordering: a withhold and then a reload (forget, then trust again) go through the same queue, so the reload's
    // fresh entry is never withdrawn by a withhold that lands late.
    final late = e.withholdNativeComponent(gain);
    final reloaded = e.loadNativeComponent(
        artifactPath: component, expectedComponentId: gain, trust: NativeComponentTrust.trusted, reload: true);
    expect(await late, isTrue);
    expect((await reloaded).ok, isTrue);
    final again = jsonDecode((await startNativeSongRender(json, request('Again')).result)!) as Map<String, dynamic>;
    expect(again['ok'], isTrue, reason: '${again['error']}');

    // Once the live engine goes, nothing is lent: the render says the component is not loaded.
    e.dispose();
    expect(NativeEngineWorkPool.lender, nullptr);
    final after = await startNativeSongRender(json, request('After')).result;
    expect(after, contains('is not loaded'));
    await dir.delete(recursive: true);
  }, skip: skip);
}
