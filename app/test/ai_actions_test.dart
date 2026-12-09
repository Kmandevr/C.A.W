// The AI connector's context and placing (lib/model/ai/ai_actions.dart) over a real ProjectDoc: caw_context's
// playhead, selection, loop, tempo and meter; caw_place at the playhead into the clip playing there, and into a new
// pattern clip from the bar's start where none plays, as a plain edit that lands at once at the default level.
import 'package:caw/model/ai/ai_actions.dart';
import 'package:caw/model/ai/ai_workspace.dart';
import 'package:caw/model/pattern_doc.dart';
import 'package:caw/model/project.dart';
import 'package:caw/model/tempo_map.dart';
import 'package:caw_collab/mcp.dart';
import 'package:flutter_test/flutter_test.dart';

import 'ai_fake_host.dart';

ProjectDoc _project() => ProjectDoc(id: 'song', name: 'Song', bpm: 120,
    timeSignatures: const [TimeSignature(0, 0, 4, 4)], loopRange: true, loopStartSteps: 16, loopEndSteps: 48, modules: [
      ModuleDoc(id: 'pat', name: 'Beat', source: '---\nkind: pattern\nlength: 16\n---\n0 C2 1 1\n'),
    ], layers: [
      LayerDoc(id: 'drums', name: 'Drums', color: 0, clips: [ClipDoc(id: 'clip1', patternId: 'pat', startSteps: 0, lengthSteps: 16)]),
      LayerDoc(id: 'bass', name: 'Bass', color: 1),
    ]);

void main() {
  late FakeAgentHost host;
  late AppAgentWorkspace ws;
  late CawAgentTools tools;
  const caller = McpCaller(clientName: 'Test', protocolVersion: '2026-07-28');

  setUp(() {
    host = FakeAgentHost(_project());
    ws = AppAgentWorkspace(host);
    final settings = ConnectorSettings(approvalWaitSeconds: 0);  // the default level: edits
    tools = CawAgentTools(workspace: ws, book: AgentEditBook(workspace: ws, settings: () => settings), settings: () => settings);
  });

  String node(String kind, String id) => nodeOfProjectId(ws.readTree()!, kind, id)!;

  test('caw_context gives the playhead in bars, beats and seconds, the selection, loop, tempo and meter', () async {
    host.view = AgentView(playheadStep: 20, playing: true, selectedTrack: 'drums', selectedClips: {'clip1'},
        timeSelection: (4, 8));
    final r = await tools.call('caw_context', const {}, caller);
    expect(r.isError, false);
    final c = r.structured!;
    expect(c['playhead'], {'bar': 2, 'beat': 2.0, 'label': '2.2', 'steps': 20.0, 'seconds': 2.5});
    expect(c['playing'], true);
    expect(c['tempo'], {'bpm': 120.0});
    expect(c['timeSignature'], {'num': 4, 'den': 4});
    expect((c['loop'] as Map)['on'], true);
    expect(((c['loop'] as Map)['start'] as Map)['bar'], 2);
    expect(((c['loop'] as Map)['end'] as Map)['bar'], 4);
    expect(((c['timeSelection'] as Map)['end'] as Map)['beat'], 3.0);
    final sel = c['selection'] as Map;
    expect(sel['tracks'], [{'id': node('track', 'drums'), 'name': 'Drums', 'swing': 'straight'}]);
    final clip = (sel['clips'] as List).single as Map;
    expect(clip['id'], node('clip', 'clip1'));
    expect(clip['pattern'], node('pattern', 'pat'));
    expect(clip['lengthBeats'], 4.0);
    expect(sel['notes'], isNull);
  });

  test('caw_place at the playhead puts the notes in the clip playing there, as one edit that lands at once', () async {
    host.view = const AgentView(playheadStep: 8);
    final r = await tools.call('caw_place', {
      'track': node('track', 'drums'),
      'notes': [{'pitch': 36, 'velocity': 1}],
    }, caller);
    expect(r.structured!['status'], 'applied', reason: '${r.structured}');
    expect(r.structured!['category'], 'edit');
    final doc = PatternDoc.parse(host.project.module('pat')!.source).doc!;
    expect([for (final n in doc.sortedNotes) (n.at, n.pitch)], [(Steps.zero, 36.0), (Steps(8), 36.0)]);
    expect(host.project.layers.first.clips, hasLength(1));
  });

  test('caw_place where no clip plays makes a pattern clip from the bar\'s start', () async {
    final r = await tools.call('caw_place', {
      'track': node('track', 'bass'),
      'at': {'bar': 3, 'beat': 2},
      'notes': [{'pitch': 40, 'length_beats': 2}, {'pitch': 43, 'start_beats': 2, 'length_beats': 4}],
    }, caller);
    expect(r.structured!['status'], 'applied', reason: '${r.structured}');
    final clip = host.project.layers.last.clips.single;
    expect(clip.startSteps, 32);
    expect(clip.lengthSteps, 32);  // the notes end in the next bar: two whole bars
    final doc = PatternDoc.parse(host.project.module(clip.patternId)!.source).doc!;
    expect([for (final n in doc.sortedNotes) n.at], [Steps(4), Steps(12)]);
    // Refusals the AI can act on.
    final bad = await tools.call('caw_place', {'track': node('track', 'bass'), 'at': {'bar': 1, 'beat': 9}, 'notes': [{'pitch': 1}]}, caller);
    expect(bad.isError, true);
    // Arguments that don't fit are the protocol's invalid-params error (the server turns ArgumentError into -32602).
    await expectLater(tools.call('caw_place', {'track': node('track', 'bass'), 'pattern': node('pattern', 'pat'),
      'notes': [{'pitch': 1}]}, caller), throwsArgumentError);
  });

  test('caw_place places a clip of an existing pattern', () async {
    final r = await tools.call('caw_place', {'track': node('track', 'bass'), 'at': {'steps': 64}, 'pattern': node('pattern', 'pat')}, caller);
    expect(r.structured!['status'], 'applied', reason: '${r.structured}');
    final clip = host.project.layers.last.clips.single;
    expect((clip.startSteps, clip.lengthSteps, clip.patternId), (64, 16, 'pat'));
  });
}
