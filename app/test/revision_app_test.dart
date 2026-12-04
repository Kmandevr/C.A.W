// The app's revisions: each settled edit, undo and redo goes in the project's log, a crash before the save recovers
// it, activity makes automatic checkpoints, and a restore is a new change that can be undone.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'package:caw/model/app_state.dart';
import 'package:caw/model/audio_clips.dart' show AudioAssetDoc;
import 'package:caw/model/project.dart';
import 'package:caw/model/revision_log.dart';
import 'package:caw/model/settings.dart';
import 'package:caw/model/storage.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late DateTime now;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('caw-revisions-app-');
    now = DateTime(2026, 12, 3, 12);
  });

  tearDown(() async {
    if (await root.exists()) await root.delete(recursive: true);
  });

  /// An app opened on project `p`, saving only when told (so a "crash" leaves the file as it was opened).
  Future<(AppState, ProjectStorage)> open() async {
    final storage = ProjectStorage(root);
    await storage.save(ProjectDoc(id: 'p', name: 'Song', bpm: 120, layers: [LayerDoc(id: 'l', name: 'Lead', color: 0)]));
    await storage.setLastOpened('p');
    final s = AppState(settings: Settings()..autosaveMs = 30000, wallClock: () => now);
    addTearDown(s.dispose);
    await s.openStorage(storage);
    return (s, storage);
  }

  Future<void> settled(AppState s) async {
    final deadline = DateTime.now().add(const Duration(seconds: 20));
    while (s.history.open && DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    expect(s.history.open, isFalse);
  }

  test('settled edits, undo and redo are revisions, and a crash before the save recovers the newest', () async {
    final (s, storage) = await open();
    s.editProject((p) => p.bpm = 150);
    await settled(s);
    s.editProject((p) => p.bpm = 160);
    await settled(s);
    expect(s.undo(), isTrue);
    expect(s.redo(), isTrue);
    expect(s.undo(), isTrue);
    await storage.revisionsWritten();
    final revs = await storage.revisions('p');
    expect([for (final r in revs) (r.seq, r.kind)],
        [(1, 'edit'), (2, 'edit'), (3, 'undo'), (4, 'redo'), (5, 'undo')]);
    expect(revs.first.at, now.toUtc());
    // The app dies before its autosave: the file still holds 120, the log the undo's 150.
    expect((await ProjectStorage(root).load('p'))!.bpm, 150);
    await s.flush();
  });

  test('activity makes an automatic checkpoint every five minutes', () async {
    final (s, storage) = await open();
    s.editProject((p) => p.bpm = 130);
    await settled(s);
    await s.flush();
    expect(await storage.listRestorePoints('p'), isEmpty, reason: 'opening is not activity');
    now = now.add(const Duration(minutes: 5));
    s.editProject((p) => p.bpm = 140);
    await settled(s);
    now = now.add(const Duration(minutes: 1));
    s.editProject((p) => p.bpm = 145);
    await settled(s);
    await s.flush();
    final points = await storage.listRestorePoints('p');
    expect(points, hasLength(1));
    expect((points.single.kind, points.single.seq), (CheckpointKind.auto, 2));
    expect((await storage.loadRestorePoint('p', points.single.id))!.bpm, 140);
  });

  test('a restore is a new change: checkpointed first, logged, and undone like any edit', () async {
    final (s, storage) = await open();
    expect(await s.createRestorePoint(), isTrue);
    final point = (await storage.listRestorePoints('p')).single;
    s.editProject((p) => p.bpm = 150);
    await settled(s);
    final undoSteps = s.history.undoSteps.length;

    expect(await s.restoreProjectVersion(point.id), isTrue);
    expect(s.project.bpm, 120);
    expect(s.history.undoSteps.length, undoSteps + 1, reason: 'the restore is one more step; nothing was removed');
    final kinds = [for (final x in await storage.listRestorePoints('p')) x.kind];
    expect(kinds, containsAll([CheckpointKind.manual, CheckpointKind.preRestore]));
    final last = (await storage.revisions('p')).last;
    expect((last.kind, last.label), (RevisionLog.restore, point.id));
    expect(await storage.loadRestorePoint('p', (await storage.listRestorePoints('p')).first.id),
        isA<ProjectDoc>().having((p) => p.bpm, 'bpm', 150), reason: 'where it stood before is kept');

    expect(s.undo(), isTrue);
    expect(s.project.bpm, 150);
    await s.flush();
    expect((await ProjectStorage(root).load('p'))!.bpm, 150);
  });

  test('a restored checkpoint is opened as a project is: unsafe paths become missing files', () async {
    final (s, storage) = await open();
    // A checkpoint written raw (as one before an update is, from the file) naming a device path.
    final raw = ProjectDoc(id: 'p', name: 'Song', bpm: 100, layers: [LayerDoc(id: 'l', name: 'Lead', color: 0)],
        assets: [AudioAssetDoc(id: 'a', path: '/dev/zero', name: 'zero')]);
    final id = await storage.createRestorePoint(raw, kind: CheckpointKind.preUpdate);
    expect(await s.restoreProjectVersion(id), isTrue);
    expect(s.project.bpm, 100);
    expect(s.project.assets.single.path, isNot('/dev/zero'));
    expect(s.project.assets.single.path, contains('missing'));
    await s.flush();
  });

  test('a restore keeps the content ids this device gave since, and logs them', () async {
    final storage = ProjectStorage(root);
    final dir = storage.audioDirectory('p')..createSync(recursive: true);
    final wav = File('${dir.path}${Platform.pathSeparator}loop.wav')..writeAsBytesSync(List.generate(900, (i) => i * 7 & 255));
    final plain = ProjectDoc(id: 'p', name: 'Song', bpm: 120, layers: [LayerDoc(id: 'l', name: 'Lead', color: 0)],
        assets: [AudioAssetDoc(id: 'a', path: wav.path, name: 'loop')]);
    await storage.save(plain);
    final point = await storage.createRestorePoint(plain);  // from before the ids
    await storage.setLastOpened('p');
    final s = AppState(settings: Settings()..autosaveMs = 30000, wallClock: () => now);
    addTearDown(s.dispose);
    await s.openStorage(storage);
    await s.hashProjectFiles();
    final sha = s.project.assets.single.sha256;
    expect(sha, isNotNull);
    s.editProject((p) => p.bpm = 150);
    await settled(s);

    expect(await s.restoreProjectVersion(point), isTrue);
    expect(s.project.bpm, 120);
    expect(s.project.assets.single.sha256, sha, reason: 'bookkeeping is no edit: a restore keeps it');
    await storage.revisionsWritten();
    // The restore's revision holds them: a crash now recovers the project with its ids.
    expect((await ProjectStorage(root).load('p'))!.assets.single.sha256, sha);
    await s.flush();
  });
}
