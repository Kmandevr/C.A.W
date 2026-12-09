// The real CollabLink: hosting through the in-app host (hosting.dart) with this device's own client joined to it as
// the owner (its access changes and lock breaks go through that client), joining someone's invite over the pinned
// TLS transport (a join can be cancelled while it connects or knocks), presence both ways, the session's sounds on
// this device (assets.dart: fetched on demand, uploaded when they are this device's own; deleted on leaving without
// a copy grant, moved to the kept folder with one, and swept at start when a crash left them) and LAN discovery
// (nsd.dart). Invites carry the host's candidates (cross_network.dart) and are refreshed when they change; a member
// can join by address after the host's status answer and a trust-on-first-use check of its key (saved servers in
// network_settings.dart), and while joined moves to a clearly better path by itself (make before break,
// path_switch.dart in caw_collab). A dropped member connection is made again with backoff under the same device key; the link goes idle
// by itself when the host ends the session or removes this member, or the host stays out of reach, and
// CollabSession (session.dart) sees that and drops a session-only copy. As a SongLink it gives the song bridge
// (song_bridge.dart) the session's client.
import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';

import 'package:caw_collab/caw_collab.dart';
import 'package:caw_collab/net/path_switch.dart' as caw_net show localNetworks;
import 'package:caw_collab/server.dart' show AdminClient, AdminError, AdminErrors, PairLink;
import 'package:caw_services/sha256.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;

import '../../platform/nsd.dart';
import '../project.dart' show ProjectDoc;
import 'assets.dart';
import 'hosting.dart';
import 'identity.dart';
import 'link.dart';
import 'network_settings.dart';
import 'reachability.dart';
import 'rights.dart';

/// Where a member connects: the host's candidates (updated when it announces new ones), its session and the pinned
/// certificate fingerprint.
class _Target {
  _Target(this.candidates, this.sessionId, this.fingerprint) : ports = {for (final c in candidates) c.port};
  List<InviteCandidate> candidates;
  final String sessionId, fingerprint;

  /// The ports the invite or the typed address named: announced candidates may use only these.
  final Set<int> ports;
}

/// The waits between tries to reach the host again after a dropped connection; null once they are used up.
class ReconnectBackoff {
  ReconnectBackoff([this.delays = defaultDelays]);

  /// About two minutes in all, then the session ends on this device.
  static const defaultDelays = [
    Duration(seconds: 1), Duration(seconds: 2), Duration(seconds: 4), Duration(seconds: 8), Duration(seconds: 15),
    Duration(seconds: 15), Duration(seconds: 15), Duration(seconds: 15), Duration(seconds: 15), Duration(seconds: 15),
  ];

  final List<Duration> delays;
  int _tries = 0;

  int get tries => _tries;

  /// The wait before the next try, or null when there is none.
  Duration? next() => _tries < delays.length ? delays[_tries++] : null;

  /// Whether a host's answer [reason] ends the session rather than asking for another try: removed, ended, gone,
  /// not this member's, or a wrong password (trying it again can't help).
  static bool ends(String? reason) => const {
        Refused.removed, Refused.sessionEnded, Refused.noSession, Refused.unauthorized, Refused.replaced, NetJoinError.pinMismatch,
        NetJoinError.wrongSession, Refused.wrongPassword,
      }.contains(reason);

  /// The line shown when [reason] ended the session ([ends]).
  static String endedBecause(String? reason) =>
      reason == Refused.wrongPassword ? 'The password is wrong.' : 'The session ended, or the host removed you.';
}

class LiveCollabLink implements CollabLink, SongLink, AgentLink, NetworkLink, ChatLink, PlayLink {
  LiveCollabLink({
    required this.hosting,
    required this.discovery,
    required this.identity,
    required this.cacheRoot,
    Directory? keptRoot,
    required this.appVersion,
    this.net = const NetSettings(),
    this.passwordIterations = PasswordHash.defaultIterations,
    this.reconnectDelays = ReconnectBackoff.defaultDelays,
    NetworkSettingsStore? networkStore,
    CrossNetworkSettings? network,
    this.pathProber = const TcpPathProber(),
    this.pathPolicy = const PathSwitchPolicy(),
    Future<List<NetPrefix>> Function()? localNetworks,
    this.pairer = pairWithServer,
  })  : localNetworks = localNetworks ?? caw_net.localNetworks,
        networkStore = networkStore ?? NetworkSettingsStore(null),
        keptRoot = keptRoot ?? Directory('${cacheRoot.parent.path}${Platform.pathSeparator}kept') {
    _network = network;
    _hostingSub = hosting.changes.listen((_) => _changed());
    _candidatesSub = hosting.candidateChanges.listen(_refreshInvites);
    _nearbySub = discovery.sessions.listen((_) => _changed());
    // No session is open yet: whatever is under the cache root was left by a crash or a forced stop.
    try {
      SessionBlobCache.sweep(cacheRoot);
    } on FileSystemException {
      // Tried again at the next start.
    }
  }

  final SessionHosting hosting;
  final LanDiscovery discovery;
  final Future<CollabIdentity> Function() identity;

  /// Where a member's fetched sounds live, one folder per session (deleted on leave, and swept at start).
  final Directory cacheRoot;

  /// Where a member with a copy grant keeps a session's fetched sounds after leaving (`<keptRoot>/<session id>`),
  /// outside the swept cache root.
  final Directory keptRoot;
  final String appVersion;
  final NetSettings net;
  final int passwordIterations;

  /// The waits between tries to reach the host again ([ReconnectBackoff]).
  final List<Duration> reconnectDelays;

  /// Where the settings for sessions across networks and the saved servers are kept.
  final NetworkSettingsStore networkStore;

  /// How a joined member probes the host's other paths, and when it moves ([PathMonitor]).
  final PathProber pathProber;
  final PathSwitchPolicy pathPolicy;

  /// This device's own networks, which an announced `lan` candidate must be in ([filterAnnouncedCandidates]).
  final Future<List<NetPrefix>> Function() localNetworks;

  /// Claims a caw-server with a pairing link's code as [key] ([pairWithServer]; tests pass a fake).
  final Future<String> Function(PairLink link, DeviceKey key, String name) pairer;

  CrossNetworkSettings? _network;
  NetAdmission? _hostedAdmission;
  KnownHosts? _known;
  _Target? _target;
  PathMonitor? _paths;
  bool _switching = false;

  late final StreamSubscription<void> _hostingSub, _nearbySub;
  late final StreamSubscription<List<InviteCandidate>> _candidatesSub;
  final _changes = StreamController<void>.broadcast();
  SessionPhase _phase = SessionPhase.idle;
  CollabIdentity? _id;
  String? _problem, _sessionId, _ownerId;
  ContributionRights? _rights, _invitedRights;
  List<Grant> _heldGrants = const [];
  int _attempt = 0;
  Completer<void>? _cancel;
  final _invites = <SessionInvite>[];
  SyncClient? _client;
  NetClientLink? _link;
  Timer? _ticker;
  PresenceView _presence = PresenceView();
  final _sender = PresenceSender();
  ChatLog _chat = ChatLog();
  PlayClient? _play;
  CollabAssets? _assets;
  BlobUploader? _uploader;
  AgentMembers? _agents;
  HostCertificate? _cert;
  bool _reconnecting = false;
  final _song = StreamController<Change?>.broadcast();

  void _songChanged([Change? change]) {
    if (!_song.isClosed) _song.add(change);
  }

  @override
  SyncClient? get songClient => _phase == SessionPhase.hosting || _phase == SessionPhase.joined ? _client : null;
  @override
  AgentMembers? get songAgents => _phase == SessionPhase.hosting || _phase == SessionPhase.joined ? _agents : null;
  @override
  CollabAssets? get songAssets => _assets;
  @override
  BlobUploader? get songUploader => _uploader;
  @override
  String? get songSessionId => _sessionId;
  @override
  Stream<Change?> get songChanges => _song.stream;
  @override
  Directory get missingRoot => Directory('${cacheRoot.parent.path}${Platform.pathSeparator}missing');
  @override
  Directory keptSounds(String sessionId) =>
      Directory('${keptRoot.path}${Platform.pathSeparator}$sessionId${Platform.pathSeparator}blobs');
  @override
  bool get reconnecting => _reconnecting;

  /// Closes the connection as a dropped network would (tests).
  @visibleForTesting
  void debugDropConnection() => _link?.close();

  void _changed() {
    if (!_changes.isClosed) _changes.add(null);
  }

  @override
  Stream<void> get changes => _changes.stream;
  @override
  SessionPhase get phase => _phase;
  @override
  String? get self => _id?.memberId;
  @override
  String? get problem => _problem;
  @override
  ContributionRights? get rights {
    final c = _client;
    if (_phase == SessionPhase.joined && c != null && c.terms != null) {
      return ContributionRights.byWire(c.terms) ?? ContributionRights.ownerReserved;
    }
    return _rights;
  }

  @override
  ContributionRights? get invitedRights => _phase == SessionPhase.hosting ? null : _invitedRights;
  @override
  bool get rightsFromHost => _phase == SessionPhase.hosting || (_phase == SessionPhase.joined && _client?.terms != null);
  @override
  MemberCopies? get hostCopies => _phase == SessionPhase.joined ? _client?.copies : null;
  @override
  List<SessionInvite> get invites => List.unmodifiable(_invites);
  @override
  List<SessionKnock> get knocks =>
      [for (final k in hosting.knocks) SessionKnock(id: k.id, member: k.member, address: k.address)];
  @override
  String? get address => hosting.port == null ? null : '${hosting.bindAddress}:${hosting.port}';
  @override
  bool get advertised => hosting.advertised;
  @override
  List<DiscoveredSession> get nearby => discovery.current;
  @override
  List<Grant> get myGrants => _client?.grants ?? const [];
  @override
  Map<String, CollabAssetStatus> get assets {
    final a = _assets, c = _client;
    if (a == null || c == null || !c.hasState) return const {};
    return {for (final id in c.confirmed.blobs.keys) id: a.statusOf(id)};
  }

  @override
  List<SessionMember> get members {
    final me = self;
    if (me == null || _phase == SessionPhase.idle) return const [];
    final out = <SessionMember>[
      SessionMember(id: me, name: _myName, grants: myGrants, isOwner: me == _ownerId, isSelf: true),
    ];
    final seen = {me};
    final p = _presence.members;
    if (_phase == SessionPhase.hosting) {
      for (final r in hosting.roster) {
        if (!seen.add(r.id) || r.grants.isEmpty) continue;
        out.add(_member(r.id, p[r.id], grants: r.grants, connected: r.connected));
      }
    }
    final agents = _agents?.roster ?? const <String, SessionAgent>{};
    for (final e in p.entries) {
      if (!agents.containsKey(e.key) && seen.add(e.key)) out.add(_member(e.key, e.value));
    }
    // AI agents after the people, each named for its owner ("Claude (Kim's AI)").
    String? nameOf(String member) => member == me ? _myName : p[member]?.avatar?.name;
    for (final a in agents.values) {
      if (!seen.add(a.id)) continue;
      final pr = p[a.id];
      out.add(SessionMember(
          id: a.id, name: a.name, grants: a.grants, agentOwner: a.owner, ownerName: nameOf(a.owner), isSelf: false,
          locks: pr?.locks ?? const [], recording: pr?.recording, selection: pr?.selection ?? const []));
    }
    return out;
  }

  SessionMember _member(String id, MemberPresence? p, {List<Grant>? grants, bool connected = true}) => SessionMember(
      id: id, name: p?.avatar?.name, grants: grants, connected: connected, isOwner: id == _ownerId,
      locks: p?.locks ?? const [], recording: p?.recording, selection: p?.selection ?? const []);

  String _myName = '';

  // ---------------------------------------------------------------------------------------------------------------
  // Chat (memory only)

  @override
  List<ChatEntry> get chat => _phase == SessionPhase.hosting || _phase == SessionPhase.joined ? _chat.entries : const [];
  @override
  int get chatUnread => _chat.unread;
  @override
  void markChatRead() => _chat.markRead();
  @override
  bool get chatAvailable => _client?.hostSupportsChat ?? false;
  @override
  String? get chatProblem => _chat.problem;
  @override
  String? agentChatProblem(String agent) => _chat.agentProblem(agent);

  @override
  String? sendChat(String text, {String? as}) {
    final c = _client;
    if (c == null || (_phase != SessionPhase.hosting && _phase != SessionPhase.joined)) return 'You are not in a session.';
    if (!c.hostSupportsChat) return 'The host runs an older C.A.W without chat.';
    final t = normalizeChatText(text);
    final problem = chatTextProblem(t);
    if (problem != null) return problem;
    if (!c.sendSide((epoch) => _chat.send(epoch, t, as: as))) return 'Not connected to the host right now: try again in a moment.';
    _changed();
    return null;
  }

  // ---------------------------------------------------------------------------------------------------------------
  // Play together (memory only)

  static final _steady = Stopwatch()..start();

  @override
  int Function() playClockUs = () => _steady.elapsedMicroseconds;

  @override
  void Function(PlayCommandNotice command)? onPlayCommand;

  @override
  PlayClient? get playClient => (_phase == SessionPhase.hosting || _phase == SessionPhase.joined) && (_client?.hostSupportsPlay ?? false)
      ? _play
      : null;

  @override
  bool get playKnown => _client?.hostProtocol != null || _phase == SessionPhase.hosting;

  @override
  bool sendPlay(ClientMessage Function(int epoch) build) {
    final c = _client;
    if (c == null || !c.hostSupportsPlay) return false;
    final sent = c.sendSide(build);
    if (sent) _changed();
    return sent;
  }

  // ---------------------------------------------------------------------------------------------------------------
  // Hosting

  @override
  Future<void> host(HostDraft draft) async {
    if (_phase != SessionPhase.idle) throw const CollabLinkError('Already in a session.');
    _phase = SessionPhase.starting;
    _problem = null;
    _changed();
    try {
      final id = _id ??= await identity();
      var network = await networkSettings();
      final problem = draft.problem(network.admission);
      if (problem != null) throw CollabLinkError(problem);
      // The sheet's choice of who can join is the policy, and is remembered for the next session.
      final admission = draft.admissionWith(network.admission);
      if (network.admission != admission) {
        network = network.copyWith(admission: admission);
        await setNetworkSettings(network);
      }
      final cert = _cert = await id.hostCertificate(scope: network.newKeyPerNetwork ? await _keyScope(network.admission) : null);
      hosting.crossNetwork = network;
      final sessionId = _randomSessionId();
      final ownerToken = randomSecret();
      final pw = draft.hostPassword.isEmpty ? null : draft.hostPassword;
      final iterations = passwordIterations;
      final hash = pw == null ? null : await Isolate.run(() => PasswordHash.create(pw, iterations: iterations));
      final seed = inviteSecretHash(randomSecret());
      await hosting.start(
          HostingRequest(
            sessionId: sessionId,
            owner: id.memberId,
            ownerToken: ownerToken,
            hostApp: appVersion,
            fileVersion: ProjectDoc.fileVersion,
            displayName: cleanSessionName(draft.name),
            lobby: draft.hostLobby,
            password: hash,
            // A private session needs a password or an invite to start; invites are made once it runs (they name its
            // port), so it starts with one whose secret no one ever had, revoked as soon as it runs.
            invites: {seed: Role.viewer},
            advertise: draft.advertise,
            port: network.listenPort,
            admission: network.admission,
            listed: network.listed,
            memberCopies: draft.rights.memberCopies,
            terms: draft.rights.wire,
            maxMembers: draft.maxMembers,
            defaultRole: draft.openRole,
          ),
          cert);
      await hosting.revokeInvite(seed);
      _sessionId = sessionId;
      _ownerId = id.memberId;
      _rights = draft.rights;
      _myName = cleanSessionName(draft.name) ?? '';
      final bound = hosting.bindAddress!;
      final client = _newClient(id, token: ownerToken);
      _attachAssets(client, sessionId);
      _link = await NetClientLink.connect(
          addresses: [bound == InternetAddress.anyIPv4.address ? InternetAddress.loopbackIPv4.address : bound],
          port: hosting.port!, sessionId: sessionId, fingerprint: cert.fingerprint, key: id.deviceKey, client: client,
          settings: net);
      _hostedAdmission = network.admission;
      _phase = SessionPhase.hosting;
      _changed();
    } on Object catch (e) {
      await _reset();
      await hosting.stop();
      _problem = e is HostingError ? e.message : e is NetJoinError ? e.message : 'Hosting failed: $e';
      _changed();
      throw CollabLinkError(_problem!);
    }
  }

  /// The certificate scope for "a new host key per network and policy": the policy and a hash of this device's
  /// networks (never stored as such).
  Future<String> _keyScope(NetAdmission admission) async {
    final nets = [for (final p in await localNetworks()) '${p.bytes.join('.')}/${p.bits}']..sort();
    return '${admission.name.toLowerCase()}-${sha256Hex(nets.join(',').codeUnits).substring(0, 16)}';
  }

  /// The host certificate's fingerprint in groups of four while hosting, to read out to someone joining by address
  /// (`AddressCheck.fingerprintText`).
  @override
  String? get hostFingerprint => _phase == SessionPhase.hosting && _cert != null ? formatFingerprint(_cert!.fingerprint) : null;

  static String _randomSessionId() {
    const alphabet = '0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz';
    final r = Random.secure();
    return List.generate(16, (_) => alphabet[r.nextInt(alphabet.length)]).join();
  }

  /// Where an invite points: the hosting's candidates (cross_network.dart: LAN addresses, global IPv6, the mapped
  /// outside address, relays, as the settings allow), or the address it listens on when it has none yet.
  List<InviteCandidate> _inviteCandidates() {
    final c = hosting.candidates;
    if (c.isNotEmpty) return c;
    final bound = hosting.bindAddress!;
    return [InviteCandidate.inferred(bound == InternetAddress.anyIPv4.address ? InternetAddress.loopbackIPv4.address : bound, hosting.port!)];
  }

  /// The host's candidates changed: each live invite gets them (same secret, so the host's record still holds), and
  /// the screens hear of it to offer the new text. Members already heard over their live links.
  void _refreshInvites(List<InviteCandidate> candidates) {
    if (_phase != SessionPhase.hosting || candidates.isEmpty) return;
    for (var i = 0; i < _invites.length; i++) {
      final inv = _invites[i];
      if (inv.revoked) continue;
      final l = inv.link;
      _invites[i] = SessionInvite(
          link: InviteLink(candidates: candidates, sessionId: l.sessionId, secret: l.secret, fingerprint: l.fingerprint, terms: l.terms),
          role: inv.role, uses: inv.uses, made: inv.made);
    }
    _changed();
  }

  /// How the hosted session can be reached from other networks, while hosting.
  @override
  ReachabilityReport? get reachability => _phase == SessionPhase.hosting ? hosting.reachability : null;

  @override
  NetAdmission? get hostedAdmission => _phase == SessionPhase.hosting ? _hostedAdmission : null;

  @override
  Future<bool> canHostThisNetwork() async => hosting.allowAnyInterface || await hosting.discovery.lanAddress() != null;

  /// Whether a screen should ask about STUN now ([answerStun]).
  @override
  bool get needsStunConsent => _phase == SessionPhase.hosting && hosting.needsStunConsent;

  /// The user's answer to STUN's first-use question: kept in the settings and applied to the running session.
  @override
  Future<void> answerStun(bool allow) async {
    final s = (await networkSettings()).copyWith(stun: allow ? StunMode.on : StunMode.off);
    await setNetworkSettings(s);
    await hosting.answerStun(allow);
  }

  /// The settings for sessions across networks (read from [networkStore] once).
  @override
  Future<CrossNetworkSettings> networkSettings() async => _network ??= await networkStore.load();

  /// Saves [s]; it applies from the next session hosted or joined (seamless switching from now on).
  @override
  Future<void> setNetworkSettings(CrossNetworkSettings s) async {
    _network = s;
    hosting.crossNetwork = s;
    if (!s.seamlessSwitching) _stopPaths();
    await networkStore.save(s);
    _changed();
  }

  /// The platform saw another network (Wi-Fi changed, mobile data): the host reads its addresses again, a member
  /// probes every path at once.
  Future<void> networkChanged() async {
    if (_phase == SessionPhase.hosting) await hosting.networkChanged();
    await _paths?.networkChanged();
  }

  @override
  Future<SessionInvite> makeInvite({required Role role, required int uses}) async {
    final cert = _cert, session = _sessionId;
    if (_phase != SessionPhase.hosting || cert == null || session == null) throw const CollabLinkError('Not hosting.');
    final link = InviteLink.create(candidates: _inviteCandidates(), sessionId: session, fingerprint: cert.fingerprint, terms: _rights?.wire);
    if (!await hosting.addInvite(link.secretHash, role: role, uses: uses)) {
      throw const CollabLinkError('The host has too many live invites: revoke one first.');
    }
    final inv = SessionInvite(link: link, role: role, uses: uses, made: DateTime.now());
    _invites.insert(0, inv);
    _changed();
    return inv;
  }

  @override
  Future<bool> revokeInvite(SessionInvite invite) async {
    final i = _invites.indexWhere((x) => x.hash == invite.hash);
    if (i < 0) return false;
    // Used up or expired is gone already: marked revoked either way.
    await hosting.revokeInvite(invite.hash);
    _invites[i] = _invites[i].revoke();
    _changed();
    return true;
  }

  @override
  void admit(String knockId) => hosting.admit(knockId);
  @override
  void refuse(String knockId) => hosting.refuse(knockId);

  @override
  Future<bool> setAccess(String member, List<Grant> grants) async {
    final c = _client, me = self;
    if (c == null || me == null || !c.hasState) return false;
    try {
      c.edit(AccessOp(member: member, grants: grants, author: me, clientSeq: 0, baseSeq: 0));
      return true;
    } on Object {
      return false;
    }
  }

  @override
  void breakLock(String node) {
    final c = _client;
    if (c == null) return;
    c.sendSide((epoch) => _sender.take(epoch, node, force: true));
  }

  // ---------------------------------------------------------------------------------------------------------------
  // Joining

  @override
  Future<bool> startDiscovery() => discovery.startDiscovery();
  @override
  Future<void> stopDiscovery() => discovery.stopDiscovery();

  @override
  Future<void> join(InviteLink invite, {required String name, String? password}) => _joinTo(
      _Target([...invite.candidates], invite.sessionId, invite.fingerprint),
      secret: invite.secret, terms: invite.terms, name: name, password: password);

  Future<void> _joinTo(_Target target, {String? secret, String? terms, required String name, String? password}) async {
    if (_phase != SessionPhase.idle) throw const CollabLinkError('Already in a session.');
    _phase = SessionPhase.connecting;
    _problem = null;
    _rights = _invitedRights = ContributionRights.byWire(terms);
    final attempt = ++_attempt;
    final cancel = _cancel = Completer<void>();
    _changed();
    try {
      final id = _id ??= await identity();
      if (attempt != _attempt) return;
      _myName = name;
      final client = _newClient(id, invite: secret, password: password);
      _sessionId = target.sessionId;
      _target = target;
      _attachAssets(client, target.sessionId);
      final joined = await NetClientLink.connect(
          candidates: target.candidates, sessionId: target.sessionId, fingerprint: target.fingerprint, key: id.deviceKey,
          client: client, inviteSecret: secret, settings: net, cancel: cancel.future, onKnocking: () {
        if (attempt != _attempt) return;
        _phase = SessionPhase.knocking;
        _changed();
      });
      if (attempt != _attempt) {
        joined.close(); // cancelled as the host let it in: nothing stays connected
        return;
      }
      _link = joined;
      _phase = SessionPhase.joined;
      _watchPaths(joined);
      _changed();
    } on Object catch (e) {
      if (attempt != _attempt || (e is NetJoinError && e.reason == NetJoinError.cancelled)) return;
      _problem = e is NetJoinError ? e.message : 'Joining failed: $e';
      await _reset(purge: true);
      _changed();
      throw CollabLinkError(_problem!);
    }
  }

  @override
  Future<void> cancelJoin() async {
    if (_phase != SessionPhase.connecting && _phase != SessionPhase.knocking) return;
    _attempt++;
    final c = _cancel;
    _cancel = null;
    if (c != null && !c.isCompleted) c.complete();
    await _reset(purge: true);
    _changed();
  }

  /// The session's sounds on this device: fetched into its cache, and this device's own sent up.
  void _attachAssets(SyncClient client, String sessionId) {
    final cache = SessionBlobCache.forSession(cacheRoot, sessionId);
    _assets = CollabAssets(
        cache: cache,
        fetcher: BlobFetcher(cache: cache, send: client.sendSide),
        declared: () => client.hasState ? client.confirmed.blobs : const {});
    _assets!.onChange = (_, _) {
      _changed();
      _songChanged();
    };
    _uploader = BlobUploader(send: client.sendSide)..onChange = (_) => _songChanged();
  }

  SyncClient _newClient(CollabIdentity id, {String? token, String? invite, String? password}) {
    final client = _client = SyncClient.create(
        schema: projectSchema,
        member: id.memberId,
        store: MemoryClientStore(),
        version: VersionInfo(
            appVersion: appVersion,
            format: ProjectFormat(fileVersion: ProjectDoc.fileVersion, schemaHash: projectSchema.hash),
            protocol: collabProtocol),
        token: token,
        invite: invite,
        password: password);
    _presence = PresenceView(self: id.memberId);
    _presence.onChange = (_) => _changed();
    _chat = ChatLog(self: id.memberId)..onChange = _changed;
    _play = PlayClient(self: id.memberId, nowUs: () => playClockUs())
      ..onChange = _changed
      ..onCommand = (c) => onPlayCommand?.call(c);
    _agents?.close();
    final agents = _agents = AgentMembers(client: client, key: id.deviceKey)..onChange = _changed;
    _chat.ownAgents = (m) => agents.ownerOf(m) == id.memberId;
    client.onJoined = () {
      _ownerId = client.owner;
      _hold(client);
      if (_myName.isNotEmpty) _sender.setAvatar(_myName);
      // Back after a dropped connection: what was made meanwhile goes up, transfers pick up where they were.
      if (client.drafts.any((d) => d.reason == null)) client.publishDrafts();
      _play?.reset(); // the host sends its own state after the welcome; a new host has another clock
      _assets?.fetcher.connected();
      _uploader?.connected();
      unawaited(_agents?.joined());
      _changed();
      _songChanged();
    };
    client.onSideMessage = (m) {
      if (m is PresenceNotice) _presence.apply(m);
      if (m is LockAnswer) _sender.answer(m);
      if (m is ChatNotice) _chat.apply(m);
      if (m is ChatRefused) _chat.refused(m);
      _play?.receive(m);
      _agents?.receive(m);
      _assets?.fetcher.receive(m);
      _uploader?.receive(m);
    };
    client.onChange = (change) {
      _hold(client);
      _changed();
      _songChanged(change);
    };
    client.onConfirmed = () {
      _hold(client);
      _songChanged();
    };
    _ticker?.cancel();
    _ticker = Timer.periodic(const Duration(milliseconds: 100), (_) => _tick());
    return client;
  }

  /// The latest grants this device held that were not none: a removal empties them, but whether it may keep what
  /// it has (a copy given can't be taken back) is the last grants before that.
  void _hold(SyncClient c) {
    if (identical(c, _client) && c.grants.isNotEmpty) _heldGrants = c.grants;
  }

  void _tick() {
    final c = _client;
    if (c == null) return;
    c.tick();
    _hold(c);
    _assets?.fetcher.tick();
    _uploader?.tick();
    _agents?.tick();
    if (c.joined) {
      final m = _sender.next(c.epoch);
      if (m != null) c.sendSide((_) => m);
    }
    if (_phase == SessionPhase.joined && !_reconnecting && _link != null && _link!.isClosed && !c.connected) {
      if (ReconnectBackoff.ends(c.lastRefusal?.reason)) {
        // The host ended the session, removed this member or refused its password.
        _problem = ReconnectBackoff.endedBecause(c.lastRefusal?.reason);
        unawaited(leave());
      } else {
        // A dropped connection: made again under the same device key, the session kept meanwhile.
        unawaited(_reconnect(c));
      }
    }
  }

  /// Tries to reach the host again with [c] (its queue and drafts kept) with backoff; ends the session on this
  /// device when the host says it is over or stays out of reach.
  Future<void> _reconnect(SyncClient c) async {
    final target = _target, id = _id;
    if (target == null || id == null) return;
    _stopPaths();
    _reconnecting = true;
    _changed();
    _songChanged();
    final backoff = ReconnectBackoff(reconnectDelays);
    bool current() => identical(_client, c) && _phase == SessionPhase.joined;
    try {
      while (true) {
        final wait = backoff.next();
        if (wait == null) break;
        await Future<void>.delayed(wait);
        if (!current()) return;
        try {
          c.lastRefusal = null;
          final l = await NetClientLink.connect(
              candidates: target.candidates, sessionId: target.sessionId, fingerprint: target.fingerprint,
              key: id.deviceKey, client: c, settings: net);
          if (!current()) {
            l.close();
            return;
          }
          _link = l;
          _watchPaths(l);
          return;
        } on NetJoinError catch (e) {
          if (ReconnectBackoff.ends(e.reason)) {
            _problem = ReconnectBackoff.endedBecause(e.reason);
            break;
          }
        }
      }
      if (current()) {
        _problem ??= 'Lost the connection to the host.';
        _reconnecting = false;
        await leave();
      }
    } finally {
      _reconnecting = false;
      _changed();
    }
  }

  // ---------------------------------------------------------------------------------------------------------------
  // Joining by address

  Future<KnownHosts> _knownHosts() async => _known ??= await networkStore.loadServers();

  /// The servers joined by address before, newest first.
  @override
  Future<List<KnownHost>> savedHosts() async => (await _knownHosts()).all;

  /// Reads [text] as an address and asks the host there for its status (nothing secret is sent). Throws
  /// [CollabLinkError] with a line for the sheet.
  @override
  Future<AddressCheck> checkAddress(String text) async {
    final HostAddress address;
    final HostStatus status;
    try {
      address = HostAddress.parse(text);
      status = await queryHostStatus(address, settings: net);
    } on AddressJoinError catch (e) {
      throw CollabLinkError(e.message);
    }
    final known = await _knownHosts();
    return AddressCheck(
        address: address,
        status: status,
        trust: known.check(address, status.fingerprint),
        savedName: known[address]?.name,
        conflicts: known.conflicts(address, status.remoteAddress, status.fingerprint),
        versionProblem: status.versionFit(VersionInfo(
            appVersion: appVersion,
            format: ProjectFormat(fileVersion: ProjectDoc.fileVersion, schemaHash: projectSchema.hash),
            protocol: collabProtocol)));
  }

  /// Trusts the key [check] saw for its address (the first time, or the user accepting a changed key) and saves it.
  @override
  Future<void> trustHost(AddressCheck check) async {
    final known = await _knownHosts();
    final named = check.status.sessions.where((s) => s.name != null).firstOrNull?.name;
    known.trust(check.address, check.fingerprint, name: named ?? check.savedName, ip: check.status.remoteAddress);
    await networkStore.saveServers(known);
    _changed();
  }

  /// Forgets a saved server.
  @override
  Future<void> forgetHost(HostAddress address) async {
    final known = await _knownHosts();
    if (known.forget(address)) await networkStore.saveServers(known);
    _changed();
  }

  /// Joins session [session] of the host [check] found, pinned to the key trusted for its address: refused while
  /// that key is untrusted or changed, when the session needs an invite (join with the invite instead) and when the
  /// versions don't fit.
  @override
  Future<void> joinAddress(AddressCheck check, {required String name, String? password, int session = 0}) async {
    final known = await _knownHosts();
    switch (known.check(check.address, check.fingerprint)) {
      case HostTrust.firstUse:
        throw const CollabLinkError('Check the host\'s key and trust it first.');
      case HostTrust.changed:
        throw const CollabLinkError('This host\'s key changed since you last joined: not joining until you trust the new key.');
      case HostTrust.trusted:
        break;
    }
    if (check.versionProblem != null) throw CollabLinkError(check.versionProblem!.message);
    if (session < 0 || session >= check.status.sessions.length) throw const CollabLinkError('That host has no such session.');
    final s = check.status.sessions[session];
    final id = s.sessionId;
    if (s.access == HostAccess.invite) throw const CollabLinkError('This session needs an invite: ask the host for one.');
    if (id == null) throw const CollabLinkError('This session is unlisted: ask the host for an invite, or to list it.');
    if (s.access == HostAccess.password && (password == null || password.isEmpty)) throw const CollabLinkError('This session needs its password.');
    await _joinTo(_Target([check.address.candidate], id, check.fingerprint), name: name, password: password);
    known.seen(check.address, name: s.name, ip: check.status.remoteAddress);
    await networkStore.saveServers(known);
  }

  /// Claims the caw-server [link] names with its pairing code and saves it as a trusted server at its first
  /// address, so joining it by address needs no key check later.
  @override
  Future<String> pairServer(PairLink link, {String name = 'C.A.W device'}) async {
    final id = _id ??= await identity();
    final String admin;
    try {
      admin = await pairer(link, id.deviceKey, name);
    } on AdminError catch (e) {
      throw CollabLinkError(e.code == AdminErrors.badCode ? 'That pairing code is wrong or used up: ask the server for a new one.' : e.message);
    } on NetJoinError catch (e) {
      throw CollabLinkError(e.message);
    }
    final c = link.candidates.first;
    final known = await _knownHosts();
    known.trust(HostAddress(c.host, c.port), link.fingerprint, name: known[HostAddress(c.host, c.port)]?.name ?? 'caw-server');
    await networkStore.saveServers(known);
    _changed();
    return admin;
  }

  // ---------------------------------------------------------------------------------------------------------------
  // Path switching

  /// Where the host can be reached as this member knows it: its invite's or address's candidates, updated when the
  /// host announces new ones.
  List<InviteCandidate> get hostCandidates => _phase == SessionPhase.joined ? List.unmodifiable(_target?.candidates ?? const []) : const [];

  /// The path the member's connection uses now.
  InviteCandidate? get currentPath => _phase == SessionPhase.joined ? _link?.via : null;

  /// Each candidate path's probed quality while joined with seamless switching on.
  Map<InviteCandidate, PathStats> get pathStats => _paths?.stats ?? const {};

  /// Listens to [l] for the host's new candidates and, with seamless switching on and more than one path, watches
  /// the others.
  void _watchPaths(NetClientLink l) {
    l.onCandidates = _onAnnounced;
    _stopPaths();
    final t = _target, s = _network;
    if (t == null || !(s?.seamlessSwitching ?? true) || _phase != SessionPhase.joined) return;
    final m = _paths = PathMonitor(candidates: t.candidates, current: l.via, prober: pathProber, policy: pathPolicy);
    m.onBetter = (c) => unawaited(switchPath(c));
    m.start();
  }

  /// The host announced its candidates: only those [filterAnnouncedCandidates] allows (literals, the invite's ports,
  /// `lan` only on this device's own networks) become reconnect and switch targets; none left keeps the old ones.
  Future<void> _onAnnounced(List<InviteCandidate> announced) async {
    final t = _target;
    if (t == null) return;
    final ok = filterAnnouncedCandidates(announced, ports: t.ports, local: await localNetworks());
    if (ok.isEmpty || !identical(_target, t)) return;
    t.candidates = ok;
    _paths?.setCandidates(ok);
    _changed();
  }

  void _stopPaths() {
    _paths?.stop();
    _paths = null;
  }

  /// Moves the member's connection to [to], make before break: the new connection's pinned TLS handshake and signed
  /// join finish first, the client resumes on it (the host moves the member, unacked ops are sent again and
  /// deduplicated), and the old connection closes once the new one is welcomed. A failed move leaves the old
  /// connection as it was; false then.
  Future<bool> switchPath(InviteCandidate to) async {
    final c = _client, t = _target, id = _id;
    if (_switching || _reconnecting || c == null || t == null || id == null || _phase != SessionPhase.joined) return false;
    _switching = true;
    try {
      final l = await NetClientLink.connect(
          candidates: [to], sessionId: t.sessionId, fingerprint: t.fingerprint, key: id.deviceKey, client: c, settings: net);
      if (!identical(_client, c) || _phase != SessionPhase.joined) {
        l.close();
        return false;
      }
      final paths = _paths;
      _link = l;
      l.onCandidates = _onAnnounced;
      paths?.moved(to);
      _changed();
      return true;
    } on NetJoinError {
      _paths?.failed(to);
      return false;
    } finally {
      _switching = false;
    }
  }

  // ---------------------------------------------------------------------------------------------------------------
  // Leaving

  @override
  Future<void> leave() async {
    if (_phase == SessionPhase.connecting || _phase == SessionPhase.knocking) return cancelJoin();
    if (_phase == SessionPhase.idle || _phase == SessionPhase.leaving) return;
    final wasHosting = _phase == SessionPhase.hosting;
    final c = _client;
    if (c != null) _hold(c);
    _phase = SessionPhase.leaving;
    _changed();
    // The host and a member with a copy grant keep the sounds they fetched; without one they go with the
    // session-only copy.
    await _reset(purge: !wasHosting && !holdsCopyGrant(_heldGrants), keep: true);
    if (wasHosting) await hosting.stop();
    _phase = SessionPhase.idle;
    _changed();
  }

  /// Closes the connection and forgets the session; with [purge], a member's fetched sounds are deleted, else with
  /// [keep] moved to [keptRoot].
  Future<void> _reset({bool purge = false, bool keep = false}) async {
    _ticker?.cancel();
    _ticker = null;
    _link?.close();
    _link = null;
    _client = null;
    _agents?.close();
    _agents = null;
    _heldGrants = const [];
    _uploader = null;
    _target = null;
    _stopPaths();
    final a = _assets;
    if (purge) {
      a?.leave();
    } else if (keep && a != null) {
      a.fetcher.cancelAll();
      _keep(a.cache);
    }
    _assets = null;
    _presence.clear();
    _chat.clear();
    _play = null;
    _invites.clear();
    _sessionId = null;
    _ownerId = null;
    if (_phase != SessionPhase.leaving) _phase = SessionPhase.idle;
  }

  /// Moves a session's fetched sounds out of the swept cache to [keptRoot] (a copy holder's; the app's bridge will
  /// take them into the kept song). One that can't be moved stays and is swept at the next start.
  void _keep(SessionBlobCache cache) {
    try {
      if (!cache.session.existsSync()) return;
      final to = Directory('${keptRoot.path}${Platform.pathSeparator}${cache.session.uri.pathSegments.where((p) => p.isNotEmpty).last}');
      keptRoot.createSync(recursive: true);
      if (to.existsSync()) to.deleteSync(recursive: true);
      cache.session.renameSync(to.path);
    } on FileSystemException {
      // Left in the cache.
    }
  }

  Future<void> dispose() async {
    await leave();
    await _candidatesSub.cancel();
    await _hostingSub.cancel();
    await _nearbySub.cancel();
    await _changes.close();
    await _song.close();
  }
}

/// Claims the caw-server [link] names: a pinned admin connection, the pairing code, then closed.
Future<String> pairWithServer(PairLink link, DeviceKey key, String name) async {
  final c = await AdminClient.connectLink(link, key);
  try {
    return await c.pairWithCode(link.code, name: name);
  } finally {
    await c.close();
  }
}
