// The AI connector in the app (lib/model/ai/): its settings round-trip through JSON and ai-connector.json with every
// value kept in range; the workspace maps the open project to the tree, refuses what the project reader refuses,
// commits as another author's edit and gates C++ source changes on the user's trust; the connector starts, answers
// and stops; the prompt names the endpoint, token and permissions.
import 'dart:convert';
import 'dart:io';

import 'package:caw/engine/engine.dart' show NativeComponentTrust;
import 'package:caw/model/ai/ai_connector.dart';
import 'package:caw/model/ai/ai_settings_store.dart';
import 'package:caw/model/ai/ai_workspace.dart';
import 'package:caw/model/collab/project_ops.dart';
import 'package:caw/model/project.dart';
import 'package:caw_collab/caw_collab.dart';
import 'package:caw_collab/mcp.dart';
import 'package:flutter_test/flutter_test.dart';

import 'mcp_fake_workspace.dart';

class _Host implements AgentProjectHost {
  _Host(this.project);

  @override
  ProjectDoc project;

  @override
  String? editBlocked;

  List<ProjectOp> touched = [];
  NativeComponentTrust? trust;

  @override
  void applyAgentProject(ProjectDoc next, Iterable<ProjectOp> touched) {
    project = next;
    this.touched = touched.toList();
  }

  @override
  NativeComponentTrust? trustFor(String componentId, String fingerprint) => trust;

  @override
  Map<String, Object?> status() => {'project': project.name};
}

ProjectDoc _project() => ProjectDoc(id: 'song', name: 'Song', bpm: 120, modules: [
      ModuleDoc(id: 'pat', name: 'Beat', source: '---\nkind: pattern\nlength: 16\n---\n0 C2 1 1\n'),
    ], layers: [
      LayerDoc(id: 'drums', name: 'Drums', color: 0, volume: 0.9),
    ]);

void main() {
  group('settings', () {
    test('round-trip through JSON', () {
      final s = ConnectorSettings(
        enabled: true,
        port: 50000,
        bind: ConnectorBind.lan,
        edits: AgentPermission.direct,
        destructive: AgentPermission.blocked,
        requestsPerMinute: 300,
        maxOpsPerEdit: 50,
        maxRequestBytes: 65536,
        approvalWaitSeconds: 10,
        pendingExpiryMinutes: 5,
        activityLog: false,
        legacyClients: false,
        publicTunnel: true,
        allowedOrigins: ['http://localhost:3000'],
      );
      final back = ConnectorSettings.fromJson(jsonDecode(jsonEncode(s.toJson())));
      expect(back.toJson(), s.toJson());
      expect(back.tokenReplaced, false);
    });

    test('defaults are safe: off, localhost, ask, no tunnel, a fresh 256-bit token', () {
      final s = ConnectorSettings.fromJson(null);
      expect(s.enabled, false);
      expect(s.bind, ConnectorBind.localhost);
      expect(s.edits, AgentPermission.ask);
      expect(s.destructive, AgentPermission.ask);
      expect(s.publicTunnel, false);
      expect(isAgentToken(s.token), true);
      expect(base64Url.decode('${s.token.substring(agentTokenPrefix.length)}='), hasLength(32));
      expect(s.tokenReplaced, true);
      expect(ConnectorSettings().token, isNot(s.token));
    });

    test('bad values fall back or are clamped; bad origins are dropped', () {
      final s = ConnectorSettings.fromJson({
        'enabled': 'yes',
        'port': 80,
        'bind': 'everywhere',
        'edits': 'sudo',
        'requestsPerMinute': 1e9,
        'maxOpsPerEdit': -5,
        'maxRequestBytes': 1 << 40,
        'approvalWaitSeconds': double.nan,
        'token': 'short',
        'allowedOrigins': ['http://ok.example', 'javascript:alert(1)', 'http://ok.example', 7],
      });
      expect(s.enabled, false);
      expect(s.port, ConnectorLimits.minPort);
      expect(s.bind, ConnectorBind.localhost);
      expect(s.edits, AgentPermission.ask);
      expect(s.requestsPerMinute, 6000);
      expect(s.maxOpsPerEdit, 1);
      expect(s.maxRequestBytes, ConnectorLimits.maxRequestBytes);
      expect(s.approvalWaitSeconds, 60);
      expect(s.tokenReplaced, true);
      expect(s.allowedOrigins, ['http://ok.example']);
    });

    test('tokens compare by content only', () {
      final t = newAgentToken();
      expect(tokensEqual(t, t), true);
      expect(tokensEqual('${t}x', t), false);
      expect(tokensEqual(t.substring(1), t), false);
      expect(tokensEqual('', t), false);
    });

    test('the store saves and loads ai-connector.json, and saves a replaced token at once', () async {
      final dir = await Directory.systemTemp.createTemp('caw_ai_');
      addTearDown(() => dir.delete(recursive: true));
      final store = AiSettingsStore.inDirectory(dir);
      final first = await store.load();
      expect(File('${dir.path}/ai-connector.json').existsSync(), true);
      expect((await store.load()).token, first.token);
      first
        ..edits = AgentPermission.direct
        ..port = 50123;
      await store.save(first);
      final again = await store.load();
      expect(again.edits, AgentPermission.direct);
      expect(again.port, 50123);
      await File('${dir.path}/ai-connector.json').writeAsString('{not json');
      final damaged = await store.load();
      expect(damaged.enabled, false);
      expect((await store.load()).token, damaged.token);
    });
  });

  group('workspace', () {
    test('reads the open project as the tree and commits an edit as the project', () {
      final host = _Host(_project());
      final ws = AppAgentWorkspace(host);
      final t = ws.readTree()!;
      final track = t.children(rootId, 'tracks').single;
      expect(t.node(track)!.fields['name'], 'Drums');
      t.apply(SetOp(node: track, field: 'volume', value: 0.4, author: agentAuthor, clientSeq: 0, baseSeq: 0));
      expect(ws.check(t), isNull);
      ws.commit(t, {track}, 'Quieter');
      expect(host.project.layers.single.volume, 0.4);
      expect(host.project.id, 'song');
      expect(host.touched.map((o) => (o as ProjectDelete).node), ['drums']);
    });

    test('a tree the project reader refuses is reported, not committed', () {
      final host = _Host(_project());
      final ws = AppAgentWorkspace(host);
      final t = ws.readTree()!;
      t.apply(SetOp(node: rootId, field: 'modules_bad', value: 1, author: agentAuthor, clientSeq: 0, baseSeq: 0));
      final track = t.children(rootId, 'tracks').single;
      t.apply(SetOp(node: track, field: 'volume', value: 'loud', author: agentAuthor, clientSeq: 0, baseSeq: 0));
      expect(ws.check(t), isNotNull);
      expect(() => ws.commit(t, {track}, 'x'), throwsStateError);
      expect(host.project.layers.single.volume, 0.9);
    });

    test('C++ source changes are native and trusted only by the user\'s choice', () {
      final host = _Host(_project());
      final ws = AppAgentWorkspace(host);
      final t = ws.readTree()!;
      final op = SetOp(node: rootId, field: 'cpp_components', value: [
        {'id': 'cpp-1', 'componentId': 'user.fuzz', 'name': 'Fuzz', 'files': {'fuzz.cpp': 'int x;'}},
      ], author: agentAuthor, clientSeq: 0, baseSeq: 0);
      expect(ws.isNative(op, t), true);
      expect(ws.isNative(SetOp(node: rootId, field: 'bpm', value: 1, author: agentAuthor, clientSeq: 0, baseSeq: 0), t), false);
      expect(ws.nativeTrusted(op, t), false);
      host.trust = NativeComponentTrust.trusted;
      expect(ws.nativeTrusted(op, t), true);
      host.trust = NativeComponentTrust.blocked;
      expect(ws.nativeTrusted(op, t), false);
    });

    test('rendering is unavailable', () async {
      final r = await AppAgentWorkspace(_Host(_project())).renderer.render(const {});
      expect(r.available, false);
    });
  });

  group('connector', () {
    test('starts on its settings, serves with the token, regenerates it, stops', () async {
      final dir = await Directory.systemTemp.createTemp('caw_ai_');
      addTearDown(() => dir.delete(recursive: true));
      final probe = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final port = probe.port;
      await probe.close();
      await File('${dir.path}/ai-connector.json').writeAsString(jsonEncode({'enabled': true, 'port': port}));
      final c = await AiConnector.open(store: AiSettingsStore.inDirectory(dir), workspace: FakeWorkspace(), appVersion: 'test');
      addTearDown(c.dispose);
      expect(c.running, true, reason: c.problem);
      expect(c.http.address, InternetAddress.loopbackIPv4);

      Future<int> list(String token) async {
        final client = HttpClient();
        try {
          final req = await client.postUrl(Uri.parse('http://127.0.0.1:$port/mcp'));
          req.headers
            ..set('Authorization', 'Bearer $token')
            ..contentType = ContentType.json;
          req.write(jsonEncode({'jsonrpc': '2.0', 'id': 1, 'method': 'tools/list'}));
          final res = await req.close();
          await res.drain<void>();
          return res.statusCode;
        } finally {
          client.close(force: true);
        }
      }

      final old = c.settings.token;
      expect(await list(old), 200);
      await c.regenerateToken();
      expect(await list(old), 401);
      expect(await list(c.settings.token), 200);
      expect(c.log.entries, isNotEmpty);
      await c.update((s) => s.enabled = false);
      expect(c.running, false);
      expect((await AiSettingsStore.inDirectory(dir).load()).enabled, false);
    });

    test('the prompt names the endpoint, token, permissions and tools; it can leave the token out', () async {
      final c = await AiConnector.open(store: AiSettingsStore(null), workspace: FakeWorkspace(), appVersion: 'test');
      addTearDown(c.dispose);
      final p = await c.prompt();
      expect(p, contains('http://127.0.0.1:${c.settings.port}/mcp'));
      expect(p, contains('Authorization: Bearer ${c.settings.token}'));
      expect(p, contains('each edit waits for my approval'));
      expect(p, contains('caw_apply_edit'));
      final safe = await c.prompt(withToken: false);
      expect(safe, isNot(contains(c.settings.token)));
    });
  });
}
