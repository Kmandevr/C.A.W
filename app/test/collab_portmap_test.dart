// caw_collab's PortMapper against fake routers on loopback: PCP first, then NAT-PMP, then UPnP IGD; renewal with the
// same nonce and port, loss and recovery, removal on stop; refusals (permanent-only leases among them) and
// conflicts; malformed, misdirected and oversized answers and privileged UPnP ports; CGNAT and double-NAT
// detection; a guessed gateway held for confirmation; the mapping store and leftover cleanup; the IPv6 request.
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:caw_collab/net/portmap/portmap.dart';
import 'package:flutter_test/flutter_test.dart';

import 'collab_portmap_fakes.dart';

/// Fast settings pointed at [pmp] (or at a dead port) and [upnp] (or a dead port).
PortMapperSettings fast({FakePmpRouter? pmp, FakeUpnpRouter? upnp, List<MapMethod>? methods, int deadPort = 9}) =>
    PortMapperSettings(
      methods: methods ?? const [MapMethod.pcp, MapMethod.natPmp, MapMethod.upnp],
      udpTimeout: const Duration(milliseconds: 500),
      upnpSearchTime: const Duration(milliseconds: 400),
      httpTimeout: const Duration(seconds: 1),
      serverPort: pmp?.port ?? deadPort,
      ssdpAddress: loopback,
      ssdpPort: upnp?.ssdpPort ?? deadPort,
      minRenewGap: const Duration(milliseconds: 100),
      retryAfterLoss: const Duration(milliseconds: 300),
      stopTimeout: const Duration(seconds: 1),
    );

PortMapper mapper(PortMapperSettings s,
        {int port = 7420, GatewayFinder? gateways, MapProtocol protocol = MapProtocol.tcp, MappingStore? store}) =>
    PortMapper(
        internalPort: port, protocol: protocol, settings: s, gateways: gateways ?? loopbackGateway, store: store);

Future<T> within<T>(Future<T> f, [Duration d = const Duration(seconds: 10)]) => f.timeout(d);

void main() {
  late FakePmpRouter pmp;
  late FakeUpnpRouter upnp;
  final mappers = <PortMapper>[];

  setUp(() async {
    pmp = FakePmpRouter();
    await pmp.start();
    upnp = FakeUpnpRouter();
  });
  tearDown(() async {
    for (final m in mappers) {
      await m.stop();
    }
    mappers.clear();
    pmp.close();
  });

  PortMapper track(PortMapper m) {
    mappers.add(m);
    return m;
  }

  group('PCP', () {
    test('maps first, with the client address, a nonce and the suggested port', () async {
      final m = track(mapper(fast(pmp: pmp)));
      final r = await within(m.start());
      expect(r.status, PortMapStatus.mapped);
      expect(r.method, MapMethod.pcp);
      expect(r.externalAddress!.address, '203.0.113.7');
      expect(r.externalPort, 7420);
      expect(r.lifetime, const Duration(hours: 2));
      final q = pmp.pcpRequests.single.bytes;
      expect(q.length, 60);
      expect(q.sublist(8, 24), pcpAddressBytes(loopback));
      expect(q[36], 6); // TCP
      expect(q.sublist(44, 60), pcpAllZeros(InternetAddressType.IPv4));
      expect(pmp.natPmpRequests, isEmpty);
    });

    test('takes the port the gateway gives', () async {
      pmp.forcePort = 50123;
      final r = await within(track(mapper(fast(pmp: pmp), protocol: MapProtocol.udp)).start());
      expect(r.externalPort, 50123);
      expect(pmp.pcpRequests.single.bytes[36], 17); // UDP
    });

    test('ignores malformed, oversized and mismatched answers', () async {
      var n = 0;
      pmp.override = (q) {
        n++;
        if (q[0] != 2) return null;
        final good = Uint8List(60)
          ..[0] = 2
          ..[1] = 0x81
          ..setRange(24, 60, q.sublist(24, 60));
        ByteData.sublistView(good)
          ..setUint32(4, 600)
          ..setUint16(42, 7420);
        good.setRange(44, 60, pcpAddressBytes(InternetAddress('198.51.100.4')));
        return switch (n) {
          1 => Uint8List(22), // too short
          2 => Uint8List(62)..[0] = 2, // not a multiple of 4
          3 => Uint8List.fromList(good)..[24] ^= 0xff, // another nonce
          4 => Uint8List.fromList(good)..[1] = 0x82, // another opcode
          5 => Uint8List(1200)..setRange(0, 60, good), // over 1100 octets
          _ => good,
        };
      };
      final s = fast(pmp: pmp);
      final m = track(PortMapper(
          internalPort: 7420,
          gateways: loopbackGateway,
          settings: PortMapperSettings(
              methods: const [MapMethod.pcp],
              udpTimeout: const Duration(seconds: 8),
              serverPort: s.serverPort,
              stopTimeout: const Duration(milliseconds: 300))));
      final r = await within(m.start(), const Duration(seconds: 15));
      expect(r.status, PortMapStatus.mapped);
      expect(r.externalAddress!.address, '198.51.100.4');
      expect(n, greaterThanOrEqualTo(6));
    }, timeout: const Timeout(Duration(seconds: 30)));

    test('answers from another port are not believed', () async {
      pmp.replyVia = await RawDatagramSocket.bind(loopback, 0);
      final r = await within(track(mapper(fast(pmp: pmp, methods: const [MapMethod.pcp, MapMethod.natPmp]))).start());
      expect(r.status, PortMapStatus.unsupported);
      expect(pmp.requests, isNotEmpty);
      pmp.replyVia!.close();
    });

    test('NOT_AUTHORIZED is a refusal', () async {
      pmp.pcpResult = 2;
      pmp.natPmp = false;
      final r = await within(track(mapper(fast(pmp: pmp))).start());
      expect(r.status, PortMapStatus.refused);
      expect(r.attempts.map((a) => a.$1), [MapMethod.pcp, MapMethod.natPmp, MapMethod.upnp]);
    });

    test('the IPv6 pinhole request carries the device address and the IPv6 all-zeros', () {
      final c = PcpClient(
          gateway: InternetAddress('fe80::1'),
          local: InternetAddress('2001:db8::5'),
          nonce: Uint8List.fromList(List.generate(12, (i) => i)),
          timeout: const Duration(seconds: 1));
      final q = c.request(protocol: MapProtocol.tcp, internalPort: 7420, externalPort: 7420, lifetime: const Duration(hours: 2));
      expect(q.sublist(8, 24), InternetAddress('2001:db8::5').rawAddress);
      expect(q.sublist(24, 36), List.generate(12, (i) => i));
      expect(q.sublist(44, 60), List.filled(16, 0));
      expect(ByteData.sublistView(q).getUint32(4), 7200);
    });

    test('an IPv6 mapper tries PCP only', () async {
      final m = track(PortMapper(
          internalPort: 7420,
          family: InternetAddressType.IPv6,
          settings: fast(pmp: pmp),
          gateways: FixedGateways([Gateway(address: loopback, local: loopback)])));
      final r = await within(m.start());
      expect(r.attempts.map((a) => a.$1), [MapMethod.pcp]);
    });
  });

  group('NAT-PMP', () {
    test('is used when the gateway answers PCP with version 0', () async {
      pmp.pcp = false;
      final r = await within(track(mapper(fast(pmp: pmp))).start());
      expect(r.status, PortMapStatus.mapped);
      expect(r.method, MapMethod.natPmp);
      expect(r.externalAddress!.address, '203.0.113.7');
      expect(r.attempts.first.$2.failure, MapFailureKind.unsupported);
      final ops = pmp.natPmpRequests.map((q) => q.natPmpOp).toList();
      expect(ops, [0, 2]); // external address, then a TCP mapping
      expect(pmp.natPmpRequests.last.lifetime, 7200);
    });

    test('a refusal is named', () async {
      pmp.pcp = false;
      pmp.natPmpResult = 2;
      final r = await within(track(mapper(fast(pmp: pmp, methods: const [MapMethod.pcp, MapMethod.natPmp]))).start());
      expect(r.status, PortMapStatus.refused);
    });

    test('a gateway with no uplink has no external address', () async {
      pmp.pcp = false;
      pmp.external = InternetAddress('0.0.0.0');
      final r = await within(track(mapper(fast(pmp: pmp))).start());
      expect(r.status, PortMapStatus.noExternalAddress);
      expect(pmp.natPmpRequests.map((q) => q.natPmpOp), [0]);
    });
  });

  group('UPnP', () {
    setUp(() async => upnp.start());
    tearDown(() async => upnp.close());

    test('is used when PCP and NAT-PMP are silent', () async {
      pmp.silent = true;
      final r = await within(track(mapper(fast(pmp: pmp, upnp: upnp))).start());
      expect(r.status, PortMapStatus.mapped);
      expect(r.method, MapMethod.upnp);
      expect(r.externalAddress!.address, '203.0.113.9');
      expect(r.externalPort, 7420);
      final add = upnp.callsOf('AddPortMapping').single.args;
      expect(add['NewInternalClient'], '127.0.0.1');
      expect(add['NewProtocol'], 'TCP');
      expect(add['NewExternalPort'], '7420');
      expect(add['NewLeaseDuration'], '7200');
      expect(add['NewPortMappingDescription'], 'C.A.W session');
      expect(upnp.callsOf('GetExternalIPAddress'), hasLength(1));
    });

    test('a v2 service uses AddAnyPortMapping and its reserved port', () async {
      upnp.serviceType = 'urn:schemas-upnp-org:service:WANIPConnection:2';
      final r = await within(track(mapper(fast(upnp: upnp, methods: const [MapMethod.upnp]))).start());
      expect(r.externalPort, 41000);
      expect(upnp.callsOf('AddAnyPortMapping'), hasLength(1));
    });

    test('a WANPPPConnection service works too', () async {
      upnp.serviceType = 'urn:schemas-upnp-org:service:WANPPPConnection:1';
      final r = await within(track(mapper(fast(upnp: upnp, methods: const [MapMethod.upnp]))).start());
      expect(r.status, PortMapStatus.mapped);
    });

    test('a conflict tries another port', () async {
      upnp.addErrors.add(718);
      final r = await within(track(mapper(fast(upnp: upnp, methods: const [MapMethod.upnp]))).start());
      expect(r.status, PortMapStatus.mapped);
      final ports = upnp.callsOf('AddPortMapping').map((c) => c.args['NewExternalPort']).toList();
      expect(ports, hasLength(2));
      expect(ports.first, '7420');
      expect(ports.last, isNot('7420'));
      expect(r.externalPort, int.parse(ports.last!));
    });

    test('conflicts on every try are named', () async {
      upnp.addErrors.addAll([718, 718, 718, 718]);
      final r = await within(track(mapper(fast(upnp: upnp, methods: const [MapMethod.upnp]))).start());
      expect(r.status, PortMapStatus.conflict);
      expect(upnp.callsOf('AddPortMapping'), hasLength(3));
    });

    test('a gateway with only permanent leases is refused, never asked for one', () async {
      upnp.addErrors.add(725);
      final r = await within(track(mapper(fast(upnp: upnp, methods: const [MapMethod.upnp]))).start());
      expect(r.status, PortMapStatus.refused);
      expect(r.detail, 'the router only offers permanent mappings');
      expect(r.attempts.single.$2.failure, MapFailureKind.permanentOnly);
      final adds = upnp.callsOf('AddPortMapping');
      expect(adds, hasLength(1));
      expect(adds.single.args['NewLeaseDuration'], '7200');
    });

    test('"action not authorized" is a refusal', () async {
      upnp.addErrors.add(606);
      final r = await within(track(mapper(fast(upnp: upnp, methods: const [MapMethod.upnp]))).start());
      expect(r.status, PortMapStatus.refused);
    });

    test('stop deletes the mapping', () async {
      final m = mapper(fast(upnp: upnp, methods: const [MapMethod.upnp]));
      final r = await within(m.start());
      await within(m.stop());
      final del = upnp.callsOf('DeletePortMapping').single.args;
      expect(del['NewExternalPort'], '${r.externalPort}');
      expect(del['NewProtocol'], 'TCP');
      expect(m.current.status, PortMapStatus.stopped);
    });
  });

  group('UPnP with a hostile or broken gateway', () {
    tearDown(() async => upnp.close());

    Future<PortMapResult> run() => within(track(mapper(fast(upnp: upnp, methods: const [MapMethod.upnp]))).start());

    test('an oversized description is refused', () async {
      upnp.description = '<root>${'<x>pad</x>' * 20000}</root>';
      await upnp.start();
      final r = await run();
      expect(r.status, PortMapStatus.failed);
      expect(upnp.calls, isEmpty);
    });

    test('a too-deep description is refused', () async {
      upnp.description = '${'<d>' * 40}${'</d>' * 40}';
      await upnp.start();
      expect((await run()).status, PortMapStatus.failed);
    });

    test('a description with a DTD is refused', () async {
      upnp.description = '<!DOCTYPE r [<!ENTITY e "x">]><root>&e;</root>';
      await upnp.start();
      expect((await run()).status, PortMapStatus.failed);
    });

    test('a control URL on another host is not followed', () async {
      upnp.controlUrl = 'http://127.0.0.2:1/ctl';
      await upnp.start();
      final r = await run();
      expect(r.status, PortMapStatus.failed);
      expect(r.detail, contains('control URL'));
      expect(upnp.calls, isEmpty);
    });

    test('a LOCATION on a privileged port is not fetched', () async {
      upnp.location = 'http://127.0.0.1:80/desc.xml';
      await upnp.start();
      final r = await run();
      expect(r.status, PortMapStatus.unsupported);
      expect(upnp.descriptionFetches, 0);
    });

    test('a control URL on a privileged port is not followed', () async {
      upnp.controlUrl = 'http://127.0.0.1:443/ctl';
      await upnp.start();
      final r = await run();
      expect(r.status, PortMapStatus.failed);
      expect(upnp.calls, isEmpty);
    });

    test('a LOCATION on another host is not fetched', () async {
      upnp.location = 'http://127.0.0.2:1/desc.xml';
      await upnp.start();
      final r = await run();
      expect(r.status, PortMapStatus.unsupported);
      expect(upnp.descriptionFetches, 0);
    });

    test('an SSDP answer from another address is ignored', () async {
      upnp.answerFrom = InternetAddress('127.0.0.2');
      await upnp.start();
      final r = await run();
      expect(r.status, PortMapStatus.unsupported);
      expect(upnp.searches, greaterThan(0));
      expect(upnp.descriptionFetches, 0);
    });

    test('a description without a WAN connection service is "no support"', () async {
      upnp.serviceType = 'urn:schemas-upnp-org:service:Layer3Forwarding:1';
      await upnp.start();
      expect((await run()).status, PortMapStatus.unsupported);
    });
  });

  group('CGNAT and double NAT', () {
    test('PCP: a 100.64/10 external address is CGNAT, and the mapping is removed', () async {
      pmp.external = InternetAddress('100.72.3.4');
      final r = await within(track(mapper(fast(pmp: pmp))).start());
      expect(r.status, PortMapStatus.cgnat);
      expect(r.externalAddress!.address, '100.72.3.4');
      expect(r.mapping, isNull);
      expect(pmp.pcpRequests.map((q) => q.lifetime), [7200, 0]);
      expect(pmp.pcpRequests.last.nonce, pmp.pcpRequests.first.nonce);
    });

    test('NAT-PMP: a private external address is double NAT, asked before any mapping', () async {
      pmp.pcp = false;
      pmp.external = InternetAddress('192.168.0.1');
      final r = await within(track(mapper(fast(pmp: pmp))).start());
      expect(r.status, PortMapStatus.doubleNat);
      expect(pmp.natPmpRequests.map((q) => q.natPmpOp), [0]);
    });

    test('UPnP: a private external address is double NAT, with no mapping added', () async {
      upnp.external = '10.0.0.2';
      await upnp.start();
      final r = await within(track(mapper(fast(upnp: upnp, methods: const [MapMethod.upnp]))).start());
      expect(r.status, PortMapStatus.doubleNat);
      expect(upnp.callsOf('AddPortMapping'), isEmpty);
      await upnp.close();
    });
  });

  group('no gateway or no support', () {
    test('no gateway found', () async {
      final r = await within(track(mapper(fast(pmp: pmp), gateways: FixedGateways(const []))).start());
      expect(r.status, PortMapStatus.noGateway);
    });

    test('a gateway that answers nothing, within a bounded time', () async {
      pmp.silent = true;
      final clock = Stopwatch()..start();
      final r = await within(track(mapper(fast(pmp: pmp))).start());
      expect(r.status, PortMapStatus.unsupported);
      expect(r.attempts.every((a) => a.$2.failure == MapFailureKind.unsupported), isTrue);
      expect(clock.elapsed, lessThan(const Duration(seconds: 4)));
    });

    test('a broken gateway finder does not escape', () async {
      final r = await within(track(mapper(fast(pmp: pmp), gateways: FixedGateways(const [], fail: true))).start());
      expect(r.status, PortMapStatus.failed);
    });
  });

  group('renewal and removal', () {
    test('PCP renews before expiry with the same nonce and port', () async {
      pmp.grantSeconds = 1;
      final m = track(mapper(fast(pmp: pmp)));
      await within(m.start());
      await Future<void>.delayed(const Duration(milliseconds: 1500));
      final reqs = pmp.pcpRequests;
      expect(reqs.length, greaterThanOrEqualTo(2));
      expect(reqs[1].nonce, reqs[0].nonce);
      expect(reqs[1].suggestedPort, 7420);
      expect(m.current.status, PortMapStatus.mapped);
    });

    test('a renewal that moves the port is reported', () async {
      pmp.grantSeconds = 1;
      final m = track(mapper(fast(pmp: pmp)));
      await within(m.start());
      final next = m.changes.first;
      pmp.forcePort = 50001;
      final r = await within(next);
      expect(r.status, PortMapStatus.mapped);
      expect(r.externalPort, 50001);
    });

    test('NAT-PMP renews too', () async {
      pmp.pcp = false;
      pmp.grantSeconds = 1;
      final m = track(mapper(fast(pmp: pmp)));
      await within(m.start());
      await Future<void>.delayed(const Duration(milliseconds: 1500));
      expect(pmp.natPmpRequests.where((q) => q.natPmpOp == 2).length, greaterThanOrEqualTo(2));
    });

    test('a mapping that cannot be renewed is lost, then recovered', () async {
      pmp.grantSeconds = 1;
      final m = track(mapper(fast(pmp: pmp, methods: const [MapMethod.pcp])));
      await within(m.start());
      pmp.silent = true;
      final seen = <PortMapStatus>[];
      final sub = m.changes.listen((r) => seen.add(r.status));
      await within(m.changes.firstWhere((r) => r.status == PortMapStatus.lost));
      pmp.silent = false;
      await within(m.changes.firstWhere((r) => r.status == PortMapStatus.mapped));
      await sub.cancel();
      expect(seen.first, PortMapStatus.lost);
    });

    test('a renewal that finds CGNAT drops the mapping and says so', () async {
      pmp.grantSeconds = 1;
      final m = track(mapper(fast(pmp: pmp)));
      await within(m.start());
      pmp.external = InternetAddress('100.64.9.9');
      final r = await within(m.changes.firstWhere((r) => r.status != PortMapStatus.mapped));
      expect(r.status, PortMapStatus.cgnat);
    });

    test('stop removes a PCP mapping, reports stopped and closes the stream', () async {
      final m = mapper(fast(pmp: pmp));
      await within(m.start());
      final events = <PortMapStatus>[];
      final done = Completer<void>();
      m.changes.listen((r) => events.add(r.status), onDone: done.complete);
      await within(m.stop());
      await within(done.future);
      expect(pmp.pcpRequests.last.lifetime, 0);
      expect(pmp.pcpRequests.last.nonce, pmp.pcpRequests.first.nonce);
      expect(events, [PortMapStatus.stopped]);
    });

    test('stop removes a NAT-PMP mapping', () async {
      pmp.pcp = false;
      final m = mapper(fast(pmp: pmp));
      await within(m.start());
      await within(m.stop());
      final last = pmp.natPmpRequests.last;
      expect(last.natPmpOp, 2);
      expect(last.lifetime, 0);
      expect(last.suggestedPort, 0);
    });

    test('stop is bounded when the gateway has gone quiet, and stop twice is fine', () async {
      final m = mapper(fast(pmp: pmp));
      await within(m.start());
      pmp.silent = true;
      final clock = Stopwatch()..start();
      await within(m.stop());
      await within(m.stop());
      expect(clock.elapsed, lessThan(const Duration(seconds: 3)));
    });

    test('start after stop does nothing', () async {
      final m = mapper(fast(pmp: pmp));
      await within(m.stop());
      final r = await within(m.start());
      expect(r.status, PortMapStatus.stopped);
      expect(pmp.requests, isEmpty);
    });
  });

  group('a guessed gateway', () {
    final guessed = FixedGateways([Gateway(address: loopback, local: loopback, guessed: true, localPrefixLength: 8)]);

    test('is held for confirmation, with nothing sent to it', () async {
      final m = track(mapper(fast(pmp: pmp), gateways: guessed));
      final r = await within(m.start());
      expect(r.status, PortMapStatus.needsConfirmation);
      expect(r.gateway!.guessed, isTrue);
      expect(r.gateway!.address.address, '127.0.0.1');
      expect(pmp.requests, isEmpty);
    });

    test('maps once the user confirms it', () async {
      final m = track(mapper(fast(pmp: pmp), gateways: guessed));
      final first = await within(m.start());
      final next = m.changes.first;
      final r = await within(m.confirmGateway(first.gateway!));
      expect(r.status, PortMapStatus.mapped);
      expect((await within(next)).status, PortMapStatus.mapped);
      expect(pmp.pcpRequests, hasLength(1));
    });
  });

  group('mapping store', () {
    MappingRecord leftover({
      MapMethod method = MapMethod.pcp,
      String gateway = '127.0.0.1',
      String owner = 'dead0000beef0000',
      Duration left = const Duration(hours: 1),
      int externalPort = 7000,
      MapProtocol protocol = MapProtocol.tcp,
      int internalPort = 7420,
    }) =>
        MappingRecord(
          owner: owner,
          method: method,
          protocol: protocol,
          gateway: InternetAddress(gateway),
          internalAddress: loopback,
          internalPort: internalPort,
          externalPort: externalPort,
          expiresAt: DateTime.now().add(left),
          nonce: method == MapMethod.pcp ? Uint8List.fromList(List.filled(12, 0xab)) : null,
        );

    test('records a mapping and forgets it once stop has removed it', () async {
      final store = MemoryMappingStore();
      final m = mapper(fast(pmp: pmp), store: store);
      final r = await within(m.start());
      final rec = store.records.single;
      expect(rec.method, MapMethod.pcp);
      expect(rec.gateway.address, '127.0.0.1');
      expect(rec.internalAddress.address, '127.0.0.1');
      expect(rec.internalPort, 7420);
      expect(rec.externalPort, r.externalPort);
      expect(rec.nonce, pmp.pcpRequests.first.nonce);
      expect(rec.expiresAt.isAfter(DateTime.now().add(const Duration(minutes: 119))), isTrue);
      await within(m.stop());
      expect(store.records, isEmpty);
    });

    test('keeps the record when the gateway does not confirm the removal', () async {
      final store = MemoryMappingStore();
      final m = mapper(fast(pmp: pmp), store: store);
      await within(m.start());
      pmp.silent = true;
      await within(m.stop());
      expect(store.records, hasLength(1));
    });

    test('a start deletes a PCP leftover with its own nonce, then maps', () async {
      final store = MemoryMappingStore()..records = [leftover()];
      final r = await within(track(mapper(fast(pmp: pmp), store: store)).start());
      expect(r.status, PortMapStatus.mapped);
      final reqs = pmp.pcpRequests;
      expect(reqs.first.lifetime, 0);
      expect(reqs.first.nonce, List.filled(12, 0xab));
      expect(reqs[1].lifetime, 7200);
      expect(store.records.single.owner, isNot('dead0000beef0000'));
    });

    test('a start deletes a NAT-PMP leftover', () async {
      pmp.pcp = false;
      final store = MemoryMappingStore()..records = [leftover(method: MapMethod.natPmp)];
      await within(track(mapper(fast(pmp: pmp), store: store)).start());
      final first = pmp.natPmpRequests.first;
      expect(first.natPmpOp, 2);
      expect(first.lifetime, 0);
    });

    test('a start deletes a UPnP leftover by its external port and protocol', () async {
      await upnp.start();
      final store = MemoryMappingStore()
        ..records = [leftover(method: MapMethod.upnp, externalPort: 7001, protocol: MapProtocol.udp)];
      await within(track(mapper(fast(upnp: upnp, methods: const [MapMethod.upnp]), store: store)).start());
      final del = upnp.callsOf('DeletePortMapping').single.args;
      expect(del['NewExternalPort'], '7001');
      expect(del['NewProtocol'], 'UDP');
      expect(upnp.calls.indexWhere((c) => c.action == 'DeletePortMapping'),
          lessThan(upnp.calls.indexWhere((c) => c.action == 'AddPortMapping')));
      await upnp.close();
    });

    test('expired leftovers are dropped unasked; other networks\' and undeletable ones are kept', () async {
      pmp.silent = true;
      final store = MemoryMappingStore()
        ..records = [
          leftover(left: const Duration(seconds: -1), owner: 'expired', internalPort: 7501),
          leftover(gateway: '192.0.2.1', owner: 'othernet', internalPort: 7502),
          leftover(owner: 'quiet', internalPort: 7503),
        ];
      await within(track(mapper(fast(pmp: pmp, methods: const [MapMethod.pcp]), store: store)).start());
      expect(store.records.map((r) => r.owner), unorderedEquals(['othernet', 'quiet']));
      // Only 'quiet' was tried (perhaps retransmitted): the others never reach this gateway.
      expect(pmp.pcpRequests.where((q) => q.lifetime == 0).map((q) => q.internalPort).toSet(), {7503});
    });

    test('a live mapper\'s mapping is not taken for a leftover', () async {
      final store = MemoryMappingStore();
      final a = track(mapper(fast(pmp: pmp), store: store));
      await within(a.start());
      final b = track(mapper(fast(pmp: pmp), port: 7421, store: store));
      await within(b.start());
      expect(pmp.pcpRequests.where((q) => q.lifetime == 0), isEmpty);
      expect(store.records, hasLength(2));
    });

    test('the file store round-trips and reads bad files as empty', () async {
      final dir = await Directory.systemTemp.createTemp('portmap');
      addTearDown(() => dir.delete(recursive: true));
      final store = FileMappingStore('${dir.path}/sub/mappings.json');
      expect(await store.read(), isEmpty);
      await store.write([leftover(), leftover(method: MapMethod.upnp, owner: 'b')]);
      final back = await store.read();
      expect(back.map((r) => r.owner), ['dead0000beef0000', 'b']);
      expect(back.first.nonce, List.filled(12, 0xab));
      expect(back.first.sameMapping(leftover()), isTrue);
      final f = File(store.path);
      for (final bad in ['not json', '{"v":2,"mappings":[]}', '[1,2]']) {
        await f.writeAsString(bad);
        expect(await store.read(), isEmpty);
      }
      await f.writeAsString('{"v":1,"mappings":[{"owner":"x","method":"pcp","protocol":"tcp","gateway":"1.2.3.4",'
          '"internal":"10.0.0.2","internalPort":7420,"externalPort":70000,"expiresAt":1,"nonce":"00"},'
          '{"owner":"y","method":"upnp","protocol":"udp","gateway":"1.2.3.4","internal":"10.0.0.2",'
          '"internalPort":7420,"externalPort":7420,"expiresAt":1}]}');
      expect((await store.read()).map((r) => r.owner), ['y']);
      await f.writeAsString('{"v":1,"mappings":[${List.filled(2000, '"${'x' * 10}"').join(',')}]}');
      expect(await store.read(), isEmpty); // over 16 KiB
    });
  });
}
