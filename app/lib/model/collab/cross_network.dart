// Making a hosted session reachable from other networks: the router port mapping (only under a non-LAN admission
// policy, recorded in the app's support folder, removed when hosting stops, renewed by the mapper), the candidates
// invites carry (LAN addresses, global IPv6, the mapped outside address, a STUN-seen address of this device's
// own, relays), the STUN consent gate, the reachability report and a self-test through the outside address.
// Never throws; owned by SessionHosting (hosting.dart).
import 'dart:async';
import 'dart:io';

import 'package:caw_collab/caw_collab.dart';
import 'package:caw_collab/net/portmap/portmap.dart';

import 'network_settings.dart';
import 'reachability.dart';

/// What [CrossNetworkHost] reaches the platform through; tests replace each part.
class CrossNetworkEnv {
  CrossNetworkEnv({
    Future<List<InternetAddress>> Function()? interfaces,
    this.gateways,
    this.mapperSettings = const PortMapperSettings(),
    StunClient? stun,
    Future<String?> Function(HostAddress address)? reachFingerprint,
    this.selfTestTimeout = const Duration(seconds: 4),
  })  : interfaces = interfaces ?? _systemAddresses,
        stun = stun ?? StunClient(),
        reachFingerprint = reachFingerprint ?? _statusFingerprint(selfTestTimeout);

  /// This device's addresses (every interface, loopback left out).
  final Future<List<InternetAddress>> Function() interfaces;

  /// Where the router is (null: the system's routing table).
  final GatewayFinder? gateways;
  final PortMapperSettings mapperSettings;
  final StunClient stun;

  /// The certificate fingerprint of whatever answers at an address (the self-test); null when nothing does.
  final Future<String?> Function(HostAddress address) reachFingerprint;
  final Duration selfTestTimeout;

  static Future<List<InternetAddress>> _systemAddresses() async {
    try {
      return [
        for (final i in await NetworkInterface.list(includeLoopback: false, type: InternetAddressType.any)) ...i.addresses,
      ];
    } on Object {
      return const [];
    }
  }

  static Future<String?> Function(HostAddress) _statusFingerprint(Duration timeout) => (a) async {
        try {
          final s = await queryHostStatus(a, settings: NetSettings(handshakeTimeout: timeout));
          return s.fingerprint;
        } on AddressJoinError {
          return null;
        }
      };
}

/// One hosted session's reach from other networks. [start] after the host listens on [port]; [stop] when
/// hosting stops (the router mapping is removed then).
class CrossNetworkHost {
  CrossNetworkHost({
    required this.port,
    required this.admission,
    required this.settings,
    required this.fingerprint,
    this.boundAddress,
    this.onLocalNetwork = true,
    this.mappingStorePath,
    CrossNetworkEnv? env,
  }) : env = env ?? CrossNetworkEnv() {
    _stun = StunGate(
        consent: settings.stun.consent, servers: settings.stunServers, client: this.env.stun, enabled: settings.stun != StunMode.off);
  }

  final int port;
  final NetAdmission admission;
  final CrossNetworkSettings settings;

  /// The host certificate's fingerprint, which the self-test expects to find at the outside address.
  final String fingerprint;

  /// The address the host listens on, or null for every interface.
  final String? boundAddress;

  /// Whether the device is on Wi-Fi or Ethernet (false: mobile data, or no network the platform names).
  final bool onLocalNetwork;

  /// The router mapping record's file ([FileMappingStore]) in the app's support folder; null keeps it in memory.
  final String? mappingStorePath;
  final CrossNetworkEnv env;

  late final StunGate _stun;
  PortMapper? _mapper;
  StreamSubscription<PortMapResult>? _mapSub;
  var _candidates = const <InviteCandidate>[];
  var _local = const <InternetAddress>[];
  ReachabilityReport _report = ReachabilityReport(const []);
  final _tested = <ReachPath, ReachCheck>{};
  bool _stopped = false;
  final _changes = StreamController<void>.broadcast();

  /// Called with the new candidates whenever they change (not for the first gather in [start]).
  void Function(List<InviteCandidate> candidates)? onCandidates;

  /// Where invites point, best first by kind.
  List<InviteCandidate> get candidates => _candidates;
  ReachabilityReport get report => _report;

  /// Whether a screen should ask the user about STUN now.
  bool get needsStunConsent => admission != NetAdmission.lan && _stun.needsConsent;

  /// The router mapping's latest outcome; null when no mapper runs.
  PortMapResult? get mapping => _mapper?.current;

  /// Each change of candidates or report.
  Stream<void> get changes => _changes.stream;

  bool get _outside => admission != NetAdmission.lan;

  /// Gathers this device's addresses at once; under a non-LAN policy then maps the router port, asks STUN when
  /// allowed and, when the settings say so and there is an outside address, runs [selfTest].
  Future<void> start() async {
    await gather();
    await startOutside();
  }

  /// Reads this device's addresses into [candidates] (quick: no network traffic).
  Future<void> gather() => _refresh(announce: false);

  /// The slow part of [start] (the router, STUN, the self-test): nothing under the LAN policy.
  Future<void> startOutside() async {
    if (!_outside || _stopped) return;
    // A port opened for addresses invites won't carry would only widen what reaches this device.
    if (settings.openRouterPort && settings.candidateKinds.contains(InviteCandidateKind.ext)) {
      final m = _mapper = PortMapper(
          internalPort: port,
          externalPort: settings.fixedPort ? settings.port : port,
          settings: env.mapperSettings,
          gateways: env.gateways,
          store: mappingStorePath == null ? null : FileMappingStore(mappingStorePath!));
      // Renewals, a new address or port, a lost mapping: candidates and the report follow.
      _mapSub = m.changes.listen((_) => unawaited(_refresh()));
      await m.start();
    }
    await _stun.run();
    await _refresh();
    if (settings.selfTest) await selfTest();
  }

  /// The user's answer to "ask a public STUN server for this device's address?". The caller saves it in the
  /// settings ([StunMode.on] or [StunMode.off]).
  Future<void> answerStun(bool allow) async {
    _stun.consent = allow ? StunConsent.allowed : StunConsent.denied;
    if (_stopped) return;
    await _stun.run();
    await _refresh();
    if (allow && settings.selfTest) await selfTest();
  }

  /// The user confirmed the guessed router ([PortMapStatus.needsConfirmation]).
  Future<void> confirmGateway() async {
    final m = _mapper, gw = m?.current.gateway;
    if (m == null || gw == null || m.current.status != PortMapStatus.needsConfirmation) return;
    await m.confirmGateway(gw);
    await _refresh();
    if (settings.selfTest) await selfTest();
  }

  /// The device's network changed: addresses are read again and STUN asked again (the mapper renews by itself).
  Future<void> networkChanged() async {
    _tested.clear();
    if (_outside) await _stun.run();
    await _refresh();
  }

  /// Tries each outside candidate (router mapping, STUN-seen address) from this device and looks for this host's
  /// certificate there. Success shows the path works; failure is only inconclusive, since many routers do not loop
  /// a connection to their own outside address back in (no hairpin NAT).
  Future<void> selfTest() async {
    if (!_outside || _stopped) return;
    for (final (path, c) in _outsideTargets()) {
      final seen = await env.reachFingerprint(HostAddress(c.host, c.port)).timeout(env.selfTestTimeout * 2, onTimeout: () => null);
      if (_stopped) return;
      _tested[path] = seen == fingerprint
          ? ReachCheck(path, ReachOutcome.worked, ReachReason.selfTestPassed, address: c.encode())
          : ReachCheck(path, ReachOutcome.untested, ReachReason.hairpinInconclusive, address: c.encode());
    }
    _report = _buildReport();
    _changed();
  }

  /// Stops the mapper (the router mapping is removed, bounded by its stop timeout).
  Future<void> stop() async {
    if (_stopped) return;
    _stopped = true;
    await _mapSub?.cancel();
    await _mapper?.stop();
    await _changes.close();
  }

  // -------------------------------------------------------------------------------------------------------------

  InviteCandidate? get _mapped {
    final r = _mapper?.current;
    final a = r?.mapping?.externalAddress, p = r?.externalPort;
    if (r == null || !r.isMapped || a == null || p == null || classifyExternal(a) != ExternalClass.public) return null;
    if (_stunDisagrees) return null;
    return InviteCandidate(InviteCandidateKind.ext, a.address, p);
  }

  /// STUN saw another public IPv4 address than the one the router says it has: one more NAT sits outside it.
  bool get _stunDisagrees {
    final s = _stun.mapping, a = _mapper?.current.mapping?.externalAddress;
    return s != null && a != null && s.address.type == a.type && s.address.address != a.address;
  }

  /// STUN saw one of this device's own addresses: no NAT, the listening port is reachable as it is.
  InviteCandidate? get _stunDirect {
    final s = _stun.mapping;
    if (s == null || !_local.any((a) => a.address == s.address.address)) return null;
    return InviteCandidate(InviteCandidateKind.ext, s.address.address, port);
  }

  List<(ReachPath, InviteCandidate)> _outsideTargets() => [
        for (final (p, c) in [(ReachPath.routerMapping, _mapped), (ReachPath.stunAddress, _stunDirect)])
          if (c != null && _candidates.contains(c)) (p, c),
      ];

  Future<void> _refresh({bool announce = true}) async {
    if (_stopped) return;
    final all = await env.interfaces();
    _local = all;
    final kinds = settings.candidateKinds;
    final out = <InviteCandidate>[];
    void add(InviteCandidate c) {
      if (kinds.contains(c.kind) && !out.contains(c) && out.length < InviteLink.maxCandidates) out.add(c);
    }

    final bound = boundAddress == null ? null : InternetAddress.tryParse(boundAddress!);
    final lan = bound != null && !_any(bound)
        ? [bound]
        : [for (final a in all) if (a.type == InternetAddressType.IPv4 && isLanAddress(a, loopback: false)) a];
    for (final a in lan.take(4)) {
      add(InviteCandidate(InviteCandidateKind.lan, a.address, port));
    }
    if (_outside && (bound == null || _any(bound))) {
      for (final a in _globalV6(all).take(2)) {
        add(InviteCandidate(InviteCandidateKind.v6, a.address, port));
      }
      for (final a in all.where((a) => a.type == InternetAddressType.IPv4 && netAddressClass(a) == NetAddressClass.public).take(2)) {
        add(InviteCandidate(InviteCandidateKind.ext, a.address, port));
      }
      if (_mapped case final m?) add(m);
      if (_stunDirect case final s?) add(s);
      for (final r in settings.relays) {
        add(InviteCandidate(InviteCandidateKind.relay, r.host, r.port));
      }
    }
    if (out.isEmpty) out.add(InviteCandidate(InviteCandidateKind.lan, InternetAddress.loopbackIPv4.address, port));
    final changed = !_same(out, _candidates);
    _candidates = List.unmodifiable(out);
    // A tested path whose address went away is untested again.
    _tested.removeWhere((_, c) => !out.any((o) => o.encode() == c.address));
    _report = _buildReport();
    if (changed && announce) onCandidates?.call(_candidates);
    _changed();
  }

  static bool _any(InternetAddress a) => a.address == InternetAddress.anyIPv4.address || a.address == InternetAddress.anyIPv6.address;

  static Iterable<InternetAddress> _globalV6(List<InternetAddress> all) =>
      all.where((a) => a.type == InternetAddressType.IPv6 && netAddressClass(a) == NetAddressClass.public && !_documentation(a));

  // 2001:db8::/32 never routes (RFC 3849).
  static bool _documentation(InternetAddress a) {
    final b = a.rawAddress;
    return b[0] == 0x20 && b[1] == 0x01 && b[2] == 0x0d && b[3] == 0xb8;
  }

  static bool _same(List<InviteCandidate> a, List<InviteCandidate> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  ReachabilityReport _buildReport() {
    final kinds = settings.candidateKinds;
    String? addr(InviteCandidateKind k) => _candidates.where((c) => c.kind == k).firstOrNull?.encode();
    ReachCheck check(ReachPath p, ReachOutcome o, ReachReason r, {String? address}) => ReachCheck(p, o, r, address: address);

    final lan = !kinds.contains(InviteCandidateKind.lan)
        ? check(ReachPath.lan, ReachOutcome.untested, ReachReason.kindOff)
        : check(ReachPath.lan, ReachOutcome.untested, ReachReason.listening, address: addr(InviteCandidateKind.lan));
    if (!_outside) {
      return ReachabilityReport([
        lan,
        for (final p in [ReachPath.ipv6, ReachPath.routerMapping, ReachPath.stunAddress, ReachPath.relay])
          check(p, ReachOutcome.untested, ReachReason.lanOnly),
      ]);
    }

    final ReachCheck v6;
    if (!kinds.contains(InviteCandidateKind.v6)) {
      v6 = check(ReachPath.ipv6, ReachOutcome.untested, ReachReason.kindOff);
    } else if (_globalV6(_local).isEmpty) {
      v6 = check(ReachPath.ipv6, ReachOutcome.failed, ReachReason.noGlobalIpv6);
    } else {
      v6 = check(ReachPath.ipv6, ReachOutcome.untested, ReachReason.ipv6Firewall, address: addr(InviteCandidateKind.v6));
    }

    final mapping = _tested[ReachPath.routerMapping] ?? _mappingCheck();
    final stun = _tested[ReachPath.stunAddress] ?? _stunCheck();
    final relay = !kinds.contains(InviteCandidateKind.relay)
        ? check(ReachPath.relay, ReachOutcome.untested, ReachReason.kindOff)
        : settings.relays.isEmpty
            ? check(ReachPath.relay, ReachOutcome.untested, ReachReason.noRelay)
            : check(ReachPath.relay, ReachOutcome.untested, ReachReason.relaySet, address: addr(InviteCandidateKind.relay));
    return ReachabilityReport([lan, v6, mapping, stun, relay]);
  }

  ReachCheck _mappingCheck() {
    const p = ReachPath.routerMapping;
    if (!settings.candidateKinds.contains(InviteCandidateKind.ext)) return const ReachCheck(p, ReachOutcome.untested, ReachReason.kindOff);
    if (!settings.openRouterPort) return const ReachCheck(p, ReachOutcome.untested, ReachReason.mappingOff);
    final r = _mapper?.current;
    if (r == null || r.status == PortMapStatus.idle) return const ReachCheck(p, ReachOutcome.untested, ReachReason.mappingPending);
    final ext = r.externalAddress?.address ?? r.mapping?.externalAddress.address;
    ReachCheck failed(ReachReason why) => ReachCheck(p, ReachOutcome.failed, why, address: ext);
    // On mobile data there is no router of the user's to ask: say so rather than "no router found".
    if (!onLocalNetwork && (r.status == PortMapStatus.noGateway || r.status == PortMapStatus.unsupported || r.status == PortMapStatus.cgnat)) {
      return failed(ReachReason.mobileData);
    }
    return switch (r.status) {
      PortMapStatus.mapped => _stunDisagrees
          ? failed(ReachReason.doubleNat)
          : ReachCheck(p, ReachOutcome.untested, ReachReason.mapped, address: _mapped?.encode()),
      PortMapStatus.needsConfirmation => ReachCheck(p, ReachOutcome.untested, ReachReason.gatewayNeedsConfirmation, address: r.gateway?.address.address),
      PortMapStatus.noGateway => failed(ReachReason.noGateway),
      PortMapStatus.unsupported => failed(ReachReason.routerUnsupported),
      PortMapStatus.cgnat => failed(ReachReason.cgnat),
      PortMapStatus.doubleNat => failed(ReachReason.doubleNat),
      PortMapStatus.refused => failed(ReachReason.routerRefused),
      PortMapStatus.conflict => failed(ReachReason.portConflict),
      PortMapStatus.stopped => const ReachCheck(p, ReachOutcome.untested, ReachReason.mappingOff),
      PortMapStatus.noExternalAddress || PortMapStatus.failed || PortMapStatus.lost || PortMapStatus.idle => failed(ReachReason.noMapping),
    };
  }

  ReachCheck _stunCheck() {
    const p = ReachPath.stunAddress;
    final m = _stun.mapping;
    return switch (_stun.last) {
      StunOutcome.off => const ReachCheck(p, ReachOutcome.untested, ReachReason.stunOff),
      StunOutcome.needsConsent || null => const ReachCheck(p, ReachOutcome.untested, ReachReason.stunNotAllowed),
      StunOutcome.denied => const ReachCheck(p, ReachOutcome.untested, ReachReason.stunDenied),
      StunOutcome.failed => const ReachCheck(p, ReachOutcome.failed, ReachReason.stunFailed),
      StunOutcome.found => _stunDirect != null
          ? ReachCheck(p, ReachOutcome.untested, ReachReason.stunDirect, address: _stunDirect!.encode())
          : !onLocalNetwork
              ? ReachCheck(p, ReachOutcome.failed, ReachReason.mobileData, address: m?.address.address)
              : ReachCheck(p, ReachOutcome.untested, ReachReason.stunBehindNat, address: m?.address.address),
    };
  }

  void _changed() {
    if (!_changes.isClosed) _changes.add(null);
  }
}
