// caw_collab's TLS WebSocket transport over real localhost sockets: a host and two members converge, the pinned
// certificate, wrong invites, knocks admitted and refused, signed joins, frame and message size caps, unknown
// sessions, slow-loris and idle connections timing out, and the admin endpoint's slots (only authenticated admins
// count; strangers wait in a small pool, one per address, with a short deadline).
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:caw_collab/caw_collab.dart';
import 'package:caw_collab/net/channel.dart';
import 'package:caw_collab/net/websocket.dart';
import 'package:flutter_test/flutter_test.dart';

import 'collab_host_fixture.dart';

const _fast = NetSettings(
  handshakeTimeout: Duration(milliseconds: 1500),
  idleTimeout: Duration(seconds: 3),
  pingInterval: Duration(milliseconds: 200),
  knockTimeout: Duration(seconds: 3),
  maxJoinBytes: 4096,
  maxHostInboundBytes: 256 * 1024,
  // Every test peer comes from 127.0.0.1; the per-address unjoined cap has a test of its own.
  maxUnjoinedPerAddress: 8,
);

late HostCertificate cert;
late DeviceKey ownerKey;

/// A listener on localhost with one session whose owner is [ownerKey]'s member id.
class NetRig {
  NetRig._(this.net, this.host);
  final NetHost net;
  final HostCore host;
  final knocks = <Knock>[];

  static Future<NetRig> start(
      {Lobby lobby = Lobby.public, Map<String, Role> invites = const {}, NetSettings settings = _fast, String? password,
      PasswordCheck passwordCheck = inlineCheck}) async {
    useTestFloor();
    final net = NetHost(certificate: cert, address: InternetAddress.loopbackIPv4, settings: settings);
    final cfg = SessionConfig(
        sessionId: 'sess1', owner: ownerKey.memberId, hostApp: appVersion, fileVersion: 7, lobby: lobby,
        password: password == null ? null : PasswordHash.create(password, iterations: 50),
        invites: {for (final e in invites.entries) e.key: Invite(role: e.value, usesLeft: 5)});
    final host = HostCore.create(
        config: cfg, schema: hostSchema, storage: MemoryHostStorage(), outbox: net.outboxFor('sess1'), ownerToken: ownerToken,
        passwordCheck: passwordCheck);
    net.attach('sess1', host);
    await net.start();
    final r = NetRig._(net, host);
    net.onKnock = r.knocks.add;
    return r;
  }

  InviteLink invite({String? secret}) => secret == null
      ? InviteLink.create(addresses: ['127.0.0.1'], port: net.port, sessionId: 'sess1', fingerprint: cert.fingerprint)
      : InviteLink(addresses: ['127.0.0.1'], port: net.port, sessionId: 'sess1', fingerprint: cert.fingerprint, secret: secret);

  Future<NetClientLink> connect(SyncClient c, DeviceKey key, {String? invite, String? fingerprint, String session = 'sess1', NetSettings settings = _fast}) =>
      NetClientLink.connect(
          addresses: ['127.0.0.1'], port: net.port, sessionId: session, fingerprint: fingerprint ?? cert.fingerprint, key: key,
          client: c, inviteSecret: invite, settings: settings);
}

SyncClient client(DeviceKey key, {String? invite}) => SyncClient.create(
    schema: hostSchema, member: key.memberId, store: MemoryClientStore(), version: goodVersion(), invite: invite,
    token: key == ownerKey ? ownerToken : null);

Future<void> until(bool Function() f, {Duration within = const Duration(seconds: 5), String what = 'condition'}) async {
  final end = DateTime.now().add(within);
  while (!f()) {
    if (DateTime.now().isAfter(end)) fail('timed out waiting for $what');
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

InsertOp track(String id, {String name = 'n'}) => InsertOp(
    parent: rootId, list: 'tracks', node: id, key: 'V', kind: 'track', fields: {'name': name}, author: 'x', clientSeq: 0, baseSeq: 0);

Matcher refusedWith(String reason) => throwsA(isA<NetJoinError>().having((e) => e.reason, 'reason', reason));

/// A hand-driven peer for hostile cases: TLS with the pin, then raw HTTP and WebSocket frames.
class RawPeer {
  RawPeer._(this.socket) {
    _sub = socket.listen(_in.addAll, onDone: () => done = true, onError: (Object _) => done = true);
  }
  final Socket socket;
  late final StreamSubscription<Uint8List> _sub;
  final _in = <int>[];
  bool done = false;

  static Future<RawPeer> tls(int port) async => RawPeer._(await SecureSocket.connect('127.0.0.1', port,
      context: SecurityContext(withTrustedRoots: false), onBadCertificate: (c) => certificateMatches(c, cert.fingerprint)));

  static Future<RawPeer> tcp(int port) async => RawPeer._(await Socket.connect('127.0.0.1', port));

  Future<void> upgrade({String session = 'sess1', String? path}) async {
    socket.add(ascii.encode('GET ${path ?? NetSettings.pathFor(session)} HTTP/1.1\r\nHost: x\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n'
        'Sec-WebSocket-Key: ${base64.encode(List.filled(16, 7))}\r\nSec-WebSocket-Version: 13\r\n\r\n'));
    await until(() => ascii.decode(_in, allowInvalid: true).contains('\r\n\r\n'), what: 'the upgrade');
    final head = ascii.decode(_in, allowInvalid: true);
    expect(head, startsWith('HTTP/1.1 101'));
    _in.removeRange(0, head.indexOf('\r\n\r\n') + 4);
  }

  void frame(int op, List<int> payload, {bool fin = true}) {
    final mask = [1, 2, 3, 4];
    final n = payload.length;
    final head = <int>[(fin ? 0x80 : 0) | op];
    if (n < 126) {
      head.add(0x80 | n);
    } else if (n < 65536) {
      head.addAll([0x80 | 126, n >> 8, n & 0xff]);
    } else {
      head.add(0x80 | 127);
      for (var i = 7; i >= 0; i--) {
        head.add((n >> (8 * i)) & 0xff);
      }
    }
    socket.add([...head, ...mask, for (var i = 0; i < n; i++) payload[i] ^ mask[i & 3]]);
  }

  void text(String s) => frame(1, utf8.encode(s));

  /// The next frame from the host: its opcode and payload.
  Future<(int, Uint8List)> next() async {
    await until(() => _in.length >= 2 || done, what: 'a frame');
    if (_in.length < 2) throw StateError('closed');
    var len = _in[1] & 0x7f, at = 2;
    if (len == 126) {
      await until(() => _in.length >= 4);
      len = (_in[2] << 8) | _in[3];
      at = 4;
    }
    await until(() => _in.length >= at + len || done, what: 'a frame body');
    final op = _in[0] & 0x0f;
    final body = Uint8List.fromList(_in.sublist(at, at + len));
    _in.removeRange(0, at + len);
    return (op, body);
  }

  Future<Map<String, Object?>> json() async {
    final (op, body) = await next();
    expect(op, 1);
    return (jsonDecode(utf8.decode(body)) as Map).cast<String, Object?>();
  }

  /// The close code the host sent, waiting for its close frame.
  Future<int> closeCode() async {
    while (true) {
      final (op, body) = await next();
      if (op == 8) return (body[0] << 8) | body[1];
    }
  }

  void destroy() => socket.destroy();

  /// Stops reading, with a small receive buffer (on Linux), so what the host sends backs up at the host.
  void stopReading() {
    _sub.pause();
    if (Platform.isLinux) socket.setRawOption(RawSocketOption.fromInt(RawSocketOption.levelSocket, 8, 4096));
  }

  /// Upgrades, answers the challenge with a join signed by [key] (with [invite] when given) and returns the
  /// transport's answer.
  Future<Map<String, Object?>> join(DeviceKey key, {String? invite}) async {
    await upgrade();
    final ch = await json();
    final sig = await key.sign(joinSigningBytes(sessionId: 'sess1', fingerprint: cert.fingerprint, nonce: ch['nonce']! as String));
    text(jsonEncode(joinMessage(publicKey: key.publicKey, signature: sig, invite: invite)));
    return json();
  }
}

void main() {
  setUpAll(() async {
    cert = HostCertificate.generate();
    ownerKey = await DeviceKey.generate();
  });

  test('a host and two members converge over TLS, and an op round-trips each way', () async {
    final rig = await NetRig.start();
    final kimKey = await DeviceKey.generate();
    final a = client(ownerKey), b = client(kimKey);
    final la = await rig.connect(a, ownerKey);
    final lb = await rig.connect(b, kimKey);
    await until(() => a.joined && b.joined, what: 'both joined');
    expect(rig.host.connectedMembers, {ownerKey.memberId, kimKey.memberId});
    a.edit(track(nid(1), name: 'from owner'));
    await until(() => b.confirmed.node(nid(1)) != null, what: 'the owner\'s op at kim');
    b.edit(SetOp(node: nid(1), field: 'name', value: 'from kim', author: 'x', clientSeq: 0, baseSeq: 0));
    await until(() => a.confirmed.node(nid(1))?.fields['name'] == 'from kim', what: 'kim\'s op at the owner');
    await until(() => a.changes.isEmpty && b.changes.isEmpty);
    final want = hostText(rig.host);
    expect(canonicalJson(a.confirmed.snapshot()), want);
    expect(canonicalJson(b.confirmed.snapshot()), want);
    expect(rig.host.seq, 2);
    lb.close();
    await until(() => !rig.host.connectedMembers.contains(kimKey.memberId), what: 'kim gone');
    la.close();
    await rig.net.stop();
  });

  test('a certificate other than the pinned one is refused before anything is sent', () async {
    final rig = await NetRig.start();
    final other = HostCertificate.generate();
    final c = client(ownerKey);
    await expectLater(rig.connect(c, ownerKey, fingerprint: other.fingerprint), refusedWith(NetJoinError.pinMismatch));
    expect(c.joined, isFalse);
    expect(rig.host.connectedMembers, isEmpty);
    await rig.net.stop();
  });

  test('a wrong invite secret is refused at the door, without a knock', () async {
    final good = InviteLink.create(addresses: ['127.0.0.1'], port: 1, sessionId: 'sess1', fingerprint: cert.fingerprint);
    final rig = await NetRig.start(lobby: Lobby.private, invites: {good.secretHash: Role.collaborator});
    final wrong = rig.invite();
    final key = await DeviceKey.generate();
    await expectLater(NetClientLink.join(wrong, key: key, client: client(key, invite: wrong.secret), settings: _fast),
        refusedWith(NetRefusal.badInvite));
    expect(rig.knocks, isEmpty);
    expect(rig.host.knownMembers, {ownerKey.memberId});
    await rig.net.stop();
  });

  test('a knock is held until the owner admits it; the member then joins with the invite\'s role', () async {
    final inv = InviteLink.create(addresses: ['127.0.0.1'], port: 1, sessionId: 'sess1', fingerprint: cert.fingerprint);
    final rig = await NetRig.start(lobby: Lobby.private, invites: {inv.secretHash: Role.worker});
    final key = await DeviceKey.generate();
    final c = client(key, invite: inv.secret);
    var knocking = false;
    final link = NetClientLink.join(rig.invite(secret: inv.secret), key: key, client: c, settings: _fast, onKnocking: () => knocking = true);
    await until(() => rig.knocks.isNotEmpty && knocking, what: 'the knock');
    expect(rig.net.knocks.single.member, key.memberId);
    expect(rig.net.knocks.single.sessionId, 'sess1');
    expect(rig.host.connectedMembers, isEmpty, reason: 'a knock is not in the session yet');
    // Waiting past the handshake deadline: a knock has its own clock.
    await Future<void>.delayed(const Duration(milliseconds: 1800));
    expect(rig.net.admit(rig.knocks.single.id), isTrue);
    await link;
    await until(() => c.joined, what: 'joined');
    expect(c.grants.map((g) => g.toJson()), Role.worker.grants.map((g) => g.toJson()));
    expect(rig.net.knocks, isEmpty);
    expect(rig.net.admit(rig.knocks.single.id), isFalse, reason: 'answered once');
    // Known now: it comes back without an invite and without knocking.
    c.disconnect();
    await until(() => rig.host.connectedMembers.length <= 1);
    await rig.connect(c, key);
    await until(() => c.joined, what: 'rejoined');
    expect(rig.knocks.length, 1);
    await rig.net.stop();
  });

  test('a refused knock gets the owner\'s answer and never reaches the host core', () async {
    final inv = InviteLink.create(addresses: ['127.0.0.1'], port: 1, sessionId: 'sess1', fingerprint: cert.fingerprint);
    final rig = await NetRig.start(lobby: Lobby.private, invites: {inv.secretHash: Role.collaborator});
    final key = await DeviceKey.generate();
    final link = NetClientLink.join(rig.invite(secret: inv.secret), key: key, client: client(key, invite: inv.secret), settings: _fast);
    final result = expectLater(link, refusedWith(NetRefusal.notAdmitted));
    await until(() => rig.knocks.isNotEmpty, what: 'the knock');
    expect(rig.net.refuse(rig.knocks.single.id), isTrue);
    await result;
    expect(rig.host.knownMembers, {ownerKey.memberId});
    expect(rig.host.config.invites[inv.secretHash]!.usesLeft, 5, reason: 'the invite is not spent');
    await rig.net.stop();
  });

  test('a knock nobody answers expires', () async {
    final inv = InviteLink.create(addresses: ['127.0.0.1'], port: 1, sessionId: 'sess1', fingerprint: cert.fingerprint);
    const s = NetSettings(handshakeTimeout: Duration(milliseconds: 800), knockTimeout: Duration(milliseconds: 600), pingInterval: Duration(milliseconds: 100));
    final rig = await NetRig.start(lobby: Lobby.private, invites: {inv.secretHash: Role.collaborator}, settings: s);
    final key = await DeviceKey.generate();
    await expectLater(NetClientLink.join(rig.invite(secret: inv.secret), key: key, client: client(key, invite: inv.secret), settings: s),
        refusedWith(NetRefusal.knockExpired));
    expect(rig.net.knocks, isEmpty);
    await rig.net.stop();
  });

  test('a join with a bad signature, or a hello for another member, is refused', () async {
    final rig = await NetRig.start();
    final p = await RawPeer.tls(rig.net.port);
    await p.upgrade();
    final ch = await p.json();
    expect(ch['t'], 'challenge');
    final key = await DeviceKey.generate();
    // Signed over another nonce: a replayed join.
    final sig = await key.sign(joinSigningBytes(sessionId: 'sess1', fingerprint: cert.fingerprint, nonce: 'A' * 43));
    p.text(jsonEncode(joinMessage(publicKey: key.publicKey, signature: sig)));
    final r = await p.json();
    expect([r['t'], r['reason']], ['refused', NetRefusal.invalid]);
    p.destroy();

    final kimKey = await DeviceKey.generate();
    final c = client(kimKey);
    final link = await rig.connect(c, kimKey);
    await until(() => c.joined);
    link.send(Hello(epoch: 1, member: ownerKey.memberId, version: goodVersion(), token: ownerToken));
    await until(() => link.isClosed, what: 'the impostor hello ends the connection');
    expect(rig.host.connectedMembers, isEmpty);
    await rig.net.stop();
  });

  test('a session the host does not serve is refused', () async {
    final rig = await NetRig.start();
    final c = client(ownerKey);
    await expectLater(rig.connect(c, ownerKey, session: 'other'), refusedWith(NetRefusal.noSession));
    await rig.net.stop();
  });

  test('messages over the size limit are refused, in one frame or in fragments', () async {
    final rig = await NetRig.start();
    // Before the join: the 4 KiB cap.
    final p = await RawPeer.tls(rig.net.port);
    await p.upgrade();
    await p.json();
    p.text('x' * 5000);
    expect(await p.closeCode(), WsClose.tooBig);
    p.destroy();
    // Fragments that are each small but add up past the cap.
    final q = await RawPeer.tls(rig.net.port);
    await q.upgrade();
    await q.json();
    q.frame(1, List.filled(3000, 0x61), fin: false);
    q.frame(0, List.filled(3000, 0x61), fin: false);
    expect(await q.closeCode(), WsClose.tooBig);
    q.destroy();
    // A frame header that claims a huge length is refused before any of it arrives.
    final h = await RawPeer.tls(rig.net.port);
    await h.upgrade();
    await h.json();
    h.socket.add([0x81, 0x80 | 127, 0, 0, 0, 1, 0, 0, 0, 0, 1, 2, 3, 4]);
    expect(await h.closeCode(), WsClose.tooBig);
    h.destroy();
    // After admission: the member's cap (256 KiB in these settings).
    final kimKey = await DeviceKey.generate();
    final c = client(kimKey);
    final link = await rig.connect(c, kimKey);
    await until(() => c.joined);
    link.send(Submit(epoch: 1, ops: [track(nid(5), name: 'y' * 300000)]));
    await until(() => link.isClosed, what: 'the oversized message ends the connection');
    expect(rig.host.seq, 0);
    await rig.net.stop();
  });

  test('slow-loris peers are dropped at the handshake deadline', () async {
    final rig = await NetRig.start();
    // Connects and never starts TLS.
    final tcp = await RawPeer.tcp(rig.net.port);
    // Finishes TLS, then sends half an upgrade.
    final half = await RawPeer.tls(rig.net.port);
    half.socket.add(ascii.encode('GET ${NetSettings.pathFor('sess1')} HTTP/1.1\r\nHost: x\r\n'));
    // Finishes the upgrade, then never sends its join.
    final mute = await RawPeer.tls(rig.net.port);
    await mute.upgrade();
    final watch = Stopwatch()..start();
    await until(() => tcp.done && half.done && mute.done, within: const Duration(seconds: 4), what: 'all three dropped');
    expect(watch.elapsed, lessThan(const Duration(seconds: 3)));
    expect(rig.net.connectionCount, 0);
    await rig.net.stop();
  });

  test('a member that goes quiet is dropped at the idle limit; pings keep a live one in', () async {
    const host = NetSettings(handshakeTimeout: Duration(seconds: 2), idleTimeout: Duration(milliseconds: 700), pingInterval: Duration(milliseconds: 100));
    final rig = await NetRig.start(settings: host);
    final quietKey = await DeviceKey.generate(), liveKey = await DeviceKey.generate();
    final quiet = client(quietKey), live = client(liveKey);
    // The quiet one pings far less often than the host's idle limit.
    final ql = await rig.connect(quiet, quietKey, settings: const NetSettings(pingInterval: Duration(seconds: 30)));
    final ll = await rig.connect(live, liveKey, settings: const NetSettings(pingInterval: Duration(milliseconds: 150)));
    await until(() => quiet.joined && live.joined);
    await until(() => ql.isClosed, within: const Duration(seconds: 4), what: 'the quiet member dropped');
    expect(quiet.joined, isFalse);
    expect(ll.isClosed, isFalse);
    expect(rig.host.connectedMembers, {liveKey.memberId});
    ll.close();
    await rig.net.stop();
  });

  test('the connection caps hold per address and in all', () async {
    const s = NetSettings(handshakeTimeout: Duration(seconds: 2), maxConnectionsPerAddress: 2, maxUnjoinedPerAddress: 10);
    final rig = await NetRig.start(settings: s);
    final peers = [for (var i = 0; i < 3; i++) await RawPeer.tcp(rig.net.port)];
    await until(() => peers[2].done, what: 'the third from one address refused');
    expect(peers[0].done || peers[1].done, isFalse);
    for (final p in peers) {
      p.destroy();
    }
    await rig.net.stop();
  });

  test('per-address limits count an IPv6 /64 as one address, and an IPv4 address (mapped or not) as itself', () {
    expect(netAddressGroup('2001:db8:1:2::1'), netAddressGroup('2001:db8:1:2:aaaa:bbbb:cccc:dddd'));
    expect(netAddressGroup('2001:db8:1:2::1'), '2001:db8:1:2::/64');
    expect(netAddressGroup('2001:db8:1:3::1'), isNot(netAddressGroup('2001:db8:1:2::1')));
    expect(netAddressGroup('192.0.2.7'), '192.0.2.7');
    expect(netAddressGroup('192.0.2.8'), isNot(netAddressGroup('192.0.2.7')));
    expect(netAddressGroup('::ffff:192.0.2.7'), '192.0.2.7');
    expect(netAddressGroup('not an address'), 'not an address');
  });

  test('a LAN-only host takes this device and its local network, not the internet, carrier NAT or multicast', () {
    bool lan(String a, {bool loopback = true}) => isLanAddress(InternetAddress(a), loopback: loopback);
    for (final a in [
      '10.0.0.1', '10.255.255.255', '172.16.0.1', '172.31.255.254', '192.168.1.20', '169.254.3.4', '127.0.0.1',
      '127.8.9.10', 'fe80::1', 'febf::1', '::1', '::ffff:192.168.1.20', '::ffff:10.1.2.3',
    ]) {
      expect(lan(a), isTrue, reason: a);
    }
    for (final a in [
      '8.8.8.8', '172.15.255.255', '172.32.0.1', '192.169.0.1', '11.0.0.1', '100.64.0.1', '100.127.255.254',
      '224.0.0.251', '239.255.255.250', '255.255.255.255', '0.0.0.0', '2001:db8::1', '2a00:1450::1', 'ff02::fb', '::',
      'fec0::1', '::ffff:8.8.8.8', '::ffff:100.64.0.1', '::ffff:224.0.0.1',
      // Unique local addresses, unless in this device's own prefix: overlay networks hand them out across the internet.
      'fc00::1', 'fd12:3456::1', 'fd7a:115c:a1e0::1',
    ]) {
      expect(lan(a), isFalse, reason: a);
    }
    expect(lan('127.0.0.1', loopback: false), isFalse);
    expect(lan('::1', loopback: false), isFalse);
    expect(lan('::ffff:127.0.0.1', loopback: false), isFalse);
    expect(lan('192.168.1.20', loopback: false), isTrue);
  });

  test('only authenticated admin connections take admin slots; strangers get a small pool, one per address', () async {
    final rig = await NetRig.start();
    final net = rig.net
      ..maxAdminConnections = 2
      ..adminAuthTimeout = const Duration(milliseconds: 500);
    net.onAdmin = (link) {
      link.send('hello');
      link.onMessage = (t) {
        if (link.authenticated()) link.send('in');
      };
    };
    Future<RawPeer> admin() async {
      final p = await RawPeer.tls(net.port);
      await p.upgrade(path: NetSettings.adminPath);
      return p;
    }

    Future<String> text(RawPeer p) async => utf8.decode((await p.next()).$2);

    final a = await admin();
    expect(await text(a), 'hello');
    final b = await admin();
    expect((await b.json())['t'], 'refused', reason: 'one waiting admin connection per address');
    await until(() => b.done, what: 'b closed');

    // Authenticated, a takes an admin slot and leaves the waiting pool; waiting connections take no admin slot.
    a.text('auth');
    expect(await text(a), 'in');
    final c = await admin();
    expect(await text(c), 'hello');
    net.maxAdminConnections = 1;
    c.text('auth');
    expect((await c.json())['t'], 'refused', reason: 'no admin slot left when it authenticates');
    await until(() => c.done, what: 'c closed');
    final full = await admin();
    expect((await full.json())['t'], 'refused', reason: 'with every admin slot taken, nobody waits for one');
    net.maxAdminConnections = 2;

    // A waiting connection that never authenticates is dropped at the admin deadline, before the handshake one.
    final d = await admin();
    final watch = Stopwatch()..start();
    expect(await text(d), 'hello');
    await until(() => d.done, what: 'd dropped');
    expect(watch.elapsed, lessThan(const Duration(milliseconds: 1300)));

    // The waiting pool is small in all, too.
    net
      ..maxPreAuthAdminPerAddress = 8
      ..maxPreAuthAdmin = 2;
    final e = await admin(), f = await admin(), g = await admin();
    expect(await text(e), 'hello');
    expect(await text(f), 'hello');
    expect((await g.json())['t'], 'refused');
    expect(a.done, isFalse, reason: 'the authenticated admin stays');
    await net.stop();
  });

  test('a LAN-only host still takes a member on loopback', () async {
    final net = NetHost(certificate: cert, address: InternetAddress.loopbackIPv4, settings: _fast, admission: NetAdmission.lan);
    expect(net.admission, NetAdmission.lan);
    expect(NetHost(certificate: cert).admission, NetAdmission.internetOpen, reason: 'the standalone host keeps its own --bind rules');
    await net.start();
    final s = await Socket.connect(InternetAddress.loopbackIPv4, net.port);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(net.connectionCount, 1);
    s.destroy();
    await net.stop();
  });

  test('connections not yet joined have a smaller cap of their own, and a member can still join once one goes', () async {
    const s = NetSettings(handshakeTimeout: Duration(seconds: 8), maxConnectionsPerAddress: 10, maxUnjoined: 2, maxUnjoinedPerAddress: 10);
    final rig = await NetRig.start(settings: s);
    final peers = [for (var i = 0; i < 3; i++) await RawPeer.tcp(rig.net.port)];
    await until(() => peers[2].done, within: const Duration(seconds: 2), what: 'the third unjoined connection refused at once');
    expect(peers[0].done || peers[1].done, isFalse);
    peers[0].destroy();
    await until(() => rig.net.connectionCount == 1, what: 'a slot freed');
    final key = await DeviceKey.generate();
    final c = client(key);
    final link = await rig.connect(c, key);
    await until(() => c.joined, what: 'the member welcomed');
    // A welcomed member no longer counts against the unjoined cap.
    final more = await RawPeer.tcp(rig.net.port);
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(more.done, isFalse);
    for (final p in [...peers, more]) {
      p.destroy();
    }
    link.close();
    await rig.net.stop();
  });

  test('one address group can hold only a few of the unjoined slots, so it can\'t lock out everyone else', () async {
    const s = NetSettings(handshakeTimeout: Duration(seconds: 8), maxConnectionsPerAddress: 10, maxUnjoined: 8, maxUnjoinedPerAddress: 2);
    final rig = await NetRig.start(settings: s);
    final peers = [for (var i = 0; i < 3; i++) await RawPeer.tcp(rig.net.port)];
    await until(() => peers[2].done, within: const Duration(seconds: 2), what: 'the third unjoined connection from one address refused');
    expect(peers[0].done || peers[1].done, isFalse);
    expect(rig.net.connectionCount, 2);
    for (final p in peers) {
      p.destroy();
    }
    await rig.net.stop();
  });

  test('a device let in at the door that never says hello is dropped at the hello deadline, not the admission one', () async {
    final rig = await NetRig.start(settings: const NetSettings(
        handshakeTimeout: Duration(milliseconds: 800), helloTimeout: Duration(milliseconds: 600), admissionTimeout: Duration(seconds: 20),
        idleTimeout: Duration(seconds: 20), pingInterval: Duration(milliseconds: 100), maxHostInboundBytes: 256 * 1024));
    final p = await RawPeer.tls(rig.net.port);
    expect((await p.join(await DeviceKey.generate()))['t'], 'admitted');
    final watch = Stopwatch()..start();
    while (!p.done && watch.elapsed < const Duration(seconds: 6)) {
      p.frame(9, const []);
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    expect(p.done, isTrue);
    expect(watch.elapsed, lessThan(const Duration(seconds: 3)));
    await until(() => rig.net.connectionCount == 0, what: 'the slot freed');
    // A device that does say hello in time is welcomed as usual.
    final key = await DeviceKey.generate();
    final c = client(key);
    final link = await rig.connect(c, key);
    await until(() => c.joined, what: 'the welcome');
    link.close();
    await rig.net.stop();
  });

  test('a hello waiting on the host core\'s password check is not dropped at the admission deadline', () async {
    // The check (or its place in the host core's bounded queue behind other tries) outlasts the admission deadline.
    Future<bool> slowCheck(PasswordHash h, String p) async {
      await Future<void>.delayed(const Duration(milliseconds: 1800));
      return h.verify(p);
    }

    final rig = await NetRig.start(lobby: Lobby.private, password: 'sesame', passwordCheck: slowCheck, settings: const NetSettings(
        handshakeTimeout: Duration(milliseconds: 1500), admissionTimeout: Duration(milliseconds: 600),
        idleTimeout: Duration(seconds: 20), pingInterval: Duration(milliseconds: 100), maxHostInboundBytes: 256 * 1024,
        maxUnjoinedPerAddress: 8));
    final key = await DeviceKey.generate();
    final c = SyncClient.create(schema: hostSchema, member: key.memberId, store: MemoryClientStore(), version: goodVersion(), password: 'sesame');
    final link = await rig.connect(c, key);
    await until(() => c.joined || link.isClosed, what: 'the welcome or the drop');
    expect(c.joined, isTrue, reason: 'the password check, not the joiner, was slow');
    expect(rig.host.connectedMembers, {key.memberId});
    link.close();
    await rig.net.stop();
  });

  test('a welcomed member that never reads is dropped once the host has queued about a catch-up for it', () async {
    // The queue's bound: the largest message a member accepts (a catch-up) plus one member-sized message.
    const s = NetSettings(
        handshakeTimeout: Duration(milliseconds: 1500), idleTimeout: Duration(seconds: 30), pingInterval: Duration(milliseconds: 200),
        maxHostInboundBytes: 256 * 1024, maxClientInboundBytes: 256 * 1024, maxUnjoinedPerAddress: 8);
    final rig = await NetRig.start(settings: s);
    final owner = client(ownerKey);
    final link = await rig.connect(owner, ownerKey, settings: s);
    await until(() => owner.joined, what: 'the owner joined');
    owner.edit(track(nid(1)));
    await until(() => rig.host.seq == 1);
    // A member that joins by hand, then stops reading.
    final lurkerKey = await DeviceKey.generate();
    final p = await RawPeer.tls(rig.net.port);
    expect((await p.join(lurkerKey))['t'], 'admitted');
    p.text(encodeMessage(Hello(epoch: 1, member: lurkerKey.memberId, version: goodVersion(), token: 'lurker-token-0123456789abcdefghij')));
    expect((await p.json())['t'], 'welcome');
    await until(() => rig.host.connectedMembers.contains(lurkerKey.memberId), what: 'the lurker welcomed');
    p.stopReading();
    // Edits the owner makes are sent on to the lurker: 150 KB each, up to 12 MB, far past any kernel buffer.
    for (var i = 0; i < 80 && rig.host.connectedMembers.contains(lurkerKey.memberId); i++) {
      owner.edit(SetOp(node: nid(1), field: 'name', value: 'abcdefghij'[i % 10] * 150000, author: 'x', clientSeq: 0, baseSeq: 0));
      await until(() => rig.host.seq == i + 2, what: 'edit $i confirmed');
    }
    expect(rig.host.connectedMembers, {ownerKey.memberId}, reason: 'the lurker is dropped, the owner stays');
    expect(link.isClosed, isFalse);
    p.destroy();
    link.close();
    await rig.net.stop();
  });

  test('stopping the transport ends every connection, and a replaced host drops the old one\'s', () async {
    final rig = await NetRig.start();
    final kimKey = await DeviceKey.generate();
    final c = client(kimKey);
    final link = await rig.connect(c, kimKey);
    await until(() => c.joined);
    rig.net.attach('sess1', null);
    await until(() => link.isClosed, what: 'detached host drops its members');
    await expectLater(rig.connect(client(ownerKey), ownerKey), refusedWith(NetRefusal.noSession));
    await rig.net.stop();
    expect(rig.net.description, startsWith('tls-websocket 127.0.0.1:'));
    await expectLater(Socket.connect('127.0.0.1', rig.net.port).then((s) => s.destroy()), throwsA(isA<SocketException>()));
  });

  test('an invite counts only from the signed join, once the owner admits its knock, never from a hello alone', () async {
    final inv = InviteLink.create(addresses: ['127.0.0.1'], port: 1, sessionId: 'sess1', fingerprint: cert.fingerprint);
    final rig = await NetRig.start(lobby: Lobby.private, invites: {inv.secretHash: Role.collaborator});
    final key = await DeviceKey.generate();
    // A join without the invite skips the knock; the invite then arrives in the session hello.
    final c = client(key, invite: inv.secret);
    final link = await rig.connect(c, key);
    await until(() => link.isClosed, what: 'the hello with an unknocked invite refused');
    expect(c.joined, isFalse);
    expect(rig.knocks, isEmpty);
    expect(rig.host.knownMembers, {ownerKey.memberId});
    expect(rig.host.config.invites[inv.secretHash]!.usesLeft, 5, reason: 'the invite is not spent');
    await rig.net.stop();
  });

  test('a device let in at the door but never welcomed by the host core is dropped at the deadline, pings or not', () async {
    // Pings a device the transport let in, never saying hello, until it is dropped; returns how long that took.
    Future<Duration> pingUntilDropped(NetRig rig) async {
      final p = await RawPeer.tls(rig.net.port);
      expect((await p.join(await DeviceKey.generate()))['t'], 'admitted');
      final watch = Stopwatch()..start();
      while (!p.done && watch.elapsed < const Duration(seconds: 6)) {
        p.frame(9, const []);
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      expect(p.done, isTrue, reason: 'pings alone do not hold a slot');
      await until(() => rig.net.connectionCount == 0, what: 'the slot freed');
      return watch.elapsed;
    }

    // The admission deadline, well inside the idle limit. The handshake deadline only covers TLS, the upgrade and the
    // join, and the admission or hello deadline replaces it once the device is let in, so it is long: at 800 ms a
    // loaded CI runner's TLS handshake outran it (Broken pipe in `RawPeer.tls`, PR #376's Dart 4/4, 2026-12-10).
    var rig = await NetRig.start(settings: const NetSettings(
        handshakeTimeout: Duration(seconds: 5), admissionTimeout: Duration(milliseconds: 1000),
        idleTimeout: Duration(seconds: 20), pingInterval: Duration(milliseconds: 100), maxHostInboundBytes: 256 * 1024));
    expect(await pingUntilDropped(rig), lessThan(const Duration(seconds: 3)));
    await rig.net.stop();
    // The idle limit, well inside the admission deadline: before the welcome, pings are not activity.
    rig = await NetRig.start(settings: const NetSettings(
        handshakeTimeout: Duration(seconds: 5), admissionTimeout: Duration(seconds: 20),
        idleTimeout: Duration(milliseconds: 600), pingInterval: Duration(milliseconds: 100), maxHostInboundBytes: 256 * 1024));
    expect(await pingUntilDropped(rig), lessThan(const Duration(seconds: 3)));
    // Until the welcome, the small cap holds: no member-sized message from a device the host core has not admitted.
    final q = await RawPeer.tls(rig.net.port);
    expect((await q.join(await DeviceKey.generate()))['t'], 'admitted');
    q.text('x' * 20000);
    expect(await q.closeCode(), WsClose.tooBig);
    q.destroy();
    // A welcomed member still sends member-sized messages and stays while it only pings.
    final key = await DeviceKey.generate();
    final c = client(key);
    final link = await rig.connect(c, key);
    await until(() => c.joined, what: 'the welcome');
    c.edit(track(nid(1), name: 'x' * 30000));
    await until(() => rig.host.seq == 1, what: 'a large op after the welcome');
    await Future<void>.delayed(const Duration(milliseconds: 1500));
    expect(link.isClosed, isFalse);
    link.close();
    await rig.net.stop();
  });

  test('pending knocks are capped per invite and per address, not only in all', () async {
    final invs = [for (var i = 0; i < 3; i++) InviteLink.create(addresses: ['127.0.0.1'], port: 1, sessionId: 'sess1', fingerprint: cert.fingerprint)];
    Future<NetRig> rig(int perInvite, int perAddress) => NetRig.start(
        lobby: Lobby.private, invites: {for (final inv in invs) inv.secretHash: Role.collaborator},
        settings: NetSettings(handshakeTimeout: const Duration(seconds: 3), knockTimeout: const Duration(seconds: 10),
            maxKnocksPerInvite: perInvite, maxKnocksPerAddress: perAddress));
    final peers = <RawPeer>[];
    Future<Object?> knock(InviteLink inv, NetRig r) async {
      final p = await RawPeer.tls(r.net.port);
      peers.add(p);
      final m = await p.join(await DeviceKey.generate(), invite: inv.secret);
      return m['t'] == 'knock' ? 'knock' : m['reason'];
    }

    // One invite with fresh device keys: two knocks wait, the third is turned away; another invite still knocks.
    var r = await rig(2, 10);
    expect([await knock(invs[0], r), await knock(invs[0], r), await knock(invs[0], r)], ['knock', 'knock', NetRefusal.busy]);
    expect(await knock(invs[1], r), 'knock');
    expect(r.net.knocks, hasLength(3));
    await r.net.stop();
    // One address with several invites: two knocks wait, the third is turned away.
    r = await rig(10, 2);
    expect([await knock(invs[0], r), await knock(invs[1], r), await knock(invs[2], r)], ['knock', 'knock', NetRefusal.busy]);
    expect(r.net.knocks, hasLength(2));
    await r.net.stop();
    for (final p in peers) {
      p.destroy();
    }
  });

  test('pongs to a flood of pings from a peer that does not read are not queued without bound', () async {
    final server = await RawServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final accepted = server.first;
    final peer = await Socket.connect('127.0.0.1', server.port);
    final raw = await accepted;
    if (Platform.isLinux) {
      // Small kernel buffers (SO_SNDBUF 7, SO_RCVBUF 8 on Linux), so the pongs back up in the channel quickly.
      raw.setRawOption(RawSocketOption.fromInt(RawSocketOption.levelSocket, 7, 4096));
      peer.setRawOption(RawSocketOption.fromInt(RawSocketOption.levelSocket, 8, 4096));
    }
    final channel = ByteChannel(raw);
    final accepting = WsConnection.accept(channel, maxMessageBytes: 4096);
    final got = <int>[];
    // The host resets the connection when it drops it: that error is expected here.
    final sub = peer.listen(got.addAll, onError: (Object _) {});
    peer.done.ignore();
    peer.add(ascii.encode('GET / HTTP/1.1\r\nHost: x\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n'
        'Sec-WebSocket-Key: ${base64.encode(List.filled(16, 7))}\r\nSec-WebSocket-Version: 13\r\n\r\n'));
    final ws = await accepting;
    await until(() => ascii.decode(got, allowInvalid: true).contains('\r\n\r\n'), what: 'the upgrade');
    sub.pause();
    var closed = false;
    ws.onClose = (_, _) => closed = true;
    // 3 MiB of masked pings, 125 bytes each, that the peer never reads the answers to.
    final ping = <int>[0x89, 0x80 | 125, 1, 2, 3, 4, for (var i = 0; i < 125; i++) i ^ [1, 2, 3, 4][i & 3]];
    final chunk = [for (var i = 0; i < 256; i++) ...ping];
    for (var i = 0; i < 100 && !closed; i++) {
      peer.add(chunk);
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    await until(() => closed, what: 'the flooding peer dropped');
    expect(channel.queued, lessThanOrEqualTo(64 * 1024 + 256));
    peer.destroy();
    await server.close();
  });
}
