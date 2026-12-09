// The studio tools over a real ProjectDoc (lib/model/ai/ai_studio.dart, ai_studio_render.dart): caw_batch as one
// undoable edit asking once at its highest category, caw_arrange's insert, delete, copy and move of bars across
// clips, sections, markers, tempo, lanes and the loop, caw_modulate's LFO link and its removal, caw_cue's loop and
// transport, the other projects read-only, caw_audition's measures of a known tone and caw_compare's deltas.
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:caw/model/ai/ai_actions.dart';
import 'package:caw/model/ai/ai_render.dart';
import 'package:caw/model/ai/ai_studio.dart';
import 'package:caw/model/ai/ai_workspace.dart';
import 'package:caw/model/audio_clips.dart';
import 'package:caw/model/modulation.dart';
import 'package:caw/model/project.dart';
import 'package:caw/model/project_library.dart';
import 'package:caw/model/song_export.dart';
import 'package:caw/model/tempo_map.dart';
import 'package:caw_collab/mcp.dart';
import 'package:flutter_test/flutter_test.dart';

import 'ai_fake_host.dart';

const _rate = 48000;

void _writeWav(String path, List<double> mono) {
  final data = ByteData(mono.length * 8);
  for (var i = 0; i < mono.length; i++) {
    data.setFloat32(i * 8, mono[i], Endian.little);
    data.setFloat32(i * 8 + 4, mono[i], Endian.little);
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
  h
    ..setUint32(16, 16, Endian.little)
    ..setUint16(20, 3, Endian.little)
    ..setUint16(22, 2, Endian.little)
    ..setUint32(24, _rate, Endian.little)
    ..setUint32(28, _rate * 8, Endian.little)
    ..setUint16(32, 8, Endian.little)
    ..setUint16(34, 32, Endian.little);
  tag(36, 'data');
  h.setUint32(40, data.lengthInBytes, Endian.little);
  File(path).writeAsBytesSync([...h.buffer.asUint8List(), ...data.buffer.asUint8List()]);
}

class _Handle implements SongRenderHandle {
  _Handle(this.result);
  @override
  final Future<String?> result;
  @override
  double get progress => 0;
  @override
  void cancel() {}
}

class _Host extends FakeAgentHost implements AgentRenderHost, AgentStudioHost {
  _Host(super.project, this.dir);
  final Directory dir;
  final cues = <(double, bool)>[];
  List<ProjectMeta> saved = [];
  Map<String, ProjectDoc> files = {};

  @override
  void cueTransport(double step, {required bool play}) => cues.add((step, play));
  @override
  Future<List<ProjectMeta>> savedProjects() async => saved;
  @override
  Future<ProjectDoc?> readSavedProject(String id) async => files[id];

  @override
  String engineJson(ProjectDoc p) => p.toEngineJson();
  @override
  int get sampleRate => _rate;
  @override
  Directory get audioDirectory => Directory('${dir.path}/audio');
  @override
  Directory? get libraryRoot => null;
  @override
  String? renderBlocked;
  @override
  void assetAdded(AudioAssetDoc asset) {}
}

ProjectDoc _project() => ProjectDoc(id: 'song', name: 'Song', bpm: 120,
    timeSignatures: const [TimeSignature(0, 0, 4, 4)],
    tempoMap: const [TempoPoint(0, 120), TempoPoint(16, 140)],
    loopRange: true, loopStartSteps: 16, loopEndSteps: 64,
    markers: [MarkerDoc(id: 'k1', name: 'Chorus', startSteps: 32, endSteps: 64), MarkerDoc(id: 'k2', name: 'Hit', startSteps: 48)],
    modules: [ModuleDoc(id: 'pat', name: 'Beat', source: '---\nkind: pattern\nlength: 16\n---\n0 C2 1 1\n8 D2 1 1\n')],
    layers: [
      LayerDoc(id: 'drums', name: 'Drums', color: 0, clips: [ClipDoc(id: 'clip1', patternId: 'pat', startSteps: 16, lengthSteps: 32)]),
      LayerDoc(id: 'bass', name: 'Bass', color: 1, volume: 0.5, automation: [
        AutomationLaneDoc(target: 'volume', points: [AutomationPointDoc(step: 0, value: 1), AutomationPointDoc(step: 32, value: 0.5)]),
      ]),
    ],
    masterComponents: [ComponentUseDoc('caw.gain')]);

void main() {
  late Directory dir;
  late _Host host;
  late ConnectorSettings settings;
  late CawAgentTools tools;
  late SongRenderHandle Function(String, String) render;
  const caller = McpCaller(clientName: 'Test', protocolVersion: '2026-07-28');

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('caw_ai_studio');
    host = _Host(_project(), dir);
    render = (_, _) => throw StateError('no render in this test');
    final ws = AppAgentWorkspace(host, renderer: AppAgentRenderer(host, starter: (p, q) => render(p, q)));
    settings = ConnectorSettings(approvalWaitSeconds: 0);
    tools = CawAgentTools(workspace: ws, book: AgentEditBook(workspace: ws, settings: () => settings), settings: () => settings);
  });
  tearDown(() => dir.delete(recursive: true));

  String node(String kind, String id) => nodeOfProjectId(AppAgentWorkspace(host).readTree()!, kind, id)!;
  Future<Map<String, Object?>> call(String tool, Map<String, Object?> a) async {
    final r = await tools.call(tool, a, caller);
    expect(r.isError, false, reason: r.text);
    return r.structured!;
  }
  LayerDoc layer(String id) => host.project.layers.firstWhere((l) => l.id == id);
  List<(int, int, int)> clips() => [for (final c in layer('drums').clips) (c.startSteps, c.lengthSteps, c.sourceOffsetSteps)]
    ..sort((a, b) => a.$1.compareTo(b.$1));

  test('caw_batch: steps on one copy as one undoable edit; a failing step lands nothing; it asks at its highest category', () async {
    final gain = host.project.masterComponents.single.uid;
    final r = await call('caw_batch', {'steps': [
      {'tool': 'caw_set_track', 'args': {'track': node('track', 'bass'), 'volume': 0.25}},
      {'tool': 'caw_set_parameter', 'args': {'device': gain, 'param': 'gain', 'value': 1.5}},
    ]});
    expect(r['status'], 'applied');
    expect(layer('bass').volume, 0.25);
    expect(host.project.masterComponents.single.params['gain'], 1.5);
    expect((await call('caw_undo_edit', {'id': r['id']}))['status'], 'applied');
    expect(layer('bass').volume, 0.5);
    expect(host.project.masterComponents.single.params['gain'], isNull);

    final bad = await tools.call('caw_batch', {'steps': [
      {'tool': 'caw_set_track', 'args': {'track': node('track', 'bass'), 'volume': 0.25}},
      {'tool': 'caw_set_parameter', 'args': {'device': gain, 'param': 'gain', 'value': 5}},
    ]}, caller);
    expect(bad.isError, true);
    expect(bad.text, contains('step 2 (caw_set_parameter)'));
    expect(layer('bass').volume, 0.5);

    final asks = await call('caw_batch', {'steps': [
      {'tool': 'caw_set_track', 'args': {'track': node('track', 'bass'), 'volume': 0.25}},
      {'tool': 'caw_delete', 'args': {'ids': [node('clip', 'clip1')]}},
    ]});
    expect(asks['status'], 'pending');
    expect(asks['category'], 'destructive');
  });

  test('caw_arrange insert_bars splits the clip at the edge and moves everything after it, as one undoable edit', () async {
    final r = await call('caw_arrange', {'action': 'insert_bars', 'at': 3, 'count': 2});
    expect(r['status'], 'applied');
    expect(clips(), [(16, 16, 0), (64, 16, 0)]); // the right part reads on from step 16: its 16-step loop's start
    final p = host.project;
    expect([for (final m in p.markers) (m.name, m.startSteps, m.endSteps)], [('Chorus', 64, 96), ('Hit', 80, null)]);
    expect(p.tempoMap.last.beat, 24);
    expect((p.loopStartSteps, p.loopEndSteps), (16, 96));
    expect([for (final q in layer('bass').automation.single.points) q.step], [0, 64]);
    // The undo removes the split's new clip: it asks like a delete.
    settings.autoAllow = AutoAllow.editsAndDeletes;
    expect((await call('caw_undo_edit', {'id': r['id']}))['status'], 'applied');
    expect(clips(), [(16, 32, 0)]);
    expect(host.project.markers.first.startSteps, 32);
  });

  test('caw_arrange delete_bars removes what starts in them and closes up; it asks like a delete', () async {
    expect((await call('caw_arrange', {'action': 'delete_bars', 'at': 2}))['status'], 'pending');
    settings.autoAllow = AutoAllow.editsAndDeletes;
    expect((await call('caw_arrange', {'action': 'delete_bars', 'at': 2}))['status'], 'applied');
    expect(clips(), [(16, 16, 0)]);
    final p = host.project;
    expect([for (final m in p.markers) (m.startSteps, m.endSteps)], [(16, 48), (32, null)]);
    expect(p.tempoMap.last.beat, 12);
    expect((p.loopStartSteps, p.loopEndSteps), (16, 48));
  });

  test('caw_arrange copy_bars inserts a copy before dest; move_bars reorders, keeping the clips', () async {
    await call('caw_arrange', {'action': 'copy_bars', 'from': 2, 'to': 2, 'dest': 5});
    expect(clips(), [(16, 16, 0), (32, 16, 0), (64, 16, 0)]);
    // The copy plays at the tempo it had; the music after it keeps its own.
    expect([for (final t in host.project.tempoMap) (t.beat, t.bpm)], [(0.0, 120.0), (20.0, 140.0)]);

    host.project = _project();
    final ids = {for (final c in layer('drums').clips) c.id};
    await call('caw_arrange', {'action': 'move_bars', 'from': 2, 'to': 2, 'dest': 5});
    expect(clips(), [(16, 16, 0), (48, 16, 0)]);
    expect(layer('drums').clips.where((c) => c.startSteps == 48).single.id, isIn(ids));
    expect([for (final m in host.project.markers) (m.name, m.startSteps)], [('Chorus', 16), ('Hit', 32)]);
  });

  test('caw_modulate links an LFO to a parameter in one edit; remove takes it away and asks', () async {
    final gain = host.project.masterComponents.single.uid;
    final r = await call('caw_modulate', {'device': gain, 'param': 'gain', 'source': 'lfo', 'sync': '1/4', 'shape': 'triangle',
      'depth': 0.3});
    expect(r['status'], 'applied');
    final m = host.project.modulators.single;
    expect(m.componentId, ModulatorKinds.lfo);
    expect(m.params, {'shape': 1, 'sync': 9});
    final link = host.project.modLinks.single;
    expect((link.source, link.amount, link.bipolar), (m.id, 0.3, true));
    expect(link.target, const ModTarget.component(null, 0, 'gain'));
    expect((await tools.call('caw_modulate', {'device': gain, 'param': 'nope', 'source': 'lfo'}, caller)).isError, true);
    expect((await call('caw_modulate', {'device': gain, 'param': 'gain', 'remove': true}))['status'], 'pending');
    settings.autoAllow = AutoAllow.editsAndDeletes;
    await call('caw_modulate', {'device': gain, 'param': 'gain', 'remove': true});
    expect(host.project.modLinks, isEmpty);
  });

  test('caw_cue loops the bars as an edit, moves the playhead there and plays, and asks the question', () async {
    final r = await call('caw_cue', {'from_bar': 3, 'to_bar': 4, 'play': true, 'question': 'Does the bass sit right?'});
    expect((host.project.loopRange, host.project.loopStartSteps, host.project.loopEndSteps), (true, 32, 64));
    expect(host.cues.single, (32.0, true));
    expect(r['question'], 'shown');
    expect(tools.messages.all.single.text, 'Does the bass sit right?');

    // The user already playing: play: false moves the playhead, keeps playing, and says so.
    host.view = const AgentView(playing: true);
    final moved = await call('caw_cue', {'from_bar': 2, 'play': false});
    final transport = (moved['transport'] as Map).cast<String, Object?>();
    expect(transport['playing'], true);
    expect(transport['note'], contains('already playing'));
    host.view = const AgentView();
    expect(((await call('caw_cue', {'from_bar': 2}))['transport'] as Map).containsKey('note'), isFalse);
  });

  test('caw_list_projects and project on the reads read a saved project without opening it', () async {
    host.saved = [ProjectMeta(id: 'old', name: 'Old', modified: DateTime.utc(2026, 12, 1), tracks: 1)];
    host.files['old'] = ProjectDoc(id: 'old', name: 'Old', bpm: 90,
        modules: [ModuleDoc(id: 'mp', name: 'Keys', source: '---\nkind: pattern\nlength: 16\n---\n0 E3,G3,B3 16 0.7\n')],
        layers: [LayerDoc(id: 'piano', name: 'Piano', color: 0, clips: [ClipDoc(id: 'cp', patternId: 'mp', lengthSteps: 16)])]);
    final list = await call('caw_list_projects', {});
    expect((list['projects'] as List).single, containsPair('id', 'old'));
    final ctx = await tools.call('caw_context', {'project': 'old'}, caller);
    expect(ctx.text, contains('Piano'));
    expect(ctx.structured!['readOnly'], true);
    final other = AppAgentWorkspace(ReadOnlyProjectHost(host.files['old']!, host));
    final notes = await call('caw_read_notes', {'project': 'old', 'id': nodeOfProjectId(other.readTree()!, 'pattern', 'mp')});
    expect(jsonEncode(notes), contains('E3'));
    expect(host.project.name, 'Song');

    // The file is untrusted: too big or not JSON is refused with a reason.
    final f = File('${dir.path}/bad.json')..writeAsStringSync('{not json');
    await expectLater(readProjectFileForAgent(f.path), throwsA(isA<EditRefused>()));
    f.writeAsStringSync(jsonEncode(host.files['old']!.toJson()));
    expect((await readProjectFileForAgent(f.path)).name, 'Old');
  });

  test('caw_audition measures a known tone: pitch, harmonics, attack and T60', () async {
    // Each note a sawtooth-like tone (harmonics at 1/h) at its pitch, a 5 ms attack and a T60 of 0.8 s.
    const pitches = [48, 60, 72];
    render = (projectJson, requestJson) {
      final q = jsonDecode(requestJson) as Map<String, Object?>;
      final n = ((q['end_steps'] as num) * 0.125 * _rate).round();
      final out = List<double>.filled(n, 0);
      for (var k = 0; k < pitches.length; k++) {
        final f = 440 * math.pow(2, (pitches[k] - 69) / 12);
        final start = k * 3 * _rate; // each note 2 beats and 4 beats of silence at 120 BPM
        for (var i = 0; i < 3 * _rate && start + i < n; i++) {
          final t = i / _rate;
          final env = math.min(1.0, t / 0.005) * math.exp(-6.9078 * t / 0.8);
          var s = 0.0;
          for (var h = 1; h <= 4; h++) {
            s += math.sin(2 * math.pi * f * h * t) / h;
          }
          out[start + i] = 0.3 * env * s;
        }
      }
      _writeWav('${q['out_dir']}/audition.wav', out);
      return _Handle(Future.value(jsonEncode({'ok': true, 'files': [{'path': '${q['out_dir']}/audition.wav', 'frames': n}]})));
    };
    expect((await tools.call('caw_audition', {'track': node('track', 'drums')}, caller)).text, contains('no instrument'));
    final r = await call('caw_audition', {'component': 'org.caw.flagship', 'params': {'cutoff': 0.5}});
    expect(r['isError'], isNull);
    final notes = (r['notes'] as List).cast<Map<String, Object?>>();
    expect(notes, hasLength(3));
    for (final m in notes) {
      expect((m['centsOff'] as int).abs(), lessThan(10), reason: '$m');
      expect(((m['harmonicsDb'] as List)[1] as num).toDouble(), closeTo(-6.0, 1.5), reason: '$m');
      expect((m['t60Seconds'] as num).toDouble(), closeTo(0.8, 0.12), reason: '$m');
      expect(m['attackMs'] as int, lessThan(20));
      expect(m['brightnessHz'] as int, greaterThan((m['expectedHz'] as num).toDouble()));
    }
    expect(notes.first['name'], 'C3');
    // Note names are read as pattern text reads them (tester, 1.1.4-alpha.7: only numbers were taken).
    final named = await call('caw_audition', {'component': 'org.caw.flagship', 'notes': [{'pitch': 'C3'}, {'pitch': 60}, {'pitch': 'C5'}]});
    expect([for (final m in named['notes'] as List) (m as Map)['pitch']], [48, 60, 72]);
    final bad = await tools.call('caw_audition', {'component': 'org.caw.flagship', 'notes': [{'pitch': 'H4'}]}, caller);
    expect(bad.isError, true);
    expect(bad.text, contains('note name'));
  }, skip: false);

  test('caw_compare marks a span and answers the deltas after a change', () async {
    // Each track a 440 Hz sine at 0.1 times its fader; the mix their sum.
    render = (projectJson, requestJson) {
      final p = jsonDecode(projectJson) as Map<String, Object?>;
      final q = jsonDecode(requestJson) as Map<String, Object?>;
      final n = (((q['end_steps'] as num) - (q['start_steps'] as num)) * 0.125 * _rate).round();
      final layers = [for (final l in p['layers'] as List) (l as Map).cast<String, Object?>()];
      List<double> tone(Map<String, Object?> l) =>
          [for (var i = 0; i < n; i++) 0.1 * (l['volume'] as num) * math.sin(2 * math.pi * 440 * i / _rate)];
      final files = <Map<String, Object?>>[];
      final dirPath = q['out_dir'] as String;
      if (q['mix'] == true) {
        final sum = List<double>.filled(n, 0);
        for (final l in layers) {
          final t = tone(l);
          for (var i = 0; i < n; i++) {
            sum[i] += t[i];
          }
        }
        _writeWav('$dirPath/mix.wav', sum);
        files.add({'path': '$dirPath/mix.wav', 'kind': 'mix', 'frames': n});
      }
      for (final id in (q['layers'] as List? ?? const [])) {
        _writeWav('$dirPath/$id.wav', tone(layers.firstWhere((l) => l['id'] == id)));
        files.add({'path': '$dirPath/$id.wav', 'kind': 'track', 'layer': id, 'frames': n});
      }
      return _Handle(Future.value(jsonEncode({'ok': true, 'files': files})));
    };
    final mark = await call('caw_compare', {'mark': true, 'start': {'bar': 1}, 'end': {'bar': 3}, 'per_track': true});
    final id = mark['baseline'] as String;
    await call('caw_set_track', {'track': node('track', 'bass'), 'volume': 1.0});
    final after = await call('caw_compare', {'against': id});
    final deltas = (after['deltas'] as Map).cast<String, Object?>();
    final bass = deltas.entries.firstWhere((e) => e.key.startsWith('Bass')).value as Map;
    final drums = deltas.entries.firstWhere((e) => e.key.startsWith('Drums')).value as Map;
    expect((bass['lufs'] as num).toDouble(), closeTo(6.0, 0.2));
    expect((drums['lufs'] as num).toDouble(), closeTo(0, 0.1));
    expect(deltas['mix'], isA<Map>());
    expect((await tools.call('caw_compare', {'against': 'b999'}, caller)).isError, true);
  });

  test('caw_compare: focus_hz sees a narrow cut the octave band blurs; bands: third reports third-octave bands', () async {
    // Each track: a 450 Hz tone at 0.1 times its fader (the cut) and a steady 560 Hz tone at 0.2 (same octave band).
    render = (projectJson, requestJson) {
      final p = jsonDecode(projectJson) as Map<String, Object?>;
      final q = jsonDecode(requestJson) as Map<String, Object?>;
      final n = (((q['end_steps'] as num) - (q['start_steps'] as num)) * 0.125 * _rate).round();
      final layers = [for (final l in p['layers'] as List) (l as Map).cast<String, Object?>()];
      List<double> tone(Map<String, Object?> l) => [
            for (var i = 0; i < n; i++)
              0.1 * (l['volume'] as num) * math.sin(2 * math.pi * 450 * i / _rate) + 0.2 * math.sin(2 * math.pi * 560 * i / _rate),
          ];
      final dirPath = q['out_dir'] as String;
      final files = <Map<String, Object?>>[];
      if (q['mix'] == true) {
        _writeWav('$dirPath/mix.wav', tone(layers.firstWhere((l) => l['id'] == 'bass')));
        files.add({'path': '$dirPath/mix.wav', 'kind': 'mix', 'frames': n});
      }
      return _Handle(Future.value(jsonEncode({'ok': true, 'files': files})));
    };
    await call('caw_set_track', {'track': node('track', 'bass'), 'volume': 1.0});
    final mark = await call('caw_compare', {'mark': true, 'start': {'bar': 1}, 'end': {'bar': 3}, 'bands': 'third',
      'focus_hz': 450});
    final measured = ((mark['measured'] as Map)['mix'] as Map).cast<String, Object?>();
    expect((measured['bandsDb'] as Map).keys, hasLength(thirdOctaveBands.length));
    expect((measured['focusDb'] as Map).keys.single, '450.0');
    expect(mark['bands'], contains('third'));
    await call('caw_set_track', {'track': node('track', 'bass'), 'volume': 0.5});
    final after = await call('caw_compare', {'against': mark['baseline']});
    final mix = ((after['deltas'] as Map)['mix'] as Map).cast<String, Object?>();
    final focus = ((mix['focusDb'] as Map)['450.0'] as num).toDouble();
    expect(focus, lessThan(-4), reason: 'a halved 450 Hz tone: close to -6 dB in the focus band');

    // The same change through octave bands (the default) barely moves the 500 Hz band.
    await call('caw_set_track', {'track': node('track', 'bass'), 'volume': 1.0});
    final octave = await call('caw_compare', {'mark': true, 'start': {'bar': 1}, 'end': {'bar': 3}});
    final octaveMix = ((octave['measured'] as Map)['mix'] as Map).cast<String, Object?>();
    expect((octaveMix['bandsDb'] as Map).keys, hasLength(octaveBands.length), reason: 'the default is unchanged');
    expect(octaveMix.containsKey('focusDb'), isFalse);
    await call('caw_set_track', {'track': node('track', 'bass'), 'volume': 0.5});
    final octaveAfter = await call('caw_compare', {'against': octave['baseline']});
    final band = (((octaveAfter['deltas'] as Map)['mix'] as Map)['bandsDb'] as Map)['500.0'] as num;
    expect(band.toDouble(), greaterThan(focus + 1.5), reason: 'the octave band blurs the cut with its neighbour');

    final badBands = await tools.call('caw_compare', {'mark': true, 'bands': 'tenth'}, caller);
    expect(badBands.isError, true);
    expect(badBands.text, contains('"octave" or "third"'));
    final badFocus = await tools.call('caw_compare', {'mark': true, 'focus_hz': 5}, caller);
    expect(badFocus.isError, true);
    expect(badFocus.text, contains('focus_hz'));
  });
}
