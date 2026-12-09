// The AI connector's plain edits of what is in the project (lib/model/ai/ai_edits.dart) over a real ProjectDoc:
// caw_edit_notes adding, moving, resizing, deleting (as a delete), velocity and the note tools, by a track's clip at a
// position or by pattern; caw_set_clip moving, trimming, looping, fading, gain and mute; caw_set_tempo's tempo, tempo changes and time
// signatures; caw_set_automation's track and device lanes; caw_set_track's colour, output and sends; each one
// undoable edit.
import 'package:caw/model/ai/ai_actions.dart';
import 'package:caw/model/ai/ai_workspace.dart';
import 'package:caw/model/audio_clips.dart';
import 'package:caw/model/pattern_doc.dart';
import 'package:caw/model/project.dart';
import 'package:caw/model/tempo_map.dart';
import 'package:caw_collab/mcp.dart';
import 'package:flutter_test/flutter_test.dart';

import 'ai_fake_host.dart';

ProjectDoc _project() => ProjectDoc(id: 'song', name: 'Song', bpm: 120,
    timeSignatures: const [TimeSignature(0, 0, 4, 4)], modules: [
      ModuleDoc(id: 'pat', name: 'Beat', source: '---\nkind: pattern\nlength: 16\n---\n0 C2 1 1\n4 D2 2 0.5\n8 E2 1 0.5\n'),
    ], layers: [
      // The clip starts at bar 2, so its pattern's step 0 is song step 16.
      LayerDoc(id: 'drums', name: 'Drums', color: 0, clips: [ClipDoc(id: 'clip1', patternId: 'pat', startSteps: 16, lengthSteps: 32)]),
      LayerDoc(id: 'bass', name: 'Bass', color: 1),
      LayerDoc(id: 'bus', name: 'Reverb bus', color: 3, isFolder: true),
      LayerDoc(id: 'vox', name: 'Vox', color: 2, audioClips: [AudioClipDoc(id: 'ac1', assetId: 'a1', startSteps: 0, lengthSeconds: 2)]),
    ], masterComponents: [ComponentUseDoc('caw.gain')], assets: [AudioAssetDoc(id: 'a1', path: '/a1.wav', name: 'a1', seconds: 4)]);

void main() {
  late FakeAgentHost host;
  late AppAgentWorkspace ws;
  late CawAgentTools tools;
  late AgentEditBook book;
  const caller = McpCaller(clientName: 'Test', protocolVersion: '2026-07-28');

  setUp(() {
    host = FakeAgentHost(_project());
    ws = AppAgentWorkspace(host);
    final settings = ConnectorSettings(approvalWaitSeconds: 0);  // the default level: edits
    book = AgentEditBook(workspace: ws, settings: () => settings);
    tools = CawAgentTools(workspace: ws, book: book, settings: () => settings);
  });

  String node(String kind, String id) => nodeOfProjectId(ws.readTree()!, kind, id)!;
  List<(double, double, double, double)> notes() => [
        for (final n in PatternDoc.parse(host.project.module('pat')!.source).doc!.sortedNotes)
          (n.at.toDouble(), n.pitch, n.len.toDouble(), n.vel),
      ];
  Future<Map<String, Object?>> edit(Map<String, Object?> a) async {
    final r = await tools.call('caw_edit_notes', a, caller);
    expect(r.isError, false, reason: r.text);
    return r.structured!;
  }

  test('caw_edit_notes moves notes picked by pitch and start, in the clip playing at a bar, as one undoable edit', () async {
    final r = await edit({
      'action': 'move', 'track': node('track', 'drums'), 'at': {'bar': 2},
      'notes': [{'pitch': 38, 'start_beats': 1}], 'by_beats': 0.5, 'by_semitones': 2,
    });
    expect(r['status'], 'applied');
    expect(r['category'], 'edit');
    expect(r['summary'], isNotEmpty);
    expect(notes(), [(0.0, 36.0, 1.0, 1.0), (6.0, 40.0, 2.0, 0.5), (8.0, 40.0, 1.0, 0.5)]);
    final undo = await tools.call('caw_undo_edit', {'id': r['id']}, caller);
    expect(undo.structured!['status'], 'applied', reason: '${undo.structured}');
    expect(notes(), [(0.0, 36.0, 1.0, 1.0), (4.0, 38.0, 2.0, 0.5), (8.0, 40.0, 1.0, 0.5)]);
  });

  test('caw_edit_notes resizes, sets velocity and quantizes by pattern, and adds into a pattern', () async {
    final pat = node('pattern', 'pat');
    await edit({'action': 'resize', 'pattern': pat, 'notes': [{'start_beats': 0}], 'length_beats': 0.5});
    await edit({'action': 'velocity', 'pattern': pat, 'span_beats': 4, 'velocity': 0.25});
    expect(notes(), [(0.0, 36.0, 2.0, 0.25), (4.0, 38.0, 2.0, 0.25), (8.0, 40.0, 1.0, 0.25)]);
    await edit({'action': 'add', 'pattern': pat, 'notes': [{'pitch': 43, 'start_beats': 3.1}]});
    await edit({'action': 'quantize', 'pattern': pat, 'notes': [{'pitch': 43, 'start_beats': 3.1}], 'grid_beats': 1});
    expect(notes().last, (12.0, 43.0, 4.0, 0.8));
  });

  test('caw_edit_notes picks a note within 1/960 beat of start_beats, as a start read back rounded', () async {
    final pat = node('pattern', 'pat');
    await edit({'action': 'add', 'pattern': pat, 'notes': [{'pitch': 50, 'start_beats': 11 / 3}]});  // step 14.667
    await edit({'action': 'velocity', 'pattern': pat, 'notes': [{'pitch': 50, 'start_beats': 3.667}], 'velocity': 0.3});
    expect(notes().firstWhere((n) => n.$2 == 50).$4, 0.3);
    // Past the tolerance it misses, with the reason.
    final miss = await tools.call('caw_edit_notes',
        {'action': 'velocity', 'pattern': pat, 'notes': [{'pitch': 50, 'start_beats': 3.669}], 'velocity': 0.5}, caller);
    expect(miss.isError, true);
    expect(miss.text, contains('No note of pitch'));
  });

  test('caw_edit_notes delete is a delete: it asks the user at the default level', () async {
    final r = await tools.call('caw_edit_notes', {'action': 'delete', 'pattern': node('pattern', 'pat'),
      'notes': [{'pitch': 36}]}, caller);
    expect(r.structured!['status'], 'pending', reason: '${r.structured}');
    expect(r.structured!['category'], 'destructive');
    expect(notes(), hasLength(3));
    book.allowOnce(r.structured!['id'] as String);
    expect(notes().map((n) => n.$2), [38.0, 40.0]);
  });

  test('caw_edit_notes refuses what it cannot do, with reasons the AI can act on', () async {
    Future<String> refused(Map<String, Object?> a) async {
      final r = await tools.call('caw_edit_notes', a, caller);
      expect(r.isError, true, reason: '$a');
      return r.text;
    }
    final pat = node('pattern', 'pat'), drums = node('track', 'drums');
    expect(await refused({'action': 'move', 'pattern': pat, 'notes': [{'pitch': 50}], 'by_beats': 1}), contains('caw_read_code'));
    expect(await refused({'action': 'move', 'pattern': pat, 'notes': [{'pitch': 36}], 'by_beats': 1, 'by_semitones': 2}), contains('land on'));
    expect(await refused({'action': 'move', 'pattern': pat, 'notes': [{'pitch': 36}], 'by_beats': -1}), contains('outside'));
    expect(await refused({'action': 'delete', 'track': drums, 'at': {'bar': 1}, 'notes': [{'pitch': 36}]}), contains('No clip'));
    await expectLater(tools.call('caw_edit_notes', {'action': 'move', 'pattern': pat, 'notes': [{'pitch': 36}]}, caller),
        throwsArgumentError);
    await expectLater(tools.call('caw_edit_notes', {'action': 'spin', 'pattern': pat}, caller), throwsArgumentError);
    await expectLater(tools.call('caw_edit_notes', {'action': 'delete', 'pattern': pat, 'track': drums, 'span_beats': 1}, caller),
        throwsArgumentError);
    expect(notes(), hasLength(3));
  });

  test('caw_edit_notes add on a track places like caw_place', () async {
    await edit({'action': 'add', 'track': node('track', 'bass'), 'at': {'bar': 1}, 'notes': [{'pitch': 40}]});
    expect(host.project.layers[1].clips.single.startSteps, 0);
  });

  Future<Map<String, Object?>> clip(Map<String, Object?> a) async {
    final r = await tools.call('caw_set_clip', a, caller);
    expect(r.isError, false, reason: r.text);
    expect(r.structured!['status'], 'applied', reason: r.text);
    expect(r.structured!['category'], 'edit');
    return r.structured!;
  }

  test('caw_set_clip moves, trims, loops and mutes a pattern clip, and moves it to another track', () async {
    final id = node('clip', 'clip1');
    final r = await clip({'clip': id, 'start': {'bar': 3}, 'length_beats': 6, 'loop_beats': 2, 'offset_beats': 1, 'mute': true});
    final c = host.project.layers.first.clips.single;
    expect((c.startSteps, c.lengthSteps, c.loopSteps, c.sourceOffsetSteps, c.mute), (32, 24, 8, 4, true));
    await clip({'clip': id, 'track': node('track', 'bass'), 'loop_beats': 0});
    expect(host.project.layers.first.clips, isEmpty);
    expect(host.project.layers[1].clips.single.loopSteps, isNull);
    expect((await tools.call('caw_undo_edit', {'id': r['id']}, caller)).structured!['status'], isNot('applied'),
        reason: 'the later edit changed the clip since');
  });

  test('caw_set_clip reverses, re-pitches, splits and copies an audio clip (chop and stutter a bounce)', () async {
    final id = node('audio_clip', 'ac1');
    List<AudioClipDoc> clips() => host.project.layers.last.audioClips;
    await clip({'clip': id, 'fade_in_seconds': 0.25, 'reverse': true});
    var c = clips().single;
    // As the clip tab's Reverse: it reads the end of the 4 s file backwards; the fade given applies to the result.
    expect((c.reverse, c.offsetSeconds, c.fadeIn, c.fadeOut), (true, 2.0, 0.25, 0.0));
    // Already reversed: nothing turns, and the call says so.
    expect((await tools.call('caw_set_clip', {'clip': id, 'reverse': true}, caller)).text, contains('changes nothing'));
    expect(clips().single.reverse, true);
    await clip({'clip': id, 'pitch_semitones': -5, 'pitch_cents': 25});
    expect(clips().single.pitch, closeTo(-4.75, 1e-9));
    await clip({'clip': id, 'pitch_cents': -10});  // the semitones kept
    expect(clips().single.pitch, closeTo(-4.1, 1e-9));
    await clip({'clip': id, 'reverse': false, 'pitch_semitones': 0, 'pitch_cents': 0});
    c = clips().single;
    expect((c.reverse, c.pitch, c.offsetSeconds), (false, 0.0, 0.0));
    // Split at beat 2 (step 4, 0.5 s): the right part reads on from where the left stops.
    await clip({'clip': id, 'split_at': {'bar': 1, 'beat': 2}});
    expect([for (final x in clips()) (x.startSteps, x.lengthSeconds, x.offsetSeconds)], [(0.0, 0.5, 0.0), (4.0, 1.5, 0.5)]);
    // A stutter: the first slice copied twice after it, on the same track.
    for (final at in [8, 10]) {
      await clip({'clip': id, 'copy_to': {'steps': at}});
    }
    expect([for (final x in clips()) (x.startSteps, x.offsetSeconds, x.assetId)],
        [(0.0, 0.0, 'a1'), (4.0, 0.5, 'a1'), (8.0, 0.0, 'a1'), (10.0, 0.0, 'a1')]);
    final bad = [
      {'clip': id, 'split_at': {'bar': 4}},
      {'clip': id, 'copy_to': {'steps': 8}, 'copy_track': node('track', 'drums')},
      {'clip': id, 'pitch_semitones': 24, 'pitch_cents': 50},
    ];
    for (final a in bad) {
      final r = await tools.call('caw_set_clip', a, caller);
      expect(r.isError, true, reason: '$a: ${r.text}');
    }
    for (final a in [
      {'clip': id, 'copy_track': node('track', 'bass')},
      {'clip': id, 'split_at': {'steps': 2}, 'reverse': true},
    ]) {
      await expectLater(tools.call('caw_set_clip', a, caller), throwsArgumentError, reason: '$a');
    }
  });

  test('caw_set_clip fades, gains and trims an audio clip, within its file and its length', () async {
    final id = node('audio_clip', 'ac1');
    await clip({'clip': id, 'fade_in_seconds': 0.5, 'fade_out_seconds': 1, 'fade_out_curve': 'equal_power', 'gain_db': -6});
    final c = host.project.layers.last.audioClips.single;
    expect((c.fadeIn, c.fadeOut, c.fadeOutCurve), (0.5, 1.0, FadeCurve.equalPower));
    expect(gainToDb(c.gain), closeTo(-6, 1e-9));
    await clip({'clip': id, 'length_beats': 3});  // 120 BPM: 1.5 s
    expect(host.project.layers.last.audioClips.single.lengthSeconds, closeTo(1.5, 1e-9));
    Future<String> refused(Map<String, Object?> a) async {
      final r = await tools.call('caw_set_clip', a, caller);
      expect(r.isError, true, reason: '$a');
      return r.text;
    }
    expect(await refused({'clip': id, 'length_beats': 16}), contains('past the end of its file'));
    expect(await refused({'clip': id, 'fade_in_seconds': 1.5}), contains('longer than the clip'));
    expect(await refused({'clip': node('clip', 'clip1'), 'gain_db': -3}), contains('no fades or gain'));
    expect(await refused({'clip': id, 'track': node('track', 'drums')}), contains('plays notes'));
    await clip({'clip': node('clip', 'clip1'), 'lock': true});
    expect(await refused({'clip': node('clip', 'clip1'), 'start': {'bar': 5}}), contains('locked'));
    await clip({'clip': node('clip', 'clip1'), 'lock': false, 'start': {'bar': 5}});
    await expectLater(tools.call('caw_set_clip', {'clip': id}, caller), throwsArgumentError);
    await expectLater(tools.call('caw_set_clip', {'clip': id, 'fade_in_curve': 'wobbly'}, caller), throwsArgumentError);
  });

  test('caw_set_tempo sets the tempo, a ramped change at a bar and a time signature, and removes them', () async {
    Future<void> tempo(Map<String, Object?> a) async {
      final r = await tools.call('caw_set_tempo', a, caller);
      expect(r.structured?['status'], 'applied', reason: r.text);
      expect(r.structured!['category'], 'edit');
    }
    await tempo({'bpm': 96.04});
    expect(host.project.bpm, 96.0);
    await tempo({'bpm': 140, 'at': {'bar': 3}, 'ramp': true});
    expect([for (final t in host.project.tempoMap) (t.beat, t.bpm, t.ramp)], [(0.0, 96.0, false), (8.0, 140.0, true)]);
    await tempo({'time_signature': '7/8', 'bar': 2});
    expect([for (final s in host.project.timeSignatures) (s.bar, s.num, s.den)], [(0, 4, 4), (1, 7, 8)]);
    final c = (await tools.call('caw_context', const {}, caller)).structured!;
    expect((c['tempo'] as Map)['map'], hasLength(2));
    // Bar 3 now starts half a beat earlier (a bar of 7/8 before it), so the change is at beat 8 by steps.
    await tempo({'remove_tempo_at': {'steps': 32}, 'remove_time_signature_bar': 2});
    expect(host.project.tempoMap, hasLength(1));
    expect(host.project.timeSignatures, hasLength(1));
    for (final bad in [{'remove_tempo_at': {'bar': 4}}, {'time_signature': '5/6'}, {'remove_time_signature_bar': 3}]) {
      expect((await tools.call('caw_set_tempo', bad, caller)).isError, true, reason: '$bad');
    }
    for (final bad in [<String, Object?>{}, {'bpm': 0}, {'ramp': true}, {'time_signature': 'waltz'}, {'bar': 2}]) {
      await expectLater(tools.call('caw_set_tempo', bad, caller), throwsArgumentError, reason: '$bad');
    }
  });

  test('caw_set_automation sets a track volume lane and a device parameter\'s, clears a span, removes a lane', () async {
    Future<Map<String, Object?>> auto(Map<String, Object?> a) async {
      final r = await tools.call('caw_set_automation', a, caller);
      expect(r.isError, false, reason: r.text);
      return r.structured!;
    }
    final drums = node('track', 'drums');
    var r = await auto({'action': 'set', 'track': drums, 'target': 'volume', 'points': [
      {'at': {'bar': 2}, 'value': 0.2}, {'at': {'bar': 3}, 'value': 1, 'curve': 's'},
    ]});
    expect((r['status'], r['category']), ('applied', 'edit'));
    final lane = host.project.layers.first.automation.single;
    // A new volume lane starts at unity before the first point: the fader (0.8) trims it (owner, 2026-12-08).
    expect([for (final p in lane.points) (p.step, p.value)], [(0.0, 1.0), (16.0, 0.2), (32.0, 1.0)]);
    expect(lane.points.last.curve.json, 's');
    await auto({'action': 'clear', 'track': drums, 'target': 'volume', 'from': {'bar': 2}, 'to': {'bar': 2, 'beat': 4}});
    expect(host.project.layers.first.automation.single.points.map((p) => p.step), [0.0, 32.0]);

    final gain = host.project.masterComponents.single.uid;
    r = await auto({'action': 'set', 'device': gain, 'param': 'gain', 'points': [{'at': {'steps': 8}, 'value': 1.5}]});
    expect(r['status'], 'applied');
    final dl = host.project.automation.single;
    expect((dl.targetType, dl.layerId, dl.component, dl.device), ('component', null, 0, gain));
    expect([for (final p in dl.points) (p.step, p.value)], [(0.0, 1.0), (8.0, 1.5)]);

    // Removing a whole lane deletes it: it waits for the user.
    r = await auto({'action': 'clear', 'device': gain, 'param': 'gain'});
    expect((r['status'], r['category']), ('pending', 'destructive'));
    expect(host.project.automation, hasLength(1));

    for (final bad in [
      {'action': 'set', 'device': gain, 'param': 'gain', 'points': [{'at': 'playhead', 'value': 3}]},
      {'action': 'set', 'device': gain, 'param': 'drive', 'points': [{'at': 'playhead', 'value': 1}]},
      {'action': 'clear', 'track': node('track', 'bass'), 'target': 'pan'},
    ]) {
      expect((await tools.call('caw_set_automation', bad, caller)).isError, true, reason: '$bad');
    }
    for (final bad in [
      {'action': 'set', 'track': drums, 'target': 'width', 'points': [{'at': 'playhead', 'value': 1}]},
      {'action': 'set', 'track': drums, 'target': 'pan'},
      {'action': 'clear', 'track': drums, 'target': 'pan', 'from': 'playhead'},
      {'action': 'set', 'device': gain, 'points': [{'at': 'playhead', 'value': 1}]},
    ]) {
      await expectLater(tools.call('caw_set_automation', bad, caller), throwsArgumentError, reason: '$bad');
    }
  });

  test('caw_set_automation add and remove change single points; caw_read_node gives a lane in bars and beats', () async {
    Future<Map<String, Object?>> auto(Map<String, Object?> a) async {
      final r = await tools.call('caw_set_automation', a, caller);
      expect(r.isError, false, reason: r.text);
      return r.structured!;
    }
    final drums = node('track', 'drums');
    await auto({'action': 'set', 'track': drums, 'target': 'pan', 'points': [
      {'at': {'bar': 2}, 'value': -0.5}, {'at': {'bar': 3}, 'value': 0.5},
    ]});
    List<(double, double)> pan() =>
        [for (final p in host.project.layers.first.automation.single.points) (p.step, p.value)];
    final first = pan().first;
    // add keeps the other points; one at the same place is replaced.
    await auto({'action': 'add', 'track': drums, 'target': 'pan', 'points': [
      {'at': {'bar': 2, 'beat': 3}, 'value': 0.25}, {'at': {'bar': 3}, 'value': 1},
    ]});
    expect(pan(), [first, (16.0, -0.5), (24.0, 0.25), (32.0, 1.0)]);
    // remove takes out the points at those places (1/960 beat either way), nothing else.
    await auto({'action': 'remove', 'track': drums, 'target': 'pan', 'points': [{'at': {'bar': 2, 'beat': 3.0005}}]});
    expect(pan(), [first, (16.0, -0.5), (32.0, 1.0)]);
    final missing = await tools.call('caw_set_automation',
        {'action': 'remove', 'track': drums, 'target': 'pan', 'points': [{'at': {'bar': 4}}]}, caller);
    expect(missing.text, contains('No point of pan'));
    expect(pan(), hasLength(3));
    // The lane read in bars and beats.
    final t = ws.readTree()!;
    final laneId = t.children(drums, 'lanes').single;
    final read = (await tools.call('caw_read_node', {'id': laneId}, caller)).structured!;
    final points = ((read['time'] as Map)['points'] as List).cast<Map>();
    expect([for (final p in points) (p['bar'], p['beat'], p['value'])], [(1, 1.0, first.$2), (2, 1.0, -0.5), (3, 1.0, 1.0)]);
  });

  test('caw_set_track routes a track: its colour, output to a bus or the master, and its sends', () async {
    final drums = node('track', 'drums'), bus = node('track', 'bus'), bass = node('track', 'bass');
    Future<Map<String, Object?>> track(Map<String, Object?> a) async {
      final r = await tools.call('caw_set_track', a, caller);
      expect(r.isError, false, reason: r.text);
      return r.structured!;
    }
    var r = await track({'track': drums, 'color': 5, 'output': 'master', 'sends': [{'to': bus, 'level': 0.3, 'pre': true}]});
    expect((r['status'], r['category']), ('applied', 'edit'));
    final l = host.project.layers.first;
    expect((l.color, l.ownColor, l.output), (5, true, LayerDoc.toMaster));
    expect([for (final s in l.sends) (s.to, s.level, s.pre)], [('bus', 0.3, true)]);
    await track({'track': drums, 'sends': [{'to': bus, 'mute': true}]});
    expect(host.project.layers.first.sends.single.mute, true);
    await track({'track': bass, 'output': bus});
    expect(host.project.layers[1].output, 'bus');
    await track({'track': bass, 'output': 'default'});
    expect(host.project.layers[1].output, isNull);
    // A send that would loop back, and an output that is no bus, are refused.
    expect((await tools.call('caw_set_track', {'track': bus, 'sends': [{'to': drums}]}, caller)).isError, true);
    expect((await tools.call('caw_set_track', {'track': bass, 'output': drums}, caller)).isError, true);
    // Removing a send deletes it: it waits for the user.
    r = await track({'track': drums, 'sends': [{'to': bus, 'remove': true}]});
    expect((r['status'], r['category']), ('pending', 'destructive'));
    await expectLater(tools.call('caw_set_track', {'track': drums, 'sends': [{'level': 1}]}, caller), throwsArgumentError);
    await expectLater(tools.call('caw_set_track', {'track': drums, 'color': 9}, caller), throwsArgumentError);
  });
}
