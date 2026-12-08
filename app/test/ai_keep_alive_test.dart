// The AI link keeps the app alive: the hosting foreground service shows while the public link starts or is up, and
// goes when it stops or fails, so switching to the AI app to paste the link doesn't pause cloudflared.
import 'dart:async';

import 'package:caw/model/ai/ai_app.dart';
import 'package:caw/platform/session_host_service.dart';
import 'package:flutter_test/flutter_test.dart';

import 'ai_screens_fixture.dart';
import 'mcp_fake_workspace.dart';

class _Service implements SessionHostService {
  final calls = <String>[];
  @override
  Future<bool> show({required String name, required int members}) async {
    calls.add('show $name');
    return true;
  }

  @override
  Future<void> hide() async => calls.add('hide');
  @override
  Stream<void> get stopRequests => const Stream.empty();
}

void main() {
  testWidgets('the service shows while the link starts and is up, and hides when it stops or fails', (tester) async {
    final made = <FakeTunnelProcess>[];
    final c = await openTestConnector(tester, FakeWorkspace(), tunnel: fakeTunnel(made));
    final s = _Service();
    AiApp.keepAliveWhileLinked(c, s);
    expect(s.calls, isEmpty, reason: 'off: nothing to keep alive');
    await tester.runAsync(() => c.tunnel.start(47700));
    expect(s.calls, ['show AI helper link']);
    made.single.ready();
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    expect(s.calls, ['show AI helper link'], reason: 'one notification from starting to ready');
    await tester.runAsync(() => c.tunnel.stop());
    expect(s.calls, ['show AI helper link', 'hide']);
    await tester.runAsync(() => c.tunnel.start(47700));
    made.last.fail();
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
    expect(s.calls, ['show AI helper link', 'hide', 'show AI helper link', 'hide']);
  });
}
