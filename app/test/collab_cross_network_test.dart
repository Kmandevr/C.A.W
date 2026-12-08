// Hosting across networks (lib/model/collab/cross_network.dart, hosting.dart, live_link.dart) with the fake routers
// of collab_portmap_fakes.dart and fake interfaces: the router port is opened only under a non-LAN policy and with
// the setting on, recorded and removed on stop; invites carry the LAN, global IPv6 and mapped candidates; the
// reachability report gives each path a plain reason and never says "worked" without a test; STUN waits for
// consent; and a change of addresses refreshes live invites (members hearing it: collab_address_join_test.dart).
import 'dart:io';

import 'package:caw/model/collab/cross_network.dart';
import 'package:caw/model/collab/hosting.dart';
import 'package:caw/model/collab/identity.dart';
import 'package:caw/model/collab/link.dart';
import 'package:caw/model/collab/live_link.dart';
import 'package:caw/model/collab/network_settings.dart';
import 'package:caw/model/collab/reachability.dart';
import 'package:caw_collab/caw_collab.dart';
import 'package:caw_collab/net/portmap/portmap.dart';
import 'package:caw_collab/server.dart' show AdminError, AdminErrors, PairLink;
import 'package:flutter_test/flutter_test.dart';

import 'collab_hosting_test.dart' show FakeDiscovery, FakeService;
import 'collab_portmap_fakes.dart';
import 'collab_stun_test.dart' show FakeStunServer;

const _port = 47011;
final _lan = InternetAddress('192.168.1.20');
final _v6 = InternetAddress('2a00:1450:4001::20');
final _fp = 'ab' * 32;

PortMapperSettings _fast(FakePmpRouter pmp) => PortMapperSettings(
      methods: const [MapMethod.pcp, MapMethod.natPmp],
      udpTimeout: const Duration(milliseconds: 400),
      serverPort: pmp.port,
      minRenewGap: const Duration(milliseconds: 100),
      retryAfterLoss: const Duration(milliseconds: 300),
      stopTimeout: const Duration(seconds: 1),
    );

/// Fake platform parts: fixed interfaces, the loopback router, a self-test that finds [seen] at every address.
CrossNetworkEnv _env(FakePmpRouter pmp,
        {List<InternetAddress>? addresses, GatewayFinder? gateways, String? seen, StunClient? stun, List<HostAddress>? tried}) =>
    CrossNetworkEnv(
      interfaces: () async => addresses ?? [_lan, _v6, InternetAddress('fe80::1')],
      gateways: gateways ?? loopbackGateway,
      mapperSettings: _fast(pmp),
      stun: stun ?? StunClient(firstWait: const Duration(milliseconds: 50), attempts: 1),
      reachFingerprint: (a) async {
        tried?.add(a);
        return seen;
      },
    );

CrossNetworkHost _host(FakePmpRouter pmp,
        {NetAdmission admission = NetAdmission.internetInvited,
        CrossNetworkSettings? settings,
        bool onLocalNetwork = true,
        List<InternetAddress>? addresses,
        GatewayFinder? gateways,
        String? seen,
        StunClient? stun,
        String? store,
        List<HostAddress>? tried}) =>
    CrossNetworkHost(
        port: _port,
        admission: admission,
        settings: settings ?? CrossNetworkSettings(),
        fingerprint: _fp,
        onLocalNetwork: onLocalNetwork,
        mappingStorePath: store,
        env: _env(pmp, addresses: addresses, gateways: gateways, seen: seen, stun: stun, tried: tried));

ReachCheck _at(CrossNetworkHost h, ReachPath p) => h.report[p]!;

void main() {
  late FakePmpRouter pmp;
  late Directory dir;
  setUp(() async {
    pmp = FakePmpRouter();
    await pmp.start();
    dir = Directory.systemTemp.createTempSync('caw_cross_');
  });
  tearDown(() {
    pmp.close();
    dir.deleteSync(recursive: true);
  });

  group('the router mapping and the candidates', () {
    test('a non-LAN policy maps the port, records it, lists LAN, IPv6 and outside candidates, and removes it on stop', () async {
      final store = '${dir.path}/portmap.json';
      final tried = <HostAddress>[];
      final h = _host(pmp, store: store, tried: tried);
      await h.start();
      expect(pmp.pcpRequests.where((r) => r.lifetime > 0).map((r) => r.internalPort), contains(_port));
      expect(h.mapping!.isMapped, isTrue);
      expect(h.candidates, [
        InviteCandidate(InviteCandidateKind.lan, _lan.address, _port),
        InviteCandidate(InviteCandidateKind.v6, _v6.address, _port),
        InviteCandidate(InviteCandidateKind.ext, '203.0.113.7', _port),
      ], reason: 'link-local IPv6 is never a candidate');
      expect(await FileMappingStore(store).read(), isNotEmpty, reason: 'recorded for the next start\'s cleanup');

      // The self-test found nothing at the outside address: inconclusive, not "failed" and never "worked".
      expect(tried, [HostAddress('203.0.113.7', _port)]);
      final m = _at(h, ReachPath.routerMapping);
      expect((m.outcome, m.reason), (ReachOutcome.untested, ReachReason.hairpinInconclusive));
      expect(h.report.outsideWorked, isFalse);
      expect(_at(h, ReachPath.ipv6).reason, ReachReason.ipv6Firewall);
      expect(_at(h, ReachPath.ipv6).outcome, ReachOutcome.untested);

      await h.stop();
      expect(pmp.pcpRequests.last.lifetime, 0, reason: 'the mapping deleted on stop');
      expect(await FileMappingStore(store).read(), isEmpty);
    });

    test('the self-test finding this host\'s own key is the only way to "worked"', () async {
      final h = _host(pmp, seen: _fp);
      await h.start();
      final m = _at(h, ReachPath.routerMapping);
      expect((m.outcome, m.reason, m.address), (ReachOutcome.worked, ReachReason.selfTestPassed, 'ext:203.0.113.7:$_port'));
      expect(h.report.outsideWorked, isTrue);
      await h.stop();

      final other = _host(pmp, seen: 'cd' * 32);
      await other.start();
      expect(_at(other, ReachPath.routerMapping).outcome, ReachOutcome.untested, reason: 'another host answered there');
      await other.stop();

      final quiet = _host(pmp, settings: CrossNetworkSettings(selfTest: false), seen: _fp);
      await quiet.start();
      expect(_at(quiet, ReachPath.routerMapping).reason, ReachReason.mapped, reason: 'mapped, untested');
      await quiet.stop();
    });

    test('with port opening off, or under the LAN policy, nothing is sent to the router', () async {
      final off = _host(pmp, settings: CrossNetworkSettings(openRouterPort: false));
      await off.start();
      expect(pmp.requests, isEmpty);
      expect(off.mapping, isNull);
      expect(off.candidates.map((c) => c.kind), [InviteCandidateKind.lan, InviteCandidateKind.v6]);
      expect(_at(off, ReachPath.routerMapping).reason, ReachReason.mappingOff);
      await off.stop();

      final lan = _host(pmp, admission: NetAdmission.lan);
      await lan.start();
      expect(pmp.requests, isEmpty, reason: 'a LAN-only session never opens a router port');
      expect(lan.candidates, [InviteCandidate(InviteCandidateKind.lan, _lan.address, _port)]);
      for (final p in [ReachPath.ipv6, ReachPath.routerMapping, ReachPath.stunAddress, ReachPath.relay]) {
        expect(_at(lan, p).reason, ReachReason.lanOnly);
      }
      expect(lan.needsStunConsent, isFalse, reason: 'a LAN session never asks STUN');
      await lan.stop();
    });

    test('candidate kinds switched off stay out of invites; relays come from the settings', () async {
      final h = _host(pmp,
          settings: CrossNetworkSettings(
              candidateKinds: {InviteCandidateKind.lan, InviteCandidateKind.relay}, relays: [HostAddress('relay.example.org', 443)]));
      await h.start();
      expect(h.candidates, [
        InviteCandidate(InviteCandidateKind.lan, _lan.address, _port),
        InviteCandidate(InviteCandidateKind.relay, 'relay.example.org', 443),
      ]);
      expect(_at(h, ReachPath.ipv6).reason, ReachReason.kindOff);
      expect(_at(h, ReachPath.routerMapping).reason, ReachReason.kindOff);
      expect(_at(h, ReachPath.relay).reason, ReachReason.relaySet);
      await h.stop();
    });
  });

  group('the reasons', () {
    Future<ReachCheck> mappingWith(void Function() setUpRouter,
        {GatewayFinder? gateways, bool onLocalNetwork = true}) async {
      setUpRouter();
      final h = _host(pmp, gateways: gateways, onLocalNetwork: onLocalNetwork);
      await h.start();
      final c = _at(h, ReachPath.routerMapping);
      expect(h.candidates.where((c) => c.kind == InviteCandidateKind.ext), isEmpty, reason: 'no outside candidate for ${c.reason}');
      await h.stop();
      return c;
    }

    test('carrier-grade NAT, double NAT, a refusing router, no router, a guessed router, mobile data', () async {
      var c = await mappingWith(() => pmp.external = InternetAddress('100.64.10.1'));
      expect((c.outcome, c.reason), (ReachOutcome.failed, ReachReason.cgnat));
      c = await mappingWith(() => pmp.external = InternetAddress('192.168.0.2'));
      expect((c.outcome, c.reason), (ReachOutcome.failed, ReachReason.doubleNat));
      c = await mappingWith(() {
        pmp.external = InternetAddress('203.0.113.7');
        pmp.pcpResult = 2; // NOT_AUTHORIZED
        pmp.natPmp = false;
      });
      expect((c.outcome, c.reason), (ReachOutcome.failed, ReachReason.routerRefused));
      pmp.pcpResult = 0;
      pmp.natPmp = true;
      c = await mappingWith(() {}, gateways: FixedGateways(const []));
      expect((c.outcome, c.reason), (ReachOutcome.failed, ReachReason.noGateway));
      c = await mappingWith(() {}, gateways: FixedGateways(const []), onLocalNetwork: false);
      expect((c.outcome, c.reason), (ReachOutcome.failed, ReachReason.mobileData));
      pmp.requests.clear();
      c = await mappingWith(() {}, gateways: FixedGateways([Gateway(address: loopback, local: loopback, guessed: true)]));
      expect((c.outcome, c.reason), (ReachOutcome.untested, ReachReason.gatewayNeedsConfirmation));
      expect(pmp.requests, isEmpty, reason: 'nothing is sent to a guessed router');
    });

    test('a guessed router is used once confirmed', () async {
      final h = _host(pmp, gateways: FixedGateways([Gateway(address: loopback, local: loopback, guessed: true)]));
      await h.start();
      expect(h.report.needsUser, isTrue);
      await h.confirmGateway();
      expect(h.mapping!.isMapped, isTrue);
      expect(h.candidates.map((c) => c.kind), contains(InviteCandidateKind.ext));
      await h.stop();
    });

    test('no global IPv6 address', () async {
      final h = _host(pmp, addresses: [_lan]);
      await h.start();
      expect((_at(h, ReachPath.ipv6).outcome, _at(h, ReachPath.ipv6).reason), (ReachOutcome.failed, ReachReason.noGlobalIpv6));
      await h.stop();
    });

    test('STUN asks first, sends nothing until allowed, and shows a second NAT the router can\'t see', () async {
      final stun = FakeStunServer()..answerAddress = InternetAddress('198.51.100.20');
      await stun.start();
      addTearDown(stun.close);
      final settings = CrossNetworkSettings(stunServers: [StunServer('127.0.0.1', stun.port)]);
      final h = _host(pmp, settings: settings);
      await h.start();
      expect(h.needsStunConsent, isTrue);
      expect(stun.requests, isEmpty);
      expect(_at(h, ReachPath.stunAddress).reason, ReachReason.stunNotAllowed);
      expect(h.report.needsUser, isTrue);
      expect(h.mapping!.isMapped, isTrue);

      await h.answerStun(true);
      expect(stun.requests, hasLength(1));
      expect(_at(h, ReachPath.stunAddress).reason, ReachReason.stunBehindNat);
      // The router says 203.0.113.7, the internet sees 198.51.100.20: another NAT outside the router.
      expect((_at(h, ReachPath.routerMapping).outcome, _at(h, ReachPath.routerMapping).reason), (ReachOutcome.failed, ReachReason.doubleNat));
      expect(h.candidates.where((c) => c.kind == InviteCandidateKind.ext), isEmpty);
      await h.stop();

      final denied = _host(pmp, settings: settings.copyWith(stun: StunMode.off));
      await denied.start();
      expect(_at(denied, ReachPath.stunAddress).reason, ReachReason.stunOff);
      expect(denied.needsStunConsent, isFalse);
      await denied.stop();
      expect(stun.requests, hasLength(1));
    });

    test('STUN seeing one of this device\'s own addresses means no NAT: the listening port is a candidate', () async {
      final stun = FakeStunServer()..answerAddress = InternetAddress('198.51.100.20');
      await stun.start();
      addTearDown(stun.close);
      final h = _host(pmp,
          settings: CrossNetworkSettings(stun: StunMode.on, openRouterPort: false, stunServers: [StunServer('127.0.0.1', stun.port)]),
          addresses: [_lan, InternetAddress('198.51.100.20')],
          seen: _fp);
      await h.start();
      expect(h.candidates, contains(InviteCandidate(InviteCandidateKind.ext, '198.51.100.20', _port)));
      expect(_at(h, ReachPath.stunAddress).outcome, ReachOutcome.worked);
      await h.stop();
    });
  });

  group('the in-app host', () {
    test('an invited session maps its port, puts the outside candidate in invites and refreshes them', () async {
      final discovery = FakeDiscovery();
      var addresses = <InternetAddress>[_lan, _v6];
      final hosting = SessionHosting(
          service: FakeService(),
          discovery: discovery,
          dataDir: Directory('${dir.path}/hosted'),
          mappingStorePath: '${dir.path}/portmap.json',
          crossEnv: CrossNetworkEnv(
              interfaces: () async => [InternetAddress.loopbackIPv4, ...addresses],
              gateways: loopbackGateway,
              mapperSettings: _fast(pmp),
              reachFingerprint: (_) async => null));
      final link = LiveCollabLink(
          hosting: hosting,
          discovery: discovery,
          identity: () => CollabIdentity.open(base: Directory('${dir.path}/host')),
          cacheRoot: Directory('${dir.path}/host/cache'),
          appVersion: '1.1.4-test',
          network: CrossNetworkSettings(admission: NetAdmission.internetInvited, stun: StunMode.off));
      addTearDown(link.dispose);
      await link.host(HostDraft(lobby: Lobby.private, password: 'correct horse battery staple'));
      await hosting.outsideReady;
      final port = hosting.port!;
      expect(pmp.pcpRequests.any((r) => r.internalPort == port && r.lifetime > 0), isTrue);
      expect(link.reachability![ReachPath.routerMapping]!.reason, ReachReason.hairpinInconclusive);

      final invite = await link.makeInvite(role: Role.collaborator, uses: 1);
      final parsed = InviteLink.parse(invite.text);
      expect(parsed.candidates, [
        InviteCandidate(InviteCandidateKind.lan, _lan.address, port),
        InviteCandidate(InviteCandidateKind.v6, _v6.address, port),
        InviteCandidate(InviteCandidateKind.ext, '203.0.113.7', port),
      ]);

      // The device moves to another network: the live invite follows with the same secret.
      final changes = <List<InviteCandidate>>[];
      final sub = hosting.candidateChanges.listen(changes.add);
      addTearDown(sub.cancel);
      addresses = [InternetAddress('10.1.2.3')];
      await link.networkChanged();
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(changes, isNotEmpty);
      final now = InviteLink.parse(link.invites.single.text);
      expect(now.secret, parsed.secret);
      expect(now.candidates.first, InviteCandidate(InviteCandidateKind.lan, '10.1.2.3', port));
      expect(now.candidates.map((c) => c.kind), isNot(contains(InviteCandidateKind.v6)));

      await link.leave();
      expect(pmp.pcpRequests.last.lifetime, 0, reason: 'the mapping goes when hosting stops');
      expect(hosting.reachability, isNull);
    });

    test('a LAN session opens no router port', () async {
      final discovery = FakeDiscovery();
      final hosting = SessionHosting(
          service: FakeService(),
          discovery: discovery,
          dataDir: Directory('${dir.path}/hosted'),
          crossEnv: CrossNetworkEnv(interfaces: () async => [_lan], gateways: loopbackGateway, mapperSettings: _fast(pmp)));
      final link = LiveCollabLink(
          hosting: hosting,
          discovery: discovery,
          identity: () => CollabIdentity.open(base: Directory('${dir.path}/lan')),
          cacheRoot: Directory('${dir.path}/lan/cache'),
          appVersion: '1.1.4-test');
      addTearDown(link.dispose);
      await link.host(HostDraft(lobby: Lobby.public));
      await hosting.outsideReady;
      expect(pmp.requests, isEmpty);
      expect(hosting.mapping, isNull);
      expect(InviteLink.parse((await link.makeInvite(role: Role.viewer, uses: 1)).text).candidates.single.kind, InviteCandidateKind.lan);
    });
  });

  group('the settings', () {
    test('defaults: LAN only, router opening on, STUN asks, unlisted, seamless switching on', () {
      final d = CrossNetworkSettings();
      expect(d.admission, NetAdmission.lan);
      expect(d.openRouterPort, isTrue);
      expect(d.stun, StunMode.ask);
      expect(d.stun.consent, StunConsent.unknown);
      expect(d.stunServers, defaultStunServers);
      expect(d.listed, isFalse);
      expect(d.seamlessSwitching, isTrue);
      expect(d.candidateKinds, InviteCandidateKind.values.toSet());
      expect(d.listenPort, 0, reason: 'any free port unless fixed');
      expect(d.copyWith(fixedPort: true).listenPort, netDefaultPort);
      expect(d.newKeyPerNetwork, isFalse, reason: 'one stable host key unless asked');
    });

    test('a host key per network: its own per scope, stable, bounded', () async {
      final id = await CollabIdentity.open(base: dir);
      final main = await id.hostCertificate();
      final a = await id.hostCertificate(scope: 'internetopen-0123456789abcdef');
      expect(a.fingerprint, isNot(main.fingerprint));
      expect((await id.hostCertificate(scope: 'internetopen-0123456789abcdef')).fingerprint, a.fingerprint);
      expect((await CollabIdentity.open(base: dir)).hostCertificate(scope: 'internetopen-0123456789abcdef').then((c) => c.fingerprint),
          completion(a.fingerprint), reason: 'kept across restarts');
      expect(id.hostCertificate(scope: '../x'), throwsArgumentError);
      for (var i = 0; i < CollabIdentity.maxScopes + 3; i++) {
        await id.hostCertificate(scope: 's$i');
      }
      final kept = dir.listSync(recursive: true).where((e) => RegExp(r'host_certificate_[a-z0-9-]+\.json$').hasMatch(e.path));
      expect(kept.length, CollabIdentity.maxScopes);
      expect((await id.hostCertificate()).fingerprint, main.fingerprint, reason: 'the main key is never pruned');
      expect(CrossNetworkSettings.fromJson(CrossNetworkSettings(newKeyPerNetwork: true).toJson()).newKeyPerNetwork, isTrue);
    });

    test('round-trip through the store, and hostile files fall back field by field', () async {
      final store = NetworkSettingsStore(dir);
      expect((await store.load()).admission, NetAdmission.lan, reason: 'no file yet');
      final s = CrossNetworkSettings(
          admission: NetAdmission.internetInvited,
          fixedPort: true,
          port: 7000,
          openRouterPort: false,
          candidateKinds: {InviteCandidateKind.lan, InviteCandidateKind.v6},
          stun: StunMode.on,
          stunServers: [StunServer('stun.example.org', 3479)],
          listed: true,
          forwarders: ['203.0.113.50'],
          relays: [HostAddress('relay.example.org', 443)],
          maxConnections: 20,
          maxOffNetworkConnections: 6,
          newConnectionsPerSecond: 2.5,
          seamlessSwitching: false,
          selfTest: false);
      await store.save(s);
      final back = await NetworkSettingsStore(dir).load();
      expect(back.toJson(), s.toJson());
      expect(File('${dir.path}/${NetworkSettingsStore.settingsFile}').existsSync(), isTrue);

      final net = back.toNetSettings();
      expect((net.maxConnections, net.maxOffNetworkConnections, net.newConnectionsPerSecond), (20, 6, 2.5));
      expect(net.forwarders, ['203.0.113.50']);

      final hostile = CrossNetworkSettings.fromJson({
        'v': 1,
        'admission': 'everyone',
        'port': 99999,
        'fixed_port': 'yes',
        'candidate_kinds': ['lan', 'warp'],
        'stun': 'always',
        'stun_servers': ['bad host', 'ok.example.org', ...List.filled(20, 'x.org')],
        'forwarders': ['not-an-ip', '198.51.100.1'],
        'relays': ['relay.example.org:443', '::::'],
        'max_connections': -5,
        'new_per_second': 1e9,
        'listed': 1,
      });
      expect(hostile.admission, NetAdmission.lan);
      expect(hostile.port, netDefaultPort);
      expect(hostile.fixedPort, isFalse);
      expect(hostile.candidateKinds, {InviteCandidateKind.lan});
      expect(hostile.stun, StunMode.ask);
      expect(hostile.stunServers.length, CrossNetworkSettings.maxStunServers - 1, reason: 'bounded, the bad one dropped');
      expect(hostile.forwarders, ['198.51.100.1']);
      expect(hostile.relays, [HostAddress('relay.example.org', 443)]);
      expect(hostile.maxConnections, 32);
      expect(hostile.newConnectionsPerSecond, 10);
      expect(hostile.listed, isFalse);
      expect(CrossNetworkSettings.fromJson('junk').toJson(), CrossNetworkSettings().toJson());
      File('${dir.path}/${NetworkSettingsStore.settingsFile}').writeAsStringSync('{not json');
      expect((await store.load()).toJson(), CrossNetworkSettings().toJson());
    });

    test('saved servers persist in their own file', () async {
      final store = NetworkSettingsStore(dir);
      final k = await store.loadServers();
      k.trust(HostAddress('jam.example.org'), 'a' * 64, name: 'Jam');
      await store.saveServers(k);
      expect((await NetworkSettingsStore(dir).loadServers()).all.single.name, 'Jam');
      expect(File('${dir.path}/${NetworkSettingsStore.serversFile}').existsSync(), isTrue);
    });
  });

  group('the session sheet\'s glue', () {
    test('who can join decides the policy, the lobby and the password; a password choice needs a strong one', () {
      expect(WhoCanJoin.thisNetwork.admission, NetAdmission.lan);
      expect(WhoCanJoin.invite.admission, NetAdmission.internetInvited);
      expect(WhoCanJoin.password.admission, NetAdmission.internetInvited);
      expect(WhoCanJoin.of(NetAdmission.lan), WhoCanJoin.thisNetwork);
      expect(WhoCanJoin.of(NetAdmission.internetInvited), WhoCanJoin.invite);
      expect(WhoCanJoin.of(NetAdmission.internetOpen), WhoCanJoin.invite, reason: 'the sheet never opens a session to anyone');

      final saved = HostDraft(lobby: Lobby.public, password: 'pw');
      expect(saved.admissionWith(NetAdmission.internetInvited), NetAdmission.internetInvited, reason: 'no choice: the saved policy');
      expect(saved.hostLobby, Lobby.public);
      expect(saved.hostPassword, '', reason: 'a public lobby carries no password');

      final invite = HostDraft(who: WhoCanJoin.invite, lobby: Lobby.public, password: 'left over');
      expect(invite.admissionWith(NetAdmission.lan), NetAdmission.internetInvited);
      expect(invite.hostLobby, Lobby.private);
      expect(invite.hostPassword, '');
      expect(invite.problem(), isNull);

      final pw = HostDraft(who: WhoCanJoin.password);
      expect(pw.problem(), contains('Choose a password'));
      pw.password = 'short';
      expect(pw.problem(), contains('at least 10'));
      pw.password = 'red fox big sky';
      expect(pw.problem(), isNull);
      expect(pw.hostPassword, 'red fox big sky');
      expect(HostDraft(who: WhoCanJoin.thisNetwork, password: 'a').problem(), isNull, reason: 'LAN only: any password');
    });

    test('the reach sums up as internet, untested, checking, this network or not reachable with its reasons', () {
      ReachabilityReport r(List<ReachCheck> c) => ReachabilityReport(c);
      const lan = ReachCheck(ReachPath.lan, ReachOutcome.untested, ReachReason.listening);
      expect(HostReach.of(NetAdmission.lan, null).state, ReachState.thisNetwork);
      expect(HostReach.of(null, null).state, ReachState.thisNetwork);
      expect(HostReach.of(NetAdmission.internetInvited, null).state, ReachState.checking);
      final worked = HostReach.of(NetAdmission.internetInvited,
          r([lan, const ReachCheck(ReachPath.routerMapping, ReachOutcome.worked, ReachReason.selfTestPassed)]));
      expect(worked.state, ReachState.internet);
      expect(worked.why, [ReachReason.selfTestPassed.text]);
      final v6 = HostReach.of(NetAdmission.internetInvited, r([
        lan,
        const ReachCheck(ReachPath.ipv6, ReachOutcome.untested, ReachReason.ipv6Firewall),
        const ReachCheck(ReachPath.routerMapping, ReachOutcome.failed, ReachReason.mobileData),
      ]));
      expect(v6.state, ReachState.internetUntested);
      expect(v6.why, [ReachReason.ipv6Firewall.text]);
      expect(
          HostReach.of(NetAdmission.internetInvited,
                  r([lan, const ReachCheck(ReachPath.routerMapping, ReachOutcome.untested, ReachReason.mappingPending)]))
              .state,
          ReachState.checking);
      final none = HostReach.of(NetAdmission.internetInvited, r([
        lan,
        const ReachCheck(ReachPath.ipv6, ReachOutcome.failed, ReachReason.noGlobalIpv6),
        const ReachCheck(ReachPath.routerMapping, ReachOutcome.failed, ReachReason.mobileData),
        const ReachCheck(ReachPath.stunAddress, ReachOutcome.untested, ReachReason.stunNotAllowed),
        const ReachCheck(ReachPath.relay, ReachOutcome.untested, ReachReason.noRelay),
      ]));
      expect(none.state, ReachState.notReachable);
      expect(none.why, [ReachReason.noGlobalIpv6.text, ReachReason.mobileData.text, ReachReason.stunNotAllowed.text]);
    });

    LiveCollabLink phone(String name, FakeDiscovery discovery, {NetworkSettingsStore? store,
        Future<String> Function(PairLink, DeviceKey, String)? pairer}) {
      final base = Directory('${dir.path}/$name')..createSync();
      final hosting = SessionHosting(
          service: FakeService(),
          discovery: discovery,
          dataDir: Directory('${base.path}/hosted'),
          allowAnyInterface: false,
          crossEnv: CrossNetworkEnv(
              interfaces: () async => [InternetAddress.loopbackIPv4, _v6],
              gateways: loopbackGateway,
              mapperSettings: _fast(pmp),
              reachFingerprint: (_) async => null));
      final link = LiveCollabLink(
          hosting: hosting,
          discovery: discovery,
          identity: () => CollabIdentity.open(base: base),
          cacheRoot: Directory('${base.path}/cache'),
          appVersion: '1.1.4-test',
          networkStore: store ?? NetworkSettingsStore(base),
          pairer: pairer ?? (_, _, _) async => 'x');
      addTearDown(link.dispose);
      return link;
    }

    test('a phone on mobile data: this network only is refused, an invite hosts, and the choice is remembered', () async {
      final discovery = FakeDiscovery(); // no Wi-Fi address
      final store = NetworkSettingsStore(dir);
      final link = phone('data', discovery, store: store);
      expect(await link.canHostThisNetwork(), isFalse);
      await expectLater(link.host(HostDraft(who: WhoCanJoin.thisNetwork)),
          throwsA(isA<CollabLinkError>().having((e) => e.message, 'message', contains('Wi-Fi'))));
      expect(link.phase, SessionPhase.idle);

      await link.host(HostDraft(who: WhoCanJoin.invite));
      expect(link.phase, SessionPhase.hosting);
      expect(link.hostedAdmission, NetAdmission.internetInvited);
      expect(link.hostFingerprint, isNotNull);
      expect((await store.load()).admission, NetAdmission.internetInvited, reason: 'remembered for the next session');
      await link.leave();
      expect(link.hostedAdmission, isNull);

      discovery.wifi = '192.168.1.20';
      expect(await link.canHostThisNetwork(), isTrue);
    });

    test('pairing a server saves it as trusted at its first address; a wrong code says so', () async {
      final store = NetworkSettingsStore(dir);
      PairLink? asked;
      var fail = false;
      final link = phone('pair', FakeDiscovery(), store: store, pairer: (l, key, name) async {
        asked = l;
        if (fail) throw const AdminError(AdminErrors.badCode, 'bad code');
        return key.memberId;
      });
      final pl = PairLink(candidates: [InviteCandidate.inferred('203.0.113.9', 7420)], fingerprint: _fp, code: 'ABCDE-FGHJK');
      expect(await link.pairServer(pl), isNotEmpty);
      expect(asked!.code, 'ABCDE-FGHJK');
      final saved = (await store.loadServers())[HostAddress('203.0.113.9', 7420)]!;
      expect(saved.fingerprint, _fp);
      expect(saved.name, 'caw-server');
      expect((await link.savedHosts()).single.address.host, '203.0.113.9');
      fail = true;
      await expectLater(link.pairServer(pl), throwsA(isA<CollabLinkError>().having((e) => e.message, 'message', contains('wrong'))));
      await link.forgetHost(HostAddress('203.0.113.9', 7420));
      expect(await link.savedHosts(), isEmpty);
    });
  });
}
