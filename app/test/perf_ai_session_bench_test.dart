// Benchmarks a scripted AI session against a 16-track project, through the MCP HTTP server on loopback into the
// running app's state: caw_context, 30 edits in quick succession, then the big reads. A 1 ms probe timer on the UI isolate measures
// each stretch it is blocked (a frame due then is late by that much); prints BENCH lines and guards the worst and the
// 90th percentile with generous ceilings.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:caw/model/ai/ai_actions.dart';
import 'package:caw/model/ai/ai_workspace.dart';
import 'package:caw/model/app_state.dart';
import 'package:caw/model/settings.dart';
import 'package:caw/ui/arranger_screen.dart';
import 'package:flutter/material.dart';
import 'package:caw_collab/mcp.dart';
import 'package:flutter_test/flutter_test.dart';

import 'perf_fixture.dart';
import 'perf_util.dart';

/// The stretches the isolate was blocked while [body] ran: a periodic 1 ms timer's gaps, less the 1 ms it waits.
Future<List<double>> _blocks(Future<void> Function() body) async {
  final gaps = <double>[];
  final watch = Stopwatch()..start();
  var last = 0;
  final probe = Timer.periodic(const Duration(milliseconds: 1), (_) {
    final now = watch.elapsedMicroseconds;
    gaps.add((now - last - 1000).clamp(0, 1 << 30) / 1000);
    last = now;
  });
  await body();
  // The debounced engine sync, history and save land after the burst: they count too.
  await Future<void>.delayed(const Duration(milliseconds: 600));
  probe.cancel();
  return gaps..sort();
}

const _v = '2026-07-28';
const _meta = {
  'io.modelcontextprotocol/protocolVersion': _v,
  'io.modelcontextprotocol/clientInfo': {'name': 'Bench', 'version': '1'},
  'io.modelcontextprotocol/clientCapabilities': <String, Object?>{},
};

double _pct(List<double> sorted, double p) => sorted.isEmpty ? 0 : sorted[((sorted.length - 1) * p).round()];

void main() {
  test('an AI session on 16 tracks: context, 30 edits, reads', () async {
    // The widget binding fakes every HttpClient (status 400): this one talks to a real server on loopback.
    final mocked = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = mocked);
    final s = AppState();
    s.project = bigProject(s);
    s.starting = false;
    addTearDown(s.dispose);
    final host = AppStateAgentHost(s);
    final ws = AppAgentWorkspace(host);
    final settings = ConnectorSettings(enabled: true, autoAllow: AutoAllow.allButNative, approvalWaitSeconds: 0,
        requestsPerMinute: 10000, activityLog: true);
    final book = AgentEditBook(workspace: ws, settings: () => settings);
    final tools = CawAgentTools(workspace: ws, book: book, settings: () => settings);
    final core = McpServer(tools: tools, serverName: 'C.A.W', serverVersion: 'bench', instructions: '');
    // Through the real HTTP server on loopback, as a client's requests come.
    final http = McpHttpServer(core: core, settings: () => settings);
    final port = await http.start();
    final client = HttpClient();
    addTearDown(() async {
      client.close(force: true);
      await http.stop();
    });
    var id = 0;
    var bytes = 0;
    final slowest = <String, double>{};
    Future<void> call(String name, [Map<String, Object?> args = const {}]) async {
      final sw = Stopwatch()..start();
      final req = await client.postUrl(Uri.parse('http://127.0.0.1:$port/mcp'));
      req.headers
        ..set('Authorization', 'Bearer ${settings.token}')
        ..set('Accept', 'application/json')
        ..set('MCP-Protocol-Version', _v)
        ..set('Mcp-Method', 'tools/call')
        ..set('Mcp-Name', name)
        ..contentType = ContentType.json;
      req.add(utf8.encode(jsonEncode({'jsonrpc': '2.0', 'id': ++id, 'method': 'tools/call',
        'params': {'name': name, 'arguments': args, '_meta': _meta}})));
      final res = await req.close();
      final text = await utf8.decodeStream(res);  // the client's side: read, not parsed (it is another process)
      bytes += text.length;
      final ms = sw.elapsedMicroseconds / 1000;
      if (ms > (slowest[name] ?? 0)) slowest[name] = ms;
      expect(res.statusCode, 200, reason: '$name: ${text.length > 300 ? text.substring(0, 300) : text}');
      expect(text.contains('"isError":false'), true, reason: '$name: ${text.length > 300 ? text.substring(0, 300) : text}');
    }
    final tree = ws.readTree()!;
    final tracks = [for (var t = 8; t < 16; t++) nodeOfProjectId(tree, 'track', 'pl$t')!];
    final patterns = [for (var t = 8; t < 16; t++) nodeOfProjectId(tree, 'pattern', 'pm$t')!];
    // Warm up the JIT on every path once (the app runs compiled ahead of time), and let the edits settle.
    await call('caw_context');
    await call('caw_set_track', {'track': tracks[0], 'pan': 0.95});
    await call('caw_edit_notes', {'action': 'add', 'pattern': patterns[0], 'notes': [{'pitch': 30, 'start_beats': 0.0625}]});
    await call('caw_read_notes', {'id': patterns[0]});
    await call('caw_harmony');
    await call('caw_read_code');
    await call('caw_list_components');
    await Future<void>.delayed(const Duration(milliseconds: 600));
    final gaps = await _blocks(() async {
      await call('caw_context');
      // The client sends its edits back to back, without waiting for the app to settle in between.
      for (var i = 0; i < 30; i++) {
        if (i.isEven) {
          await call('caw_set_track', {'track': tracks[i % 8], 'pan': -0.9 + i % 40 / 40});
        } else {
          await call('caw_edit_notes', {'action': 'add', 'pattern': patterns[i % 8],
            'notes': [{'pitch': 48 + i % 12, 'start_beats': 0.125 + i / 8}]});
        }
      }
      for (final p in patterns) {
        await call('caw_read_notes', {'id': p});
      }
      await call('caw_read_code');
      await call('caw_harmony');
      await call('caw_list_components');
      await call('caw_context');
    });
    final worst = gaps.isEmpty ? 0.0 : gaps.last;
    final p90 = _pct(gaps.where((g) => g > 0.5).toList(), 0.9);
    final busy = gaps.fold<double>(0, (a, g) => a + g);
    // ignore: avoid_print
    print('BENCH ai session: worst block ${worst.toStringAsFixed(1)} ms, p90 block ${p90.toStringAsFixed(1)} ms '
        '(${gaps.where((g) => g > 0.5).length} blocks over 0.5 ms, ${busy.toStringAsFixed(0)} ms blocked), '
        '${(bytes / 1024).round()} KB answered, ${book.all.where((r) => r.status == RequestStatus.applied).length} edits applied');
    // ignore: avoid_print
    print('BENCH ai session slowest calls (ms, async waits included): '
        '${(slowest.entries.toList()..sort((a, b) => b.value.compareTo(a.value))).map((e) => '${e.key} ${e.value.toStringAsFixed(1)}').join(', ')}');
    // Generous ceilings (a slow CI runner, debug mode): they catch a return of the per-edit whole-project work.
    expect(worst, lessThan(400));
    expect(p90, lessThan(120));
    expect(s.project.layers.length, greaterThanOrEqualTo(16));
  });

  testWidgets('the arranger while an AI edits 16 tracks: 30 edits, one a frame', (tester) async {
    tester.view.physicalSize = const Size(412, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final s = AppState(settings: Settings());
    s.project = bigProject(s);
    s.ready = true;
    s.starting = false;
    final host = AppStateAgentHost(s);
    final ws = AppAgentWorkspace(host);
    final settings = ConnectorSettings(enabled: true, autoAllow: AutoAllow.allButNative, approvalWaitSeconds: 0,
        requestsPerMinute: 10000);
    final book = AgentEditBook(workspace: ws, settings: () => settings);
    final tools = CawAgentTools(workspace: ws, book: book, settings: () => settings);
    const caller = McpCaller(clientName: 'Bench', protocolVersion: _v);
    await tester.pumpWidget(MaterialApp(home: Scaffold(
        body: ListenableBuilder(listenable: s, builder: (_, _) => ArrangerScreen(state: s)))));
    await tester.pump(const Duration(seconds: 1));
    final tree = ws.readTree()!;
    final tracks = [for (var t = 8; t < 16; t++) nodeOfProjectId(tree, 'track', 'pl$t')!];
    var edit = 0;
    Future<void> next() async {
      final i = edit++;
      final r = await tools.call('caw_set_track', {'track': tracks[i % 8], 'pan': -0.9 + i % 40 / 40}, caller);
      expect(r.isError, false, reason: r.text);
    }
    await next();  // warm up
    await tester.pump(const Duration(seconds: 1));
    // Three bursts, the quietest counted: a shared CI runner's other jobs can stall any frame, while per-edit
    // rebuilds (the bug this guards) made half of every burst's frames slow. Notifications and builds count in
    // every burst, so those limits hold for the worst one.
    var notified = 0;
    void heard() => notified++;
    final bursts = <({int notified, FrameCount frames, List<double> frameMs})>[];
    for (var burst = 0; burst < 3; burst++) {
      notified = 0;
      s.addListener(heard);
      // Each frame's time on the UI isolate: the edit that arrived during it plus the frame's build, layout and paint.
      final frameMs = <double>[];
      final watch = Stopwatch();
      final frames = await countFrames(tester, 60, onFrame: (i) async {
        if (i > 0) frameMs.add(watch.elapsedMicroseconds / 1000);
        watch
          ..reset()
          ..start();
        if (i < 30) await next();
      });
      frameMs.add(watch.elapsedMicroseconds / 1000);
      s.removeListener(heard);
      await tester.pump(const Duration(seconds: 1));
      bursts.add((notified: notified, frames: frames, frameMs: frameMs));
    }
    // A 60 Hz frame has 16.7 ms; debug-mode JIT in a test runs several times slower than a release build, so a
    // frame counts as janky here past 3 frames' time.
    const jankMs = 50.0;
    int jankyIn(List<double> ms) => ms.where((t) => t > jankMs).length;
    final quietest = bursts.reduce((a, b) => jankyIn(a.frameMs) <= jankyIn(b.frameMs) ? a : b);
    final janky = jankyIn(quietest.frameMs);
    final sorted = [...quietest.frameMs]..sort();
    // ignore: avoid_print
    print('BENCH ai edits under the arranger: ${quietest.frames}; ${quietest.notified}x the screens told; UI isolate '
        'a frame: median ${_pct(sorted, 0.5).toStringAsFixed(1)} ms, worst ${sorted.last.toStringAsFixed(1)} ms, '
        '$janky of ${sorted.length} over ${jankMs.round()} ms (quietest of ${bursts.map((b) => jankyIn(b.frameMs)).join(', ')})');
    final lastPl8 = (edit - 1) ~/ 8 * 8;  // the last edit that panned pl8 (edits go round tracks pl8..pl15)
    expect(s.project.layers.firstWhere((l) => l.id == 'pl8').pan, closeTo(-0.9 + lastPl8 % 40 / 40, 1e-9));
    for (final b in bursts) {
      // The burst reaches the screens once per [AppStateSong.burstWindow], not once per edit (30 whole-screen
      // rebuilds, 99k widget builds, before): 30 edits a frame apart (8.3 ms) span about 250 ms, so 3 or 4 times.
      expect(b.notified, lessThanOrEqualTo(5));
      expect(b.frames.builds, lessThan(20000));
    }
    // Per-edit rebuilds made every frame of the burst janky (30 of 60); coalesced, only the frames that rebuild are.
    expect(janky, lessThanOrEqualTo(8));
    s.dispose();
  });
}
