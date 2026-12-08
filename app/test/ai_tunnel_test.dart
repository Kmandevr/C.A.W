// The AI connector's public tunnel (lib/model/ai/ai_tunnel.dart) with a fake cloudflared: the address is read only
// from the Quick Tunnel box in cloudflared's log, ready waits for a registered edge connection, failures (no binary,
// spawn error, early exit, timeout, exit after ready) and stop are reported, the command line keeps the token out and
// metrics on loopback; the connector starts and stops it with the setting, makes a new token and link secret each
// time, refuses it on the local network, its Host check takes the Host cloudflared sends, and it gives each AI client
// (claude.ai, ChatGPT through the secret link) its setup.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:caw/model/ai/ai_connector.dart';
import 'package:caw/model/ai/ai_settings_store.dart';
import 'package:caw/model/ai/ai_tunnel.dart';
import 'package:caw/platform/tunnel_binary.dart';
import 'package:caw_collab/mcp.dart';
import 'package:flutter_test/flutter_test.dart';

import 'mcp_fake_workspace.dart';

// cloudflared 2026.12.0's console log for a Quick Tunnel, in its own format: zerolog's ConsoleWriter without colour
// (RFC 3339 time, level, message, fields), the URL box from cliutil.LogTable/asciiBox around quickTunnelStartupLines,
// and connection.Observer.logConnected's "Registered tunnel connection" with its fields.
const _startup = [
  '2026-12-08T18:20:01Z INF Thank you for trying Cloudflare Tunnel. Doing so, without a Cloudflare account, is a quick way to experiment and try it out. However, be aware that these account-less Tunnels have no uptime guarantee, are subject to the Cloudflare Online Services Terms of Use (https://www.cloudflare.com/website-terms/), and Cloudflare reserves the right to investigate your use of Tunnels for violations of such terms. If you intend to use Tunnels in production you should use a pre-created named tunnel by following: https://developers.cloudflare.com/cloudflare-one/connections/connect-networks',
  '2026-12-08T18:20:01Z INF Requesting new quick Tunnel on trycloudflare.com...',
  '2026-12-08T18:20:03Z INF +--------------------------------------------------------------------------------------------+',
  '2026-12-08T18:20:03Z INF |  Your quick Tunnel has been created! Visit it at (it may take some time to be reachable):  |',
  '2026-12-08T18:20:03Z INF |  https://seasonal-deck-organisms-sf.trycloudflare.com                                      |',
  '2026-12-08T18:20:03Z INF +--------------------------------------------------------------------------------------------+',
  '2026-12-08T18:20:03Z INF Cannot determine default configuration path. No file [config.yml config.yaml] in [~/.cloudflared ~/.cloudflare-warp ~/cloudflare-warp /etc/cloudflared /usr/local/etc/cloudflared]',
  '2026-12-08T18:20:03Z INF Version 2026.12.0 (Checksum 0000)',
  '2026-12-08T18:20:03Z INF Starting metrics server on 127.0.0.1:41337/metrics',
];
const _registered =
    '2026-12-08T18:20:04Z INF Registered tunnel connection connIndex=0 connection=6f0c1e48-1b7a-4f55-9d2e-3a1b2c3d4e5f event=0 ip=198.41.200.113 location=ams08 protocol=quic';
const _url = 'https://seasonal-deck-organisms-sf.trycloudflare.com';

class _FakeProcess implements TunnelProcess {
  final _lines = StreamController<String>.broadcast(sync: true);
  final _exit = Completer<int>();
  final kills = <bool>[];

  /// Whether the fake exits when asked to stop politely.
  bool exitsOnTerm = true;

  void say(Iterable<String> lines) => lines.forEach(_lines.add);
  void exit(int code) {
    if (!_exit.isCompleted) _exit.complete(code);
  }

  @override
  Stream<String> get lines => _lines.stream;

  @override
  Future<int> get exitCode => _exit.future;

  @override
  void kill({bool force = false}) {
    kills.add(force);
    if (force || exitsOnTerm) exit(force ? -9 : -15);
  }
}

class _Binary implements TunnelBinary {
  _Binary(this.p);
  final String? p;
  @override
  Future<String?> path() async => p;
}

class _Spawns {
  final calls = <(String, List<String>, Map<String, String>)>[];
  final made = <_FakeProcess>[];
  Object? error;

  Future<TunnelProcess> call(String exe, List<String> args, Map<String, String> env) async {
    calls.add((exe, args, env));
    if (error != null) throw error!;
    final p = _FakeProcess();
    made.add(p);
    return p;
  }
}

/// Stops the connector (and its tunnel, whose stop saves a new token) before it is disposed.
Future<void> _close(AiConnector c) async {
  await c.update((s) => s.enabled = false);
  c.dispose();
}

Future<void> _settle() => Future<void>.delayed(Duration.zero);

void main() {
  group('CloudflaredLog', () {
    test('reads the address from the Quick Tunnel box and sees the registered connection', () {
      final log = CloudflaredLog();
      for (final l in _startup) {
        log.add(l);
      }
      expect(log.url, _url);
      expect(log.registered, false);
      log.add(_registered);
      expect(log.registered, true);
    });

    test('ignores trycloudflare addresses outside the box and malformed ones', () {
      for (final bad in [
        'https://evil.trycloudflare.com.attacker.example',
        'https://a.trycloudflare.com/path',
        'https://a.trycloudflare.com:8443',
        'https://user@a.trycloudflare.com',
        'http://a.trycloudflare.com',
        'https://A-B.trycloudflare.com',
        'https://-a.trycloudflare.com',
        'https://a..trycloudflare.com',
        'https://x.y.trycloudflare.com',
      ]) {
        final log = CloudflaredLog()
          ..add('2026-12-08T18:20:03Z INF |  Your quick Tunnel has been created! Visit it at:  |')
          ..add('2026-12-08T18:20:03Z INF |  $bad  |');
        expect(log.url, isNull, reason: bad);
      }
      // Before the box: not taken, even when well formed.
      final early = CloudflaredLog()..add('2026-12-08T18:20:01Z INF see https://early.trycloudflare.com now');
      expect(early.url, isNull);
      // Long after the box: not taken either.
      final late = CloudflaredLog()..add(_startup[3]);
      for (var i = 0; i < 3; i++) {
        late.add('2026-12-08T18:20:03Z INF filler');
      }
      late.add('2026-12-08T18:20:03Z INF |  https://late.trycloudflare.com  |');
      expect(late.url, isNull);
    });

    test('keeps the latest error line as one short line', () {
      final log = CloudflaredLog()
        ..add('2026-12-08T18:20:02Z ERR Error unmarshaling QuickTunnel response: error="429 Too Many Requests"')
        ..add('2026-12-08T18:20:02Z INF something else');
      expect(log.lastError, 'Error unmarshaling QuickTunnel response: error="429 Too Many Requests"');
      log.add('2026-12-08T18:20:02Z ERR ${'x' * 500}');
      expect(log.lastError!.length, lessThanOrEqualTo(201));
    });

    test('blanks a secret link path quoted in an error line', () {
      final secret = newLinkSecret();
      final log = CloudflaredLog()
        ..add('2026-12-08T18:20:02Z ERR Request failed error="context canceled" dest=$_url/mcp/$secret?x=1 type=http');
      expect(log.lastError!.contains(secret), false);
      expect(log.lastError, contains('dest=$_url/mcp/…'));
    });
  });

  group('AiTunnel', () {
    late _Spawns spawns;
    late AiTunnel tunnel;
    late Directory home;

    setUp(() async {
      spawns = _Spawns();
      home = await Directory.systemTemp.createTemp('caw-tunnel-');
      tunnel = AiTunnel(
        home: Directory('${home.path}/h'),
        binary: _Binary('/apk/lib/arm64/libcloudflared.so'),
        spawn: spawns.call,
        startTimeout: const Duration(milliseconds: 200),
        stopTimeout: const Duration(milliseconds: 50),
      );
    });
    tearDown(() async {
      await tunnel.stop();
      await home.delete(recursive: true);
    });

    test('starting, then ready with the address once a connection is registered, then stopped', () async {
      final seen = <TunnelStatus>[];
      tunnel.status.addListener(() => seen.add(tunnel.status.value));
      await tunnel.start(47615);
      expect(tunnel.status.value, TunnelStatus.starting);
      final (exe, args, env) = spawns.calls.single;
      expect(exe, '/apk/lib/arm64/libcloudflared.so');
      expect(args, [
        'tunnel', '--no-autoupdate', '--protocol', 'http2', '--metrics', '127.0.0.1:0', '--grace-period', '2s', '--loglevel', 'info',
        '--url', 'http://127.0.0.1:47615', '--http-host-header', '127.0.0.1',
      ]);
      expect(env['HOME'], '${home.path}/h');
      expect(Directory('${home.path}/h').existsSync(), true);
      expect(env.keys.where((k) => k.toUpperCase().startsWith('TUNNEL_')), isEmpty);

      final p = spawns.made.single;
      p.say(_startup);
      expect(tunnel.status.value.phase, TunnelPhase.starting, reason: 'not reachable before a connection registers');
      p.say([_registered]);
      expect(tunnel.status.value, const TunnelStatus.ready(_url));
      expect(tunnel.status.value.endpoint, '$_url/mcp');

      await tunnel.stop();
      expect(p.kills, [false]);
      expect(tunnel.status.value, TunnelStatus.stopped);
      expect(tunnel.active, false);
      expect(seen.map((s) => s.phase), [TunnelPhase.starting, TunnelPhase.ready, TunnelPhase.stopped]);
    });

    test('stop kills a process that ignores the polite signal', () async {
      await tunnel.start(1234);
      final p = spawns.made.single..exitsOnTerm = false;
      await tunnel.stop();
      expect(p.kills, [false, true]);
      expect(tunnel.status.value, TunnelStatus.stopped);
    });

    test('fails when the build has no cloudflared', () async {
      final t = AiTunnel(home: null, binary: _Binary(null), spawn: spawns.call);
      await t.start(1234);
      expect(t.status.value.phase, TunnelPhase.failed);
      expect(t.status.value.reason, contains('no tunnel'));
      expect(spawns.calls, isEmpty);
    });

    test('fails when the process cannot start', () async {
      spawns.error = const ProcessException('/apk/lib/arm64/libcloudflared.so', [], 'Permission denied', 13);
      await tunnel.start(1234);
      expect(tunnel.status.value.phase, TunnelPhase.failed);
      expect(tunnel.status.value.reason, contains('Permission denied'));
    });

    test('an exit before ready fails with cloudflared\'s last error', () async {
      await tunnel.start(1234);
      final p = spawns.made.single
        ..say([
          '2026-12-08T18:20:01Z INF Requesting new quick Tunnel on trycloudflare.com...',
          '2026-12-08T18:20:02Z ERR failed to request quick Tunnel: Post "https://api.trycloudflare.com/tunnel": dial tcp: lookup api.trycloudflare.com: no such host',
        ]);
      p.exit(1);
      await _settle();
      expect(tunnel.status.value.phase, TunnelPhase.failed);
      expect(tunnel.status.value.reason, startsWith('The tunnel could not start (failed to request quick Tunnel'));
      expect(tunnel.active, false);
    });

    test('an exit after ready says the tunnel stopped', () async {
      await tunnel.start(1234);
      final p = spawns.made.single..say([..._startup, _registered]);
      p.exit(0);
      await _settle();
      expect(tunnel.status.value.phase, TunnelPhase.failed);
      expect(tunnel.status.value.reason, 'The tunnel stopped (exit code 0)');
    });

    test('times out when no connection registers, and kills the process', () async {
      await tunnel.start(1234);
      final p = spawns.made.single..say(_startup);
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(tunnel.status.value.phase, TunnelPhase.failed);
      expect(tunnel.status.value.reason, startsWith('The tunnel did not come up'));
      expect(p.kills, [true]);
    });

    test('a second start replaces the first; the old process\'s lines and exit are ignored', () async {
      await tunnel.start(1234);
      final first = spawns.made.single;
      await tunnel.start(1234);
      expect(first.kills, [false]);
      final second = spawns.made.last;
      first.say([..._startup, _registered]);
      expect(tunnel.status.value.phase, TunnelPhase.starting);
      second.say([..._startup, _registered]);
      expect(tunnel.status.value.phase, TunnelPhase.ready);
    });

    test('runs a real process: reads its stderr, and SIGTERM stops it', () async {
      final script = File('${home.path}/fake-cloudflared');
      final lines = [..._startup, _registered].map((l) => "printf '%s\\n' '${l.replaceAll("'", '')}' >&2").join('\n');
      await script.writeAsString('#!/bin/sh\ntrap "exit 0" TERM\n$lines\nwhile :; do sleep 0.05; done\n');
      await Process.run('chmod', ['+x', script.path]);
      final real = AiTunnel(home: Directory('${home.path}/h'), binary: _Binary(script.path));
      await real.start(1234);
      for (var i = 0; i < 100 && real.status.value.phase == TunnelPhase.starting; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(real.status.value, const TunnelStatus.ready(_url));
      await real.stop();
      expect(real.status.value, TunnelStatus.stopped);
    }, skip: Platform.isWindows ? 'needs a POSIX shell' : false);

    test('the pasted text has the endpoint and the header; the token is never in the address', () {
      final token = newAgentToken();
      final text = AiTunnel.connectorText(endpoint: '$_url/mcp', token: token);
      expect(text, contains('URL: $_url/mcp\n'));
      expect(text, contains('Authorization: Bearer $token'));
      final urlLine = text.split('\n').first;
      expect(urlLine.contains(token), false);
      expect(tunnelWarning, contains('Cloudflare'));
      expect(tunnelWarning, contains('changes every time'));
    });
  });

  group('AiConnector with the tunnel', () {
    late _Spawns spawns;
    late Directory dir;

    Future<AiConnector> open() async => AiConnector.open(
          store: AiSettingsStore(File('${dir.path}/ai-connector.json')),
          workspace: FakeWorkspace(),
          appVersion: 'test',
          tunnel: AiTunnel(home: null, binary: _Binary('/x/cloudflared'), spawn: spawns.call),
        );

    setUp(() async {
      spawns = _Spawns();
      dir = await Directory.systemTemp.createTemp('caw-tunnel-conn-');
    });
    tearDown(() => dir.delete(recursive: true));

    test('starts with the setting, makes a new token at start and at stop, and lists the public endpoint first', () async {
      final c = await open();
      final t0 = c.settings.token;
      await c.update((s) => s
        ..enabled = true
        ..port = 0
        ..publicTunnel = true);
      expect(c.running, true);
      final (_, args, _) = spawns.calls.single;
      expect(args, contains('http://127.0.0.1:${c.http.port}'));
      expect(args.join(' ').contains(c.settings.token), false, reason: 'cloudflared never sees the token');
      final t1 = c.settings.token;
      expect(t1, isNot(t0));
      expect(c.tunnelText(), isNull);

      spawns.made.single.say([..._startup, _registered]);
      expect(c.tunnel.status.value.phase, TunnelPhase.ready);
      expect((await c.urls()).first, '$_url/mcp');
      expect(c.tunnelText(), contains('Authorization: Bearer $t1'));
      expect(c.tunnelText(withToken: false)!.contains(t1), false);
      expect(await c.prompt(), contains('URL: $_url/mcp'));
      final saved = jsonDecode(await File('${dir.path}/ai-connector.json').readAsString()) as Map;
      expect(saved['token'], t1);

      await c.update((s) => s.publicTunnel = false);
      expect(c.tunnel.status.value, TunnelStatus.stopped);
      expect(c.running, true);
      expect(c.settings.token, isNot(t1), reason: 'the token that crossed Cloudflare stops working');
      expect((await c.urls()).first, startsWith('http://127.0.0.1:'));
      await _close(c);
    });

    test('refuses the tunnel while bound to the local network', () async {
      final c = await open();
      await c.update((s) => s
        ..enabled = true
        ..port = 0
        ..bind = ConnectorBind.lan
        ..publicTunnel = true);
      expect(spawns.calls, isEmpty);
      expect(c.tunnel.status.value.phase, TunnelPhase.failed);
      expect(c.tunnel.status.value.reason, contains('local network'));
      await _close(c);
    });

    test('the Host cloudflared sends (127.0.0.1) passes the check; the tunnel\'s own name does not', () async {
      final c = await open();
      await c.update((s) => s
        ..enabled = true
        ..port = 0);
      final port = c.http.port!;
      Future<int> post(String host) async {
        final client = HttpClient();
        try {
          final req = await client.post('127.0.0.1', port, '/mcp');
          req.headers
            ..host = host
            ..contentType = ContentType.json
            ..set('authorization', 'Bearer ${c.settings.token}')
            ..set('cf-connecting-ip', '160.79.104.10')
            ..set('x-forwarded-for', '160.79.104.10');
          req.write(jsonEncode({'jsonrpc': '2.0', 'id': 1, 'method': 'ping'}));
          final res = await req.close();
          await res.drain<void>();
          return res.statusCode;
        } finally {
          client.close(force: true);
        }
      }

      expect(await post('127.0.0.1'), isNot(403));
      expect(await post('seasonal-deck-organisms-sf.trycloudflare.com'), 403);
      await _close(c);
    });
  
    test('the public link is the secret link with no authentication, on with the tunnel, working only while it is ready', () async {
      final c = await open();
      expect(c.connectorSetup(kind: AiClientKind.chatgpt), isNull);
      expect(c.setupProblem(AiClientKind.chatgpt), contains('connector on'));
      final s0 = c.settings.linkSecret;
      await c.update((s) => s
        ..enabled = true
        ..port = 0
        ..publicTunnel = true);
      final s1 = c.settings.linkSecret;
      expect(s1, isNot(s0), reason: 'a new link secret at every tunnel start');
      expect(spawns.calls.single.$2.join(' ').contains(s1), false, reason: 'cloudflared never sees the link secret');
      expect(c.setupProblem(AiClientKind.chatgpt), contains('tunnel to be ready'));
      spawns.made.single.say([..._startup, _registered]);
      expect(c.setupProblem(AiClientKind.claude), isNull);
      // The secret link is on whenever the tunnel is (owner, 2026-12-08: one link for every AI).
      expect(c.settings.linkAccess, true);
      expect(c.setupProblem(AiClientKind.chatgpt), isNull);
      expect(c.http.linkActive, true);
      final gpt = c.connectorSetup(kind: AiClientKind.chatgpt)!;
      expect(gpt.serverUrl, '$_url/mcp/$s1');
      expect(c.publicLink(), gpt.serverUrl, reason: 'the one link the screen gives every AI');
      expect(c.publicLink(withSecret: false)!.contains(s1), false);
      expect(gpt.authentication, 'No authentication');
      expect(gpt.authorizationHeader, isNull);
      expect(gpt.steps.join(' '), contains('Add custom MCP server'));
      expect(gpt.text, contains('Server URL: $_url/mcp/$s1\nAuthentication: No authentication'));
      expect(gpt.text.contains(c.settings.token), false, reason: 'the bearer token is never in the link');
      expect(c.tunnelText(kind: AiClientKind.chatgpt), gpt.text);
      expect(c.tunnelText(kind: AiClientKind.chatgpt, withToken: false)!.contains(s1), false);
      final claude = c.connectorSetup(kind: AiClientKind.claude)!;
      expect(claude.serverUrl, '$_url/mcp');
      expect(claude.authorizationHeader, 'Bearer ${c.settings.token}');
      expect(claude.text.contains(s1), false, reason: 'the link secret is only in ChatGPT\'s setup');
      expect(linkAccessWarning, contains('whole address'));

      Future<int> post(String path) async {
        final client = HttpClient();
        try {
          final req = await client.post('127.0.0.1', c.http.port!, path);
          req.headers.contentType = ContentType.json;
          req.write(jsonEncode({'jsonrpc': '2.0', 'id': 1, 'method': 'initialize', 'params': {'protocolVersion': '2025-11-25'}}));
          final res = await req.close();
          await res.drain<void>();
          return res.statusCode;
        } finally {
          client.close(force: true);
        }
      }

      expect(await post('/mcp/$s1'), 200);
      await c.update((s) => s.publicTunnel = false);
      expect(c.running, true);
      expect(c.settings.linkSecret, isNot(s1), reason: 'a new link secret at every tunnel stop');
      expect(c.http.linkActive, false);
      expect(await post('/mcp/$s1'), 404);
      expect(await post('/mcp/${c.settings.linkSecret}'), 404, reason: 'no tunnel, no link');
      expect(c.connectorSetup(kind: AiClientKind.chatgpt), isNull);
      final saved = jsonDecode(await File('${dir.path}/ai-connector.json').readAsString()) as Map;
      expect(saved['linkSecret'], c.settings.linkSecret);
      expect(saved['linkAccess'], true);
      await _close(c);
    });

    test('the secret link is refused while bound to the local network', () async {
      final c = await open();
      await c.update((s) => s
        ..enabled = true
        ..port = 0
        ..bind = ConnectorBind.lan
        ..publicTunnel = true
        ..linkAccess = true);
      expect(c.http.linkActive, false);
      expect(c.connectorSetup(kind: AiClientKind.chatgpt), isNull);
      expect(c.setupProblem(AiClientKind.chatgpt), contains('local network'));
      await _close(c);
    });
  });
}
