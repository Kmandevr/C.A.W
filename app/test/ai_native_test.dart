// The AI connector's tools for what the user does in the app beyond notes and clips (lib/model/ai/ai_native.dart) over a
// real ProjectDoc: caw_set_song's key, master volume, loop range and markers; caw_delete; a track's place; moving
// effects; a clip's take, split and join; and caw_edit_notes' generators and note split and join. Each is one undoable
// edit, and deletes ask the user at the default level.
import 'package:caw/engine/component_info.dart';
import 'package:caw/model/ai/ai_actions.dart';
import 'package:caw/model/ai/ai_workspace.dart';
import 'package:caw/model/pattern_doc.dart';
import 'package:caw/model/project.dart';
import 'package:caw/model/tempo_map.dart';
import 'package:caw_collab/mcp.dart';
import 'package:flutter_test/flutter_test.dart';

import 'ai_fake_host.dart';

ProjectDoc _project() => ProjectDoc(id: 'song', name: 'Song', bpm: 120,
    timeSignatures: const [TimeSignature(0, 0, 4, 4)], modules: [
      ModuleDoc(id: 'pat', name: 'Beat', source: '---\nkind: pattern\nlength: 16\n---\n0 C2 1 1\n4 D2 2 0.5\n8 E2 1 0.5\n'),
      ModuleDoc(id: 'chords', name: 'Chords', source: '---\nkind: pattern\nlength: 16\n---\n0 C4,E4,G4 8 0.8\n'),
      ModuleDoc(id: 'take1', name: 'Take 1', source: '---\nkind: pattern\nlength: 16\n---\n0 C3 1 1\n'),
      ModuleDoc(id: 'take2', name: 'Take 2', source: '---\nkind: pattern\nlength: 16\n---\n0 D3 1 1\n'),
      ModuleDoc(id: 'spare', name: 'Spare', source: '---\nkind: pattern\nlength: 16\n---\n'),
    ], layers: [
      LayerDoc(id: 'drums', name: 'Drums', color: 0, clips: [
        ClipDoc(id: 'clip1', patternId: 'pat', startSteps: 0, lengthSteps: 32),
        ClipDoc(id: 'clip2', patternId: 'pat', startSteps: 32, lengthSteps: 16),
      ], components: [ComponentUseDoc('caw.gain'), ComponentUseDoc('caw.gain')]),
      LayerDoc(id: 'keys', name: 'Keys', color: 1, clips: [
        ClipDoc(id: 'kc', patternId: 'chords', startSteps: 0, lengthSteps: 16),
        ClipDoc(id: 'tk', patternId: 'take1', startSteps: 16, lengthSteps: 16, takes: ['take1', 'take2']),
      ]),
      LayerDoc(id: 'bass', name: 'Bass', color: 2),
    ], markers: [MarkerDoc(id: 'k1', name: 'Verse', startSteps: 0, endSteps: 64)]);

void main() {
  late FakeAgentHost host;
  late AppAgentWorkspace ws;
  late CawAgentTools tools;
  late AgentEditBook book;
  late ConnectorSettings settings;
  const caller = McpCaller(clientName: 'Test', protocolVersion: '2026-07-28');

  setUp(() {
    host = FakeAgentHost(_project());
    ws = AppAgentWorkspace(host);
    settings = ConnectorSettings(approvalWaitSeconds: 0);
    book = AgentEditBook(workspace: ws, settings: () => settings);
    tools = CawAgentTools(workspace: ws, book: book, settings: () => settings);
  });

  String node(String kind, String id) => nodeOfProjectId(ws.readTree()!, kind, id)!;
  Future<Map<String, Object?>> call(String tool, Map<String, Object?> a, {String status = 'applied'}) async {
    final r = await tools.call(tool, a, caller);
    expect(r.structured?['status'], status, reason: r.text);
    return r.structured!;
  }
  List<String> notesOf(String module) => [
        for (final n in PatternDoc.parse(host.project.module(module)!.source).doc!.sortedNotes)
          '${n.at.toDouble()} ${n.pitch} ${n.len.toDouble()}',
      ];

  test('caw_set_song sets the key, master volume, loop range and markers in one undoable edit', () async {
    final r = await call('caw_set_song', {
      'key': 'F# min', 'master_volume': 0.5,
      'loop': {'start': {'bar': 2}, 'end': {'bar': 4}},
      'markers': [{'at': {'bar': 5}, 'name': 'Drop'}, {'at': {'bar': 5}, 'end': {'bar': 9}, 'name': 'Chorus'},
        {'id': 'k1', 'name': 'Intro'}],
    });
    final p = host.project;
    expect((p.key, p.master, p.loopRange, p.loopStartSteps, p.loopEndSteps), ('F# minor', 0.5, true, 16, 48));
    expect([for (final m in p.markers) (m.name, m.startSteps, m.endSteps)],
        unorderedEquals([('Intro', 0, 64), ('Drop', 64, null), ('Chorus', 64, 128)]));
    expect(r['category'], 'edit');
    await call('caw_undo_edit', {'id': r['id']});
    expect((host.project.key, host.project.loopRange, host.project.markers.single.name), ('A minor', false, 'Verse'));
  });

  test('caw_set_song refuses overlapping sections and bad keys; removing a marker asks', () async {
    final overlap = await tools.call('caw_set_song', {'markers': [{'at': {'bar': 2}, 'end': {'bar': 3}}]}, caller);
    expect(overlap.text, contains('overlap'));
    expect((await tools.call('caw_set_song', {'key': 'H major'}, caller)).text, contains('not a key'));
    await call('caw_set_song', {'markers': [{'id': 'k1', 'remove': true}]}, status: 'pending');
    await call('caw_set_song', {'loop': false, 'master_volume': 2});
    expect(host.project.master, 2);
  });

  test('caw_delete removes tracks, clips, devices, markers and unused patterns as one destructive edit', () async {
    final drums = host.project.layers.first;
    final ids = [node('track', 'bass'), node('clip', 'clip2'), drums.components.first.uid, 'k1', node('pattern', 'spare')];
    final r = await call('caw_delete', {'ids': ids}, status: 'pending');
    expect(r['category'], 'destructive');
    book.allowOnce(r['id'] as String);
    final p = host.project;
    expect([for (final l in p.layers) l.name], ['Drums', 'Keys']);
    expect([for (final c in p.layers.first.clips) c.id], ['clip1']);
    expect(p.layers.first.components, hasLength(1));
    expect(p.markers, isEmpty);
    expect(p.module('spare'), isNull);
    final used = await tools.call('caw_delete', {'ids': [node('pattern', 'pat')]}, caller);
    expect(used.text, contains('play pattern'));
  });

  test('caw_set_track index reorders a track; caw_set_device moves an effect in its chain and to the master', () async {
    await call('caw_set_track', {'track': node('track', 'bass'), 'index': 0});
    expect([for (final l in host.project.layers) l.id], ['bass', 'drums', 'keys']);
    await call('caw_set_track', {'track': node('track', 'bass'), 'index': 9});
    expect([for (final l in host.project.layers) l.id], ['drums', 'keys', 'bass']);
    final fx = host.project.layers.first.components;
    final second = fx[1].uid;
    await call('caw_set_device', {'device': second, 'index': 0});
    expect(host.project.layers.first.components.first.uid, second);
    await call('caw_set_device', {'device': second, 'track': 'master'});
    expect(host.project.masterComponents.single.uid, second);
    expect(host.project.layers.first.components, hasLength(1));
  });

  test('caw_set_clip picks a take, splits a clip and joins clips', () async {
    await call('caw_set_clip', {'clip': node('clip', 'tk'), 'take': 'next'});
    expect(host.project.layers[1].clips.last.patternId, 'take2');
    await call('caw_set_clip', {'clip': node('clip', 'tk'), 'take': 1});
    expect(host.project.layers[1].clips.last.patternId, 'take1');
    final r = await call('caw_set_clip', {'clip': node('clip', 'clip1'), 'split_at': {'bar': 1, 'beat': 2}});
    expect(r['created'], isNotEmpty);
    final drums = host.project.layers.first.clips;
    expect([for (final c in drums) (c.startSteps, c.lengthSteps)], [(0, 4), (32, 16), (4, 28)]);
    expect(notesOf(drums.last.patternId).first, '0.0 38.0 2.0');
    final joined = await call('caw_set_clip', {'clip': node('clip', 'clip1'), 'join': [node('clip', 'clip2')]},
        status: 'pending');
    book.allowOnce(joined['id'] as String);
    final after = host.project.layers.first.clips;
    expect([for (final c in after) (c.startSteps, c.lengthSteps)], [(4, 28), (0, 48)]);
  });

  test('caw_edit_notes runs the piano roll\'s generators and splits and joins notes', () async {
    final pat = node('pattern', 'spare');
    await call('caw_edit_notes', {'action': 'euclid', 'pattern': pat, 'options': {'pulses': 3, 'steps': 8, 'pitch': 36}});
    expect(notesOf('spare'), ['0.0 36.0 1.0', '3.0 36.0 1.0', '6.0 36.0 1.0']);
    await call('caw_edit_notes', {'action': 'split', 'pattern': pat, 'notes': [{'start_beats': 0}], 'options': {'at_beats': 0.125}});
    expect(notesOf('spare').take(2), ['0.0 36.0 0.5', '0.5 36.0 0.5']);
    await call('caw_edit_notes', {'action': 'join', 'pattern': pat, 'span_beats': 0.5});
    expect(notesOf('spare').first, '0.0 36.0 1.0');
    final chords = node('pattern', 'chords');
    await call('caw_edit_notes', {'action': 'arpeggiate', 'pattern': chords, 'span_beats': 1, 'options': {'rate_beats': 0.5}});
    expect(notesOf('chords').take(3), ['0.0 60.0 2.0', '2.0 64.0 2.0', '4.0 67.0 2.0']);
    await call('caw_edit_notes', {'action': 'random', 'pattern': pat, 'options': {'start_beats': 2, 'span_beats': 1,
      'density': 1, 'low': 60, 'high': 72}});
    final pitches = PatternDoc.parse(host.project.module('spare')!.source).doc!.notes.where((n) => n.pitch >= 60);
    expect(pitches, hasLength(4));
    expect(pitches.every((n) => const [0, 2, 3, 5, 7, 8, 10].contains((n.pitch.round() - 9) % 12)), true,
        reason: 'in A minor, the project key');
    final bad = await tools.call('caw_edit_notes', {'action': 'euclid', 'pattern': pat, 'options': {'pulse': 3}}, caller);
    expect(bad.text, contains('no option pulse'));
  });

  test('a device read lists values away from their defaults and those it holds; fields take a path or a prefix', () async {
    host.components = [
      NativeComponentInfo(id: 'kit', name: 'Kit', role: 'instrument', parameters: [
        for (final pad in ['a1', 'a2'])
          for (final (k, d) in [('level', 0.5), ('tune', 0.0), ('decay', 0.3)])
            ComponentParameterInfo(id: '${pad}_$k', name: '$pad $k', defaultValue: d, min: -12, max: 12),
      ]),
    ];
    final kit = ComponentUseDoc('kit', {'a1_level': 0.9, 'a1_tune': 0, 'a2_level': 0.5, 'a2_decay': 0.8});
    host.project.layers.last.instrument = kit;
    final r = (await tools.call('caw_read_node', {'id': kit.uid}, caller)).structured!;
    final fields = r['fields'] as Map;
    expect(fields['params'], {'a1_level': 0.9, 'a1_tune': 0.0, 'a2_level': 0.5, 'a2_decay': 0.8},
        reason: 'values the project holds are shown, at their defaults too');
    expect(fields['params_at_default'], isNull);
    final whole = (await tools.call('caw_read_node', {'id': kit.uid, 'all': true, 'fields': ['params']}, caller)).structured!;
    expect((whole['fields'] as Map)['params'], hasLength(4));
    final paths = (await tools.call('caw_read_node', {'id': kit.uid, 'fields': ['params.a1_level', 'params.a2_*']},
        caller)).structured!;
    expect(paths['fields'], {'params.a1_level': 0.9, 'params.a2_*': {'a2_level': 0.5, 'a2_decay': 0.8}});
    final values = (await tools.call('caw_device_params', {'device': kit.uid}, caller)).structured!;
    expect([for (final v in values['values'] as List) (v as Map)['id']], ['a1_level', 'a1_tune', 'a2_level', 'a2_decay']);
    expect(values['left_out'], contains('2 parameters'));
    final every = (await tools.call('caw_device_params', {'device': kit.uid, 'all': true}, caller)).structured!;
    expect(every['values'], hasLength(6));
    // A device holding many values at their defaults (a preset load writes every one) lists only those that moved.
    host.components = [
      NativeComponentInfo(id: 'kit', name: 'Kit', role: 'instrument', parameters: [
        for (var i = 0; i < 40; i++) ComponentParameterInfo(id: 'p$i', name: 'p$i', defaultValue: 0, min: -1, max: 1),
      ]),
    ];
    kit.params
      ..clear()
      ..addAll({for (var i = 0; i < 40; i++) 'p$i': i == 3 ? 0.5 : 0.0});
    final big = (await tools.call('caw_read_node', {'id': kit.uid}, caller)).structured!;
    expect((big['fields'] as Map)['params'], {'p3': 0.5});
    expect((big['fields'] as Map)['params_at_default'], 39);
  });

  test('reads carry a revision; if_changed_since answers unchanged; edit results give the new state', () async {
    final first = (await tools.call('caw_context', {}, caller)).structured!;
    final rev = first['revision'] as int;
    expect((await tools.call('caw_context', {'if_changed_since': rev}, caller)).structured, {'unchanged': true, 'revision': rev});
    final summary = (await tools.call('caw_project_summary', {'if_changed_since': rev}, caller)).structured!;
    expect(summary['unchanged'], isTrue, reason: 'one revision for every read');
    // The stopped playhead and the selection count; a playing playhead doesn't.
    host.view = const AgentView(playheadStep: 8);
    final moved = (await tools.call('caw_context', {'if_changed_since': rev}, caller)).structured!;
    expect(moved['revision'], greaterThan(rev));
    expect(moved.containsKey('tracks') || moved.containsKey('song'), isTrue, reason: 'answered in full');
    final rev2 = moved['revision'] as int;
    host.view = const AgentView(playheadStep: 20, playing: true);
    final rev3 = (await tools.call('caw_context', {}, caller)).structured!['revision'] as int;
    host.view = const AgentView(playheadStep: 40, playing: true);
    expect((await tools.call('caw_context', {'if_changed_since': rev3}, caller)).structured!['unchanged'], isTrue);
    expect(rev3, greaterThan(rev2));
    // An edit answers with what it changed and the revision after it.
    final drums = node('track', 'drums');
    final edit = await call('caw_set_track', {'track': drums, 'volume': 0.5});
    final state = edit['state'] as Map;
    expect(state[drums], {'kind': 'track', 'name': 'Drums', 'volume': 0.5});
    expect(edit['revision'], greaterThan(rev3));
    final again = (await tools.call('caw_read_node', {'id': drums, 'if_changed_since': edit['revision']}, caller)).structured!;
    expect(again['unchanged'], isTrue);
    await expectLater(tools.call('caw_context', {'if_changed_since': 'x'}, caller),
        throwsA(isA<ArgumentError>().having((e) => '${e.message}', 'message', contains('revision number'))));
  });

  test('a value of the wrong type names the field; a send to the bus a track outputs to warns', () async {
    final drums = node('track', 'drums');
    for (final (field, value, says) in [
      ('volume', 'loud', 'track field "volume" takes a number, not a string'),
      ('mute', 3, 'track field "mute" takes true or false, not a number'),
      ('pan', [1], 'track field "pan" takes a number, not a list'),
    ]) {
      final r = await tools.call('caw_apply_edit', {'ops': [{'op': 'set', 'node': drums, 'field': field, 'value': value}],
        'label': 'x'}, caller);
      expect(r.isError, isTrue);
      expect(r.text, contains(says));
    }
    // A bus folder holding the drums: they output to it already, so a send there too is heard twice.
    host.project.layers.add(LayerDoc(id: 'fx', name: 'FX', color: 4, isFolder: true));
    host.project.layers.firstWhere((l) => l.id == 'drums').parentId = 'fx';
    final r = await call('caw_set_track', {'track': drums, 'sends': [{'to': node('track', 'fx')}]});
    expect(r['warnings'], [contains('Drums sends to FX, which it already outputs to')]);
    final keys = await call('caw_set_track', {'track': node('track', 'keys'), 'sends': [{'to': node('track', 'fx')}]});
    expect(keys.containsKey('warnings'), isFalse);
  });

  test('the AI note: caw_context leads with it, caw_set_song writes it whole, and older files load without it', () async {
    expect((await tools.call('caw_context', {}, caller)).structured!['ai_note'], contains('None yet'));
    const note = 'Likes A minor and Dorian, dry drums, the bass mono and loud; lays out drums, bass, keys, pad.';
    final r = await call('caw_set_song', {'ai_note': note});
    expect(host.project.aiNote, note);
    expect(r['category'], 'edit');
    final ctx = (await tools.call('caw_context', {}, caller)).structured!;
    expect((ctx.keys.first, ctx['ai_note']), ('ai_note', note));
    final again = ProjectDoc.fromJson(host.project.toJson());
    expect(again.aiNote, note);
    expect(_project().toJson().containsKey('ai_note'), isFalse, reason: 'optional in the file');
    final long = ProjectDoc.fromJson({..._project().toJson(), 'ai_note': 'x' * 5000});
    expect(long.aiNote!.length, ProjectDoc.maxAiNoteChars);
    await expectLater(tools.call('caw_set_song', {'ai_note': 'x' * 4001}, caller), throwsArgumentError);
    await call('caw_undo_edit', {'id': r['id']});
    expect(host.project.aiNote, isNull);
    await call('caw_set_song', {'ai_note': note});
    await call('caw_set_song', {'ai_note': ''});
    expect(host.project.aiNote, isNull, reason: '"" clears it');
  });

  test('caw_duplicate_pattern copies a pattern under a name, transposed, and keeps only a range of it', () async {
    final before = host.project.modules.length;
    final r = await call('caw_duplicate_pattern', {'pattern': node('pattern', 'pat')});
    expect(r['category'], 'edit');
    final whole = host.project.modules.last;
    expect(host.project.modules, hasLength(before + 1));
    expect(whole.name, 'Beat copy');
    expect(notesOf(whole.id), notesOf('pat'));
    expect(PatternDoc.parse(whole.source).doc!.name, 'Beat copy');
    // Beats 1..3 (steps 4..12): D2 and E2 moved to the start, up 5 semitones; the copy is 2 beats long.
    await call('caw_duplicate_pattern', {'pattern': node('pattern', 'pat'), 'name': 'Fill', 'transpose': 5,
      'from_beats': 1, 'to_beats': 3});
    final fill = host.project.modules.last;
    expect(fill.name, 'Fill');
    expect(notesOf(fill.id), ['0.0 43.0 2.0', '4.0 45.0 1.0']);
    expect(PatternDoc.parse(fill.source).doc!.lengthSteps(4), 8);
    // A note running past the range's end is cut there; a range in bars.
    await call('caw_duplicate_pattern', {'pattern': node('pattern', 'chords'), 'from_beats': 0, 'to_beats': 1});
    expect(notesOf(host.project.modules.last.id), ['0.0 60.0 4.0', '0.0 64.0 4.0', '0.0 67.0 4.0']);
    await call('caw_duplicate_pattern', {'pattern': node('pattern', 'pat'), 'from_bar': 1, 'to_bar': 1, 'name': 'Bar'});
    expect(notesOf(host.project.modules.last.id), notesOf('pat'));
    // Refusals: out of range, both units, a transpose past MIDI 127, not a pattern.
    for (final bad in [
      {'pattern': node('pattern', 'pat'), 'from_bar': 3},
      {'pattern': node('pattern', 'pat'), 'from_bar': 1, 'to_beats': 2},
      {'pattern': node('pattern', 'pat'), 'transpose': -48, 'name': 'x'},
      {'pattern': node('track', 'bass')},
    ]) {
      final e = await tools.call('caw_duplicate_pattern', bad, caller).then((r) => r.text, onError: (Object e) => '$e');
      expect(e, anyOf(contains('range'), contains('bars or in beats'), contains('MIDI 0-127'), contains('No pattern')),
          reason: '$bad');
    }
    expect(host.project.modules, hasLength(before + 4));
  });

  test('caw_duplicate_project copies the project as the app does: it asks first, then copies, opening it when asked', () async {
    final r = await tools.call('caw_duplicate_project', {'name': 'Darker'}, caller);
    expect(r.structured?['status'], 'pending', reason: 'a structural change asks at the default level: ${r.text}');
    expect(host.duplicated, isEmpty);
    settings.autoAllow = AutoAllow.editsAndDeletes;
    final kept = await tools.call('caw_duplicate_project', {'name': 'Darker'}, caller);
    expect(kept.isError, false, reason: kept.text);
    expect(kept.structured, {'id': 'pcopy', 'name': 'Darker', 'opened': false});
    final opened = await tools.call('caw_duplicate_project', {'open': true}, caller);
    expect(opened.structured!['opened'], true);
    expect(opened.structured!['next'], contains('caw_context'));
    expect(host.duplicated, [(name: 'Darker', open: false), (name: null, open: true)]);
    await expectLater(tools.call('caw_duplicate_project', {'name': '   '}, caller), throwsArgumentError);
  });
}
