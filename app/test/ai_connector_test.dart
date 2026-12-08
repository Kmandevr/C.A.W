// The AI connector in the app (lib/model/ai/): its settings and allow rules round-trip through JSON and
// ai-connector.json with every value kept in range; the workspace maps the open project to the tree, refuses what the
// project reader refuses or a repeated C++ component id, commits under the agent's identity, gates C++ source on the
// user's trust and turns the higher-level actions into ops; the connector starts (on the local network over TLS with
// a fingerprint to pin), answers, rotates its token when it leaves the network, keeps its history across restarts
// while the log is on, and stops; the prompt names the endpoint, token and what runs without asking.
import 'dart:convert';
import 'dart:io';

import 'package:caw/engine/component_info.dart';
import 'package:caw/engine/engine.dart' show NativeComponentTrust;
import 'package:caw/model/ai/ai_connector.dart';
import 'package:caw/model/ai/ai_history_store.dart';
import 'package:caw/model/ai/ai_settings_store.dart';
import 'package:caw/model/ai/ai_workspace.dart';
import 'package:caw/model/collab/project_ops.dart';
import 'package:caw/model/project.dart';
import 'package:caw/model/templates.dart';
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

  @override
  bool liveSession = false;

  List<ProjectOp> touched = [];
  AgentIdentity? agent;
  NativeComponentTrust? trust;

  @override
  void applyAgentProject(ProjectDoc next, Iterable<ProjectOp> touched, AgentIdentity agent) {
    project = next;
    this.touched = touched.toList();
    this.agent = agent;
  }

  @override
  NativeComponentTrust? trustFor(String componentId, String fingerprint) => trust;

  @override
  Map<String, Object?> status() => {'project': project.name};

  @override
  List<TemplateDoc> trackTemplates = [];

  @override
  List<NativeComponentInfo> components = const [
    NativeComponentInfo(id: 'caw.gain', name: 'Gain', role: 'effect', parameters: [
      ComponentParameterInfo(id: 'gain', name: 'Gain', defaultValue: 1, min: 0, max: 2),
    ]),
  ];
}

ProjectDoc _project() => ProjectDoc(id: 'song', name: 'Song', bpm: 120, modules: [
      ModuleDoc(id: 'pat', name: 'Beat', source: '---\nkind: pattern\nlength: 16\n---\n0 C2 1 1\n'),
    ], layers: [
      LayerDoc(id: 'drums', name: 'Drums', color: 0, volume: 0.9, components: [ComponentUseDoc('caw.gain')]),
    ]);

Map<String, Object?> _cpp(String id, String componentId, String source) =>
    {'id': id, 'component_id': componentId, 'name': 'Fuzz', 'files': {'fuzz.cpp': source}};

Future<int> _freePort() async {
  final probe = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  final port = probe.port;
  await probe.close();
  return port;
}

/// A tools/list POST; [pin] is the certificate fingerprint to trust over https.
Future<int> _list(String url, String token, {String? pin}) async {
  final client = HttpClient();
  if (pin != null) client.badCertificateCallback = (cert, host, port) => certificateFingerprint(cert.der) == pin;
  try {
    final req = await client.postUrl(Uri.parse(url));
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

void main() {
  group('settings', () {
    test('round-trip through JSON, rules included', () {
      final s = ConnectorSettings(
        enabled: true,
        port: 50000,
        bind: ConnectorBind.lan,
        autoAllow: AutoAllow.editsAndDeletes,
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
      s.addRule(AgentCategory.render, AgentIdentity.local, tool: 'caw_render');
      s.addRule(AgentCategory.native, AgentIdentity.local);
      final back = ConnectorSettings.fromJson(jsonDecode(jsonEncode(s.toJson())));
      expect(back.toJson(), s.toJson());
      expect(back.rules, hasLength(2));
      expect(back.allows(AgentCategory.render, 'caw_render', AgentIdentity.local), true);
      expect(back.allows(AgentCategory.render, 'caw_analyse', AgentIdentity.local), false);
      expect(back.tokenReplaced, false);
    });

    test('a file saved before the default became "edits" keeps its level; one that names none gets the default', () {
      final token = ConnectorSettings().token;
      // As version 2 wrote it with the old default.
      final old = {'version': 2, 'enabled': true, 'port': 47615, 'bind': 'localhost', 'autoAllow': 'reads', 'rules': [],
        'token': token};
      expect(ConnectorSettings.fromJson(old).autoAllow, AutoAllow.reads);
      expect(ConnectorSettings.fromJson({...old, 'autoAllow': 'edits_deletes'}).autoAllow, AutoAllow.editsAndDeletes);
      expect(ConnectorSettings.fromJson({...old}..remove('autoAllow')).autoAllow, AutoAllow.edits);
      // A rule saved for destructive still reads and still covers only deletes.
      final rule = {'id': 'r12345678', 'category': 'destructive', 'agent': 'agent', 'created': '2026-12-08T00:00:00Z'};
      final s = ConnectorSettings.fromJson({...old, 'rules': [rule]});
      expect(s.allows(AgentCategory.destructive, 'caw_apply_edit', AgentIdentity.local), true);
      expect(s.allows(AgentCategory.structure, 'caw_apply_edit', AgentIdentity.local), false);
    });

    test('defaults are safe: off, localhost, plain edits only, no rules, no tunnel, a fresh 256-bit token', () {
      final s = ConnectorSettings.fromJson(null);
      expect(s.enabled, false);
      expect(s.bind, ConnectorBind.localhost);
      expect(s.autoAllow, AutoAllow.edits);
      expect(s.rules, isEmpty);
      expect(s.publicTunnel, false);
      expect(s.tlsIdentity, isNull);
      expect(isAgentToken(s.token), true);
      expect(base64Url.decode('${s.token.substring(agentTokenPrefix.length)}='), hasLength(32));
      expect(s.tokenReplaced, true);
      expect(ConnectorSettings().token, isNot(s.token));
    });

    test('bad values fall back or are clamped; bad origins and rules are dropped', () {
      final s = ConnectorSettings.fromJson({
        'enabled': 'yes',
        'port': 80,
        'bind': 'everywhere',
        'autoAllow': 'sudo',
        'requestsPerMinute': 1e9,
        'maxOpsPerEdit': -5,
        'maxRequestBytes': 1 << 40,
        'approvalWaitSeconds': double.nan,
        'token': 'short',
        'allowedOrigins': ['http://ok.example', 'javascript:alert(1)', 'http://ok.example', 7],
        'rules': ['junk', {'id': 'r1', 'category': 'root'}, {'id': 5}],
      });
      expect(s.enabled, false);
      expect(s.port, ConnectorLimits.minPort);
      expect(s.bind, ConnectorBind.localhost);
      expect(s.autoAllow, AutoAllow.edits);
      expect(s.requestsPerMinute, ConnectorLimits.maxRequestsPerMinute);
      expect(ConnectorLimits.maxRequestsPerMinute, 600);
      expect(s.maxOpsPerEdit, 1);
      expect(s.maxRequestBytes, ConnectorLimits.maxRequestBytes);
      expect(s.approvalWaitSeconds, 60);
      expect(s.tokenReplaced, true);
      expect(s.allowedOrigins, ['http://ok.example']);
      expect(s.rules, isEmpty);
    });

    test('rules are deduplicated, capped and revoked by id', () {
      final s = ConnectorSettings();
      final a = s.addRule(AgentCategory.edit, AgentIdentity.local);
      expect(s.addRule(AgentCategory.edit, AgentIdentity.local).id, a.id);
      expect(s.rules, hasLength(1));
      for (var i = 0; i < 100; i++) {
        s.addRule(AgentCategory.read, AgentIdentity.local, tool: 'tool$i');
      }
      expect(s.rules.length, ConnectorLimits.maxRules);
      expect(s.revokeRule(a.id) || !s.rules.any((r) => r.id == a.id), true);
      expect(s.rules.any((r) => r.id == a.id), false);
      expect(s.revokeRule('rnothere0'), false);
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
        ..autoAllow = AutoAllow.edits
        ..port = 50123;
      await store.save(first);
      final again = await store.load();
      expect(again.autoAllow, AutoAllow.edits);
      expect(again.port, 50123);
      await File('${dir.path}/ai-connector.json').writeAsString('{not json');
      final damaged = await store.load();
      expect(damaged.enabled, false);
      expect((await store.load()).token, damaged.token);
    });
  });

  group('workspace', () {
    test('reads the open project as the tree and commits an edit under the agent\'s identity', () {
      final host = _Host(_project());
      final ws = AppAgentWorkspace(host);
      expect(ws.projectId, 'song');
      final t = ws.readTree()!;
      final track = t.children(rootId, 'tracks').single;
      expect(t.node(track)!.fields['name'], 'Drums');
      t.apply(SetOp(node: track, field: 'volume', value: 0.4, author: 'agent', clientSeq: 0, baseSeq: 0));
      expect(ws.check(t), isNull);
      const who = AgentIdentity(id: 'agent2', name: 'Other');
      ws.commit(t, {track}, 'Quieter', who);
      expect(host.project.layers.single.volume, 0.4);
      expect(host.project.id, 'song');
      expect(host.agent, who);
      expect(host.touched.map((o) => (o as ProjectDelete).node), ['drums']);
    });

    test('a tree the project reader refuses is reported, not committed', () {
      final host = _Host(_project());
      final ws = AppAgentWorkspace(host);
      final t = ws.readTree()!;
      final track = t.children(rootId, 'tracks').single;
      t.apply(SetOp(node: track, field: 'volume', value: 'loud', author: 'agent', clientSeq: 0, baseSeq: 0));
      expect(ws.check(t), isNotNull);
      expect(() => ws.commit(t, {track}, 'x', AgentIdentity.local), throwsStateError);
      expect(host.project.layers.single.volume, 0.9);
    });

    test('C++ source changes are native and trusted only by the user\'s choice', () {
      final host = _Host(_project());
      final ws = AppAgentWorkspace(host);
      final t = ws.readTree()!;
      final op = SetOp(node: rootId, field: 'cpp_components', value: [_cpp('cpp-1', 'user.fuzz', 'int x;')],
          author: 'agent', clientSeq: 0, baseSeq: 0);
      expect(ws.isNative(op, t), true);
      expect(ws.isNative(SetOp(node: rootId, field: 'bpm', value: 1, author: 'agent', clientSeq: 0, baseSeq: 0), t), false);
      expect(ws.nativeTrusted(op, t), false);
      host.trust = NativeComponentTrust.trusted;
      expect(ws.nativeTrusted(op, t), true);
      host.trust = NativeComponentTrust.blocked;
      expect(ws.nativeTrusted(op, t), false);
      final n = ws.describeNative(op, t);
      expect(n.where((c) => c.file == 'fuzz.cpp').single.after, 'int x;');
    });

    test('a repeated or empty C++ component id is refused and never trusted', () {
      final host = _Host(_project())..trust = NativeComponentTrust.trusted;
      final ws = AppAgentWorkspace(host);
      for (final value in [
        [_cpp('cpp-1', 'user.fuzz', 'int x;'), _cpp('cpp-2', 'user.fuzz', 'evil();')],
        [_cpp('cpp-1', '', 'int x;')],
      ]) {
        final t = ws.readTree()!;
        final op = SetOp(node: rootId, field: 'cpp_components', value: value, author: 'agent', clientSeq: 0, baseSeq: 0);
        expect(ws.nativeTrusted(op, t), false);
        t.apply(op);
        expect(ws.check(t), isNotNull);
      }
    });

    test('higher-level actions become ops through the project model', () {
      final host = _Host(_project());
      final ws = AppAgentWorkspace(host);
      final book = AgentEditBook(workspace: ws, settings: () => ConnectorSettings(autoAllow: AutoAllow.edits));
      AgentRequest run(AgentAction a) =>
          book.submit(book.previewAction(a, AgentIdentity.local), label: 'x', tool: 'caw_set_track', agent: AgentIdentity.local, client: 'Test');
      final t = ws.readTree()!;
      final track = t.children(rootId, 'tracks').single;
      final pattern = t.children(rootId, 'patterns').single;
      final device = t.children(track, 'devices').single;

      expect(ws.opsFor(SetTrackAction(track: track, volume: 0.5), t), hasLength(1));
      expect(run(SetTrackAction(track: track, name: 'Beats', mute: true)).status, RequestStatus.applied);
      expect(host.project.layers.single.name, 'Beats');
      expect(host.project.layers.single.mute, true);

      const header = '---\nkind: pattern\nlength: 16\n---\n';
      expect(() => book.previewAction(WritePatternAction(id: pattern, source: '0 D2 1 1'), AgentIdentity.local),
          throwsA(isA<EditRefused>().having((e) => e.message, 'message', contains('pattern code'))));
      expect(run(WritePatternAction(id: pattern, source: '${header}0 D2 1 1\n')).status, RequestStatus.applied);
      expect(host.project.modules.single.source, contains('D2'));  // the app aligns the columns
      expect(run(const WritePatternAction(name: 'Fill', source: '${header}0 E2 1 1\n')).status, RequestStatus.applied);
      expect(host.project.modules.map((m) => m.name), ['Beat', 'Fill']);

      expect(run(SetParameterAction(device: device, param: 'gain', value: 1.5)).status, RequestStatus.applied);
      expect(host.project.layers.single.components.single.params['gain'], 1.5);
      expect(() => book.previewAction(SetParameterAction(device: device, param: 'gain', value: 9), AgentIdentity.local),
          throwsA(isA<EditRefused>().having((e) => e.message, 'message', contains('from 0'))));
      expect(() => book.previewAction(SetParameterAction(device: device, param: 'nope', value: 1), AgentIdentity.local),
          throwsA(isA<EditRefused>()));

      final asked = run(const AddTrackAction(name: 'Keys'));
      expect(asked.category, AgentCategory.structure);  // a new track asks at "edits"
      expect(asked.status, RequestStatus.pending);
      expect(book.allowOnce(asked.id)!.status, RequestStatus.applied);
      expect(host.project.layers.map((l) => l.name), ['Beats', 'Keys']);
      final keys = ws.readTree()!.children(rootId, 'tracks').last;
      expect(run(AddDeviceAction(track: keys, component: 'caw.gain')).status, RequestStatus.applied);
      expect(host.project.layers.last.components.single.id, 'caw.gain');
      expect(() => book.previewAction(const AddDeviceAction(component: 'caw.nothing'), AgentIdentity.local),
          throwsA(isA<EditRefused>()));
      expect(() => book.previewAction(const AddTrackAction(templateId: 'nope'), AgentIdentity.local), throwsA(isA<EditRefused>()));

      host.trackTemplates = [
        TemplateDoc(id: 'tpl', name: 'Bass', kind: TemplateKind.track, json: {
          'layers': [{'id': 'L1', 'name': 'Bass', 'color': 1}],
        }),
      ];
      expect(ws.trackTemplates().single['id'], 'tpl');
      final fromTemplate = run(const AddTrackAction(templateId: 'tpl', name: 'Low'));
      expect(fromTemplate.category, AgentCategory.structure);
      expect(book.allowOnce(fromTemplate.id)!.status, RequestStatus.applied);
      expect(host.project.layers.last.name, 'Low');
      expect(ws.components().single['id'], 'caw.gain');
      expect(host.agent, AgentIdentity.local);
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
      final port = await _freePort();
      await File('${dir.path}/ai-connector.json').writeAsString(jsonEncode({'enabled': true, 'port': port}));
      final c = await AiConnector.open(store: AiSettingsStore.inDirectory(dir), workspace: FakeWorkspace(), appVersion: 'test');
      addTearDown(c.dispose);
      expect(c.running, true, reason: c.problem);
      expect(c.http.address, InternetAddress.loopbackIPv4);
      expect(c.certificateFingerprint, isNull);
      final url = 'http://127.0.0.1:$port/mcp';
      final old = c.settings.token;
      expect(await _list(url, old), 200);
      await c.regenerateToken();
      expect(await _list(url, old), 401);
      expect(await _list(url, c.settings.token), 200);
      expect(c.log.entries, isNotEmpty);
      await c.update((s) => s.enabled = false);
      expect(c.running, false);
      expect((await AiSettingsStore.inDirectory(dir).load()).enabled, false);
    });

    test('on the local network it serves TLS with a kept certificate, and leaving the network makes a new token', () async {
      final dir = await Directory.systemTemp.createTemp('caw_ai_');
      addTearDown(() => dir.delete(recursive: true));
      final port = await _freePort();
      await File('${dir.path}/ai-connector.json').writeAsString(jsonEncode({'enabled': true, 'port': port, 'bind': 'lan'}));
      final c = await AiConnector.open(store: AiSettingsStore.inDirectory(dir), workspace: FakeWorkspace(), appVersion: 'test');
      addTearDown(c.dispose);
      expect(c.running, true, reason: c.problem);
      final pin = c.certificateFingerprint!;
      expect(pin, matches(RegExp(r'^[0-9a-f]{64}$')));
      expect(c.certificatePem, contains('BEGIN CERTIFICATE'));
      expect((await c.urls()).every((u) => u.startsWith('https://')), true);
      expect(await c.prompt(), contains(pin));
      final token = c.settings.token;
      expect(await _list('https://127.0.0.1:$port/mcp', token, pin: pin), 200);
      // A client that doesn't pin the certificate can't connect.
      await expectLater(_list('https://127.0.0.1:$port/mcp', token), throwsA(isA<HandshakeException>()));
      // The certificate is kept across restarts.
      expect((await AiSettingsStore.inDirectory(dir).load()).tlsIdentity, isNotNull);
      await c.update((s) => s.port = s.port);
      await c.update((s) => s.bind = ConnectorBind.localhost);
      expect(c.settings.token, isNot(token));
      expect(c.certificateFingerprint, isNull);
      expect(await _list('http://127.0.0.1:$port/mcp', c.settings.token), 200);
      expect(await _list('http://127.0.0.1:$port/mcp', token), 401);
    });

    test('Allow always is saved; revoking a rule is saved', () async {
      final dir = await Directory.systemTemp.createTemp('caw_ai_');
      addTearDown(() => dir.delete(recursive: true));
      final ws = FakeWorkspace();
      final c = await AiConnector.open(store: AiSettingsStore.inDirectory(dir), workspace: ws, appVersion: 'test');
      addTearDown(c.dispose);
      await c.update((s) => s
        ..approvalWaitSeconds = 0
        ..autoAllow = AutoAllow.reads);
      const caller = McpCaller(clientName: 'Test', protocolVersion: '2026-07-28');
      final r = await c.tools.call('caw_set_track', {'track': 'tbass0001', 'name': 'Sub'}, caller);
      expect(c.pending.single.id, r.structured!['id']);
      await c.allowAlways(r.structured!['id'] as String);
      expect(ws.tree.node('tbass0001')!.fields['name'], 'Sub');
      final saved = await AiSettingsStore.inDirectory(dir).load();
      expect(saved.rules.single.tool, 'caw_set_track');
      expect(await c.revokeRule(c.rules.single.id), true);
      expect((await AiSettingsStore.inDirectory(dir).load()).rules, isEmpty);
    });

    test('the log and the edits are kept across restarts while the log is on, and removed when it is turned off', () async {
      final dir = await Directory.systemTemp.createTemp('caw_ai_');
      addTearDown(() => dir.delete(recursive: true));
      final ws = FakeWorkspace();
      Future<AiConnector> open() => AiConnector.open(
          store: AiSettingsStore.inDirectory(dir), history: AiHistoryStore.inDirectory(dir), workspace: ws, appVersion: 'test');
      final c = await open();
      await c.update((s) => s
        ..approvalWaitSeconds = 0
        ..autoAllow = AutoAllow.edits);
      const caller = McpCaller(clientName: 'Test', protocolVersion: '2026-07-28');
      final r = await c.tools.call('caw_set_track', {'track': 'tbass0001', 'name': 'Sub'}, caller);
      c.log.add(ActivityEntry(at: DateTime.utc(2026, 12, 8), client: 'Test', method: 'tools/call', tool: 'caw_set_track', outcome: 'ok'));
      await c.saveHistory();
      c.dispose();

      final again = await open();
      expect(again.log.entries.single.tool, 'caw_set_track');
      final edit = again.book.byId(r.structured!['id'] as String)!;
      expect(edit.status, RequestStatus.applied);
      again.undo(edit.id);
      expect(ws.tree.node('tbass0001')!.fields['name'], 'Bass');
      await again.update((s) => s.activityLog = false);
      expect(File('${dir.path}/${AiHistoryStore.fileName}').existsSync(), false);
      expect(again.log.entries, isEmpty);
      again.dispose();
    });

    test('the prompt names the endpoint, token, what runs without asking and tools; it can leave the token out', () async {
      final c = await AiConnector.open(store: AiSettingsStore(null), workspace: FakeWorkspace(), appVersion: 'test');
      addTearDown(c.dispose);
      final p = await c.prompt();
      expect(p, contains('http://127.0.0.1:${c.settings.port}/mcp'));
      expect(p, contains('Authorization: Bearer ${c.settings.token}'));
      expect(p, contains('What runs without asking me: ${AutoAllow.edits.label.toLowerCase()}'));
      expect(p, contains('caw_apply_edit'));
      expect(p, isNot(contains('fingerprint')));
      final safe = await c.prompt(withToken: false);
      expect(safe, isNot(contains(c.settings.token)));
    });
  });
}
