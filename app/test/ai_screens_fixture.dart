// What the AI screens' tests share: a connector over the fake workspace with a fixed clock, keeping nothing on disk,
// and requests made the way an AI client makes them (through the connector's tools).
import 'package:caw/model/ai/ai_connector.dart';
import 'package:caw/model/ai/ai_settings_store.dart';
import 'package:caw_collab/mcp.dart';
import 'package:flutter_test/flutter_test.dart';

import 'mcp_fake_workspace.dart';

/// The fixed time every request and log entry carries (local, so the shown time is the same on every machine).
final aiTestNow = DateTime(2026, 12, 8, 10, 30);

const aiTestCaller = McpCaller(clientName: 'Claude', protocolVersion: '2026-07-28');

/// A connector that answers "pending" at once and keeps nothing on disk.
Future<AiConnector> openTestConnector(WidgetTester tester, FakeWorkspace ws) async {
  final c = (await tester.runAsync(() async {
    final c = await AiConnector.open(
        store: AiSettingsStore(null), workspace: ws, appVersion: 'test', clock: () => aiTestNow);
    await c.update((s) => s.approvalWaitSeconds = 0);
    return c;
  }))!;
  addTearDown(c.dispose);
  return c;
}

/// An AI client's call of [tool] with [args]; returns the request's id.
Future<String> aiCall(WidgetTester tester, AiConnector c, String tool, Map<String, Object?> args) async {
  final r = (await tester.runAsync(() => c.tools.call(tool, args, aiTestCaller)))!;
  return r.structured!['id'] as String;
}

const volumeOps = [
  {'op': 'set', 'node': 'tdrums001', 'field': 'volume', 'value': 0.5}
];

const deleteOps = [
  {'op': 'delete', 'node': 'cclip0001'}
];

const nativeOps = [
  {
    'op': 'set', 'node': 'root', 'field': 'cpp_components',
    'value': [
      {'files': {'main.cpp': '#include "caw.h"\nfloat gain = 0.5f;\nvoid process(float* x) { *x *= gain; }'}}
    ]
  }
];
