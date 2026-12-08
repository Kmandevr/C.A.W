// The settings for hosting and joining across networks (who may connect, the port, router port opening, which
// candidate kinds invites carry, STUN and its servers, being listed, forwarders and relays, connection limits,
// seamless path switching, the reachability self-test) and the saved servers of joins by address, each kept in
// its own app-private JSON file next to settings.json, written atomically. Read as untrusted: out-of-range values
// fall back to their defaults.
import 'dart:convert';
import 'dart:io';

import 'package:caw_collab/caw_collab.dart';

import '../atomic_file.dart';

/// Whether this device asks a public STUN server for its address.
enum StunMode {
  /// Ask the user the first time it is needed (owner, 2026-12-08); answering sets [on] or [off].
  ask,
  on,
  off;

  StunConsent get consent => switch (this) { ask => StunConsent.unknown, on => StunConsent.allowed, off => StunConsent.denied };
}

/// Every setting for sessions across networks. Immutable: change with [copyWith] and save with
/// [NetworkSettingsStore.save].
class CrossNetworkSettings {
  CrossNetworkSettings({
    this.admission = NetAdmission.lan,
    this.fixedPort = false,
    this.port = netDefaultPort,
    this.openRouterPort = true,
    Set<InviteCandidateKind>? candidateKinds,
    this.stun = StunMode.ask,
    List<StunServer>? stunServers,
    this.listed = false,
    List<String> forwarders = const [],
    List<HostAddress> relays = const [],
    this.maxConnections = 32,
    this.maxConnectionsPerAddress = 4,
    this.maxOffNetworkConnections = 24,
    this.maxUnjoinedOffNetwork = 8,
    this.newConnectionsPerSecond = 10,
    this.newConnectionBurst = 32,
    this.seamlessSwitching = true,
    this.selfTest = true,
    this.newKeyPerNetwork = false,
  })  : candidateKinds = Set.unmodifiable(candidateKinds ?? InviteCandidateKind.values.toSet()),
        stunServers = List.unmodifiable(stunServers ?? defaultStunServers),
        forwarders = List.unmodifiable(forwarders),
        relays = List.unmodifiable(relays);

  /// Who may connect to a session this device hosts. [NetAdmission.lan] (the default) never opens a router port;
  /// the other two make the host reachable from outside (owner, 2026-12-08: off-network joins need an invite or a
  /// password unless the owner opens the session).
  final NetAdmission admission;

  /// Listen on [port] (useful to join by address, and for a manual router rule) rather than any free port.
  final bool fixedPort;
  final int port;

  /// Ask the router to open the port (PCP, NAT-PMP, UPnP) under a non-LAN policy.
  final bool openRouterPort;

  /// Which kinds of candidates invites carry.
  final Set<InviteCandidateKind> candidateKinds;

  final StunMode stun;
  final List<StunServer> stunServers;

  /// Show the session's name and member count to off-network status queries (default off: unlisted). There is no
  /// C.A.W directory: being listed only changes what a host tells whoever asks it directly.
  final bool listed;

  /// IP addresses whose connections carry other people's (`NetSettings.forwarders`).
  final List<String> forwarders;

  /// Addresses of forwarders the owner runs that pass connections through to this host, put in invites as relay
  /// candidates.
  final List<HostAddress> relays;

  /// Connection limits (`NetSettings`).
  final int maxConnections, maxConnectionsPerAddress, maxOffNetworkConnections, maxUnjoinedOffNetwork, newConnectionBurst;
  final double newConnectionsPerSecond;

  /// Move a member to a clearly better path by itself, without a gap the user notices (owner, 2026-12-08: on by
  /// default).
  final bool seamlessSwitching;

  /// Try the outside address from this device once a mapping is made (`CrossNetworkHost.selfTest`).
  final bool selfTest;

  /// Host with a certificate of its own for each admission policy and network, rather than one for every session
  /// (default off). The one certificate's fingerprint is stable, so under an internet policy a scanner that saw it
  /// once can recognise this device wherever it hosts; a key per network hides that, at the cost of members
  /// trusting a new key whenever the host is on another network or policy (security review, 2026-12-08).
  final bool newKeyPerNetwork;

  /// The fewest characters a session password needs under a policy that takes devices from off the network, unless
  /// it is a passphrase of [minPassphraseWords] words (security review, 2026-12-08).
  static const minPasswordChars = 10, minPassphraseWords = 4;

  /// Why [password] is too weak for a session hosted under [admission] (this setting's when null), or null when it
  /// will do. Under the LAN policy any non-empty password will do.
  String? passwordProblem(String password, {NetAdmission? admission}) {
    if ((admission ?? this.admission) == NetAdmission.lan || password.isEmpty) return null;
    final words = password.trim().split(RegExp(r'\s+')).where((w) => w.length >= 2).length;
    if (password.runes.length >= minPasswordChars || words >= minPassphraseWords) return null;
    return 'A session open to other networks needs a password of at least $minPasswordChars characters, '
        'or a passphrase of $minPassphraseWords words.';
  }

  static const maxForwarders = 8, maxRelays = 4, maxStunServers = 8;

  /// The port a host listens on: [port] when fixed, else any free one.
  int get listenPort => fixedPort ? port : 0;

  /// [base] with these limits and forwarders.
  NetSettings toNetSettings([NetSettings base = const NetSettings()]) => NetSettings(
        handshakeTimeout: base.handshakeTimeout,
        idleTimeout: base.idleTimeout,
        pingInterval: base.pingInterval,
        knockTimeout: base.knockTimeout,
        admissionTimeout: base.admissionTimeout,
        helloTimeout: base.helloTimeout,
        maxConnections: maxConnections,
        maxConnectionsPerAddress: maxConnectionsPerAddress,
        maxUnjoined: base.maxUnjoined,
        maxUnjoinedPerAddress: base.maxUnjoinedPerAddress,
        maxOffNetworkConnections: maxOffNetworkConnections,
        maxUnjoinedOffNetwork: maxUnjoinedOffNetwork,
        offNetworkIPv6GroupBits: base.offNetworkIPv6GroupBits,
        offNetworkFirstByteTimeout: base.offNetworkFirstByteTimeout,
        // The user's forwarders and any the caller's base already lists: dropping either would let a forwarder's
        // peers count as this network's.
        forwarders: {...base.forwarders, ...forwarders}.toList(),
        maxKnocks: base.maxKnocks,
        maxKnocksPerInvite: base.maxKnocksPerInvite,
        maxKnocksPerAddress: base.maxKnocksPerAddress,
        maxQueuedMessages: base.maxQueuedMessages,
        maxJoinBytes: base.maxJoinBytes,
        maxHelloBytes: base.maxHelloBytes,
        maxQueuedBytesBeforeWelcome: base.maxQueuedBytesBeforeWelcome,
        maxHostInboundBytes: base.maxHostInboundBytes,
        maxClientInboundBytes: base.maxClientInboundBytes,
        newConnectionsPerSecond: newConnectionsPerSecond,
        newConnectionBurst: newConnectionBurst,
        newLanConnectionsPerSecond: base.newLanConnectionsPerSecond,
        newLanConnectionBurst: base.newLanConnectionBurst,
        attemptDelay: base.attemptDelay,
        connectTimeout: base.connectTimeout,
        statusAnswersPerSecond: base.statusAnswersPerSecond,
        statusAnswerBurst: base.statusAnswerBurst,
        statusAnswersPerGroupPerSecond: base.statusAnswersPerGroupPerSecond,
        statusAnswerGroupBurst: base.statusAnswerGroupBurst,
        offNetworkPasswordTriesPerMinute: base.offNetworkPasswordTriesPerMinute,
        passwordFailuresBeforeLockout: base.passwordFailuresBeforeLockout,
        passwordLockout: base.passwordLockout,
        maxPasswordLockout: base.maxPasswordLockout,
      );

  CrossNetworkSettings copyWith({
    NetAdmission? admission,
    bool? fixedPort,
    int? port,
    bool? openRouterPort,
    Set<InviteCandidateKind>? candidateKinds,
    StunMode? stun,
    List<StunServer>? stunServers,
    bool? listed,
    List<String>? forwarders,
    List<HostAddress>? relays,
    int? maxConnections,
    int? maxConnectionsPerAddress,
    int? maxOffNetworkConnections,
    int? maxUnjoinedOffNetwork,
    double? newConnectionsPerSecond,
    int? newConnectionBurst,
    bool? seamlessSwitching,
    bool? selfTest,
    bool? newKeyPerNetwork,
  }) =>
      CrossNetworkSettings(
        admission: admission ?? this.admission,
        fixedPort: fixedPort ?? this.fixedPort,
        port: port ?? this.port,
        openRouterPort: openRouterPort ?? this.openRouterPort,
        candidateKinds: candidateKinds ?? this.candidateKinds,
        stun: stun ?? this.stun,
        stunServers: stunServers ?? this.stunServers,
        listed: listed ?? this.listed,
        forwarders: forwarders ?? this.forwarders,
        relays: relays ?? this.relays,
        maxConnections: maxConnections ?? this.maxConnections,
        maxConnectionsPerAddress: maxConnectionsPerAddress ?? this.maxConnectionsPerAddress,
        maxOffNetworkConnections: maxOffNetworkConnections ?? this.maxOffNetworkConnections,
        maxUnjoinedOffNetwork: maxUnjoinedOffNetwork ?? this.maxUnjoinedOffNetwork,
        newConnectionsPerSecond: newConnectionsPerSecond ?? this.newConnectionsPerSecond,
        newConnectionBurst: newConnectionBurst ?? this.newConnectionBurst,
        seamlessSwitching: seamlessSwitching ?? this.seamlessSwitching,
        selfTest: selfTest ?? this.selfTest,
        newKeyPerNetwork: newKeyPerNetwork ?? this.newKeyPerNetwork,
      );

  Map<String, Object?> toJson() => {
        'v': 1,
        'admission': admission.name,
        'fixed_port': fixedPort,
        'port': port,
        'open_router_port': openRouterPort,
        'candidate_kinds': [for (final k in InviteCandidateKind.values) if (candidateKinds.contains(k)) k.name],
        'stun': stun.name,
        'stun_servers': [for (final s in stunServers) s.encode()],
        'listed': listed,
        'forwarders': forwarders,
        'relays': [for (final r in relays) r.key],
        'max_connections': maxConnections,
        'max_per_address': maxConnectionsPerAddress,
        'max_off_network': maxOffNetworkConnections,
        'max_unjoined_off_network': maxUnjoinedOffNetwork,
        'new_per_second': newConnectionsPerSecond,
        'new_burst': newConnectionBurst,
        'seamless_switching': seamlessSwitching,
        'self_test': selfTest,
        'key_per_network': newKeyPerNetwork,
      };

  /// From untrusted [j]: anything missing, malformed or out of range takes its default.
  static CrossNetworkSettings fromJson(Object? j) {
    final d = CrossNetworkSettings();
    if (j is! Map || j['v'] != 1) return d;
    T pick<T>(String key, T fallback, bool Function(T v) ok) {
      final v = j[key];
      return v is T && ok(v) ? v : fallback;
    }

    int count(String key, int fallback, int lo, int hi) => pick<num>(key, fallback, (v) => v == v.toInt() && v >= lo && v <= hi).toInt();
    List<Object?> list(String key, int most) => j[key] is List ? (j[key] as List).take(most).toList() : const [];
    final kinds = j['candidate_kinds'] is List
        ? {for (final k in list('candidate_kinds', 8)) ?InviteCandidateKind.values.where((v) => v.name == k).firstOrNull}
        : null;
    final servers = j['stun_servers'] is List
        ? [for (final s in list('stun_servers', maxStunServers)) if (s is String) ?StunServer.tryParse(s)]
        : null;
    return CrossNetworkSettings(
      admission: NetAdmission.values.where((a) => a.name == j['admission']).firstOrNull ?? d.admission,
      fixedPort: pick<bool>('fixed_port', d.fixedPort, (_) => true),
      port: count('port', d.port, 1, 65535),
      openRouterPort: pick<bool>('open_router_port', d.openRouterPort, (_) => true),
      candidateKinds: kinds ?? d.candidateKinds,
      stun: StunMode.values.where((m) => m.name == j['stun']).firstOrNull ?? d.stun,
      stunServers: servers ?? d.stunServers,
      listed: pick<bool>('listed', d.listed, (_) => true),
      forwarders: [
        for (final f in list('forwarders', maxForwarders))
          if (f is String && InternetAddress.tryParse(f) != null) f,
      ],
      relays: [
        for (final r in list('relays', maxRelays))
          if (r is String) ?_tryAddress(r),
      ],
      maxConnections: count('max_connections', d.maxConnections, 1, 256),
      maxConnectionsPerAddress: count('max_per_address', d.maxConnectionsPerAddress, 1, 64),
      maxOffNetworkConnections: count('max_off_network', d.maxOffNetworkConnections, 0, 256),
      maxUnjoinedOffNetwork: count('max_unjoined_off_network', d.maxUnjoinedOffNetwork, 0, 64),
      newConnectionsPerSecond: pick<num>('new_per_second', d.newConnectionsPerSecond, (v) => v > 0 && v <= 1000).toDouble(),
      newConnectionBurst: count('new_burst', d.newConnectionBurst, 1, 1000),
      seamlessSwitching: pick<bool>('seamless_switching', d.seamlessSwitching, (_) => true),
      selfTest: pick<bool>('self_test', d.selfTest, (_) => true),
      newKeyPerNetwork: pick<bool>('key_per_network', d.newKeyPerNetwork, (_) => true),
    );
  }

  static HostAddress? _tryAddress(String s) {
    try {
      return HostAddress.parse(s);
    } on AddressJoinError {
      return null;
    }
  }
}

/// Keeps [CrossNetworkSettings] in `collab-network.json` and the saved servers ([KnownHosts]) in
/// `collab-servers.json`, in the app settings' folder; with no folder nothing is kept (tests).
class NetworkSettingsStore {
  NetworkSettingsStore(this.dir);

  final Directory? dir;
  static const settingsFile = 'collab-network.json', serversFile = 'collab-servers.json';
  static const _maxBytes = 64 * 1024;

  File? _file(String name) => dir == null ? null : File('${dir!.path}${Platform.pathSeparator}$name');

  Future<Object?> _read(String name) async {
    final f = _file(name);
    try {
      if (f == null || !await f.exists() || await f.length() > _maxBytes) return null;
      return jsonDecode(await f.readAsString());
    } on FormatException {
      return null;
    } on FileSystemException {
      return null;
    }
  }

  Future<void> _write(String name, Object? json) async {
    final f = _file(name);
    if (f == null) return;
    await writeFileAtomically(f, const JsonEncoder.withIndent('  ').convert(json));
  }

  Future<CrossNetworkSettings> load() async => CrossNetworkSettings.fromJson(await _read(settingsFile));
  Future<void> save(CrossNetworkSettings s) => _write(settingsFile, s.toJson());
  Future<KnownHosts> loadServers() async => KnownHosts.fromJson(await _read(serversFile));
  Future<void> saveServers(KnownHosts k) => _write(serversFile, k.toJson());
}
