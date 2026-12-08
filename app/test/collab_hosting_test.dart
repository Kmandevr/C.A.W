// The in-app host (lib/model/collab/hosting.dart) with fake host-service and discovery platforms and a real
// collab isolate on localhost sockets: start brings up the host, then the service, then the advertisement; the
// owner's device joins over TLS; stop tears all three down and closes the port; a host that can't listen starts
// nothing else; the notification's Stop button stops hosting; nothing secret is advertised; the roster reports
// grants, and a revoked invite admits no one.
import 'dart:async';
import 'dart:io';

import 'package:caw/model/collab/hosting.dart';
import 'package:caw/platform/nsd.dart';
import 'package:caw/platform/session_host_service.dart';
import 'package:caw_collab/caw_collab.dart';
import 'package:flutter_test/flutter_test.dart';

const _ownerToken = 'hosting-owner-token-0123456789abcdefghij';
const _hostApp = '1.1.4-alpha.1';
const _fileVersion = 9;

class FakeService implements SessionHostService {
  final calls = <String>[];
  final shows = <(String, int)>[];
  bool allow = true;
  final stops = StreamController<void>.broadcast();

  @override
  Future<bool> show({required String name, required int members}) async {
    calls.add('show');
    shows.add((name, members));
    return allow;
  }

  @override
  Future<void> hide() async => calls.add('hide');

  @override
  Stream<void> get stopRequests => stops.stream;
}

class FakeDiscovery implements LanDiscovery {
  final calls = <String>[];
  String? wifi;

  @override
  Future<String?> lanAddress() async => wifi;

  final adverts = <SessionAdvert>[];

  @override
  Future<bool> register(SessionAdvert advert) async {
    calls.add('register');
    adverts.add(advert);
    return true;
  }

  @override
  Future<void> unregister() async => calls.add('unregister');
  @override
  Future<bool> startDiscovery() async => false;
  @override
  Future<void> stopDiscovery() async {}
  @override
  Stream<List<DiscoveredSession>> get sessions => const Stream.empty();
  @override
  List<DiscoveredSession> get current => const [];
}

Future<void> until(bool Function() f, {Duration within = const Duration(seconds: 10), String what = 'condition'}) async {
  final end = DateTime.now().add(within);
  while (!f()) {
    if (DateTime.now().isAfter(end)) fail('timed out waiting for $what');
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}

Future<bool> listening(int port) async {
  try {
    final s = await Socket.connect(InternetAddress.loopbackIPv4, port, timeout: const Duration(seconds: 2));
    s.destroy();
    return true;
  } on SocketException {
    return false;
  }
}

void main() {
  late Directory dir;
  late HostCertificate cert;
  late DeviceKey ownerKey;
  late FakeService service;
  late FakeDiscovery discovery;
  late SessionHosting hosting;
  final inviteSecret = randomSecret();

  setUpAll(() async {
    cert = HostCertificate.generate();
    ownerKey = await DeviceKey.generate();
  });

  setUp(() {
    dir = Directory.systemTemp.createTempSync('caw_hosting_');
    service = FakeService();
    discovery = FakeDiscovery();
    hosting = SessionHosting(service: service, discovery: discovery, dataDir: dir);
  });

  tearDown(() async {
    await hosting.stop();
    dir.deleteSync(recursive: true);
  });

  HostingRequest request({int port = 0, String? name = 'Song', bool advertise = true}) => HostingRequest(
      sessionId: 'sess-host-1',
      owner: ownerKey.memberId,
      ownerToken: _ownerToken,
      hostApp: _hostApp,
      fileVersion: _fileVersion,
      displayName: name,
      invites: {inviteSecretHash(inviteSecret): Role.collaborator},
      port: port,
      advertise: advertise);

  Future<SyncClient> joinAsOwner(int port) async {
    final client = SyncClient.create(
        schema: projectSchema,
        member: ownerKey.memberId,
        store: MemoryClientStore(),
        version: VersionInfo(
            appVersion: _hostApp,
            format: ProjectFormat(fileVersion: _fileVersion, schemaHash: projectSchema.hash),
            protocol: collabProtocol),
        token: _ownerToken);
    await NetClientLink.connect(
        addresses: ['127.0.0.1'], port: port, sessionId: 'sess-host-1', fingerprint: cert.fingerprint, key: ownerKey, client: client);
    return client;
  }

  test('start: the host listens, then the service shows, then the session is advertised; stop tears all down', () async {
    final states = <HostingState>[];
    hosting.changes.listen((_) => states.add(hosting.state));
    await hosting.start(request(), cert);
    expect(hosting.state, HostingState.running);
    final port = hosting.port!;
    expect(port, greaterThan(0));
    expect(await listening(port), isTrue);
    expect(service.calls, ['show']);
    expect(service.shows.single, ('Song', 0));
    expect(hosting.serviceRunning, isTrue);
    expect(discovery.calls, ['register']);
    expect(discovery.adverts.single.port, port);
    expect(discovery.adverts.single.displayName, 'Song');
    expect(hosting.advertised, isTrue);

    // The owner's own device joins the running host over TLS and is counted in the notification.
    final owner = await joinAsOwner(port);
    await until(() => owner.joined, what: 'the owner\'s welcome');
    await until(() => hosting.members == 1, what: 'the member count');
    await until(() => service.shows.last == ('Song', 1), what: 'the notification update');

    await hosting.stop();
    expect(hosting.state, HostingState.idle);
    expect(hosting.port, isNull);
    expect(discovery.calls, ['register', 'unregister']);
    expect(service.calls.last, 'hide');
    expect(hosting.serviceRunning, isFalse);
    expect(hosting.advertised, isFalse);
    expect(await listening(port), isFalse);
    expect(states, containsAllInOrder([HostingState.starting, HostingState.running, HostingState.stopping, HostingState.idle]));
    // The session's storage stays for a later restart.
    expect(Directory('${dir.path}${Platform.pathSeparator}sess-host-1').existsSync(), isTrue);
  });

  test('a restart recovers the stored session on the same port', () async {
    await hosting.start(request(), cert);
    final port = hosting.port!;
    await hosting.stop();
    await hosting.start(request(port: port), cert);
    expect(hosting.port, port);
    final owner = await joinAsOwner(port);
    await until(() => owner.joined, what: 'the owner\'s welcome after a restart');
  });

  test('a restart applies the request\'s lobby, password and invites over the stored ones', () async {
    final second = randomSecret();
    await hosting.start(
        HostingRequest(
            sessionId: 'sess-host-1', owner: ownerKey.memberId, ownerToken: _ownerToken, hostApp: _hostApp,
            fileVersion: _fileVersion, displayName: 'Song', lobby: Lobby.public,
            invites: {inviteSecretHash(inviteSecret): Role.collaborator, inviteSecretHash(second): Role.viewer}),
        cert);
    final port = hosting.port!;
    await hosting.stop();
    // The restart asks for a private lobby with a password and only the first invite.
    final pw = PasswordHash.create('door', iterations: PasswordHash.minIterations);
    await hosting.start(
        HostingRequest(
            sessionId: 'sess-host-1', owner: ownerKey.memberId, ownerToken: _ownerToken, hostApp: _hostApp,
            fileVersion: _fileVersion, displayName: 'Song', lobby: Lobby.private, password: pw, port: port,
            invites: {inviteSecretHash(inviteSecret): Role.collaborator, inviteSecretHash(randomSecret()): Role.viewer}),
        cert);
    // The revoked invite is refused at the door.
    final key = await DeviceKey.generate();
    final client = SyncClient.create(
        schema: projectSchema, member: key.memberId, store: MemoryClientStore(),
        version: VersionInfo(
            appVersion: _hostApp, format: ProjectFormat(fileVersion: _fileVersion, schemaHash: projectSchema.hash), protocol: collabProtocol),
        invite: second);
    await expectLater(
        NetClientLink.connect(
            addresses: ['127.0.0.1'], port: port, sessionId: 'sess-host-1', fingerprint: cert.fingerprint, key: key,
            client: client, inviteSecret: second),
        throwsA(isA<NetJoinError>()));
    // A new invite is added to the running session instead.
    expect(await hosting.addInvite('not-a-hash'), isFalse);
    expect(await hosting.addInvite(inviteSecretHash(second)), isTrue);
    expect(await hosting.addInvite(inviteSecretHash(second)), isFalse, reason: 'already there');
    await hosting.stop();
    // What was applied is stored, so a later recovery has it too.
    final stored = HostCore.recover(
        schema: projectSchema, storage: FileHostStorage(Directory('${dir.path}${Platform.pathSeparator}sess-host-1')),
        outbox: MemoryHostTransport().outboxFor('sess-host-1'));
    expect(stored.config.lobby, Lobby.private);
    expect(stored.config.password?.encoded, pw.encoded);
    expect(stored.config.invites.keys.toSet(), {inviteSecretHash(inviteSecret), inviteSecretHash(second)},
        reason: 'only stored invites the request still names stay, and the one added with addInvite');
    stored.storage.wal.close();
  });

  test('an invite added live survives a restart and a host rebuild, and a used-up one never comes back', () async {
    final live = randomSecret();
    await hosting.start(request(), cert);
    expect(await hosting.addInvite(inviteSecretHash(live)), isTrue);
    expect(hosting.addedInvites('sess-host-1').keys, [inviteSecretHash(live)]);
    final port = hosting.port!;
    await hosting.stop();
    // The restart's request doesn't name it, yet it was added on this session's behalf: it stays.
    await hosting.start(request(port: port), cert);
    Future<SyncClient> knockWith(String secret) async {
      final key = await DeviceKey.generate();
      final client = SyncClient.create(
          schema: projectSchema, member: key.memberId, store: MemoryClientStore(),
          version: VersionInfo(
              appVersion: _hostApp, format: ProjectFormat(fileVersion: _fileVersion, schemaHash: projectSchema.hash), protocol: collabProtocol),
          invite: secret);
      final link = NetClientLink.connect(
          addresses: ['127.0.0.1'], port: port, sessionId: 'sess-host-1', fingerprint: cert.fingerprint, key: key,
          client: client, inviteSecret: secret);
      await until(() => hosting.knocks.isNotEmpty, what: 'the knock');
      hosting.admit(hosting.knocks.single.id);
      await link;
      await until(() => client.joined, what: 'the welcome');
      return client;
    }

    await knockWith(live);  // its one use
    await hosting.stop();
    // Named outright in the next request, the used-up invite is still not revived.
    await hosting.start(
        HostingRequest(
            sessionId: 'sess-host-1', owner: ownerKey.memberId, ownerToken: _ownerToken, hostApp: _hostApp,
            fileVersion: _fileVersion, port: port,
            invites: {inviteSecretHash(inviteSecret): Role.collaborator, inviteSecretHash(live): Role.collaborator}),
        cert);
    final key = await DeviceKey.generate();
    await expectLater(
        NetClientLink.connect(
            addresses: ['127.0.0.1'], port: port, sessionId: 'sess-host-1', fingerprint: cert.fingerprint, key: key,
            client: SyncClient.create(
                schema: projectSchema, member: key.memberId, store: MemoryClientStore(),
                version: VersionInfo(
                    appVersion: _hostApp, format: ProjectFormat(fileVersion: _fileVersion, schemaHash: projectSchema.hash),
                    protocol: collabProtocol),
                invite: live),
            inviteSecret: live),
        throwsA(isA<NetJoinError>()));
    await hosting.stop();
    final stored = HostCore.recover(
        schema: projectSchema, storage: FileHostStorage(Directory('${dir.path}${Platform.pathSeparator}sess-host-1')),
        outbox: MemoryHostTransport().outboxFor('sess-host-1'));
    expect(stored.config.invites.keys, [inviteSecretHash(inviteSecret)]);
    stored.storage.wal.close();
  });

  test('the host binds to the Wi-Fi address when the platform knows it, or to the one asked, never a public one', () async {
    expect(hosting.bindAddress, isNull);
    discovery.wifi = '127.0.0.1';
    await hosting.start(request(), cert);
    expect(hosting.bindAddress, '127.0.0.1');
    final owner = await joinAsOwner(hosting.port!);
    await until(() => owner.joined, what: 'the owner\'s welcome on the bound address');
    await hosting.stop();
    expect(hosting.bindAddress, isNull);
    discovery.wifi = null;
    await hosting.start(request(), cert);
    expect(hosting.bindAddress, '0.0.0.0', reason: 'every IPv4 interface, LAN peers only');
    await hosting.stop();
    discovery.wifi = '8.8.8.8';
    await expectLater(hosting.start(request(), cert), throwsA(isA<HostingError>()));
    discovery.wifi = null;
    await expectLater(
        hosting.start(
            HostingRequest(
                sessionId: 'sess-host-1', owner: ownerKey.memberId, ownerToken: _ownerToken, hostApp: _hostApp,
                fileVersion: _fileVersion, displayName: 'Song', bindAddress: '203.0.113.5'),
            cert),
        throwsA(isA<HostingError>()));
    expect(service.calls, ['show', 'hide', 'show', 'hide']);
  });

  test('where every interface is not allowed (Android), hosting needs a Wi-Fi or Ethernet address', () async {
    final phone = SessionHosting(service: service, discovery: discovery, dataDir: dir, allowAnyInterface: false);
    addTearDown(phone.stop);
    expect(SessionHosting(service: service, discovery: discovery, dataDir: dir).allowAnyInterface, isTrue,
        reason: 'desktop and tests keep every interface as the fallback');
    // Mobile data, a VPN or a hotspot: no Wi-Fi or Ethernet address, so no host at all.
    discovery.wifi = null;
    await expectLater(phone.start(request(), cert),
        throwsA(isA<HostingError>().having((e) => e.message, 'message', contains('Wi-Fi'))));
    expect(phone.state, HostingState.idle);
    expect(service.calls, isEmpty);
    expect(discovery.calls, isEmpty);
    // Nor by asking for every interface outright.
    await expectLater(
        phone.start(
            HostingRequest(
                sessionId: 'sess-host-1', owner: ownerKey.memberId, ownerToken: _ownerToken, hostApp: _hostApp,
                fileVersion: _fileVersion, bindAddress: '0.0.0.0'),
            cert),
        throwsA(isA<HostingError>()));
    // On Wi-Fi it hosts there.
    discovery.wifi = '127.0.0.1';
    await phone.start(request(), cert);
    expect(phone.bindAddress, '127.0.0.1');
    await phone.stop();
  });

  test('off the local network (any policy but lan) a phone hosts without Wi-Fi, on every interface', () async {
    final phone = SessionHosting(service: service, discovery: discovery, dataDir: dir, allowAnyInterface: false);
    addTearDown(phone.stop);
    expect(request().admission, NetAdmission.lan, reason: 'the default until the owner chooses otherwise');
    discovery.wifi = '127.0.0.1';
    for (final policy in [NetAdmission.internetInvited, NetAdmission.internetOpen]) {
      await phone.start(
          HostingRequest(
              sessionId: 'sess-host-1', owner: ownerKey.memberId, ownerToken: _ownerToken, hostApp: _hostApp,
              fileVersion: _fileVersion, displayName: 'Song', admission: policy, advertise: false,
              invites: {inviteSecretHash(inviteSecret): Role.collaborator}),
          cert);
      expect(phone.bindAddress, '0.0.0.0', reason: '$policy: every interface, mobile data included, even with Wi-Fi known');
      final owner = await joinAsOwner(phone.port!);
      await until(() => owner.joined, what: 'the owner\'s welcome ($policy)');
      await phone.stop();
    }
    discovery.wifi = null;
    await phone.start(
        HostingRequest(
            sessionId: 'sess-host-1', owner: ownerKey.memberId, ownerToken: _ownerToken, hostApp: _hostApp,
            fileVersion: _fileVersion, admission: NetAdmission.internetInvited, advertise: false,
            invites: {inviteSecretHash(inviteSecret): Role.collaborator}),
        cert);
    expect(phone.state, HostingState.running, reason: 'no Wi-Fi needed');
    await phone.stop();
  });

  test('the collab isolate\'s host honours the controller\'s new-connection limits', () async {
    final strict = SessionHosting(
        service: service, discovery: discovery, dataDir: dir,
        netSettings: const NetSettings(newLanConnectionBurst: 1, newLanConnectionsPerSecond: 0.001, connectTimeout: Duration(seconds: 7)));
    addTearDown(strict.stop);
    discovery.wifi = '127.0.0.1';
    await strict.start(request(advertise: false), cert);
    final first = await Socket.connect(InternetAddress.loopbackIPv4, strict.port!);
    var secondClosed = false;
    final second = await Socket.connect(InternetAddress.loopbackIPv4, strict.port!);
    second.listen((_) {}, onDone: () => secondClosed = true, onError: (Object _) => secondClosed = true);
    await until(() => secondClosed, what: 'the second connection closed past a LAN burst of 1');
    first.destroy();
    second.destroy();
    await strict.stop();
    // A forwarder listed in the controller's settings is off the network in the isolate: closed before TLS.
    final forwarded = SessionHosting(
        service: service, discovery: discovery, dataDir: dir, netSettings: const NetSettings(forwarders: ['127.0.0.1']));
    addTearDown(forwarded.stop);
    await forwarded.start(request(advertise: false), cert);
    var closed = false;
    final s = await Socket.connect(InternetAddress.loopbackIPv4, forwarded.port!);
    s.listen((_) {}, onDone: () => closed = true, onError: (Object _) => closed = true);
    await until(() => closed, what: 'the forwarder\'s connection closed under lan');
    s.destroy();
    await forwarded.stop();
  });

  test('a host that cannot listen starts neither the service nor the advertisement', () async {
    final taken = await ServerSocket.bind(InternetAddress.anyIPv4, 0);
    try {
      await expectLater(hosting.start(request(port: taken.port), cert), throwsA(isA<HostingError>()));
    } finally {
      await taken.close();
    }
    expect(hosting.state, HostingState.idle);
    expect(service.calls, isEmpty);
    expect(discovery.calls, isEmpty);
    // It can start again afterwards.
    await hosting.start(request(), cert);
    expect(hosting.state, HostingState.running);
  });

  test('a request with a session id that is not one (a path, empty, too long) is refused before any path use', () {
    for (final id in ['../evil', 'a/b', r'a\b', '', '.', 'x' * 65, 'sess 1', 'sess\u0000']) {
      expect(
          () => HostingRequest(
              sessionId: id, owner: ownerKey.memberId, ownerToken: _ownerToken, hostApp: _hostApp, fileVersion: _fileVersion),
          throwsArgumentError,
          reason: id);
    }
    expect(
        () => HostingRequest(sessionId: 'ok', owner: '../x', ownerToken: _ownerToken, hostApp: _hostApp, fileVersion: _fileVersion),
        throwsArgumentError);
    expect(
        () => HostingRequest(sessionId: 'ok', owner: ownerKey.memberId, ownerToken: 'short', hostApp: _hostApp, fileVersion: _fileVersion),
        throwsArgumentError);
    expect(dir.listSync(), isEmpty);
  });

  test('a second start while hosting is refused', () async {
    await hosting.start(request(), cert);
    await expectLater(hosting.start(request(), cert), throwsStateError);
  });

  test('the notification\'s Stop button stops hosting', () async {
    await hosting.start(request(), cert);
    final port = hosting.port!;
    service.stops.add(null);
    await until(() => hosting.state == HostingState.idle, what: 'the stop');
    expect(service.calls.last, 'hide');
    expect(discovery.calls.last, 'unregister');
    expect(await listening(port), isFalse);
  });

  test('without advertising, nothing is registered; a refused service leaves the host running in front', () async {
    service.allow = false;
    await hosting.start(request(advertise: false), cert);
    expect(hosting.state, HostingState.running);
    expect(hosting.serviceRunning, isFalse);
    expect(discovery.calls, isEmpty);
    await hosting.stop();
    expect(service.calls, ['show'], reason: 'a service that never ran is not hidden');
  });

  test('an invited device knocks and the owner admits it through the hosting controller', () async {
    await hosting.start(request(), cert);
    final key = await DeviceKey.generate();
    final client = SyncClient.create(
        schema: projectSchema,
        member: key.memberId,
        store: MemoryClientStore(),
        version: VersionInfo(
            appVersion: _hostApp,
            format: ProjectFormat(fileVersion: _fileVersion, schemaHash: projectSchema.hash),
            protocol: collabProtocol),
        invite: inviteSecret);
    final link = NetClientLink.connect(
        addresses: ['127.0.0.1'], port: hosting.port!, sessionId: 'sess-host-1', fingerprint: cert.fingerprint, key: key,
        client: client, inviteSecret: inviteSecret);
    await until(() => hosting.knocks.isNotEmpty, what: 'the knock');
    expect(hosting.knocks.single.member, key.memberId);
    hosting.admit(hosting.knocks.single.id);
    await link;
    await until(() => client.joined, what: 'the invited member\'s welcome');
    expect(hosting.knocks, isEmpty);
  });

  test('the roster reports each member\'s grants, member copies off strips the copy grant, and a revoked invite admits no one', () async {
    await hosting.start(
        HostingRequest(
            sessionId: 'sess-host-1', owner: ownerKey.memberId, ownerToken: _ownerToken, hostApp: _hostApp,
            fileVersion: _fileVersion, invites: {inviteSecretHash(inviteSecret): Role.collaborator}, memberCopies: MemberCopies.none, terms: 'reserved'),
        cert);
    final owner = await joinAsOwner(hosting.port!);
    await until(() => owner.joined, what: 'the owner joined');
    final key = await DeviceKey.generate();
    SyncClient member(String invite) => SyncClient.create(
        schema: projectSchema,
        member: key.memberId,
        store: MemoryClientStore(),
        version: VersionInfo(
            appVersion: _hostApp,
            format: ProjectFormat(fileVersion: _fileVersion, schemaHash: projectSchema.hash),
            protocol: collabProtocol),
        invite: invite);
    final kim = member(inviteSecret);
    final joining = NetClientLink.connect(
        addresses: ['127.0.0.1'], port: hosting.port!, sessionId: 'sess-host-1', fingerprint: cert.fingerprint, key: key,
        client: kim, inviteSecret: inviteSecret);
    await until(() => hosting.knocks.isNotEmpty, what: 'the knock');
    hosting.admit(hosting.knocks.single.id);
    await joining;
    await until(() => kim.joined, what: 'kim joined');
    expect(kim.grants.map((g) => g.capability), isNot(contains(Capability.renderExport)));
    expect(kim.terms, 'reserved', reason: 'the welcome carries the host\'s own terms');
    expect(kim.copies, MemberCopies.none);
    await until(() => hosting.roster.length == 2 && hosting.roster.every((m) => m.connected), what: 'the roster');
    final k = hosting.roster.firstWhere((m) => m.id == key.memberId);
    expect(k.grants.map((g) => g.capability), contains(Capability.editContent));
    expect(hosting.roster.firstWhere((m) => m.id == ownerKey.memberId).grants.map((g) => g.capability),
        contains(Capability.renderExport));

    // A revoked invite is gone at the host: a device knocking with it is refused before it reaches the door.
    final later = randomSecret();
    expect(await hosting.addInvite(inviteSecretHash(later)), isTrue);
    expect(await hosting.revokeInvite(inviteSecretHash(later)), isTrue);
    expect(await hosting.revokeInvite(inviteSecretHash(later)), isFalse, reason: 'already gone');
    expect(hosting.addedInvites('sess-host-1'), isEmpty);
    final other = await DeviceKey.generate();
    final sam = SyncClient.create(
        schema: projectSchema,
        member: other.memberId,
        store: MemoryClientStore(),
        version: VersionInfo(
            appVersion: _hostApp,
            format: ProjectFormat(fileVersion: _fileVersion, schemaHash: projectSchema.hash),
            protocol: collabProtocol),
        invite: later);
    await expectLater(
        NetClientLink.connect(
            addresses: ['127.0.0.1'], port: hosting.port!, sessionId: 'sess-host-1', fingerprint: cert.fingerprint,
            key: other, client: sam, inviteSecret: later),
        throwsA(isA<NetJoinError>()));
    expect(hosting.knocks, isEmpty);
  });

  test('revoking an invite refuses the knock already waiting with it', () async {
    await hosting.start(request(), cert);
    final key = await DeviceKey.generate();
    final client = SyncClient.create(
        schema: projectSchema,
        member: key.memberId,
        store: MemoryClientStore(),
        version: VersionInfo(
            appVersion: _hostApp,
            format: ProjectFormat(fileVersion: _fileVersion, schemaHash: projectSchema.hash),
            protocol: collabProtocol),
        invite: inviteSecret);
    final joining = NetClientLink.connect(
        addresses: ['127.0.0.1'], port: hosting.port!, sessionId: 'sess-host-1', fingerprint: cert.fingerprint, key: key,
        client: client, inviteSecret: inviteSecret);
    final refused = expectLater(joining, throwsA(isA<NetJoinError>()));
    await until(() => hosting.knocks.isNotEmpty, what: 'the knock');
    expect(await hosting.revokeInvite(inviteSecretHash(inviteSecret)), isTrue);
    await refused;
    await until(() => hosting.knocks.isEmpty, what: 'the knock gone from the door');
    expect(client.joined, isFalse);
  });

  test('without a name the host chose, the session is advertised and shown under a generic one', () async {
    await hosting.start(request(name: null), cert);
    expect(discovery.adverts.single.displayName, 'C.A.W session');
    expect(service.shows.single.$1, 'C.A.W session');
  });

  test('nothing secret is advertised', () async {
    await hosting.start(request(name: 'Song'), cert);
    final advert = discovery.adverts.single;
    final sent = '${advert.toChannel()}';
    for (final secret in [_ownerToken, inviteSecret, inviteSecretHash(inviteSecret), 'sess-host-1', cert.fingerprint,
        cert.fingerprint.substring(0, 8)]) {
      expect(sent.contains(secret), isFalse, reason: 'the advertisement carries $secret');
    }
  });
}
