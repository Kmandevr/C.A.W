// The connector's studio tools (packages/caw_collab/lib/mcp/studio_tools.dart) over the fake workspace: caw_batch
// landing its steps as one edit or none, caw_cue's question and its transport, the other projects and the measuring
// tools routed to the renderer, and the arguments caw_arrange and caw_modulate refuse.
import 'package:caw_collab/mcp.dart';
import 'package:flutter_test/flutter_test.dart';

import 'mcp_fake_workspace.dart';

/// A fake workspace with a transport and one other project.
class _StudioWorkspace extends FakeWorkspace implements AgentTransport, AgentProjectLibrary {
  final cues = <(AgentPosition, bool)>[];

  @override
  Map<String, Object?> cue(AgentPosition at, {bool play = false}) {
    cues.add((at, play));
    return {'playing': play};
  }

  @override
  Future<List<Map<String, Object?>>> listProjects() async => [
        {'id': 'proj1', 'name': 'Song', 'open': true},
        {'id': 'other', 'name': 'Old song'},
      ];

  @override
  Future<AgentWorkspace?> readOnlyProject(String id) async =>
      id == 'other' ? (FakeWorkspace()..contextData = const {'name': 'Old song'}) : null;
}

/// A renderer that answers each measuring tool with its name and arguments.
class _Mixer implements AgentRenderer, AgentMixer {
  @override
  Future<RenderOutcome> render(Map<String, Object?> request) async => const RenderOutcome.unavailable('no');
  @override
  Future<RenderOutcome> analyse(Map<String, Object?> request) async => const RenderOutcome.unavailable('no');
  @override
  Future<RenderOutcome> mix(String tool, Map<String, Object?> args) async => RenderOutcome.done({'tool': tool, 'args': args});
}

void main() {
  late _StudioWorkspace ws;
  late ConnectorSettings settings;
  late CawAgentTools tools;
  const caller = McpCaller(clientName: 'Test', protocolVersion: '2026-07-28');

  setUp(() {
    ws = _StudioWorkspace();
    settings = ConnectorSettings(approvalWaitSeconds: 0);
    tools = CawAgentTools(workspace: ws, book: AgentEditBook(workspace: ws, settings: () => settings), settings: () => settings);
  });
  Future<ToolResult> call(String tool, Map<String, Object?> a) => tools.call(tool, a, caller);

  test('caw_batch lands its steps as one edit; a failing step lands nothing and names itself', () async {
    final r = await call('caw_batch', {'steps': [
      {'tool': 'caw_set_track', 'args': {'track': 'tbass0001', 'name': 'Sub'}},
      {'tool': 'caw_write_pattern', 'args': {'id': 'pbeat0001', 'source': '0 C3 1 1'}},
    ]});
    expect(r.structured!['status'], 'applied', reason: r.text);
    expect(ws.commits, 1);
    expect(ws.tree.node('tbass0001')!.fields['name'], 'Sub');
    expect(ws.tree.node('pbeat0001')!.fields['source'], '0 C3 1 1');

    final bad = await call('caw_batch', {'steps': [
      {'tool': 'caw_set_track', 'args': {'track': 'tdrums001', 'name': 'Kit'}},
      {'tool': 'caw_set_track', 'args': {'track': 'tdrums001', 'volume': 9}},
    ]});
    expect(bad.isError, true);
    expect(bad.text, contains('step 2 (caw_set_track)'));
    final applyFails = await call('caw_batch', {'steps': [
      {'tool': 'caw_set_track', 'args': {'track': 'tdrums001', 'name': 'Kit'}},
      {'tool': 'caw_set_track', 'args': {'track': 'tdrums001', 'color': 2}},
    ]});
    expect(applyFails.isError, true);
    expect(applyFails.text, contains('step 2 (caw_set_track)'));
    expect(ws.commits, 1);
    expect(ws.tree.node('tdrums001')!.fields['name'], 'Drums');
    expect((await call('caw_batch', {'steps': [{'tool': 'caw_undo_edit', 'args': {'id': 'r1'}}]})).text, contains('step 1'));
  });

  test('caw_batch reads calls, name and arguments as steps, tool and args; a wrong shape names the right one', () async {
    final r = await call('caw_batch', {'calls': [
      {'name': 'caw_set_track', 'arguments': {'track': 'tbass0001', 'name': 'Sub'}},
      {'tool': 'caw_write_pattern', 'args': {'id': 'pbeat0001', 'source': '0 C3 1 1'}},
    ]});
    expect(r.structured!['status'], 'applied', reason: r.text);
    expect(ws.tree.node('tbass0001')!.fields['name'], 'Sub');
    expect(ws.tree.node('pbeat0001')!.fields['source'], '0 C3 1 1');

    Matcher namesShape = isA<ArgumentError>().having((e) => '${e.message}', 'message', contains('"steps": [{"tool"'));
    expect(() => call('caw_batch', {'edits': []}), throwsA(namesShape));
    expect(() => call('caw_batch', {}), throwsA(namesShape));
    expect(() => call('caw_batch', {'steps': [], 'calls': []}), throwsA(namesShape));
    final noTool = await call('caw_batch', {'steps': [{'function': 'caw_set_track', 'args': {}}]});
    expect(noTool.isError, true);
    expect(noTool.text, allOf(contains('step 1'), contains('"steps": [{"tool"')));
    final both = await call('caw_batch', {'steps': [{'tool': 'caw_set_track', 'name': 'caw_set_track', 'args': {}}]});
    expect(both.text, contains('not both'));
    final schema = tools.tools.firstWhere((t) => t.name == 'caw_batch');
    expect(schema.inputSchema['properties'], containsPair('calls', isA<Map>()));
    expect(schema.description, contains('"arguments" for args'));
  });

  test('caw_cue moves the playhead and plays, and shows the question; without a transport it says so', () async {
    final r = await call('caw_cue', {'at': {'bar': 5}, 'play': true, 'question': 'Too busy here?'});
    expect(r.isError, false, reason: r.text);
    expect(ws.cues.single.$1.bar, 5);
    expect(ws.cues.single.$2, true);
    expect(tools.messages.all.single.kind, AgentMessageKind.question);
    expect(() => call('caw_cue', {'to_bar': 3}), throwsArgumentError);

    final plain = CawAgentTools(workspace: FakeWorkspace(), book: AgentEditBook(workspace: FakeWorkspace(), settings: () => settings),
        settings: () => settings);
    expect((await plain.call('caw_cue', {'play': true}, caller)).text, contains('no transport'));
  });

  test('caw_list_projects lists; project reads another one read-only', () async {
    expect((await call('caw_list_projects', {})).structured!['projects'], hasLength(2));
    final other = await call('caw_context', {'project': 'other'});
    expect(other.structured!['name'], 'Old song');
    expect(other.structured!['readOnly'], true);
    expect((await call('caw_context', {'project': 'nope'})).isError, true);
    expect(tools.tools.firstWhere((t) => t.name == 'caw_harmony').inputSchema['properties'], contains('project'));
  });

  test('caw_audition and caw_compare go to the renderer\'s measuring, unavailable without one', () async {
    expect((await call('caw_audition', {'track': 'tbass0001'})).isError, true);
    ws.render = _Mixer();
    expect((await call('caw_audition', {'track': 'tbass0001'})).structured!['tool'], 'caw_audition');
    expect((await call('caw_compare', {'mark': true})).structured!['tool'], 'caw_compare');
  });

  test('caw_arrange and caw_modulate check their arguments', () async {
    expect(() => call('caw_arrange', {'action': 'insert_bars'}), throwsArgumentError);
    expect(() => call('caw_arrange', {'action': 'move_bars', 'from': 3, 'to': 4, 'dest': 4}), throwsArgumentError);
    expect(() => call('caw_modulate', {'device': 'd1', 'param': 'cutoff', 'source': 'lfo', 'attack': 1}), throwsArgumentError);
    expect(() => call('caw_modulate', {'device': 'd1', 'param': 'cutoff', 'source': 'lfo', 'sync': '1/5'}), throwsArgumentError);
    final (action, _) = studioAction('caw_modulate', {'device': 'd1', 'param': 'cutoff', 'source': 'lfo', 'sync': '1/4',
      'shape': 'triangle', 'depth': 0.3})!;
    expect((action as ModulateAction).settings, {'shape': 1, 'sync': 9});
    expect(studioAction('caw_arrange', {'action': 'delete_bars', 'at': 2})!.$1.atLeast, AgentCategory.destructive);
  });
}
