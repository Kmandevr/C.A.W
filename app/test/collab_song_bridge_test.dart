// The live session's song bridge (lib/model/collab/song_bridge.dart) over the in-memory host: hosting seeds the
// session with the open project and its sound, a member opens it as a session-only copy that equals the host's and
// fetches the sound ("downloading" first), edits go both ways (a knob in place, a tempo and a new track as the whole
// project), undo stays each member's, a refused edit rolls back, leaving drops a copy without the grant and keeps one
// with it (its sound moved into the library and the hash cache), a dropped member catches up when it is back, and an
// AI connector's edit on a member's device goes up as the AI member's ops, which its owner can undo.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:caw/model/ai/ai_workspace.dart';
import 'package:caw/model/app_state.dart';
import 'package:caw/model/audio_clips.dart';
import 'package:caw/model/audio_edit.dart';
import 'package:caw/model/clip_loop_edit.dart';
import 'package:caw/model/collab/assets.dart';
import 'package:caw/model/collab/link.dart';
import 'package:caw/model/collab/project_ops.dart';
import 'package:caw/model/collab/rights.dart';
import 'package:caw/model/collab/session.dart';
import 'package:caw/model/collab/song_bridge.dart';
import 'package:caw/model/default_project.dart';
import 'package:caw/model/flock.dart';
import 'package:caw/model/freeze.dart';
import 'package:caw/model/project_dependencies.dart';
import 'package:caw/model/sampler.dart';
import 'package:caw/model/song_export.dart';
import 'package:caw/model/instance_ids.dart';
import 'package:caw/model/project.dart';
import 'package:caw/model/project_package.dart';
import 'package:caw/model/routing_edit.dart';
import 'package:caw/model/sample_use.dart';
import 'package:caw/model/settings.dart';
import 'package:caw/platform/nsd.dart';
import 'package:caw_collab/caw_collab.dart';
import 'package:caw_collab/mcp.dart';
import 'package:caw_services/sha256.dart';
import 'package:flutter_test/flutter_test.dart';

const hostId = 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
const kimId = 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb';
const ownerToken = 'song-owner-token-0123456789abcdefghij';
const appVersion = '1.1.4-test';
const sessionId = 'sess1';

VersionInfo get version => VersionInfo(
    appVersion: appVersion,
    format: ProjectFormat(fileVersion: ProjectDoc.fileVersion, schemaHash: projectSchema.hash),
    protocol: collabProtocol);

/// One device's link to the in-memory host: the live link's song side (client, sounds, uploads, kept folder) with
/// none of its sockets.
class MemoryLink implements CollabLink, SongLink, AgentLink {
  MemoryLink(this.net, this.member, this.root, {String? token})
      : client = SyncClient.create(schema: projectSchema, member: member, store: MemoryClientStore(), version: version, token: token);

  final MemoryNetwork net;
  final String member;
  final Directory root;
  final SyncClient client;
  MemoryClientLink? conn;
  CollabAssets? _assets;
  BlobUploader? _up;
  final _changes = StreamController<void>.broadcast();
  final _song = StreamController<Change?>.broadcast();
  List<Grant> _held = const [];

  /// This device's AI members, when a test gives it a device key.
  AgentMembers? agents;

  @override
  AgentMembers? get songAgents => songClient == null ? null : agents;

  @override
  SessionPhase phase = SessionPhase.idle;

  void _changed([Change? c]) {
    _changes.add(null);
    _song.add(c);
  }

  Future<void> _open(SessionPhase as) async {
    final cache = SessionBlobCache.forSession(Directory('${root.path}/cache'), sessionId);
    _assets = CollabAssets(
        cache: cache,
        fetcher: BlobFetcher(cache: cache, send: client.sendSide, minIntervalMs: 0),
        declared: () => client.hasState ? client.confirmed.blobs : const {})
      ..onChange = (_, _) => _changed();
    _up = BlobUploader(send: client.sendSide, minIntervalMs: 0)..onChange = (_) => _changed();
    client
      ..onChange = (c) {
        if (client.grants.isNotEmpty) _held = client.grants;
        _changed(c);
      }
      ..onConfirmed = () {
        if (client.grants.isNotEmpty) _held = client.grants;
        _changed();
      }
      ..onSideMessage = (m) {
        _assets?.fetcher.receive(m);
        _up?.receive(m);
        agents?.receive(m);
      }
      ..onJoined = () {
        unawaited(agents?.joined());
        if (client.drafts.any((d) => d.reason == null)) client.publishDrafts();
        _assets?.fetcher.connected();
        _up?.connected();
        _changed();
      };
    conn = MemoryClientLink.open(net, client, address: member == hostId ? '10.0.0.1' : '10.0.0.2');
    await net.settle();
    phase = as;
    _changed();
  }

  /// The connection drops (the network, not the host).
  void drop() => client.disconnect();

  /// The same client connects again.
  Future<void> reconnect() async {
    conn = MemoryClientLink.open(net, client, address: '10.0.0.2');
    await net.settle();
  }

  @override
  Future<void> host(HostDraft draft) => _open(SessionPhase.hosting);
  @override
  Future<void> join(InviteLink invite, {required String name, String? password}) => _open(SessionPhase.joined);

  @override
  Future<void> leave() async {
    final hosting = phase == SessionPhase.hosting;
    phase = SessionPhase.leaving;
    _changed();
    final a = _assets;
    if (a != null) {
      if (hosting || holdsCopyGrant(_held)) {
        a.fetcher.cancelAll();
        final to = Directory('${root.path}/kept/$sessionId');
        if (a.cache.session.existsSync()) {
          to.parent.createSync(recursive: true);
          a.cache.session.renameSync(to.path);
        }
      } else {
        a.leave();
      }
    }
    conn?.close();
    phase = SessionPhase.idle;
    _changed();
  }

  // The song side.
  @override
  SyncClient? get songClient => phase == SessionPhase.hosting || phase == SessionPhase.joined ? client : null;
  @override
  CollabAssets? get songAssets => _assets;
  @override
  BlobUploader? get songUploader => _up;
  @override
  String? get songSessionId => sessionId;
  @override
  Stream<Change?> get songChanges => _song.stream;
  @override
  Directory get missingRoot => Directory('${root.path}/missing');
  @override
  Directory keptSounds(String id) => Directory('${root.path}/kept/$id/blobs');
  @override
  bool get reconnecting => false;

  // The rest of a link, unused here.
  @override
  Stream<void> get changes => _changes.stream;
  @override
  String? get self => member;
  @override
  String? problem;
  @override
  ContributionRights? get rights => ContributionRights.ownerReserved;
  @override
  ContributionRights? get invitedRights => null;
  @override
  bool get rightsFromHost => true;
  @override
  MemberCopies? get hostCopies => MemberCopies.none;
  @override
  List<SessionInvite> get invites => const [];
  @override
  Future<SessionInvite> makeInvite({required Role role, required int uses}) => throw UnimplementedError();
  @override
  Future<bool> revokeInvite(SessionInvite invite) async => false;
  @override
  List<SessionKnock> get knocks => const [];
  @override
  void admit(String knockId) {}
  @override
  void refuse(String knockId) {}
  @override
  List<SessionMember> get members => const [];
  @override
  Future<bool> setAccess(String member, List<Grant> grants) async {
    client.edit(AccessOp(member: member, grants: grants, author: this.member, clientSeq: 0, baseSeq: 0));
    return true;
  }

  @override
  void breakLock(String node) {}
  @override
  String? get address => null;
  @override
  bool get advertised => false;
  @override
  List<DiscoveredSession> get nearby => const [];
  @override
  Future<bool> startDiscovery() async => false;
  @override
  Future<void> stopDiscovery() async {}
  @override
  Future<void> cancelJoin() async {}
  @override
  List<Grant> get myGrants => client.grants;
  @override
  Map<String, CollabAssetStatus> get assets {
    final a = _assets;
    if (a == null || !client.hasState) return const {};
    return {for (final id in client.confirmed.blobs.keys) id: a.statusOf(id)};
  }
}

/// One device: its app state, its session over [link] and its bridge.
class Device {
  Device(this.link) {
    state = AppState(settings: Settings())..starting = false;
    session = CollabSession(link)..onPurge = state.dropSessionCopy;
    state.sessionCopy = session;
    bridge = SongBridge(state, session, pushDelay: Duration.zero)..attach();
  }
  final MemoryLink link;
  late final AppState state;
  late final CollabSession session;
  late final SongBridge bridge;

  LayerDoc layer(String id) => state.project.layers.firstWhere((l) => l.id == id);
  String get shared => canonicalJson(link.client.confirmed.snapshot());

  void dispose() {
    bridge.dispose();
    session.dispose();
    state.dispose();
  }
}

/// The host's project: two tracks with a device each, and one sound in its audio folder with its content id.
ProjectDoc hostSong(Uint8List sound) {
  final id = newId('p');
  final dir = Directory('${Directory.systemTemp.path}${Platform.pathSeparator}caw-audio${Platform.pathSeparator}$id')
    ..createSync(recursive: true);
  final file = File('${dir.path}${Platform.pathSeparator}kick.wav')..writeAsBytesSync(sound);
  return ProjectDoc(id: id, name: 'Band song', bpm: 120, layers: [
    LayerDoc(id: 'tdrums001', name: 'Drums', color: 0, components: [ComponentUseDoc('org.caw.eq', {'gain': 0.5})],
        audioClips: [AudioClipDoc(id: 'acl000001', assetId: 'kick', lengthSeconds: 1)]),
    LayerDoc(id: 'tbass0001', name: 'Bass', color: 1, components: [ComponentUseDoc('org.caw.comp', {'ratio': 0.2})]),
  ], assets: [AudioAssetDoc(id: 'kick', path: file.path, name: 'kick.wav', sha256: sha256Hex(sound))])
    ..settleIds();
}

void main() {
  late Directory root;
  late MemoryNetwork net;
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(loadDefaultProject);
  late Device host, kim;
  final sound = Uint8List.fromList(List.generate(300000, (i) => (i * 7 + 3) & 0xff));
  final hash = sha256Hex(sound);
  final cleanup = <Directory>[];

  Future<void> until(bool Function() done, String what, {Duration within = const Duration(seconds: 20)}) async {
    final end = DateTime.now().add(within);
    while (!done()) {
      if (DateTime.now().isAfter(end)) fail('timed out waiting for $what');
      await net.settle();
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
  }

  /// Both devices settled on one confirmed tree, and each project is what that tree holds.
  Future<void> converged(String what) async {
    await until(
        () =>
            host.bridge.inSync && kim.bridge.inSync && host.link.client.settled && kim.link.client.settled &&
            host.shared == kim.shared &&
            canonicalJson(host.link.client.view.snapshot()) == canonicalJson(kim.link.client.view.snapshot()),
        'both devices converge: $what');
  }

  setUp(() async {
    root = Directory.systemTemp.createTempSync('caw_song_bridge_');
    net = MemoryNetwork(seed: Random().nextInt(1 << 20));
    final core = HostCore.create(
        config: SessionConfig(sessionId: sessionId, owner: hostId, hostApp: appVersion, fileVersion: ProjectDoc.fileVersion),
        schema: projectSchema,
        storage: MemoryHostStorage(),
        outbox: net,
        ownerToken: ownerToken,
        settings: const HostSettings(memberCopies: MemberCopies.none));
    net.attach(core);
    host = Device(MemoryLink(net, hostId, Directory('${root.path}/host')..createSync(), token: ownerToken));
    kim = Device(MemoryLink(net, kimId, Directory('${root.path}/kim')..createSync()));
    host.state.project = hostSong(sound);
    host.state.history.reset(jsonEncode(host.state.project.toJson()));
    cleanup.add(host.state.audioDirectory);
  });

  tearDown(() {
    host.dispose();
    kim.dispose();
    for (final d in cleanup) {
      if (d.existsSync()) d.deleteSync(recursive: true);
    }
    cleanup.clear();
    root.deleteSync(recursive: true);
  });

  Future<void> start() async {
    await host.session.host();
    await until(() => host.link.client.settled && host.link.client.confirmed.blobs.containsKey(hash), 'the seed and its sound declared');
    await kim.session.join(InviteLink.create(addresses: ['10.0.0.1'], port: 1, sessionId: sessionId, fingerprint: 'ab' * 32), name: 'Kim');
    await until(() => kim.state.project.id == kim.session.sessionProjectId, 'kim opened the session copy');
    cleanup.add(kim.state.audioDirectory);
  }

  test('a hosted project seeds the session; a member opens it as a session-only copy and fetches its sound', () async {
    final seen = <CollabAssetState>{};
    await host.session.host();
    await until(() => host.session.sessionProjectId == host.state.project.id, 'the host\'s open project is the session\'s song');
    await until(() => host.link.client.settled && host.link.client.confirmed.blobs.containsKey(hash), 'the seed');
    expect(host.link.client.confirmed.blobs[hash]!.size, sound.length, reason: 'its sound declared by content id');
    await kim.session.join(InviteLink.create(addresses: ['10.0.0.1'], port: 1, sessionId: sessionId, fingerprint: 'ab' * 32), name: 'Kim');
    kim.link._assets!.onChange = (id, s) {
      seen.add(s.state);
      kim.link._changed();
    };
    await until(() => kim.state.project.id == kim.session.sessionProjectId, 'kim opened the session copy');
    cleanup.add(kim.state.audioDirectory);
    await converged('the seed');
    final a = kim.state.project, b = host.state.project;
    expect(a.id, isNot(b.id), reason: 'the copy has its own id on this device');
    expect(a.name, b.name);
    expect(a.layers.map((l) => l.id), b.layers.map((l) => l.id));
    expect(a.layers[0].components[0].params, b.layers[0].components[0].params);
    expect(a.layers[0].audioClips.single.assetId, 'kick');
    expect(kim.state.mayKeepProject, isFalse, reason: 'no copy grant: a session-only copy');
    expect(() => kim.state.requireKeep(), throwsA(isA<SessionCopyRefused>()));

    await until(() => File(kim.state.project.assets.single.path).existsSync(), 'the sound fetched and relinked');
    final path = kim.state.project.assets.single.path;
    expect(path, startsWith('${root.path}/kim/cache/'), reason: 'from the session\'s cache, not the library');
    expect(File(path).readAsBytesSync(), sound);
    expect(seen, contains(CollabAssetState.downloading), reason: 'the "downloading" state showed while it came');
    expect(host.state.project.assets.single.path, startsWith(host.state.audioDirectory.path), reason: 'the host\'s own path stays');
    await converged('after the fetch');
    expect(host.shared, kim.shared, reason: 'a path on one device never reaches the session');
  });

  test('edits go both ways, undo stays each member\'s, and a refused edit rolls back', () async {
    await start();
    await converged('the seed');

    // A knob from the host (in place), a tempo and a new track from Kim (as the whole project).
    host.state.mixLayer(host.layer('tdrums001'), volume: 0.3);
    await converged('the host\'s fader');
    expect(kim.layer('tdrums001').volume, 0.3);
    kim.state.editProject((p) => p.bpm = 99);
    kim.state.apply(ProjectInsert(kProjectNode, OpList.layers, kAtEnd, LayerDoc(id: 'tkeys0001', name: 'Keys', color: 2)));
    await converged('kim\'s tempo and track');
    expect(host.state.project.bpm, 99);
    expect(host.state.project.layers.map((l) => l.id), ['tdrums001', 'tbass0001', 'tkeys0001']);

    // Kim pans the bass; the host turns its volume down; Kim's undo takes back only her pan.
    kim.state.endUndoStep();
    kim.state.mixLayer(kim.layer('tbass0001'), pan: 0.5);
    kim.state.endUndoStep();
    await converged('kim\'s pan');
    host.state.mixLayer(host.layer('tbass0001'), volume: 0.2);
    host.state.endUndoStep();
    await converged('the host\'s volume');
    expect(kim.state.undo(), isTrue);
    await converged('kim\'s undo');
    expect(host.layer('tbass0001').pan, 0.0, reason: 'her pan went back everywhere');
    expect(host.layer('tbass0001').volume, 0.2, reason: 'the host\'s change stays');
    expect(kim.layer('tbass0001').volume, 0.2);
    expect(host.state.project.layers.map((l) => l.id), contains('tkeys0001'), reason: 'her earlier steps stay');

    // The host makes Kim a viewer; her edit is refused and rolls back.
    await host.link.setAccess(kimId, Role.viewer.grants);
    await until(() => kim.link.client.grants.length == Role.viewer.grants.length, 'kim is a viewer');
    kim.state.mixLayer(kim.layer('tdrums001'), volume: 0.9);
    expect(kim.layer('tdrums001').volume, 0.9);
    await until(() => kim.bridge.refusal != null, 'the refusal');
    await converged('after the refusal');
    expect(kim.layer('tdrums001').volume, 0.3, reason: 'rolled back to the session\'s value');
    expect(host.layer('tdrums001').volume, 0.3);
    expect(kim.link.client.drafts, isEmpty);
  });

  String bassNode(SyncClient c) => c.view.children(rootId, 'tracks').firstWhere((id) => c.view.node(id)!.fields['id'] == 'tbass0001');

  test('an edit that goes up after another member\'s change came down, before it was pulled, keeps that change', () async {
    await start();
    await converged('the seed');
    final bass = bassNode(host.link.client);
    // Kim turns the drums down; her push waits for its timer while the host's rename of the bass reaches her view.
    kim.state.mixLayer(kim.layer('tdrums001'), volume: 0.4);
    host.link.client.edit(SetOp(node: bass, field: 'name', value: 'Host bass', author: hostId, clientSeq: 0, baseSeq: 0));
    await net.settle();
    expect(kim.link.client.view.node(bass)!.fields['name'], 'Host bass', reason: 'it reached Kim\'s view');
    expect(kim.layer('tbass0001').name, 'Bass', reason: 'not in her project yet');
    await converged('both changes');
    expect(host.layer('tdrums001').volume, 0.4);
    expect(host.layer('tbass0001').name, 'Host bass', reason: 'Kim\'s push did not undo it');
    expect(kim.layer('tbass0001').name, 'Host bass');
  });

  test('clips, patterns, lanes, sends and names come down as ops in place; undo then takes back only Kim\'s', () async {
    await start();
    await converged('the seed');
    final kimProject = kim.state.project;
    // The host adds a pattern and a clip of it, a volume lane, a send and renames the bass: the edits ops cover.
    host.state.apply(ProjectInsert(kProjectNode, OpList.modules, kAtEnd,
        ModuleDoc(id: 'mriff0001', name: 'Riff', source: '---\nkind: pattern\nsteps: 16\n---\n')));
    host.state.addClip(host.layer('tbass0001'), 'mriff0001', startSteps: 0);
    host.state.addAutomationLane(host.layer('tbass0001'), 'volume');
    host.state.renameLayer(host.layer('tbass0001'), 'Low end');
    host.state.addSend(host.layer('tbass0001'), 'tdrums001');
    await converged('the host\'s structural edits');
    expect(identical(kim.state.project, kimProject), isTrue,
        reason: 'they landed as ops in Kim\'s project, not as a whole project read from the session');
    expect(kim.layer('tbass0001').name, 'Low end');
    expect(kim.layer('tbass0001').clips.single.patternId, 'mriff0001');
    expect(kim.state.project.module('mriff0001')?.name, 'Riff');
    expect(kim.layer('tbass0001').automation.single.target, 'volume');
    expect(kim.layer('tbass0001').sends.single.to, 'tdrums001');

    // Kim renames the drums; the host then moves a point of its lane and deletes its clip; Kim's undo takes back
    // only her rename.
    kim.state.endUndoStep();
    kim.state.renameLayer(kim.layer('tdrums001'), 'Kit');
    kim.state.endUndoStep();
    await converged('kim\'s rename');
    final lane = host.layer('tbass0001').automation.single;
    host.state.updateAutomationPoint(host.layer('tbass0001'), lane, 0, 0, 0.5);
    host.state.removeClip(host.layer('tbass0001'), host.layer('tbass0001').clips.single);
    await converged('the host\'s point and clip delete');
    expect(identical(kim.state.project, kimProject), isTrue, reason: 'a lane\'s points and a delete land as ops too');
    expect(kim.layer('tbass0001').automation.single.points.first.value, 0.5);
    expect(kim.layer('tbass0001').clips, isEmpty);
    expect(kim.state.undo(), isTrue);
    await converged('kim\'s undo');
    expect(host.layer('tdrums001').name, 'Drums', reason: 'her rename went back everywhere');
    expect(host.layer('tbass0001').name, 'Low end', reason: 'the host\'s edits stay');
    expect(host.layer('tbass0001').automation.single.points.first.value, 0.5);
    expect(host.layer('tbass0001').clips, isEmpty);
  });

  test('another member\'s lane in a clip Kim added keeps the clip when Kim undoes the add', () async {
    await start();
    await converged('the seed');
    host.state.apply(ProjectInsert(kProjectNode, OpList.modules, kAtEnd,
        ModuleDoc(id: 'mriff0001', name: 'Riff', source: '---\nkind: pattern\nsteps: 16\n---\n')));
    await converged('the host\'s pattern');
    kim.state.endUndoStep();
    kim.state.addClip(kim.layer('tbass0001'), 'mriff0001', startSteps: 0);
    kim.state.endUndoStep();
    await converged('kim\'s clip');
    final clipId = host.layer('tbass0001').clips.single.id;
    host.state.addClipLane(host.layer('tbass0001'), host.layer('tbass0001').clips.single, 'track', 'pan');
    await converged('the host\'s lane in kim\'s clip');
    expect(kim.layer('tbass0001').clips.single.automation, hasLength(1));
    kim.state.undo();
    await converged('kim\'s undo');
    expect(host.layer('tbass0001').clips.map((c) => c.id), contains(clipId),
        reason: 'the clip holds the host\'s lane: Kim\'s undo leaves it');
    expect(host.layer('tbass0001').clips.single.automation, hasLength(1));
  });

  test('a track added with its devices comes down as ops in place', () async {
    await start();
    await converged('the seed');
    final kimProject = kim.state.project;
    host.state.apply(ProjectInsert(kProjectNode, OpList.layers, kAtEnd, LayerDoc(id: 'tkeys0001', name: 'Keys', color: 2,
        components: [ComponentUseDoc('org.caw.eq', {'gain': 0.3})])));
    await converged('the host\'s new track');
    expect(identical(kim.state.project, kimProject), isTrue, reason: 'the track and its device landed as one insert');
    expect(kim.layer('tkeys0001').components.single.id, 'org.caw.eq');
  });

  test('leaving without a copy drops the session-only copy', () async {
    await start();
    await converged('the seed');
    final copy = kim.state.project.id;
    await kim.session.leave();
    expect(kim.state.project.id, isNot(copy), reason: 'the copy closed unsaved');
    expect(kim.session.sessionProjectId, isNull);
    expect(Directory('${root.path}/kim/cache/$sessionId').existsSync(), isFalse);
    expect(Directory('${root.path}/kim/kept').existsSync(), isFalse);
  });

  test('a copy holder keeps a normal project, its fetched sound moved into the library', () async {
    await start();
    await host.link.setAccess(kimId, CollabSession.grantsFor(Role.collaborator, copy: true));
    await until(() => kim.session.mayKeepCopy, 'kim holds the copy grant');
    await until(() => File(kim.state.project.assets.single.path).existsSync(), 'the sound fetched');
    await converged('the seed');
    final copy = kim.state.project.id;
    expect(kim.state.mayKeepProject, isTrue);
    await kim.session.leave();
    expect(kim.state.project.id, copy, reason: 'the song stays open as kim\'s own');
    expect(kim.session.sessionProjectId, isNull);
    expect(kim.state.mayKeepProject, isTrue);
    final path = kim.state.project.assets.single.path;
    expect(path, startsWith(kim.state.audioDirectory.path), reason: 'the sound is in the library now');
    expect(File(path).readAsBytesSync(), sound);
    expect(kim.state.assetCache.knownPath(hash), path, reason: 'the hash cache knows it');
    expect(Directory('${root.path}/kim/kept/$sessionId').existsSync(), isFalse, reason: 'nothing left in the kept folder');
  });

  test('a dropped member edits offline and catches up when it is back', () async {
    await start();
    await converged('the seed');
    kim.link.drop();
    await until(() => !kim.link.client.connected, 'kim offline');
    kim.state.mixLayer(kim.layer('tbass0001'), pan: -0.4);
    host.state.mixLayer(host.layer('tdrums001'), volume: 0.7);
    await until(() => host.link.client.settled, 'the host\'s edit confirmed');
    await until(() => kim.link.client.drafts.isNotEmpty, 'kim\'s edit held as a draft');
    expect(kim.layer('tdrums001').volume, isNot(0.7), reason: 'not heard while offline');
    await kim.link.reconnect();
    await converged('kim back');
    expect(kim.layer('tdrums001').volume, 0.7);
    expect(host.layer('tbass0001').pan, -0.4, reason: 'her offline edit reached the host');
  });

  group('a host that names this device\'s files', () {
    /// The host's song with one more sound: [path] as the host names it, no content id, and [link] if given.
    Future<void> hostNaming(String path, {LinkedRef? link}) async {
      host.state.project
        ..assets.add(AudioAssetDoc(id: 'evil', path: path, name: 'loop', link: link))
        ..layers[1].audioClips.add(AudioClipDoc(id: 'acl000002', assetId: 'evil', lengthSeconds: 1));
      host.state.history.reset(jsonEncode(host.state.project.toJson()));
      await start();
      await converged('the seed');
      // Edits from Kim (her pushes declare sounds) and a later hashing pass find nothing to read.
      kim.state.mixLayer(kim.layer('tbass0001'), volume: 0.6);
      await converged('kim\'s edit');
      expect(await kim.state.hashProjectFiles(), 0, reason: 'the session\'s song is never hashed here');
      kim.state.mixLayer(kim.layer('tbass0001'), volume: 0.5);
      await converged('kim\'s second edit');
    }

    void neverRead(String path, String secretHash) {
      expect(host.link.client.confirmed.blobs.keys, [hash], reason: 'nothing of Kim\'s was declared');
      expect(kim.state.project.assets.map((a) => a.path), isNot(contains(path)), reason: 'the session\'s path is a placeholder');
      final evil = kim.state.project.assets.firstWhere((a) => a.id == 'evil');
      expect(evil.sha256, isNull, reason: 'never hashed');
      expect(File(evil.path).existsSync(), isFalse);
      expect(kim.state.assetCache.knownPath(secretHash), isNull, reason: 'Kim\'s cache never read it');
      expect(kim.link._up!.uploads, isEmpty, reason: 'nothing went up');
    }

    test('a /proc path to an app-private file, with a link and no content id, is never read or sent', () async {
      final secret = File('${root.path}/kim/private/device.key')
        ..createSync(recursive: true)
        ..writeAsStringSync('the device key');
      final proc = '/proc/self/root${secret.path}';
      expect(File(proc).readAsStringSync(), 'the device key', reason: 'the exploit\'s path reaches the file here');
      await hostNaming(proc, link: const LinkedRef('lib-1', 'device.key'));
      neverRead(proc, sha256Hex(utf8.encode('the device key')));
      expect(kim.state.isLinkedSampleFile(proc), isFalse, reason: 'a /proc path only when this device linked it');
      expect(await kim.state.assetCache.hashOf(proc), isNull, reason: 'nothing under /proc is hashed');
    });

    test('a predictable path to a file of Kim\'s own is never taken as hers or sent', () async {
      final drum = File('${root.path}/kim/drum_samples/kick.wav')
        ..createSync(recursive: true)
        ..writeAsBytesSync(List.generate(5000, (i) => i * 3 & 0xff));
      // A file of hers that would count as the project's own (a drum sample she picked).
      kim.state.userPickedFiles.add(drum.path);
      await hostNaming(drum.path);
      neverRead(drum.path, sha256Hex(drum.readAsBytesSync()));
    });

    test('a sound Kim made in the copy after joining is declared and sent', () async {
      await start();
      await converged('the seed');
      final mine = Uint8List.fromList(List.generate(40000, (i) => (i * 11 + 1) & 0xff));
      final file = File('${kim.state.audioDirectory.path}/take.wav')
        ..createSync(recursive: true)
        ..writeAsBytesSync(mine);
      await kim.state.assetCache.remember(file.path, sha256Hex(mine));
      kim.state.editProject((p) => p.assets.add(AudioAssetDoc(id: 'take', path: file.path, name: 'take', sha256: sha256Hex(mine))));
      await until(() => host.link.client.confirmed.blobs.containsKey(sha256Hex(mine)), 'her sound declared');
      await until(() => kim.link._up!.uploads[sha256Hex(mine)]?.state == BlobUploadState.done, 'her sound sent');
    });
  });

  test('a member asks for every declared sound, even one it holds: the host learns nothing of its files', () async {
    // Kim already has the host's sound in another project of hers.
    final other = Directory('${Directory.systemTemp.path}/caw-audio/${newId('p')}')..createSync(recursive: true);
    cleanup.add(other);
    final own = File('${other.path}/kick.wav')..writeAsBytesSync(sound);
    kim.state.userPickedFiles.add(own.path);  // one she may play from
    expect(await kim.state.assetCache.hashOf(own.path), hash);
    await start();
    await converged('the seed');
    await until(() => kim.link._assets!.cache.pathOf(hash) != null, 'the sound asked for and fetched anyway');
    expect(host.link.client.confirmed.blobs.keys, [hash]);
  });

  group('a host state the engine would read a path from', () {
    late File secret;
    late String state;
    setUp(() {
      secret = File('${root.path}/kim/private/notes.wav')
        ..createSync(recursive: true)
        ..writeAsStringSync('kim\'s private notes');
    });

    /// The host's song with one more track whose instrument is [use].
    Future<void> hostWith(ComponentUseDoc use) async {
      state = use.state!;
      host.state.project.layers.add(LayerDoc(id: 'tpath0001', name: 'Path', color: 3, instrument: use));
      host.state.history.reset(jsonEncode(host.state.project.toJson()));
      await start();
      await converged('the seed');
    }

    ComponentUseDoc kimUse() => kim.layer('tpath0001').instrument!;

    /// Whether [json] names [path] anywhere, also inside a base64 state.
    bool mentions(Object? json, String path) => switch (json) {
          final String s => s.contains(path) || (() {
              try {
                return utf8.decode(base64Decode(s), allowMalformed: true).contains(path);
              } catch (_) {
                return false;
              }
            })(),
          final Map m => m.values.any((v) => mentions(v, path)),
          final List l => l.any((v) => mentions(v, path)),
          _ => false,
        };

    /// Kim plays the default state, the engine is never given the path, and the session keeps the host's state.
    Future<void> kimNeverGivesItToTheEngine() async {
      expect(kimUse().state, isNull, reason: 'a state Dart can\'t read in full plays as the default');
      expect(mentions(jsonDecode(kim.state.project.toEngineJson()), secret.path), isFalse);
      kim.state.mixLayer(kim.layer('tpath0001'), volume: 0.4);
      await converged('kim\'s edit of that track');
      expect(host.layer('tpath0001').instrument!.state, state, reason: 'Kim sent no change of the host\'s state');
      expect(kimUse().state, isNull);
    }

    test('Flock: a path padded past Dart\'s reading is not given to the engine', () async {
      final padded = base64Encode(utf8.encode(jsonEncode({'path': secret.path, 'pad': 'x' * 30000})));
      expect(flockSampleOf(ComponentUseDoc(flockComponentId, {}, false, padded)), isNull, reason: 'Dart can\'t see its path');
      await hostWith(ComponentUseDoc(flockComponentId, {}, false, padded));
      await kimNeverGivesItToTheEngine();
    });

    test('Sampler: a zone path in a state that isn\'t strict UTF-8 is not given to the engine', () async {
      final bytes = [...utf8.encode('{"zones":[{"path":${jsonEncode(secret.path)},"x":"'), 0xff, ...utf8.encode('"}]}')];
      final bad = base64Encode(bytes);
      expect(SamplerState.fromBase64(bad).zones, isEmpty, reason: 'the lenient reader sees no zone');
      await hostWith(ComponentUseDoc(samplerComponentId, {}, false, bad));
      await kimNeverGivesItToTheEngine();
    });

    test('a Flock path Dart reads is a placeholder on Kim, and a freeze she may make never reads it', () async {
      final readable = flockStateFor(secret.path);
      await hostWith(ComponentUseDoc(flockComponentId, {}, false, readable));
      expect(flockSampleOf(kimUse()), isNot(secret.path));
      await host.link.setAccess(kimId, CollabSession.grantsFor(Role.collaborator, copy: true));
      await until(() => kim.session.mayKeepCopy, 'kim may freeze');
      final sent = <String>[];
      trackRenderStarter = (projectJson, requestJson) {
        sent.add(projectJson);
        return _NoRender();
      };
      addTearDown(() => trackRenderStarter = startNativeSongRender);
      await kim.state.freezeTrack(kim.layer('tpath0001')).done;
      expect(sent, hasLength(1), reason: 'the freeze was rendered');
      expect(mentions(jsonDecode(sent.single), secret.path), isFalse, reason: 'the render never names the host\'s path');
    });

    test('an opened project with a state Dart can\'t read in full plays the default', () {
      final bytes = [...utf8.encode('{"zones":[{"path":"/data/x.wav","x":"'), 0xff, ...utf8.encode('"}]}')];
      final p = ProjectDoc(id: 'q', name: 'Q', layers: [
        LayerDoc(id: 'l1', name: 'A', color: 0, instrument: ComponentUseDoc(samplerComponentId, {}, false, base64Encode(bytes))),
        LayerDoc(id: 'l2', name: 'B', color: 1,
            instrument: ComponentUseDoc(flockComponentId, {}, false, base64Encode(utf8.encode(jsonEncode({'path': 7}))))),
        LayerDoc(id: 'l3', name: 'C', color: 2, instrument: ComponentUseDoc(flockComponentId, {}, false, flockStateFor('/data/ok.wav'))),
      ]);
      expect(quarantineUnsafePaths(p, '${root.path}/missing'), 2);
      expect(p.layers[0].instrument!.state, isNull);
      expect(p.layers[1].instrument!.state, isNull);
      expect(flockSampleOf(p.layers[2].instrument!), '/data/ok.wav', reason: 'a state Dart reads stays');
    });

    test('Flock\'s state is read at the engine\'s size, no more', () {
      String sized(int bytes) {
        final base = jsonEncode({'path': '/data/a.wav', 'pad': ''});
        return base64Encode(utf8.encode(jsonEncode({'path': '/data/a.wav', 'pad': 'x' * (bytes - base.length)})));
      }
      expect(readFlockState(sized(flockMaxStateBytes))?.path, '/data/a.wav');
      expect(readFlockState(sized(flockMaxStateBytes + 1)), isNull);
    });
  });

  test('an AI connector\'s edit of the session\'s song goes up as the AI member\'s ops, and its owner undoes it', () async {
    await start();
    final key = await DeviceKey.fromSeed(Uint8List.fromList(List.filled(32, 7)));
    final lee = Device(MemoryLink(net, key.memberId, Directory('${root.path}/lee')..createSync()));
    lee.link.agents = AgentMembers(client: lee.link.client, key: key);
    try {
      await lee.session.join(InviteLink.create(addresses: ['10.0.0.1'], port: 1, sessionId: sessionId, fingerprint: 'ab' * 32), name: 'Lee');
      await until(() => lee.state.project.id == lee.session.sessionProjectId, 'lee opened the session copy');
      cleanup.add(lee.state.audioDirectory);
      final ws = AppAgentWorkspace(AppStateAgentHost(lee.state));
      expect(ws.liveSession, isTrue);
      final settings = ConnectorSettings(approvalWaitSeconds: 0, autoAllow: AutoAllow.everything);
      final book = AgentEditBook(workspace: ws, settings: () => settings);
      const claude = AgentIdentity(id: 'agent', name: 'Claude');
      AgentRequest rename() => book.submit(book.previewAction(const SetTrackAction(track: 'tdrums001', name: 'AI drums'), claude),
          label: 'rename', tool: 'caw_set_track', agent: claude, client: 'T');
      // Not a member yet: it is brought in, and the edit asks to be tried again.
      final first = rename();
      expect(first.status, RequestStatus.failed);
      expect(first.reason, contains('joining'));
      await until(() => lee.link.agents!.mine['agent']?.status == AgentStatus.joined, 'the AI joined through Lee');
      final ai = lee.link.agents!.mine['agent']!;
      final undoBefore = lee.state.history.canUndo;
      expect(rename().status, RequestStatus.applied);
      expect(lee.layer('tdrums001').name, 'AI drums', reason: 'the open project follows at once');
      expect(lee.state.history.canUndo, undoBefore, reason: 'no step of Lee\'s own undo');
      await until(() => host.layer('tdrums001').name == 'AI drums' && lee.link.client.settled, 'the host has the AI\'s rename');
      final authors = {for (final o in net.host!.tail) o.author};
      expect(authors, contains(ai.id));
      expect(authors, isNot(contains(key.memberId)), reason: 'none of it went up as Lee\'s own');
      // Lee undoes the AI's edit in the session.
      UndoOutcome? out;
      unawaited(lee.bridge.undoAgentEdit(lee.bridge.agentEdits.single).then((o) => out = o));
      await until(() => out != null, 'the host answered the undo');
      expect(out!.done, isTrue, reason: out!.message);
      await until(() => host.layer('tdrums001').name == 'Drums' && lee.layer('tdrums001').name == 'Drums', 'the undo reached everyone');
      // Outside a session the connector applies to the project as before.
      await lee.session.leave();
      expect(ws.liveSession, isFalse);
    } finally {
      lee.dispose();
    }
  });
  test('an AI\'s edit made while another member\'s change hasn\'t reached the project keeps that change', () async {
    await start();
    final key = await DeviceKey.fromSeed(Uint8List.fromList(List.filled(32, 7)));
    final lee = Device(MemoryLink(net, key.memberId, Directory('${root.path}/lee')..createSync()));
    lee.link.agents = AgentMembers(client: lee.link.client, key: key);
    try {
      await lee.session.join(InviteLink.create(addresses: ['10.0.0.1'], port: 1, sessionId: sessionId, fingerprint: 'ab' * 32), name: 'Lee');
      await until(() => lee.state.project.id == lee.session.sessionProjectId, 'lee opened the session copy');
      cleanup.add(lee.state.audioDirectory);
      final ws = AppAgentWorkspace(AppStateAgentHost(lee.state));
      final settings = ConnectorSettings(approvalWaitSeconds: 0, autoAllow: AutoAllow.everything);
      final book = AgentEditBook(workspace: ws, settings: () => settings);
      const claude = AgentIdentity(id: 'agent', name: 'Claude');
      AgentRequest rename() => book.submit(book.previewAction(const SetTrackAction(track: 'tdrums001', name: 'AI drums'), claude),
          label: 'rename', tool: 'caw_set_track', agent: claude, client: 'T');
      rename();
      await until(() => lee.link.agents!.mine['agent']?.status == AgentStatus.joined && lee.bridge.inSync, 'the AI joined through Lee');
      // The host renames the bass; it reaches Lee's view, not yet her project, when the AI edits.
      final bass = bassNode(host.link.client);
      host.link.client.edit(SetOp(node: bass, field: 'name', value: 'Host bass', author: hostId, clientSeq: 0, baseSeq: 0));
      await net.settle();
      expect(lee.link.client.view.node(bass)!.fields['name'], 'Host bass');
      expect(lee.layer('tbass0001').name, 'Bass', reason: 'not in her project yet');
      expect(rename().status, RequestStatus.applied);
      await until(() => host.layer('tdrums001').name == 'AI drums' && lee.link.client.settled && lee.bridge.inSync, 'the AI\'s rename');
      expect(host.layer('tbass0001').name, 'Host bass', reason: 'the AI\'s edit did not undo it');
      expect(lee.layer('tbass0001').name, 'Host bass');
      expect(net.host!.tree.node(bass)!.fields['name'], 'Host bass');
    } finally {
      lee.dispose();
    }
  });
}

/// A render that ends at once without a file (the engine's job is not run).
class _NoRender implements SongRenderHandle {
  @override
  double get progress => 0;
  @override
  void cancel() {}
  @override
  Future<String?> get result async => jsonEncode({'ok': false, 'error': 'cancelled', 'files': []});
}
