// The AI connector's musical reads over a real ProjectDoc stored as the file stores it (patterns as MIDI):
// caw_read_code giving the pattern text decoded from the MIDI, that text round-tripping MIDI -> text -> MIDI with its
// bends, caw_write_pattern taking it back, caw_read_notes in bars and beats with bends in semitones, caw_harmony
// over the loop range (bends and transpose applied, drums left out, chord labels, the key the notes play against the
// project's key field), caw_context's whole-song picture and loop warnings, caw_place over the loop range, and the
// instrument templates (a real piano).
import 'dart:convert';
import 'dart:io';

import 'package:caw/engine/component_info.dart';
import 'package:caw/model/ai/ai_actions.dart';
import 'package:caw/model/ai/ai_workspace.dart';
import 'package:caw/model/ai/music_theory.dart';
import 'package:caw/model/clip_midi.dart';
import 'package:caw/model/pattern_doc.dart';
import 'package:caw/model/project.dart';
import 'package:caw/model/tempo_map.dart';
import 'package:caw/model/user_presets.dart';
import 'package:caw/ui/devices/kit/presets.dart' show DevicePreset;
import 'package:caw_collab/mcp.dart';
import 'package:flutter_test/flutter_test.dart';

import 'ai_fake_host.dart';

const _bass = '---\ncaw: 1\nkind: pattern\nname: Bass\nlength: 64\n---\n0 E2 16 0.8\n16 F2 16 0.8\n32 D2 16 0.8\n'
    '48 A#1 16 0.8\n';
// The pad holds an F4 that bends down 7 semitones to A#3, over an E3 and a B3.
const _pad = '---\ncaw: 1\nkind: pattern\nname: Pad\nlength: 64\n---\n0 E3,B3 64 0.6\n0 F4 32 0.6  bend 0:0 1:-7\n';
const _drums = '---\ncaw: 1\nkind: pattern\nname: Beat\nlength: 16\n---\n0 C2 1 1\n4 D2 1 1\n';

/// The owner's 2026-12-08 song, shaped: key field "A minor", loop range bars 9-16, loop_bars 4, an E-Phrygian-ish
/// bass and a bending pad an octave down by the instrument's transpose, and drums.
ProjectDoc _stored() {
  final p = ProjectDoc(id: 'song', name: 'Song', bpm: 90, key: 'A minor', loopBars: 4,
      timeSignatures: const [TimeSignature(0, 0, 4, 4)], loopRange: true, loopStartSteps: 128, loopEndSteps: 256, modules: [
        ModuleDoc(id: 'mbass', name: 'Bass', source: _bass),
        ModuleDoc(id: 'mpad', name: 'Pad', source: _pad),
        ModuleDoc(id: 'mbeat', name: 'Beat', source: _drums),
      ], layers: [
        LayerDoc(id: 'lbass', name: 'Bass', color: 0, clips: [ClipDoc(id: 'cbass', patternId: 'mbass', startSteps: 128, lengthSteps: 128)]),
        LayerDoc(id: 'lpad', name: 'Pad', color: 1, instrument: ComponentUseDoc('org.caw.sampler', {'transpose': 12}),
            clips: [ClipDoc(id: 'cpad', patternId: 'mpad', startSteps: 128, lengthSteps: 128)]),
        LayerDoc(id: 'ldrums', name: 'Drums', color: 2, instrument: ComponentUseDoc('org.caw.drums'),
            clips: [ClipDoc(id: 'cbeat', patternId: 'mbeat', startSteps: 0, lengthSteps: 256)]),
        LayerDoc(id: 'lkeys', name: 'Keys', color: 3),
      ]);
  // As the file stores it: patterns as MIDI, read back.
  return ProjectDoc.fromJson(jsonDecode(jsonEncode(p.toJson())) as Map<String, dynamic>);
}

const _starling = NativeComponentInfo(id: 'org.caw.starling', name: 'Starling', role: 'instrument', builtin: true,
    parameters: [
      ComponentParameterInfo(id: 'variant', defaultValue: 0, min: 0, max: 2, choices: ['Piano', 'Classical guitar', 'Harp']),
      ComponentParameterInfo(id: 'room', defaultValue: 0.2, min: 0, max: 1),
    ],
    presets: [
      ComponentPresetInfo(name: 'Grand piano', params: {'variant': 0, 'room': 0.3}),
      ComponentPresetInfo(name: 'Upright', params: {'variant': 0, 'room': 0.1}),
      ComponentPresetInfo(name: 'Classical guitar', params: {'variant': 1}),
    ]);

void main() {
  late FakeAgentHost host;
  late AppAgentWorkspace ws;
  late CawAgentTools tools;
  late ConnectorSettings settings;
  const caller = McpCaller(clientName: 'Test', protocolVersion: '2026-07-28');

  setUp(() {
    host = FakeAgentHost(_stored());
    ws = AppAgentWorkspace(host);
    settings = ConnectorSettings(approvalWaitSeconds: 0);
    tools = CawAgentTools(workspace: ws, book: AgentEditBook(workspace: ws, settings: () => settings), settings: () => settings);
  });

  String node(String kind, String id) => nodeOfProjectId(ws.readTree()!, kind, id)!;
  Future<Map<String, Object?>> ok(String tool, Map<String, Object?> args) async {
    final r = await tools.call(tool, args, caller);
    expect(r.isError, false, reason: r.text);
    return r.structured!;
  }

  group('pattern text', () {
    test('the tree stores MIDI, and caw_read_code gives the pattern text decoded from it', () async {
      final pad = node('pattern', 'mpad');
      expect(ws.readTree()!.node(pad)!.fields['midi'], isA<String>());
      expect(ws.readTree()!.node(pad)!.fields['source'], isNull);
      final code = await ok('caw_read_code', {'id': pad});
      expect(code['source'], isA<String>());
      expect(code['source'], contains('bend 0:0 1:-7'));
      expect(PatternDoc.parse(code['source'] as String).doc!.notes.map((n) => formatPitch(n.pitch)), containsAll(['E3', 'B3', 'F4']));
      final all = await ok('caw_read_code', const {});
      expect([for (final p in all['patterns'] as List) (p as Map)['sourceLength']], everyElement(greaterThan(0)));
    });

    test('MIDI -> text -> MIDI gives the same notes and bends', () {
      final doc = PatternDoc.parse(_pad).doc!;
      final midi = clipMidiFromDoc(doc);
      final text = clipTextFromMidi(midi);
      final again = clipMidiToDoc(clipMidiFromText(text)!);
      expect(again.notes.length, doc.notes.length);
      for (var i = 0; i < doc.notes.length; i++) {
        expect(again.notes[i].sameAs(doc.notes[i]), true, reason: '${again.notes[i]} vs ${doc.notes[i]}');
      }
      expect(again.notes.firstWhere((n) => n.pitch == 65).expr.bend, const [NotePoint(0, 0), NotePoint(1, -7)]);
    });

    test('caw_write_pattern takes the text caw_read_code gives, and a changed line plays', () async {
      final bass = node('pattern', 'mbass');
      final text = (await ok('caw_read_code', {'id': bass}))['source'] as String;
      final changed = text.replaceFirst(RegExp(r'48(\s+)A#1'), '48 B1');
      expect(changed, isNot(text));
      final r = await ok('caw_write_pattern', {'id': bass, 'source': changed});
      expect(r['status'], 'applied');
      final notes = PatternDoc.parse(host.project.module('mbass')!.source).doc!.notes;
      expect(notes.map((n) => formatPitch(n.pitch)), ['E2', 'F2', 'D2', 'B1']);
      expect((await ok('caw_read_code', {'id': bass}))['source'], matches(RegExp(r'48\s+B1')));
    });
  });

  test('caw_read_notes gives bars, beats, names, lengths, bends in semitones and the clips that play it', () async {
    final r = await ok('caw_read_notes', {'id': node('clip', 'cpad')});
    expect(r['name'], 'Pad');
    expect(r['length_bars'], 4.0);
    expect(r['text'], contains('bend 0:0 1:-7'));
    final f4 = (r['notes'] as List).cast<Map>().firstWhere((n) => n['note'] == 'F4');
    expect(f4['bar'], 1);
    expect(f4['beat'], 1.0);
    expect(f4['midi'], 65.0);
    expect(f4['length_beats'], 8.0);
    expect((f4['bend'] as Map)['lowest_semitones'], -7.0);
    expect((f4['bend'] as Map)['ends_on'], 'A#3');
    expect(((f4['bend'] as Map)['semitones_over_time'] as List).last, {'after_beats': 8.0, 'semitones': -7.0});
    final played = (r['played_by'] as List).single as Map;
    expect(played['range'], 'bars 9–16');
    expect((await tools.call('caw_read_notes', {'id': 'nope'}, caller)).isError, true);
  });

  test('pattern text takes flats; reads give the same notes as sharps', () async {
    settings.autoAllow = AutoAllow.editsAndDeletes;
    await ok('caw_write_pattern', {'source': '---\ncaw: 1\nkind: pattern\nname: Flats\nlength: 16\n---\n0 Bb3,Eb4 4 0.8\n4 Db2 4 0.8\n'});
    final m = host.project.modules.firstWhere((m) => m.name == 'Flats');
    expect(PatternDoc.parse(m.source).doc!.notes.map((n) => n.pitch), [58, 63, 37]);
    final notes = await ok('caw_read_notes', {'id': node('pattern', m.id)});
    expect(notes['text'], contains('A#3,D#4'));
    expect(notes['text'], contains('C#2'));
  });

  group('caw_write_pattern names', () {
    const text = '---\ncaw: 1\nkind: pattern\nname: Keys\nlength: 16\n---\n0 C4,E4,G4 4 0.8\n';
    test('a new pattern takes the header\'s name, kept unique; the name argument wins', () async {
      settings.autoAllow = AutoAllow.editsAndDeletes;
      await ok('caw_write_pattern', {'source': text});
      await ok('caw_write_pattern', {'source': text});
      await ok('caw_write_pattern', {'source': text, 'name': 'Chords'});
      final names = host.project.modules.map((m) => m.name).toList();
      expect(names, containsAll(['Keys', 'Keys 2', 'Chords']));
      final second = host.project.modules.firstWhere((m) => m.name == 'Keys 2');
      expect(PatternDoc.parse(second.source).doc!.name, 'Keys 2', reason: 'the header follows the name');
    });

    test('a new pattern\'s node id comes back with the edit, and caw_read_node gives only the fields asked', () async {
      settings.autoAllow = AutoAllow.editsAndDeletes;
      final r = await ok('caw_write_pattern', {'source': text});
      final made = (r['created'] as List).cast<Map>().single;
      expect(made['kind'], 'pattern');
      final n = await ok('caw_read_node', {'id': made['id'], 'fields': ['name', 'nope']});
      expect(n['fields'], {'name': 'Keys'});
    });

    test('a rewrite with a new header name renames the pattern', () async {
      await ok('caw_write_pattern', {'id': node('pattern', 'mbass'), 'source': _bass.replaceFirst('name: Bass', 'name: Sub')});
      expect(host.project.module('mbass')!.name, 'Sub');
    });
  });

  group('caw_harmony', () {
    test('over the loop range: bends and transpose applied, drums left out, chords per beat and bar', () async {
      final h = await ok('caw_harmony', const {});
      expect((h['span'] as Map)['range'], 'bars 9–16');
      final steps = (h['steps'] as List).cast<Map>();
      expect(steps.length, 32);
      // Bar 9 beat 1: bass E2, the pad an octave up by its transpose (E4 B4), its F5 just starting its bend.
      expect(steps.first['bar'], 9);
      expect(steps.first['bass'], 'E2');
      expect(steps.first['pitches'], containsAll(['E2', 'E4', 'B4']));
      expect(steps.first['pitches'], isNot(contains('C2')));  // the drums are not pitches
      // Bar 10 beat 4: the F5 has bent most of the way down.
      final late = steps.firstWhere((s) => s['bar'] == 10 && s['beat'] == 4.0);
      expect(late['bent'], isNotEmpty);
      expect((late['bent'] as List).first, contains('F5 bent'));
      final bars = (h['bars'] as List).cast<Map>();
      expect(bars.length, 8);
      expect(bars.first['chord'], startsWith('E'));
      final tracks = (h['tracks'] as List).cast<Map>();
      expect(tracks.firstWhere((t) => t['name'] == 'Pad')['transpose_semitones'], 12.0);
      expect(tracks.firstWhere((t) => t['name'] == 'Drums')['left_out'], contains('drums'));
      final key = h['key'] as Map;
      expect(key['stated'], 'unset (default A minor)');
      expect(key['bass_tonic'], 'E');
      expect(key['note'], contains('Nobody has set'));
    });

    test('a key the user set is stated as it is, and a disagreement is noted', () async {
      host.project.key = 'A major';
      final key = (await ok('caw_harmony', {}))['key'] as Map;
      expect(key['stated'], 'A major');
      expect(key['note'], contains('write to what sounds'));
    });

    test('step_beats, an explicit span, and refusals', () async {
      final h = await ok('caw_harmony', {'start': {'bar': 9}, 'end': {'bar': 11}, 'step_beats': 4});
      expect((h['steps'] as List).length, 2);
      expect((h['steps'] as List).first, containsPair('chord', isA<String>()));
      await expectLater(tools.call('caw_harmony', {'step_beats': 0.01}, caller), throwsArgumentError);
      await expectLater(tools.call('caw_harmony', {'start': {'bar': 1}, 'end': {'bar': 200}, 'step_beats': 0.25}, caller),
          throwsArgumentError);
    });

    test('reads never ask, whatever the level', () async {
      settings.autoAllow = AutoAllow.nothing;
      for (final t in ['caw_harmony', 'caw_help', 'caw_context']) {
        expect((await tools.call(t, const {}, caller)).isError, false, reason: t);
      }
      expect((await tools.call('caw_read_notes', {'id': node('pattern', 'mbass')}, caller)).isError, false);
    });
  });

  group('music theory', () {
    test('Krumhansl-Kessler: a C major scale reads as C major, an A natural minor tune as A minor', () {
      final cMajor = List<double>.filled(12, 0);
      for (final pc in [0, 2, 4, 5, 7, 9, 11]) {
        cMajor[pc] = pc == 0 || pc == 7 ? 3 : pc == 4 ? 2 : 1;
      }
      expect(estimateKey(cMajor)!.key, MusicKey.parse('C major'));
      final aMinor = List<double>.filled(12, 0);
      for (final (pc, w) in [(9, 4.0), (0, 2.0), (4, 3.0), (11, 1.0), (2, 1.0), (5, 1.0), (7, 1.0)]) {
        aMinor[pc] = w;
      }
      expect(estimateKey(aMinor)!.key.name, 'A minor');
    });

    test('chord labels, modes and key names', () {
      expect(chordLabel([40, 47, 55]), 'Em');
      expect(chordLabel([52, 60, 67]), 'C/E');
      expect(chordLabel([53, 57, 60, 64]), 'Fmaj7');
      expect(chordLabel([40, 47]), 'E5');
      expect(chordLabel([]), 'silence');
      expect(modeOf(4, [4, 5, 7, 9, 11, 0, 2]), 'E phrygian');
      expect(modeOf(4, [4, 5, 7, 9, 10, 0, 2]), 'E locrian');
      expect(MusicKey.parse('A minor')!.name, 'A minor');
      expect(MusicKey.parse('Bb')!.name, 'B♭ major');
      expect(MusicKey.parse('nonsense'), isNull);
      expect(noteName(60), 'C4');
    });
  });

  group('context in bars and beats', () {
    test('caw_context gives the loop as bars, every clip\'s range and loop, the patterns as text and the sounding key', () async {
      final c = await ok('caw_context', const {});
      final loop = c['loop'] as Map;
      expect(loop['range'], 'bars 9–16');
      expect(loop['length_bars'], 8.0);
      expect(loop['length_beats'], 32.0);
      expect([for (final x in loop['clips_sounding'] as List) (x as Map)['track_name']], containsAll(['Bass', 'Pad']));
      expect(c['warnings'], [contains('loop_bars (4)')]);
      final tracks = (c['tracks'] as List).cast<Map>();
      final pad = tracks.firstWhere((t) => t['name'] == 'Pad');
      expect(pad['instrument'], contains('org.caw.sampler'));
      final clip = (pad['clips'] as List).single as Map;
      expect(clip['range'], 'bars 9–16');
      expect(clip['loop_length_beats'], 16.0);
      expect(clip['repeats'], 2.0);
      final patterns = (c['patterns'] as List).cast<Map>();
      expect(patterns.firstWhere((p) => p['name'] == 'Bass')['text'], contains('A#1'));
      expect(jsonEncode(c), isNot(contains('"midi"')));
      expect((c['key'] as Map)['stated'], 'unset (default A minor)');
      expect(c.containsKey('markers'), isFalse);  // none in this song
    });

    test('caw_context lists markers and sections in bars, in song order', () async {
      host.project.markers
        ..add(MarkerDoc(id: 'k2', name: 'Chorus', startSteps: 128, endSteps: 192))
        ..add(MarkerDoc(id: 'k1', name: 'Drop', startSteps: 68));
      final c = await ok('caw_context', const {});
      final m = (c['markers'] as List).cast<Map>();
      expect([for (final x in m) x['name']], ['Drop', 'Chorus']);
      expect(m[0]['kind'], 'marker');
      expect((m[0]['start'] as Map)['bar'], 5);
      expect((m[0]['start'] as Map)['beat'], 2.0);
      expect(m[1]['kind'], 'section');
      expect(m[1]['range'], 'bars 9–12');
      expect(m[1]['id'], 'k2');
    });

    test('caw_read_node gives a clip\'s times in bars', () async {
      final r = await ok('caw_read_node', {'id': node('clip', 'cbass')});
      expect((r['time'] as Map)['range'], 'bars 9–16');
      expect((r['time'] as Map)['loop_length_bars'], 4.0);
    });
  });

  group('caw_place over the loop range', () {
    test('notes make a clip filling the loop exactly, looping at the length the others use', () async {
      final r = await ok('caw_place', {'track': node('track', 'lkeys'), 'at': {'loop': true},
        'notes': [{'pitch': 64, 'start_beats': 0, 'length_beats': 4}]});
      expect(r['status'], 'applied');
      final clip = host.project.layers.firstWhere((l) => l.id == 'lkeys').clips.single;
      expect(clip.startSteps, 128);
      expect(clip.lengthSteps, 128);
      final m = host.project.module(clip.patternId)!;
      expect(PatternDoc.parse(m.source).doc!.lengthSteps(4), 64);
      expect(m.name, 'Keys 1', reason: 'named after its track');
      expect(PatternDoc.parse(m.source).doc!.name, 'Keys 1');
    });

    test('a pattern clip takes the neighbours\' loop length; a track with a clip there is refused', () async {
      final r = await ok('caw_place', {'track': node('track', 'lkeys'), 'at': {'loop': true}, 'pattern': node('pattern', 'mbeat')});
      expect(r['status'], 'applied');
      final clip = host.project.layers.firstWhere((l) => l.id == 'lkeys').clips.single;
      expect(clip.loopSteps, 64);
      final refused = await tools.call('caw_place', {'track': node('track', 'lbass'), 'at': {'loop': true},
        'notes': [{'pitch': 40}]}, caller);
      expect(refused.isError, true);
      expect(refused.text, contains('caw_edit_notes'));
    });
  });

  group('instrument templates', () {
    test('caw_list_templates offers a piano, and caw_add_track makes a Starling piano with its preset', () async {
      host.components = [...host.components, _starling];
      final list = (await ok('caw_list_templates', const {}))['templates'] as List;
      final piano = list.cast<Map>().firstWhere((t) => t['name'] == 'Piano');
      expect(piano['id'], 'instrument:org.caw.starling:0');
      expect(piano['presets'], ['Grand piano', 'Upright']);
      settings.autoAllow = AutoAllow.edits;
      settings.addRule(AgentCategory.structure, AgentIdentity.local);
      final r = await ok('caw_add_track', {'template': piano['id'], 'name': 'Piano', 'preset': 'Upright'});
      expect(r['status'], 'applied', reason: '$r');
      final l = host.project.layers.last;
      expect(l.name, 'Piano');
      expect(l.instrument!.id, 'org.caw.starling');
      expect(l.instrument!.preset, 'Upright');
      expect(l.instrument!.params['variant'], 0);
      final bad = await tools.call('caw_add_track', {'template': piano['id'], 'preset': 'Classical guitar'}, caller);
      expect(bad.isError, true);
    });
  });

  group('presets', () {
    final kick = UserPreset(id: 'up_1_1_1', kind: UserPresetKind.device, name: 'kick', category: 'Drums',
        device: const PresetDevice('org.caw.starling', {'variant': 0, 'room': 0.9}, state: 'c3RhdGU='), modified: DateTime.utc(2026));
    final track = UserPreset(id: 'up_2_2_2', kind: UserPresetKind.track, name: 'track',
        instrument: const PresetDevice('org.caw.starling', {'variant': 1}),
        effects: const [PresetDevice('caw.gain', {'gain': 0.5})], modified: DateTime.utc(2026));
    setUp(() {
      host.components = [...host.components, _starling];
      host.userPresets = [kick, track];
      settings.autoAllow = AutoAllow.editsAndDeletes;
      settings.addRule(AgentCategory.structure, AgentIdentity.local);
    });

    test('caw_list_presets lists built-in and the user\'s own, by component and kind', () async {
      final all = (await ok('caw_list_presets', const {}))['presets'] as List;
      expect(all.cast<Map>().firstWhere((p) => p['source'] == 'built-in')['presets'], contains('Grand piano'));
      final starling = ((await ok('caw_list_presets', {'component': 'org.caw.starling'}))['presets'] as List).cast<Map>();
      expect(starling.map((p) => p['preset']), containsAll(['Grand piano', 'Upright', 'user:up_1_1_1', 'user:up_2_2_2']));
      final tracks = ((await ok('caw_list_presets', {'kind': 'track'}))['presets'] as List).cast<Map>();
      expect(tracks.single['template'], 'preset:up_2_2_2');
      expect(tracks.single['effects'], ['caw.gain']);
      final templates = ((await ok('caw_list_templates', const {}))['templates'] as List).cast<Map>();
      expect(templates.map((t) => t['id']), contains('preset:up_2_2_2'));
    });

    test('caw_add_track from the user\'s track preset loads its instrument and effects', () async {
      final r = await ok('caw_add_track', {'template': 'preset:up_2_2_2'});
      expect(r['status'], 'applied', reason: '$r');
      final l = host.project.layers.last;
      expect(l.name, 'track');
      expect(l.instrument!.params['variant'], 1);
      expect(l.components.single.id, 'caw.gain');
      expect(l.components.single.params['gain'], 0.5);
    });

    test('caw_add_device with a preset, then caw_set_device loads another and bypasses; each undoes in one step', () async {
      final keys = node('track', 'lkeys');
      final r = await ok('caw_add_device', {'track': keys, 'component': 'org.caw.starling', 'instrument': true,
        'preset': 'Grand piano'});
      expect(r['status'], 'applied', reason: '$r');
      var inst = host.project.layers.firstWhere((l) => l.id == 'lkeys').instrument!;
      expect(inst.params['room'], 0.3);
      expect(inst.preset, isNull, reason: 'as the preset browser loads one: every value set, no preset name left');
      final r2 = await ok('caw_set_device', {'device': inst.uid, 'preset': 'kick', 'bypass': true});
      expect(r2['status'], 'applied', reason: '$r2');
      inst = host.project.layers.firstWhere((l) => l.id == 'lkeys').instrument!;
      expect(inst.params['room'], 0.9);
      expect(inst.state, 'c3RhdGU=', reason: 'a user preset carries its saved state');
      expect(inst.bypass, true);
      expect(inst.preset, isNull);
      final undo = await ok('caw_undo_edit', {'id': r2['id']});
      expect(undo['status'], 'applied', reason: '$undo');
      expect(undo['undoOf'], r2['id']);
      inst = host.project.layers.firstWhere((l) => l.id == 'lkeys').instrument!;
      expect(inst.params['room'], 0.3);
      expect(inst.bypass, false);
      final bad = await tools.call('caw_set_device', {'device': inst.uid, 'preset': 'Nope'}, caller);
      expect(bad.isError, true);
      expect(bad.text, contains('Grand piano'));
    });

    test('replace swaps a built-in instrument in one plain edit; a third-party one asks', () async {
      final pad = node('track', 'lpad');
      final taken = await tools.call('caw_add_device', {'track': pad, 'component': 'org.caw.starling', 'instrument': true}, caller);
      expect(taken.isError, true);
      expect(taken.text, contains('replace: true'));
      host.components = [...host.components,
        const NativeComponentInfo(id: 'org.caw.sampler', name: 'Sampler', role: 'instrument', builtin: true)];
      settings.autoAllow = AutoAllow.edits;
      final r = await ok('caw_add_device', {'track': pad, 'component': 'org.caw.starling', 'instrument': true,
        'replace': true, 'preset': 'Upright'});
      expect(r['status'], 'applied', reason: '$r');
      expect(host.project.layers.firstWhere((l) => l.id == 'lpad').instrument!.id, 'org.caw.starling');
      host.project.layers.firstWhere((l) => l.id == 'lkeys').instrument = ComponentUseDoc('com.vendor.synth');
      host.components = [...host.components,
        const NativeComponentInfo(id: 'com.vendor.synth', name: 'Synth', role: 'instrument')];
      final asks = await ok('caw_add_device', {'track': node('track', 'lkeys'), 'component': 'org.caw.starling',
        'instrument': true, 'replace': true});
      expect(asks['status'], 'pending', reason: '$asks');
    });

    test('request_key answers a repeat with the first result; label is what the user sees', () async {
      final args = {'track': node('track', 'lbass'), 'volume': 0.5, 'request_key': 'k1', 'label': 'Quieter bass'};
      final first = await ok('caw_set_track', args);
      final again = await ok('caw_set_track', args);
      expect(again['id'], first['id']);
      final reqs = ((await ok('caw_list_edits', const {}))['requests'] as List).cast<Map>();
      expect(reqs.where((r) => r['tool'] == 'caw_set_track').length, 1);
      expect(reqs.last['label'], 'Quieter bass');
      final other = await ok('caw_set_track', {...args, 'volume': 0.6, 'request_key': 'k2'});
      expect(other['id'], isNot(first['id']));
      final listed = (await ok('caw_help', const {}))['guide'] as String;
      expect(listed, isNotEmpty);
      final schema = tools.tools.firstWhere((t) => t.name == 'caw_set_track').inputSchema['properties'] as Map;
      expect(schema.keys, containsAll(['request_key', 'label']));
    });

    test('a retry of a request still waiting gets the waiting one back', () async {
      settings.autoAllow = AutoAllow.nothing;
      final args = {'track': node('track', 'lbass'), 'mute': true};
      final a = await ok('caw_set_track', args);
      final b = await ok('caw_set_track', args);
      expect(a['status'], 'pending');
      expect(b['id'], a['id']);
    });

    test('a sidechain key through caw_add_device and caw_set_device, as the key picker sets it', () async {
      host.components = [...host.components,
        const NativeComponentInfo(id: 'org.caw.compressor', name: 'Compressor', role: 'effect', builtin: true)];
      final r = await ok('caw_add_device', {'track': node('track', 'lbass'), 'component': 'org.caw.compressor',
        'key': {'track': node('track', 'ldrums'), 'tap': 'post'}});
      expect(r['status'], 'applied', reason: '$r');
      var comp = host.project.layers.firstWhere((l) => l.id == 'lbass').components.single;
      expect(comp.key!.layer, 'ldrums');
      expect(comp.key!.pre, false);
      expect(comp.params['sidechain'], 1, reason: 'a compressor listens to its key (Sidechain: External)');
      final self = await tools.call('caw_set_device', {'device': comp.uid, 'key': {'track': node('track', 'lbass')}}, caller);
      expect(self.isError, true);
      final off = await ok('caw_set_device', {'device': comp.uid, 'key': false});
      expect(off['status'], 'applied', reason: '$off');
      comp = host.project.layers.firstWhere((l) => l.id == 'lbass').components.single;
      expect(comp.key, isNull);
      expect(comp.params['sidechain'], 0);
    });

    test('labels name tracks and devices, and say which values change', () async {
      final r = await ok('caw_set_track', {'track': node('track', 'lbass'), 'volume': 0.5, 'mute': true});
      final req = (await ok('caw_list_edits', const {}))['requests'] as List;
      expect((req.last as Map)['label'], 'Change Bass: volume 0.5 (-6.0 dB), mute on', reason: '$r');
    });
  });

  group('parameters as a lookup', () {
    final builtin = NativeComponentInfo.listFromJson(
        jsonDecode(File('test/fixtures/builtin_components.json').readAsStringSync()) as Map<String, dynamic>);
    Future<Map> params(Map<String, Object?> a) => ok('caw_component_params', a);
    Map<Object?, Map> byId(Map r) => {for (final p in (r['parameters'] as List).cast<Map>()) p['id']: p};

    test('caw_component_params: labels, groups, scale, inert switches, filters, and no 64 cap', () async {
      host.components = builtin;
      final drive = byId(await params({'component': 'org.caw.drums', 'prefix': 'kit_drive'}));
      expect(drive['kit_drive_type']!['values'], containsPair('0', 'Off'));
      expect(drive['kit_drive_type']!['group'], 'kit/drive');
      expect(drive['kit_drive']!['inert_when'], 'kit_drive_type is 0 (Off)');
      expect(drive['kit_drive_type']!.containsKey('inert_when'), false);
      // The EQ's 107 parameters at once; band 1's default type is 4, the descriptor's "Low cut 24".
      final eq = await params({'component': 'org.caw.eq', 'search': 'b'});
      expect((eq['parameters'] as List).length, greaterThan(64));
      final eqp = byId(eq);
      expect((eqp['b1_type']!['values'] as Map)['4'], 'Low cut 24');
      expect(eqp['b1_type']!['default'], 4);
      expect((eqp['b8_type']!['values'] as Map)['1'], 'Low shelf');
      expect(eqp['b8_freq']!['inert_when'], 'b8_on is 0 (Off)');
      expect(eqp['b8_freq']!['unit'], 'Hz');
      expect(eqp['b8_freq']!['scale'], 'exp');
      // Rook's 14,280 parameters: the 40 kit-wide ones, and each pad's 217 once as a template, with the pad-note rule.
      final rook = await params({'component': 'org.caw.drums'});
      expect(rook['parameterCount'], 14280);
      expect((rook['parameters'] as List).length, 40);
      final repeated = (rook['repeated'] as List).cast<Map>();
      final pads = repeated.firstWhere((f) => f['count'] == 64);
      expect(pads['slots'], 'a1-a16, b1-b16, c1-c16, d1-d16');
      expect(pads['per_slot'], 217);
      expect((pads['names_by_group'] as Map)['click'], contains('click_type'));
      expect(repeated.firstWhere((f) => f['count'] == 16)['slots'], 'pc1-pc16');
      expect(rook['note'], contains('base_note + n - 1'));
      expect(jsonEncode(rook).length, lessThan(16000));
      final pad = await params({'component': 'org.caw.drums', 'prefix': 'a1_'});
      expect((pad['parameters'] as List).length, 217);
      final click = byId(await params({'component': 'org.caw.drums', 'group': 'a1/click'}));
      expect(click.keys, containsAll(['a1_click_on', 'a1_click_type', 'a1_click_level']));
      expect(click['a1_click_type']!['values'], isA<Map>());
      expect(click['a1_click_level']!['inert_when'], 'a1_click_on is 0 (Off)');
      final note = byId(await params({'component': 'org.caw.drums', 'ids': ['a1_note']}))['a1_note']!;
      expect((note['values'] as Map)['0'], 'Auto');
      expect(note['values_cut'], contains('131'));
      final missing = await tools.call('caw_component_params', {'component': 'nope'}, caller);
      expect(missing.isError, true);
    });

    test('built-in presets through caw_set_device give what the preset browser gives, every value in its variant\'s range',
        () async {
      host.components = builtin;
      settings.autoAllow = AutoAllow.editsAndDeletes;
      final drums = host.project.layers.firstWhere((l) => l.id == 'ldrums');
      for (final (component, preset) in const [
        ('org.caw.drums', 'Kit: Jazz brushes'),
        ('org.caw.drums', 'Kit: Electro'),
        ('org.caw.delay', 'Swing echoes'),
        ('org.caw.tremolo', 'Triplet swirl'),
        ('org.caw.compressor', 'Master glue'),
      ]) {
        ComponentUseDoc device() => component == 'org.caw.drums'
            ? host.project.layers.firstWhere((l) => l.id == 'ldrums').instrument!
            : host.project.layers.firstWhere((l) => l.id == 'ldrums').components.lastWhere((c) => c.id == component);
        if (component != 'org.caw.drums') {
          await ok('caw_add_device', {'track': node('track', 'ldrums'), 'component': component});
        }
        final r = await ok('caw_set_device', {'device': device().uid, 'preset': preset});
        expect(r['status'], 'applied', reason: '$preset: $r');
        // The browser shows a preset under the variant it names and loads it with DevicePresets.apply.
        final base = builtin.firstWhere((c) => c.id == component);
        final values = base.presets.firstWhere((p) => p.name == preset).params;
        final info = base.forValues(values);
        final want = DevicePreset(preset, values).resolve(info);
        final use = device();
        expect(use.params, want, reason: preset);
        expect(use.preset, isNull, reason: preset);
        for (final q in info.parameters) {
          final v = use.params[q.id]!;
          expect(v >= q.min && v <= q.max, isTrue, reason: '$preset: ${q.id} $v outside ${q.min}..${q.max}');
        }
        // The read shows the variant's knobs: Talon Bus's ratio and release are picks, read as their labels.
        if (preset == 'Master glue') {
          final read = await ok('caw_device_params', {'device': use.uid, 'all': true});
          final byId = {for (final v in (read['values'] as List).cast<Map>()) v['id']: v};
          expect(byId['ratio']!['label'], '1.5:1', reason: '${byId['ratio']}');
          final release = info.parameters.firstWhere((q) => q.id == 'release');
          expect(byId['release']!['label'], release.choices[4], reason: '${byId['release']}');
        }
      }
      expect(drums.instrument, isNotNull);
    });

    test('caw_device_params: the preset under the device\'s own values, with labels', () async {
      host.components = builtin;
      final kit = host.project.layers.firstWhere((l) => l.id == 'ldrums').instrument!;
      final rook = builtin.firstWhere((c) => c.id == 'org.caw.drums');
      final preset = rook.presets.firstWhere((p) => p.params.containsKey('kit_drive_type') || p.params.length > 20);
      kit
        ..preset = preset.name
        ..params['a1_level'] = -3;
      final r = await ok('caw_device_params', {'device': kit.uid, 'prefix': 'a1_'});
      final values = {for (final v in (r['values'] as List).cast<Map>()) v['id']: v};
      expect(values['a1_level']!['value'], -3);
      expect(values['a1_level']!['from'], 'set');
      final fromPreset = values.values.where((v) => v['from'] == 'preset');
      expect(fromPreset, isNotEmpty, reason: 'the preset\'s values show where the device leaves them');
      expect(values.values.every((v) => v['id'] != null), true);
      // Every value of the pad, defaults too, with all: true.
      final full = await ok('caw_device_params', {'device': kit.uid, 'prefix': 'a1_', 'all': true});
      final every = {for (final v in (full['values'] as List).cast<Map>()) v['id']: v};
      expect(every['a1_type']!['label'], isA<String>());
      expect(every.length, 217);
      expect(values.length, lessThan(217), reason: 'without all, only values away from their defaults');
      final whole = await ok('caw_device_params', {'device': kit.uid});
      expect(whole['left_out'], contains('defaults'));
      expect(r['preset'], preset.name);
    });
  });

  group('weight', () {
    test('results are compact JSON; big parameter maps are cut to their first entries with a count', () async {
      host.project.layers.firstWhere((l) => l.id == 'ldrums').instrument!.params
          .addAll({for (var i = 0; i < 300; i++) 'p$i': i.toDouble()});
      final r = await tools.call('caw_read_node', {'id': node('track', 'ldrums'), 'depth': 2}, caller);
      expect(r.text, isNot(contains('\n ')));
      final dev = (((r.structured!['children'] as Map)['instrument'] as List).single as Map)['fields'] as Map;
      expect((dev['params'] as Map)['entries'], 300);
      expect(((dev['params'] as Map)['first'] as Map).length, 24);
      expect(jsonEncode(await ok('caw_context', const {})), isNot(contains('p299')));
    });

    test('caw_list_components is a compact catalogue, filtered by role or ids', () async {
      host.components = [...host.components, _starling];
      final all = (await ok('caw_list_components', const {}))['components'] as List;
      expect(all.cast<Map>().every((c) => !c.containsKey('parameters')), true);
      final starling = all.cast<Map>().firstWhere((c) => c['id'] == 'org.caw.starling');
      expect(starling['description'], contains('grand piano'));
      expect(starling['models'], ['Piano', 'Classical guitar', 'Harp']);
      expect(starling['presets'], contains('Grand piano'));
      final inst = (await ok('caw_list_components', {'role': 'instrument'}))['components'] as List;
      expect(inst.map((c) => (c as Map)['id']), ['org.caw.starling']);
      final one = (await ok('caw_list_components', {'ids': ['org.caw.starling']}))['components'] as List;
      expect((one.single as Map)['parameterCount'], 2);
      expect((one.single as Map).containsKey('parameters'), false);
    });

    test('caw_schema names the fields this project\'s nodes hold and a real id per kind', () async {
      final s = (await ok('caw_schema', const {}))['schema'] as Map;
      final track = (s['kinds'] as Map)['track'] as Map;
      expect(track['fields'], containsAll(['id', 'name', 'volume']));
      expect(track['exampleId'], node('track', 'lbass'));
      expect(((s['kinds'] as Map)['pattern'] as Map)['fields'], contains('midi'));
    });
  });

  group('groups', () {
    test('a folder track, a track made inside it, a track moved in and out; a folder never goes into itself', () async {
      settings.autoAllow = AutoAllow.editsAndDeletes;
      settings.addRule(AgentCategory.structure, AgentIdentity.local);
      final f = await ok('caw_add_track', {'folder': true, 'name': 'Drums bus'});
      expect(f['status'], 'applied', reason: '$f');
      final folderNode = ((f['created'] as List).cast<Map>()).firstWhere((c) => c['kind'] == 'track')['id'] as String;
      final folder = host.project.layers.last;
      expect((folder.isFolder, folder.busEnabled, folder.name), (true, true, 'Drums bus'));
      await ok('caw_add_track', {'name': 'Hats', 'parent': folderNode});
      expect(host.project.layers.last.parentId, folder.id);
      final moved = await ok('caw_set_track', {'track': node('track', 'ldrums'), 'parent': folderNode});
      expect(moved['status'], 'applied', reason: '$moved');
      final ids = host.project.layers.map((l) => l.id).toList();
      expect(host.project.layers.firstWhere((l) => l.id == 'ldrums').parentId, folder.id);
      expect(ids.indexOf('ldrums'), greaterThan(ids.indexOf(folder.id)), reason: 'inside: after its folder');
      await ok('caw_set_track', {'track': node('track', 'ldrums'), 'parent': 'root'});
      expect(host.project.layers.firstWhere((l) => l.id == 'ldrums').parentId, isNull);
      final self = await tools.call('caw_set_track', {'track': folderNode, 'parent': folderNode}, caller);
      expect(self.isError, true);
      final notFolder = await tools.call('caw_set_track', {'track': node('track', 'lpad'), 'parent': node('track', 'lbass')}, caller);
      expect(notFolder.isError, true);
    });
  });

  test('the AI undoes its own track added inside a folder between other tracks', () async {
    settings.autoAllow = AutoAllow.editsAndDeletes;
    settings.addRule(AgentCategory.structure, AgentIdentity.local);
    final f = await ok('caw_add_track', {'folder': true, 'name': 'Drums bus'});
    final folderNode = ((f['created'] as List).cast<Map>()).firstWhere((c) => c['kind'] == 'track')['id'] as String;
    await ok('caw_add_track', {'name': 'Hats', 'parent': folderNode});
    await ok('caw_add_track', {'name': 'Tail'});
    final before = [for (final l in host.project.layers) l.name];
    // Inside the folder: it lands between Hats and Tail, so every track after it moves down a place.
    final snare = await ok('caw_add_track', {'name': 'Snare', 'parent': folderNode});
    expect(snare['status'], 'applied', reason: '$snare');
    final names = [for (final l in host.project.layers) l.name];
    expect(names.indexOf('Snare'), lessThan(names.indexOf('Tail')));
    final undo = await tools.call('caw_undo_edit', {'id': snare['id']}, caller);
    expect(undo.isError, false, reason: undo.text);
    expect([for (final l in host.project.layers) l.name], before);
  });

  group('mix ranges', () {
    test('track volume takes the app\'s whole range: up to +12 dB, the same as sends and the faders', () async {
      expect(agentMaxTrackGain, kMaxMixGain);
      expect(AgentSend.maxLevel, kMaxMixGain);
      settings.autoAllow = AutoAllow.editsAndDeletes;
      final r = await tools.call('caw_set_track', {'track': node('track', 'lbass'), 'volume': 1.5}, caller);
      expect(r.isError, false, reason: r.text);
      expect(host.project.layers.firstWhere((l) => l.id == 'lbass').volume, 1.5);
      await expectLater(tools.call('caw_set_track', {'track': node('track', 'lbass'), 'volume': 4.5}, caller),
          throwsArgumentError);
      final c = await ok('caw_context', {});
      final bass = ((c['tracks'] as List).cast<Map>()).firstWhere((t) => t['name'] == 'Bass');
      expect(bass['volume_db'], closeTo(3.5, 0.05));
    });

    test('an automated volume trims the lane: the fader moves and the lane\'s points stay', () async {
      settings.autoAllow = AutoAllow.editsAndDeletes;
      final bass = host.project.layers.firstWhere((l) => l.id == 'lbass')..volume = 1;
      bass.automation.add(AutomationLaneDoc(target: 'volume',
          points: [AutomationPointDoc(step: 0, value: 0.5), AutomationPointDoc(step: 64, value: 1)]));
      final r = await ok('caw_set_track', {'track': node('track', 'lbass'), 'volume': 0.5});
      expect(r['status'], 'applied', reason: '$r');
      final after = host.project.layers.firstWhere((l) => l.id == 'lbass');
      expect(after.volume, 0.5);
      expect(after.automation.single.points.map((p) => p.value), [0.5, 1]);
    });
  });
}
