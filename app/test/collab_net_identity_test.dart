// caw_collab's transport identities: device keys (sign, verify, stored form), the host's self-signed certificate
// and its fingerprint, invite links parsed as untrusted input, and the app's stored CollabIdentity.
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:caw/model/collab/identity.dart';
import 'package:caw_collab/caw_collab.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('device keys', () {
    test('a signature checks only for its key and message', () async {
      final a = await DeviceKey.generate(), b = await DeviceKey.generate();
      final sig = await a.sign(utf8.encode('hello'));
      expect(sig.length, 64);
      expect(await DeviceKey.verify(a.publicKey, utf8.encode('hello'), sig), isTrue);
      expect(await DeviceKey.verify(a.publicKey, utf8.encode('hellO'), sig), isFalse);
      expect(await DeviceKey.verify(b.publicKey, utf8.encode('hello'), sig), isFalse);
      expect(await DeviceKey.verify(a.publicKey.sublist(1), utf8.encode('hello'), sig), isFalse);
      final bent = List.of(sig)..[10] ^= 1;
      expect(await DeviceKey.verify(a.publicKey, utf8.encode('hello'), bent), isFalse);
    });

    test('the member id comes from the public key and is a valid author id', () async {
      final a = await DeviceKey.generate(Random(1)), b = await DeviceKey.generate(Random(2));
      expect(AuthorIds.isValid(a.memberId), isTrue);
      expect(isDeviceMemberId(a.memberId), isTrue);
      expect(a.memberId, memberIdOf(a.publicKey));
      expect(a.memberId, isNot(b.memberId));
    });

    test('the stored form round-trips; a malformed one is refused; toString leaves the seed out', () async {
      final a = await DeviceKey.generate();
      final back = await DeviceKey.fromJsonText(jsonEncode(a.toJson()));
      expect(back.memberId, a.memberId);
      expect(back.publicKey, a.publicKey);
      for (final bad in ['{}', '{"v":2,"seed":"${a.toJson()['seed']}"}', '{"v":1,"seed":"abc"}', '{"v":1,"seed":"!!"}', 'nope', 'x' * 2000]) {
        await expectLater(DeviceKey.fromJsonText(bad), throwsFormatException, reason: bad);
      }
      expect(a.toString(), isNot(contains(a.toJson()['seed'] as String)));
    });
  });

  group('the host certificate', () {
    test('its stored form round-trips with the same fingerprint, and serves TLS', () {
      final c = HostCertificate.generate();
      expect(c.fingerprint, matches(RegExp(r'^[0-9a-f]{64}$')));
      expect(c.fingerprint, certificateFingerprint(c.der));
      final back = HostCertificate.fromJson(jsonDecode(jsonEncode(c.toJson())));
      expect(back.fingerprint, c.fingerprint);
      expect(back.serverContext, returnsNormally);
      expect(c.certificatePem, startsWith('-----BEGIN CERTIFICATE-----'));
    });

    test('a key that is not the certificate\'s, or a malformed form, is refused', () {
      final a = HostCertificate.generate(), b = HostCertificate.generate();
      expect(a.fingerprint, isNot(b.fingerprint));
      final mixed = {...a.toJson(), 'key': b.toJson()['key']};
      expect(() => HostCertificate.fromJson(mixed), throwsFormatException);
      for (final bad in <Object?>[null, {}, {'v': 1, 'key': 'AA', 'cert': a.toJson()['cert']}, {'v': 2, ...a.toJson()..remove('v')}]) {
        expect(() => HostCertificate.fromJson(bad), throwsFormatException, reason: '$bad');
      }
    });
  });

  group('invite links', () {
    final fp = 'ab' * 32;
    InviteLink make({List<String> a = const ['192.168.1.20']}) =>
        InviteLink.create(addresses: a, port: 47100, sessionId: 'sess1', fingerprint: fp, random: Random(3));

    test('the string round-trips, with IPv4, IPv6 and host names', () {
      final i = make(a: ['192.168.1.20', 'fe80::1', 'my-host.local']);
      final s = i.encode();
      expect(s, startsWith('caw://join?v=1&'));
      final p = InviteLink.parse(s);
      expect(p.addresses, i.addresses);
      expect(p.port, 47100);
      expect(p.sessionId, 'sess1');
      expect(p.secret, i.secret);
      expect(p.fingerprint, fp);
      expect(p.secretHash, inviteSecretHash(i.secret));
      expect(base64Url.decode(base64Url.normalize(i.secret)).length, 16, reason: '128 bits');
      expect(i.toString(), isNot(contains(i.secret)));
    });

    test('the host\'s terms word round-trips, and is optional', () {
      final t = InviteLink.create(addresses: ['10.0.0.2'], port: 9, sessionId: 's', fingerprint: fp, terms: 'reserved');
      expect(t.encode(), endsWith('&t=reserved'));
      expect(InviteLink.parse(t.encode()).terms, 'reserved');
      expect(InviteLink.parse(make().encode()).terms, isNull);
      expect(() => InviteLink.create(addresses: ['10.0.0.2'], port: 9, sessionId: 's', fingerprint: fp, terms: 'Bad!'),
          throwsArgumentError);
      for (final bad in ['${make().encode()}&t=', '${make().encode()}&t=UPPER', '${make().encode()}&t=${'a' * 17}', '${t.encode()}&t=own']) {
        expect(() => InviteLink.parse(bad), throwsA(isA<InviteFormatError>()), reason: bad);
      }
    });

    test('a fresh invite has a fresh secret', () {
      final a = InviteLink.create(addresses: ['10.0.0.2'], port: 1, sessionId: 's', fingerprint: fp);
      final b = InviteLink.create(addresses: ['10.0.0.2'], port: 1, sessionId: 's', fingerprint: fp);
      expect(a.secret, isNot(b.secret));
    });

    test('malformed, oversized or foreign strings are refused with InviteFormatError only', () {
      final good = make().encode();
      String swap(String k, String v) => good.replaceFirst(RegExp('$k=[^&]*'), '$k=$v');
      final bad = <String, String>{
        'oversized': '$good&${'x' * 2000}',
        'another scheme': good.replaceFirst('caw://', 'http://'),
        'empty': '',
        'no fields': 'caw://join?',
        'unknown field': '$good&z=1',
        'repeated field': '$good&p=1',
        'missing field': good.replaceFirst(RegExp(r'&p=[0-9]+'), ''),
        'another version': swap('v', '3'),
        'version 2 with version 1 fields': swap('v', '2'),
        'port zero': swap('p', '0'),
        'port too big': swap('p', '70000'),
        'port not a number': swap('p', '8o'),
        'short secret': swap('k', 'abc'),
        'secret not base64url': swap('k', '${'A' * 21}+'),
        'short fingerprint': swap('f', 'abc'),
        'percent escapes': swap('s', 'se%73s1'),
        'bad session id': swap('s', 's' * 65),
        'too many addresses': swap('a', '1.1.1.1,2.2.2.2,3.3.3.3,4.4.4.4,5.5.5.5'),
        'a bad address': swap('a', '1.2.3.999'),
        'a bad host label': swap('a', '-bad.host'),
        'an empty address': swap('a', '10.0.0.1,'),
        'a field with no value sign': '$good&k',
        'spaces': good.replaceFirst('v=1', 'v= 1'),
        'an IPv6 zone': swap('a', 'fe80::1%eth0'),
      };
      for (final e in bad.entries) {
        expect(() => InviteLink.parse(e.value), throwsA(isA<InviteFormatError>()), reason: e.key);
      }
      final rnd = Random(9);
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
  });

  group('the stored identity', () {
    late Directory dir;
    setUp(() => dir = Directory.systemTemp.createTempSync('caw_identity'));
    tearDown(() => dir.deleteSync(recursive: true));

    test('the device key and host certificate are made once and kept', () async {
      final a = await CollabIdentity.open(base: dir);
      final certA = await a.hostCertificate();
      final b = await CollabIdentity.open(base: dir);
      expect(b.memberId, a.memberId);
      expect((await b.hostCertificate()).fingerprint, certA.fingerprint);
      expect(File('${dir.path}/collab/device_key.json').existsSync(), isTrue);
    });

    test('an unreadable key is set aside and a new one made', () async {
      final a = await CollabIdentity.open(base: dir);
      File('${dir.path}/collab/device_key.json').writeAsStringSync('{broken');
      final b = await CollabIdentity.open(base: dir);
      expect(b.memberId, isNot(a.memberId));
      expect(File('${dir.path}/collab/device_key.json.broken').existsSync(), isTrue);
    });
  });
}
