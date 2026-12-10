// Branches while hosting live (lib/model/app_state/branches.dart, ai/ai_branches.dart) over the in-memory host of
// collab_song_bridge_test.dart: the host's caw_branch create makes a closed snapshot (the live song stays open and
// nothing of the branch reaches the session), opening a branch is refused, a merge lands as the host's ordinary edits
// that the member's copy converges on (a restore with replace, then its undo), and a member can't branch the song.
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:caw/model/ai/ai_branches.dart';
import 'package:caw/model/ai/ai_workspace.dart';
import 'package:caw/model/app_state.dart';
import 'package:caw/model/audio_edit.dart';
import 'package:caw/model/default_project.dart';
import 'package:caw/model/project.dart';
import 'package:caw/model/project_branches.dart';
import 'package:caw/model/storage.dart';
import 'package:caw_collab/caw_collab.dart';
import 'package:caw_collab/mcp.dart';
import 'package:caw_services/sha256.dart';
import 'package:flutter_test/flutter_test.dart';

import 'collab_song_bridge_test.dart'
    show Device, MemoryLink, appVersion, hostId, hostSong, kimId, ownerToken, sessionId;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(loadDefaultProject);
  late Directory root;
  late MemoryNetwork net;
  late Device host, kim;
  final sound = Uint8List.fromList(List.generate(300000, (i) => (i * 11 + 5) & 0xff));
  final hash = sha256Hex(sound);
  final cleanup = <Directory>[];

  Future<void> until(bool Function() done, String what) async {
    final end = DateTime.now().add(const Duration(seconds: 20));
    while (!done()) {
      if (DateTime.now().isAfter(end)) fail('timed out waiting for $what');
      await net.settle();
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
  }

  Future<void> converged(String what) => until(
      () =>
          host.bridge.inSync && kim.bridge.inSync && host.link.client.settled && kim.link.client.settled &&
          host.shared == kim.shared,
      'both devices converge: $what');

  setUp(() async {
    root = Directory.systemTemp.createTempSync('caw_live_branch_');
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
    // The host's song is saved on its device: branches need that.
    final song = hostSong(sound);
    cleanup.add(Directory(File(song.assets.single.path).parent.path));
    final storage = ProjectStorage(Directory('${root.path}/host-projects')..createSync());
    // Its sound in the project's own audio folder, as an import leaves it.
    final audio = storage.audioDirectory(song.id)..createSync(recursive: true);
    final kick = File(song.assets.single.path).copySync('${audio.path}${Platform.pathSeparator}kick.wav');
    song.assets.single.path = kick.path;
    await storage.save(song);
    await storage.setLastOpened(song.id);
    await host.state.openStorage(storage);
    expect(host.state.project.id, song.id);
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
    await until(() => host.link.client.settled && host.link.client.confirmed.blobs.containsKey(hash), 'the seed');
    await kim.session.join(InviteLink.create(addresses: ['10.0.0.1'], port: 1, sessionId: sessionId, fingerprint: 'ab' * 32),
        name: 'Kim');
    await until(() => kim.state.project.id == kim.session.sessionProjectId, 'kim opened the session copy');
    cleanup.add(kim.state.audioDirectory);
    await converged('the seed');
  }

  test('the host snapshots the live song; a restore lands as edits Kim converges on, and so does its undo', () async {
    await start();
    expect(host.state.hostingLiveSong, isTrue);
    expect(kim.state.hostingLiveSong, isFalse);
    expect(host.state.branchBlockedFor(liveSnapshots: true), isNull, reason: 'an AI\'s caw_branch keeps snapshots');
    expect(host.state.branchBlocked, contains('leave the live session'), reason: 'the Branches sheet stays blocked');
    expect(kim.state.branchBlockedFor(liveSnapshots: true), isNotNull, reason: 'a member never branches the host\'s song');

    final drums = host.layer('tdrums001').volume;
    final branches = AppAgentBranches(host.state);
    final made = await branches.branch('create', name: 'before fx');
    expect(made['snapshot'], true);
    expect(made['next'], contains('replace: true'));
    expect(host.state.currentBranch, mainBranch, reason: 'the live song stays open');
    expect(host.shared, isNot(contains('before fx')), reason: 'nothing of a branch reaches the session');
    expect(await host.state.switchBranch('before fx', liveSnapshots: true), AppStateBranches.liveBranchOpenRefused);
    expect(await host.state.createBranch('opened', liveSnapshots: true), AppStateBranches.liveBranchOpenRefused);
    // The sheet's own calls (no snapshots) are refused as before the session's branches existed.
    expect(await host.state.createBranch('opened'), contains('leave the live session'));
    expect(await host.state.switchBranch('before fx'), contains('leave the live session'));
    expect((await host.state.mergeBranchIntoMain('before fx')).$2, contains('leave the live session'));
    expect([for (final b in await host.state.listBranches()) b.name], [mainBranch, 'before fx']);

    // Both edit the live song after the snapshot.
    host.state.mixLayer(host.layer('tdrums001'), volume: 0.3);
    host.state.endUndoStep();
    kim.state.mixLayer(kim.layer('tbass0001'), pan: 0.5);
    kim.state.endUndoStep();
    await converged('the edits after the snapshot');
    expect((host.layer('tbass0001').pan, kim.layer('tdrums001').volume), (0.5, 0.3));

    // A merge without replace would keep the live song and change nothing: refused, naming replace.
    await expectLater(branches.branch('merge', name: 'before fx'),
        throwsA(isA<EditRefused>().having((e) => '$e', 'message', contains('replace: true'))));
    expect((host.layer('tdrums001').volume, kim.layer('tbass0001').pan), (0.3, 0.5));

    // A merge with replace restores the snapshot: Kim's copy gets it as ordinary edits.
    await branches.branch('merge', name: 'before fx', replace: true);
    await converged('the restore');
    expect((host.layer('tdrums001').volume, host.layer('tbass0001').pan), (drums, 0.0));
    expect((kim.layer('tdrums001').volume, kim.layer('tbass0001').pan), (drums, 0.0));
    expect(host.state.currentBranch, mainBranch);
    expect(kim.state.project.branch, isNull);
    expect(host.shared, isNot(contains('before fx')));

    // The restore is one undo step on the host; its undo reaches Kim too.
    expect(host.state.undo(), isTrue);
    await converged('the undone restore');
    expect((kim.layer('tdrums001').volume, kim.layer('tbass0001').pan), (0.3, 0.5));

    expect((await branches.branch('discard', name: 'before fx'))['branches'], hasLength(1));
  });

  test('another project open while hosting is the host\'s own: its branches open as usual', () async {
    await start();
    await host.state.newProject();
    expect(host.state.project.id, isNot(host.session.sessionProjectId));
    expect(host.state.hostingLiveSong, isFalse);
    expect(host.state.branchBlocked, isNull);
    final made = await AppAgentBranches(host.state).branch('create', name: 'idea');
    expect(made['snapshot'], isNull);
    expect(host.state.currentBranch, 'idea');
    expect(host.shared, isNot(contains('idea')));
  });

  test('a member\'s edit that arrives just before a restore: both sides converge, the restore lands', () async {
    await start();
    final drums = host.layer('tdrums001').volume;
    final branches = AppAgentBranches(host.state);
    await branches.branch('create', name: 'snap');
    host.state.mixLayer(host.layer('tdrums001'), volume: 0.3);
    host.state.endUndoStep();
    await converged('the host\'s edit');
    // Kim's edit is on its way (not settled) as the host restores.
    kim.state.mixLayer(kim.layer('tbass0001'), pan: 0.5);
    kim.state.endUndoStep();
    await branches.branch('merge', name: 'snap', replace: true);
    await converged('the restore with an edit in flight');
    expect((host.layer('tdrums001').volume, kim.layer('tdrums001').volume), (drums, drums));
    expect(host.layer('tbass0001').pan, kim.layer('tbass0001').pan);
  });

  test('a batch of several parameters of one device, from an AI on a member, lands whole in the session', () async {
    await start();
    final key = await DeviceKey.fromSeed(Uint8List.fromList(List.filled(32, 7)));
    final lee = Device(MemoryLink(net, key.memberId, Directory('${root.path}/lee')..createSync()));
    lee.link.agents = AgentMembers(client: lee.link.client, key: key);
    try {
      await lee.session.join(InviteLink.create(addresses: ['10.0.0.1'], port: 1, sessionId: sessionId, fingerprint: 'ab' * 32),
          name: 'Lee');
      await until(() => lee.state.project.id == lee.session.sessionProjectId, 'lee opened the session copy');
      cleanup.add(lee.state.audioDirectory);
      final ws = AppAgentWorkspace(AppStateAgentHost(lee.state));
      final settings = ConnectorSettings(approvalWaitSeconds: 0, autoAllow: AutoAllow.everything);
      final tools = CawAgentTools(workspace: ws, book: AgentEditBook(workspace: ws, settings: () => settings),
          settings: () => settings, agent: const AgentIdentity(id: 'agent', name: 'Claude'));
      const caller = McpCaller(clientName: 'Test', protocolVersion: '2026-07-28');
      final eq = lee.layer('tdrums001').components.single.uid, comp = lee.layer('tbass0001').components.single.uid;
      Map<String, Object?> step(String d, String p, num v) => {'tool': 'caw_set_parameter', 'args': {'device': d, 'param': p, 'value': v}};
      Future<ToolResult> batch(List<Map<String, Object?>> steps) => tools.call('caw_batch', {'steps': steps}, caller);
      await batch([step(eq, 'freq', 100)]);  // brings the AI in
      await until(() => lee.link.agents!.mine['agent']?.status == AgentStatus.joined && lee.bridge.inSync, 'the AI joined');
      final r = await batch([step(eq, 'freq', 450), step(eq, 'q', 4), step(eq, 'gain', 0.25), step(comp, 'attack', 0.1),
        step(comp, 'ratio', 0.6)]);
      expect(r.structured?['status'], 'applied', reason: r.text);
      await until(() => lee.link.client.settled && host.link.client.settled && lee.bridge.inSync && host.bridge.inSync,
          'the batch reached the host');
      for (final d in [host, lee]) {
        expect(d.layer('tdrums001').components.single.params, {'gain': 0.25, 'freq': 450.0, 'q': 4.0});
        expect(d.layer('tbass0001').components.single.params, {'ratio': 0.6, 'attack': 0.1});
      }
      final again = await batch([step(eq, 'q', 2), step(eq, 'gain', 0.75)]);
      expect(again.structured?['status'], 'applied', reason: again.text);
      await until(() => lee.link.client.settled && host.link.client.settled && host.bridge.inSync, 'the second batch');
      expect(host.layer('tdrums001').components.single.params, {'gain': 0.75, 'freq': 450.0, 'q': 2.0});
    } finally {
      lee.dispose();
    }
  });
}
