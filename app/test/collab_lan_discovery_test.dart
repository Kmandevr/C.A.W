// LAN discovery (lib/platform/nsd.dart) over a fake "caw/nsd" channel: register, discover and stop reach the
// platform, discovered records are validated and bounded as untrusted input, and an advertisement's TXT record
// carries no secret.
import 'dart:convert';

import 'package:caw/platform/nsd.dart';
import 'package:caw_collab/caw_collab.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

const _channel = MethodChannel('caw/nsd');
final _fingerprint = 'ab' * 32;

Map<String, Object?> record({
  String name = 'Song',
  String host = '192.168.1.20',
  int port = 40123,
  Map<String, Object?>? txt,
}) =>
    {
      'name': name,
      'host': host,
      'port': port,
      'txt': txt ?? {'v': Uint8List.fromList(utf8.encode('1.0')), 'n': Uint8List.fromList(utf8.encode('Song')), 'f': 'abababababababab'},
    };

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late List<MethodCall> calls;
  Object? answer;

  setUp(() {
    calls = [];
    answer = true;
    messenger.setMockMethodCallHandler(_channel, (call) async {
      calls.add(call);
      return answer;
    });
  });
  tearDown(() => messenger.setMockMethodCallHandler(_channel, null));

  Future<void> fromPlatform(String method, Object? args) async {
    await messenger.handlePlatformMessage(_channel.name, _channel.codec.encodeMethodCall(MethodCall(method, args)), (_) {});
  }

  group('advertising', () {
    test('register sends the service type, the port and the non-secret TXT record; unregister stops it', () async {
      final d = ChannelLanDiscovery(channel: _channel);
      final advert = SessionAdvert(displayName: 'Song', port: 40123, fingerprint: _fingerprint);
      expect(await d.register(advert), isTrue);
      expect(calls.single.method, 'register');
      final args = calls.single.arguments as Map;
      expect(args['type'], cawServiceType);
      expect(args['port'], 40123);
      expect(args['name'], 'Song');
      expect(args['txt'], {'v': '${collabProtocol.major}.${collabProtocol.minor}', 'n': 'Song', 'f': 'abababababababab'});
      await d.unregister();
      expect(calls.last.method, 'unregister');
    });

    test('a refused or missing platform answers false, never throws', () async {
      answer = false;
      final d = ChannelLanDiscovery(channel: _channel);
      expect(await d.register(SessionAdvert(displayName: 'x', port: 1, fingerprint: _fingerprint)), isFalse);
      messenger.setMockMethodCallHandler(_channel, (call) async => throw PlatformException(code: 'nsd'));
      expect(await d.register(SessionAdvert(displayName: 'x', port: 1, fingerprint: _fingerprint)), isFalse);
      expect(await d.startDiscovery(), isFalse);
      messenger.setMockMethodCallHandler(_channel, null);
      expect(await d.register(SessionAdvert(displayName: 'x', port: 1, fingerprint: _fingerprint)), isFalse);
    });

    test('the advert checks its port and fingerprint and cleans its name', () {
      expect(() => SessionAdvert(displayName: 'a', port: 0, fingerprint: _fingerprint), throwsArgumentError);
      expect(() => SessionAdvert(displayName: 'a', port: 65536, fingerprint: _fingerprint), throwsArgumentError);
      expect(() => SessionAdvert(displayName: 'a', port: 1, fingerprint: 'abc'), throwsArgumentError);
      expect(() => SessionAdvert(displayName: 'a', port: 1, fingerprint: 'zz' * 32), throwsArgumentError);
      expect(SessionAdvert(displayName: '  My\n\tsong\u202e  ', port: 1, fingerprint: _fingerprint).displayName, 'My song');
      expect(SessionAdvert(displayName: '\u0000', port: 1, fingerprint: _fingerprint).displayName, 'C.A.W session');
      final long = SessionAdvert(displayName: 'ü' * 100, port: 1, fingerprint: _fingerprint).displayName;
      expect(long.runes.length, lessThanOrEqualTo(NsdLimits.maxNameChars));
      expect(utf8.encode(long).length, lessThanOrEqualTo(NsdLimits.maxNameBytes));
      expect(SessionAdvert(displayName: 'a', port: 1, fingerprint: _fingerprint.toUpperCase()).fingerprintPrefix, 'abababababababab');
    });

    test('no secret ends up in the TXT record or the channel arguments', () async {
      final cert = HostCertificate.generate();
      final invite = InviteLink.create(addresses: ['192.168.1.20'], port: 40123, sessionId: 'sess-secret-1', fingerprint: cert.fingerprint);
      const ownerToken = 'owner-token-0123456789abcdefghijklmnop';
      final advert = SessionAdvert(displayName: 'Song', port: invite.port, fingerprint: cert.fingerprint);
      final d = ChannelLanDiscovery(channel: _channel);
      await d.register(advert);
      final sent = jsonEncode(calls.single.arguments);
      final keyJson = jsonEncode(cert.toJson());
      for (final secret in [invite.secret, invite.secretHash, ownerToken, invite.sessionId, invite.toString(), cert.fingerprint,
          (cert.toJson()['key'] as String)]) {
        expect(sent.contains(secret), isFalse, reason: 'the advertisement carries $secret');
      }
      expect(keyJson.contains(advert.fingerprintPrefix), isFalse);
      expect(advert.txt.keys.toSet(), SessionTxt.keys);
      expect(advert.fingerprintPrefix.length, NsdLimits.fingerprintPrefixLength);
      expect(cert.fingerprint.startsWith(advert.fingerprintPrefix), isTrue);
    });
  });

  group('discovery', () {
    test('start, found, lost and stop', () async {
      final d = ChannelLanDiscovery(channel: _channel);
      final lists = <List<DiscoveredSession>>[];
      d.sessions.listen(lists.add);
      expect(await d.startDiscovery(), isTrue);
      expect(calls.single.method, 'startDiscovery');
      expect((calls.single.arguments as Map)['type'], cawServiceType);
      await fromPlatform('found', record());
      await fromPlatform('found', record(name: 'Other', host: 'fe80::1', port: 50000));
      expect(d.current.map((s) => s.serviceName), ['Song', 'Other']);
      final s = d.current.first;
      expect(s.address, '192.168.1.20');
      expect(s.port, 40123);
      expect(s.displayName, 'Song');
      expect(s.protocol, collabProtocol);
      expect(s.compatible, isTrue);
      expect(s.matchesFingerprint(_fingerprint), isTrue);
      expect(s.matchesFingerprint('cd' * 32), isFalse);
      // The same name again replaces its entry.
      await fromPlatform('found', record(port: 40124));
      expect(d.current.length, 2);
      expect(d.current.first.port, 40124);
      await fromPlatform('lost', {'name': 'Song'});
      expect(d.current.map((s) => s.serviceName), ['Other']);
      await d.stopDiscovery();
      expect(calls.last.method, 'stopDiscovery');
      expect(d.current, isEmpty);
      await Future<void>.delayed(Duration.zero);
      expect(lists.last, isEmpty);
      // Records after the stop are ignored.
      await fromPlatform('found', record());
      expect(d.current, isEmpty);
    });

    test('a newer major protocol is listed but not compatible', () async {
      final s = parseDiscoveredSession(record(txt: {'v': '${collabProtocol.major + 1}.0', 'f': 'abababababababab'}))!;
      expect(s.compatible, isFalse);
      expect(s.displayName, 'Song', reason: 'falls back to the service name');
    });

    test('the list is bounded', () async {
      final d = ChannelLanDiscovery(channel: _channel);
      await d.startDiscovery();
      for (var i = 0; i < NsdLimits.maxSessions + 10; i++) {
        await fromPlatform('found', record(name: 'S$i'));
      }
      expect(d.current.length, NsdLimits.maxSessions);
      await fromPlatform('lost', {'name': 'S0'});
      await fromPlatform('found', record(name: 'late'));
      expect(d.current.last.serviceName, 'late');
    });

    test('malformed, oversized and hostile records are dropped', () async {
      final good = record();
      expect(parseDiscoveredSession(good), isNotNull);
      final bad = <Object?>[
        null,
        'text',
        {...good, 'name': 1},
        {...good, 'name': ''},
        {...good, 'name': 'x' * 64},
        {...good, 'host': 'not-an-address'},
        {...good, 'host': '224.0.0.251'},
        {...good, 'host': '0.0.0.0'},
        {...good, 'host': '255.255.255.255'},
        {...good, 'host': '::'},
        {...good, 'port': 0},
        {...good, 'port': 70000},
        {...good, 'port': '80'},
        {...good, 'txt': 'v=1.0'},
        record(txt: {'f': 'abababababababab'}),
        record(txt: {'v': '1.0'}),
        record(txt: {'v': '1', 'f': 'abababababababab'}),
        record(txt: {'v': '1.0.0', 'f': 'abababababababab'}),
        record(txt: {'v': '1.0', 'f': 'ABABABABABABABAB'}),
        record(txt: {'v': '1.0', 'f': 'abab'}),
        record(txt: {'v': '1.0', 'f': 'abababababababab', 'n': Uint8List.fromList([0xff, 0xfe])}),
        record(txt: {'v': '1.0', 'f': 'abababababababab', 'n': 'x' * 256}),
        record(txt: {'v': '1.0', 'f': 'abababababababab', 'n': Uint8List(256)}),
        record(txt: {'v': '1.0', 'f': 'abababababababab', 'toolongkey': 'x'}),
        record(txt: {'v': '1.0', 'f': 'abababababababab', '': 'x'}),
        record(txt: {'v': '1.0', 'f': 'abababababababab', 'n': 5}),
        record(txt: {'v': '1.0', 'f': 'abababababababab', 'n': [300]}),
        record(txt: {'v': '1.0', 'f': 'abababababababab', for (var i = 0; i < 20; i++) 'k$i': 'x'}),
        record(txt: {'v': '1.0', 'f': 'abababababababab', for (var i = 0; i < 6; i++) 'k$i': 'x' * 250}),
      ];
      for (final b in bad) {
        expect(parseDiscoveredSession(b), isNull, reason: '$b');
      }
      final d = ChannelLanDiscovery(channel: _channel);
      await d.startDiscovery();
      for (final b in bad) {
        await fromPlatform('found', b);
      }
      await fromPlatform('lost', 'Song');
      await fromPlatform('lost', null);
      await fromPlatform('unknown', null);
      expect(d.current, isEmpty);
    });

    test('names are cleaned before they are shown, and unknown TXT keys are ignored', () {
      final s = parseDiscoveredSession(record(txt: {
        'v': '1.0',
        'f': 'abababababababab',
        'n': 'Evil\u202e\u0007 name\n',
        'x': 'ignored',
        'k': null,
      }))!;
      expect(s.displayName, 'Evil name');
    });

    test('the platform\'s LAN address is taken only as an IPv4 literal', () async {
      final d = ChannelLanDiscovery(channel: _channel);
      for (final (given, want) in [('192.168.1.5', '192.168.1.5'), ('fe80::1', null), ('junk', null), (null, null)]) {
        answer = given;
        expect(await d.lanAddress(), want, reason: '$given');
      }
      expect(await const NoLanDiscovery().lanAddress(), isNull);
    });

    test('NoLanDiscovery does nothing', () async {
      const d = NoLanDiscovery();
      expect(await d.register(SessionAdvert(displayName: 'a', port: 1, fingerprint: _fingerprint)), isFalse);
      expect(await d.startDiscovery(), isFalse);
      expect(d.current, isEmpty);
    });
  });
}
