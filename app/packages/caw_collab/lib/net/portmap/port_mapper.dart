// Opens one port on the router: finds the default gateway, tries PCP, then NAT-PMP, then UPnP IGD (IPv6: PCP only,
// which opens a firewall pinhole), names the outcome (mapped, no gateway, no gateway support, carrier-grade NAT,
// double NAT, refused, conflict, a guessed gateway awaiting the user's confirmation), renews the mapping before it
// expires, removes it on stop, and records every mapping so the next start deletes what a killed run left behind.
// Never throws.
//
// Wiring rule (security review, 2026-12-08): run a PortMapper only for a session whose admission policy is not
// `lan`. A LAN-only session must never open a port on the router; making the host reachable from the internet is
// only for sessions whose admission already expects strangers' devices to knock.
import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'address.dart';
import 'gateway.dart';
import 'mapping_store.dart';
import 'nat_pmp.dart';
import 'pcp.dart';
import 'upnp.dart';
import 'xml.dart';

/// What a [PortMapper] reports.
enum PortMapStatus {
  /// Not started.
  idle,

  /// A mapping to a public address is in place.
  mapped,

  /// No default gateway could be found (no network, or no route to read and no subnet to guess from).
  noGateway,

  /// The only gateway is a guess (the subnet's first host, no routing table to read): nothing is sent to it until
  /// the user confirms it through [PortMapper.confirmGateway]. [PortMapResult.gateway] is the guess.
  needsConfirmation,

  /// The gateway answered none of the methods: it has PCP, NAT-PMP and UPnP switched off or lacks them.
  unsupported,

  /// The router's external address is in 100.64.0.0/10: the ISP's carrier-grade NAT sits beyond it, so a mapping
  /// on the router does not make this device reachable from the internet.
  cgnat,

  /// The router's external address is private: another router sits beyond it (double NAT).
  doubleNat,

  /// The gateway has no external address yet.
  noExternalAddress,

  /// The gateway answered and said no (switched off for this device, not authorised, out of mappings), or offers
  /// only permanent mappings, which this package refuses ([PortMapResult.detail] says which).
  refused,

  /// The external port is taken by another mapping and no other could be had.
  conflict,

  /// Something else went wrong (malformed answers, local socket errors).
  failed,

  /// A mapping that was in place expired without renewal; the mapper is trying again.
  lost,

  /// [PortMapper.stop] ran.
  stopped,
}

/// One report: the [status], the [mapping] when [status] is [PortMapStatus.mapped], the external address a gateway
/// reported (also for [PortMapStatus.cgnat] and [PortMapStatus.doubleNat]), and each method's outcome.
class PortMapResult {
  const PortMapResult(this.status,
      {this.mapping, this.externalAddress, this.gateway, this.detail = '', this.attempts = const []});

  final PortMapStatus status;
  final Mapping? mapping;
  final InternetAddress? externalAddress;
  final Gateway? gateway;

  /// A short English explanation.
  final String detail;
  final List<(MapMethod, MapAttempt)> attempts;

  bool get isMapped => status == PortMapStatus.mapped;
  MapMethod? get method => mapping?.method;
  int? get externalPort => mapping?.externalPort;
  Duration? get lifetime => mapping?.lifetime;

  @override
  String toString() => 'PortMapResult(${status.name}${mapping != null ? ' $mapping' : ''}'
      '${detail.isNotEmpty ? ': $detail' : ''})';
}

/// A [PortMapper]'s timing and endpoints. The defaults suit a real network; tests shorten them and point the
/// ports at fake routers.
class PortMapperSettings {
  const PortMapperSettings({
    this.methods = const [MapMethod.pcp, MapMethod.natPmp, MapMethod.upnp],
    this.lifetime = const Duration(hours: 2),
    this.udpTimeout = const Duration(seconds: 2),
    this.upnpSearchTime = const Duration(milliseconds: 1500),
    this.httpTimeout = const Duration(seconds: 3),
    this.serverPort = natPmpPort,
    this.ssdpAddress,
    this.ssdpPort = 1900,
    this.description = 'C.A.W session',
    this.minRenewGap = const Duration(seconds: 4),
    this.retryAfterLoss = const Duration(minutes: 1),
    this.stopTimeout = const Duration(seconds: 2),
    this.cleanupTimeout = const Duration(seconds: 5),
    this.maxCleanups = 8,
    this.maxGateways = 2,
    this.descriptionLimits = const XmlLimits(),
  });

  /// The methods tried, in order.
  final List<MapMethod> methods;

  /// The lifetime asked for. Two hours is RFC 6886 section 3.3's recommended NAT-PMP lifetime; gateways may grant
  /// less.
  final Duration lifetime;

  /// How long PCP and NAT-PMP each wait for an answer.
  final Duration udpTimeout;
  final Duration upnpSearchTime;
  final Duration httpTimeout;

  /// The PCP and NAT-PMP server port on the gateway.
  final int serverPort;

  /// Where SSDP searches go; null is the multicast group 239.255.255.250.
  final InternetAddress? ssdpAddress;
  final int ssdpPort;

  /// The UPnP mapping's description, visible in the router's admin page.
  final String description;

  /// Renewal retries are never closer together than this (RFC 6887 section 11.2.1 says four seconds).
  final Duration minRenewGap;

  /// After a mapping is lost, how long until the mapper tries again from the start.
  final Duration retryAfterLoss;

  /// The most [PortMapper.stop] waits for the gateway to confirm the removal.
  final Duration stopTimeout;

  /// The most a start spends deleting one leftover mapping from an earlier run, and how many it tries per start.
  final Duration cleanupTimeout;
  final int maxCleanups;

  /// How many gateway candidates a start tries.
  final int maxGateways;
  final XmlLimits descriptionLimits;
}

/// Keeps one port mapped on the router for [internalPort]. [start] returns the first outcome; [changes] reports
/// every later one (renewed to a new address or port, lost, re-established); [stop] removes the mapping.
///
/// Every mapping made is written to the [MappingStore] and dropped from it once the gateway confirms its removal;
/// [start] first deletes any unexpired leftover in the store (made by a run that ended without [stop]) on the
/// gateways it finds now. Run it only for a session whose admission policy is not `lan` (see the file comment).
class PortMapper {
  PortMapper({
    required this.internalPort,
    this.protocol = MapProtocol.tcp,
    this.family = InternetAddressType.IPv4,
    int? externalPort,
    this.settings = const PortMapperSettings(),
    GatewayFinder? gateways,
    MappingStore? store,
    Random? random,
  })  : preferredExternalPort = externalPort ?? internalPort,
        _gateways = gateways ?? const SystemGatewayFinder(),
        store = store ?? MemoryMappingStore(),
        _random = random ?? Random.secure() {
    _nonce = Uint8List.fromList(List.generate(12, (_) => _random.nextInt(256)));
    _owner = List.generate(16, (_) => _random.nextInt(16).toRadixString(16)).join();
    _liveOwners.add(_owner);
  }

  final int internalPort;
  final MapProtocol protocol;

  /// IPv4 (a NAT mapping) or IPv6 (a PCP firewall pinhole for this device's global address).
  final InternetAddressType family;

  /// The external port asked for; the gateway may grant another.
  final int preferredExternalPort;
  final PortMapperSettings settings;

  /// Where mappings are recorded. The app passes a [FileMappingStore] in its support folder; the in-memory default
  /// can't clean up after a killed run.
  final MappingStore store;
  final GatewayFinder _gateways;
  final Random _random;
  late final Uint8List _nonce;
  late final String _owner;

  /// Owners of the PortMappers alive in this process, whose records a start must not treat as leftovers.
  static final _liveOwners = <String>{};

  /// One store read-modify-write at a time in this process.
  static Future<void> _storeLock = Future.value();

  final _changes = StreamController<PortMapResult>.broadcast();
  var _current = const PortMapResult(PortMapStatus.idle);
  final _confirmed = <InternetAddress>[];
  Mapping? _mapping;
  Gateway? _gateway;
  UpnpService? _upnp;
  Timer? _timer;
  var _stopped = false;
  Future<void> _queue = Future.value();

  /// The latest outcome.
  PortMapResult get current => _current;

  /// Every outcome after [start]'s, as it happens. Closes on [stop].
  Stream<PortMapResult> get changes => _changes.stream;

  /// Deletes leftovers of earlier runs, then maps the port, trying each method in turn. Returns the outcome; never
  /// throws. A guessed gateway gives [PortMapStatus.needsConfirmation] and nothing is sent to it. A failed start is
  /// retried after [PortMapperSettings.retryAfterLoss] only once a mapping had been made; call [start] again to
  /// retry by hand.
  Future<PortMapResult> start() => _serial(() async {
        if (_stopped || _mapping != null) return _current;
        final r = await _establish(cleanup: true);
        _publish(r, emit: false);
        return r;
      });

  /// Confirms a guessed [gateway] (the user agreed that it is their router) and maps through it. Never throws.
  Future<PortMapResult> confirmGateway(Gateway gateway) => _serial(() async {
        if (_stopped || _mapping != null) return _current;
        if (!_confirmed.any((a) => sameAddress(a, gateway.address))) _confirmed.add(gateway.address);
        final r = await _establish(cleanup: false);
        _publish(r, emit: true);
        return r;
      });

  /// Removes the mapping (bounded by [PortMapperSettings.stopTimeout]) and stops renewing. A removal the gateway
  /// didn't confirm stays in the store, for the next start to retry. Never throws.
  Future<void> stop() async {
    _stopped = true;
    _timer?.cancel();
    await _serial(() async {
      await _release();
      _publish(PortMapResult(PortMapStatus.stopped, gateway: _gateway), emit: true);
      return _current;
    });
    _liveOwners.remove(_owner);
    await _changes.close();
  }

  Future<PortMapResult> _serial(Future<PortMapResult> Function() op) {
    final done = Completer<PortMapResult>();
    _queue = _queue.then((_) async {
      try {
        done.complete(await op());
      } catch (e) {
        done.complete(PortMapResult(PortMapStatus.failed, detail: 'unexpected: $e'));
      }
    });
    return done.future;
  }

  void _publish(PortMapResult r, {required bool emit}) {
    _current = r;
    if (emit && !_changes.isClosed) _changes.add(r);
  }

  Future<PortMapResult> _establish({required bool cleanup}) async {
    final found = await _gateways.find(family);
    if (cleanup) await _cleanLeftovers(found);
    final gateways = found.take(settings.maxGateways).toList();
    if (gateways.isEmpty) {
      return const PortMapResult(PortMapStatus.noGateway, detail: 'no default gateway found');
    }
    PortMapResult? best;
    for (final gw in gateways) {
      if (gw.guessed && !_confirmed.any((a) => sameAddress(a, gw.address))) {
        return PortMapResult(PortMapStatus.needsConfirmation,
            gateway: gw, detail: 'the router\'s address ${gw.address.address} is a guess; confirm it to open the port');
      }
      final r = await _establishVia(gw);
      if (_stopped) return r;
      if (r.status != PortMapStatus.unsupported) return r;
      best ??= r;
    }
    return best!;
  }

  Future<PortMapResult> _establishVia(Gateway gw) async {
    final attempts = <(MapMethod, MapAttempt)>[];
    for (final method in settings.methods) {
      if (_stopped) break;
      if (family == InternetAddressType.IPv6 && method != MapMethod.pcp) continue;
      final o = await _try(method, gw);
      attempts.add((method, o.attempt));
      final external = o.attempt.mapping?.externalAddress ?? o.external;
      final cls = external == null ? null : classifyExternal(external);
      if (cls != null && cls != ExternalClass.public) {
        if (o.attempt.ok) await _remove(o.attempt.mapping!, gw, settings.stopTimeout);
        return PortMapResult(_statusOf(cls),
            externalAddress: external, gateway: gw, detail: _detailOf(cls, external!), attempts: attempts);
      }
      if (o.attempt.ok) {
        _mapping = o.attempt.mapping;
        _gateway = gw;
        await _record(_mapping!, gw);
        _scheduleRenewal(_mapping!);
        return PortMapResult(PortMapStatus.mapped,
            mapping: _mapping,
            externalAddress: _mapping!.externalAddress,
            gateway: gw,
            detail: 'mapped by ${method.name}',
            attempts: attempts);
      }
    }
    return _failureResult(gw, attempts);
  }

  static PortMapStatus _statusOf(ExternalClass c) => switch (c) {
        ExternalClass.cgnat => PortMapStatus.cgnat,
        ExternalClass.private => PortMapStatus.doubleNat,
        ExternalClass.unspecified => PortMapStatus.noExternalAddress,
        ExternalClass.public => PortMapStatus.mapped,
      };

  static String _detailOf(ExternalClass c, InternetAddress a) => switch (c) {
        ExternalClass.cgnat => 'the router\'s external address ${a.address} is carrier-grade NAT (100.64.0.0/10)',
        ExternalClass.private => 'the router\'s external address ${a.address} is private: another NAT sits beyond it',
        ExternalClass.unspecified => 'the router has no external address',
        ExternalClass.public => '',
      };

  PortMapResult _failureResult(Gateway gw, List<(MapMethod, MapAttempt)> attempts) {
    const order = [
      (MapFailureKind.conflict, PortMapStatus.conflict),
      (MapFailureKind.permanentOnly, PortMapStatus.refused),
      (MapFailureKind.refused, PortMapStatus.refused),
      (MapFailureKind.noResources, PortMapStatus.refused),
      (MapFailureKind.noExternalAddress, PortMapStatus.noExternalAddress),
      (MapFailureKind.malformed, PortMapStatus.failed),
      (MapFailureKind.network, PortMapStatus.failed),
    ];
    for (final (kind, status) in order) {
      for (final (_, a) in attempts) {
        if (a.failure == kind) return PortMapResult(status, gateway: gw, detail: a.detail, attempts: attempts);
      }
    }
    return PortMapResult(PortMapStatus.unsupported,
        gateway: gw, detail: 'the gateway answered none of PCP, NAT-PMP and UPnP', attempts: attempts);
  }

  /// One method's attempt; [external] is an address learnt before mapping (NAT-PMP, UPnP), so a CGNAT or private
  /// one stops before a mapping is made.
  Future<({MapAttempt attempt, InternetAddress? external})> _try(MapMethod method, Gateway gw,
      {Mapping? renewing}) async {
    switch (method) {
      case MapMethod.pcp:
        final a = await _pcp(gw, _nonce).map(
          protocol: protocol,
          internalPort: internalPort,
          externalPort: renewing?.externalPort ?? preferredExternalPort,
          externalAddress: renewing?.externalAddress,
          lifetime: settings.lifetime,
        );
        return (attempt: a, external: null);
      case MapMethod.natPmp:
        final c = _natPmp(gw);
        final ext = await c.externalAddress();
        if (ext.failure != null) return (attempt: ext.failure!, external: null);
        if (classifyExternal(ext.address!) != ExternalClass.public) {
          return (attempt: const MapAttempt.fail(MapFailureKind.refused, 'not mapped'), external: ext.address);
        }
        final a = await c.map(
          protocol: protocol,
          internalPort: internalPort,
          externalPort: renewing?.externalPort ?? preferredExternalPort,
          lifetime: settings.lifetime,
          externalAddress: ext.address!,
        );
        return (attempt: a, external: null);
      case MapMethod.upnp:
        final client = _upnpClient(gw);
        var service = renewing != null ? _upnp : null;
        if (service == null) {
          final d = await client.discover();
          if (d.failure != null) return (attempt: d.failure!, external: null);
          service = d.service!;
        }
        final ext = await client.externalAddress(service);
        if (ext.failure != null) return (attempt: ext.failure!, external: null);
        if (classifyExternal(ext.address!) != ExternalClass.public) {
          return (attempt: const MapAttempt.fail(MapFailureKind.refused, 'not mapped'), external: ext.address);
        }
        final a = await client.add(
          service,
          protocol: protocol,
          internalClient: gw.local,
          internalPort: internalPort,
          externalPort: renewing?.externalPort ?? preferredExternalPort,
          lease: settings.lifetime,
          description: settings.description,
          externalAddress: ext.address!,
          attempts: renewing != null ? 1 : 3,
          random: _random,
        );
        if (a.ok) _upnp = service;
        return (attempt: a, external: null);
    }
  }

  PcpClient _pcp(Gateway gw, Uint8List nonce) => PcpClient(
      gateway: gw.address, local: gw.local, nonce: nonce, port: settings.serverPort, timeout: settings.udpTimeout);

  NatPmpClient _natPmp(Gateway gw) =>
      NatPmpClient(gateway: gw.address, local: gw.local, port: settings.serverPort, timeout: settings.udpTimeout);

  UpnpClient _upnpClient(Gateway gw) => UpnpClient(
        gateway: gw,
        ssdpAddress: settings.ssdpAddress,
        ssdpPort: settings.ssdpPort,
        searchTime: settings.upnpSearchTime,
        httpTimeout: settings.httpTimeout,
        descriptionLimits: settings.descriptionLimits,
      );

  /// Renews at a random point from 1/2 to 5/8 of the lifetime: RFC 6887 section 11.2.1's recommendation for PCP,
  /// which also meets RFC 6886 section 3.3's "begin halfway" for NAT-PMP; UPnP leases follow the same rule.
  void _scheduleRenewal(Mapping m) {
    final ms = m.lifetime.inMilliseconds;
    final at = m.grantedAt.add(Duration(milliseconds: ms ~/ 2 + _random.nextInt(ms ~/ 8 + 1)));
    _schedule(at.difference(DateTime.now()), _renew);
  }

  void _schedule(Duration after, Future<PortMapResult> Function() op) {
    _timer?.cancel();
    if (_stopped) return;
    _timer = Timer(after.isNegative ? Duration.zero : after, () => _serial(op));
  }

  Future<PortMapResult> _renew() async {
    final m = _mapping, gw = _gateway;
    if (_stopped || m == null || gw == null) return _current;
    final o = await _try(m.method, gw, renewing: m);
    if (_stopped) {
      if (o.attempt.ok) await _remove(o.attempt.mapping!, gw, settings.stopTimeout);
      return _current;
    }
    final external = o.attempt.mapping?.externalAddress ?? o.external;
    final cls = external == null ? null : classifyExternal(external);
    if (cls != null && cls != ExternalClass.public) {
      if (o.attempt.ok) await _remove(o.attempt.mapping!, gw, settings.stopTimeout);
      _mapping = null;
      final r = PortMapResult(_statusOf(cls),
          externalAddress: external, gateway: gw, detail: _detailOf(cls, external!), attempts: [(m.method, o.attempt)]);
      _publish(r, emit: true);
      _schedule(settings.retryAfterLoss, _recover);
      return r;
    }
    if (o.attempt.ok) {
      final n = o.attempt.mapping!;
      _mapping = n;
      await _record(n, gw);
      _scheduleRenewal(n);
      final changed = n.externalPort != m.externalPort || !sameAddress(n.externalAddress, m.externalAddress);
      final r = PortMapResult(PortMapStatus.mapped,
          mapping: n, externalAddress: n.externalAddress, gateway: gw, detail: 'renewed', attempts: [(m.method, o.attempt)]);
      _publish(r, emit: changed);
      return r;
    }
    // Failed: try again halfway to expiry, no sooner than minRenewGap; past expiry the mapping is lost.
    final left = m.expiresAt.difference(DateTime.now());
    final next = left ~/ 2 < settings.minRenewGap ? settings.minRenewGap : left ~/ 2;
    if (next < left) {
      _schedule(next, _renew);
      return _current;
    }
    _schedule(left, () async {
      if (_stopped || _mapping != m) return _current;
      _mapping = null;
      final r = PortMapResult(PortMapStatus.lost,
          gateway: gw, detail: 'the mapping expired: ${o.attempt.detail}', attempts: [(m.method, o.attempt)]);
      _publish(r, emit: true);
      _schedule(settings.retryAfterLoss, _recover);
      return r;
    });
    return _current;
  }

  Future<PortMapResult> _recover() async {
    if (_stopped || _mapping != null) return _current;
    final r = await _establish(cleanup: false);
    if (_stopped) return r;
    _publish(r, emit: true);
    // A guess waits for the user's confirmation rather than for the timer.
    if (!r.isMapped && r.status != PortMapStatus.needsConfirmation) _schedule(settings.retryAfterLoss, _recover);
    return r;
  }

  Future<void> _release() async {
    final m = _mapping, gw = _gateway;
    _mapping = null;
    if (m != null && gw != null && await _remove(m, gw, settings.stopTimeout)) await _unrecord();
  }

  /// Deletes [m] on the gateway within [limit]. Returns whether the gateway confirmed it. Never throws.
  Future<bool> _remove(Mapping m, Gateway gw, Duration limit) => _delete(
      method: m.method,
      proto: m.protocol,
      internalPort: m.internalPort,
      externalPort: m.externalPort,
      gw: gw,
      nonce: _nonce,
      service: _upnp,
      limit: limit);

  Future<bool> _delete({
    required MapMethod method,
    required MapProtocol proto,
    required int internalPort,
    required int externalPort,
    required Gateway gw,
    required Uint8List nonce,
    required UpnpService? service,
    required Duration limit,
  }) async {
    try {
      final f = switch (method) {
        MapMethod.pcp => _pcp(gw, nonce)
            .map(protocol: proto, internalPort: internalPort, lifetime: Duration.zero)
            .then((a) => a.ok),
        MapMethod.natPmp => _natPmp(gw)
            .map(
                protocol: proto,
                internalPort: internalPort,
                externalPort: 0,
                lifetime: Duration.zero,
                externalAddress: InternetAddress('0.0.0.0'))
            .then((a) => a.ok),
        MapMethod.upnp => () async {
            final client = _upnpClient(gw);
            var s = service;
            if (s == null) {
              final d = await client.discover();
              s = d.service;
              if (s == null) return false;
            }
            return client.delete(s, protocol: proto, externalPort: externalPort);
          }(),
      };
      return await f.timeout(limit, onTimeout: () => false);
    } catch (_) {
      return false;
    }
  }

  Future<T> _locked<T>(Future<T> Function() op) {
    final done = Completer<T>();
    _storeLock = _storeLock.then((_) async {
      try {
        done.complete(await op());
      } catch (e, s) {
        done.completeError(e, s);
      }
    });
    return done.future;
  }

  /// Writes [m] as this mapper's one record.
  Future<void> _record(Mapping m, Gateway gw) => _locked(() async {
        final recs = (await store.read()).where((r) => r.owner != _owner).toList()
          ..add(MappingRecord(
            owner: _owner,
            method: m.method,
            protocol: protocol,
            gateway: gw.address,
            internalAddress: gw.local,
            internalPort: m.internalPort,
            externalPort: m.externalPort,
            expiresAt: m.expiresAt,
            nonce: m.method == MapMethod.pcp ? _nonce : null,
          ));
        await store.write(recs);
      });

  Future<void> _unrecord() => _locked(() async {
        await store.write((await store.read()).where((r) => r.owner != _owner).toList());
      });

  /// Deletes unexpired records of mappers no longer alive, on the gateways found now. PCP and NAT-PMP delete only
  /// from the address that made the mapping, so a record whose device address has changed waits (it expires within
  /// its lifetime); a record for another network's gateway waits too. Expired records are dropped: the router has
  /// dropped those mappings itself.
  Future<void> _cleanLeftovers(List<Gateway> gateways) => _locked(() async {
        final now = DateTime.now();
        final keep = <MappingRecord>[];
        var tries = 0;
        for (final r in await store.read()) {
          if (!r.expiresAt.isAfter(now)) continue;
          if (_liveOwners.contains(r.owner)) {
            keep.add(r);
            continue;
          }
          final gw = gateways
              .where((g) => sameAddress(g.address, r.gateway) && g.local.type == r.internalAddress.type)
              .firstOrNull;
          final canDelete = gw != null &&
              tries < settings.maxCleanups &&
              (r.method == MapMethod.upnp || sameAddress(gw.local, r.internalAddress));
          if (!canDelete) {
            keep.add(r);
            continue;
          }
          tries++;
          final ok = await _delete(
            method: r.method,
            proto: r.protocol,
            internalPort: r.internalPort,
            externalPort: r.externalPort,
            gw: gw,
            nonce: r.nonce ?? _nonce,
            service: null,
            limit: settings.cleanupTimeout,
          );
          if (!ok) keep.add(r);
        }
        await store.write(keep);
      });
}
