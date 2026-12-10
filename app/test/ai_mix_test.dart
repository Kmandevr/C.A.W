// caw_level, caw_master and caw_mix_check (lib/model/ai/ai_mix.dart) through the connector, over a fake song render
// that plays each track as a sine at its own level times its fader, and the master's compressor output and limiter
// gain on the sum: each measures, makes one undoable edit (or none for the check) and answers with a compact report.
// Also the meter's true-peak estimate.
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:caw/engine/component_info.dart';
import 'package:caw/model/ai/ai_actions.dart';
import 'package:caw/model/ai/ai_mix.dart' show AgentMixTools;
import 'package:caw/model/ai/ai_render.dart';
import 'package:caw/model/ai/ai_workspace.dart';
import 'package:caw/model/audio_clips.dart';
import 'package:caw/model/project.dart';
import 'package:caw/model/song_export.dart';
import 'package:caw/model/tempo_map.dart';
import 'package:caw_collab/mcp.dart';
import 'package:flutter_test/flutter_test.dart';

import 'ai_fake_host.dart';

const _rate = 48000;

/// A stereo 32-bit float WAV of [left] and [right].
void _writeWav(String path, List<double> left, List<double> right) {
  final data = ByteData(left.length * 8);
  for (var i = 0; i < left.length; i++) {
    data.setFloat32(i * 8, left[i], Endian.little);
    data.setFloat32(i * 8 + 4, right[i], Endian.little);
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

/// Each track a sine at [_tone]'s frequency and amplitude, times its fader (a muted or soloed-out track silent); the mix their sum
/// through the master: its compressor's output gain, then its limiter's gain and ceiling (a clamp).
class _FakeRender {
  final requests = <Map<String, Object?>>[];

  /// Tracks that render exactly silent for this many more renders (the engine not ready yet).
  final silentRenders = <String, int>{};

  /// Tracks that render far too quietly (about -100 dBFS, under the -70 LUFS gate) for this many more renders.
  final faintRenders = <String, int>{};

  static const _tone = {'drums': (110.0, 0.5), 'bass': (110.0, 0.1), 'keys': (880.0, 0.05), 'pad': (880.0, 0.04)};

  SongRenderHandle call(String projectJson, String requestJson) {
    final p = jsonDecode(projectJson) as Map<String, Object?>;
    final q = jsonDecode(requestJson) as Map<String, Object?>;
    requests.add(q);
    final frames = ((q['end_steps'] as num) - (q['start_steps'] as num)) * _rate * 60 / ((p['bpm'] as num) * 4);
    final n = frames.round();
    final layers = [for (final l in p['layers'] as List) (l as Map).cast<String, Object?>()];
    final quiet = {for (final e in silentRenders.entries) if (e.value > 0) e.key};
    silentRenders.updateAll((_, v) => v - 1);
    final faint = {for (final e in faintRenders.entries) if (e.value > 0) e.key};
    faintRenders.updateAll((_, v) => v - 1);
    List<double> track(Map<String, Object?> l) {
      final (hz, amp) = quiet.contains(l['id']) ? (0.0, 0.0) : _tone[l['id']] ?? (0.0, 0.0);
      final soloedOut = l['solo'] != true && layers.any((o) => o['solo'] == true);
      final g = (l['mute'] == true || soloedOut ? 0.0 : amp * (l['volume'] as num)) * (faint.contains(l['id']) ? 1e-5 : 1.0);
      return [for (var i = 0; i < n; i++) g * math.sin(2 * math.pi * hz * i / _rate)];
    }
    var master = 1.0, ceiling = 1.0;
    for (final c in (p['master_components'] as List? ?? const [])) {
      final params = ((c as Map)['params'] as Map? ?? const {}).cast<String, Object?>();
      if (c['id'] == 'org.caw.compressor') master *= math.pow(10, ((params['output'] as num?) ?? 0) / 20);
      if (c['id'] == 'org.caw.limiter') {
        master *= math.pow(10, ((params['gain'] as num?) ?? 0) / 20);
        ceiling = math.pow(10, ((params['ceiling'] as num?) ?? 0) / 20).toDouble();
      }
    }
    final files = <Map<String, Object?>>[];
    final dir = q['out_dir'] as String;
    if (q['mix'] == true) {
      final sum = List<double>.filled(n, 0);
      for (final l in layers) {
        final t = track(l);
        for (var i = 0; i < n; i++) {
          sum[i] += t[i];
        }
      }
      final out = [for (final x in sum) (x * master).clamp(-ceiling, ceiling).toDouble()];
      _writeWav('$dir/mix.wav', out, out);
      files.add({'path': '$dir/mix.wav', 'kind': 'mix', 'layer': null, 'frames': n});
    }
    for (final id in (q['layers'] as List? ?? const [])) {
      final t = track(layers.firstWhere((l) => l['id'] == id));
      _writeWav('$dir/$id.wav', t, t);
      files.add({'path': '$dir/$id.wav', 'kind': 'track', 'layer': id, 'frames': n});
    }
    return _Handle(Future.value(jsonEncode({'ok': true, 'files': files})));
  }
}

class _Host extends FakeAgentHost implements AgentRenderHost {
  _Host(super.project, this.dir);
  final Directory dir;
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
    timeSignatures: const [TimeSignature(0, 0, 4, 4)], layers: [
      LayerDoc(id: 'drums', name: 'Drums', color: 0),
      LayerDoc(id: 'bass', name: 'Bass', color: 1, volume: 0.8, automation: [
        AutomationLaneDoc(target: 'volume', points: [AutomationPointDoc(step: 0, value: 0.8), AutomationPointDoc(step: 16, value: 0.4)]),
      ]),
      LayerDoc(id: 'keys', name: 'Keys', color: 2),
    ]);

const _masterComponents = [
  NativeComponentInfo(id: 'org.caw.eq', name: 'EQ', role: 'effect', builtin: true),
  NativeComponentInfo(id: 'org.caw.compressor', name: 'Compressor', role: 'effect', builtin: true),
  NativeComponentInfo(id: 'org.caw.limiter', name: 'Limiter', role: 'effect', builtin: true),
];

void main() {
  late Directory dir;
  late _Host host;
  late _FakeRender render;
  late AppAgentWorkspace ws;
  late CawAgentTools tools;
  late ConnectorSettings settings;
  late AgentEditBook book;
  const caller = McpCaller(clientName: 'Test', protocolVersion: '2026-07-28');

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('caw_ai_mix');
    host = _Host(_project(), dir);
    host.components = [...host.components, ..._masterComponents];
    render = _FakeRender();
    ws = AppAgentWorkspace(host, renderer: AppAgentRenderer(host, starter: render.call));
    settings = ConnectorSettings(approvalWaitSeconds: 0);
    book = AgentEditBook(workspace: ws, settings: () => settings);
    tools = CawAgentTools(workspace: ws, book: book, settings: () => settings);
  });
  tearDown(() => dir.delete(recursive: true));

  String track(String id) => nodeOfProjectId(ws.readTree()!, 'track', id)!;
  Future<Map<String, Object?>> call(String tool, Map<String, Object?> a) async {
    final r = await tools.call(tool, a, caller);
    expect(r.isError, isFalse, reason: r.text);
    return r.structured!;
  }
  double fader(String id) => host.project.layers.firstWhere((l) => l.id == id).volume;
  // Track [id] plays a note through the first two bars (caw_mix_check tells tracks with notes in the span from tails).
  void notes(String id) {
    host.project.modules.add(ModuleDoc(id: 'm$id', name: id,
        source: '---\ncaw: 1\nkind: pattern\nname: $id\nlength: 16\n---\n0 C2 16 1\n'));
    host.project.layers.firstWhere((l) => l.id == id).clips
        .add(ClipDoc(id: 'c$id', patternId: 'm$id', startSteps: 0, lengthSteps: 32));
  }
  Map<String, List<Object?>> rows(Map<String, Object?> r) => {for (final t in r['tracks'] as List) (t as List)[0] as String: t};

  test('caw_level sets faders to LUFS and relative targets, trims volume automation, and is one undo step', () async {
    final r = await call('caw_level', {
      'length_beats': 8,
      'targets': [
        {'track': track('drums'), 'lufs': -20},
        {'track': track('bass'), 'db': -6, 'relative_to': track('drums')},
      ],
    });
    expect(r['columns'], ['track', 'id', 'before_lufs', 'target_lufs', 'after_lufs', 'change_db', 'volume']);
    final t = rows(r);
    expect(t.keys, unorderedEquals(['Drums', 'Bass']));
    expect(t['Drums']![3], -20.0);
    expect(t['Bass']![3], -26.0);
    for (final row in t.values) {
      expect(((row[4] as num) - (row[3] as num)).abs(), lessThanOrEqualTo(0.5), reason: '$row');
    }
    expect(r['automation_trimmed'], ['Bass']);
    expect((r['edit'] as Map)['status'], 'applied');
    // The bass fader trims its lane: the lane's points stay as they were and the fader moved.
    expect(fader('bass'), isNot(0.8));
    final lane = host.project.layers.firstWhere((l) => l.id == 'bass').automation.single;
    expect(lane.points[0].value, 0.8);
    expect(lane.points[1].value, 0.4);
    expect(fader('keys'), LayerDoc(id: 'x', name: 'x', color: 0).volume, reason: 'an untargeted track stays');
    // The table is compact: one row per track, no per-sample data.
    expect(jsonEncode(r).length, lessThan(1200));
    await call('caw_undo_edit', {'id': (r['edit'] as Map)['id']});
    expect(fader('bass'), 0.8);
    expect(fader('drums'), fader('keys'));
  });

  test('caw_level balance brings the playing tracks to one loudness', () async {
    final r = await call('caw_level', {'length_beats': 8, 'balance': true});
    final after = [for (final row in rows(r).values) row[4] as num];
    expect(after, hasLength(3));
    expect(after.reduce(math.max) - after.reduce(math.min), lessThanOrEqualTo(1.0));
    expect(r['mix_lufs'], hasLength(2));
  });

  test('caw_level checks its arguments', () async {
    for (final a in [
      <String, Object?>{},
      {'balance': true, 'targets': [{'track': track('drums'), 'lufs': -20}]},
      {'targets': [{'track': track('drums')}]},
      {'targets': [{'track': track('drums'), 'db': -3}]},
      {'targets': [{'track': 'nope', 'lufs': -20}]},
      {'tracks': [track('drums')]},
    ]) {
      final r = await tools.call('caw_level', a, caller);
      expect(r.isError, isTrue, reason: '$a: ${r.text}');
    }
    expect(render.requests, isEmpty, reason: 'nothing renders for bad arguments');
  });

  test('caw_master adds an EQ, a compressor and a limiter to reach the target, as one undoable edit', () async {
    final r = await call('caw_master', {'length_beats': 8});
    expect(r['target'], {'lufs': -14, 'true_peak_db': -1});
    final after = r['after'] as Map;
    expect(((after['lufs'] as num) + 14).abs(), lessThanOrEqualTo(0.5), reason: '$r');
    expect(after['true_peak_db'] as num, lessThanOrEqualTo(-0.7));
    expect(r['reached'], isTrue);
    expect([for (final c in host.project.masterComponents) c.id], ['org.caw.eq', 'org.caw.compressor', 'org.caw.limiter']);
    final limiter = host.project.masterComponents.last;
    expect((limiter.params['ceiling'], limiter.params['true_peak']), (-1.0, 1.0));
    expect(render.requests.length, r['renders']);
    for (final q in render.requests) {
      expect(q['end_steps'], 32, reason: 'the span asked');
    }
    // Undoing it removes devices, so it asks the user at the default level.
    final undo = await tools.call('caw_undo_edit', {'id': (r['edit'] as Map)['id']}, caller);
    expect(undo.structured?['status'], 'pending');
    book.allowOnce(undo.structured!['id'] as String);
    expect(host.project.masterComponents, isEmpty);
  });

  test('caw_master tunes the devices already on the master instead of adding more', () async {
    host.project.masterComponents.add(ComponentUseDoc('org.caw.limiter', {'gain': 0, 'ceiling': -0.3}));
    final uid = host.project.masterComponents.single.uid;
    await call('caw_master', {'length_beats': 8, 'target_lufs': -16, 'true_peak_db': -2});
    final chain = host.project.masterComponents;
    expect([for (final c in chain) c.id], ['org.caw.eq', 'org.caw.compressor', 'org.caw.limiter']);
    expect((chain.last.uid, chain.last.params['ceiling']), (uid, -2.0));
  });

  test('caw_mix_check reports clipping, masking, the phone speaker and stereo, and changes nothing', () async {
    // The pad shares the keys' band at about their level; the drums clip once turned up.
    host.project.layers.add(LayerDoc(id: 'pad', name: 'Pad', color: 3));
    host.project.layers.firstWhere((l) => l.id == 'drums').volume = 2.5;
    for (final id in ['drums', 'bass', 'keys', 'pad']) {
      notes(id);
    }
    final before = jsonEncode(host.project.toJson());
    final r = await call('caw_mix_check', {'length_beats': 8});
    expect(jsonEncode(host.project.toJson()), before);
    expect(r.containsKey('edit'), isFalse);
    expect((r['clipping'] as List).join(' '), contains('Drums'));
    final masking = [for (final m in r['masking'] as List) ([(m as List)[0] as String, m[1] as String]..sort()).join('+')];
    expect(masking, contains('Keys+Pad'));
    final phone = {for (final t in (r['phone'] as Map)['tracks'] as List) (t as List)[0]: t};
    // A 110 Hz sine all but vanishes through a phone speaker's high-pass; 880 Hz stays.
    expect((phone['Bass']![3] as num) > (phone['Keys']![3] as num), isTrue, reason: '$phone');
    expect(((r['stereo'] as Map)['correlation'] as num), greaterThan(0.99));
    expect(((r['stereo'] as Map)['tracks'] as Map)['Keys'], [1.0, -200.0]);
    expect((r['suggestions'] as List).join(' '), contains('caw_level'));
    expect((r['ids'] as Map)['Drums'], track('drums'));
    expect(jsonEncode(r).length, lessThan(2500));
  });

  test('caw_mix_check lists a track with nothing of its own in the span as a tail, not a quiet track', () async {
    // AI tester, 2026-12-10: an arp with no clips in bars 17-24 read as -49 LUFS. The fake renders every track's tone
    // whether or not it has notes, as a reverb tail would ring on.
    for (final id in ['drums', 'keys']) {
      notes(id);
    }
    host.project.layers.firstWhere((l) => l.id == 'bass').volume = 4;  // a loud tail: still not a clipping track
    final r = await call('caw_mix_check', {'length_beats': 8});
    expect((r['tail_only'] as Map).keys, ['Bass']);
    expect(r['silent'], isNull);
    expect([for (final t in (r['phone'] as Map)['tracks'] as List) (t as List)[0]], unorderedEquals(['Drums', 'Keys']));
    expect((r['clipping'] as List).join(' '), isNot(contains('Bass')));
    expect((r['ids'] as Map).keys, isNot(contains('Bass')));
  });

  test('a render waits for the engine, and a track that comes back silent while its notes play is rendered again',
      () async {
    host.project.modules.add(ModuleDoc(id: 'mk', name: 'Keys',
        source: '---\ncaw: 1\nkind: pattern\nname: Keys\nlength: 16\n---\n0 C2 1 1\n'));
    host.project.layers.firstWhere((l) => l.id == 'keys').clips
        .add(ClipDoc(id: 'c1', patternId: 'mk', startSteps: 0, lengthSteps: 32));
    render.silentRenders['keys'] = 1;
    final r = await call('caw_mix_check', {'length_beats': 8});
    expect(render.requests, hasLength(2));
    expect(host.settles, 2);
    expect(r['silent'], isNull, reason: '$r');
    render
      ..requests.clear()
      ..silentRenders['keys'] = 5;
    final bad = await tools.call('caw_mix_check', {'length_beats': 8}, caller);
    expect(bad.isError, isTrue);
    expect(bad.text, allOf(contains('silent twice'), contains('notes on Keys')));
    expect(render.requests, hasLength(2));
    // A track at fader 0 is rightly silent: measured as such, not rendered again.
    render
      ..requests.clear()
      ..silentRenders.clear();
    host.project.layers.firstWhere((l) => l.id == 'keys').volume = 0;
    final zero = await call('caw_mix_check', {'length_beats': 8});
    expect(render.requests, hasLength(1));
    expect(zero['silent'], contains('Keys'));
  });

  test('caw_level renders again when a track with notes measures as silent, not only exactly silent', () async {
    // AI tester, 2026-12-09: "Nothing to level: Kick is silent in the span" once, while the user played the song.
    host.project.modules.add(ModuleDoc(id: 'mk', name: 'Keys',
        source: '---\ncaw: 1\nkind: pattern\nname: Keys\nlength: 16\n---\n0 C2 1 1\n'));
    host.project.layers.firstWhere((l) => l.id == 'keys').clips
        .add(ClipDoc(id: 'c1', patternId: 'mk', startSteps: 0, lengthSteps: 32));
    render.faintRenders['keys'] = 1;
    final r = await call('caw_level', {
      'length_beats': 8,
      'targets': [{'track': track('drums'), 'db': -6, 'relative_to': track('keys')}],
    });
    expect(rows(r).keys, ['Drums'], reason: '$r');
    expect(render.requests.first['layers'], unorderedEquals(['drums', 'keys']));
    expect(render.requests[1]['layers'], ['keys'], reason: 'only the faint file is rendered again');
    expect(render.requests[1]['mix'], isFalse);
    // Once per call: a track that stays faint is measured as it is, not rendered again on every measure.
    render
      ..requests.clear()
      ..faintRenders['keys'] = 100;
    final faint = await tools.call('caw_level', {
      'length_beats': 8,
      'targets': [{'track': track('drums'), 'db': -6, 'relative_to': track('keys')}],
    }, caller);
    expect(faint.text, contains('Keys is silent in the span'));
    expect(render.requests, hasLength(2));
  });

  test('caw_level says why a reference track is silent: muted, soloed out', () async {
    host.project.layers.firstWhere((l) => l.id == 'keys').mute = true;
    final a = {'length_beats': 8, 'targets': [{'track': track('drums'), 'db': -6, 'relative_to': track('keys')}]};
    final muted = await tools.call('caw_level', a, caller);
    expect(muted.isError, isTrue);
    expect(muted.text, contains('Keys is muted'));
    host.project.layers.firstWhere((l) => l.id == 'keys').mute = false;
    host.project.layers.firstWhere((l) => l.id == 'drums').solo = true;
    final solo = await tools.call('caw_level', a, caller);
    expect(solo.text, contains('Keys is soloed out'));
    // A folder whose track is soloed plays, and so does a track in a soloed folder: not soloed out.
    final p = ProjectDoc(id: 'f', name: 'F', layers: [
      LayerDoc(id: 'kit', name: 'Kit', color: 0, isFolder: true),
      LayerDoc(id: 'snare', name: 'Snare', color: 1, parentId: 'kit', solo: true),
      LayerDoc(id: 'pad', name: 'Pad', color: 2),
      LayerDoc(id: 'bus', name: 'Bus', color: 3, isFolder: true, solo: true),
      LayerDoc(id: 'lead', name: 'Lead', color: 4, parentId: 'bus'),
    ]);
    expect(AgentMixTools.whySilent(p, 'kit'), 'is silent in the span');
    expect(AgentMixTools.whySilent(p, 'lead'), 'is silent in the span');
    expect(AgentMixTools.whySilent(p, 'pad'), contains('soloed out'));
  });

  test('the meter estimates the true peak between samples', () async {
    // A quarter-rate sine sampled 45 degrees off its peaks: every sample at 0.707, the wave itself reaching 1.0.
    final path = '${dir.path}/tp.wav';
    final x = [for (var i = 0; i < _rate; i++) math.sin(math.pi / 2 * i + math.pi / 4)];
    _writeWav(path, x, x);
    final m = analyseWavFile(path, full: false);
    expect(m['peakDb'] as num, closeTo(-3.0, 0.1));
    expect(m['truePeakDb'] as num, closeTo(0, 0.3));
  });
}
