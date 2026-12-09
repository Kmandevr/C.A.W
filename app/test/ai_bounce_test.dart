// caw_bounce (lib/model/ai/ai_bounce.dart): a track, a folder's bus and the master bounced through a fake song
// render into a new audio track or in place of the source, as one undoable edit of the AI's; the request the engine
// gets (span, tap, tail); refusals; the clip taking caw_set_clip's audio edits; and with CAW_LIB the engine's render.
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:caw/model/ai/ai_actions.dart';
import 'package:caw/model/ai/ai_render.dart';
import 'package:caw/model/ai/ai_workspace.dart';
import 'package:caw/model/audio_clips.dart';
import 'package:caw/model/project.dart';
import 'package:caw/model/song_export.dart';
import 'package:caw_collab/mcp.dart';
import 'package:flutter_test/flutter_test.dart';

import 'ai_fake_host.dart';

class _Handle implements SongRenderHandle {
  _Handle(this.result);
  @override
  final Future<String?> result;
  @override
  double get progress => 0;
  @override
  void cancel() {}
}

/// The project host and the render host over one project in memory.
class _Host extends FakeAgentHost implements AgentRenderHost {
  _Host(super.project, this.dir);
  final Directory dir;
  /// The projects the renders were made from.
  final rendered = <ProjectDoc>[];
  @override
  String engineJson(ProjectDoc p) {
    rendered.add(p);
    return p.toEngineJson();
  }
  @override
  int get sampleRate => 48000;
  @override
  Directory get audioDirectory => Directory('${dir.path}/audio');
  @override
  Directory? get libraryRoot => null;
  @override
  String? renderBlocked;
  @override
  void assetAdded(AudioAssetDoc asset) {}
}

void _wav(String path, int frames) {
  final data = ByteData(frames * 8);
  for (var i = 0; i < frames; i++) {
    final v = 0.25 * math.sin(2 * math.pi * 440 * i / 48000);
    data.setFloat32(i * 8, v, Endian.little);
    data.setFloat32(i * 8 + 4, v, Endian.little);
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
  h.setUint32(24, 48000, Endian.little);
  h.setUint32(28, 48000 * 8, Endian.little);
  h.setUint16(32, 8, Endian.little);
  h.setUint16(34, 32, Endian.little);
  tag(36, 'data');
  h.setUint32(40, data.lengthInBytes, Endian.little);
  File(path).writeAsBytesSync([...h.buffer.asUint8List(), ...data.buffer.asUint8List()]);
}

ProjectDoc _project() => ProjectDoc(id: 'song', name: 'Song', bpm: 120, layers: [
      LayerDoc(id: 'bus', name: 'Band', color: 3, isFolder: true),
      LayerDoc(id: 'lead', name: 'Lead', color: 1, parentId: 'bus', volume: 0.5, pan: -0.25, solo: true,
          instrument: ComponentUseDoc('org.caw.flagship', {}),
          clips: [ClipDoc(id: 'c1', patternId: 'p1', startSteps: 16, lengthSteps: 32)]),
      LayerDoc(id: 'other', name: 'Other', color: 2, mute: true),
    ]);

void main() {
  const caller = McpCaller(clientName: 'Test', protocolVersion: '2026-07-28');
  late Directory dir;
  late _Host host;
  late List<Map<String, dynamic>> requests;
  late CawAgentTools tools;
  late ConnectorSettings settings;
  late AppAgentWorkspace ws;

  SongRenderHandle fake(String projectJson, String requestJson) {
    final r = jsonDecode(requestJson) as Map<String, dynamic>;
    requests.add(r);
    final path = '${r['out_dir']}/${r['pattern']}.wav';
    _wav(path, 96000);
    return _Handle(Future.value(jsonEncode({'ok': true, 'files': [{'path': path, 'frames': 96000}]})));
  }

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('caw_ai_bounce');
    host = _Host(_project(), dir);
    requests = [];
    settings = ConnectorSettings(approvalWaitSeconds: 0)..autoAllow = AutoAllow.allButNative;
    ws = AppAgentWorkspace(host, renderer: AppAgentRenderer(host, starter: fake));
    tools = CawAgentTools(workspace: ws, book: AgentEditBook(workspace: ws, settings: () => settings),
        settings: () => settings);
  });
  tearDown(() => dir.delete(recursive: true));

  Future<Map<String, Object?>> bounce(Map<String, Object?> a) async {
    final r = await tools.call('caw_bounce', a, caller);
    expect(r.isError, isFalse, reason: r.text);
    return r.structured!;
  }

  String node(String id) => nodeOfProjectId(ws.readTree()!, 'track', id)!;
  LayerDoc layer(String id) => host.project.layers.firstWhere((l) => l.id == id);

  test('a track over its clips, pre-fader, onto a new track that takes its fader; one undoable edit; clip edits', () async {
    final r = await bounce({'source': node('lead')});
    final req = requests.single;
    expect((req['layers'].join(), req['stem_tap'], req['mix']), ('lead', 'pre', false));
    expect((req['start_steps'], req['end_steps'], req['tail']), (16, 48, 'silence'));
    expect(req['pattern'], startsWith('bounce_lead_'));
    expect(host.rendered.single.layers.where((l) => l.solo), isEmpty, reason: 'nothing soloed in the render');
    expect(r['status'], 'applied');
    final t = layer(r['track'] as String);
    expect(host.project.layers.map((l) => l.id).toList().indexOf(t.id), 2, reason: 'after the source');
    expect((t.parentId, t.volume, t.pan, t.name), ('bus', 0.5, -0.25, 'Lead (bounce)'));
    final clip = t.audioClips.single;
    expect((clip.id, clip.startSteps, clip.lengthSeconds), (r['clip'], 16.0, 2.0));
    expect(host.project.asset(clip.assetId)!.path, r['path']);
    expect(layer('lead').mute, isFalse, reason: 'a new track leaves the source playing');
    // One edit of the AI's, undone as one (a bounce at the end of the track list: an insert between tracks can't be
    // undone by the AI yet, as caw_add_track's into a folder can't: the reread tree gives the tracks new keys).
    final m = await bounce({'source': 'master', 'length_beats': 4});
    final undo = await tools.call('caw_undo_edit', {'id': m['edit']}, caller);
    expect(undo.isError, isFalse, reason: undo.text);
    expect(host.project.layers.any((l) => l.id == m['track']), isFalse);
    expect(host.project.assets.map((a) => a.path), isNot(contains(m['path'])));

    // The clip takes the audio-clip edits: gain, a fade and a trim.
    final clipId = r['clip'] as String;
    final set = await tools.call('caw_set_clip', {'clip': clipId, 'gain_db': -6, 'fade_in_seconds': 0.1,
      'length_beats': 2}, caller);
    expect(set.isError, isFalse, reason: set.text);
    final edited = layer(r['track'] as String).audioClips.single;
    expect(edited.fadeIn, 0.1);
    expect(edited.gain, closeTo(0.501, 0.001));
  });

  test('replace mutes the source and keeps its notes and devices; post-fader plays at unity', () async {
    final r = await bounce({'source': node('lead'), 'result': 'replace', 'tap': 'post', 'start': {'bar': 2},
      'end': {'bar': 3}});
    final req = requests.single;
    expect((req['stem_tap'], req['start_steps'], req['end_steps'], req['tail']), ('post', 16, 32, 'none'));
    final lead = layer('lead');
    expect((lead.mute, lead.clips.length, lead.instrument?.id), (true, 1, 'org.caw.flagship'));
    final t = layer(r['track'] as String);
    expect((t.volume, t.pan, t.sends.length), (1.0, 0.0, 0));
    expect(r['muted'], node('lead'));
  });

  test('a folder bounces its bus after its last track; the master goes to a new track at the end', () async {
    final f = await bounce({'source': node('bus')});
    expect(requests.last['layers'], equals(['bus']));
    expect((requests.last['start_steps'], requests.last['end_steps']), (16, 48), reason: 'its tracks\' clips');
    expect(host.project.layers.map((l) => l.id).toList().indexOf(f['track'] as String), 2);
    final m = await bounce({'source': 'master', 'length_beats': 4});
    expect((requests.last['mix'], requests.last.containsKey('layers')), (true, false));
    expect(host.project.layers.last.id, m['track']);
    expect(host.project.layers.last.name, 'Master (bounce)');
  });

  test('refusals: the master replaced, a group folder, a live session, an unknown track; it asks like a render', () async {
    Future<String> err(Map<String, Object?> a) async {
      final r = await tools.call('caw_bounce', a, caller);
      expect(r.isError, isTrue);
      return r.text;
    }
    expect(await err({'source': 'master', 'result': 'replace'}), contains('master'));
    host.project.layers.first.busEnabled = false;
    expect(await err({'source': node('bus')}), contains('group'));
    expect(await err({'source': 'nope'}), contains('No track'));
    host.liveSession = true;
    expect(await err({'source': node('lead')}), contains('live session'));
    host.liveSession = false;
    settings.autoAllow = AutoAllow.edits;
    final asked = await tools.call('caw_bounce', {'source': node('lead')}, caller);
    expect(asked.structured!['status'], 'pending');
    expect(requests, isEmpty);
  });

  test('with the engine: a track bounce renders its sound (needs CAW_LIB)', () async {
    final p = ProjectDoc(id: 'song', name: 'Song', bpm: 120, layers: [
      LayerDoc(id: 'ltone0000', name: 'Tone', color: 0,
          instrument: ComponentUseDoc('org.caw.test.osc', {'shape': 0, 'mode': 0, 'freq': 1000, 'level': 0.1})),
    ]);
    final h = _Host(p, dir);
    final out = await AppAgentRenderer(h).bounce({'source': 'ltone0000', 'length_beats': 4, 'tail': false});
    expect(out.available, isTrue, reason: out.reason);
    final measured = analyseWavFile(out.data['path'] as String, full: false);
    expect(out.data['seconds'] as double, closeTo(2, 0.01));
    expect(measured['peakDb'] as double, greaterThan(-60));
    expect(out.action, isA<BounceAction>());
  }, skip: Platform.environment['CAW_LIB']?.isNotEmpty != true);
}

