// caw_collab's port mapping helpers on their own: the bounded XML reader and HTTP parser (malformed and oversized
// input), the external-address classes (CGNAT, private, public), PCP's address encoding, the routing-table parsers
// for Linux and Windows, the subnet guess, and the SSDP and control-URL checks.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:caw_collab/net/portmap/portmap.dart';
import 'package:flutter_test/flutter_test.dart';

List<int> b(String s) => utf8.encode(s);

/// An interface address with a prefix length, for the gateway resolver and the subnet guess.
class FakeIfAddr implements InterfaceAddress {
  FakeIfAddr(String a, this.prefixLength) : _a = InternetAddress(a);
  final InternetAddress _a;
  @override
  final int prefixLength;
  @override
  String get address => _a.address;
  @override
  Uint8List get rawAddress => _a.rawAddress;
  @override
  InternetAddressType get type => _a.type;
  @override
  bool get isLoopback => _a.isLoopback;
  @override
  bool get isLinkLocal => _a.isLinkLocal;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class FakeIf implements NetworkInterface {
  FakeIf(this.name, this.index, this.addresses);
  @override
  final String name;
  @override
  final int index;
  @override
  final List<InterfaceAddress> addresses;
}

void main() {
  group('XML reader', () {
    test('reads a description with namespaces, entities, CDATA and comments', () {
      final root = parseXml(b('﻿<?xml version="1.0"?><!-- c --><r:root xmlns:r="x" a=\'1\'>'
          '<name>A &amp; B &#65;&#x42;</name><v><![CDATA[<raw>]]></v><e/></r:root>'));
      expect(root.name, 'root');
      expect(root.attributes['a'], '1');
      expect(root.childText('name'), 'A & B AB');
      expect(root.childText('v'), '<raw>');
      expect(root.child('e'), isNotNull);
    });

    for (final (why, doc) in [
      ('a DTD', '<!DOCTYPE x [<!ENTITY a "b">]><x>&a;</x>'),
      ('an unknown entity', '<x>&nbsp;</x>'),
      ('a bare ampersand', '<x>a & b</x>'),
      ('an unclosed element', '<x><y></x>'),
      ('two roots', '<x/><y/>'),
      ('text outside the root', 'hi<x/>'),
      ('no root', '<?xml version="1.0"?>'),
      ('an unterminated comment', '<x><!-- </x>'),
      ('an unquoted attribute', '<x a=1/>'),
      ('a NUL character reference', '<x>&#0;</x>'),
    ]) {
      test('refuses $why', () => expect(() => parseXml(b(doc)), throwsA(isA<XmlError>())));
    }

    test('refuses documents past its limits', () {
      expect(() => parseXml(b('<x>${'a' * 100}</x>'), limits: const XmlLimits(maxBytes: 50)), throwsA(isA<XmlError>()));
      expect(() => parseXml(b('${'<a>' * 20}${'</a>' * 20}'), limits: const XmlLimits(maxDepth: 16)),
          throwsA(isA<XmlError>()));
      expect(() => parseXml(b('<x>${'<y/>' * 50}</x>'), limits: const XmlLimits(maxElements: 20)),
          throwsA(isA<XmlError>()));
      expect(() => parseXml(b('<x>${'t' * 200}</x>'), limits: const XmlLimits(maxTextChars: 100)),
          throwsA(isA<XmlError>()));
      expect(() => parseXml([0xff, 0xfe, 0x3c]), throwsA(isA<XmlError>()));
    });

    test('thousands of attributes fail at the cap, and a slow parse at the time limit', () {
      expect(() => parseXml(b('<x ${List.generate(5000, (i) => 'a$i="v"').join(' ')}/>'),
          limits: const XmlLimits(maxBytes: 1 << 20)), throwsA(isA<XmlError>()));
      final doc = b('<x>${'<y/><!-- c -->' * 1000}</x>');
      expect(parseXml(doc, limits: const XmlLimits(maxElements: 5000)).children, hasLength(1000));
      expect(() => parseXml(doc, limits: const XmlLimits(maxElements: 5000, maxTime: Duration.zero)),
          throwsA(isA<XmlError>().having((e) => e.message, 'message', contains('took over'))));
    });
  });

  group('HTTP parser', () {
    test('reads Content-Length and chunked bodies', () {
      final a = parseHttpReply(Uint8List.fromList(b('HTTP/1.1 200 OK\r\nContent-Length: 3\r\n\r\nabcdef')));
      expect(a.status, 200);
      expect(utf8.decode(a.body!), 'abc');
      final c = parseHttpReply(
          Uint8List.fromList(b('HTTP/1.1 500 Err\r\nTransfer-Encoding: chunked\r\n\r\n3\r\nabc\r\n2;x\r\nde\r\n0\r\n\r\n')));
      expect(c.status, 500);
      expect(utf8.decode(c.body!), 'abcde');
    });

    test('refuses broken answers', () {
      expect(parseHttpReply(Uint8List.fromList(b('HTTP/1.1 200 OK\r\nX: y'))).ok, isFalse);
      expect(parseHttpReply(Uint8List.fromList(b('SSH-2.0\r\n\r\n'))).ok, isFalse);
      expect(parseHttpReply(Uint8List.fromList(b('HTTP/1.1 200 OK\r\nContent-Length: 9\r\n\r\nabc'))).ok, isFalse);
      expect(parseHttpReply(Uint8List.fromList(b('HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\nzz\r\n'))).ok,
          isFalse);
      expect(parseHttpReply(Uint8List.fromList(b('HTTP/1.1 200 OK\r\n${'X: y\r\n' * 2000}\r\n'))).ok, isFalse);
    });
  });

  group('addresses', () {
    test('classifies external addresses', () {
      ExternalClass c(String a) => classifyExternal(InternetAddress(a));
      expect(c('100.64.0.1'), ExternalClass.cgnat);
      expect(c('100.127.255.254'), ExternalClass.cgnat);
      expect(c('100.128.0.1'), ExternalClass.public);
      expect(c('10.1.2.3'), ExternalClass.private);
      expect(c('172.16.0.1'), ExternalClass.private);
      expect(c('172.32.0.1'), ExternalClass.public);
      expect(c('192.168.1.1'), ExternalClass.private);
      expect(c('169.254.1.1'), ExternalClass.private);
      expect(c('0.0.0.0'), ExternalClass.unspecified);
      expect(c('203.0.113.7'), ExternalClass.public);
      expect(c('::'), ExternalClass.unspecified);
      expect(c('fd00::1'), ExternalClass.private);
      expect(c('fe80::1'), ExternalClass.private);
      expect(c('2001:db8::1'), ExternalClass.public);
      expect(c('::ffff:100.64.0.9'), ExternalClass.cgnat);
    });

    test('PCP address fields', () {
      expect(pcpAddressBytes(InternetAddress('1.2.3.4')), [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 255, 255, 1, 2, 3, 4]);
      expect(pcpAllZeros(InternetAddressType.IPv4), [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 255, 255, 0, 0, 0, 0]);
      expect(pcpAllZeros(InternetAddressType.IPv6), List.filled(16, 0));
      expect(pcpAddressFrom(pcpAddressBytes(InternetAddress('1.2.3.4'))).address, '1.2.3.4');
      expect(pcpAddressFrom(InternetAddress('2001:db8::5').rawAddress).address, '2001:db8::5');
      // All 96 prefix bits are checked (RFC 6887 section 5): a stray bit is a real IPv6 address.
      final odd = pcpAddressBytes(InternetAddress('1.2.3.4'))..[3] = 1;
      expect(pcpAddressFrom(odd).type, InternetAddressType.IPv6);
    });

    test('subnets', () {
      expect(inSubnet(InternetAddress('192.168.1.1'), InternetAddress('192.168.1.200'), 24), isTrue);
      expect(inSubnet(InternetAddress('192.168.2.1'), InternetAddress('192.168.1.200'), 24), isFalse);
      expect(inSubnet(InternetAddress('10.0.7.1'), InternetAddress('10.0.0.9'), 21), isTrue);
      expect(inSubnet(InternetAddress('10.0.8.1'), InternetAddress('10.0.0.9'), 21), isFalse);
    });
  });

  group('gateway finder', () {
    test('reads Linux /proc/net/route', () {
      // As read in this container (2026-12-08), plus a worse second default and a non-gateway route.
      const text = 'Iface\tDestination\tGateway \tFlags\tRefCnt\tUse\tMetric\tMask\t\tMTU\tWindow\tIRTT\n'
          'wlan0\t00000000\t0101A8C0\t0003\t0\t0\t600\t00000000\t0\t0\t0\n'
          'eth0\t00000000\t010200C0\t0003\t0\t0\t0\t00000000\t0\t0\t0\n'
          'eth0\t000200C0\t00000000\t0001\t0\t0\t0\t00FFFFFF\t0\t0\t0\n'
          'garbage line\n';
      final r = parseProcNetRoute(text);
      expect(r.map((e) => e.gateway.address), ['192.0.2.1', '192.168.1.1']);
      expect(r.first.interfaceName, 'eth0');
      expect(parseProcNetRoute(''), isEmpty);
    });

    test('reads Linux /proc/net/ipv6_route, scoping a link-local next hop', () {
      const text = '00000000000000000000000000000000 00 00000000000000000000000000000000 00 '
          'fe800000000000000000000000000001 00000400 00000001 00000000 00000003 wlan0\n'
          '20010db8000000000000000000000000 40 00000000000000000000000000000000 00 '
          '00000000000000000000000000000000 00000100 00000001 00000000 00000001 wlan0\n';
      final r = parseProcIpv6Route(text);
      expect(r, hasLength(1));
      expect(r.first.gateway.address, startsWith('fe80::1'));
      expect(r.first.interfaceName, 'wlan0');
    });

    test('reads Windows route print', () {
      const v4 = '===========================================================================\n'
          'IPv4 Route Table\n'
          'Active Routes:\n'
          'Network Destination        Netmask          Gateway       Interface  Metric\n'
          '          0.0.0.0          0.0.0.0      192.168.1.1    192.168.1.23     25\n'
          '        127.0.0.0        255.0.0.0         On-link         127.0.0.1    331\n'
          'Persistent Routes:\n'
          '  Network Address          Netmask  Gateway Address  Metric\n'
          '          0.0.0.0          0.0.0.0      10.9.9.9  Default\n';
      final r = parseWindowsRoutePrint4(v4);
      expect(r, hasLength(1));
      expect(r.first.gateway.address, '192.168.1.1');
      expect(r.first.local!.address, '192.168.1.23');
      const v6 = 'Active Routes:\n If Metric Network Destination      Gateway\n'
          ' 12    281 ::/0                     fe80::1\n  1    331 ::1/128                  On-link\n';
      final r6 = parseWindowsRoutePrint6(v6);
      expect(r6, hasLength(1));
      expect(r6.first.gateway.address, startsWith('fe80::1'));
    });

    test('pairs routes with the interface address on their subnet', () {
      final ifs = [
        FakeIf('eth0', 2, [FakeIfAddr('192.0.2.2', 24)]),
        FakeIf('wlan0', 3, [FakeIfAddr('192.168.1.23', 24), FakeIfAddr('2001:db8::23', 64), FakeIfAddr('fe80::23', 64)]),
      ];
      final gws = resolveGateways([
        (gateway: InternetAddress('192.168.1.1'), interfaceName: 'wlan0', local: null, metric: 0),
        (gateway: InternetAddress('fe80::1'), interfaceName: 'wlan0', local: null, metric: 0),
        (gateway: InternetAddress('10.0.0.1'), interfaceName: 'eth0', local: null, metric: 0),
      ], ifs);
      expect(gws.map((g) => g.local.address), ['192.168.1.23', '2001:db8::23']);
      expect(gws.first.localPrefixLength, 24);
    });

    test('guesses the first host of a private subnet', () {
      final g = guessGateways([
        FakeIf('wlan0', 3, [FakeIfAddr('192.168.4.77', 24), FakeIfAddr('8.8.8.8', 24)]),
        FakeIf('rmnet', 4, [FakeIfAddr('10.20.30.40', 30)]),
      ]);
      expect(g.map((x) => x.address.address), ['192.168.4.1', '10.20.30.41']);
      expect(g.every((x) => x.guessed), isTrue);
    });

    test('the system finder never throws', () async {
      final v4 = await const SystemGatewayFinder().find(InternetAddressType.IPv4);
      expect(v4, isA<List<Gateway>>());
      final v6 = await const SystemGatewayFinder().find(InternetAddressType.IPv6);
      expect(v6, isA<List<Gateway>>());
    });
  });

  group('UPnP URL checks', () {
    final gw = InternetAddress('192.168.1.1');
    test('SSDP answers', () {
      Uri? loc(String s) => parseSsdpLocation(Uint8List.fromList(b(s)));
      expect(loc('HTTP/1.1 200 OK\r\nLocation: http://192.168.1.1:5000/d.xml\r\n\r\n').toString(),
          'http://192.168.1.1:5000/d.xml');
      expect(loc('HTTP/1.1 404 No\r\nLOCATION: http://192.168.1.1/d.xml\r\n\r\n'), isNull);
      expect(loc('HTTP/1.1 200 OK\r\nLOCATION: https://192.168.1.1/d.xml\r\n\r\n'), isNull);
      expect(loc('HTTP/1.1 200 OK\r\nLOCATION: http://u:p@192.168.1.1/d.xml\r\n\r\n'), isNull);
      expect(loc('HTTP/1.1 200 OK\r\nST: x\r\n\r\n'), isNull);
    });

    test('control URLs stay on the gateway', () {
      final loc = Uri.parse('http://192.168.1.1:5000/desc/root.xml');
      expect(resolveControlUrl(loc, null, '/ctl/IPConn', gw).toString(), 'http://192.168.1.1:5000/ctl/IPConn');
      expect(resolveControlUrl(loc, null, 'ctl?x=1', gw).toString(), 'http://192.168.1.1:5000/desc/ctl?x=1');
      expect(resolveControlUrl(loc, 'http://192.168.1.1:6000/', 'c', gw).toString(), 'http://192.168.1.1:6000/c');
      expect(resolveControlUrl(loc, null, 'http://203.0.113.5/ctl', gw), isNull);
      expect(resolveControlUrl(loc, 'http://evil.example/', '/ctl', gw), isNull);
      expect(resolveControlUrl(loc, null, 'file:///etc/passwd', gw), isNull);
      expect(resolveControlUrl(loc, null, 'http://192.168.1.1/ctl', gw), isNull); // port 80
      expect(resolveControlUrl(loc, null, 'http://192.168.1.1:1024/ctl', gw), isNull);
      expect(resolveControlUrl(loc, null, 'http://192.168.1.1:1025/ctl', gw), isNotNull);
      expect(parseSsdpLocation(Uint8List.fromList(b('HTTP/1.1 200 OK\r\nLOCATION: http://192.168.1.1:22/d.xml\r\n\r\n'))),
          isNull);
      expect([80, 443, 1024, 1025, 1900, 5000, 49152, 65535, 65536].map(isAllowedUpnpPort),
          [false, false, false, true, true, true, true, true, false]);
      expect(resolveControlUrl(loc, null, '//192.168.1.2/ctl', gw), isNull);
    });
  });
}
