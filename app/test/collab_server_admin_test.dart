// caw-server's library (package:caw_collab/server.dart) without a network: the settings' bounds and round trip, the
// pairing codes (one use, tries per address, expiry), the pairing link, the QR encoder against reference symbols,
// the admin store and its private files, and the admin protocol's server side over a fake link: pairing by code
// (from the server's own network while unclaimed) and by password (tries and backoff per address), signed and
// unsigned requests, replays, other connections' nonces and rate limits.
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:caw_collab/caw_collab.dart';
import 'package:caw_collab/net/der.dart' show b64u, fromHex;
import 'package:caw_collab/server.dart';
import 'package:caw_services/sha256.dart';
import 'package:flutter_test/flutter_test.dart';

const fp = 'abababababababababababababababababababababababababababababababab';

class FakeLink implements NetAdminLink {
  FakeLink({this.address = '192.168.1.9', this.offNetwork = false});
  final sent = <Map<String, Object?>>[];
  void Function(String text)? _onMessage;
  void Function()? _onClose;
  bool closed = false, authed = false;

  /// Whether an admin slot is free when it authenticates.
  bool slotFree = true;

  @override
  final String address;
  @override
  final bool offNetwork;
  @override
  String get fingerprint => fp;
  @override
  void send(String text) => sent.add((jsonDecode(text) as Map).cast<String, Object?>());
  @override
  void close([String reason = '']) {
    if (closed) return;
    closed = true;
    _onClose?.call();
  }

  @override
  set onMessage(void Function(String text)? f) => _onMessage = f;
  @override
  set onClose(void Function()? f) => _onClose = f;
  @override
  bool authenticated() {
    if (!slotFree) {
      close('busy');
      return false;
    }
    return authed = true;
  }

  String get nonce => sent.first['nonce'] as String;

  /// Sends [m] and waits for the next message the server sends.
  Future<Map<String, Object?>> say(Map<String, Object?> m) async {
    final before = sent.length;
    _onMessage!(jsonEncode({'v': adminProtocolVersion, ...m}));
    final end = DateTime.now().add(const Duration(seconds: 5));
    while (sent.length == before) {
      if (DateTime.now().isAfter(end)) fail('no answer to ${m['t']}');
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    return sent.last;
  }

  Future<Map<String, Object?>> pair(DeviceKey key, {String? code, String? password, String name = 'Phone'}) async {
    final sig = await key.sign(adminPairSigningBytes(fingerprint: fp, nonce: nonce, name: name));
    return say({'t': 'pair', 'key': b64u(key.publicKey), 'name': name, 'code': ?code, 'password': ?password, 'sig': b64u(sig)});
  }

  Future<Map<String, Object?>> request(DeviceKey key, int seq, String op, [Map<String, Object?> args = const {}, String? nonceOverride]) async {
    final body = adminRequestBody(nonce: nonceOverride ?? nonce, seq: seq, op: op, args: args);
    final sig = await key.sign(adminRequestSigningBytes(fingerprint: fp, body: body));
    return say({'t': 'req', 'admin': key.memberId, 'body': body, 'sig': b64u(sig)});
  }
}

class FakeControl implements ServerControl {
  @override
  ServerSettings settings = ServerSettings.defaults();
  final calls = <String>[];

  @override
  Map<String, Object?> status() => {'server': 'caw-server'};
  @override
  Future<List<String>> applySettings(ServerSettings next) async {
    final r = ServerSettings.needingRestart(next.changesFrom(settings));
    settings = next;
    return r;
  }

  @override
  void restart() => calls.add('restart');
  @override
  List<Map<String, Object?>> sessions() => [];
  @override
  Future<Map<String, Object?>> openSession(SessionRequest request) async => {'id': request.id};
  @override
  void endSession(String id) => calls.add('end $id');
  @override
  void kick(String session, String member, Duration ban) => calls.add('kick $session $member ${ban.inMinutes}');
  @override
  List<Map<String, Object?>> invites(String session) => [];
  @override
  Map<String, Object?> createInvite(String session, {Role? role, int uses = 1, Duration? lifetime}) => {'id': 'x'};
  @override
  void deleteInvite(String session, String id) {}
  @override
  List<Map<String, Object?>> logs(int limit) => [];
  @override
  LiveProjects get projects => const NoLiveProjects();
  @override
  Map<String, Object?> mcpInfo({bool regenerateToken = false, bool regenerateLink = false}) => {};
  @override
  PairLink pairLink(String code) => PairLink(candidates: [InviteCandidate.inferred('127.0.0.1', 7420)], fingerprint: fp, code: code);
}

Future<bool> directCheck(PasswordHash hash, String password) async => hash.verify(password);

void main() {
  setUpAll(() => PasswordHash.floor = 1000);
  tearDownAll(() => PasswordHash.floor = PasswordHash.minIterations);

  group('settings', () {
    test('the defaults round-trip through JSON and give the documented values', () {
      final d = ServerSettings.defaults();
      final again = ServerSettings.fromJson(jsonDecode(jsonEncode(d.toJson())));
      expect(again.changesFrom(d), isEmpty);
      expect(d.port, defaultServerPort);
      expect(d.bind, '::');
      expect(d.admission, NetAdmission.internetInvited);
      expect(d.listed, isFalse, reason: 'unlisted unless the host opts in');
      expect(d.portMapping, isTrue);
      expect(d.mcpEnabled, isFalse);
      expect(d.host.problem, isNull);
    });

    test('a patch changes only what it names and says what waits for a restart', () {
      final d = ServerSettings.defaults();
      final n = d.patched({'listed': true, 'port': 7500, 'session': {'maxMembers': 4}, 'mcp': {'enabled': true}});
      expect(n.changesFrom(d), unorderedEquals(['listed', 'port', 'session.maxMembers', 'mcp.enabled']));
      expect(ServerSettings.needingRestart(n.changesFrom(d)), unorderedEquals(['port', 'session.maxMembers']));
      expect(n.host.maxMembers, 4);
      expect(n.net.maxConnections, d.net.maxConnections);
    });

    test('out-of-range, unknown and malformed values are refused with the field named', () {
      void bad(Object? patch, String message) =>
          expect(() => ServerSettings.defaults().patched(patch), throwsA(isA<SettingsError>().having((e) => e.message, 'message', contains(message))));
      bad({'port': 0}, 'port must be 1 to 65535');
      bad({'port': '7420'}, 'port must be a whole number');
      bad({'nope': 1}, 'unknown setting "nope"');
      bad({'limits': {'nope': 1}}, 'limits has an unknown key "nope"');
      bad({'limits': 3}, 'limits must be an object');
      bad({'admission': 'everyone'}, 'admission must be one of');
      bad({'bind': 'not an address!'}, 'bind is neither');
      bad({'advertise': ['a', 'b', 'c', 'd', 'e']}, 'advertise holds over 4');
      bad({'advertise': ['bad address!']}, 'advertise entry');
      bad({'session': {'maxMembers': 10, 'maxKnownMembers': 5}}, 'maxKnownMembers must be at least');
      bad({'mcp': {'port': 7420}}, 'mcp.port must differ from port');
      bad({'mcp': {'session': '../x'}}, 'mcp.session is not a session id');
      bad({'storage': {'maxBlobBytes': 4 << 30, 'blobQuotaBytes': 1 << 30}}, 'maxBlobBytes must not be over');
      bad({'version': 2}, 'version must be 1');
      bad([], 'must be a JSON object');
    });
  });

  group('pairing codes', () {
    test('a code works once, ignoring case, dashes and look-alike letters, and is dropped when used', () {
      final codes = PairingCodes(random: Random(1));
      final c = codes.issue(lifetime: const Duration(minutes: 5));
      expect(c.code, matches(RegExp(r'^[0-9A-Z]{5}-[0-9A-Z]{5}$')));
      expect(codes.check(c.code.toLowerCase().replaceAll('-', ' ').replaceAll('0', 'o').replaceAll('1', 'l'), from: '192.168.1.9', tries: 3),
          PairCheck.ok);
      expect(codes.pending, isFalse, reason: 'a used code is gone, so an unclaimed server prints a new one');
      expect(codes.check(c.code, from: '192.168.1.9', tries: 3), PairCheck.none, reason: 'used up');
    });

    test('wrong tries count against the address that made them, not the code or anyone else', () {
      var now = 0;
      final codes = PairingCodes(clock: () => now, random: Random(2));
      final c = codes.issue(lifetime: const Duration(minutes: 30));
      for (var i = 0; i < 2; i++) {
        expect(codes.check('AAAAA-AAAA$i', from: '203.0.113.7', tries: 2), PairCheck.wrong);
      }
      expect(codes.check(c.code, from: '203.0.113.7', tries: 2), PairCheck.limited, reason: 'out of tries: not even compared');
      expect(codes.triesLeft('203.0.113.7', 2), 0);
      expect(codes.live, hasLength(1), reason: 'the code is not burnt');
      // An IPv6 address counts by its /64: a fresh address in the same network has no fresh tries.
      expect(codes.check('AAAAA-AAAAA', from: '2001:db8:1:2::1', tries: 2), PairCheck.wrong);
      expect(codes.check('AAAAA-AAAAB', from: '2001:db8:1:2::ffff', tries: 2), PairCheck.wrong);
      expect(codes.check(c.code, from: '2001:db8:1:2:abcd::9', tries: 2), PairCheck.limited);
      expect(codes.check('AAAAA-AAAAA', from: '::ffff:203.0.113.7', tries: 2), PairCheck.limited, reason: 'a mapped IPv4 address is that address');
      // The person on the server's network still pairs with the same code.
      expect(codes.check(c.code, from: '192.168.1.20', tries: 2), PairCheck.ok);
      // An address's tries come back after the window.
      codes.issue(lifetime: const Duration(hours: 2));
      now += const Duration(hours: 1).inMilliseconds;
      expect(codes.check('AAAAA-AAAAA', from: '203.0.113.7', tries: 2), PairCheck.wrong);
    });

    test('an expired code is refused', () {
      var now = 0;
      final codes = PairingCodes(clock: () => now);
      final c = codes.issue(lifetime: const Duration(minutes: 1));
      now = 60 * 1000;
      expect(codes.check(c.code, from: '192.168.1.9', tries: 5), PairCheck.none);
      expect(codes.pending, isFalse);
    });
  });

  test('the pairing link round-trips and malformed links are refused', () {
    final link = PairLink(
        candidates: [InviteCandidate.inferred('192.168.1.20', 7420), InviteCandidate(InviteCandidateKind.v6, '2001:db8::5', 7420)],
        fingerprint: fp, code: '7K3QX-M2D9P');
    final text = link.encode();
    expect(text, startsWith('caw://pair?v=1&'));
    final back = PairLink.parse(text);
    expect(back.fingerprint, fp);
    expect(back.code, '7K3QX-M2D9P');
    expect(back.candidates.map((c) => c.encode()), ['lan:192.168.1.20:7420', 'v6:2001:db8::5:7420']);
    expect(link.toString(), isNot(contains('7K3QX')), reason: 'never the code');
    for (final bad in [
      'caw://join?v=1', '$text&x=1', text.replaceFirst('v=1', 'v=2'), text.replaceFirst('&k=7K3QX-M2D9P', ''),
      text.replaceFirst('k=7K3QX-M2D9P', 'k=7K3QX'), 'caw://pair?v=1&c=lan:1.2.3.4:99999&f=${b64u(fromHex(fp)!)}&k=7K3QX-M2D9P',
      '$text${'a' * 600}', text.replaceFirst('lan:', 'lan<'),
    ]) {
      expect(() => PairLink.parse(bad), throwsFormatException, reason: bad);
    }
  });

  group('QR codes', () {
    // Reference symbols from Python's qrcode 8.x (the same text, level and mask), as SHA-256 of the module rows.
    String modules(QrCode q) => [for (var y = 0; y < q.size; y++) for (var x = 0; x < q.size; x++) q.dark(x, y) ? '1' : '0'].join();

    test('match reference symbols', () {
      final link = 'caw://pair?v=1&a=lan:192.168.1.20:7420,v6:2001:db8::5:7420&f=$fp&k=7K3QX-M2D9P';
      final a = QrCode.encode(link, mask: 3);
      expect(a.version, 8);
      expect(sha256Hex(utf8.encode(modules(a))), 'e9c776f44b1d9381a3f9441a00a833ca63e2ebbf1d690266cfc91428f2153659');
      final b = QrCode.encode('hello', ecc: QrEcc.l, mask: 6);
      expect(b.version, 1);
      expect(sha256Hex(utf8.encode(modules(b))), '824fad51813a147d55a4e2a120a277e4e20505e0d8b88e84c2454ee04b500ac7');
    });

    test('draw in half blocks with a quiet zone, and refuse text that fits no version', () {
      final q = QrCode.encode('caw');
      final lines = q.toTerminal().trimRight().split('\n');
      expect(lines.first.length, q.size + 4);
      expect(lines.length, ((q.size + 4) / 2).ceil());
      expect(() => QrCode.encode('x' * 2000), throwsArgumentError);
    });
  });

  group('admin store', () {
    late Directory dir;
    setUp(() => dir = Directory.systemTemp.createTempSync('caw_admins_'));
    tearDown(() => dir.deleteSync(recursive: true));

    test('keeps admins and the password hash across loads, and never removes the last admin', () async {
      final path = '${dir.path}/admins.json';
      final a = await DeviceKey.generate(), b = await DeviceKey.generate();
      final s = AdminStore.load(path);
      expect(s.claimed, isFalse);
      s.add(a.publicKey, 'Phone\u0000 one');
      s.add(b.publicKey, 'x' * 100);
      s.setPassword(PasswordHash.create('backup-password', iterations: 1000));
      final again = AdminStore.load(path);
      expect(again.admins.map((r) => r.id), [a.memberId, b.memberId]);
      expect(again.admins.first.name, 'Phone one');
      expect(again.admins.last.name.length, AdminStore.maxNameChars);
      expect(again.password!.verify('backup-password'), isTrue);
      expect(again.remove(a.memberId), isTrue);
      expect(() => again.remove(b.memberId), throwsStateError);
      File(path).writeAsStringSync('{"v":1,"admins":[{"key":"short","name":"x","added":1}]}');
      expect(() => AdminStore.load(path), throwsFormatException);
    });

    test('private files are owner-only, replaced atomically and never written through a link', () {
      final folder = '${dir.path}/data';
      final path = '$folder/admins.json';
      writePrivateFile(path, 'one');
      expect(File(path).readAsStringSync(), 'one');
      if (!Platform.isWindows) {
        expect(File(path).statSync().mode & 0x1ff, 0x180, reason: 'mode 600');
        expect(Directory(folder).statSync().mode & 0x1ff, 0x1c0, reason: 'a folder it makes is 700');
        Process.runSync('chmod', ['755', folder]);
        ensurePrivateDir(folder);
        expect(Directory(folder).statSync().mode & 0x1ff, 0x1c0, reason: 'the data folder is made 700 again');
        // A link planted at the file's name is replaced, and what it pointed at is left alone.
        final victim = File('${dir.path}/victim')..writeAsStringSync('keep');
        File(path).deleteSync();
        Link(path).createSync(victim.path);
        writePrivateFile(path, 'two');
        expect(victim.readAsStringSync(), 'keep');
        expect(FileSystemEntity.isLinkSync(path), isFalse);
        expect(File(path).readAsStringSync(), 'two');
        expect(File(path).statSync().mode & 0x1ff, 0x180);
      }
      expect(Directory(folder).listSync().map((e) => e.uri.pathSegments.last), ['admins.json'], reason: 'no temporary file left');
    });
  });

  group('admin service', () {
    late AdminStore store;
    late PairingCodes codes;
    late FakeControl control;
    late AdminService svc;
    late FakeLink link;
    late DeviceKey phone;
    var now = 0;

    setUp(() async {
      now = 0;
      store = AdminStore.empty();
      codes = PairingCodes(clock: () => now);
      control = FakeControl();
      svc = AdminService(
          store: store, codes: codes, control: control, passwordCheck: directCheck, passwordIterations: 1000, clock: () => now);
      link = FakeLink();
      svc.accept(link);
      phone = await DeviceKey.generate();
    });

    FakeLink another({String address = '192.168.1.9', bool offNetwork = false, AdminService? via}) {
      final l = FakeLink(address: address, offNetwork: offNetwork);
      (via ?? svc).accept(l);
      return l;
    }

    test('greets with a fresh nonce and the fingerprint', () {
      final hello = link.sent.single;
      expect(hello['t'], 'admin-hello');
      expect(hello['fingerprint'], fp);
      expect(hello['claimed'], isFalse);
      expect(another().nonce, isNot(link.nonce));
    });

    test('a pairing code makes the device an admin; then its signed requests are carried out', () async {
      final code = codes.issue(lifetime: const Duration(minutes: 5));
      final r = await link.pair(phone, code: code.code);
      expect(r['t'], 'paired');
      expect(r['admin'], phone.memberId);
      expect(link.authed, isTrue);
      expect(store.byId(phone.memberId), isNotNull);
      final status = await link.request(phone, 1, AdminOps.status);
      expect(status['ok'], isTrue);
      expect((status['data'] as Map)['admins'], 1);
      final set = await link.request(phone, 2, AdminOps.settingsSet, {'patch': {'listed': true, 'port': 7600}});
      expect(set['ok'], isTrue, reason: '$set');
      expect((set['data'] as Map)['restartNeeded'], ['port']);
      expect(control.settings.listed, isTrue);
      final got = await link.request(phone, 3, AdminOps.settingsGet);
      expect(((got['data'] as Map)['settings'] as Map)['port'], 7600);
      final bad = await link.request(phone, 4, AdminOps.settingsSet, {'patch': {'port': 70000}});
      expect(bad['ok'], isFalse);
      expect((bad['error'] as Map)['code'], AdminErrors.badArgs);
      expect(control.settings.port, 7600, reason: 'a refused patch changes nothing');
      final kick = await link.request(phone, 5, AdminOps.membersKick, {'session': 'band', 'member': 'abc', 'minutes': 3});
      expect(kick['ok'], isTrue);
      expect(control.calls, ['kick band abc 3']);
      final live = await link.request(phone, 6, AdminOps.projectsSetLive, {'project': 'p', 'live': true});
      expect((live['error'] as Map)['code'], AdminErrors.unavailable);
      final unknown = await link.request(phone, 7, 'nope');
      expect((unknown['error'] as Map)['code'], AdminErrors.unknownOp);
      final more = await link.request(phone, 8, AdminOps.adminsPairingCode);
      expect(PairLink.parse((more['data'] as Map)['link'] as String).code, (more['data'] as Map)['code']);
    });

    test('a wrong, used or missing code is refused, and a connection gets three tries', () async {
      expect(((await link.pair(phone, code: 'AAAAA-AAAAA'))['error'] as Map)['code'], AdminErrors.noCode);
      final code = codes.issue(lifetime: const Duration(minutes: 5));
      expect(((await link.pair(phone, code: 'AAAAA-AAAAA'))['error'] as Map)['code'], AdminErrors.badCode);
      expect(link.closed, isFalse);
      await link.pair(phone, code: 'AAAAA-AAAAB');
      expect(link.closed, isTrue, reason: 'three tries on one connection');
      expect(store.claimed, isFalse);
      final l2 = another();
      expect((await l2.pair(phone, code: code.code))['t'], 'paired');
      final l3 = another();
      expect(((await l3.pair(await DeviceKey.generate(), code: code.code))['error'] as Map)['code'], AdminErrors.noCode);
    });

    test('wrong codes use up the guessing address\'s tries, never the code for anyone else', () async {
      control.settings = control.settings.patched({'pairing': {'attempts': 4}});
      svc = AdminService(
          store: store, codes: codes, control: control, passwordCheck: directCheck, passwordIterations: 1000,
          clock: () => now, pairFromAnywhere: true);
      final code = codes.issue(lifetime: const Duration(minutes: 5));
      // A stranger guesses over many connections, and from fresh addresses in one IPv6 /64.
      for (var i = 0; i < 4; i++) {
        final l = another(address: '2001:db8:5:6::${i + 1}', offNetwork: true, via: svc);
        expect(((await l.pair(await DeviceKey.generate(), code: 'AAAAA-AAAA$i'))['error'] as Map)['code'], AdminErrors.badCode);
      }
      final out = another(address: '2001:db8:5:6::99', offNetwork: true, via: svc);
      expect(((await out.pair(await DeviceKey.generate(), code: code.code))['error'] as Map)['code'], AdminErrors.rateLimited,
          reason: 'that network is out of tries, even with the right code');
      expect(store.claimed, isFalse);
      final owner = another(via: svc);
      expect((await owner.pair(phone, code: code.code))['t'], 'paired', reason: 'the code still works for its owner');
    });

    test('an unclaimed server takes codes only from its own network, unless started to take them from anywhere', () async {
      final code = codes.issue(lifetime: const Duration(minutes: 5));
      for (final (address, label) in [('203.0.113.7', 'public'), ('100.64.3.4', 'shared 100.64/10'), ('fd7a:115c:a1e0::5', 'foreign ULA')]) {
        final l = another(address: address, offNetwork: true);
        expect(((await l.pair(await DeviceKey.generate(), code: code.code))['error'] as Map)['code'], AdminErrors.notFromHere,
            reason: label);
      }
      expect(codes.live, hasLength(1), reason: 'a refused address costs the code nothing');
      expect(codes.triesLeft('203.0.113.7', control.settings.pairingAttempts), control.settings.pairingAttempts,
          reason: 'and is not compared at all');

      final anywhere = AdminService(
          store: store, codes: codes, control: control, passwordCheck: directCheck, passwordIterations: 1000,
          clock: () => now, pairFromAnywhere: true);
      final remote = another(address: '203.0.113.7', offNetwork: true, via: anywhere);
      expect((await remote.pair(phone, code: code.code))['t'], 'paired', reason: '--pair-from-anywhere');

      // Claimed: a code an admin asked for works from anywhere.
      final more = codes.issue(lifetime: const Duration(minutes: 5));
      final laptop = another(address: '198.51.100.4', offNetwork: true);
      expect((await laptop.pair(await DeviceKey.generate(), code: more.code))['t'], 'paired');
    });

    test('an admin that authenticates with every admin slot taken is closed', () async {
      final code = codes.issue(lifetime: const Duration(minutes: 5));
      link.slotFree = false;
      expect((await link.pair(phone, code: code.code))['t'], 'paired', reason: 'it is an admin now');
      expect(link.closed, isTrue, reason: 'but holds no slot');
      final again = another()..slotFree = false;
      final body = adminRequestBody(nonce: again.nonce, seq: 1, op: 'status');
      final sig = await phone.sign(adminRequestSigningBytes(fingerprint: fp, body: body));
      again._onMessage!(jsonEncode({'v': adminProtocolVersion, 't': 'req', 'admin': phone.memberId, 'body': body, 'sig': b64u(sig)}));
      for (var i = 0; i < 200 && !again.closed; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      expect(again.closed, isTrue);
      expect(again.sent.where((m) => m['t'] == 'res'), isEmpty, reason: 'no answer on a connection without a slot');
    });

    test('a pairing whose signature is not the key\'s is refused', () async {
      final code = codes.issue(lifetime: const Duration(minutes: 5));
      final other = await DeviceKey.generate();
      final sig = await other.sign(adminPairSigningBytes(fingerprint: fp, nonce: link.nonce, name: 'Phone'));
      final r = await link.say({'t': 'pair', 'key': b64u(phone.publicKey), 'name': 'Phone', 'code': code.code, 'sig': b64u(sig)});
      expect((r['error'] as Map)['code'], AdminErrors.unauthorized);
      expect(codes.live, isNotEmpty, reason: 'a bad signature costs no try of the code');
    });

    test('the admin password is the backup way in, with a limit on tries per address', () async {
      expect(((await link.pair(phone, password: 'whatever!'))['error'] as Map)['code'], AdminErrors.noPassword);
      store.setPassword(PasswordHash.create('correct horse', iterations: 1000));
      expect(((await link.pair(phone, password: 'wrong one'))['error'] as Map)['code'], AdminErrors.badPassword);
      expect((await another().pair(phone, password: 'correct horse'))['t'], 'paired', reason: 'one typo costs no wait');
      Future<String?> tryFrom(String address, String password) async =>
          ((await another(address: address).pair(await DeviceKey.generate(), password: password))['error'] as Map?)?['code'] as String?;
      for (var i = 0; i < 5; i++) {
        expect(await tryFrom('192.168.1.50', 'correct horse'), isNull, reason: 'try $i');
      }
      expect(await tryFrom('192.168.1.50', 'correct horse'), AdminErrors.rateLimited, reason: 'five tries a minute by default');
      expect(await tryFrom('192.168.1.51', 'correct horse'), isNull, reason: 'another address is not held back');
    });

    test('wrong admin passwords back off exponentially, per address', () async {
      control.settings = control.settings.patched({'pairing': {'passwordTriesPerMinute': 10}});
      store.setPassword(PasswordHash.create('correct horse', iterations: 1000));
      Future<String?> tryFrom(String address, String password) async =>
          ((await another(address: address).pair(await DeviceKey.generate(), password: password))['error'] as Map?)?['code'] as String?;
      expect(await tryFrom('203.0.113.7', 'wrong one'), AdminErrors.badPassword);
      expect(await tryFrom('203.0.113.7', 'wrong two'), AdminErrors.badPassword, reason: 'the first failure is free');
      expect(await tryFrom('203.0.113.7', 'correct horse'), AdminErrors.rateLimited, reason: 'then 1 s');
      expect(await tryFrom('2001:db8::1', 'correct horse'), isNull, reason: 'others are not held back');
      now += 1000;
      expect(await tryFrom('203.0.113.7', 'wrong three'), AdminErrors.badPassword);
      now += 1000;
      expect(await tryFrom('203.0.113.7', 'correct horse'), AdminErrors.rateLimited, reason: 'then 2 s');
      now += 1000;
      expect(await tryFrom('203.0.113.7', 'wrong four'), AdminErrors.badPassword);
      expect(AdminService.passwordBackoff(3), const Duration(seconds: 2));
      expect(AdminService.passwordBackoff(4), const Duration(seconds: 4));
      expect(AdminService.passwordBackoff(40), AdminService.maxPasswordBackoff);
      now += 4000;
      expect(await tryFrom('203.0.113.7', 'correct horse'), isNull, reason: 'after 4 s');
      expect(await tryFrom('203.0.113.7', 'wrong five'), AdminErrors.badPassword, reason: 'a success starts over');
    });

    test('an admin password needs at least 12 characters', () async {
      store.add(phone.publicKey, 'Phone');
      final short = await link.request(phone, 1, AdminOps.adminsSetPassword, {'password': 'elevenchars'});
      expect((short['error'] as Map)['code'], AdminErrors.badArgs);
      expect(store.password, isNull);
      expect((await link.request(phone, 2, AdminOps.adminsSetPassword, {'password': 'twelve chars'}))['ok'], isTrue);
      expect(store.password!.verify('twelve chars'), isTrue);
    });

    test('unsigned requests, other keys, replays and other connections\' nonces are refused', () async {
      store.add(phone.publicKey, 'Phone');
      final unsigned = await link.say({'t': 'req', 'admin': phone.memberId, 'body': adminRequestBody(nonce: link.nonce, seq: 1, op: 'status')});
      expect((unsigned['error'] as Map)['code'], AdminErrors.unauthorized);
      expect(link.closed, isTrue);

      final l2 = another();
      final stranger = await DeviceKey.generate();
      expect(((await l2.request(stranger, 1, AdminOps.status))['error'] as Map)['code'], AdminErrors.unauthorized);

      final l3 = another();
      final forged = adminRequestBody(nonce: l3.nonce, seq: 1, op: 'status');
      final sig = await stranger.sign(adminRequestSigningBytes(fingerprint: fp, body: forged));
      final r = await l3.say({'t': 'req', 'admin': phone.memberId, 'body': forged, 'sig': b64u(sig)});
      expect((r['error'] as Map)['code'], AdminErrors.unauthorized, reason: 'signed by another key than the admin it names');

      final l4 = another();
      expect((await l4.request(phone, 5, AdminOps.status))['ok'], isTrue);
      expect(((await l4.request(phone, 5, AdminOps.status))['error'] as Map)['code'], AdminErrors.replay);
      expect(l4.closed, isTrue);

      final l5 = another(), l6 = another();
      expect(((await l6.request(phone, 1, AdminOps.status, const {}, l5.nonce))['error'] as Map)['code'], AdminErrors.replay,
          reason: 'a request made for another connection');

      final l7 = another();
      final ok = await l7.request(phone, 1, AdminOps.status);
      final again = await l7.say({'t': 'req', 'admin': phone.memberId, 'body': adminRequestBody(nonce: l7.nonce, seq: 1, op: 'status'),
        'sig': b64u(await phone.sign(adminRequestSigningBytes(fingerprint: fp, body: adminRequestBody(nonce: l7.nonce, seq: 1, op: 'status'))))});
      expect(ok['ok'], isTrue);
      expect((again['error'] as Map)['code'], AdminErrors.replay, reason: 'the same signed request again');
    });

    test('malformed messages close the connection, and requests past the per-minute limit are refused', () async {
      store.add(phone.publicKey, 'Phone');
      control.settings = control.settings.patched({'limits': {'adminRequestsPerMinute': 10}});
      for (var i = 1; i <= 10; i++) {
        expect((await link.request(phone, i, AdminOps.status))['ok'], isTrue);
      }
      expect(((await link.request(phone, 11, AdminOps.status))['error'] as Map)['code'], AdminErrors.rateLimited);
      final l2 = another();
      expect(((await l2.say({'t': 'what'}))['error'] as Map)['code'], AdminErrors.invalid);
      expect(l2.closed, isTrue);
      final l3 = another();
      final args = await l3.request(phone, 1, AdminOps.membersKick, {'session': '../x', 'member': 'abc'});
      expect((args['error'] as Map)['code'], AdminErrors.badArgs);
    });
  });
}
