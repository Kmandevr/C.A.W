// LAN discovery (lib/platform/nsd.dart) over a fake "caw/nsd" channel: register, discover and stop reach the
// platform, discovered records are validated and bounded as untrusted input, and an advertisement's TXT record
// carries no secret.
import 'dart:convert';
import 'dart:io';

import 'package:caw/platform/nsd.dart';
import 'package:caw_collab/caw_collab.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

const _channel = MethodChannel('caw/nsd');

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
      'txt': txt ?? {'v': Uint8List.fromList(utf8.encode('$collabProtocol')), 'n': Uint8List.fromList(utf8.encode('Song')),},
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
      final advert = SessionAdvert(displayName: 'Song', port: 40123);
      expect(await d.register(advert), isTrue);
      expect(calls.single.method, 'register');
      final args = calls.single.arguments as Map;
      expect(args['type'], cawServiceType);
      expect(args['port'], 40123);
      expect(args['name'], 'Song');
      expect(args['txt'], {'v': '${collabProtocol.major}.${collabProtocol.minor}', 'n': 'Song'});
      await d.unregister();
      expect(calls.last.method, 'unregister');
    });

    test('a refused or missing platform answers false, never throws', () async {
      answer = false;
      final d = ChannelLanDiscovery(channel: _channel);
      expect(await d.register(SessionAdvert(displayName: 'x', port: 1)), isFalse);
      messenger.setMockMethodCallHandler(_channel, (call) async => throw PlatformException(code: 'nsd'));
      expect(await d.register(SessionAdvert(displayName: 'x', port: 1)), isFalse);
      expect(await d.startDiscovery(), isFalse);
      messenger.setMockMethodCallHandler(_channel, null);
      expect(await d.register(SessionAdvert(displayName: 'x', port: 1)), isFalse);
    });

    test('the advert checks its port, cleans its name and names no project by default', () {
      expect(SessionAdvert(port: 1).displayName, 'C.A.W session');
      expect(SessionAdvert(port: 1).txt[SessionTxt.name], 'C.A.W session');
      expect(() => SessionAdvert(displayName: 'a', port: 0), throwsArgumentError);
      expect(() => SessionAdvert(displayName: 'a', port: 65536), throwsArgumentError);
      expect(SessionAdvert(displayName: '  My\n\tsong\u202e  ', port: 1).displayName, 'My song');
      expect(SessionAdvert(displayName: '\u0000', port: 1).displayName, 'C.A.W session');
      final long = SessionAdvert(displayName: 'ü' * 100, port: 1).displayName;
      expect(long.runes.length, lessThanOrEqualTo(NsdLimits.maxNameChars));
      expect(utf8.encode(long).length, lessThanOrEqualTo(NsdLimits.maxNameBytes));
    });

    test('no secret and no tracking id end up in the TXT record or the channel arguments', () async {
      final cert = HostCertificate.generate();
      final invite = InviteLink.create(addresses: ['192.168.1.20'], port: 40123, sessionId: 'sess-secret-1', fingerprint: cert.fingerprint);
      const ownerToken = 'owner-token-0123456789abcdefghijklmnop';
      final advert = SessionAdvert(displayName: 'Song', port: invite.port);
      final d = ChannelLanDiscovery(channel: _channel);
      await d.register(advert);
      final sent = jsonEncode(calls.single.arguments);
      // Not even part of the certificate's fingerprint: it is stable across networks, so it would track the host.
      for (final secret in [invite.secret, invite.secretHash, ownerToken, invite.sessionId, invite.toString(), cert.fingerprint,
          cert.fingerprint.substring(0, 8), cert.fingerprint.substring(56), (cert.toJson()['key'] as String)]) {
        expect(sent.contains(secret), isFalse, reason: 'the advertisement carries $secret');
      }
      expect(advert.txt.keys.toSet(), {SessionTxt.version, SessionTxt.name});
      expect(SessionTxt.keys, {SessionTxt.version, SessionTxt.name});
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
      // The same name again replaces its entry, now the newest.
      await fromPlatform('found', record(port: 40124));
      expect(d.current.map((s) => s.serviceName), ['Other', 'Song']);
      expect(d.current.last.port, 40124);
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
      final s = parseDiscoveredSession(record(txt: {'v': '${collabProtocol.major + 1}.0'}))!;
      expect(s.compatible, isFalse);
      expect(s.displayName, 'Song', reason: 'falls back to the service name');
    });

    test('the list is bounded: the oldest goes for a new one, but never one heard within the last minute', () async {
      var now = DateTime(2026, 12, 4, 12);
      final d = ChannelLanDiscovery(channel: _channel, clock: () => now);
      await d.startDiscovery();
      // 32 sessions from 32 addresses, 8 every 10 s (the rate allowed): the list fills by t = 30 s.
      for (var i = 0; i < NsdLimits.maxSessions; i++) {
        if (i > 0 && i % NsdLimits.newNamesPerWindow == 0) now = now.add(NsdLimits.newNamesWindow);
        await fromPlatform('found', record(name: 'S$i', host: '10.0.0.${i + 1}'));
      }
      expect(d.current.length, NsdLimits.maxSessions);
      // At t = 40 s everyone was heard within the minute: a newcomer pushes no one out.
      now = now.add(NsdLimits.newNamesWindow);
      await fromPlatform('found', record(name: 'late', host: '10.0.1.1'));
      expect(d.current.map((s) => s.serviceName), isNot(contains('late')));
      expect(d.current.first.serviceName, 'S0');
      // Once the oldest is past the minute, a newcomer takes its place.
      now = DateTime(2026, 12, 4, 12).add(NsdLimits.protectFor + const Duration(seconds: 1));
      await fromPlatform('found', record(name: 'late', host: '10.0.1.1'));
      expect(d.current.last.serviceName, 'late');
      expect(d.current.map((s) => s.serviceName), isNot(contains('S0')));
      expect(d.current.length, NsdLimits.maxSessions);
      // Seen again, a session is fresh and moves to the end, whatever the rate.
      await fromPlatform('found', record(name: 'S1', host: '10.0.0.2'));
      expect(d.current.last.serviceName, 'S1');
    });

    test('new names are rate-limited, so a flood of fake records with fake addresses changes little', () async {
      var now = DateTime(2026, 12, 4, 12);
      final d = ChannelLanDiscovery(channel: _channel, clock: () => now);
      await d.startDiscovery();
      await fromPlatform('found', record(name: 'real', host: '192.168.1.20'));
      // One device writes 100 names, each with an address of its own choosing, all at once.
      for (var i = 0; i < 100; i++) {
        await fromPlatform('found', record(name: 'fake$i', host: '10.9.${i ~/ 250}.${i % 250 + 1}'));
      }
      expect(d.current.length, NsdLimits.newNamesPerWindow, reason: 'the real one and the first 7 fakes');
      expect(d.current.first.serviceName, 'real');
      // Kept up for minutes, the flood still never pushes out a session heard again within the minute.
      for (var round = 0; round < 30; round++) {
        now = now.add(NsdLimits.newNamesWindow);
        if (round % 5 == 0) await fromPlatform('found', record(name: 'real', host: '192.168.1.20'));
        for (var i = 0; i < 20; i++) {
          await fromPlatform('found', record(name: 'r${round}f$i', host: '10.8.$round.${i + 1}'));
        }
      }
      expect(d.current.map((s) => s.serviceName), contains('real'));
      expect(d.current.length, lessThanOrEqualTo(NsdLimits.maxSessions));
    });

    test('one address holds only a few, a new one pushing out its own oldest once past the minute', () async {
      var now = DateTime(2026, 12, 4, 12);
      final d = ChannelLanDiscovery(channel: _channel, clock: () => now);
      await d.startDiscovery();
      for (var i = 0; i < 6; i++) {
        await fromPlatform('found', record(name: 'flood$i', host: '192.168.9.9'));
      }
      expect(d.current.map((s) => s.serviceName), [for (var i = 0; i < NsdLimits.maxPerAddress; i++) 'flood$i']);
      now = now.add(NsdLimits.protectFor + const Duration(seconds: 1));
      await fromPlatform('found', record(name: 'flood9', host: '192.168.9.9'));
      expect(d.current.map((s) => s.serviceName), ['flood1', 'flood2', 'flood3', 'flood9']);
    });

    test('malformed, oversized and hostile records are dropped', () async {
      final good = record();
      expect(parseDiscoveredSession(good), isNotNull);
      for (final a in ['10.1.2.3', '172.20.0.5', '169.254.1.1', 'fe80::1', 'fd00::5', '::ffff:192.168.0.9']) {
        expect(parseDiscoveredSession({...good, 'host': a}), isNotNull, reason: a);
      }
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
        // Only this network's addresses: not loopback, the internet, carrier NAT or a public IPv6 address.
        {...good, 'host': '127.0.0.1'},
        {...good, 'host': '::1'},
        {...good, 'host': '::ffff:127.0.0.1'},
        {...good, 'host': '8.8.8.8'},
        {...good, 'host': '100.64.0.1'},
        {...good, 'host': '2001:db8::1'},
        {...good, 'host': '::ffff:8.8.8.8'},
        {...good, 'port': 0},
        {...good, 'port': 70000},
        {...good, 'port': '80'},
        {...good, 'txt': 'v=1.0'},
        record(txt: {'n': 'Song'}),
        record(txt: {'v': '1'}),
        record(txt: {'v': '1.0.0'}),
        record(txt: {'v': 'a.b'}),
        record(txt: {'v': '1.0', 'n': Uint8List.fromList([0xff, 0xfe])}),
        record(txt: {'v': '1.0', 'n': 'x' * 256}),
        record(txt: {'v': '1.0', 'n': Uint8List(256)}),
        record(txt: {'v': '1.0', 'toolongkey': 'x'}),
        record(txt: {'v': '1.0', '': 'x'}),
        record(txt: {'v': '1.0', 'n': 5}),
        record(txt: {'v': '1.0', 'n': [300]}),
        record(txt: {'v': '1.0', for (var i = 0; i < 20; i++) 'k$i': 'x'}),
        record(txt: {'v': '1.0', for (var i = 0; i < 6; i++) 'k$i': 'x' * 250}),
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
        'f': 'abababababababab',  // another app's or an older host's key: ignored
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
      expect(await d.register(SessionAdvert(displayName: 'a', port: 1)), isFalse);
      expect(await d.startDiscovery(), isFalse);
      expect(d.current, isEmpty);
    });
  });

  group("Windows' DNS-SD (the same channel, string TXT values, no LAN address)", () {
    test('a record with text values is listed, an unsupported start leaves nothing, and no address is named', () async {
      final d = ChannelLanDiscovery(channel: _channel);
      expect(await d.startDiscovery(), isTrue);
      await fromPlatform('found', {
        'name': 'Studio PC',
        'host': '192.168.0.12',
        'port': 49152,
        'txt': {'v': '1.0', 'n': 'Studio PC'},
      });
      expect(d.current.single.displayName, 'Studio PC');
      expect(d.current.single.address, '192.168.0.12');
      await fromPlatform('lost', {'name': 'Studio PC'});
      expect(d.current, isEmpty);
      // Windows answers null: the host then binds every interface where the platform allows it.
      answer = null;
      expect(await d.lanAddress(), isNull);
      expect(await d.register(SessionAdvert(port: 49152)), isFalse);
      expect(await d.startDiscovery(), isFalse);
    });

    test('the platform has DNS-SD on Android and Windows only', () {
      expect(platformHasDnsSd, Platform.isAndroid || Platform.isWindows);
    });
  });
}
