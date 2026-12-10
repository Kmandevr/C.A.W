// The AI connector's screens (lib/ui/ai/, lib/ui/settings/ai_settings.dart): Settings › AI changes the connector's
// settings, lists and revokes rules and makes a new token; the AI helper sheet shows the token hidden, who connected,
// what waits and the AI's edits with their own Undo; the permission prompt queues requests one sheet at a time and
// Deny, Allow once and Allow always (a rule for the whole category) answer them; and a request over the connector's
// real HTTP server raises the prompt, whose Allow once applies it.
import 'dart:convert';
import 'dart:io';

import 'package:caw/model/ai/ai_connector.dart';
import 'package:caw/model/ai/ai_settings_store.dart';
import 'package:caw/model/settings.dart';
import 'package:caw/ui/ai/ai_helper_sheet.dart';
import 'package:caw/ui/ai/ai_prompt_host.dart';
import 'package:caw/ui/settings/settings_page.dart';
import 'package:caw/ui/settings/settings_registry.dart';
import 'package:caw_collab/caw_collab.dart';
import 'package:caw_collab/mcp.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'ai_screens_fixture.dart';
import 'mcp_fake_workspace.dart';

Future<void> _phone(WidgetTester tester) async {
  tester.view.physicalSize = const Size(390, 844);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
}

/// [child] under the permission prompt's host, as the app puts it.
Widget _app(AiConnector c, Widget child) => MaterialApp(
  home: AiPromptHost(
    connector: ValueNotifier<AiConnector?>(c),
    child: Scaffold(body: child),
  ),
);

/// Real sockets for the HTTP test (the test binding's own overrides fake every response).
class _RealHttp extends HttpOverrides {}

void main() {
  group('Settings › AI', () {
    Future<AiConnector> pump(WidgetTester tester, FakeWorkspace ws) async {
      await _phone(tester);
      final c = await openTestConnector(tester, ws);
      await tester.pumpWidget(
        MaterialApp(
          home: SettingsPage(settings: Settings(), initial: SettingsSection.ai, ai: c),
        ),
      );
      await tester.tap(find.text('AI'));
      await tester.pumpAndSettle();
      return c;
    }

    testWidgets('the level, where it listens and the log change the connector\'s settings', (tester) async {
      final c = await pump(tester, FakeWorkspace());
      expect(find.text(lanWarning), findsOneWidget);
      // Both are choice fields (2026-12-10): a tap opens the list.
      await tester.tap(find.byKey(const ValueKey('ai-level')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Edits').last);
      await tester.pumpAndSettle();
      expect(c.settings.autoAllow, AutoAllow.edits);
      await tester.tap(find.byKey(const ValueKey('ai-listen')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Local network').last);
      await tester.pumpAndSettle();
      expect(c.settings.bind, ConnectorBind.lan);
      await tester.scrollUntilVisible(
        find.byKey(const ValueKey('ai-log')),
        100,
        scrollable: find.byType(Scrollable).last,
      );
      await tester.tap(find.byKey(const ValueKey('ai-log')));
      await tester.pumpAndSettle();
      expect(c.settings.activityLog, false);
    });

    testWidgets('turning it on starts listening; off stops', (tester) async {
      final c = await pump(tester, FakeWorkspace());
      await tester.runAsync(() async => c.update((s) => s.port = 0));
      await tester.tap(find.byKey(const ValueKey('ai-enabled')));
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 300)));
      await tester.pumpAndSettle();
      expect(c.settings.enabled, true);
      expect(c.running, true, reason: c.problem);
      await tester.tap(find.byKey(const ValueKey('ai-enabled')));
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 300)));
      await tester.pumpAndSettle();
      expect(c.running, false);
    });

    testWidgets('rules are listed in plain words and revoked; a new token replaces the old', (tester) async {
      final ws = FakeWorkspace();
      final c = await pump(tester, ws);
      expect(find.byKey(const ValueKey('ai-rules-empty')), findsOneWidget);
      final id = await aiCall(tester, c, 'caw_apply_edit', {'ops': volumeOps, 'label': 'Quieter drums'});
      await tester.runAsync(() => c.allowAlways(id, wholeCategory: true));
      await tester.pumpAndSettle();
      final rule = c.rules.single;
      await tester.ensureVisible(find.byKey(ValueKey('ai-revoke-${rule.id}')));
      await tester.pumpAndSettle();
      expect(find.text('Edit the song'), findsOneWidget);
      expect(find.text('Every request of this kind, from AI clients with this token'), findsOneWidget);
      await tester.tap(find.byKey(ValueKey('ai-revoke-${rule.id}')));
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pumpAndSettle();
      expect(c.rules, isEmpty);
      expect(find.byKey(const ValueKey('ai-rules-empty')), findsOneWidget);
      final old = c.settings.token;
      await tester.scrollUntilVisible(
        find.byKey(const ValueKey('ai-new-token')),
        100,
        scrollable: find.byType(Scrollable).last,
      );
      await tester.tap(find.byKey(const ValueKey('ai-new-token')));
      await tester.pumpAndSettle();
      expect(c.settings.token, isNot(old));
    });

    testWidgets('without a connector the rows show, and do nothing', (tester) async {
      await _phone(tester);
      await tester.pumpWidget(
        MaterialApp(
          home: SettingsPage(settings: Settings(), initial: SettingsSection.ai),
        ),
      );
      await tester.tap(find.text('AI'));
      await tester.pumpAndSettle();
      for (final id in ['ai.enabled', 'ai.listen', 'ai.autoAllow', 'ai.rules', 'ai.context', 'ai.token', 'ai.log']) {
        expect(find.byKey(ValueKey('setting-$id'), skipOffstage: false), findsOneWidget, reason: id);
      }
      expect(find.text('Not available on this device'), findsOneWidget);
    });
  });

  group('the AI helper sheet', () {
    testWidgets('shows the token hidden, who connected, what waits and the AI\'s edits', (tester) async {
      await _phone(tester);
      final ws = FakeWorkspace();
      final c = await openTestConnector(tester, ws);
      c.log.add(
        ActivityEntry(at: aiTestNow, client: 'Claude', method: 'tools/call', tool: 'caw_list_tracks', outcome: 'ok'),
      );
      await tester.runAsync(() => c.update((s) => s.autoAllow = AutoAllow.edits));
      await aiCall(tester, c, 'caw_apply_edit', {'ops': volumeOps, 'label': 'Quieter drums'});
      await tester.runAsync(() => c.update((s) => s.autoAllow = AutoAllow.reads));
      final waiting = await aiCall(tester, c, 'caw_apply_edit', {'ops': deleteOps, 'label': 'Drop the clip'});
      // The prompt for the waiting request is put off, so the sheet underneath can be checked.
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: AiHelperSheet(connector: c)),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('ai-helper-connect')), findsNothing, reason: 'off: nothing to connect to');
      expect(find.byKey(ValueKey('ai-waiting-$waiting')), findsOneWidget);
      expect(find.text('Claude: delete things'), findsOneWidget);
      expect(find.byKey(const ValueKey('ai-client-Claude')), findsOneWidget);
      expect(find.text('“Quieter drums”'), findsOneWidget);
      expect(aiHelperSummary(c), 'Off: let an AI app you already use work on this song');
    });

    testWidgets('Advanced gives local clients the address, the token hidden until shown, and the prompt', (
      tester,
    ) async {
      await _phone(tester);
      final c = await openTestConnector(tester, FakeWorkspace());
      await tester.runAsync(
        () => c.update(
          (s) => s
            ..port = 0
            ..enabled = true,
        ),
      );
      expect(c.running, true, reason: c.problem);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: AiHelperSheet(connector: c)),
        ),
      );
      await tester.pumpAndSettle();
      // The token is for local clients, under the collapsed Advanced (owner, 2026-12-08).
      expect(find.byKey(const ValueKey('ai-helper-connect')), findsNothing);
      await tester.ensureVisible(find.byKey(const ValueKey('ai-advanced')));
      await tester.tap(find.byKey(const ValueKey('ai-advanced')));
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.byKey(const ValueKey('ai-copy-prompt')));
      await tester.pumpAndSettle();
      expect(find.text('http://127.0.0.1:${c.http.port}/mcp'), findsOneWidget);
      expect(find.text(c.settings.token), findsNothing);
      await tester.tap(find.byKey(const ValueKey('kit-show-Token')));
      await tester.pumpAndSettle();
      expect(find.text(c.settings.token), findsOneWidget);
      expect(find.byKey(const ValueKey('ai-copy-prompt')), findsOneWidget);
      await tester.runAsync(() => c.update((s) => s.enabled = false));
    });

    testWidgets('Undo takes back one AI edit, apart from the user\'s undo, and says why it can\'t', (tester) async {
      await _phone(tester);
      final ws = FakeWorkspace();
      final c = await openTestConnector(tester, ws);
      await tester.runAsync(() => c.update((s) => s.autoAllow = AutoAllow.edits));
      final a = await aiCall(tester, c, 'caw_set_track', {'track': 'tbass0001', 'name': 'Sub'});
      final b = await aiCall(tester, c, 'caw_apply_edit', {'ops': volumeOps, 'label': 'Quieter drums'});
      expect(ws.tree.node('tbass0001')!.fields['name'], 'Sub');
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: AiHelperSheet(connector: c)),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(ValueKey('ai-undo-$a')));
      await tester.pumpAndSettle();
      expect(ws.tree.node('tbass0001')!.fields['name'], 'Bass');
      expect(c.book.byId(a)!.status, RequestStatus.undone);
      expect(find.byKey(ValueKey('ai-edit-$a')), findsNothing);
      expect(find.byKey(ValueKey('ai-edit-$b')), findsOneWidget);
      // Something else changed what the edit changed: Undo says so and changes nothing.
      ws.tree.apply(SetOp(node: 'tdrums001', field: 'volume', value: 0.9, author: 'me', clientSeq: 1, baseSeq: 0));
      await tester.tap(find.byKey(ValueKey('ai-undo-$b')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('ai-undo-problem')), findsOneWidget);
      expect(ws.tree.node('tdrums001')!.fields['volume'], 0.9);
      expect(c.book.byId(b)!.status, RequestStatus.applied);
    });
  });

  group('the permission prompt', () {
    testWidgets('requests queue one sheet at a time; Deny, Allow once and Allow always answer them', (tester) async {
      await _phone(tester);
      final ws = FakeWorkspace();
      final c = await openTestConnector(tester, ws);
      await tester.pumpWidget(_app(c, const Text('Arrange')));
      final first = await aiCall(tester, c, 'caw_apply_edit', {'ops': deleteOps, 'label': 'Drop the clip'});
      final second = await aiCall(tester, c, 'caw_set_track', {'track': 'tbass0001', 'name': 'Sub'});
      final third = await aiCall(tester, c, 'caw_apply_edit', {'ops': volumeOps, 'label': 'Quieter drums'});
      await tester.pumpAndSettle();

      // The oldest first, naming the AI, the category in plain words and the AI's own words.
      expect(find.byKey(ValueKey('ai-permission-$first')), findsOneWidget);
      expect(find.byKey(ValueKey('ai-permission-$second')), findsNothing);
      expect(find.text('1 of 3 waiting'), findsOneWidget);
      expect(find.textContaining('delete things', findRichText: true), findsWidgets);
      expect(find.text('“Drop the clip”'), findsOneWidget);
      expect(find.text('Always allow Claude to delete things'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('ai-deny')));
      await tester.pumpAndSettle();
      expect(c.book.byId(first)!.status, RequestStatus.denied);
      expect(ws.tree.node('cclip0001'), isNotNull);

      expect(find.byKey(ValueKey('ai-permission-$second')), findsOneWidget);
      expect(find.text('1 of 2 waiting'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('ai-allow-once')));
      await tester.pumpAndSettle();
      expect(c.book.byId(second)!.status, RequestStatus.applied);
      expect(ws.tree.node('tbass0001')!.fields['name'], 'Sub');
      expect(c.rules, isEmpty);

      expect(find.byKey(ValueKey('ai-permission-$third')), findsOneWidget);
      expect(find.text('1 of 2 waiting'), findsNothing);
      await tester.tap(find.text('Always allow Claude to edit the song'));
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pumpAndSettle();
      expect(c.book.byId(third)!.status, RequestStatus.applied);
      expect(ws.tree.node('tdrums001')!.fields['volume'], 0.5);
      // The rule covers the whole category for this AI, not the one tool.
      expect(c.rules.single.category, AgentCategory.edit);
      expect(c.rules.single.tool, isNull);
      expect(find.byType(BottomSheet), findsNothing);
      expect(c.settings.allows(AgentCategory.edit, 'caw_set_track', c.agent), true);
      expect(c.settings.allows(AgentCategory.destructive, 'caw_apply_edit', c.agent), false);
    });

    testWidgets('native source shows whole with its diff, under the native category', (tester) async {
      await _phone(tester);
      final c = await openTestConnector(tester, FakeWorkspace());
      await tester.pumpWidget(_app(c, const Text('Build')));
      await aiCall(tester, c, 'caw_apply_edit', {'ops': nativeOps, 'label': 'Halve the gain'});
      await tester.pumpAndSettle();
      expect(find.text('Always allow Claude to run or change code on this device'), findsOneWidget);
      expect(find.byKey(const ValueKey('ai-native-diff')), findsOneWidget);
      expect(find.text('+ float gain = 0.5f;'), findsOneWidget);
    });

    testWidgets('a request settled elsewhere closes its sheet; one swiped away waits in the helper', (tester) async {
      await _phone(tester);
      final c = await openTestConnector(tester, FakeWorkspace());
      await tester.pumpWidget(_app(c, const Text('Arrange')));
      final a = await aiCall(tester, c, 'caw_apply_edit', {'ops': volumeOps, 'label': 'Quieter drums'});
      await tester.pumpAndSettle();
      expect(find.byKey(ValueKey('ai-permission-$a')), findsOneWidget);
      c.deny(a);
      await tester.pumpAndSettle();
      expect(find.byKey(ValueKey('ai-permission-$a')), findsNothing);

      final b = await aiCall(tester, c, 'caw_apply_edit', {'ops': volumeOps, 'label': 'Quieter drums'});
      await tester.pumpAndSettle();
      expect(find.byKey(ValueKey('ai-permission-$b')), findsOneWidget);
      await tester.tapAt(const Offset(200, 20)); // the scrim: put off
      await tester.pumpAndSettle();
      expect(find.byKey(ValueKey('ai-permission-$b')), findsNothing);
      expect(c.book.byId(b)!.status, RequestStatus.pending);
      // A new request still shows.
      final d = await aiCall(tester, c, 'caw_set_track', {'track': 'tbass0001', 'name': 'Sub'});
      await tester.pumpAndSettle();
      expect(find.byKey(ValueKey('ai-permission-$d')), findsOneWidget);
    });
  });

  testWidgets('a request over the connector\'s HTTP server raises the prompt; Allow once applies it', (tester) async {
    await _phone(tester);
    final ws = FakeWorkspace();
    final c = (await tester.runAsync(() async {
      final c = await AiConnector.open(store: AiSettingsStore(null), workspace: ws, appVersion: 'test');
      await c.update(
        (s) => s
          ..approvalWaitSeconds = 0
          ..autoAllow = AutoAllow.reads
          ..port = 0
          ..enabled = true,
      );
      return c;
    }))!;
    addTearDown(c.dispose);
    expect(c.running, true, reason: c.problem);
    await tester.pumpWidget(_app(c, const Text('Arrange')));

    final reply = (await tester.runAsync(
      () => HttpOverrides.runWithHttpOverrides(() async {
        // The test binding answers every HttpClient with 400; this request goes to the real server.
        final client = HttpClient();
        try {
          final req = await client.postUrl(Uri.parse('http://127.0.0.1:${c.http.port}/mcp'));
          req.headers
            ..set('Authorization', 'Bearer ${c.settings.token}')
            ..set('Accept', 'application/json')
            ..set('MCP-Protocol-Version', '2026-07-28')
            ..set('Mcp-Method', 'tools/call')
            ..set('Mcp-Name', 'caw_set_track')
            ..contentType = ContentType.json;
          req.add(
            utf8.encode(
              jsonEncode({
                'jsonrpc': '2.0',
                'id': 1,
                'method': 'tools/call',
                'params': {
                  'name': 'caw_set_track',
                  'arguments': {'track': 'tbass0001', 'name': 'Sub'},
                  '_meta': {
                    'io.modelcontextprotocol/protocolVersion': '2026-07-28',
                    'io.modelcontextprotocol/clientInfo': {'name': 'Claude', 'version': '1'},
                    'io.modelcontextprotocol/clientCapabilities': <String, Object?>{},
                  },
                },
              }),
            ),
          );
          final res = await req.close();
          return jsonDecode(await utf8.decodeStream(res)) as Map;
        } finally {
          client.close(force: true);
        }
      }, _RealHttp()),
    ))!;
    final structured = (reply['result'] as Map)['structuredContent'] as Map;
    expect(structured['status'], 'pending');
    await tester.pumpAndSettle();
    expect(find.byKey(ValueKey('ai-permission-${structured['id']}')), findsOneWidget);
    expect(find.textContaining('Claude', findRichText: true), findsWidgets);
    await tester.tap(find.byKey(const ValueKey('ai-allow-once')));
    await tester.pumpAndSettle();
    expect(ws.tree.node('tbass0001')!.fields['name'], 'Sub');
    expect(find.byType(BottomSheet), findsNothing);
    await tester.runAsync(() => c.update((s) => s.enabled = false));
  });
}
