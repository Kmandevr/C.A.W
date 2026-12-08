// caw-server's one-command start in a temp data dir, over real TLS on loopback: it writes its files and prints a
// pairing link, the C.A.W admin client pairs with the printed code (and is refused with a wrong one), signed admin
// requests read and change the settings, open a session and make invites, a replayed request is refused, a restart
// keeps the admins, and the server's AI connector answers through the caw-mcp stdio bridge.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:caw_collab/caw_collab.dart';
import 'package:caw_collab/mcp.dart' show linkSecretPrefix;
import 'package:caw_collab/server.dart';
import 'package:flutter_test/flutter_test.dart';

import '../packages/caw_collab/bin/caw_mcp.dart' as caw_mcp;
import '../packages/caw_collab/bin/caw_server.dart' as caw_server;
import '../packages/caw_collab/bin/src/control.dart';

Future<int> freePort() async {
  final s = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  final p = s.port;
  await s.close();
  return p;
}

Future<bool> directCheck(PasswordHash hash, String password) async => hash.verify(password);

/// One run of the server until [stop].
class ServerRun {
  static final all = <ServerRun>[];
  ServerRun(List<String> args) {
    all.add(this);
    exit = caw_server.run(args,
        stop: _stop.future, onServer: servers.add, out: out, err: err, passwordCheck: directCheck, passwordIterations: 1000);
  }
  final out = StringBuffer(), err = StringBuffer();
  final servers = StreamController<CawServer>.broadcast();
  final _stop = Completer<void>();
  late final Future<int> exit;

  Future<CawServer> get next => servers.stream.first.timeout(const Duration(seconds: 30));

  /// The pairing link printed most recently, waiting for it.
  Future<PairLink> link({int after = 0}) async {
    final end = DateTime.now().add(const Duration(seconds: 30));
    while (true) {
      final links = RegExp(r'Link: (caw://pair\?\S+)').allMatches(err.toString()).toList();
      if (links.length > after) return PairLink.parse(links.last.group(1)!);
      if (DateTime.now().isAfter(end)) fail('no pairing link printed:\n$err');
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
  }

  Future<int> stop() {
    if (!_stop.isCompleted) _stop.complete();
    return exit;
  }
}

void main() {
  late Directory dir;
  late List<String> args;
  setUpAll(() => PasswordHash.floor = 1000);
  tearDownAll(() => PasswordHash.floor = PasswordHash.minIterations);

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('caw_server_bin_');
    args = ['--data', '${dir.path}/data', '--bind', '127.0.0.1', '--port', '${await freePort()}', '--no-portmap', '--no-qr'];
  });
  tearDown(() async {
    for (final r in ServerRun.all) {
      await r.stop();
    }
    ServerRun.all.clear();
    dir.deleteSync(recursive: true);
  });

  test('one command starts a server that the app pairs with and manages', () async {
    final run = ServerRun(args);
    final server = await run.next;
    final link = await run.link();
    for (final f in ['settings.json', 'host_identity.json', 'mcp.json']) {
      expect(File('${dir.path}/data/$f').existsSync(), isTrue, reason: f);
    }
    if (!Platform.isWindows) {
      expect(Directory('${dir.path}/data').statSync().mode & 0x1ff, 0x1c0, reason: 'the data folder is owner-only');
      for (final f in ['host_identity.json', 'mcp.json', 'settings.json']) {
        expect(File('${dir.path}/data/$f').statSync().mode & 0x1ff, 0x180, reason: '$f is owner-only');
      }
    }
    expect(run.err.toString(), contains('from this machine or its private network only'));
    expect(link.fingerprint, server.net.certificate.fingerprint);
    expect(link.candidates.single.host, '127.0.0.1');
    final logFile = File('${dir.path}/data/logs/caw-server.log');
    expect(logFile.readAsStringSync(), contains('pairing_code_issued'));
    for (final logged in [logFile.readAsStringSync(), run.out.toString()]) {
      expect(logged, isNot(contains(link.code)), reason: 'the code goes to the terminal only, never the log');
    }

    // A wrong code, then the right one.
    final phone = await DeviceKey.generate();
    final first = await AdminClient.connectLink(link, phone);
    expect(first.claimed, isFalse);
    await expectLater(first.pairWithCode('AAAAA-AAAAA'),
        throwsA(isA<AdminError>().having((e) => e.code, 'code', AdminErrors.badCode)));
    expect(await first.pairWithCode(link.code, name: 'Test phone'), phone.memberId);

    // Status, settings round trip and bounds.
    final status = await first.request(AdminOps.status);
    expect(status['server'], 'caw-server');
    expect((status['listen'] as Map)['port'], server.net.port);
    final settings = (await first.request(AdminOps.settingsGet))['settings'] as Map;
    expect(settings['admission'], 'internetInvited');
    expect(settings['listed'], isFalse);
    final set = await first.request(AdminOps.settingsSet, {'patch': {'listed': true, 'session': {'maxMembers': 8}}});
    expect(set['restartNeeded'], ['session.maxMembers']);
    await expectLater(first.request(AdminOps.settingsSet, {'patch': {'limits': {'maxConnections': 0}}}),
        throwsA(isA<AdminError>().having((e) => e.code, 'code', AdminErrors.badArgs)));
    final saved = jsonDecode(File('${dir.path}/data/settings.json').readAsStringSync()) as Map;
    expect(saved['listed'], isTrue);
    expect((saved['session'] as Map)['maxMembers'], 8);

    // A replayed request is refused and ends the connection.
    final replay = await first.signedRequest(AdminOps.status);
    expect((await first.send(replay))['server'], 'caw-server');
    await expectLater(first.send(replay), throwsA(isA<AdminError>().having((e) => e.code, 'code', AdminErrors.replay)));
    await first.close();

    // A second device: a code from the admin, the password backup, sessions and invites.
    final admin = await AdminClient.connectLink(link, phone);
    expect(admin.claimed, isTrue);
    final more = await admin.request(AdminOps.adminsPairingCode);
    final laptop = await DeviceKey.generate();
    final second = await AdminClient.connectLink(PairLink.parse(more['link'] as String), laptop);
    await second.pairWithCode(more['code'] as String, name: 'Laptop');
    await second.close();
    await admin.request(AdminOps.adminsSetPassword, {'password': 'backup password'});
    final tablet = await DeviceKey.generate();
    final third = await AdminClient.connectLink(link, tablet);
    await expectLater(third.pairWithPassword('not it at all'),
        throwsA(isA<AdminError>().having((e) => e.code, 'code', AdminErrors.badPassword)));
    expect(await third.pairWithPassword('backup password'), tablet.memberId);
    final admins = (await third.request(AdminOps.adminsList))['admins'] as List;
    expect(admins.map((a) => (a as Map)['name']), ['Test phone', 'Laptop', 'C.A.W device']);
    await third.close();

    final owner = await DeviceKey.generate();
    await admin.request(AdminOps.sessionsOpen,
        {'id': 'band', 'owner': owner.memberId, 'ownerToken': 'owner-token-0123456789abcdefghijkl', 'fileVersion': 8});
    final sessions = (await admin.request(AdminOps.sessionsList))['sessions'] as List;
    expect(sessions.map((s) => (s as Map)['id']), ['band']);
    final invite = await admin.request(AdminOps.invitesCreate, {'session': 'band', 'role': 'worker', 'uses': 2});
    expect(InviteLink.parse(invite['link'] as String).sessionId, 'band');
    final invites = (await admin.request(AdminOps.invitesList, {'session': 'band'}))['invites'] as List;
    expect(invites, hasLength(1));
    await admin.request(AdminOps.invitesDelete, {'session': 'band', 'id': (invites.single as Map)['id']});
    expect((await admin.request(AdminOps.invitesList, {'session': 'band'}))['invites'], isEmpty);
    final logs = (await admin.request(AdminOps.logsRead, {'limit': 50}))['lines'] as List;
    expect(logs, isNotEmpty);
    expect(jsonEncode(logs), isNot(contains('owner-token-0123456789')));
    await expectLater(admin.request(AdminOps.projectsSetLive, {'project': 'p', 'live': true}),
        throwsA(isA<AdminError>().having((e) => e.code, 'code', AdminErrors.unavailable)));

    // The AI connector, on through the admin, reached by the stdio bridge.
    final mcpPort = await freePort();
    await admin.request(AdminOps.settingsSet, {'patch': {'mcp': {'enabled': true, 'port': mcpPort, 'session': 'band'}}});
    final mcp = await admin.request(AdminOps.mcpInfo);
    expect(mcp['running'], isTrue);
    expect(mcp['url'], 'http://127.0.0.1:$mcpPort/mcp');
    final out = StringBuffer(), err = StringBuffer();
    final input = StreamController<List<int>>();
    final bridged = caw_mcp.run([], input: input.stream, output: out, err: err,
        environment: {'CAW_MCP_URL': mcp['url'] as String, 'CAW_MCP_TOKEN': mcp['token'] as String});
    input.add(utf8.encode('${jsonEncode({'jsonrpc': '2.0', 'id': 1, 'method': 'tools/list', 'params': {'_meta': {
      'io.modelcontextprotocol/protocolVersion': '2026-07-28',
      'io.modelcontextprotocol/clientInfo': {'name': 'Test', 'version': '1'},
      'io.modelcontextprotocol/clientCapabilities': <String, Object?>{},
    }}})}\n'));
    await input.close();
    expect(await bridged, caw_mcp.exitOk, reason: '$err');
    final answer = jsonDecode(out.toString().trim()) as Map;
    expect(answer['id'], 1);
    expect(((answer['result'] as Map)['tools'] as List), isNotEmpty, reason: '$answer');

    // The secret link for ChatGPT: off by default, on through the settings (bound to 127.0.0.1), refused on the LAN.
    expect(mcp['linkAccess'], isFalse);
    expect(mcp.containsKey('linkPath'), isFalse);
    await admin.request(AdminOps.settingsSet, {'patch': {'mcp': {'linkAccess': true}}});
    var info = await admin.request(AdminOps.mcpInfo);
    final linkPath = info['linkPath'] as String;
    expect(linkPath, startsWith('/mcp/$linkSecretPrefix'));
    expect(linkPath.contains(info['token'] as String), isFalse);
    Future<int> viaLink(String path) async {
      final client = HttpClient();
      try {
        final req = await client.post('127.0.0.1', mcpPort, path);
        req.headers.contentType = ContentType.json;
        req.write(jsonEncode({'jsonrpc': '2.0', 'id': 1, 'method': 'initialize', 'params': {'protocolVersion': '2025-06-18'}}));
        final res = await req.close();
        await res.drain<void>();
        return res.statusCode;
      } finally {
        client.close(force: true);
      }
    }

    expect(await viaLink(linkPath), 200, reason: 'no Authorization header');
    expect(jsonDecode(File('${dir.path}/data/mcp.json').readAsStringSync())['linkSecret'], linkPath.substring(5));
    info = await admin.request(AdminOps.mcpInfo, {'regenerateLink': true});
    expect(info['linkPath'], isNot(linkPath));
    expect(info['token'], mcp['token'], reason: 'a new link leaves the token alone');
    expect(await viaLink(linkPath), 404);
    expect(await viaLink(info['linkPath'] as String), 200);
    final secrets = [linkPath.substring(5), (info['linkPath'] as String).substring(5)];
    await admin.request(AdminOps.settingsSet, {'patch': {'mcp': {'bind': 'lan'}}});
    info = await admin.request(AdminOps.mcpInfo);
    expect(info.containsKey('linkPath'), isFalse);
    expect(info['linkProblem'], contains('localhost'));
    await admin.request(AdminOps.settingsSet, {'patch': {'mcp': {'bind': 'localhost', 'linkAccess': false}}});
    final logged = '${logFile.readAsStringSync()}${run.out}${run.err}'
        '${jsonEncode((await admin.request(AdminOps.logsRead, {'limit': 200}))['lines'])}'
        '${jsonEncode(await admin.request(AdminOps.status))}';
    for (final s in secrets) {
      expect(logged.contains(s), isFalse, reason: 'the link secret is never logged');
    }
    expect(logged, contains('mcp_link_regenerated'));

    // A restart keeps the admins and the settings.
    final restarted = run.next;
    await admin.request(AdminOps.restart);
    final again = await restarted;
    expect(again.settings.listed, isTrue);
    expect(again.store.admins, hasLength(3));
    final back = await AdminClient.connectLink(link, phone);
    expect((await back.request(AdminOps.status))['server'], 'caw-server');
    await back.close();
    await admin.close();

    expect(await run.stop(), 0);
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('a claimed server prints no code unless asked, and --pair prints a fresh one', () async {
    final run = ServerRun(args);
    await run.next;
    final link = await run.link();
    final phone = await DeviceKey.generate();
    final c = await AdminClient.connectLink(link, phone);
    await c.pairWithCode(link.code);
    await c.close();
    expect(await run.stop(), 0);

    final run2 = ServerRun(args);
    await run2.next;
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(run2.err.toString(), contains('claimed by 1 admin device'));
    expect(run2.err.toString(), isNot(contains('Pairing code:')));
    expect(await run2.stop(), 0);

    final run3 = ServerRun([...args, '--pair']);
    await run3.next;
    final fresh = await run3.link();
    expect(fresh.code, isNot(link.code));
    expect(await run3.stop(), 0);

    // An unclaimed server started with --pair-from-anywhere takes its code from any network, and says nothing else.
    final anywhere = ServerRun(['--data', '${dir.path}/other', ...args.skip(2), '--pair-from-anywhere']);
    expect((await anywhere.next).admin.pairFromAnywhere, isTrue);
    await anywhere.link();
    expect(anywhere.err.toString(), isNot(contains('private network only')));
    expect(await anywhere.stop(), 0);
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('a bad command line or settings file is refused with a clear message', () async {
    Future<String> refused(List<String> a) async {
      final r = ServerRun(a);
      expect(await r.exit, 2);
      return r.err.toString();
    }

    expect(await refused([...args, '--admission', 'everyone']), contains('--admission'));
    final short = File('${dir.path}/short-password')..writeAsStringSync('elevenchars\n');
    expect(await refused([...args, '--admin-password-file', short.path]), contains('must be 12 to 256 characters'));
    expect(await refused(['--data', '${dir.path}/d', '--port', '0']), contains('port'));
    Directory('${dir.path}/bad').createSync();
    File('${dir.path}/bad/settings.json').writeAsStringSync('{"port": 99999}');
    expect(await refused(['--data', '${dir.path}/bad', '--no-portmap']), contains('port must be 1 to 65535'));
  });
}
