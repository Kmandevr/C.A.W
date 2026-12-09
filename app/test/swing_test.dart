// Swing (lib/model/swing.dart): the project round trip with old files loading straight, the engine's JSON, the
// played positions matching the engine's (engine/tests/swing_test.cpp), a slider drag as one undo step through the
// AI connector's edits, and the AI tools: caw_set_swing, caw_set_song's and caw_set_track's swing, and caw_context
// and caw_read_notes reporting it.
import 'dart:convert';

import 'package:caw/model/ai/ai_actions.dart';
import 'package:caw/model/ai/ai_workspace.dart';
import 'package:caw/model/project.dart';
import 'package:caw/model/swing.dart';
import 'package:caw/model/tempo_map.dart';
import 'package:caw_collab/mcp.dart';
import 'package:flutter_test/flutter_test.dart';

import 'ai_fake_host.dart';

ProjectDoc _project() => ProjectDoc(id: 'song', name: 'Song', bpm: 120,
    timeSignatures: const [TimeSignature(0, 0, 4, 4)], modules: [
      ModuleDoc(id: 'hat', name: 'Hats', source: '---\nkind: pattern\nlength: 16\n---\n0 F#2 1\n1 F#2 1\n2 F#2 1\n3 F#2 1\n'),
      ModuleDoc(id: 'bass', name: 'Bass', source: '---\nkind: pattern\nlength: 16\n---\n0 A1 2\n2 A1 1\n'),
    ], layers: [
      LayerDoc(id: 'drums', name: 'Drums', color: 0, clips: [ClipDoc(id: 'c1', patternId: 'hat', lengthSteps: 16)]),
      LayerDoc(id: 'low', name: 'Low', color: 1, clips: [ClipDoc(id: 'c2', patternId: 'bass', lengthSteps: 16)]),
    ]);

void main() {
  group('the setting', () {
    test('swingStep puts the off-beat where the engine does, for each grid and amount', () {
      expect(swingStep(1, Swing.straight), 1);
      expect(swingStep(1, const Swing(amount: 100)), closeTo(4 / 3, 1e-12));
      expect(swingStep(1, const Swing(amount: 50)), closeTo(2 * 350 / 600, 1e-12));
      expect(swingStep(2, const Swing(amount: 100, grid: 8)), closeTo(8 / 3, 1e-12));
      expect(swingStep(2, const Swing(amount: 25, grid: 8)), closeTo(4 * 325 / 600, 1e-12));
      expect(swingStep(0.5, const Swing(amount: 100)), closeTo(2 / 3, 1e-12));
      expect(swingStep(5, const Swing(amount: 100, grid: 8), limit: 6), 5);  // a pair the pattern's end cuts
      // Snap (1/8 at 50 % and over) as engine/tests/swing_test.cpp checks it: 1 on the triplet, 3 on the off-beat
      // when no note of its pitch is there, else in proportion.
      final played = swungNotes([
        (at: 0.0, len: 1.0, pitch: 48.0, slideTo: -1), (at: 1.0, len: 1.0, pitch: 48.0, slideTo: -1),
        (at: 3.0, len: 1.0, pitch: 52.0, slideTo: -1), (at: 4.0, len: 1.0, pitch: 48.0, slideTo: -1),
        (at: 6.0, len: 1.0, pitch: 55.0, slideTo: -1), (at: 7.0, len: 1.0, pitch: 55.0, slideTo: -1),
      ], const Swing(amount: 100, grid: 8), limit: 8);
      final at = [for (final p in played) p.at];
      for (final (got, want) in [
        (at[0], 0.0), (at[1], 4 / 3), (at[2], 8 / 3), (at[3], 4.0), (at[4], 4 + 8 / 3), (at[5], 4 + 10 / 3),
      ]) {
        expect(got, closeTo(want, 1e-12));
      }
      expect(const Swing(amount: 50, grid: 8).snaps, isTrue);
      expect(const Swing(amount: 49, grid: 8).snaps, isFalse);
      expect(const Swing(amount: 100).snaps, isFalse);
    });

    test('the project file keeps the song\'s, a track\'s, a pattern\'s and a clip\'s swing; old files play straight', () {
      final p = _project()
        ..swing = const Swing(amount: 60, grid: 8)
        ..layers[0].swing = Swing.straight
        ..layers[1].clips[0].swing = const Swing(amount: 30, offGrid: SwingOffGrid.proportional)
        ..modules[1].swing = const Swing(amount: 80);
      final back = ProjectDoc.fromJson(jsonDecode(jsonEncode(p.toJson())) as Map<String, dynamic>);
      expect(back.swing, const Swing(amount: 60, grid: 8));
      expect(back.layers[0].swing, Swing.straight);
      expect(back.layers[1].swing, isNull);
      expect(back.layers[1].clips[0].swing, const Swing(amount: 30, offGrid: SwingOffGrid.proportional));
      expect(back.modules.firstWhere((m) => m.id == 'bass').swing, const Swing(amount: 80));
      // An older file has no swing anywhere: straight, and nothing written for it.
      final old = _project().toJson()..remove('swing');
      expect(jsonEncode(old), isNot(contains('swing')));
      final loaded = ProjectDoc.fromJson(jsonDecode(jsonEncode(old)) as Map<String, dynamic>);
      expect(loaded.swing.on, isFalse);
      expect(loaded.layers.every((l) => l.swing == null && l.clips.every((c) => c.swing == null)), isTrue);
      // Untrusted values are dropped (the part follows), never thrown.
      for (final bad in [{'amount': 101}, {'amount': 12.5}, {'amount': -1}, {'amount': 50, 'grid': '1/4'}, 7, 'loose']) {
        expect(Swing.fromJson(bad), isNull, reason: '$bad');
      }
    });

    test('the engine gets every swing that plays, and none for a straight song', () {
      final p = _project();
      expect(p.toEngineJson(), isNot(contains('swing')));
      p
        ..swing = const Swing(amount: 66, grid: 8)
        ..layers[0].swing = Swing.straight
        ..layers[1].clips[0].swing = const Swing(amount: 20, offGrid: SwingOffGrid.snap)
        ..modules[0].swing = const Swing(amount: 10);
      final j = jsonDecode(p.toEngineJson()) as Map<String, dynamic>;
      expect(j['swing'], {'amount': 66, 'grid': '1/8'});
      expect((j['layers'] as List)[0]['swing'], 'off');
      expect(((j['layers'] as List)[1]['clips'] as List)[0]['swing'], {'amount': 20, 'grid': '1/16', 'offgrid': 'snap'});
      expect((j['modules'] as List).firstWhere((m) => m['id'] == 'hat')['swing'], {'amount': 10, 'grid': '1/16'});
    });
  });

  group('the AI connector', () {
    late FakeAgentHost host;
    late AppAgentWorkspace ws;
    late CawAgentTools tools;
    late ConnectorSettings settings;
    const caller = McpCaller(clientName: 'Test', protocolVersion: '2026-07-28');

    setUp(() {
      host = FakeAgentHost(_project());
      ws = AppAgentWorkspace(host);
      settings = ConnectorSettings(approvalWaitSeconds: 0);
      tools = CawAgentTools(workspace: ws, book: AgentEditBook(workspace: ws, settings: () => settings), settings: () => settings);
    });

    String node(String kind, String id) => nodeOfProjectId(ws.readTree()!, kind, id)!;
    Future<Map<String, Object?>> ok(String tool, Map<String, Object?> a) async {
      final r = await tools.call(tool, a, caller);
      expect(r.isError, false, reason: r.text);
      return r.structured!;
    }

    test('caw_set_swing sets the song\'s and parts\' swing in one undoable edit', () async {
      final r = await ok('caw_set_swing', {'project': true, 'swing': {'amount': 60, 'grid': '1/8'}});
      expect(r['status'], 'applied', reason: '$r');
      expect(host.project.swing, const Swing(amount: 60, grid: 8));
      await ok('caw_set_swing', {'ids': [node('track', 'drums'), node('clip', 'c2')], 'swing': 'off'});
      await ok('caw_set_swing', {'ids': [node('pattern', 'bass')], 'swing': {'amount': 25}});
      expect(host.project.layers[0].swing, Swing.straight);
      expect(host.project.layers[1].clips[0].swing, Swing.straight);
      expect(host.project.module('bass')!.swing, const Swing(amount: 25));
      // follow gives it back.
      await ok('caw_set_swing', {'ids': [node('clip', 'c2')], 'swing': 'follow'});
      expect(host.project.layers[1].clips[0].swing, isNull);
      // Undo takes the song's back.
      await ok('caw_undo_edit', {'id': r['id']});
      expect(host.project.swing.on, isFalse);
      // Refused: no scope, a bad amount, a song that follows, a node that isn't a part.
      for (final bad in [
        {'swing': 'off'},
        {'project': true, 'swing': {'amount': 150}},
        {'project': true, 'swing': 'follow'},
        {'ids': ['nope'], 'swing': 'off'},
      ]) {
        // Arguments that don't fit throw (the server answers them as an error); a node that isn't a part fails the edit.
        try {
          final res = await tools.call('caw_set_swing', bad, caller);
          expect(res.isError || res.structured?['status'] == 'failed', isTrue, reason: '$bad: ${res.text}');
        } on ArgumentError catch (e) {
          expect(e.message, contains(RegExp('swing|project|song')), reason: '$bad');
        }
      }
    });

    test('caw_set_song and caw_set_track take swing', () async {
      await ok('caw_set_song', {'swing': {'amount': 40}});
      expect(host.project.swing, const Swing(amount: 40));
      await ok('caw_set_track', {'track': node('track', 'drums'), 'swing': 'off'});
      expect(host.project.layers[0].swing, Swing.straight);
    });

    test('caw_context and caw_read_notes report the swing each part plays with', () async {
      host.project
        ..swing = const Swing(amount: 60, grid: 8)
        ..layers[0].swing = Swing.straight;
      final ctx = await ok('caw_context', {});
      final swing = ctx['swing'] as Map;
      expect(swing['song'], {'amount': 60, 'grid': '1/8', 'offgrid': 'snap'});
      expect((swing['tracks'] as List).single, containsPair('swing', 'off'));
      final notes = await ok('caw_read_notes', {'id': node('pattern', 'hat')});
      expect(notes['swing'], 'follow');
      expect(((notes['played_by'] as List).single as Map)['swing'], 'straight');
      final bass = await ok('caw_read_notes', {'id': node('pattern', 'bass')});
      expect(((bass['played_by'] as List).single as Map)['swing'], {'amount': 60, 'grid': '1/8', 'offgrid': 'snap'});
    });
  });
}
