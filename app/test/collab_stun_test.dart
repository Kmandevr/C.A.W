// caw_collab's STUN client (net/stun.dart) against a fake STUN server on loopback: the Binding request's form,
// XOR-MAPPED-ADDRESS (IPv4 and IPv6) and the older MAPPED-ADDRESS, bounded parsing of hostile answers, retries
// after a lost answer, server lists, and the consent gate that sends nothing until the user allows it.
import 'dart:io';
import 'dart:typed_data';

import 'package:caw_collab/caw_collab.dart';
import 'package:flutter_test/flutter_test.dart';

/// An attribute: type, length and value padded to 4 bytes.
Uint8List _attr(int type, List<int> value) {
  final pad = (4 - value.length % 4) % 4;
  return Uint8List.fromList([type >> 8, type & 0xff, value.length >> 8, value.length & 0xff, ...value, ...List.filled(pad, 0)]);
}

/// The value of an (XOR-)MAPPED-ADDRESS for [a]:[port] in a message whose header bytes 4..19 are [header].
List<int> _addressValue(InternetAddress a, int port, {required bool xored, required List<int> header}) {
  final raw = a.rawAddress.toList();
  var p = port;
  if (xored) {
    p ^= stunMagicCookie >> 16;
    for (var i = 0; i < raw.length; i++) {
      raw[i] ^= header[i];
    }
  }
  return [0, raw.length == 4 ? 1 : 2, p >> 8, p & 0xff, ...raw];
}

/// A Binding success answer to [tx] with [attrs]; [type], [cookie] and [lengthDelta] spoil it on purpose.
Uint8List stunAnswer(Uint8List tx, List<Uint8List> attrs, {int type = 0x0101, int cookie = stunMagicCookie, int lengthDelta = 0}) {
  final body = attrs.expand((a) => a).toList();
  final h = ByteData(20)
    ..setUint16(0, type)
    ..setUint16(2, body.length + lengthDelta)
    ..setUint32(4, cookie);
  final out = h.buffer.asUint8List()..setRange(8, 20, tx);
  return Uint8List.fromList([...out, ...body]);
}

List<int> _header(Uint8List tx) => [0x21, 0x12, 0xA4, 0x42, ...tx];

Uint8List xorMapped(Uint8List tx, InternetAddress a, int port) =>
    _attr(0x0020, _addressValue(a, port, xored: true, header: _header(tx)));
Uint8List mapped(InternetAddress a, int port) => _attr(0x0001, _addressValue(a, port, xored: false, header: const []));

/// A STUN server on loopback that answers each Binding request with [answerAddress]:[answerPort] (XOR-MAPPED);
/// [dropFirst] answers are lost on purpose.
class FakeStunServer {
  late RawDatagramSocket _s;
  InternetAddress answerAddress = InternetAddress('198.51.100.20');
  int answerPort = 40123;
  int dropFirst = 0;
  final requests = <Uint8List>[];

  int get port => _s.port;

  Future<void> start() async {
    _s = await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);
    _s.listen((e) {
      if (e != RawSocketEvent.read) return;
      final d = _s.receive();
      if (d == null) return;
      requests.add(d.data);
      if (requests.length <= dropFirst || d.data.length < 20) return;
      final tx = Uint8List.fromList(d.data.sublist(8, 20));
      _s.send(stunAnswer(tx, [xorMapped(tx, answerAddress, answerPort)]), d.address, d.port);
    });
  }

  void close() => _s.close();
}

void main() {
  final tx = Uint8List.fromList(List.generate(12, (i) => i * 7 + 1));

  group('messages', () {
    test('a Binding request is a 20-byte header with the cookie and the transaction id', () {
      final r = stunBindingRequest(tx);
      expect(r.length, 20);
      expect(r.sublist(0, 4), [0, 1, 0, 0]);
      expect(r.sublist(4, 8), [0x21, 0x12, 0xA4, 0x42]);
      expect(r.sublist(8), tx);
      expect(() => stunBindingRequest(Uint8List(11)), throwsArgumentError);
    });

    test('XOR-MAPPED-ADDRESS reads for IPv4 and IPv6, and wins over MAPPED-ADDRESS', () {
      final v4 = InternetAddress('203.0.113.77'), v6 = InternetAddress('2001:db8::1:2');
      var m = parseStunBindingResponse(stunAnswer(tx, [xorMapped(tx, v4, 50000)]), tx)!;
      expect((m.address, m.port), (v4, 50000));
      m = parseStunBindingResponse(stunAnswer(tx, [xorMapped(tx, v6, 3478)]), tx)!;
      expect((m.address, m.port), (v6, 3478));
      m = parseStunBindingResponse(stunAnswer(tx, [mapped(InternetAddress('192.0.2.1'), 1), xorMapped(tx, v4, 2)]), tx)!;
      expect((m.address, m.port), (v4, 2));
      m = parseStunBindingResponse(stunAnswer(tx, [_attr(0x8022, 'software'.codeUnits), mapped(v4, 9)]), tx)!;
      expect((m.address, m.port), (v4, 9), reason: 'an RFC 3489 server sends only MAPPED-ADDRESS');
    });

    test('hostile or foreign answers read as nothing, never throw', () {
      final good = [xorMapped(tx, InternetAddress('203.0.113.1'), 1)];
      final other = Uint8List.fromList(tx.reversed.toList());
      expect(parseStunBindingResponse(stunAnswer(other, good), tx), isNull, reason: 'another transaction');
      expect(parseStunBindingResponse(stunAnswer(tx, good, type: 0x0111), tx), isNull, reason: 'an error answer');
      expect(parseStunBindingResponse(stunAnswer(tx, good, cookie: 0x12345678), tx), isNull, reason: 'no magic cookie');
      expect(parseStunBindingResponse(stunAnswer(tx, good, lengthDelta: 4), tx), isNull, reason: 'length past the datagram');
      expect(parseStunBindingResponse(stunAnswer(tx, good, lengthDelta: -1), tx), isNull, reason: 'length not a multiple of 4');
      final runaway = stunAnswer(tx, [Uint8List.fromList([0, 0x20, 0xff, 0xf0, 0, 1, 0, 0])]);
      expect(parseStunBindingResponse(runaway, tx), isNull, reason: 'an attribute running past the end');
      final many = stunAnswer(tx, [for (var i = 0; i < 40; i++) _attr(0x8022, const [1]), ...good]);
      expect(parseStunBindingResponse(many, tx), isNull, reason: 'over the attribute limit');
      expect(parseStunBindingResponse(Uint8List(stunMaxMessageBytes + 4), tx), isNull, reason: 'too big');
      expect(parseStunBindingResponse(stunAnswer(tx, [_attr(0x0020, const [0, 3, 0, 0, 1, 2, 3, 4])]), tx), isNull,
          reason: 'an unknown family');
      expect(parseStunBindingResponse(stunAnswer(tx, [_attr(0x0020, const [0, 1, 0, 0, 1, 2])]), tx), isNull,
          reason: 'a short address');
      expect(parseStunBindingResponse(stunAnswer(tx, const []), tx), isNull, reason: 'no address at all');
      expect(parseStunBindingResponse(Uint8List(5), tx), isNull);
    });

    test('server addresses parse with bounds; the default list is documented', () {
      expect(StunServer.tryParse('stun.example.org'), StunServer('stun.example.org', 3478));
      expect(StunServer.tryParse(' stun.example.org:19302 '), StunServer('stun.example.org', 19302));
      expect(StunServer.tryParse('[2001:db8::1]:5349'), StunServer('2001:db8::1', 5349));
      expect(StunServer.tryParse('2001:db8::1'), StunServer('2001:db8::1', 3478));
      for (final bad in ['', 'a:0', 'a:70000', 'a:b', '[x]:1', '[2001:db8::1', 'bad host', 'a' * 300, 'http://x']) {
        expect(StunServer.tryParse(bad), isNull, reason: bad);
      }
      expect(StunServer('2001:db8::1', 1).encode(), '[2001:db8::1]:1');
      expect(defaultStunServers, [StunServer('stun.cloudflare.com', 3478)]);
    });
  });

  group('the client and its consent gate', () {
    late FakeStunServer server;
    late StunServer here;
    setUp(() async {
      server = FakeStunServer();
      await server.start();
      here = StunServer('127.0.0.1', server.port);
    });
    tearDown(() => server.close());

    test('asks a server over UDP and reads what it saw; a lost answer is asked again', () async {
      final c = StunClient(firstWait: const Duration(milliseconds: 100));
      final m = (await c.query(here))!;
      expect(m.address, InternetAddress('198.51.100.20'));
      expect(m.port, 40123);
      expect(m.server, here);
      server.requests.clear();
      server.dropFirst = 1;
      expect(await c.query(here), isNotNull);
      expect(server.requests.length, 2);
    });

    test('a server that never answers gives nothing after a bounded number of tries', () async {
      server.dropFirst = 100;
      final c = StunClient(firstWait: const Duration(milliseconds: 50), attempts: 3);
      expect(await c.query(here), isNull);
      expect(server.requests.length, 3);
      expect(await c.query(StunServer('stun.invalid')), isNull, reason: 'an unresolvable name');
    });

    test('unknown consent sends nothing and asks; denied and off send nothing; allowed asks the servers in order', () async {
      final client = StunClient(firstWait: const Duration(milliseconds: 50), attempts: 1);
      final gate = StunGate(consent: StunConsent.unknown, servers: [here], client: client);
      expect(gate.needsConsent, isTrue);
      expect(await gate.run(), StunOutcome.needsConsent);
      expect(server.requests, isEmpty);

      gate.consent = StunConsent.denied;
      expect(gate.needsConsent, isFalse);
      expect(await gate.run(), StunOutcome.denied);
      expect(server.requests, isEmpty);

      expect(await StunGate(consent: StunConsent.allowed, servers: [here], client: client, enabled: false).run(), StunOutcome.off);
      expect(await StunGate(consent: StunConsent.allowed, servers: const [], client: client).run(), StunOutcome.off);
      expect(server.requests, isEmpty);

      final silent = await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(silent.close);
      gate.consent = StunConsent.allowed;
      final ordered = StunGate(consent: StunConsent.allowed, servers: [StunServer('127.0.0.1', silent.port), here], client: client);
      expect(await ordered.run(), StunOutcome.found);
      expect(ordered.mapping!.server, here, reason: 'the first server was silent');
      expect(server.requests.length, 1);

      server.dropFirst = 100;
      expect(await StunGate(consent: StunConsent.allowed, servers: [here], client: client).run(), StunOutcome.failed);
    });
  });
}
