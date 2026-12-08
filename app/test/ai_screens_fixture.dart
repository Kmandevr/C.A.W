// What the AI screens' tests share: a connector over the fake workspace with a fixed clock, keeping nothing on disk,
// and requests made the way an AI client makes them (through the connector's tools).
import 'dart:async';

import 'package:caw/model/ai/ai_connector.dart';
import 'package:caw/model/ai/ai_settings_store.dart';
import 'package:caw/model/ai/ai_tunnel.dart';
import 'package:caw/platform/tunnel_binary.dart';
import 'package:caw_collab/mcp.dart';
import 'package:flutter_test/flutter_test.dart';

import 'mcp_fake_workspace.dart';

/// The fixed time every request and log entry carries (local, so the shown time is the same on every machine).
final aiTestNow = DateTime(2026, 12, 8, 10, 30);

const aiTestCaller = McpCaller(clientName: 'Claude', protocolVersion: '2026-07-28');

/// A connector that answers "pending" at once and keeps nothing on disk.
Future<AiConnector> openTestConnector(WidgetTester tester, FakeWorkspace ws, {AiTunnel? tunnel}) async {
  final c = (await tester.runAsync(() async {
    final c = await AiConnector.open(
      store: AiSettingsStore(null),
      workspace: ws,
      appVersion: 'test',
      clock: () => aiTestNow,
      tunnel: tunnel,
    );
    // Edits land at once by default; these screens test the prompts, so start from reads only.
    await c.update((s) => s
      ..approvalWaitSeconds = 0
      ..autoAllow = AutoAllow.reads);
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
  {'op': 'set', 'node': 'tdrums001', 'field': 'volume', 'value': 0.5},
];

const deleteOps = [
  {'op': 'delete', 'node': 'cclip0001'},
];

const nativeOps = [
  {
    'op': 'set',
    'node': 'root',
    'field': 'cpp_components',
    'value': [
      {
        'files': {'main.cpp': '#include "caw.h"\nfloat gain = 0.5f;\nvoid process(float* x) { *x *= gain; }'},
      },
    ],
  },
];

/// A cloudflared stand-in for the AI screens' tests: it says what the real one says when told to.
class FakeTunnelProcess implements TunnelProcess {
  final _lines = StreamController<String>.broadcast(sync: true);
  final _exit = Completer<int>();

  /// The Quick Tunnel box and the registered connection, in cloudflared 2026.12.0's format.
  void ready() => [
    '2026-12-08T18:20:03Z INF +--------------------------------------------------------------------------------------------+',
    '2026-12-08T18:20:03Z INF |  Your quick Tunnel has been created! Visit it at (it may take some time to be reachable):  |',
    '2026-12-08T18:20:03Z INF |  $fakeTunnelUrl                                      |',
    '2026-12-08T18:20:03Z INF +--------------------------------------------------------------------------------------------+',
    '2026-12-08T18:20:04Z INF Registered tunnel connection connIndex=0 event=0 ip=198.41.200.113 location=ams08 protocol=quic',
  ].forEach(_lines.add);

  /// Ends with cloudflared's last error.
  void fail() {
    _lines.add('2026-12-08T18:20:02Z ERR failed to request quick Tunnel: no network');
    exit(1);
  }

  void exit(int code) {
    if (!_exit.isCompleted) _exit.complete(code);
  }

  @override
  Stream<String> get lines => _lines.stream;

  @override
  Future<int> get exitCode => _exit.future;

  @override
  void kill({bool force = false}) => exit(force ? -9 : -15);
}

const fakeTunnelUrl = 'https://seasonal-deck-organisms-sf.trycloudflare.com';

class _FakeBinary implements TunnelBinary {
  @override
  Future<String?> path() async => '/x/cloudflared';
}

/// A tunnel whose processes are [FakeTunnelProcess]es, kept in [made].
AiTunnel fakeTunnel(List<FakeTunnelProcess> made) => AiTunnel(
  home: null,
  binary: _FakeBinary(),
  spawn: (exe, args, env) async {
    final p = FakeTunnelProcess();
    made.add(p);
    return p;
  },
);
