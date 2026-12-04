// The song bridge over the real live link on localhost (lib/model/collab/song_bridge.dart, live_link.dart), with fake
// host-service and discovery platforms: a device hosts its open project, a second joins through the knock and opens
// the session's song as a session-only copy with its sound fetched over TLS, edits go both ways, the member's
// connection drops and is made again with the same device key (its offline edit arriving), and leaving drops the
// copy.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:caw/model/app_state.dart';
import 'package:caw/model/audio_clips.dart';
import 'package:caw/model/audio_edit.dart';
import 'package:caw/model/collab/hosting.dart';
import 'package:caw/model/collab/identity.dart';
import 'package:caw/model/collab/link.dart';
import 'package:caw/model/collab/live_link.dart';
import 'package:caw/model/collab/project_tree.dart';
import 'package:caw/model/collab/rights.dart';
import 'package:caw/model/collab/session.dart';
import 'package:caw/model/collab/song_bridge.dart';
import 'package:caw/model/default_project.dart';
import 'package:caw/model/instance_ids.dart';
import 'package:caw/model/project.dart';
import 'package:caw/model/settings.dart';
import 'package:caw_collab/caw_collab.dart';
import 'package:caw_services/sha256.dart';
import 'package:flutter_test/flutter_test.dart';

import 'collab_hosting_test.dart' show FakeDiscovery, FakeService;

Future<void> until(bool Function() f, String what, {Duration within = const Duration(seconds: 30)}) async {
  final end = DateTime.now().add(within);
  while (!f()) {
    if (DateTime.now().isAfter(end)) fail('timed out waiting for $what');
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}

/// One device: its app state, its live session and the bridge between them.
class Device {
  Device(Directory root, String name) {
    final discovery = FakeDiscovery();
    final base = Directory('${root.path}/$name')..createSync();
    link = LiveCollabLink(
      hosting: SessionHosting(service: FakeService(), discovery: discovery, dataDir: Directory('${base.path}/hosted')),
      discovery: discovery,
      identity: () => CollabIdentity.open(base: base),
      cacheRoot: Directory('${base.path}/cache'),
      appVersion: '1.1.4-test',
      reconnectDelays: const [Duration(milliseconds: 100), Duration(milliseconds: 200), Duration(milliseconds: 400)],
    );
    state = AppState(settings: Settings())..starting = false;
    session = CollabSession(link)..onPurge = state.dropSessionCopy;
    state.sessionCopy = session;
    bridge = SongBridge(state, session)..attach();
  }
  late final LiveCollabLink link;
  late final AppState state;
  late final CollabSession session;
  late final SongBridge bridge;

  LayerDoc layer(String id) => state.project.layers.firstWhere((l) => l.id == id);

  /// The open project as the session holds it (no paths, ids or stats of this device).
  String get song => jsonEncode(ProjectTree.fromTree(link.songClient!.view).layers.map((l) => l.toJson()).toList());

  Future<void> dispose() async {
    await session.leave();
    bridge.dispose();
    session.dispose();
    await link.dispose();
    state.dispose();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(loadDefaultProject);
  late Directory root;
  setUp(() => root = Directory.systemTemp.createTempSync('caw_song_live_'));
  tearDown(() => root.deleteSync(recursive: true));

  test('host a project, join it, fetch its sound, edit both ways, drop and reconnect, leave', () async {
    final sound = Uint8List.fromList(List.generate((1 << 20) + 4000, (i) => (i * 13 + 5) & 0xff));
    final hash = sha256Hex(sound);
    final host = Device(root, 'host'), kim = Device(root, 'kim');
    final id = newId('p');
    final audio = Directory('${Directory.systemTemp.path}/caw-audio/$id')..createSync(recursive: true);
    addTearDown(() async {
      await kim.dispose();
      await host.dispose();
      if (audio.existsSync()) audio.deleteSync(recursive: true);
    });
    final file = File('${audio.path}/kick.wav')..writeAsBytesSync(sound);
    host.state.project = ProjectDoc(id: id, name: 'Live song', bpm: 120, layers: [
      LayerDoc(id: 'tdrums001', name: 'Drums', color: 0, components: [ComponentUseDoc('org.caw.eq', {'gain': 0.5})],
          audioClips: [AudioClipDoc(id: 'acl000001', assetId: 'kick', lengthSeconds: 1)]),
      LayerDoc(id: 'tbass0001', name: 'Bass', color: 1),
    ], assets: [AudioAssetDoc(id: 'kick', path: file.path, name: 'kick.wav', sha256: hash)])
      ..settleIds();
    host.state.history.reset(jsonEncode(host.state.project.toJson()));
    expect(host.state.audioDirectory.path, audio.path);

    // Hosting seeds the session with the open project and declares its sound.
    host.session.draft.rights = ContributionRights.ownerReserved;
    await host.session.host();
    await until(() => host.session.sessionProjectId == id, 'the open project is the session\'s song');
    await until(() => host.link.songClient?.confirmed.blobs.containsKey(hash) ?? false, 'the seed and its sound declared');

    // Kim joins through the knock and opens the song as a session-only copy; its sound comes over TLS.
    final invite = InviteLink.parse((await host.link.makeInvite(role: Role.collaborator, uses: 1)).text);
    final joining = kim.session.join(invite, name: 'Kim');
    await until(() => host.link.knocks.isNotEmpty, 'the knock');
    host.link.admit(host.link.knocks.single.id);
    await joining;
    await until(() => kim.state.project.id == kim.session.sessionProjectId, 'kim opened the copy');
    addTearDown(() {
      final d = kim.state.audioDirectory;
      if (d.existsSync()) d.deleteSync(recursive: true);
    });
    expect(kim.state.project.name, 'Live song');
    expect(kim.state.project.layers.map((l) => l.id), ['tdrums001', 'tbass0001']);
    expect(kim.state.mayKeepProject, isFalse, reason: 'all rights reserved: a session-only copy');
    await until(() => File(kim.state.project.assets.single.path).existsSync(), 'the sound fetched');
    expect(File(kim.state.project.assets.single.path).readAsBytesSync(), sound);
    expect(kim.state.project.assets.single.path, contains('${root.path}/kim/cache/'));

    // Edits both ways.
    host.state.mixLayer(host.layer('tdrums001'), volume: 0.25);
    await until(() => kim.layer('tdrums001').volume == 0.25, 'the host\'s fader at kim');
    kim.state.editProject((p) => p.bpm = 101);
    await until(() => host.state.project.bpm == 101, 'kim\'s tempo at the host');
    await until(() => host.bridge.inSync && kim.bridge.inSync && host.song == kim.song, 'one song');

    // Kim's connection drops: it is made again under the same key, and her offline edit arrives.
    kim.link.debugDropConnection();
    await until(() => !kim.link.songClient!.connected, 'kim offline');
    kim.state.mixLayer(kim.layer('tbass0001'), pan: -0.6);
    await until(() => kim.link.songClient!.joined, 'kim reconnected', within: const Duration(seconds: 30));
    expect(kim.session.phase, SessionPhase.joined, reason: 'the session went on');
    await until(() => host.layer('tbass0001').pan == -0.6, 'her offline edit at the host');
    host.state.mixLayer(host.layer('tbass0001'), volume: 0.4);
    await until(() => kim.layer('tbass0001').volume == 0.4, 'the host\'s edit after the reconnect');
    expect(kim.link.problem, isNull);

    // Leaving drops her session-only copy and its sound.
    final copy = kim.state.project.id;
    await kim.session.leave();
    expect(kim.state.project.id, isNot(copy));
    expect(Directory('${root.path}/kim/cache/${invite.sessionId}').existsSync(), isFalse);
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('the reconnect waits come one by one and end; a host\'s refusal ends at once', () {
    final b = ReconnectBackoff(const [Duration(seconds: 1), Duration(seconds: 2)]);
    expect([b.next(), b.next(), b.next()], [const Duration(seconds: 1), const Duration(seconds: 2), null]);
    expect(ReconnectBackoff.ends(Refused.removed), isTrue);
    expect(ReconnectBackoff.ends(Refused.sessionEnded), isTrue);
    expect(ReconnectBackoff.ends(NetJoinError.unreachable), isFalse);
    expect(ReconnectBackoff.ends(null), isFalse, reason: 'a dropped connection is tried again');
  });
}
