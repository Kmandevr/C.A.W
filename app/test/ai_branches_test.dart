// caw_branch through the connector's tools on the real app state: create, status, switch, merge (asks as a delete
// at the default level), discard, and arguments refused.
import 'dart:io';

import 'package:caw/model/ai/ai_branches.dart';
import 'package:caw/model/ai/ai_workspace.dart';
import 'package:caw/model/app_state.dart';
import 'package:caw/model/project.dart';
import 'package:caw/model/settings.dart';
import 'package:caw/model/storage.dart';
import 'package:caw_collab/mcp.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const caller = McpCaller(clientName: 'Test', protocolVersion: '2026-07-28');
  late Directory root;
  late AppState s;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('caw-ai-branches-');
    final storage = ProjectStorage(root);
    await storage.save(ProjectDoc(id: 'p', name: 'Song', bpm: 120, layers: [LayerDoc(id: 'a', name: 'Drums', color: 0)]));
    await storage.setLastOpened('p');
    s = AppState(settings: Settings()..autosaveMs = 30000);
    await s.openStorage(storage);
  });
  tearDown(() async {
    s.dispose();
    if (await root.exists()) await root.delete(recursive: true);
  });

  CawAgentTools toolsAt(AutoAllow level) {
    final settings = ConnectorSettings(approvalWaitSeconds: 0)..autoAllow = level;
    final ws = AppAgentWorkspace(AppStateAgentHost(s));
    return CawAgentTools(workspace: ws, book: AgentEditBook(workspace: ws, settings: () => settings),
        settings: () => settings, branches: AppAgentBranches(s));
  }

  test('create, status, switch, merge and discard', () async {
    final tools = toolsAt(AutoAllow.editsAndDeletes);
    var r = await tools.call('caw_branch', {'action': 'create', 'name': 'darker'}, caller);
    expect(r.isError, isFalse, reason: r.text);
    expect(r.structured!['current'], 'darker');
    expect(r.structured!['next'], contains('merge into main'));
    s.editProject((p) => p.bpm = 90);
    r = await tools.call('caw_branch', {'action': 'status'}, caller);
    expect(r.structured!['current'], 'darker');
    r = await tools.call('caw_branch', {'action': 'switch', 'name': 'main'}, caller);
    expect((r.isError, s.project.bpm), (false, 120));
    r = await tools.call('caw_branch', {'action': 'merge', 'name': 'darker'}, caller);
    expect(r.isError, isFalse, reason: r.text);
    expect((r.structured!['merge'] as Map)['how'], 'replace');
    expect(s.project.bpm, 90);
    r = await tools.call('caw_branch', {'action': 'discard', 'name': 'darker'}, caller);
    expect([for (final b in r.structured!['branches'] as List) (b as Map)['name']], ['main']);
    r = await tools.call('caw_branch', {'action': 'discard', 'name': 'main'}, caller);
    expect(r.isError, isTrue);
  });

  test('at the default level a create runs and a merge waits for the user', () async {
    final tools = toolsAt(AutoAllow.edits);
    expect((await tools.call('caw_branch', {'action': 'create', 'name': 'x'}, caller)).isError, isFalse);
    s.editProject((p) => p.bpm = 99);
    final r = await tools.call('caw_branch', {'action': 'merge', 'name': 'x'}, caller);
    expect(r.isError, isTrue);
    expect(r.structured!['status'], isNot('applied'));
    expect(s.currentBranch, 'x', reason: 'nothing merged');
  });

  test('arguments are checked', () async {
    final tools = toolsAt(AutoAllow.everything);
    expect(() => tools.call('caw_branch', {'action': 'fork'}, caller), throwsArgumentError);
    expect(() => tools.call('caw_branch', {'action': 'create'}, caller), throwsArgumentError);
    final r = await tools.call('caw_branch', {'action': 'create', 'name': '../evil'}, caller);
    expect(r.isError, isTrue);
  });
}
