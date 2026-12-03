// The standalone host program (caw_collab/bin/caw_host.dart): a member's op round-trips over the in-memory
// transport and is stored in the data dir, a restart from that dir still has it, the log holds no secret, and a
// bad command line or config is refused with a clear message.
import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:caw_collab/caw_collab.dart';
import 'package:flutter_test/flutter_test.dart';

import '../packages/caw_collab/bin/caw_host.dart' as caw_host;
import '../packages/caw_collab/bin/src/server.dart';

const ownerId = 'owner1';
const ownerToken = 'smoke-owner-token-0123456789abcdefghij';
const appVersion = '1.1.6';
const fileVersion = 8;

VersionInfo version() => const VersionInfo(
    appVersion: appVersion, format: ProjectFormat(fileVersion: fileVersion, schemaHash: ''), protocol: collabProtocol);

VersionInfo projectVersion() => VersionInfo(
    appVersion: appVersion, format: ProjectFormat(fileVersion: fileVersion, schemaHash: projectSchema.hash), protocol: collabProtocol);

/// One run of the program over an in-memory transport, until [stop].
class Run {
  Run(List<String> args) {
    exit = caw_host.run(args,
        transport: (_) => transport, stop: _stop.future, onStarted: _started.complete, out: out, err: err);
  }
  final transport = MemoryHostTransport();
  final out = StringBuffer(), err = StringBuffer();
  final _stop = Completer<void>();
  final _started = Completer<CawHost>();
  late final Future<int> exit;

  /// The host once it serves, or null when the run ended first.
  Future<CawHost?> get started => Future.any([_started.future, exit.then((_) => null)]);

  Future<int> stop() {
    _stop.complete();
    return exit;
  }
}

void main() {
  late Directory dir;
  late String config;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('caw_host_bin_');
    File('${dir.path}/owner.token').writeAsStringSync('$ownerToken\n');
    config = '${dir.path}/host.json';
    File(config).writeAsStringSync('''
{"dataDir": "${dir.path}/data", "appVersion": "$appVersion",
 "sessions": [{"id": "band", "owner": "$ownerId", "fileVersion": $fileVersion, "ownerTokenFile": "${dir.path}/owner.token"}]}''');
  });
  tearDown(() => dir.deleteSync(recursive: true));

  test('an op round-trips, is stored, and is still there after a restart', () async {
    final first = Run(['--config', config]);
    final host = await first.started;
    expect(host, isNotNull, reason: first.err.toString());
    final net = first.transport.network('band');
    final client = SyncClient.create(
        schema: projectSchema, member: ownerId, store: MemoryClientStore(), version: projectVersion(), token: ownerToken,
        random: Random(1));
    MemoryClientLink.open(net, client);
    await net.settle();
    expect(client.joined, isTrue);
    final ch = client.edit(InsertOp(
        parent: rootId, list: 'tracks', node: 't00000001', key: 'V', kind: 'track', fields: const {'name': 'drums'},
        author: 'x', clientSeq: 0, baseSeq: 0));
    await net.settle();
    expect(client.change(ch.id)!.status, ChangeStatus.confirmed);
    expect(host!.sessions['band']!.seq, 1);
    expect(await first.stop(), caw_host.exitOk);
    expect(File('${dir.path}/data/sessions/band/wal.log').existsSync(), isTrue);

    final log = first.out.toString();
    expect(log, contains('"event":"session_created"'));
    expect(log, contains('"event":"member_joined"'));
    expect(log, contains('"event":"host_stopped"'));
    expect(log, isNot(contains(ownerToken)), reason: 'the log never holds a secret');

    final second = Run(['--config', config]);
    final again = await second.started;
    expect(again, isNotNull, reason: second.err.toString());
    final session = again!.sessions['band']!;
    expect(session.seq, 1);
    expect(session.tree.node('t00000001'), isNotNull);
    expect(second.out.toString(), contains('"event":"session_recovered"'));
    final rejoined = SyncClient.create(
        schema: projectSchema, member: ownerId, store: MemoryClientStore(), version: projectVersion(), token: ownerToken,
        random: Random(2));
    final net2 = second.transport.network('band');
    MemoryClientLink.open(net2, rejoined);
    await net2.settle();
    expect(rejoined.view.node('t00000001'), isNotNull, reason: 'a member joining the restarted host gets the op');
    expect(await second.stop(), caw_host.exitOk);
  });

  test('a joiner with another project format is refused and the refusal is logged', () async {
    final run = Run(['--config', config]);
    expect(await run.started, isNotNull);
    final net = run.transport.network('band');
    final client = SyncClient.create(
        schema: projectSchema, member: ownerId, store: MemoryClientStore(), version: version(), token: ownerToken);
    MemoryClientLink.open(net, client);
    await net.settle();
    expect(client.joined, isFalse);
    await run.stop();
    expect(run.out.toString(), contains('"event":"refused"'));
  });

  test('--help and --version print and exit 0; serving without a network listener is refused', () async {
    final out = StringBuffer(), err = StringBuffer();
    expect(await caw_host.run(['--help'], out: out, err: err), caw_host.exitOk);
    expect(out.toString(), contains('Usage: caw_host'));
    expect(await caw_host.run(['--version'], out: out, err: err), caw_host.exitOk);
    expect(await caw_host.run(['--config', config], out: out, err: err), caw_host.exitBadConfig);
    expect(err.toString(), contains('no network listener'));
    expect(await caw_host.run(['--config', config, '--check'], out: out, err: err), caw_host.exitOk);
    expect(Directory('${dir.path}/data/sessions/band').existsSync(), isTrue);
  });

  test('a bad command line or config is refused with a message naming the problem', () async {
    Future<String> refused(List<String> args, {String? json}) async {
      if (json != null) File(config).writeAsStringSync(json);
      final err = StringBuffer();
      final code = await caw_host.run(args, transport: (_) => MemoryHostTransport(), out: StringBuffer(), err: err);
      expect(code, caw_host.exitBadConfig, reason: err.toString());
      return err.toString();
    }

    expect(await refused([]), contains('--config <file> is required'));
    expect(await refused(['--config', config, '--nope']), contains('unknown option'));
    expect(await refused(['--config', config, '--port', '0']), contains('outside 1-65535'));
    expect(await refused(['--config', config, '--tls-key', config]), contains('both a certificate and a key'));
    expect(await refused(['--config', '${dir.path}/missing.json']), contains('does not exist'));
    expect(await refused(['--config', config], json: '{"dataDir": "x", '), contains('not valid JSON'));
    expect(await refused(['--config', config], json: '{"dataDir": "x", "appVersion": "1", "sessions": [], "extra": 1}'),
        contains('unknown key "extra"'));
    expect(await refused(['--config', config], json: '[${'[' * 20}${']' * 20}]'), contains('not valid JSON'));
    final base = '"dataDir": "${dir.path}/data", "appVersion": "$appVersion"';
    expect(await refused(['--config', config], json: '{$base, "sessions": [{"id": "../up", "owner": "$ownerId", "fileVersion": 8}]}'),
        contains('sessions[0].id'));
    expect(await refused(['--config', config], json: '{$base, "sessions": [{"id": "s", "owner": "$ownerId", "fileVersion": 8}]}'),
        contains('needs "ownerTokenFile"'));
    expect(
        await refused(['--config', config],
            json: '{$base, "sessions": [{"id": "s", "owner": "$ownerId", "fileVersion": 8, "lobby": "private", '
                '"ownerTokenFile": "${dir.path}/owner.token"}]}'),
        contains('needs "passwordFile"'));
    File('${dir.path}/short.token').writeAsStringSync('short');
    final short = await refused(['--config', config],
        json: '{$base, "sessions": [{"id": "s", "owner": "$ownerId", "fileVersion": 8, "ownerTokenFile": "${dir.path}/short.token"}]}');
    expect(short, contains('32 to 256 characters'));
    expect(short, isNot(contains('short\n')), reason: 'a secret file\'s content is never echoed');
    expect(await refused(['--config', config], json: '{$base, "settings": {"maxMembers": 0}, "sessions": [{"id": "s", "owner": "$ownerId", "fileVersion": 8}]}'),
        contains('settings can\'t work'));
    File(config).writeAsStringSync('x' * 70000);
    expect(await refused(['--config', config]), contains('over 65536 bytes'));
  });
}
