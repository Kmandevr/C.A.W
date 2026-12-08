// caw_collab's reach across networks: version 2 invites with typed candidates (and version 1 still read), the
// member's candidate race to the pinned TLS handshake, the host's dual-stack listener, its admission policies per
// address class, and its global limit on new connections.
import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:caw_collab/caw_collab.dart';
import 'package:flutter_test/flutter_test.dart';

import 'collab_host_fixture.dart';

const _fast = NetSettings(
  handshakeTimeout: Duration(seconds: 3),
  idleTimeout: Duration(seconds: 5),
  pingInterval: Duration(milliseconds: 200),
  knockTimeout: Duration(seconds: 3),
  maxHostInboundBytes: 256 * 1024,
  maxUnjoinedPerAddress: 8,
);

late HostCertificate cert;
late DeviceKey ownerKey;

Future<NetHost> _host(
    {Lobby lobby = Lobby.public,
    String? password,
    Map<String, Role> invites = const {},
    NetAdmission admission = NetAdmission.internetOpen,
    NetAddressClass Function(InternetAddress)? classify,
    Object? address,
    HostCertificate? certificate,
    NetSettings settings = _fast}) async {
  useTestFloor();
  final net = NetHost(
      certificate: certificate ?? cert, address: address ?? InternetAddress.loopbackIPv4, settings: settings, admission: admission,
      classify: classify);
  final cfg = SessionConfig(
      sessionId: 'sess1', owner: ownerKey.memberId, hostApp: appVersion, fileVersion: 7, lobby: lobby,
      password: password == null ? null : PasswordHash.create(password, iterations: 50),
      invites: {for (final e in invites.entries) e.key: Invite(role: e.value, usesLeft: 5)});
  net.attach(
      'sess1',
      HostCore.create(
          config: cfg, schema: hostSchema, storage: MemoryHostStorage(), outbox: net.outboxFor('sess1'), ownerToken: ownerToken,
          passwordCheck: inlineCheck));
  await net.start();
  return net;
}

SyncClient _client(DeviceKey key, {String? invite, String? password}) => SyncClient.create(
    schema: hostSchema, member: key.memberId, store: MemoryClientStore(), version: goodVersion(), invite: invite, password: password,
    token: key == ownerKey ? ownerToken : null);

Future<void> until(bool Function() f, {Duration within = const Duration(seconds: 5), String what = 'condition'}) async {
  final end = DateTime.now().add(within);
  while (!f()) {
    if (DateTime.now().isAfter(end)) fail('timed out waiting for $what');
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

/// A TCP listener that accepts and never answers (a slow or black-holed address); [open] counts live connections.
class _Silent {
  _Silent._(this.server) {
    server.listen((s) {
      open++;
      s.listen((_) {}, onDone: () {
        open--;
        s.destroy();
      }, onError: (Object _) => open--);
    });
  }
  final ServerSocket server;
  int open = 0;
  static Future<_Silent> start() async => _Silent._(await ServerSocket.bind(InternetAddress.loopbackIPv4, 0));
  int get port => server.port;
}

/// A plain TCP connection to [port] that sends nothing; [closed] turns true when the host closes it.
class _Quiet {
  _Quiet._(this.socket) {
    socket.listen((_) {}, onDone: () => closed = true, onError: (Object _) => closed = true);
  }
  final Socket socket;
  bool closed = false;
  static Future<_Quiet> open(int port) async => _Quiet._(await Socket.connect(InternetAddress.loopbackIPv4, port));
}

/// A port on localhost where nothing listens.
Future<int> _deadPort() async {
  final s = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  final p = s.port;
  await s.close();
  return p;
}

InviteCandidate _lan(int port) => InviteCandidate(InviteCandidateKind.lan, '127.0.0.1', port);

/// What [f] gives, or the error it throws.
Future<Object?> _error(Future<Object?> f) async {
  try {
    return await f;
  } catch (e) {
    return e;
  }
}

void main() {
  setUpAll(() async {
    cert = HostCertificate.generate();
    ownerKey = await DeviceKey.generate();
  });

  group('invites, version 2', () {
    final fp = 'ab' * 32;
    InviteLink v2(List<InviteCandidate> c) => InviteLink.create(candidates: c, sessionId: 'sess1', fingerprint: fp, random: Random(4));

    test('typed candidates with their own ports round-trip, beyond version 1\'s four addresses', () {
      final c = [
        InviteCandidate(InviteCandidateKind.lan, '192.168.1.20', 47100),
        InviteCandidate(InviteCandidateKind.v6, '2001:db8::7', 47100),
        InviteCandidate(InviteCandidateKind.ext, '203.0.113.9', 51000),
        InviteCandidate(InviteCandidateKind.ext, 'studio.example.org', 443),
        InviteCandidate(InviteCandidateKind.relay, 'relay.example.net', 8443),
        for (var i = 0; i < 6; i++) InviteCandidate(InviteCandidateKind.lan, '10.0.0.${i + 1}', 47100),
      ];
      final i = v2(c);
      final s = i.encode();
      expect(s, startsWith('caw://join?v=2&'));
      expect(s, contains('c=lan:192.168.1.20:47100,v6:2001:db8::7:47100,ext:203.0.113.9:51000'));
      final p = InviteLink.parse(s);
      expect(p.candidates, c);
      expect(p.secret, i.secret);
      expect(p.fingerprint, fp);
      expect(p.port, 47100, reason: 'the first candidate\'s');
      expect(p.addresses.first, '192.168.1.20');
      expect(i.toString(), isNot(contains(i.secret)));
    });

    test('an invite that fits version 1 is still written as version 1, so older builds can join', () {
      final i = v2([InviteCandidate(InviteCandidateKind.lan, '192.168.1.20', 47100), InviteCandidate(InviteCandidateKind.v6, '2001:db8::7', 47100)]);
      expect(i.encode(), startsWith('caw://join?v=1&'));
      expect(InviteLink.parse(i.encode()).candidates, i.candidates);
      // A kind version 1 would not infer, another port, or a relay needs version 2.
      expect(v2([InviteCandidate(InviteCandidateKind.ext, '192.168.1.20', 47100)]).encode(), startsWith('caw://join?v=2&'));
      expect(v2([_lan(1), _lan(2)].map((c) => InviteCandidate(c.kind, '10.0.0.1', c.port)).toList()).encode(), startsWith('caw://join?v=2&'));
      expect(v2([InviteCandidate(InviteCandidateKind.relay, 'r.example.net', 1)]).encode(), startsWith('caw://join?v=2&'));
    });

    test('a version 1 string parses, its kinds inferred from the addresses', () {
      final secret = 'A' * 22, f = 'A' * 43;
      final p = InviteLink.parse('caw://join?v=1&s=sess1&a=192.168.1.20,100.64.1.2,2001:db8::1,8.8.8.8&p=47100&k=$secret&f=$f');
      expect(p.candidates.map((c) => c.kind), [InviteCandidateKind.lan, InviteCandidateKind.ext, InviteCandidateKind.v6, InviteCandidateKind.ext],
          reason: 'shared address space is not a local network');
      expect(p.candidates.every((c) => c.port == 47100), isTrue);
      expect(InviteCandidate.inferKind('my-pc.local'), InviteCandidateKind.ext);
      expect(InviteCandidate.inferKind('fd00::1'), InviteCandidateKind.v6, reason: 'a unique local address may be an overlay network\'s');
    });

    test('unknown candidate kinds are skipped, but one known one is needed', () {
      final good = v2([InviteCandidate(InviteCandidateKind.relay, 'r.example.net', 9)]).encode();
      final p = InviteLink.parse(good.replaceFirst('c=', 'c=turn:t.example.net:3478,'));
      expect(p.candidates.single.kind, InviteCandidateKind.relay);
      expect(() => InviteLink.parse(good.replaceFirst(RegExp('c=[^&]*'), 'c=turn:t.example.net:3478')), throwsA(isA<InviteFormatError>()));
    });

    test('malformed or oversized version 2 strings are refused with InviteFormatError only', () {
      final good = v2([InviteCandidate(InviteCandidateKind.relay, 'r.example.net', 9)]).encode();
      String c(String v) => good.replaceFirst(RegExp('c=[^&]*'), 'c=$v');
      final bad = <String, String>{
        'too many candidates': c([for (var i = 0; i < 17; i++) 'lan:10.0.0.${i + 1}:1'].join(',')),
        'a repeated candidate': c('lan:10.0.0.1:1,lan:10.0.0.1:1'),
        'no port': c('lan:10.0.0.1'),
        'empty port': c('lan:10.0.0.1:'),
        'port zero': c('lan:10.0.0.1:0'),
        'port too big': c('lan:10.0.0.1:70000'),
        'no host': c('lan::1'),
        'no kind': c(':10.0.0.1:1'),
        'a bad host': c('ext:-bad.host:1'),
        'an IPv6 zone': c('lan:fe80::1%eth0:1'),
        'a kind too long': c('verylongkind:10.0.0.1:1'),
        'an empty candidate': c('lan:10.0.0.1:1,'),
        'version 1 fields in version 2': '$good&a=10.0.0.1',
        'a port field in version 2': '$good&p=1',
        'too many fields': '$good&t=x&t=y&t=z',
        'over the length limit': c([for (var i = 0; i < 16; i++) 'ext:${'a' * 60}.${'b' * 60}.${'c' * 60}.example:1'].join(',')),
        'no version': good.replaceFirst('v=2&', ''),
      };
      for (final e in bad.entries) {
        expect(() => InviteLink.parse(e.value), throwsA(isA<InviteFormatError>()), reason: e.key);
      }
      expect(() => InviteLink.create(candidates: [for (var i = 0; i < 17; i++) _lan(i + 1)], sessionId: 's', fingerprint: fp),
          throwsArgumentError);
      expect(() => InviteLink.create(candidates: [_lan(1)], addresses: ['10.0.0.1'], sessionId: 's', fingerprint: fp), throwsArgumentError);
      expect(() => InviteCandidate(InviteCandidateKind.lan, '10.0.0.1', 0), throwsArgumentError);
      final rnd = Random(11);
      for (var i = 0; i < 500; i++) {
        final chars = good.split('');
        for (var j = 0; j < 3; j++) {
          chars[rnd.nextInt(chars.length)] = String.fromCharCode(32 + rnd.nextInt(95));
        }
        try {
          InviteLink.parse(chars.join());
        } on InviteFormatError {
          // expected for most
        }
      }
    });

    test('candidates are tried local network first, then IPv6, outside and relay, each kind in the order given', () {
      final c = [
        InviteCandidate(InviteCandidateKind.relay, 'r', 1),
        InviteCandidate(InviteCandidateKind.ext, 'e1', 1),
        InviteCandidate(InviteCandidateKind.lan, '10.0.0.2', 1),
        InviteCandidate(InviteCandidateKind.ext, 'e2', 1),
        InviteCandidate(InviteCandidateKind.v6, '2001:db8::1', 1),
        InviteCandidate(InviteCandidateKind.lan, '10.0.0.1', 1),
      ];
      expect(netCandidateOrder(c).map((x) => x.host), ['10.0.0.2', '10.0.0.1', '2001:db8::1', 'e1', 'e2', 'r']);
    });
  });

  group('the candidate race', () {
    test('a black-holed first candidate costs one stagger, not a handshake timeout, and is closed once another wins', () async {
      final net = await _host();
      final silent = await _Silent.start();
      final sw = Stopwatch()..start();
      final link = await NetClientLink.connect(
          candidates: [_lan(silent.port), _lan(net.port)], sessionId: 'sess1', fingerprint: cert.fingerprint, key: ownerKey,
          client: _client(ownerKey), settings: _fast);
      expect(sw.elapsed, lessThan(const Duration(milliseconds: 1500)), reason: 'the second starts 250 ms after the first');
      expect(sw.elapsed, greaterThanOrEqualTo(const Duration(milliseconds: 240)));
      expect(link.via.port, net.port);
      await until(() => silent.open == 0, what: 'the losing attempt closed');
      link.close();
      await net.stop();
      await silent.server.close();
    });

    test('a refused first candidate starts the next at once', () async {
      final net = await _host();
      final sw = Stopwatch()..start();
      final link = await NetClientLink.connect(
          candidates: [_lan(await _deadPort()), _lan(net.port)], sessionId: 'sess1', fingerprint: cert.fingerprint, key: ownerKey,
          client: _client(ownerKey), settings: const NetSettings(attemptDelay: Duration(seconds: 2)));
      expect(sw.elapsed, lessThan(const Duration(seconds: 1)));
      expect(link.via.port, net.port);
      link.close();
      await net.stop();
    });

    test('a host with another certificate loses the race; nothing is sent to it', () async {
      final other = await _host(certificate: HostCertificate.generate());
      final net = await _host();
      final link = await NetClientLink.connect(
          candidates: [_lan(other.port), _lan(net.port)], sessionId: 'sess1', fingerprint: cert.fingerprint, key: ownerKey,
          client: _client(ownerKey), settings: _fast);
      expect(link.via.port, net.port);
      expect(other.knocks, isEmpty);
      link.close();
      await other.stop();
      await net.stop();
    });

    test('a local candidate listed after an outside one is still tried first', () async {
      final net = await _host();
      final silent = await _Silent.start();
      final link = await NetClientLink.connect(
          candidates: [InviteCandidate(InviteCandidateKind.ext, '127.0.0.1', silent.port), _lan(net.port)], sessionId: 'sess1',
          fingerprint: cert.fingerprint, key: ownerKey, client: _client(ownerKey), settings: _fast);
      expect(link.via.kind, InviteCandidateKind.lan);
      expect(silent.open, 0, reason: 'the winner was in before the outside one started');
      link.close();
      await net.stop();
      await silent.server.close();
    });

    test('every candidate dead, every one with another certificate, or none in time: unreachable or a pin mismatch', () async {
      final dead = await _error(NetClientLink.connect(
          candidates: [_lan(await _deadPort()), _lan(await _deadPort())], sessionId: 'sess1', fingerprint: cert.fingerprint,
          key: ownerKey, client: _client(ownerKey), settings: _fast));
      expect((dead as NetJoinError).reason, NetJoinError.unreachable);

      final other = await _host(certificate: HostCertificate.generate());
      final pin = await _error(NetClientLink.connect(
          candidates: [_lan(other.port)], sessionId: 'sess1', fingerprint: cert.fingerprint, key: ownerKey, client: _client(ownerKey),
          settings: _fast));
      expect((pin as NetJoinError).reason, NetJoinError.pinMismatch);
      await other.stop();

      final silent = await _Silent.start();
      final sw = Stopwatch()..start();
      final slow = await _error(NetClientLink.connect(
          candidates: [_lan(silent.port), InviteCandidate(InviteCandidateKind.ext, '127.0.0.1', silent.port)],
          sessionId: 'sess1', fingerprint: cert.fingerprint, key: ownerKey, client: _client(ownerKey),
          settings: const NetSettings(handshakeTimeout: Duration(seconds: 5), connectTimeout: Duration(milliseconds: 500))));
      expect((slow as NetJoinError).reason, NetJoinError.unreachable);
      expect(sw.elapsed, lessThan(const Duration(milliseconds: 1500)), reason: 'the overall timeout, not each handshake\'s');
      await until(() => silent.open == 0, what: 'every attempt closed');
      await silent.server.close();
    });

    test('cancelling during the race closes every attempt', () async {
      final silent = await _Silent.start();
      final cancel = Completer<void>();
      final f = _error(NetClientLink.connect(
          candidates: [_lan(silent.port), InviteCandidate(InviteCandidateKind.ext, '127.0.0.1', silent.port)], sessionId: 'sess1',
          fingerprint: cert.fingerprint, key: ownerKey, client: _client(ownerKey), settings: _fast, cancel: cancel.future));
      await until(() => silent.open == 2, what: 'both attempts started');
      cancel.complete();
      expect(((await f) as NetJoinError).reason, NetJoinError.cancelled);
      await until(() => silent.open == 0, what: 'every attempt closed');
      await silent.server.close();
    });
  });

  group('the host\'s listener', () {
    test('with no address it takes IPv4 (and IPv6 where the system has it) on one port, reporting plain IPv4 addresses', () async {
      final inv = InviteLink.create(addresses: ['127.0.0.1'], port: 1, sessionId: 'sess1', fingerprint: cert.fingerprint);
      useTestFloor();
      final net = NetHost(certificate: cert, settings: _fast);
      final cfg = SessionConfig(
          sessionId: 'sess1', owner: ownerKey.memberId, hostApp: appVersion, fileVersion: 7, lobby: Lobby.private,
          invites: {inv.secretHash: Invite(role: Role.collaborator, usesLeft: 5)});
      net.attach('sess1', HostCore.create(
          config: cfg, schema: hostSchema, storage: MemoryHostStorage(), outbox: net.outboxFor('sess1'), ownerToken: ownerToken,
          passwordCheck: inlineCheck));
      await net.start();
      expect(['::', '0.0.0.0'], contains(net.boundAddress));
      final knocks = <Knock>[];
      net.onKnock = knocks.add;
      final key = await DeviceKey.generate();
      unawaited(_error(NetClientLink.connect(
          candidates: [_lan(net.port)], sessionId: 'sess1', fingerprint: cert.fingerprint, key: key,
          client: _client(key, invite: inv.secret), inviteSecret: inv.secret, settings: _fast)));
      await until(() => knocks.isNotEmpty, what: 'the IPv4 knock');
      expect(knocks.single.address, '127.0.0.1', reason: 'not ::ffff:127.0.0.1');
      net.refuse(knocks.single.id);
      var v6 = false;
      try {
        final probe = await ServerSocket.bind(InternetAddress.loopbackIPv6, 0);
        await probe.close();
        v6 = net.boundAddress == '::';
      } on SocketException {
        v6 = false;
      }
      if (v6) {
        final link = await NetClientLink.connect(
            candidates: [InviteCandidate(InviteCandidateKind.lan, '::1', net.port)], sessionId: 'sess1', fingerprint: cert.fingerprint,
            key: ownerKey, client: _client(ownerKey), settings: _fast);
        expect(link.address, '::1');
        link.close();
      }
      await net.stop();
    });
  });

  group('admission', () {
    test('which addresses may start a handshake, per policy and address class', () {
      for (final c in NetAddressClass.values) {
        expect(netAdmitsConnection(NetAdmission.lan, c), c == NetAddressClass.loopback || c == NetAddressClass.private, reason: '$c');
        expect(netAdmitsConnection(NetAdmission.internetInvited, c), isTrue, reason: '$c');
        expect(netAdmitsConnection(NetAdmission.internetOpen, c), isTrue, reason: '$c');
      }
      NetAddressClass cls(String a) => netAddressClass(InternetAddress(a));
      expect(cls('127.0.0.1'), NetAddressClass.loopback);
      expect(cls('::1'), NetAddressClass.loopback);
      expect(cls('::ffff:127.0.0.1'), NetAddressClass.loopback);
      for (final a in ['10.1.2.3', 'fe80::1', '::ffff:192.168.0.2']) {
        expect(cls(a), NetAddressClass.private, reason: a);
      }
      for (final a in ['100.64.0.1', '100.100.100.100', '100.127.255.254', '::ffff:100.64.0.1', 'fd7a:115c:a1e0::1', 'fc00::1', 'fd12::1']) {
        expect(cls(a), NetAddressClass.shared, reason: a);
        expect(isLanAddress(InternetAddress(a)), isFalse, reason: '$a: a carrier\'s other customers share it');
      }
      for (final a in ['8.8.8.8', '100.128.0.1', '2001:db8::1', '::ffff:1.1.1.1', '::']) {
        expect(cls(a), NetAddressClass.public, reason: a);
      }
      expect(netAddressText('::ffff:10.0.0.1'), '10.0.0.1');
      expect(netAddressText('2001:db8::1'), '2001:db8::1');
      expect(isSharedAddressSpace(InternetAddress('100.127.0.1')), isTrue);
      expect(isSharedAddressSpace(InternetAddress('::ffff:100.64.0.1')), isTrue);
      expect(isSharedAddressSpace(InternetAddress('10.0.0.1')), isFalse);
    });

    test('which joins may go on, per policy', () {
      bool j(NetAdmission p, {bool off = true, bool known = false, bool invite = false, bool password = false}) =>
          netAdmitsJoin(p, offNetwork: off, known: known, invite: invite, passwordLobby: password);
      expect(j(NetAdmission.internetInvited), isFalse, reason: 'a stranger from the internet with nothing');
      expect(j(NetAdmission.internetInvited, off: false), isTrue, reason: 'from a private network');
      expect(j(NetAdmission.internetInvited, known: true), isTrue);
      expect(j(NetAdmission.internetInvited, invite: true), isTrue);
      expect(j(NetAdmission.internetInvited, password: true), isTrue);
      expect(j(NetAdmission.internetOpen), isTrue);
      expect(j(NetAdmission.lan), isTrue, reason: 'decided before TLS');
    });

    NetAddressClass internet(InternetAddress _) => NetAddressClass.public;

    test('lan: an address from the internet or shared address space is closed before TLS', () async {
      for (final c in [NetAddressClass.public, NetAddressClass.shared]) {
        final net = await _host(admission: NetAdmission.lan, classify: (_) => c);
        final e = await _error(NetClientLink.connect(
            candidates: [_lan(net.port)], sessionId: 'sess1', fingerprint: cert.fingerprint, key: ownerKey, client: _client(ownerKey),
            settings: _fast));
        expect((e as NetJoinError).reason, NetJoinError.unreachable, reason: '$c');
        expect(net.connectionCount, 0);
        await net.stop();
      }
    });

    test('internetInvited: a stranger from shared address space is off the network too', () async {
      final net = await _host(admission: NetAdmission.internetInvited, classify: (_) => NetAddressClass.shared);
      final key = await DeviceKey.generate();
      final e = await _error(NetClientLink.connect(
          candidates: [_lan(net.port)], sessionId: 'sess1', fingerprint: cert.fingerprint, key: key, client: _client(key), settings: _fast));
      expect((e as NetJoinError).reason, NetRefusal.offNetwork);
      await net.stop();
    });

    test('internetInvited: from the internet, a stranger needs an invite or a session password; the owner gets in', () async {
      final inv = InviteLink.create(addresses: ['127.0.0.1'], port: 1, sessionId: 'sess1', fingerprint: cert.fingerprint);
      final open = await _host(admission: NetAdmission.internetInvited, classify: internet, invites: {inv.secretHash: Role.collaborator});
      final stranger = await DeviceKey.generate();
      Future<Object?> join(NetHost net, {String? invite, String? password, DeviceKey? key}) => _error(NetClientLink.connect(
          candidates: [_lan(net.port)], sessionId: 'sess1', fingerprint: cert.fingerprint, key: key ?? stranger,
          client: _client(key ?? stranger, invite: invite, password: password), inviteSecret: invite, settings: _fast));
      // A public session: no invite, no way in from outside.
      expect(((await join(open)) as NetJoinError).reason, NetRefusal.offNetwork);
      // A wrong invite is still the invite's refusal.
      expect(((await join(open, invite: 'B' * 22)) as NetJoinError).reason, NetRefusal.badInvite);
      // A live invite knocks.
      final knocks = <Knock>[];
      open.onKnock = knocks.add;
      final knocking = join(open, invite: inv.secret);
      await until(() => knocks.isNotEmpty, what: 'the knock');
      open.refuse(knocks.single.id);
      expect(((await knocking) as NetJoinError).reason, NetRefusal.notAdmitted);
      // The owner is known.
      final owner = await join(open, key: ownerKey);
      expect(owner, isA<NetClientLink>());
      (owner as NetClientLink).close();
      await open.stop();

      // A private session with a password: the stranger reaches the host core, which asks for it.
      final locked = await _host(admission: NetAdmission.internetInvited, classify: internet, lobby: Lobby.private, password: 'sesame');
      final c = _client(stranger, password: 'sesame');
      final link = await NetClientLink.connect(
          candidates: [_lan(locked.port)], sessionId: 'sess1', fingerprint: cert.fingerprint, key: stranger, client: c, settings: _fast);
      await until(() => c.joined, what: 'joined with the password');
      link.close();
      await locked.stop();

      // A private session with invites only: no invite, no way in from outside.
      final invitesOnly = await _host(
          admission: NetAdmission.internetInvited, classify: internet, lobby: Lobby.private, invites: {inv.secretHash: Role.collaborator});
      expect(((await join(invitesOnly)) as NetJoinError).reason, NetRefusal.offNetwork);
      await invitesOnly.stop();
    });

    test('internetInvited still takes a private-network stranger into a public session; internetOpen takes anyone', () async {
      final key = await DeviceKey.generate();
      for (final (policy, classify) in [
        (NetAdmission.internetInvited, (InternetAddress _) => NetAddressClass.private),
        (NetAdmission.internetOpen, internet),
      ]) {
        final net = await _host(admission: policy, classify: classify);
        final c = _client(key);
        final link = await NetClientLink.connect(
            candidates: [_lan(net.port)], sessionId: 'sess1', fingerprint: cert.fingerprint, key: key, client: c, settings: _fast);
        await until(() => c.joined, what: '$policy joined');
        link.close();
        await net.stop();
      }
    });
  });

  group('unique local addresses and forwarders', () {
    test('a unique local address is private only inside a prefix this device holds', () {
      NetAddressClass cls(String a, List<NetPrefix> local) => netAddressClass(InternetAddress(a), local: local);
      final mine = NetPrefix.ofInterface(InternetAddress('fd12:3456:789a:1::9'), 64);
      expect(cls('fd12:3456:789a:1::77', [mine]), NetAddressClass.private);
      expect(cls('fd12:3456:789a:2::77', [mine]), NetAddressClass.shared, reason: 'another /64');
      expect(cls('fd12:3456:789a:1::77', []), NetAddressClass.shared);
      expect(isLanAddress(InternetAddress('fd12:3456:789a:1::77'), local: [mine]), isTrue);
      expect(cls('fe80::1', []), NetAddressClass.private, reason: 'link-local stays private');
      // CJDNS puts all of fc00::/8 on its interface: that must not make the whole overlay local.
      final cjdns = NetPrefix.ofInterface(InternetAddress('fc11:2233::1'), 8);
      expect(cjdns.bits, 64);
      expect(cls('fc99::1', [cjdns]), NetAddressClass.shared);
      expect(cls('fc11:2233::5', [cjdns]), NetAddressClass.private);
      // A /128 (an overlay's own address) makes nothing else local; a /48 counts as given.
      final tailnet = NetPrefix.ofInterface(InternetAddress('fd7a:115c:a1e0::1'), 128);
      expect(cls('fd7a:115c:a1e0::2', [tailnet]), NetAddressClass.shared);
      expect(NetPrefix.ofInterface(InternetAddress('fd00:1:2::1'), 48).contains(InternetAddress('fd00:1:2:ffff::1')), isTrue);
      expect(NetPrefix.ofInterface(InternetAddress('fd00::1'), null).bits, 64, reason: 'no prefix length: /64');
      expect(isUniqueLocal(InternetAddress('fd00::1')), isTrue);
      expect(isUniqueLocal(InternetAddress('fe80::1')), isFalse);
    });

    test('off-network IPv6 peers are grouped by a wider network', () {
      String g(String a, [int bits = 64]) => netAddressGroup(a, ipv6Bits: bits);
      expect(g('2001:db8:1:2::1', 56), g('2001:db8:1:ff::9', 56));
      expect(g('2001:db8:1:2::1', 56), isNot(g('2001:db8:1:102::1', 56)));
      expect(g('2001:db8:1:2::1', 48), g('2001:db8:1:ffff::1', 48));
      expect(g('2001:db8:1:2::1'), isNot(g('2001:db8:1:3::1')), reason: 'a LAN peer stays per /64');
      expect(g('2001:db8:1:2::1', 56), endsWith('/56'));
      expect(g('192.0.2.7', 56), '192.0.2.7');
    });

    test('a forwarder\'s connections count as off the network, however local its address', () async {
      const s = NetSettings(handshakeTimeout: Duration(seconds: 3), forwarders: ['::ffff:127.0.0.1'], maxUnjoinedPerAddress: 8);
      final lan = await _host(admission: NetAdmission.lan, settings: s);
      final e = await _error(NetClientLink.connect(
          candidates: [_lan(lan.port)], sessionId: 'sess1', fingerprint: cert.fingerprint, key: ownerKey, client: _client(ownerKey),
          settings: _fast));
      expect((e as NetJoinError).reason, NetJoinError.unreachable, reason: 'closed before TLS under lan');
      await lan.stop();
      final invited = await _host(admission: NetAdmission.internetInvited, settings: s);
      final key = await DeviceKey.generate();
      final r = await _error(NetClientLink.connect(
          candidates: [_lan(invited.port)], sessionId: 'sess1', fingerprint: cert.fingerprint, key: key, client: _client(key),
          settings: _fast));
      expect((r as NetJoinError).reason, NetRefusal.offNetwork);
      await invited.stop();
    });
  });

  group('slots kept for the local network', () {
    test('silent off-network connections fill only their own pool: a LAN member still joins', () async {
      var from = NetAddressClass.public;
      final net = await _host(
          classify: (_) => from,
          settings: const NetSettings(
              handshakeTimeout: Duration(seconds: 5), offNetworkFirstByteTimeout: Duration(seconds: 5), maxUnjoined: 2,
              maxUnjoinedOffNetwork: 2, maxUnjoinedPerAddress: 8, maxConnectionsPerAddress: 10));
      final quiet = [for (var i = 0; i < 3; i++) await _Quiet.open(net.port)];
      await until(() => quiet[2].closed, what: 'the third off-network connection refused');
      expect(quiet[0].closed || quiet[1].closed, isFalse);
      from = NetAddressClass.private;
      final c = _client(ownerKey);
      final link = await NetClientLink.connect(
          candidates: [_lan(net.port)], sessionId: 'sess1', fingerprint: cert.fingerprint, key: ownerKey, client: c, settings: _fast);
      await until(() => c.joined, what: 'the LAN member joined past the full off-network pool');
      link.close();
      for (final q in quiet) {
        q.socket.destroy();
      }
      await net.stop();
    });

    test('off-network peers can hold only their share of the connections', () async {
      var from = NetAddressClass.public;
      final net = await _host(
          classify: (_) => from,
          settings: const NetSettings(
              handshakeTimeout: Duration(seconds: 5), offNetworkFirstByteTimeout: Duration(seconds: 5), maxConnections: 4,
              maxOffNetworkConnections: 2, maxUnjoinedOffNetwork: 8, maxUnjoinedPerAddress: 8, maxConnectionsPerAddress: 10));
      final quiet = [for (var i = 0; i < 3; i++) await _Quiet.open(net.port)];
      await until(() => quiet[2].closed, what: 'the third off-network connection refused');
      from = NetAddressClass.private;
      final lanPeers = [for (var i = 0; i < 2; i++) await _Quiet.open(net.port)];
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(lanPeers.any((q) => q.closed), isFalse, reason: 'the rest of the slots stay for the local network');
      expect(net.connectionCount, 4);
      for (final q in [...quiet, ...lanPeers]) {
        q.socket.destroy();
      }
      await net.stop();
    });

    test('an off-network peer that sends no TLS hello is dropped early; a LAN peer has the whole handshake time', () async {
      var from = NetAddressClass.public;
      final net = await _host(
          classify: (_) => from,
          settings: const NetSettings(handshakeTimeout: Duration(seconds: 4), offNetworkFirstByteTimeout: Duration(milliseconds: 300)));
      final sw = Stopwatch()..start();
      final outside = await _Quiet.open(net.port);
      await until(() => outside.closed, within: const Duration(seconds: 2), what: 'the silent off-network peer dropped');
      expect(sw.elapsed, lessThan(const Duration(seconds: 2)));
      from = NetAddressClass.private;
      final inside = await _Quiet.open(net.port);
      await Future<void>.delayed(const Duration(milliseconds: 700));
      expect(inside.closed, isFalse);
      inside.socket.destroy();
      // An off-network member that does speak joins as usual (the bytes read before TLS reach the handshake).
      from = NetAddressClass.public;
      final c = _client(ownerKey);
      final link = await NetClientLink.connect(
          candidates: [_lan(net.port)], sessionId: 'sess1', fingerprint: cert.fingerprint, key: ownerKey, client: c, settings: _fast);
      await until(() => c.joined, what: 'the off-network owner joined');
      link.close();
      await net.stop();
    });
  });

  group('the new-connection limit', () {
    test('a token bucket: a burst, then its rate', () {
      var now = 0;
      final r = NetRateLimit(perSecond: 2, burst: 3, clock: () => now);
      expect([for (var i = 0; i < 4; i++) r.take()], [true, true, true, false]);
      now += 499;
      expect(r.take(), isFalse);
      now += 1;
      expect(r.take(), isTrue);
      expect(r.take(), isFalse);
      now += 100000;
      expect([for (var i = 0; i < 4; i++) r.take()], [true, true, true, false], reason: 'never more than the burst');
    });

    test('a flood from off the network uses up only its own bucket: LAN connections still get in', () async {
      var from = NetAddressClass.public;
      final net = await _host(
          classify: (_) => from,
          settings: const NetSettings(
              handshakeTimeout: Duration(seconds: 3), newConnectionBurst: 2, newConnectionsPerSecond: 0.001,
              newLanConnectionBurst: 2, newLanConnectionsPerSecond: 0.001, maxUnjoinedPerAddress: 8, maxConnectionsPerAddress: 8));
      final socks = <Socket>[];
      final closed = <bool>[];
      Future<void> open() async {
        final s = await Socket.connect(InternetAddress.loopbackIPv4, net.port);
        final n = closed.length;
        closed.add(false);
        s.listen((_) {}, onDone: () => closed[n] = true, onError: (Object _) => closed[n] = true);
        socks.add(s);
      }

      for (var i = 0; i < 3; i++) {
        await open();
      }
      await until(() => closed[2], what: 'the third from outside closed');
      from = NetAddressClass.private;
      await open();
      await open();
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(closed.sublist(3), [false, false], reason: 'the LAN allowance is untouched by the flood');
      await open();
      await until(() => closed[5], what: 'past the LAN burst, closed too');
      expect(net.connectionCount, 4);
      for (final s in socks) {
        s.destroy();
      }
      await net.stop();
    });

    test('past the burst the host closes new connections from off the network before TLS, all addresses together', () async {
      final net = await _host(
          classify: (_) => NetAddressClass.public,
          settings: const NetSettings(
              handshakeTimeout: Duration(seconds: 3), newConnectionBurst: 2, newConnectionsPerSecond: 0.001, maxUnjoinedPerAddress: 8));
      final socks = <Socket>[];
      final closed = <bool>[];
      for (var i = 0; i < 3; i++) {
        final s = await Socket.connect(InternetAddress.loopbackIPv4, net.port);
        final n = closed.length;
        closed.add(false);
        s.listen((_) {}, onDone: () => closed[n] = true, onError: (Object _) => closed[n] = true);
        socks.add(s);
      }
      await until(() => closed[2], what: 'the third closed at once');
      expect(net.connectionCount, 2);
      expect(closed.take(2), [false, false]);
      for (final s in socks) {
        s.destroy();
      }
      await net.stop();
    });
  });
}
