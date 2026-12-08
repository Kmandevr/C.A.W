// The AI's requests (packages/caw_collab/lib/mcp/edits.dart, permissions.dart and the tools): the auto-allow level,
// Allow once / Allow always / Deny and revoking rules; reads never asking; native code at the top; a long render
// answering with a job to ask again with;
// an undo classed by what it really does and refused when it would hide or overwrite later work, re-checked when
// approved; settled edits dropping what they no longer need; history kept across restarts; the agent's identity.
import 'dart:async';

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
    // Most tests start from "reads only", where every edit asks; the default ("edits") has its own tests.
    settings = ConnectorSettings(approvalWaitSeconds: 0, autoAllow: AutoAllow.reads);
    now = DateTime(2026, 12, 8, 12);
    book = AgentEditBook(workspace: ws, settings: () => settings, clock: () => now);
    tools = CawAgentTools(workspace: ws, book: book, settings: () => settings);
  });

  Object? volume(String track) => ws.tree.node(track)!.fields['volume'];
  Future<ToolResult> call(String tool, Map<String, Object?> args) => tools.call(tool, args, caller);

  const setVolume = [
    {'op': 'set', 'node': 'tdrums001', 'field': 'volume', 'value': 0.5}
  ];
  const addTrack = [
    {'op': 'insert', 'parent': 'root', 'list': 'tracks', 'kind': 'track', 'node': 'tkeys0001', 'fields': {'name': 'Keys'}}
  ];

  group('levels and answers', () {
    test('the default lets plain edits land at once with a note of what changed, and asks for new tracks and deletes',
        () async {
      settings = ConnectorSettings(approvalWaitSeconds: 0);
      expect(settings.autoAllow, AutoAllow.edits);
      final edit = await call('caw_apply_edit', {'ops': setVolume, 'label': 'Quieter drums'});
      expect(edit.structured!['status'], 'applied');
      expect(edit.structured!['summary'], contains('volume'));
      expect(edit.structured!['aiText'], contains('summary'));
      expect(volume('tdrums001'), 0.5);
      final track = await call('caw_apply_edit', {'ops': addTrack, 'label': 'Keys'});
      expect(track.structured!['category'], 'structure');
      expect(track.structured!['status'], 'pending');
      expect(ws.tree.node('tkeys0001'), isNull);
      const del = [{'op': 'delete', 'node': 'tbass0001'}];
      expect((await call('caw_apply_edit', {'ops': del, 'label': 'x'})).structured!['status'], 'pending');
      // Native code and renders ask too.
      expect(settings.allows(AgentCategory.render, 'caw_render', AgentIdentity.local), false);
      expect(settings.allows(AgentCategory.native, 'caw_apply_edit', AgentIdentity.local), false);
    });

    test('"reads only" lets reads run and asks for every edit', () async {
      expect(settings.autoAllow, AutoAllow.reads);
      expect((await call('caw_list_tracks', const {})).isError, false);
      final r = await call('caw_apply_edit', {'ops': setVolume, 'label': 'Quieter drums'});
      expect(r.structured!['status'], 'pending');
      expect(r.isError, false);
      expect(volume('tdrums001'), 0.8);
      expect(book.pending.single.client, 'Test');
      // No tool answers for the user.
      expect(tools.tools.map((t) => t.name).where((n) => n.contains('approve') || n.contains('allow')), isEmpty);
    });

    test('each level allows its categories and everything below, native only at the top', () {
      bool ok(AutoAllow l, AgentCategory c) => l.allows(c);
      expect(AgentCategory.values.where((c) => ok(AutoAllow.nothing, c)), [AgentCategory.read]);  // reads never ask
      expect(AgentCategory.values.where((c) => ok(AutoAllow.reads, c)), [AgentCategory.read]);
      expect(AgentCategory.values.where((c) => ok(AutoAllow.edits, c)), [AgentCategory.read, AgentCategory.edit]);
      expect(AgentCategory.values.where((c) => ok(AutoAllow.editsAndDeletes, c)),
          [AgentCategory.read, AgentCategory.edit, AgentCategory.structure, AgentCategory.destructive]);
      expect(ok(AutoAllow.allButNative, AgentCategory.render), true);
      expect(ok(AutoAllow.allButNative, AgentCategory.native), false);
      expect(ok(AutoAllow.everything, AgentCategory.native), true);
    });

    test('Allow once applies the edit to the project as it is now; the next edit asks again', () async {
      final r = await call('caw_apply_edit', {'ops': setVolume, 'label': 'x'});
      final id = r.structured!['id'] as String;
      expect((await call('caw_edit_status', {'id': id})).structured!['status'], 'pending');
      book.allowOnce(id);
      expect(volume('tdrums001'), 0.5);
      expect((await call('caw_edit_status', {'id': id})).structured!['status'], 'applied');
      expect((await call('caw_apply_edit', {'ops': setVolume, 'label': 'x'})).structured!['status'], 'pending');
      expect(settings.rules, isEmpty);
    });

    test('Deny changes nothing and says so', () async {
      final r = await call('caw_apply_edit', {'ops': setVolume, 'label': 'x'});
      book.deny(r.structured!['id'] as String);
      final s = await call('caw_edit_status', {'id': r.structured!['id']});
      expect(s.structured!['status'], 'denied');
      expect(s.isError, true);
      expect(ws.commits, 0);
    });

    test('Allow always on a general tool stores a rule for the whole category; revoking it asks again', () async {
      final r = await call('caw_apply_edit', {'ops': setVolume, 'label': 'x'});
      book.allowAlways(r.structured!['id'] as String);
      expect(volume('tdrums001'), 0.5);
      final rule = settings.rules.single;
      expect(rule.category, AgentCategory.edit);
      expect(rule.tool, isNull);
      expect(rule.agent, AgentIdentity.local.id);
      expect((await call('caw_apply_edit', {'ops': setVolume, 'label': 'x'})).structured!['status'], 'applied');
      expect((await call('caw_set_track', {'track': 'tbass0001', 'name': 'Sub'})).structured!['status'], 'applied');
      // Deletes are another category: still asked.
      expect((await call('caw_apply_edit', {
        'ops': [{'op': 'delete', 'node': 'tbass0001'}],
        'label': 'x'
      })).structured!['status'], 'pending');
      expect(settings.revokeRule(rule.id), true);
      expect((await call('caw_apply_edit', {'ops': setVolume, 'label': 'x'})).structured!['status'], 'pending');
    });

    test('Allow always on a narrow tool covers that tool only, unless the whole category is chosen', () async {
      var r = await call('caw_set_track', {'track': 'tbass0001', 'name': 'Sub'});
      book.allowAlways(r.structured!['id'] as String);
      expect(settings.rules.single.tool, 'caw_set_track');
      expect((await call('caw_set_track', {'track': 'tbass0001', 'name': 'Low'})).structured!['status'], 'applied');
      expect((await call('caw_apply_edit', {'ops': setVolume, 'label': 'x'})).structured!['status'], 'pending');
      r = await call('caw_write_pattern', {'id': 'pbeat0001', 'source': '0 C3 1 1'});
      book.allowAlways(r.structured!['id'] as String, wholeCategory: true);
      expect(settings.rules.last.tool, isNull);
      expect(settings.allows(AgentCategory.edit, 'caw_apply_edit', AgentIdentity.local), true);
      // Another agent's calls aren't covered by these rules.
      expect(settings.allows(AgentCategory.edit, 'caw_apply_edit', const AgentIdentity(id: 'agent2', name: 'Other')), false);
    });

    test('reads never ask, even under "nothing"; a render asks: Allow once lets the next call through, then it asks '
        'again', () async {
      settings.autoAllow = AutoAllow.nothing;
      for (final t in CawAgentTools.toolNames) {
        if (CawAgentTools.categoryOf(t) == AgentCategory.read) {
          expect(settings.allows(AgentCategory.read, t, AgentIdentity.local), true, reason: t);
        }
      }
      expect((await call('caw_list_tracks', const {})).isError, false);
      expect((await call('caw_read_notes', {'id': 'pbeat0001'})).isError, false);
      expect((await call('caw_harmony', const {})).isError, false);
      expect((await call('caw_help', const {})).isError, false);
      final first = await call('caw_render', const {});
      expect(first.isError, true);
      expect(first.structured!['status'], 'pending');
      final req = book.pending.single;
      expect(req.category, AgentCategory.render);
      expect(req.isEdit, false);
      book.allowOnce(req.id);
      expect(req.status, RequestStatus.allowed);
      expect((await call('caw_render', const {})).structured!['status'], isNot('pending'));
      expect((await call('caw_render', const {})).structured!['status'], 'pending');
      // Allow always: that tool from now on.
      book.allowAlways(book.pending.single.id);
      expect((await call('caw_render', const {})).structured!['status'], isNot('pending'));
      // Status shows the project's state: reads are always allowed.
      final s = await call('caw_status', const {});
      expect(s.structured!.containsKey('app'), true);
      expect(s.structured!['withoutAsking'], AutoAllow.nothing.label);
      final perms = s.structured!['permissions'] as Map;
      expect(perms['read'], 'without asking');
      expect(perms[book.all.first.category.wire], startsWith('asks, except through caw_render'));
      expect(perms['native'], 'asks');
    });

    test('the call waits for an answer that comes within the wait', () async {
      settings.approvalWaitSeconds = 5;
      book.changes.listen((e) {
        if (e.status == RequestStatus.pending) Future(() => book.allowOnce(e.id));
      });
      final r = await call('caw_apply_edit', {'ops': setVolume, 'label': 'x'});
      expect(r.structured!['status'], 'applied');
    });

    test('pending requests expire', () async {
      final r = await call('caw_apply_edit', {'ops': setVolume, 'label': 'x'});
      now = now.add(Duration(minutes: settings.pendingExpiryMinutes));
      expect(book.byId(r.structured!['id'] as String)!.status, RequestStatus.expired);
      expect(book.allowOnce(r.structured!['id'] as String), isNull);
    });

    test('an approval re-checks against the project as it is now', () async {
      final r = await call('caw_apply_edit', {
        'ops': [{'op': 'set', 'node': 'tbass0001', 'field': 'volume', 'value': 0.1}],
        'label': 'x'
      });
      ws.tree.apply(DeleteOp(node: 'tbass0001', author: 'user', clientSeq: 0, baseSeq: 0));
      final e = book.allowOnce(r.structured!['id'] as String)!;
      expect(e.status, RequestStatus.failed);
      expect(ws.commits, 0);
    });

    test('an approval on another project fails', () async {
      final r = await call('caw_apply_edit', {'ops': setVolume, 'label': 'x'});
      ws.project = 'proj2';
      expect(book.allowOnce(r.structured!['id'] as String)!.reason, contains('Another project'));
    });
  });

  group('categories', () {
    test('a new track is a structure change: it asks at "edits", lands from "edits and deletes"', () async {
      settings.autoAllow = AutoAllow.edits;
      final p = await call('caw_propose_edit', {'ops': addTrack});
      expect(p.structured!['category'], 'structure');
      expect(p.structured!['wouldApply'], 'after the user allows it');
      final r = await call('caw_apply_edit', {'ops': addTrack, 'label': 'Keys'});
      expect(r.structured!['status'], 'pending');
      // Allow always through the general tool covers the whole category for this agent.
      book.allowAlways(r.structured!['id'] as String);
      expect(ws.tree.node('tkeys0001'), isNotNull);
      expect(settings.allows(AgentCategory.structure, 'caw_add_track', AgentIdentity.local), true);
      expect(settings.allows(AgentCategory.destructive, 'caw_apply_edit', AgentIdentity.local), false);
      settings.rules.clear();
      // Bringing a deleted track back adds one too; a clip insert is a plain edit.
      const clip = [{'op': 'insert', 'parent': 'tbass0001', 'list': 'clips', 'kind': 'clip', 'fields': {'start_steps': 4}}];
      expect((await call('caw_propose_edit', {'ops': clip})).structured!['category'], 'edit');
      settings.autoAllow = AutoAllow.editsAndDeletes;
      expect((await call('caw_apply_edit', {'ops': [{'op': 'delete', 'node': 'tkeys0001'}], 'label': 'x'}))
          .structured!['status'], 'applied');
      settings.autoAllow = AutoAllow.edits;
      expect((await call('caw_propose_edit', {'ops': [{'op': 'revive', 'node': 'tkeys0001'}]})).structured!['category'],
          'structure');
    });

    test('each edit carries a short summary of what changed, kept across restarts', () async {
      settings.autoAllow = AutoAllow.everything;
      final one = await call('caw_apply_edit', {'ops': setVolume, 'label': 'x'});
      expect(one.structured!['summary'], 'set track tdrums001 "Drums" .volume: 0.8 -> 0.5');
      final many = await call('caw_apply_edit', {'ops': [
        ...addTrack,
        {'op': 'set', 'node': 'tbass0001', 'field': 'volume', 'value': 0.2},
        {'op': 'set', 'node': 'tbass0001', 'field': 'pan', 'value': 0.1},
        {'op': 'delete', 'node': 'cclip0001'},
      ], 'label': 'x'});
      expect(many.structured!['summary'], 'added 1 track; deleted 1 clip; changed 2 values on 1 track');
      final again = AgentEditBook(workspace: ws, settings: () => settings)..restore(book.toStorage());
      expect(again.byId(many.structured!['id'] as String)!.toJson()['summary'], many.structured!['summary']);
    });

    test('a delete is destructive: allowed only from "edits and deletes"', () async {
      const del = [{'op': 'delete', 'node': 'tbass0001'}];
      settings.autoAllow = AutoAllow.edits;
      final p = await call('caw_propose_edit', {'ops': del});
      expect(p.structured!['category'], 'destructive');
      expect(p.structured!['wouldApply'], 'after the user allows it');
      expect((await call('caw_apply_edit', {'ops': del, 'label': 'x'})).structured!['status'], 'pending');
      settings.autoAllow = AutoAllow.editsAndDeletes;
      expect((await call('caw_apply_edit', {'ops': del, 'label': 'x'})).structured!['status'], 'applied');
    });

    test('native code asks below "everything" unless the user already trusts it', () async {
      settings.autoAllow = AutoAllow.allButNative;
      const cpp = [{'op': 'set', 'node': 'root', 'field': 'cpp_components', 'value': <Object?>[]}];
      var r = await call('caw_apply_edit', {'ops': cpp, 'label': 'x'});
      expect(r.structured!['category'], 'native');
      expect(r.structured!['status'], 'pending');
      ws.trustNative = true;
      r = await call('caw_apply_edit', {'ops': cpp, 'label': 'x'});
      expect(r.structured!['status'], 'applied');
      ws.trustNative = false;
      settings.autoAllow = AutoAllow.everything;
      expect((await call('caw_apply_edit', {'ops': cpp, 'label': 'x'})).structured!['status'], 'applied');
    });

    test('the approval shows native source whole, with a diff and hidden characters, and marks the AI\'s text', () async {
      final long = List.generate(60, (i) => 'float gain$i = 0.$i;').join('\n');
      final evil = '$long\n// \u202Eok';
      final r = await call('caw_apply_edit', {
        'ops': [
          {
            'op': 'set', 'node': 'root', 'field': 'cpp_components',
            'value': [{'files': {'main.cpp': evil}}]
          }
        ],
        'label': 'Safe \u202Echange\u200B with a very long label that goes on and on and on past what the prompt shows'
      });
      final req = book.byId(r.structured!['id'] as String)!;
      expect(req.label, isNot(contains('\u202E')));
      expect(req.label, isNot(contains('\u200B')));
      expect(req.label.length, lessThanOrEqualTo(81));  // 80 and an ellipsis
      final n = req.nativeChanges.single;
      expect(n['after'], evil);  // never cut short
      expect(n['hiddenCharacters'], true);
      expect((n['diff'] as List).where((l) => (l as String).startsWith('+')), hasLength(61));
      expect(req.toJson()['aiText'], ['label', 'summary', 'changes']);
    });
  });

  group('undo', () {
    test('an applied edit undoes; the undo of an insert is a delete', () async {
      settings.autoAllow = AutoAllow.edits;
      final r = await call('caw_apply_edit', {'ops': setVolume, 'label': 'Quieter drums'});
      expect(r.structured!['status'], 'applied');
      expect(ws.lastTouched, {'tdrums001'});
      final u = await call('caw_undo_edit', {'id': r.structured!['id']});
      expect(u.structured!['status'], 'applied');
      expect(u.structured!['undoOf'], r.structured!['id']);
      expect(volume('tdrums001'), 0.8);
      expect(book.byId(r.structured!['id'] as String)!.status, RequestStatus.undone);

      final add = await call('caw_apply_edit', {'ops': addTrack, 'label': 'Keys'});
      expect(add.structured!['status'], 'pending');  // a new track asks at "edits"
      expect(book.allowOnce(add.structured!['id'] as String)!.status, RequestStatus.applied);
      final undo = await call('caw_undo_edit', {'id': add.structured!['id']});
      expect(undo.structured!['category'], 'destructive');
      expect(undo.structured!['status'], 'pending');  // "edits" doesn't allow deletes
      expect(ws.tree.children(rootId, 'tracks'), contains('tkeys0001'));
      book.allowOnce(undo.structured!['id'] as String);
      expect(ws.tree.children(rootId, 'tracks'), isNot(contains('tkeys0001')));
    });

    test('an undo is refused when something was put inside what the edit added', () async {
      settings.autoAllow = AutoAllow.everything;
      final add = await call('caw_apply_edit', {'ops': addTrack, 'label': 'Keys'});
      // The user moves a clip of theirs into the AI's track.
      ws.tree.apply(InsertOp(parent: 'tkeys0001', list: 'clips', node: 'cuser0001', key: 'V', kind: 'clip',
          fields: {'id': 'cuser0001'}, author: 'user', clientSeq: 0, baseSeq: 0));
      final u = await call('caw_undo_edit', {'id': add.structured!['id']});
      expect(u.isError, true);
      expect(u.text, contains('Undo would hide'));
      expect(() => book.undo(add.structured!['id'] as String, byUser: true), throwsA(isA<EditRefused>()));
      expect(ws.tree.children('tkeys0001', 'clips'), ['cuser0001']);
    });

    test('an undo is refused once something else changed what the edit changed', () async {
      settings.autoAllow = AutoAllow.edits;
      final r = await call('caw_apply_edit', {'ops': setVolume, 'label': 'x'});
      ws.tree.apply(SetOp(node: 'tdrums001', field: 'volume', value: 0.3, author: 'user', clientSeq: 0, baseSeq: 0));
      final u = await call('caw_undo_edit', {'id': r.structured!['id']});
      expect(u.isError, true);
      expect(u.text, contains('Changed since'));
      expect(volume('tdrums001'), 0.3);
    });

    test('an undo that waited for the user re-checks when allowed', () async {
      settings.autoAllow = AutoAllow.edits;
      final r = await call('caw_apply_edit', {'ops': setVolume, 'label': 'x'});
      settings.autoAllow = AutoAllow.reads;
      final u = await call('caw_undo_edit', {'id': r.structured!['id']});
      expect(u.structured!['status'], 'pending');
      ws.tree.apply(SetOp(node: 'tdrums001', field: 'volume', value: 0.3, author: 'user', clientSeq: 0, baseSeq: 0));
      final done = book.allowOnce(u.structured!['id'] as String)!;
      expect(done.status, RequestStatus.failed);
      expect(done.reason, contains('Changed since'));
      expect(volume('tdrums001'), 0.3);
      expect(book.byId(r.structured!['id'] as String)!.status, RequestStatus.applied);
    });

    test('the user can undo an AI edit from the app without an approval', () async {
      settings.autoAllow = AutoAllow.edits;
      final r = await call('caw_apply_edit', {'ops': setVolume, 'label': 'x'});
      settings.autoAllow = AutoAllow.nothing;
      book.undo(r.structured!['id'] as String, byUser: true);
      expect(volume('tdrums001'), 0.8);
      expect(book.pending, isEmpty);
    });

    test('an AI can\'t undo or see another AI\'s edit', () async {
      settings.autoAllow = AutoAllow.edits;
      final r = await call('caw_apply_edit', {'ops': setVolume, 'label': 'x'});
      expect(ws.lastAgent, AgentIdentity.local);
      final other = CawAgentTools(workspace: ws, book: book, settings: () => settings,
          agent: const AgentIdentity(id: 'agent2', name: 'Other'));
      final u = await other.call('caw_undo_edit', {'id': r.structured!['id']}, caller);
      expect(u.isError, true);
      expect(u.text, contains('another AI'));
      expect((await other.call('caw_list_edits', const {}, caller)).structured!['requests'], isEmpty);
    });

    test('caw_list_edits lists the open project\'s requests; all_projects lists every project', () async {
      settings.autoAllow = AutoAllow.edits;
      final r = await call('caw_apply_edit', {'ops': setVolume, 'label': 'x'});
      final here = (await call('caw_list_edits', const {})).structured!;
      expect(here['project'], ws.projectId);
      expect([for (final e in here['requests'] as List) (e as Map)['id']], [r.structured!['id']]);
      ws.project = 'p-other';
      expect((await call('caw_list_edits', const {})).structured!['requests'], isEmpty);
      final all = (await call('caw_list_edits', const {'all_projects': true})).structured!['requests'] as List;
      expect(all.single['projectId'], isNot('p-other'));
    });
  });

  group('long renders', () {
    test('a render slower than the reply wait answers "rendering" with a job; asking with the job gives the result once',
        () async {
      final slow = _SlowRenderer();
      ws.render = slow;
      tools = CawAgentTools(workspace: ws, book: book, settings: () => settings,
          renderReplyWait: const Duration(milliseconds: 20));
      final first = await call('caw_analyse', const {});
      expect(first.isError, false);
      expect(first.structured!['status'], 'rendering');
      final job = first.structured!['job'] as String;
      expect((await call('caw_analyse', {'job': job})).structured!['status'], 'rendering');
      slow.done.complete(const RenderOutcome.done({'peakDb': -6.0}));
      final done = await call('caw_analyse', {'job': job});
      expect(done.structured!['peakDb'], -6.0);
      expect((await call('caw_analyse', {'job': job})).isError, true);  // given once
      // Asking for a render's result doesn't ask the user again.
      settings.autoAllow = AutoAllow.nothing;
      slow.done = Completer();
      settings.addRule(AgentCategory.render, AgentIdentity.local, tool: 'caw_render');
      final r = await call('caw_render', const {});
      settings.rules.clear();
      expect(r.structured!['status'], 'rendering');
      slow.done.complete(const RenderOutcome.done({'path': 'x.wav'}));
      expect((await call('caw_render', {'job': r.structured!['job']})).structured!['path'], 'x.wav');
    });
  });

  group('memory and history', () {
    test('a settled edit drops the tree it was checked on and the before/after values', () async {
      settings.autoAllow = AutoAllow.edits;
      final r = await call('caw_apply_edit', {'ops': setVolume, 'label': 'x'});
      final p = book.byId(r.structured!['id'] as String)!.preview!;
      expect(p.next, isNull);
      expect(p.changes.single.containsKey('from'), false);
      expect(p.changes.single.containsKey('to'), false);
      expect(p.inverses, isNotEmpty);  // still undoable
      final d = await call('caw_apply_edit', {'ops': setVolume, 'label': 'y'});
      expect(book.byId(d.structured!['id'] as String)!.preview!.next, isNull);
      settings.autoAllow = AutoAllow.reads;
      final q = await call('caw_apply_edit', {'ops': setVolume, 'label': 'z'});
      book.deny(q.structured!['id'] as String);
      final denied = book.byId(q.structured!['id'] as String)!.preview!;
      expect(denied.next, isNull);
      expect(denied.inverses, isEmpty);
    });

    test('history round-trips: an applied edit is still undoable after a restart; damaged entries are skipped', () async {
      settings.autoAllow = AutoAllow.edits;
      final r = await call('caw_apply_edit', {'ops': setVolume, 'label': 'Quieter'});
      final stored = [...book.toStorage(), 'junk', {'id': 5}, {'id': 'x', 'status': 'pending'}];
      final again = AgentEditBook(workspace: ws, settings: () => settings, clock: () => now)..restore(stored);
      final back = again.byId(r.structured!['id'] as String)!;
      expect(back.status, RequestStatus.applied);
      expect(back.label, 'Quieter');
      expect(again.all, hasLength(1));
      again.undo(back.id, byUser: true);
      expect(volume('tdrums001'), 0.8);
      // Another project's edit isn't undone here.
      final third = AgentEditBook(workspace: ws, settings: () => settings)..restore(stored);
      ws.project = 'proj2';
      expect(() => third.undo(back.id, byUser: true), throwsA(isA<EditRefused>()));
    });
  });

  group('higher-level tools', () {
    test('set a track and write a pattern through the app\'s own model, as one edit each', () async {
      settings.autoAllow = AutoAllow.edits;
      expect((await call('caw_set_track', {'track': 'tbass0001', 'name': 'Sub'})).structured!['status'], 'applied');
      expect(ws.tree.node('tbass0001')!.fields['name'], 'Sub');
      expect((await call('caw_write_pattern', {'id': 'pbeat0001', 'source': '0 C3 1 1'})).structured!['status'], 'applied');
      expect(ws.tree.node('pbeat0001')!.fields['source'], '0 C3 1 1');
      expect(ws.opsForCalls, 2);
      // A bad argument is the protocol's invalid params (McpServer turns the ArgumentError into -32602); volume tops out at
      // 3.98 (+12 dB).
      expect(() => call('caw_set_track', {'track': 'tbass0001', 'volume': 5}),
          throwsA(isA<ArgumentError>().having((e) => '${e.message}', 'message', contains('volume'))));
      final refused = await call('caw_add_track', const {'template': 'nope'});
      expect(refused.isError, true);
      expect((await call('caw_list_templates', const {})).structured!['templates'], hasLength(1));
    });
  });

  group('ops', () {
    test('propose changes nothing and shows the diff', () async {
      final r = await call('caw_propose_edit', {'ops': setVolume});
      expect(r.isError, false);
      expect(r.structured!['changes'], ['set track tdrums001 "Drums" .volume: 0.8 -> 0.5']);
      expect(r.structured!['wouldApply'], 'after the user allows it');
      expect(ws.commits, 0);
    });

    test('inserts get an id and a key when left out, and later ops can use them', () async {
      settings.autoAllow = AutoAllow.editsAndDeletes;  // new tracks land at once
      final r = await call('caw_apply_edit', {
        'ops': [
          {'op': 'insert', 'parent': 'root', 'list': 'tracks', 'kind': 'track', 'fields': {'name': 'Keys'}},
        ],
        'label': 'Add keys'
      });
      expect(r.structured!['status'], 'applied');
      final id = (r.structured!['createdIds'] as List).single as String;
      expect(id, startsWith('l'), reason: 'tracks are layers: the app\'s own prefix');
      expect(NodeIds.isValid(id), true);
      expect(ws.tree.children(rootId, 'tracks').last, id);
      expect(ws.tree.node(id)!.fields['id'], id);
      final r2 = await call('caw_apply_edit', {
        'ops': [
          {'op': 'insert', 'parent': 'root', 'list': 'tracks', 'kind': 'track', 'node': 'tkeys0002', 'fields': {'name': 'Pad'}},
          {'op': 'insert', 'parent': 'tkeys0002', 'list': 'clips', 'kind': 'clip', 'fields': <String, Object?>{}},
        ],
        'label': 'Pad with a clip'
      });
      expect(r2.structured!['status'], 'applied');
      expect(ws.tree.children('tkeys0002', 'clips'), hasLength(1));
    });

    test('bad ops, schema refusals, invalid projects and too many ops are refused with the reason', () async {
      Future<String> refused(List<Object?> ops) async {
        final r = await call('caw_propose_edit', {'ops': ops});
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

    test('reading: a node with a field, pattern code, schema, status', () async {
      final node = await call('caw_read_node', {'id': 'tdrums001', 'depth': 1});
      expect((node.structured!['children'] as Map)['clips'], hasLength(1));
      final field = await call('caw_read_node', {'id': 'pbeat0001', 'field': 'source'});
      expect(field.structured!['value'], '0 C2 1 1');
      final code = await call('caw_read_code', {'id': 'pbeat0001'});
      expect(code.structured!['source'], '0 C2 1 1');
      final all = await call('caw_read_code', const {});
      expect(all.structured!['patterns'], [{'id': 'pbeat0001', 'name': 'Beat', 'sourceLength': 8}]);
      final schema = await call('caw_schema', const {});
      expect((schema.structured!['schema'] as Map)['root'], 'project');
      final status = await call('caw_status', const {});
      expect(status.structured!['withoutAsking'], AutoAllow.reads.label);
      expect(status.structured!['rendering'], 'unavailable');
      expect(status.structured!['app'], {'project': 'Song'});
      expect((await call('caw_read_node', {'id': 'tmissing0'})).isError, true);
    });
  });
}

class _SlowRenderer implements AgentRenderer {
  Completer<RenderOutcome> done = Completer();
  @override
  Future<RenderOutcome> render(Map<String, Object?> request) => done.future;
  @override
  Future<RenderOutcome> analyse(Map<String, Object?> request) => done.future;
}
