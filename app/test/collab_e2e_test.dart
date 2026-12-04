// Live collaboration end to end: the real standalone host (packages/caw_collab/bin/caw_host.dart) as a subprocess over
// a temp data dir and a free port, and two headless devices (the owner, and a member invited through the host's
// `--invite` link) that each edit a ProjectDoc through ProjectDocOps.applyOp and send the change to the host over the
// pinned TLS WebSocket. They converge on concurrent edits, an undo undoes only its maker's change, a member without
// the grant is refused and nothing diverges, a blob goes up and comes down hash-checked, presence is seen, a client
// that dropped catches up, and the host is killed (SIGKILL) and restarted from its data dir.
//
// The host is started with `dart run caw_collab:caw_host`, or with the compiled program named by CAW_HOST_EXE. Every
// wait is a condition with a deadline (`until`), never a bare delay.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:caw/model/collab/project_ops.dart';
import 'package:caw/model/collab/project_tree.dart';
import 'package:caw/model/instance_ids.dart';
import 'package:caw/model/project.dart';
import 'package:caw_collab/caw_collab.dart';
import 'package:caw_services/sha256.dart';
import 'package:flutter_test/flutter_test.dart';

const sessionId = 'band';
const appVersion = '1.1.6';
const ownerToken = 'e2e-owner-token-0123456789abcdefghij';
const password = 'e2e-session-password';

/// Waits for [done], checking every 10 ms, and fails with [what] at the deadline.
Future<void> until(bool Function() done, String what, {Duration within = const Duration(seconds: 20)}) async {
  final end = DateTime.now().add(within);
  while (!done()) {
    if (DateTime.now().isAfter(end)) fail('timed out after ${within.inSeconds}s waiting for $what');
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

Future<int> freePort() async {
  final s = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  final p = s.port;
  await s.close();
  return p;
}

/// One run of the caw_host program.
class HostProcess {
  HostProcess._(this.process) {
    process.stdout.transform(utf8.decoder).transform(const LineSplitter()).listen(out.add);
    process.stderr.transform(utf8.decoder).transform(const LineSplitter()).listen(err.add);
    exit = process.exitCode;
  }
  final Process process;
  final out = <String>[], err = <String>[];
  late final Future<int> exit;
  bool _exited = false;

  static Future<HostProcess> start(List<String> args) async {
    final exe = Platform.environment['CAW_HOST_EXE'];
    final Process p;
    if (exe != null && exe.isNotEmpty) {
      p = await Process.start(exe, args);
    } else {
      final root = Platform.environment['FLUTTER_ROOT'];
      final dart = root != null && File('$root/bin/dart').existsSync() ? '$root/bin/dart' : 'dart';
      p = await Process.start(dart, ['run', 'caw_collab:caw_host', ...args], workingDirectory: Directory.current.path);
    }
    final h = HostProcess._(p);
    unawaited(h.exit.then((_) => h._exited = true));
    return h;
  }

  /// The JSON log events seen so far.
  List<Map<String, Object?>> get events => [
        for (final l in out)
          if (l.startsWith('{')) (jsonDecode(l) as Map).cast<String, Object?>(),
      ];

  bool saw(String event) => events.any((e) => e['event'] == event);

  Future<void> waitFor(String event) async {
    await until(() => saw(event) || _exited, 'the host log event $event (stderr: ${err.join(' | ')})');
    if (!saw(event)) fail('the host exited before $event (stderr: ${err.join(' | ')})');
  }

  /// The invite link the host printed to stderr (after it logged `host_started`).
  Future<InviteLink> waitInvite() async {
    await until(() => err.any((l) => l.contains('invite for session')), 'the invite link on stderr (${err.join(' | ')})');
    return invite;
  }

  InviteLink get invite {
    final line = err.lastWhere((l) => l.contains('invite for session'), orElse: () => '');
    final at = line.indexOf('caw://');
    if (at < 0) fail('the host printed no invite link (stderr: ${err.join(' | ')})');
    return InviteLink.parse(line.substring(at).trim());
  }

  Future<int> kill(ProcessSignal signal) {
    if (!_exited) process.kill(signal);
    return exit.timeout(const Duration(seconds: 20));
  }
}

/// The member-side bridge from a ProjectDoc to the session's tree: the doc changes through [ProjectDocOps.applyOp]
/// (the same edits the app makes), and [push] sends what differs between it and the member's view as ops. [pull]
/// takes the view (confirmed ops and this member's own pending ones) as the doc again. Both run in one turn of the
/// event loop, so the view never moves between them.
class Device {
  Device(this.label, this.key, this.fingerprint, this.port, {this.invite}) {
    client = SyncClient.create(
        schema: projectSchema,
        member: key.memberId,
        store: MemoryClientStore(),
        version: VersionInfo(
            appVersion: appVersion,
            format: ProjectFormat(fileVersion: ProjectDoc.fileVersion, schemaHash: projectSchema.hash),
            protocol: collabProtocol),
        token: invite == null ? ownerToken : null,
        invite: invite);
    client.onSideMessage = (m) {
      if (m is PresenceNotice) presenceView.apply(m);
      uploader.receive(m);
      fetcher?.receive(m);
    };
    uploader = BlobUploader(send: client.sendSide, minIntervalMs: 0);
    _ticker = Timer.periodic(const Duration(milliseconds: 100), (_) {
      client.tick();
      uploader.tick();
      fetcher?.tick();
    });
  }

  final String label;
  final DeviceKey key;
  final String fingerprint;
  final int port;
  final String? invite;
  late final SyncClient client;
  ProjectDoc? _doc;
  ProjectDoc get doc => _doc!;
  set doc(ProjectDoc d) => _doc = d;
  NetClientLink? link;
  late final Timer _ticker;
  final presenceView = PresenceView(knobLiveMs: 60000);
  final presenceSender = PresenceSender(minIntervalMs: 0);
  late final BlobUploader uploader;
  BlobFetcher? fetcher;
  SessionBlobCache? cache;

  String get id => key.memberId;

  /// Connects (a first connection with the invite knocks and waits to be admitted); returns once joined.
  Future<void> connect() async {
    link = await NetClientLink.connect(
        addresses: ['127.0.0.1'], port: port, sessionId: sessionId, fingerprint: fingerprint, key: key, client: client,
        inviteSecret: client.joined ? null : invite);
    await until(() => client.joined && client.hasState, '$label joined');
  }

  /// Ends the connection and waits until the client knows.
  Future<void> disconnect() async {
    link?.close();
    await until(() => !client.connected, '$label disconnected');
  }

  /// The doc as the member's view holds it.
  void pull() => doc = ProjectTree.fromTree(client.view, local: _doc);

  /// Sends the doc's difference from the view; returns how many ops.
  int push() {
    final ops = diff(client.view, ProjectTree.toTree(doc), id);
    for (final op in ops) {
      client.edit(op);
    }
    return ops.length;
  }

  /// Applies [project ops] to the current doc and sends the change. Returns the inverses (an undo applies them).
  List<ProjectOp?> edit(List<ProjectOp> ops, {void Function(ProjectDoc doc)? direct}) {
    pull();
    final inverses = [for (final op in ops) doc.applyOp(op)];
    direct?.call(doc);
    push();
    return inverses;
  }

  /// Undoes [inverses] (as [edit] returned them, last first).
  void undo(List<ProjectOp?> inverses) {
    pull();
    for (final inv in inverses.reversed) {
      if (inv != null) doc.applyOp(inv);
    }
    push();
  }

  bool get quiet => client.settled && client.joined;

  /// The project as the confirmed tree holds it (no view-only fields), canonical.
  String get confirmed => canonicalJson(client.confirmed.snapshot());

  /// This member's presence message, if there is one to send.
  bool sendPresence() {
    final m = presenceSender.next(client.epoch);
    return m != null && client.sendSide((_) => m);
  }

  void dispose() {
    _ticker.cancel();
    link?.close();
  }
}

/// The project [doc] holds, as a file would save it without the view-only fields (the order of its lists counts).
String savedOf(ProjectDoc doc) => jsonEncode(ProjectTree.fromTree(ProjectTree.toTree(doc)).toJson());

/// The ops that turn [view] into [want] (two trees of the project schema): sets for the fields that differ, inserts
/// for nodes view lacks (a new node last in its list, its subtree with the keys [want] gave it), deletes for nodes
/// [want] lacks. Parents come before their children.
List<Op> diff(CollabTree view, CollabTree want, String author) {
  final ops = <Op>[];
  Op header(Op Function(String author, int cs, int base) make) => make(author, 0, 0);
  void insertTree(String id, String parent, String list, String key) {
    final n = want.node(id)!;
    ops.add(header((a, c, b) => InsertOp(
        parent: parent, list: list, node: id, key: key, kind: n.kind, fields: n.fields, author: a, clientSeq: c, baseSeq: b)));
    for (final l in projectSchema.kinds[n.kind]!.lists.keys) {
      for (final child in want.children(id, l)) {
        insertTree(child, id, l, want.node(child)!.key);
      }
    }
  }

  void walk(String id) {
    final w = want.node(id)!, h = view.node(id)!;
    for (final f in {...w.fields.keys, ...h.fields.keys}) {
      if (canonicalJson(w.fields[f]) != canonicalJson(h.fields[f])) {
        ops.add(header((a, c, b) => SetOp(node: id, field: f, value: w.fields[f], author: a, clientSeq: c, baseSeq: b)));
      }
    }
    for (final l in projectSchema.kinds[w.kind]!.lists.keys) {
      final have = view.children(id, l), wanted = want.children(id, l);
      for (final c in have) {
        if (!wanted.contains(c)) ops.add(header((a, cs, b) => DeleteOp(node: c, author: a, clientSeq: cs, baseSeq: b)));
      }
      String? last = have.isEmpty ? null : view.node(have.last)!.key;
      for (final c in wanted) {
        if (view.node(c) == null) {
          last = FractionalKeys.between(last, null);
          insertTree(c, id, l, last);
        } else {
          walk(c);
        }
      }
    }
  }

  walk(rootId);
  return ops;
}

/// The project with one track: a drums track with a device, a clip and a pattern.
ProjectDoc seedProject() {
  final p = ProjectDoc(id: 'e2e', name: 'E2E', bpm: 120, modules: [
    ModuleDoc(id: 'pmain0001', name: 'Main', source: '---\nkind: pattern\n---\n0 C2 1 1\n'),
    ModuleDoc(id: 'pside0001', name: 'Side', source: '---\nkind: pattern\n---\n0 D2 1 1\n'),
  ], layers: [
    LayerDoc(
        id: 'tdrums001', name: 'Drums', color: 0, components: [ComponentUseDoc('org.caw.eq', {'gain': 0.5})],
        clips: [ClipDoc(id: 'cintro001', patternId: 'pmain0001', startSteps: 0, lengthSteps: 16)]),
  ]);
  p.settleIds();
  return p;
}

LayerDoc newTrack(String id, String name, String clipId) => LayerDoc(
    id: id, name: name, color: 1, components: [ComponentUseDoc('org.caw.eq', {'gain': 0.25})],
    clips: [ClipDoc(id: clipId, patternId: 'pmain0001', startSteps: 16, lengthSteps: 16)]);

void main() {
  late Directory dir;
  final hosts = <HostProcess>[];
  final devices = <Device>[];

  setUp(() => dir = Directory.systemTemp.createTempSync('caw_e2e_'));
  tearDown(() async {
    for (final d in devices) {
      d.dispose();
    }
    devices.clear();
    for (final h in hosts) {
      await h.kill(ProcessSignal.sigkill).catchError((Object _) => 0);
    }
    hosts.clear();
    if (dir.existsSync()) dir.deleteSync(recursive: true);
  });

  test('a real caw_host and two headless devices: concurrent edits, undo, permissions, blobs, presence, reconnect and a host restart',
      timeout: const Timeout(Duration(minutes: 4)), () async {
    // ---- The host: a config over a temp data dir, a free port, a private session with a password.
    final ownerKey = await DeviceKey.generate(), beaKey = await DeviceKey.generate();
    final port = await freePort();
    File('${dir.path}/owner.token').writeAsStringSync('$ownerToken\n');
    File('${dir.path}/session.password').writeAsStringSync('$password\n');
    final config = '${dir.path}/host.json';
    final data = '${dir.path}/data';
    File(config).writeAsStringSync(jsonEncode({
      'dataDir': data,
      'appVersion': appVersion,
      'bind': '127.0.0.1',
      'port': port,
      'sessions': [
        {
          'id': sessionId,
          'owner': ownerKey.memberId,
          'fileVersion': ProjectDoc.fileVersion,
          'lobby': 'private',
          'ownerTokenFile': '${dir.path}/owner.token',
          'passwordFile': '${dir.path}/session.password',
        },
      ],
    }));
    final args = ['--config', config, '--invite'];

    final host = await HostProcess.start(args);
    hosts.add(host);
    await host.waitFor('host_started');
    final invite = await host.waitInvite();
    final identity = HostCertificate.fromJson(jsonDecode(File('$data/host_identity.json').readAsStringSync()));
    expect(invite.fingerprint, identity.fingerprint, reason: 'the invite carries the identity file\'s fingerprint');
    expect(invite.port, port);
    expect(invite.sessionId, sessionId);

    // A second program on the same data dir is refused by the lock file; the first is unharmed.
    final second = await HostProcess.start(['--config', config]);
    expect(await second.exit.timeout(const Duration(seconds: 30)), 2, reason: second.err.join('\n'));
    expect(second.err.join('\n'), contains('another caw_host is using the data dir'));

    // ---- Two devices: the owner joins with its token; Bea knocks with the invite and is admitted.
    final owner = Device('owner', ownerKey, identity.fingerprint, port);
    final bea = Device('bea', beaKey, identity.fingerprint, port, invite: invite.secret);
    devices.addAll([owner, bea]);
    await owner.connect();
    owner.doc = seedProject();
    expect(owner.push(), greaterThan(10), reason: 'the whole project goes up as ops');
    await until(() => owner.quiet, 'the seed confirmed');

    var knocked = false;
    final joined = NetClientLink.join(invite, key: beaKey, client: bea.client, onKnocking: () => knocked = true);
    bea.link = await joined;
    await until(() => bea.client.joined && bea.client.hasState, 'bea joined');
    expect(knocked, isTrue, reason: 'a newcomer with an invite knocks first');
    expect(bea.client.grants.map((g) => g.toJson()), Role.collaborator.grants.map((g) => g.toJson()));
    bea.pull();
    expect(savedOf(bea.doc), savedOf(owner.doc),
        reason: 'the invited device got the owner\'s project');

    /// Both settle on the same confirmed tree and the same project.
    Future<void> converged(String what) async {
      await until(
          () => owner.quiet && bea.quiet && owner.client.confirmedSeq == bea.client.confirmedSeq && owner.confirmed == bea.confirmed,
          'both devices converge: $what');
      owner.pull();
      bea.pull();
      final a = savedOf(owner.doc), b = savedOf(bea.doc), c = jsonEncode(ProjectTree.fromTree(owner.client.confirmed).toJson());
      expect(a, b, reason: 'the two ProjectDocs hold the same project: $what');
      expect(a, c, reason: 'and it is the confirmed tree\'s project: $what');
    }

    // ---- Concurrent edits: tracks, clips, knobs, text and one field both write.
    final ownerDevice = owner.doc.layers[0].components[0].uid;
    owner.edit([
      ProjectInsert(kProjectNode, OpList.layers, kAtEnd, newTrack('tbass0001', 'Bass', 'cbass0001')),
      ProjectSet(ownerDevice, OpField.param('gain'), 0.8),
    ], direct: (d) {
      d.modules[0].source = '---\nkind: pattern\n---\n0 C2 1 1\n2 E2 1 1\n';
      d.bpm = 124;
    });
    bea.edit([
      ProjectInsert(kProjectNode, OpList.layers, kAtEnd, newTrack('tlead0001', 'Lead', 'clead0001')),
      ProjectSet('tdrums001', OpField.volume, 0.6),
    ], direct: (d) {
      d.modules[1].source = '---\nkind: pattern\n---\n0 D2 1 1\n3 F2 1 1\n';
      d.layers[0].clips.add(ClipDoc(id: 'cbea00001', patternId: 'pside0001', startSteps: 16, lengthSteps: 8));
      d.bpm = 90;
    });
    await converged('concurrent tracks, clips, knobs, text and a shared field');
    expect(owner.doc.layers.map((l) => l.id).toSet(), {'tdrums001', 'tbass0001', 'tlead0001'});
    expect(owner.doc.layers[0].clips.map((c) => c.id).toSet(), {'cintro001', 'cbea00001'});
    expect(owner.doc.layers[0].components[0].params['gain'], 0.8);
    expect(owner.doc.layers[0].volume, 0.6);
    expect(owner.doc.modules[0].source, contains(RegExp(r'2\s+E2')));
    expect(owner.doc.modules[1].source, contains(RegExp(r'3\s+F2')));
    expect(owner.doc.bpm, anyOf(124, 90), reason: 'a field both wrote ends as one of the two, the same on both devices');

    // ---- Undo undoes only its maker's change: Bea turns a knob and adds a track; the owner changes things around them.
    final beaUndo = bea.edit([
      ProjectSet(ownerDevice, OpField.param('gain'), 0.1),
      ProjectInsert(kProjectNode, OpList.layers, kAtEnd, newTrack('tpads0001', 'Pads', 'cpads0001')),
    ]);
    owner.edit([ProjectSet('tbass0001', OpField.pan, -0.5)]);
    await converged('bea\'s knob and track, the owner\'s pan');
    expect(owner.doc.layers[0].components[0].params['gain'], 0.1);
    expect(owner.doc.layers.map((l) => l.id), contains('tpads0001'));
    bea.undo(beaUndo);
    await converged('bea\'s undo');
    expect(owner.doc.layers[0].components[0].params['gain'], 0.8, reason: 'the knob is back to the owner\'s value');
    expect(owner.doc.layers.map((l) => l.id), isNot(contains('tpads0001')), reason: 'bea\'s track is gone');
    expect(owner.doc.layers.firstWhere((l) => l.id == 'tbass0001').pan, -0.5, reason: 'the owner\'s change stays');

    // ---- Permissions: the owner takes Bea's edit rights; her edit is refused and nothing diverges.
    owner.client.edit(AccessOp(member: bea.id, grants: Role.viewer.grants, author: owner.id, clientSeq: 0, baseSeq: 0));
    await until(() => owner.quiet && bea.client.grants.length == Role.viewer.grants.length, 'bea is a viewer');
    final before = owner.confirmed;
    bea.edit([ProjectSet('tdrums001', OpField.volume, 0.05)]);
    bea.client.edit(AccessOp(member: bea.id, grants: Role.owner.grants, author: bea.id, clientSeq: 0, baseSeq: 0));
    await until(() => bea.client.drafts.length == 2, 'both of bea\'s edits refused by the host');
    expect(bea.client.drafts.map((c) => c.reason).toSet(), {HostReject.permission});
    expect(owner.confirmed, before, reason: 'the host\'s tree did not change');
    expect(bea.confirmed, before, reason: 'bea\'s confirmed tree did not change either');
    expect(bea.client.grants.length, Role.viewer.grants.length, reason: 'she did not grant herself anything');
    bea.client.discardDrafts();
    await converged('after the refused edits were discarded');
    expect(bea.doc.layers[0].volume, 0.6);
    owner.client.edit(AccessOp(member: bea.id, grants: Role.collaborator.grants, author: owner.id, clientSeq: 0, baseSeq: 0));
    await until(() => owner.quiet && bea.client.grants.length == Role.collaborator.grants.length, 'bea is a collaborator again');
    bea.edit([ProjectSet('tdrums001', OpField.volume, 0.7)]);
    await converged('bea edits again');
    expect(owner.doc.layers[0].volume, 0.7);

    // ---- A blob: Bea uploads a file that crosses a chunk boundary; the owner fetches it and the hash checks.
    final bytes = Uint8List.fromList(List.generate((1 << 20) + 5000, (i) => (i * 31 + 7) & 0xff));
    final hash = sha256Hex(bytes);
    bea.client.edit(BlobOp(hash: hash, size: bytes.length, format: 'wav', author: bea.id, clientSeq: 0, baseSeq: 0));
    await until(() => bea.quiet && owner.client.confirmed.blobs.containsKey(hash), 'the blob declared');
    final up = bea.uploader.upload(hash, bytes.length, (o, n) => Uint8List.sublistView(bytes, o, o + n));
    await until(() => up.state == BlobUploadState.done, 'the upload done (${up.state}, ${up.reason})');
    owner.cache = SessionBlobCache.forSession(Directory('${dir.path}/blobcache')..createSync(), sessionId);
    owner.fetcher = BlobFetcher(cache: owner.cache!, send: owner.client.sendSide, minIntervalMs: 0);
    final get = owner.fetcher!.request(hash, bytes.length);
    await until(() => get.state == BlobFetchState.done, 'the fetch done (${get.state}, ${get.reason})');
    final path = owner.cache!.pathOf(hash);
    expect(path, isNotNull);
    expect(sha256Hex(File(path!).readAsBytesSync()), hash, reason: 'the fetched file is the uploaded one');

    // ---- Presence: Bea's name, selection and a live knob are seen by the owner.
    bea.presenceSender
      ..setAvatar('Bea')
      ..select(['tbass0001'])
      ..knob(ownerDevice, 'gain', 0.33);
    expect(bea.sendPresence(), isTrue);
    await until(() => owner.presenceView.members[bea.id]?.avatar?.name == 'Bea', 'bea\'s presence at the owner');
    final seen = owner.presenceView.members[bea.id]!;
    expect(seen.selection, ['tbass0001']);
    expect(owner.presenceView.liveValue(ownerDevice, 'gain'), (bea.id, 0.33));
    expect(owner.presenceView.selecting('tbass0001'), [bea.id]);

    // ---- A dropped client catches up: Bea is offline while the owner edits, and edits herself (held as drafts).
    await bea.disconnect();
    owner.edit([
      ProjectInsert(kProjectNode, OpList.layers, kAtEnd, newTrack('tkeys0001', 'Keys', 'ckeys0001')),
      ProjectSet('tbass0001', OpField.volume, 0.4),
    ]);
    await until(() => owner.quiet, 'the owner\'s edits confirmed while bea is away');
    bea.edit([ProjectSet('tlead0001', OpField.pan, 0.3)]);
    bea.client.publishDrafts();
    expect(bea.client.confirmed.node('tkeys0001'), isNull, reason: 'bea has not heard of the track yet');
    bea.link = null;
    await bea.connect();
    await converged('bea reconnected and caught up');
    expect(bea.doc.layers.map((l) => l.id), contains('tkeys0001'));
    expect(owner.doc.layers.firstWhere((l) => l.id == 'tlead0001').pan, 0.3, reason: 'her offline edit reached the owner');

    // ---- The host is killed (no clean shutdown) and restarted from its data dir; both reconnect and converge.
    final seqBefore = owner.client.confirmedSeq;
    final stateBefore = owner.confirmed;
    expect(await host.kill(ProcessSignal.sigkill), isNot(0));
    await until(() => !owner.client.connected && !bea.client.connected, 'both devices see the host gone');
    bea.edit([ProjectSet('tdrums001', OpField.pan, -0.2)]);
    owner.edit([ProjectSet('tbass0001', OpField.volume, 0.45)]);
    final host2 = await HostProcess.start(['--config', config]);
    hosts.add(host2);
    await host2.waitFor('host_started');
    final recovered = host2.events.firstWhere((e) => e['event'] == 'session_recovered', orElse: () => const {});
    expect(recovered['seq'], seqBefore, reason: 'every confirmed op survived the kill');
    expect(HostCertificate.fromJson(jsonDecode(File('$data/host_identity.json').readAsStringSync())).fingerprint, identity.fingerprint,
        reason: 'the same identity, so the pins hold');
    owner.link = null;
    await owner.connect();
    bea.link = null;
    await bea.connect();
    owner.client.publishDrafts();
    bea.client.publishDrafts();
    await converged('after the host restart');
    expect(owner.doc.layers[0].pan, -0.2, reason: 'the edit made while the host was down arrived');
    expect(owner.doc.layers.firstWhere((l) => l.id == 'tbass0001').volume, 0.45);
    expect(owner.confirmed, isNot(stateBefore));
    // The restarted host holds the same project: a blob declared before is still there, and the log holds no secret.
    expect(owner.client.confirmed.blobs.containsKey(hash), isTrue);
    for (final line in [...host.out, ...host.err.where((l) => !l.contains('invite for session')), ...host2.out, ...host2.err]) {
      expect(line, isNot(contains(ownerToken)));
      expect(line, isNot(contains(password)));
      expect(line, isNot(contains(invite.secret)));
    }
    expect(await host2.kill(ProcessSignal.sigterm), 0, reason: 'a SIGTERM stops the restarted host cleanly');
    expect(host2.saw('host_stopped'), isTrue);
  });
}
