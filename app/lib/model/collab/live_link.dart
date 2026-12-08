// The real CollabLink: hosting through the in-app host (hosting.dart) with this device's own client joined to it as
// the owner (its access changes and lock breaks go through that client), joining someone's invite over the pinned
// TLS transport (a join can be cancelled while it connects or knocks), presence both ways, the session's sounds on
// this device (assets.dart: fetched on demand, uploaded when they are this device's own; deleted on leaving without
// a copy grant, moved to the kept folder with one, and swept at start when a crash left them) and LAN discovery
// (nsd.dart). A dropped member connection is made again with backoff under the same device key; the link goes idle
// by itself when the host ends the session or removes this member, or the host stays out of reach, and
// CollabSession (session.dart) sees that and drops a session-only copy. As a SongLink it gives the song bridge
// (song_bridge.dart) the session's client.
import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';

import 'package:caw_collab/caw_collab.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;

import '../../platform/nsd.dart';
import '../project.dart' show ProjectDoc;
import 'assets.dart';
import 'hosting.dart';
import 'identity.dart';
import 'link.dart';
import 'rights.dart';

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
  /// not this member's.
  static bool ends(String? reason) => const {
        Refused.removed, Refused.sessionEnded, Refused.noSession, Refused.unauthorized, Refused.replaced, NetJoinError.pinMismatch,
        NetJoinError.wrongSession,
      }.contains(reason);
}

class LiveCollabLink implements CollabLink, SongLink, AgentLink {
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
  }) : keptRoot = keptRoot ?? Directory('${cacheRoot.parent.path}${Platform.pathSeparator}kept') {
    _hostingSub = hosting.changes.listen((_) => _changed());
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

  late final StreamSubscription<void> _hostingSub, _nearbySub;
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
  CollabAssets? _assets;
  BlobUploader? _uploader;
  AgentMembers? _agents;
  HostCertificate? _cert;
  InviteLink? _invite;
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
  // Hosting

  @override
  Future<void> host(HostDraft draft) async {
    if (_phase != SessionPhase.idle) throw const CollabLinkError('Already in a session.');
    _phase = SessionPhase.starting;
    _problem = null;
    _changed();
    try {
      final id = _id ??= await identity();
      final cert = _cert = await id.hostCertificate();
      final sessionId = _randomSessionId();
      final ownerToken = randomSecret();
      final pw = draft.lobby == Lobby.private && draft.password.isNotEmpty ? draft.password : null;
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
            lobby: draft.lobby,
            password: hash,
            // A private session needs a password or an invite to start; invites are made once it runs (they name its
            // port), so it starts with one whose secret no one ever had, revoked as soon as it runs.
            invites: {seed: Role.viewer},
            advertise: draft.advertise,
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

  static String _randomSessionId() {
    const alphabet = '0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz';
    final r = Random.secure();
    return List.generate(16, (_) => alphabet[r.nextInt(alphabet.length)]).join();
  }

  /// The addresses an invite names: the one the host listens on, or this device's LAN addresses when it listens on
  /// every interface (desktop).
  Future<List<String>> _inviteAddresses() async {
    final bound = hosting.bindAddress!;
    if (bound != InternetAddress.anyIPv4.address) return [bound];
    final out = <String>[];
    for (final i in await NetworkInterface.list(type: InternetAddressType.IPv4)) {
      for (final a in i.addresses) {
        if (isLanAddress(a) && !a.isLoopback) out.add(a.address);
      }
    }
    return out.isEmpty ? [InternetAddress.loopbackIPv4.address] : out.take(InviteLink.maxAddresses).toList();
  }

  @override
  Future<SessionInvite> makeInvite({required Role role, required int uses}) async {
    final cert = _cert, session = _sessionId;
    if (_phase != SessionPhase.hosting || cert == null || session == null) throw const CollabLinkError('Not hosting.');
    final link = InviteLink.create(
        addresses: await _inviteAddresses(), port: hosting.port!, sessionId: session, fingerprint: cert.fingerprint,
        terms: _rights?.wire);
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
  Future<void> join(InviteLink invite, {required String name, String? password}) async {
    if (_phase != SessionPhase.idle) throw const CollabLinkError('Already in a session.');
    _phase = SessionPhase.connecting;
    _problem = null;
    _rights = _invitedRights = ContributionRights.byWire(invite.terms);
    final attempt = ++_attempt;
    final cancel = _cancel = Completer<void>();
    _changed();
    try {
      final id = _id ??= await identity();
      if (attempt != _attempt) return;
      _myName = name;
      final client = _newClient(id, invite: invite.secret, password: password);
      _sessionId = invite.sessionId;
      _invite = invite;
      _attachAssets(client, invite.sessionId);
      final joined = await NetClientLink.join(invite, key: id.deviceKey, client: client, settings: net, cancel: cancel.future,
          onKnocking: () {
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
    _agents?.close();
    _agents = AgentMembers(client: client, key: id.deviceKey)..onChange = _changed;
    client.onJoined = () {
      _ownerId = client.owner;
      _hold(client);
      if (_myName.isNotEmpty) _sender.setAvatar(_myName);
      // Back after a dropped connection: what was made meanwhile goes up, transfers pick up where they were.
      if (client.drafts.any((d) => d.reason == null)) client.publishDrafts();
      _assets?.fetcher.connected();
      _uploader?.connected();
      unawaited(_agents?.joined());
      _changed();
      _songChanged();
    };
    client.onSideMessage = (m) {
      if (m is PresenceNotice) _presence.apply(m);
      if (m is LockAnswer) _sender.answer(m);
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
        // The host ended the session or removed this member.
        _problem = 'The session ended, or the host removed you.';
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
    final invite = _invite, id = _id;
    if (invite == null || id == null) return;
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
              candidates: invite.candidates, sessionId: invite.sessionId, fingerprint: invite.fingerprint,
              key: id.deviceKey, client: c, settings: net);
          if (!current()) {
            l.close();
            return;
          }
          _link = l;
          return;
        } on NetJoinError catch (e) {
          if (ReconnectBackoff.ends(e.reason)) {
            _problem = 'The session ended, or the host removed you.';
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
    _invite = null;
    final a = _assets;
    if (purge) {
      a?.leave();
    } else if (keep && a != null) {
      a.fetcher.cancelAll();
      _keep(a.cache);
    }
    _assets = null;
    _presence.clear();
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
    await _hostingSub.cancel();
    await _nearbySub.cancel();
    await _changes.close();
    await _song.close();
  }
}
