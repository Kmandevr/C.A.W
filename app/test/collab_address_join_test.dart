// Joining by address (caw_collab's net/address_join.dart, NetHost's status answer, live_link.dart): typed addresses
// parse with bounds; the host's unauthenticated status says what a join needs and never leaks an invite, token,
// owner or (for an invite-only session) the session id; names show off-network only when listed; status answers
// are rate-limited; trust on first use keeps the key per address, and a changed key is refused until trusted
// again; a member joined by address hears the host's new candidates.
import 'dart:async';
import 'dart:io';

import 'package:caw/model/collab/cross_network.dart';
import 'package:caw/model/collab/hosting.dart';
import 'package:caw/model/collab/identity.dart';
import 'package:caw/model/collab/link.dart';
import 'package:caw/model/collab/live_link.dart';
import 'package:caw/model/collab/network_settings.dart';
import 'package:caw_collab/caw_collab.dart';
import 'package:caw_collab/net/channel.dart';
import 'package:caw_collab/net/websocket.dart';
import 'package:flutter_test/flutter_test.dart';

import 'collab_host_fixture.dart';
import 'collab_hosting_test.dart' show FakeDiscovery, FakeService;

const _fast = NetSettings(
  handshakeTimeout: Duration(seconds: 3),
  idleTimeout: Duration(seconds: 5),
  pingInterval: Duration(milliseconds: 200),
  maxHostInboundBytes: 256 * 1024,
  maxUnjoinedPerAddress: 8,
);

late HostCertificate cert;
late DeviceKey ownerKey;
final _inviteHash = inviteSecretHash('secret-for-the-test-0123456789');

Future<NetHost> _host(
    {Lobby lobby = Lobby.public,
    String? password,
    NetAdmission admission = NetAdmission.internetOpen,
    NetAddressClass cls = NetAddressClass.loopback,
    NetSettings settings = _fast,
    bool listed = false}) async {
  useTestFloor();
  final net = NetHost(certificate: cert, address: InternetAddress.loopbackIPv4, settings: settings, admission: admission, classify: (_) => cls);
  final cfg = SessionConfig(
      sessionId: 'sess1', owner: ownerKey.memberId, hostApp: appVersion, fileVersion: 7, lobby: lobby,
      password: password == null ? null : PasswordHash.create(password, iterations: 50),
      invites: {_inviteHash: Invite(role: Role.collaborator, usesLeft: 5)});
  net.attach(
      'sess1',
      HostCore.create(
          config: cfg, schema: hostSchema, storage: MemoryHostStorage(), outbox: net.outboxFor('sess1'), ownerToken: ownerToken,
          passwordCheck: inlineCheck));
  net.describe('sess1', name: 'Kim\'s jam', listed: listed);
  await net.start();
  addTearDown(net.shutdown);
  return net;
}

Future<HostStatus> _status(NetHost net) => queryHostStatus(HostAddress('127.0.0.1', net.port), settings: _fast);

/// The status answer's raw text, as any client would get it.
Future<String> _rawStatus(int port) async {
  final raw = await RawSocket.connect(InternetAddress.loopbackIPv4, port);
  final s = await RawSecureSocket.secure(raw, onBadCertificate: (_) => true);
  final ws = await WsConnection.open(ByteChannel(s), host: '127.0.0.1', maxMessageBytes: 8192, path: NetSettings.statusPath);
  final text = Completer<String>();
  ws.onMessage = text.complete;
  return text.future.timeout(const Duration(seconds: 5));
}

Future<void> until(bool Function() f, {Duration within = const Duration(seconds: 20), String what = 'condition'}) async {
  final end = DateTime.now().add(within);
  while (!f()) {
    if (DateTime.now().isAfter(end)) fail('timed out waiting for $what');
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}

void main() {
  setUpAll(() async {
    cert = HostCertificate.generate();
    ownerKey = await DeviceKey.generate();
  });

  test('typed addresses parse with bounds', () {
    expect(HostAddress.parse('192.168.1.5:7000'), HostAddress('192.168.1.5', 7000));
    expect(HostAddress.parse(' jam.example.org '), HostAddress('jam.example.org', netDefaultPort));
    expect(HostAddress.parse('Jam.Example.org:1').key, 'jam.example.org:1');
    expect(HostAddress.parse('[2001:db8::7]:7420'), HostAddress('2001:db8::7', 7420));
    expect(HostAddress.parse('[2001:db8::7]').port, netDefaultPort);
    expect(HostAddress.parse('2001:db8::7').host, '2001:db8::7');
    expect(HostAddress.parse('[2001:db8::7]:9').key, '[2001:db8::7]:9');
    expect(HostAddress.parse('10.0.0.1:9').candidate.kind, InviteCandidateKind.lan);
    expect(HostAddress.parse('[2001:db8::7]:9').candidate.kind, InviteCandidateKind.v6);
    expect(HostAddress.parse('jam.example.org').candidate.kind, InviteCandidateKind.ext);
    for (final bad in ['', '   ', 'a:0', 'a:65536', 'a:', 'a:x', '[2001:db8::7', '[1.2.3.4]:1', '[2001:db8::7]x', 'fe80::1%eth0',
      'bad host', 'a..b', '-a.org', 'http://a.org', 'a' * 300, '1.2.3.999']) {
      expect(() => HostAddress.parse(bad), throwsA(isA<AddressJoinError>()), reason: bad);
    }
  });

  group('the status answer', () {
    test('says what a join needs, with the key it was read over', () async {
      var s = await _status(await _host());
      expect(s.fingerprint, cert.fingerprint);
      expect(s.appVersion, appVersion);
      expect(s.protocol, collabProtocol);
      expect(s.versionFit(goodVersion()), isNull);
      expect(s.versionFit(goodVersion(fileVersion: 8)), isNotNull);
      final one = s.sessions.single;
      expect((one.access, one.sessionId, one.name, one.members), (HostAccess.open, 'sess1', 'Kim\'s jam', 0));
      expect(one.maxMembers, const HostSettings().maxMembers);

      s = await _status(await _host(lobby: Lobby.private, password: 'pw'));
      expect((s.sessions.single.access, s.sessions.single.sessionId), (HostAccess.password, 'sess1'));
      s = await _status(await _host(lobby: Lobby.private));
      expect((s.sessions.single.access, s.sessions.single.sessionId), (HostAccess.invite, null),
          reason: 'an invite-only session keeps its id to the invite');
    });

    test('from off the network: invite-only under "invited" unless there is a password, and unlisted shows no name', () async {
      var s = await _status(await _host(admission: NetAdmission.internetInvited, cls: NetAddressClass.public));
      final one = s.sessions.single;
      expect((one.access, one.sessionId, one.name, one.members), (HostAccess.invite, null, null, null));
      s = await _status(await _host(admission: NetAdmission.internetInvited, cls: NetAddressClass.public, lobby: Lobby.private, password: 'pw'));
      expect(s.sessions.single.access, HostAccess.password);
      s = await _status(await _host(cls: NetAddressClass.public, listed: true));
      expect((s.sessions.single.access, s.sessions.single.name), (HostAccess.open, 'Kim\'s jam'));
      s = await _status(await _host(cls: NetAddressClass.public));
      expect(s.sessions.single.name, isNull, reason: 'unlisted by default');
    });

    test('never carries an invite, token, owner or member id', () async {
      final net = await _host(lobby: Lobby.private, password: 'pw');
      final text = await _rawStatus(net.port);
      for (final secret in [ownerKey.memberId, ownerToken, _inviteHash, secretHash(ownerToken), 'pw']) {
        expect(text, isNot(contains(secret)));
      }
      expect(text, contains('"t":"status"'));
    });

    test('is rate-limited for all askers together', () async {
      final net = await _host(settings: const NetSettings(
          handshakeTimeout: Duration(seconds: 3), statusAnswersPerSecond: 0.01, statusAnswerBurst: 2, maxUnjoinedPerAddress: 8));
      await _status(net);
      await _status(net);
      await expectLater(_status(net), throwsA(isA<AddressJoinError>().having((e) => e.reason, 'reason', AddressJoinError.busy)));
    });

    test('nothing listening, or something that is not a C.A.W host, is a clean error', () async {
      final free = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final port = free.port;
      await free.close();
      await expectLater(queryHostStatus(HostAddress('127.0.0.1', port), settings: _fast),
          throwsA(isA<AddressJoinError>().having((e) => e.reason, 'reason', AddressJoinError.unreachable)));
      final junk = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(junk.close);
      junk.listen((s) => s.add([1, 2, 3]));
      await expectLater(queryHostStatus(HostAddress('127.0.0.1', junk.port), settings: _fast), throwsA(isA<AddressJoinError>()));
    });

    test('malformed answers are refused', () {
      const fp = 'x';
      expect(parseStatusMessage('{"t":"status","v":1}', fp), isNull);
      final good = '{"t":"status","v":1,"app":"1","protocol":"1.0","fileVersion":1,"schema":"${'a' * 64}","sessions":[]}';
      expect(parseStatusMessage(good, fp), isNotNull);
      expect(parseStatusMessage(good.replaceFirst('"sessions":[]', '"sessions":[{"access":"open","session":"a/b"}]'), fp), isNull);
      expect(parseStatusMessage(good.replaceFirst('"sessions":[]', '"sessions":[{"access":"root"}]'), fp), isNull);
      expect(parseStatusMessage(good.replaceFirst('"sessions":[]', '"sessions":[${List.filled(9, '{"access":"open"}').join(',')}]'), fp),
          isNull);
      final named = parseStatusMessage(good.replaceFirst('"sessions":[]', '"sessions":[{"access":"open","name":"a\\u202eb\\u0000c"}]'), fp)!;
      expect(named.sessions.single.name, 'abc', reason: 'direction and control characters stripped');
      expect(parseStatusMessage('x' * 5000, fp), isNull);
    });
  });

  test('saved servers: trust on first use, a changed key, bounds', () {
    final k = KnownHosts();
    final a = HostAddress('jam.example.org', 7420);
    expect(k.check(a, 'a' * 64), HostTrust.firstUse);
    k.trust(a, 'a' * 64, name: 'Jam');
    expect(k.check(a, 'a' * 64), HostTrust.trusted);
    expect(k.check(a, 'b' * 64), HostTrust.changed);
    expect(k.check(HostAddress('jam.example.org', 7421), 'a' * 64), HostTrust.firstUse, reason: 'per address and port');
    final back = KnownHosts.fromJson(k.toJson());
    expect(back[a]!.name, 'Jam');
    expect(back.check(a, 'a' * 64), HostTrust.trusted);
    final hostile = KnownHosts.fromJson({
      'v': 1,
      'hosts': [
        {'address': 'bad host', 'fingerprint': 'a' * 64, 'seen': 1},
        {'address': 'x.org', 'fingerprint': 'nothex', 'seen': 1},
        for (var i = 0; i < 100; i++) {'address': 'h$i.org', 'fingerprint': 'c' * 64, 'seen': i},
      ],
    });
    expect(hostile.all.length, KnownHosts.maxHosts);
    expect(hostile.all.first.address.host, 'h99.org', reason: 'newest kept');
    expect(KnownHosts.fromJson('junk').all, isEmpty);
  });

  group('the live link', () {
    late Directory dir;
    setUp(() => dir = Directory.systemTemp.createTempSync('caw_address_join_'));
    tearDown(() => dir.deleteSync(recursive: true));

    LiveCollabLink device(String name, {CrossNetworkEnv? env, NetworkSettingsStore? store}) {
      final discovery = FakeDiscovery();
      final base = Directory('${dir.path}/$name')..createSync();
      final link = LiveCollabLink(
          hosting: SessionHosting(service: FakeService(), discovery: discovery, dataDir: Directory('${base.path}/hosted'), crossEnv: env),
          discovery: discovery,
          identity: () => CollabIdentity.open(base: base),
          cacheRoot: Directory('${base.path}/cache'),
          appVersion: '1.1.4-test',
          net: _fast,
          networkStore: store ?? NetworkSettingsStore(base),
          network: CrossNetworkSettings(seamlessSwitching: false));
      addTearDown(link.dispose);
      return link;
    }

    test('join by address with trust on first use; a changed key is refused until trusted again', () async {
      var addresses = [InternetAddress('192.168.7.7')];
      final host = device('host', env: CrossNetworkEnv(interfaces: () async => addresses));
      await host.host(HostDraft(name: 'Open jam', lobby: Lobby.public));
      final port = host.hosting.port!;
      final kim = device('kim');

      final check = await kim.checkAddress('127.0.0.1:$port');
      expect(check.trust, HostTrust.firstUse);
      expect(check.versionProblem, isNull);
      expect(check.status.sessions.single.access, HostAccess.open);
      expect(check.status.sessions.single.name, 'Open jam', reason: 'asked from this device\'s own network');
      await expectLater(kim.joinAddress(check, name: 'Kim'), throwsA(isA<CollabLinkError>()), reason: 'not trusted yet');
      expect(kim.phase, SessionPhase.idle);

      await kim.trustHost(check);
      expect((await kim.checkAddress('127.0.0.1:$port')).trust, HostTrust.trusted);
      await kim.joinAddress(check, name: 'Kim');
      expect(kim.phase, SessionPhase.joined);
      expect((await kim.savedHosts()).single.name, 'Open jam');
      expect(kim.hostCandidates, [InviteCandidate(InviteCandidateKind.lan, '127.0.0.1', port)]);

      // The host's addresses change: the member hears it over its live link.
      addresses = [InternetAddress('10.9.9.9')];
      await host.networkChanged();
      await until(() => kim.hostCandidates.any((c) => c.host == '10.9.9.9'), what: 'the announcement at the member');
      await kim.leave();

      // Another key at the same address (a new host, or someone in the middle): refused until the user trusts it.
      final store = NetworkSettingsStore(Directory('${dir.path}/kim'));
      final known = await store.loadServers();
      known.trust(check.address, 'e' * 64);
      await store.saveServers(known);
      final kim2 = device('kim2', store: store);
      final again = await kim2.checkAddress('127.0.0.1:$port');
      expect(again.trust, HostTrust.changed);
      await expectLater(kim2.joinAddress(again, name: 'Kim'),
          throwsA(isA<CollabLinkError>().having((e) => e.message, 'message', contains('key changed'))));
      expect(kim2.phase, SessionPhase.idle);
      await kim2.trustHost(again);
      await kim2.joinAddress(again, name: 'Kim');
      expect(kim2.phase, SessionPhase.joined);
    });

    test('an invite-only session by address asks for an invite; a password session needs its password', () async {
      final host = device('host');
      await host.host(HostDraft(lobby: Lobby.private, password: 'correct horse battery staple'));
      final kim = device('kim');
      final check = await kim.checkAddress('127.0.0.1:${host.hosting.port}');
      await kim.trustHost(check);
      expect(check.status.sessions.single.access, HostAccess.password);
      await expectLater(kim.joinAddress(check, name: 'Kim'), throwsA(isA<CollabLinkError>()));
      // The transport lets the device in; the host core then refuses the password and the join ends at once.
      await kim.joinAddress(check, name: 'Kim', password: 'wrong');
      await until(() => kim.phase == SessionPhase.idle, what: 'the wrong password refused');
      expect(kim.problem, 'The password is wrong.');
      await kim.joinAddress(check, name: 'Kim', password: 'correct horse battery staple');
      await until(() => kim.songClient?.joined ?? false, what: 'welcomed with the right password');
      expect(kim.phase, SessionPhase.joined);
    });
  });
}
