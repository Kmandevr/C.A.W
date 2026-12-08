// The AI connector's plain edits of what is in the project (lib/model/ai/ai_edits.dart) over a real ProjectDoc:
// caw_edit_notes adding, moving, resizing, deleting (as a delete), velocity and the note tools, by a track's clip at a
// position or by pattern; each one undoable edit with a summary.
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
    ], layers: [
      // The clip starts at bar 2, so its pattern's step 0 is song step 16.
      LayerDoc(id: 'drums', name: 'Drums', color: 0, clips: [ClipDoc(id: 'clip1', patternId: 'pat', startSteps: 16, lengthSteps: 32)]),
      LayerDoc(id: 'bass', name: 'Bass', color: 1),
    ]);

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
    expect(host.project.layers.last.clips.single.startSteps, 0);
  });
}
