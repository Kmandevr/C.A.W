// Rendering and analysis for AI clients (lib/model/ai/ai_render.dart): the WAV measurements on known signals (a sine's
// peak and RMS, its octave band, a burst's onset), renders through a fake song render into the library and onto the
// timeline as the AI's change, the limits (ten minutes, one at a time), and with CAW_LIB the engine's integrated
// loudness of a 1 kHz sine against the BS.1770 figure and the Dart RMS.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:caw/model/ai/ai_actions.dart';
import 'package:caw/model/ai/ai_render.dart';
import 'package:caw/model/ai/ai_workspace.dart';
import 'package:caw/model/collab/project_ops.dart';
import 'package:caw/model/project.dart';
import 'package:caw/model/song_export.dart';
import 'package:caw_collab/mcp.dart';
import 'package:flutter_test/flutter_test.dart';

/// A stereo 32-bit float WAV of [samples] (the same on both sides) at [rate].
void writeFloatWav(String path, List<double> samples, {int rate = 48000, List<double>? right}) {
  final data = ByteData(samples.length * 8);
  for (var i = 0; i < samples.length; i++) {
    data.setFloat32(i * 8, samples[i], Endian.little);
    data.setFloat32(i * 8 + 4, (right ?? samples)[i], Endian.little);
  }
  final h = ByteData(44);
  void tag(int at, String s) {
    for (var i = 0; i < 4; i++) {
      h.setUint8(at + i, s.codeUnitAt(i));
    }
  }
  tag(0, 'RIFF');
  h.setUint32(4, 36 + data.lengthInBytes, Endian.little);
  tag(8, 'WAVE');
  tag(12, 'fmt ');
  h.setUint32(16, 16, Endian.little);
  h.setUint16(20, 3, Endian.little);
  h.setUint16(22, 2, Endian.little);
  h.setUint32(24, rate, Endian.little);
  h.setUint32(28, rate * 8, Endian.little);
  h.setUint16(32, 8, Endian.little);
  h.setUint16(34, 32, Endian.little);
  tag(36, 'data');
  h.setUint32(40, data.lengthInBytes, Endian.little);
  File(path).writeAsBytesSync([...h.buffer.asUint8List(), ...data.buffer.asUint8List()]);
}

List<double> sine(double hz, double amp, int frames, {int rate = 48000}) =>
    [for (var i = 0; i < frames; i++) amp * math.sin(2 * math.pi * hz * i / rate)];

class _Handle implements SongRenderHandle {
  _Handle(this.result);
  @override
  final Future<String?> result;
  @override
  double get progress => 0;
  @override
  void cancel() {}
}

class _Host implements AgentRenderHost {
  _Host(this.project, this.dir);
  @override
  ProjectDoc project;
  final Directory dir;
  @override
  AgentView view = const AgentView();
  @override
  String engineJson(ProjectDoc p) => p.toEngineJson();
  @override
  int get sampleRate => 48000;
  @override
  Directory get audioDirectory => Directory('${dir.path}/audio');
  @override
  Directory? get libraryRoot => Directory('${dir.path}/packs');
  @override
  String? renderBlocked;
  @override
  bool liveSession = false;
  List<ProjectOp> touched = [];
  final hashed = <String>[];
  @override
  void applyAgentProject(ProjectDoc next, Iterable<ProjectOp> touched, AgentIdentity agent) {
    project = next;
    this.touched = touched.toList();
  }
  @override
  void assetAdded(asset) => hashed.add(asset.id);
}

ProjectDoc _project() => ProjectDoc(id: 'song', name: 'Song', bpm: 120, layers: [
      LayerDoc(id: 'drums', name: 'Drums', color: 0),
    ]);

void main() {
  late Directory dir;
  setUp(() async => dir = await Directory.systemTemp.createTemp('caw_ai_render'));
  tearDown(() => dir.delete(recursive: true));

  group('measuring', () {
    test('stereo: opposite channels correlate -1 and are all side; a sine against its cosine correlates 0, side equal '
        'to mid', () {
      final path = '${dir.path}/stereo.wav';
      final l = sine(1000, 0.5, 48000);
      writeFloatWav(path, l, right: [for (final x in l) -x]);
      expect(analyseWavFile(path)['stereo'], {'correlation': -1.0, 'sideToMidDb': 200.0});
      writeFloatWav(path, l, right: [for (var i = 0; i < l.length; i++) 0.5 * math.cos(2 * math.pi * 1000 * i / 48000)]);
      final st = analyseWavFile(path)['stereo'] as Map;
      expect(st['correlation'] as double, closeTo(0, 0.01));
      expect(st['sideToMidDb'] as double, closeTo(0, 0.1));
    });

    test('a 1 kHz sine at half scale: peak -6.02 dBFS, RMS -9.03 dBFS, the 1 kHz band loudest, one onset at its start', () {
      final path = '${dir.path}/sine.wav';
      writeFloatWav(path, sine(1000, 0.5, 48000));
      final m = analyseWavFile(path);
      expect(m['peakDb'] as double, closeTo(-6.02, 0.02));
      expect(m['rmsDb'] as double, closeTo(-9.03, 0.02));
      expect(m['crestDb'] as double, closeTo(3.01, 0.02));
      expect(m['stereo'], {'correlation': 1.0, 'sideToMidDb': -200.0});
      final bands = (m['octaveBandsDb'] as Map).cast<String, double>();
      final loudest = bands.entries.reduce((a, b) => a.value >= b.value ? a : b);
      expect(loudest.key, '1000.0');
      expect(bands['1000.0']!, closeTo(-9.03, 1.0));
      expect(bands['125.0']! < -30, true);
      // The file is taken to start after silence: the tone's start is an onset (a kick on beat 1 is one); held
      // steady, it makes no more.
      expect(m['onsetsSeconds'], [0.0]);
    });

    test('a click train and an 808 kick on every beat at 120 BPM: one onset per beat, on time', () {
      const rate = 48000, beats = 32;  // 8 bars of 4/4
      final click = List<double>.filled(rate * beats ~/ 2 + rate, 0);
      final kick = List<double>.filled(click.length, 0);
      for (var b = 0; b < beats; b++) {
        final at = b * rate ~/ 2;
        for (var i = 0; i < 48; i++) {
          click[at + i] += 0.5 * (1 - i / 48);
        }
        // An 808: 47 Hz with a 1.4 s decay (it rings under the next ones) and a short pitch drop and click.
        var phase = 0.0;
        for (var i = 0; at + i < kick.length && i < rate * 3; i++) {
          final t = i / rate;
          phase += 2 * math.pi * (47 + 120 * math.exp(-t / 0.015)) / rate;
          kick[at + i] += 0.45 * math.exp(-t * 6.9 / 1.4) * math.sin(phase);
        }
      }
      // The kicks under a held chord as loud as they are (A3, C#4, E4), which starts with the file.
      final padded = [
        for (var i = 0; i < kick.length; i++)
          kick[i] + 0.15 * (math.sin(2 * math.pi * 220 * i / rate) + math.sin(2 * math.pi * 277.18 * i / rate) +
              math.sin(2 * math.pi * 329.63 * i / rate)),
      ];
      for (final (name, signal) in [('click', click), ('kick', kick), ('kick under a pad', padded)]) {
        final path = '${dir.path}/$name.wav';
        writeFloatWav(path, signal);
        final onsets = (analyseWavFile(path)['onsetsSeconds'] as List).cast<double>();
        expect(onsets, hasLength(beats), reason: '$name: $onsets');
        for (var b = 0; b < beats; b++) {
          expect(onsets[b], closeTo(b * 0.5, 0.015), reason: '$name beat ${b + 1}');
        }
      }
    });

    test('loudness: BS.1770\'s 48 kHz K-weighting table, a -23 dBFS stereo 1 kHz sine at -23 LUFS, and the phone view', () {
      // ITU-R BS.1770's coefficients at 48 kHz (its tables 1 and 2), as stage (b0, b1, b2, a1, a2).
      const table = [
        [1.53512485958697, -2.69169618940638, 1.19839281085285, -1.69065929318241, 0.73248077421585],
        [1.0, -2.0, 1.0, -1.99004745483398, 0.99007225036621],
      ];
      final k = kWeightingCoefficients(48000);
      for (var st = 0; st < 2; st++) {
        for (var i = 0; i < 5; i++) {
          expect(k[st][i], closeTo(table[st][i], 1e-8), reason: 'stage ${st + 1} coefficient $i');
        }
      }
      // EBU Tech 3341's first case: a stereo 1 kHz sine at -23 dBFS reads -23 LUFS (within 0.1).
      final path = '${dir.path}/minus23.wav';
      writeFloatWav(path, sine(1000, math.pow(10, -23 / 20).toDouble(), 48000 * 5));
      final m = analyseWavFile(path);
      expect(m['measuredLufs'] as double, closeTo(-23, 0.1));
      final phone = m['phoneSpeaker'] as Map;
      expect(phone['lufs'] as double, closeTo(-23, 0.2), reason: '1 kHz passes the phone view');
      // A 50 Hz sine at the same level: the phone view loses most of it.
      final low = '${dir.path}/low.wav';
      writeFloatWav(low, sine(50, math.pow(10, -23 / 20).toDouble(), 48000 * 5));
      final l = analyseWavFile(low);
      expect((l['measuredLufs'] as double) - ((l['phoneSpeaker'] as Map)['lufs'] as double), greaterThan(20));
    });

    test('a burst after silence is an onset at its start', () {
      final path = '${dir.path}/burst.wav';
      writeFloatWav(path, [...List.filled(24000, 0.0), ...sine(200, 0.8, 4800), ...List.filled(19200, 0.0),
        ...sine(200, 0.8, 4800), ...List.filled(4800, 0.0)]);
      final onsets = analyseWavFile(path)['onsetsSeconds'] as List;
      expect(onsets, hasLength(2));
      expect(onsets[0] as double, closeTo(0.5, 0.011));
      expect(onsets[1] as double, closeTo(1.0, 0.011));
    });

    test('the chromagram: an A minor chord over an A bass reads A C E per beat, root A, and a key around A minor',
        () {
      final path = '${dir.path}/chord.wav';
      // Two beats of A2 (110 Hz) under A3 C4 E4, then two of F2 under F3 A3 C4 (equal temperament).
      double hz(int midi) => 440 * math.pow(2, (midi - 69) / 12).toDouble();
      List<double> chord(List<int> notes) {
        final parts = [for (final n in notes) sine(hz(n), 0.15, 24000)];
        return [for (var i = 0; i < 24000; i++) parts.fold(0.0, (s, p) => s + p[i])];
      }
      final am = chord([45, 57, 60, 64]), f = chord([41, 53, 57, 60]);
      writeFloatWav(path, [...am, ...am, ...f, ...f]);
      final m = analyseWavFile(path, beats: const [0, 0.5, 1, 1.5]);
      final byBeat = m['chromaByBeat'] as List<List<double>>;
      expect(byBeat, hasLength(4));
      final p = ProjectDoc(id: 's', name: 's', bpm: 120);
      final pitch = audioPitch(p, const [0, 4, 8, 12], byBeat, m['chroma'] as List<double>, m['bassChroma'] as List<double>);
      final beats = (pitch['per_beat'] as List).cast<Map>();
      expect(beats.first['strongest'], containsAll(['A', 'C', 'E']));
      expect(beats.last['strongest'], containsAll(['F', 'A', 'C']));
      expect(beats.first['bar'], 1);
      expect(beats.last['beat'], 4.0);
      expect(pitch['root'], anyOf('A', 'F'));
      expect(((pitch['key'] as Map)['key'] as String), anyOf('A minor', 'C major', 'F major', 'D minor'));
    });

    test('a file that is not a WAV is refused', () {
      File('${dir.path}/x.wav').writeAsStringSync('not audio at all');
      expect(() => analyseWavFile('${dir.path}/x.wav'), throwsFormatException);
    });
  });

  group('rendering (fake song render)', () {
    late _Host host;
    late List<Map<String, dynamic>> requests;
    Completer<void>? gate;
    SongRenderHandle fake(String projectJson, String requestJson) {
      final r = jsonDecode(requestJson) as Map<String, dynamic>;
      requests.add(r);
      Future<String?> run() async {
        await gate?.future;
        final path = '${r['out_dir']}/${r['pattern']}.wav';
        writeFloatWav(path, sine(1000, 0.5, 24000));
        return jsonEncode({'ok': true, 'files': [{'path': path, 'frames': 24000, 'peak_db': -6.02, 'lufs': -6.0}]});
      }
      return _Handle(run());
    }

    setUp(() {
      host = _Host(_project(), dir);
      requests = [];
      gate = null;
    });

    test('into a library folder: the WAV, its length, peak, RMS and the engine\'s loudness', () async {
      final r = AppAgentRenderer(host, starter: fake);
      final out = await r.render({'start': {'bar': 2}, 'length_beats': 4, 'destination': 'library', 'folder': 'Kicks/../x', 'name': 'kick 1'});
      expect(out.available, true, reason: out.reason);
      final path = out.data['path'] as String;
      expect(path, '${dir.path}/packs/Kicks_.._x/kick 1.wav');
      expect(File(path).existsSync(), true);
      expect(out.data['seconds'], 0.5);
      expect(out.data['peakDb'] as double, closeTo(-6.02, 0.02));
      expect(out.data['rmsDb'] as double, closeTo(-9.03, 0.02));
      expect(out.data['integratedLufs'], -6.0);
      final req = requests.single;
      expect((req['start_steps'], req['end_steps'], req['mix'], req['bit_depth']), (16, 32, true, 32));
      expect(host.project.assets, isEmpty);  // the library is not the project
    });

    test('a silent render while notes play is tried again, then reported, never measured as -200 dB', () async {
      host.project = ProjectDoc(id: 'song', name: 'Song', bpm: 120, modules: [
        ModuleDoc(id: 'mk', name: 'Kick', source: '---\ncaw: 1\nkind: pattern\nname: Kick\nlength: 16\n---\n0 C2 1 1\n4 C2 1 1\n'),
      ], layers: [
        LayerDoc(id: 'drums', name: 'Drums', color: 0, clips: [ClipDoc(id: 'c1', patternId: 'mk', startSteps: 0, lengthSteps: 64)]),
      ]);
      var silentFor = 1;
      SongRenderHandle flaky(String projectJson, String requestJson) {
        final r = jsonDecode(requestJson) as Map<String, dynamic>;
        requests.add(r);
        Future<String?> run() async {
          final path = '${r['out_dir']}/${r['pattern']}.wav';
          writeFloatWav(path, silentFor-- > 0 ? List.filled(24000, 0.0) : sine(1000, 0.5, 24000));
          return jsonEncode({'ok': true, 'files': [{'path': path, 'frames': 24000}]});
        }
        return _Handle(run());
      }
      final r = AppAgentRenderer(host, starter: flaky);
      final out = await r.analyse({'start': {'bar': 1}, 'length_beats': 4});
      expect(out.available, true, reason: out.reason);
      expect(requests.length, 2);
      expect(out.data['peakDb'] as double, closeTo(-6.02, 0.02));
      expect(out.data['noteOnsSeconds'], [0.0, 0.5]);
      silentFor = 5;
      final bad = await r.analyse({'start': {'bar': 1}, 'length_beats': 4});
      expect(bad.available, false);
      expect(bad.reason, contains('silent'));
      expect(bad.reason, contains('notes on Drums'));
    });

    test('a render the engine gives no loudness for (one track) still reports LUFS, measured from the file', () async {
      SongRenderHandle noLufs(String projectJson, String requestJson) {
        final r = jsonDecode(requestJson) as Map<String, dynamic>;
        Future<String?> run() async {
          final path = '${r['out_dir']}/${r['pattern']}.wav';
          writeFloatWav(path, sine(1000, 0.5, 48000));
          return jsonEncode({'ok': true, 'files': [{'path': path, 'frames': 48000, 'peak_db': -6.02}]});
        }
        return _Handle(run());
      }
      final tree = AppAgentWorkspace(_RenderOnlyHost(host)).readTree()!;
      final out = await AppAgentRenderer(host, starter: noLufs)
          .analyse({'length_seconds': 1, 'track': nodeOfProjectId(tree, 'track', 'drums')!});
      expect(out.available, true, reason: out.reason);
      expect(out.data['source'], 'track');
      expect(out.data['integratedLufs'] as double, closeTo(-6.02, 0.1));
      expect(out.data['loudnessBy'], contains('connector'));
      expect(out.data['phoneSpeaker'], isA<Map>());
    });

    test('into the project and onto a track: an asset and an audio clip as one AI edit, listed and undoable', () async {
      final r = AppAgentRenderer(host, starter: fake);
      final ws = AppAgentWorkspace(_RenderOnlyHost(host), renderer: r);
      final settings = ConnectorSettings(approvalWaitSeconds: 0)..autoAllow = AutoAllow.everything;
      final book = AgentEditBook(workspace: ws, settings: () => settings);
      final tools = CawAgentTools(workspace: ws, book: book, settings: () => settings);
      const caller = McpCaller(clientName: 'Test', protocolVersion: '2026-07-28');
      final track = nodeOfProjectId(ws.readTree()!, 'track', 'drums')!;
      final res = await tools.call('caw_render',
          {'length_seconds': 2, 'track': track, 'place_track': track, 'place_at': {'bar': 3}}, caller);
      expect(res.isError, false, reason: res.text);
      final out = res.structured!;
      expect(requests.single['layers'], ['drums']);
      expect(out['status'], 'applied');
      final asset = host.project.assets.single;
      expect(asset.path, out['path']);
      expect(asset.id, out['asset']);
      final clip = host.project.layers.single.audioClips.single;
      expect((clip.id, clip.assetId, clip.startSteps, clip.lengthSeconds), (out['clip'], asset.id, 32.0, 0.5));
      expect(host.hashed, [asset.id]);
      final listed = (await tools.call('caw_list_edits', const {}, caller)).structured!['requests'] as List;
      expect((listed.last as Map)['id'], out['edit']);
      expect((listed.last as Map)['tool'], 'caw_render');
      final undo = await tools.call('caw_undo_edit', {'id': out['edit']}, caller);
      expect(undo.structured!['status'], 'applied', reason: undo.text);
      expect(host.project.assets, isEmpty);
      expect(host.project.layers.single.audioClips, isEmpty);
      // Placing needs an existing track, and never in a live session.
      host.liveSession = true;
      expect((await r.render({'length_beats': 1, 'place_track': track})).reason, contains('live session'));
    });

    test('a render the user allows ends done, not "allowed"', () async {
      final ws = AppAgentWorkspace(_RenderOnlyHost(host), renderer: AppAgentRenderer(host, starter: fake));
      final settings = ConnectorSettings(approvalWaitSeconds: 0);
      final book = AgentEditBook(workspace: ws, settings: () => settings);
      final tools = CawAgentTools(workspace: ws, book: book, settings: () => settings);
      const caller = McpCaller(clientName: 'Test', protocolVersion: '2026-07-28');
      final asked = await tools.call('caw_render', {'length_beats': 1, 'destination': 'library', 'folder': 'x'}, caller);
      final id = asked.structured!['id'] as String;
      book.allowOnce(id);
      expect(book.byId(id)!.status, RequestStatus.allowed);
      final ran = await tools.call('caw_render', {'length_beats': 1, 'destination': 'library', 'folder': 'x'}, caller);
      expect(ran.isError, false, reason: ran.text);
      expect(book.byId(id)!.status, RequestStatus.done);
    });

    test('analysis renders without keeping the file and gives the spectrum and onsets', () async {
      final r = AppAgentRenderer(host, starter: fake);
      final out = await r.analyse({'length_beats': 1});
      expect(out.available, true, reason: out.reason);
      expect(out.data.containsKey('path'), false);
      expect(out.data['octaveBandsDb'], isA<Map>());
      expect(Directory(requests.single['out_dir'] as String).existsSync(), false);
    });

    test('caw_analyse cuts a long default span to 20 s and says so; an explicit span is kept, with pitch per beat',
        () async {
      final r = AppAgentRenderer(host, starter: fake);
      host.project.loopRange = false;
      host.project.loopBars = 64;  // 64 bars at 120 BPM: 128 s
      final cut = await r.analyse(const {});
      expect(cut.available, true, reason: cut.reason);
      expect(cut.data['span_note'], contains('20 s'));
      expect(requests.last['end_steps'] - requests.last['start_steps'], 160);  // 20 s at 120 BPM is 40 beats
      final kept = await r.analyse({'start': {'bar': 1}, 'length_beats': 4});
      expect(kept.data.containsKey('span_note'), false);
      expect(((kept.data['pitch'] as Map)['per_beat'] as List), hasLength(4));
    });

    test('limits: ten minutes, one render at a time, and a session-only copy is never rendered', () async {
      final r = AppAgentRenderer(host, starter: fake);
      expect((await r.render({'length_seconds': 601})).reason, contains('10 minutes'));
      gate = Completer();
      final first = r.render({'length_beats': 1});
      final second = await r.render({'length_beats': 1});
      expect(second.reason, contains('one at a time'));
      gate!.complete();
      expect((await first).available, true);
      host.renderBlocked = 'session only';
      expect((await r.render({'length_beats': 1})).reason, 'session only');
    });

    test('the tools report rendering available; caw_analyse runs as a read, caw_render asks as a render', () async {
      final ws = AppAgentWorkspace(_RenderOnlyHost(host), renderer: AppAgentRenderer(host, starter: fake));
      final settings = ConnectorSettings(approvalWaitSeconds: 0);
      final tools = CawAgentTools(workspace: ws, book: AgentEditBook(workspace: ws, settings: () => settings), settings: () => settings);
      const caller = McpCaller(clientName: 'Test', protocolVersion: '2026-07-28');
      expect((await tools.call('caw_status', const {}, caller)).structured!['rendering'], 'available');
      final asked = await tools.call('caw_render', {'length_beats': 1}, caller);
      expect(asked.structured!['status'], 'pending');  // a render that keeps a file asks at the default level
      settings.autoAllow = AutoAllow.reads;
      final done = await tools.call('caw_analyse', {'length_beats': 1}, caller);  // it keeps nothing: a read
      expect(done.isError, false);
      expect(done.structured!['rmsDb'] as double, closeTo(-9.03, 0.02));
    });
  });

  test('with the engine: a 1 kHz sine\'s integrated loudness is its peak level, its RMS 3 dB under (needs CAW_LIB)', () async {
    final p = ProjectDoc(id: 'song', name: 'Song', bpm: 120, layers: [
      LayerDoc(id: 'tone', name: 'Tone', color: 0,
          instrument: ComponentUseDoc('org.caw.test.osc', {'shape': 0, 'mode': 0, 'freq': 1000, 'level': 0.1})),
    ]);
    final host = _Host(p, dir);
    final out = await AppAgentRenderer(host).render({'length_seconds': 4, 'destination': 'library', 'folder': 'test'});
    expect(out.available, true, reason: out.reason);
    printOnFailure('${out.data}');
    // BS.1770: a stereo in-phase 1 kHz sine reads its peak level in LUFS (K-weighting is about +0.69 dB at 1 kHz,
    // the -0.691 offset takes it back; EBU Tech 3341's calibration signal). The track's fader and pan set the level
    // (2026-12-08, this build: peak -28.0 dBFS, -28.04 LUFS).
    final peak = out.data['peakDb'] as double;
    expect(peak, lessThan(-15));
    expect(out.data['integratedLufs'] as double, closeTo(peak, 0.1));
    expect(out.data['rmsDb'] as double, closeTo(peak - 3.01, 0.05));
  }, skip: Platform.environment['CAW_LIB']?.isNotEmpty != true);
}

/// The workspace's host over the render test's project (reads and the AI's changes only).
class _RenderOnlyHost implements AgentProjectHost {
  _RenderOnlyHost(this.h);
  final _Host h;
  @override
  ProjectDoc get project => h.project;
  @override
  String? get editBlocked => null;
  @override
  bool get liveSession => h.liveSession;
  @override
  AgentView get view => h.view;
  @override
  void applyAgentProject(ProjectDoc next, Iterable<ProjectOp> touched, AgentIdentity agent) => h.applyAgentProject(next, touched, agent);
  @override
  trustFor(String componentId, String fingerprint) => null;
  @override
  Map<String, Object?> status() => const {};
  @override
  get trackTemplates => const [];

  @override
  get userPresets => const [];
  @override
  get components => const [];
  @override
  Future<({String id, String name})> duplicateProject({String? name, required bool open}) =>
      throw const EditRefused('not here');
}
