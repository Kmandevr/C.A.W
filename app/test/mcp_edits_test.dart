// The AI's edits (packages/caw_collab/lib/mcp/edits.dart and the edit tools): Direct applies at once and undoes; Ask
// queues until the app approves or declines (no tool can); read-only and delete settings refuse; native code always
// asks unless trusted; an undo is refused once something else changed the same nodes; pending edits expire.
import 'package:caw_collab/caw_collab.dart';
import 'package:caw_collab/mcp.dart';
import 'package:flutter_test/flutter_test.dart';

import 'mcp_fake_workspace.dart';

void main() {
  late FakeWorkspace ws;
  late ConnectorSettings settings;
  late AgentEditBook book;
  late CawAgentTools tools;
  late DateTime now;
  const caller = McpCaller(clientName: 'Test', protocolVersion: '2026-07-28');

  setUp(() {
    ws = FakeWorkspace();
    settings = ConnectorSettings(approvalWaitSeconds: 0);
    now = DateTime(2026, 12, 8, 12);
    book = AgentEditBook(workspace: ws, settings: () => settings, clock: () => now);
    tools = CawAgentTools(workspace: ws, book: book, settings: () => settings);
  });

  Object? volume(String track) => ws.tree.node(track)!.fields['volume'];

  const setVolume = [
    {'op': 'set', 'node': 'tdrums001', 'field': 'volume', 'value': 0.5}
  ];

  test('propose changes nothing and shows the diff and permission', () async {
    final r = await tools.call('caw_propose_edit', {'ops': setVolume}, caller);
    expect(r.isError, false);
    expect(r.structured!['changes'], ['set track tdrums001 "Drums" .volume: 0.8 -> 0.5']);
    expect(r.structured!['permission'], 'ask');
    expect(volume('tdrums001'), 0.8);
    expect(ws.commits, 0);
  });

  test('Direct applies at once as one commit, and undo puts it back', () async {
    settings.edits = AgentPermission.direct;
    final r = await tools.call('caw_apply_edit', {'ops': setVolume, 'label': 'Quieter drums'}, caller);
    expect(r.structured!['status'], 'applied');
    expect(volume('tdrums001'), 0.5);
    expect(ws.commits, 1);
    expect(ws.lastTouched, {'tdrums001'});
    final id = r.structured!['id'] as String;
    final u = await tools.call('caw_undo_edit', {'id': id}, caller);
    expect(u.structured!['status'], 'applied');
    expect(u.structured!['undoOf'], id);
    expect(volume('tdrums001'), 0.8);
    expect(book.byId(id)!.status, EditStatus.undone);
  });

  test('Ask queues the edit; only the app approves it', () async {
    final r = await tools.call('caw_apply_edit', {'ops': setVolume, 'label': 'Quieter drums'}, caller);
    expect(r.structured!['status'], 'pending');
    expect(r.isError, false);
    expect(volume('tdrums001'), 0.8);
    final id = r.structured!['id'] as String;
    expect(book.pending.single.id, id);
    expect(book.pending.single.client, 'Test');
    // No tool approves: the tool list has no such tool, and status only reads.
    expect(tools.tools.map((t) => t.name).where((n) => n.contains('approve')), isEmpty);
    expect((await tools.call('caw_edit_status', {'id': id}, caller)).structured!['status'], 'pending');
    book.approve(id);
    expect(volume('tdrums001'), 0.5);
    expect((await tools.call('caw_edit_status', {'id': id}, caller)).structured!['status'], 'applied');
  });

  test('Ask: a declined edit changes nothing and says so', () async {
    final r = await tools.call('caw_apply_edit', {'ops': setVolume, 'label': 'x'}, caller);
    book.reject(r.structured!['id'] as String);
    final s = await tools.call('caw_edit_status', {'id': r.structured!['id']}, caller);
    expect(s.structured!['status'], 'rejected');
    expect(s.isError, true);
    expect(ws.commits, 0);
  });

  test('Ask: the call waits for an answer that comes within the wait', () async {
    settings.approvalWaitSeconds = 5;
    book.changes.listen((e) {
      if (e.status == EditStatus.pending) Future(() => book.approve(e.id));
    });
    final r = await tools.call('caw_apply_edit', {'ops': setVolume, 'label': 'x'}, caller);
    expect(r.structured!['status'], 'applied');
  });

  test('Ask: an approval re-checks against the project as it is now', () async {
    final r = await tools.call('caw_apply_edit', {
      'ops': [
        {'op': 'set', 'node': 'tbass0001', 'field': 'volume', 'value': 0.1}
      ],
      'label': 'x'
    }, caller);
    // The user deletes the track meanwhile.
    ws.tree.apply(DeleteOp(node: 'tbass0001', author: 'user', clientSeq: 0, baseSeq: 0));
    final e = book.approve(r.structured!['id'] as String)!;
    expect(e.status, EditStatus.failed);
    expect(ws.commits, 0);
  });

  test('pending edits expire', () async {
    final r = await tools.call('caw_apply_edit', {'ops': setVolume, 'label': 'x'}, caller);
    now = now.add(Duration(minutes: settings.pendingExpiryMinutes));
    expect(book.byId(r.structured!['id'] as String)!.status, EditStatus.expired);
    expect(book.approve(r.structured!['id'] as String), isNull);
  });

  test('read-only refuses every edit; reading still works', () async {
    settings.edits = AgentPermission.blocked;
    final r = await tools.call('caw_apply_edit', {'ops': setVolume, 'label': 'x'}, caller);
    expect(r.isError, true);
    expect(r.text, contains('read-only'));
    expect((await tools.call('caw_list_tracks', const {}, caller)).isError, false);
  });

  test('deletes follow their own setting, never looser than edits', () async {
    settings
      ..edits = AgentPermission.direct
      ..destructive = AgentPermission.ask;
    const del = [
      {'op': 'delete', 'node': 'tbass0001'}
    ];
    final p = await tools.call('caw_propose_edit', {'ops': del}, caller);
    expect(p.structured!['category'], 'destructive');
    expect(p.structured!['permission'], 'ask');
    final r = await tools.call('caw_apply_edit', {'ops': del, 'label': 'x'}, caller);
    expect(r.structured!['status'], 'pending');
    settings.destructive = AgentPermission.blocked;
    expect((await tools.call('caw_apply_edit', {'ops': del, 'label': 'x'}, caller)).text, contains('delete'));
    settings
      ..edits = AgentPermission.ask
      ..destructive = AgentPermission.direct;
    expect(settings.effectiveDestructive, AgentPermission.ask);
  });

  test('native code asks even in Direct unless the user already trusts it', () async {
    settings.edits = AgentPermission.direct;
    const cpp = [
      {'op': 'set', 'node': 'root', 'field': 'cpp_components', 'value': <Object?>[]}
    ];
    var r = await tools.call('caw_apply_edit', {'ops': cpp, 'label': 'x'}, caller);
    expect(r.structured!['category'], 'native');
    expect(r.structured!['status'], 'pending');
    ws.trustNative = true;
    r = await tools.call('caw_apply_edit', {'ops': cpp, 'label': 'x'}, caller);
    expect(r.structured!['status'], 'applied');
  });

  test('inserts get an id and a key when left out, and later ops can use them', () async {
    settings.edits = AgentPermission.direct;
    final r = await tools.call('caw_apply_edit', {
      'ops': [
        {'op': 'insert', 'parent': 'root', 'list': 'tracks', 'kind': 'track', 'fields': {'name': 'Keys'}},
      ],
      'label': 'Add keys'
    }, caller);
    expect(r.structured!['status'], 'applied');
    final id = (r.structured!['createdIds'] as List).single as String;
    expect(id, startsWith('t'));
    expect(NodeIds.isValid(id), true);
    final tracks = ws.tree.children(rootId, 'tracks');
    expect(tracks.last, id);
    expect(ws.tree.node(id)!.fields['id'], id);
    final r2 = await tools.call('caw_apply_edit', {
      'ops': [
        {'op': 'insert', 'parent': 'root', 'list': 'tracks', 'kind': 'track', 'node': 'tkeys0002', 'fields': {'name': 'Pad'}},
        {'op': 'insert', 'parent': 'tkeys0002', 'list': 'clips', 'kind': 'clip', 'fields': <String, Object?>{}},
      ],
      'label': 'Pad with a clip'
    }, caller);
    expect(r2.structured!['status'], 'applied');
    expect(ws.tree.children('tkeys0002', 'clips'), hasLength(1));
  });

  test('bad ops, schema refusals, invalid projects and too many ops are refused with the reason', () async {
    Future<String> refused(List<Object?> ops) async {
      final r = await tools.call('caw_propose_edit', {'ops': ops}, caller);
      expect(r.isError, true);
      return r.text;
    }

    expect(await refused([{'op': 'access'}]), contains('"op" must be one of'));
    expect(await refused([{'op': 5}]), contains('"op" must be one of'));
    expect(await refused([{'op': 'insert', 'parent': 7, 'list': 'tracks', 'kind': 'track'}]), contains('op 0'));
    expect(await refused([{'op': 'set', 'node': 'tmissing0', 'field': 'x', 'value': 1}]), contains('refused'));
    expect(await refused([{'op': 'insert', 'parent': 'root', 'list': 'tracks', 'kind': 'pattern', 'fields': <String, Object?>{}}]),
        contains('does not take'));
    expect(await refused([{'op': 'delete', 'node': 'root'}]), contains('refused'));
    ws.invalidWhen = 'broken';
    expect(await refused([{'op': 'set', 'node': 'root', 'field': 'broken', 'value': 1}]), contains('not a valid project'));
    settings.maxOpsPerEdit = 1;
    expect(await refused([...setVolume, ...setVolume]), contains('over the limit'));
    ws.blocked = 'Recording';
    expect(await refused(setVolume), 'Recording');
  });

  test('an undo is refused once something else changed what the edit changed', () async {
    settings.edits = AgentPermission.direct;
    final r = await tools.call('caw_apply_edit', {'ops': setVolume, 'label': 'x'}, caller);
    ws.tree.apply(SetOp(node: 'tdrums001', field: 'volume', value: 0.3, author: 'user', clientSeq: 0, baseSeq: 0));
    final u = await tools.call('caw_undo_edit', {'id': r.structured!['id']}, caller);
    expect(u.isError, true);
    expect(u.text, contains('Changed since'));
    expect(volume('tdrums001'), 0.3);
  });

  test('the user can undo an AI edit from the app without an approval', () async {
    settings.edits = AgentPermission.direct;
    final r = await tools.call('caw_apply_edit', {'ops': setVolume, 'label': 'x'}, caller);
    settings.edits = AgentPermission.ask;
    book.undo(r.structured!['id'] as String, byUser: true);
    expect(volume('tdrums001'), 0.8);
    expect(book.pending, isEmpty);
  });

  test('reading: summary, a node with a field, pattern code, schema, status', () async {
    final node = await tools.call('caw_read_node', {'id': 'tdrums001', 'depth': 1}, caller);
    expect((node.structured!['children'] as Map)['clips'], hasLength(1));
    final field = await tools.call('caw_read_node', {'id': 'pbeat0001', 'field': 'source'}, caller);
    expect(field.structured!['value'], '0 C2 1 1');
    final code = await tools.call('caw_read_code', {'id': 'pbeat0001'}, caller);
    expect(code.structured!['source'], '0 C2 1 1');
    final all = await tools.call('caw_read_code', const {}, caller);
    expect(all.structured!['patterns'], [{'id': 'pbeat0001', 'name': 'Beat', 'sourceLength': 8}]);
    final schema = await tools.call('caw_schema', const {}, caller);
    expect((schema.structured!['schema'] as Map)['root'], 'project');
    final status = await tools.call('caw_status', const {}, caller);
    expect((status.structured!['permissions'] as Map)['edits'], 'ask');
    expect(status.structured!['rendering'], 'unavailable');
    expect((await tools.call('caw_read_node', {'id': 'nothere1'}, caller)).isError, true);
  });
}
