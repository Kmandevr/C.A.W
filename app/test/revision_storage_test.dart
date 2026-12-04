// The revision log on disk: appends, the saved revision, crash recovery, torn tails, compaction, checkpoints and
// the log going with its project to the trash and back, and on delete.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'package:caw/model/audio_clips.dart' show AudioAssetDoc, sessionPathNames;
import 'package:caw/model/project.dart';
import 'package:caw/model/project_library.dart';
import 'package:caw/model/revision_log.dart';
import 'package:caw/model/storage.dart';

void main() {
  late Directory root;
  late ProjectStorage storage;
  final sep = Platform.pathSeparator;
  File file(String name) => File('${root.path}$sep$name');

  setUp(() async {
    root = await Directory.systemTemp.createTemp('caw-revision-log-');
    storage = ProjectStorage(root);
  });

  tearDown(() async {
    await storage.revisionsWritten();
    if (await root.exists()) await root.delete(recursive: true);
  });

  ProjectDoc song({double bpm = 120}) =>
      ProjectDoc(id: 'song', name: 'Song', bpm: bpm, layers: [LayerDoc(id: 'l', name: 'Lead', color: 0)]);
  String text(ProjectDoc p) => jsonEncode(p.toJson());

  test('revisions append in order with their kind and author, and the file records the newest it holds', () async {
    final p = song();
    await storage.save(p);
    expect(jsonDecode(await file('song.json').readAsString()), isNot(contains(ProjectStorage.revisionKey)),
        reason: 'a project with no revisions saves as before');
    p.bpm = 130;
    expect(storage.appendRevision('song', text(p), author: 'kim'), 1);
    p.bpm = 140;
    expect(storage.appendRevision('song', text(p), kind: RevisionLog.undo), 2);
    await storage.save(p);
    await storage.revisionsWritten();
    final saved = await file('song.json').readAsString();
    expect(saved, startsWith('{"${ProjectStorage.revisionKey}":2,'));
    final revs = await storage.revisions('song');
    expect([for (final r in revs) (r.seq, r.kind, r.author)], [(1, 'edit', 'kim'), (2, 'undo', null)]);
    expect((await ProjectStorage(root).load('song'))!.bpm, 140);
  });

  test('a crash after a revision but before the save recovers it from the log', () async {
    final p = song();
    await storage.save(p);
    storage.appendRevision('song', text(p..bpm = 150));
    storage.appendRevision('song', text(p..bpm = 160));
    await storage.revisionsWritten(); // the app dies here: the file still says 120
    final fresh = ProjectStorage(root);
    final back = await fresh.load('song');
    expect(back!.bpm, 160);
    expect(fresh.revisionOf('song'), 2);
    // The next save writes the recovered project, and a later load reads it from the file alone.
    await fresh.save(back);
    expect(jsonDecode(await file('song.json').readAsString())['bpm'], 160);
    expect((await ProjectStorage(root).load('song'))!.bpm, 160);
    // New revisions carry on from the log's numbers.
    expect(fresh.appendRevision('song', text(back..bpm = 170)), 3);
    await fresh.revisionsWritten(); // before tearDown deletes the folder
  });

  test('a project file that no longer reads is recovered from its log\'s newest state', () async {
    final p = song();
    await storage.save(p);
    storage.appendRevision('song', text(p..bpm = 150));
    await storage.save(p);
    await storage.revisionsWritten();
    await file('song.json').writeAsString('{"id":"song","na');  // torn by a failing disk or another program
    final fresh = ProjectStorage(root);
    final back = await fresh.load('song');
    expect(back?.bpm, 150);
    await fresh.save(back!);
    expect((await ProjectStorage(root).load('song'))!.bpm, 150, reason: 'the next save writes the file again');
    // With no log to recover from, a damaged file still loads as nothing, as before.
    await file('song.json').writeAsString('junk');
    await file('song.log').delete();
    expect(await ProjectStorage(root).load('song'), isNull);
  });

  test('revisions the file already holds are not replayed over newer edits', () async {
    final p = song();
    await storage.save(p);
    storage.appendRevision('song', text(p..bpm = 150));
    p.bpm = 155; // an edit still in its burst when the save ran
    await storage.save(p);
    await storage.revisionsWritten();
    expect((await ProjectStorage(root).load('song'))!.bpm, 155);
  });

  test('reading the open project while its revisions are still being written never reuses or cuts one', () async {
    final p = song()..name = 'x' * (200 << 10);
    await storage.save(p);
    for (var round = 0; round < 5; round++) {
      storage.appendRevision('song', text(p..bpm = 100.0 + round));
      await storage.load('song'); // as backing up every project does, while the append is on its way
      storage.appendRevision('song', text(p..bpm = 200.0 + round));
    }
    await storage.revisionsWritten();
    expect([for (final r in await storage.revisions('song')) r.seq], [for (var i = 1; i <= 10; i++) i]);
    expect((await ProjectStorage(root).load('song'))!.bpm, 204);
  });

  test('a torn tail costs only the torn revision, and the next append cuts it', () async {
    final p = song();
    await storage.save(p);
    storage.appendRevision('song', text(p..bpm = 150));
    storage.appendRevision('song', text(p..bpm = 160));
    await storage.revisionsWritten();
    final log = file('song.log');
    final bytes = await log.readAsBytes();
    await log.writeAsBytes(bytes.sublist(0, bytes.length - 7));
    final fresh = ProjectStorage(root);
    expect((await fresh.load('song'))!.bpm, 150);
    expect(fresh.appendRevision('song', text(p..bpm = 165)), 2);
    await fresh.revisionsWritten();
    final revs = await fresh.revisions('song');
    expect([for (final r in revs) r.seq], [1, 2]);
    expect((await ProjectStorage(root).load('song'))!.bpm, 165);
  });

  test('a damaged record (CRC mismatch) or a junk log never fails a load', () async {
    final p = song();
    await storage.save(p);
    storage.appendRevision('song', text(p..bpm = 150));
    await storage.revisionsWritten();
    final log = file('song.log');
    final damaged = (await log.readAsString()).replaceFirst('"bpm":150', '"bpm":151');
    await log.writeAsString(damaged);
    expect((await ProjectStorage(root).load('song'))!.bpm, 120, reason: 'the damaged revision is not trusted');
    await log.writeAsBytes(List.generate(5000, (i) => i * 7 % 256));
    expect((await ProjectStorage(root).load('song'))!.bpm, 120);
    // Another project's log under this name is ignored, and the next append starts this project's own.
    await log.writeAsBytes(RevisionLog.frame(RevisionLog.headJson('other')));
    final fresh = ProjectStorage(root);
    expect((await fresh.load('song'))!.bpm, 120);
    fresh.appendRevision('song', text(p..bpm = 175));
    await fresh.revisionsWritten();
    expect((await ProjectStorage(root).load('song'))!.bpm, 175);
  });

  test('a big log is compacted after a save, keeping every revision and dropping saved states', () async {
    final p = song()..name = 'x' * (300 << 10);
    await storage.save(p);
    for (var i = 1; i <= 5; i++) {
      storage.appendRevision('song', text(p..bpm = 100.0 + i));
    }
    await storage.revisionsWritten();
    expect(await file('song.log').length(), greaterThan(RevisionLog.compactBytes));
    await storage.save(p);
    await storage.revisionsWritten();
    expect(await file('song.log').length(), lessThan(10 << 10));
    expect([for (final r in await storage.revisions('song')) r.seq], [1, 2, 3, 4, 5]);
    expect((await ProjectStorage(root).load('song'))!.bpm, 105);
  });

  testWidgets('waiting for the log from another zone than the storage was made in never hangs', (tester) async {
    final made = ProjectStorage(root); // made in the test's fake-clock zone, as a widget test's app does
    await tester.runAsync(() async {
      await made.save(song());
      await made.revisionsWritten().timeout(const Duration(seconds: 20));
      made.appendRevision('song', text(song(bpm: 130)));
      await made.revisionsWritten().timeout(const Duration(seconds: 20));
      await made.revisionsWritten().timeout(const Duration(seconds: 20));
    });
    expect(await tester.runAsync(() => made.revisions('song')), hasLength(1));
  });

  test('a project with no file gets no log (trashed or deleted meanwhile)', () async {
    storage.appendRevision('ghost', '{"id":"ghost"}');
    await storage.revisionsWritten();
    expect(await file('ghost.log').exists(), isFalse);
  });

  test('restore points record the revision, kind, author and label, and are listed with them', () async {
    final p = song();
    await storage.save(p);
    storage.appendRevision('song', text(p..bpm = 130));
    final manual = await storage.createRestorePoint(p, author: 'kim', label: 'Before the bridge');
    final auto = await storage.createRestorePoint(p, kind: CheckpointKind.auto, json: text(p..bpm = 135));
    expect(auto, endsWith('_auto'));
    final points = await storage.listRestorePoints('song');
    expect([for (final x in points) x.id], [auto, manual]);
    expect((points.last.seq, points.last.kind, points.last.author, points.last.label),
        (1, CheckpointKind.manual, 'kim', 'Before the bridge'));
    expect(points.first.kind, CheckpointKind.auto);
    expect((await storage.loadRestorePoint('song', auto))!.bpm, 135);
    expect((await storage.loadRestorePoint('song', manual))!.bpm, 130);
    expect(await storage.loadRestorePoint('song', '${manual}_x/'), isNull);
  });

  test('a checkpoint records the revision of the state it holds, not a later one', () async {
    final p = song();
    await storage.save(p);
    final first = storage.appendRevision('song', text(p..bpm = 130));
    final state = text(p);
    final made = storage.createRestorePoint(p, json: state);  // its writes still to come
    storage.appendRevision('song', text(p..bpm = 140));
    final later = storage.createRestorePoint(p, json: state, seq: first);  // made later, of the earlier state
    storage.appendRevision('song', text(p..bpm = 150));
    final ids = [await made, await later];
    final points = {for (final x in await storage.listRestorePoints('song')) x.id: x.seq};
    expect(points, {ids[0]: 1, ids[1]: 1});
  });

  test('a checkpoint names a session handle by what it stands for, as a save does', () async {
    sessionPathNames['/proc/self/fd/57'] = '/caw-linked/lf1/Pads/Warm.wav';
    addTearDown(sessionPathNames.clear);
    final p = song()..assets.add(AudioAssetDoc(id: 'a', path: '/proc/self/fd/57', name: 'Warm'));
    final made = await storage.createRestorePoint(p);
    final viaText = await storage.createRestorePoint(p, kind: CheckpointKind.auto, json: text(p));
    final dir = '${root.path}${sep}restore-points${sep}song$sep';
    for (final id in [made, viaText]) {
      final saved = await File('$dir$id.json').readAsString();
      expect(saved, isNot(contains('/proc/self/fd/57')), reason: id);
      expect(saved, contains('/caw-linked/lf1/Pads/Warm.wav'), reason: id);
    }
  });

  test('automatic checkpoints are thinned by age and do not count against the manual ones kept', () async {
    final p = song();
    final now = DateTime(2026, 12, 3, 12);
    for (var i = 0; i < 3; i++) {
      await storage.createRestorePoint(p, keep: 2, now: now.subtract(Duration(minutes: 10 - i)));
    }
    // Two automatic ones in the same hour a few hours ago: the newer stays; one from last week stays too.
    await storage.createRestorePoint(p, kind: CheckpointKind.auto, now: DateTime(2026, 12, 3, 8, 10));
    await storage.createRestorePoint(p, kind: CheckpointKind.auto, now: DateTime(2026, 12, 3, 8, 40));
    await storage.createRestorePoint(p, kind: CheckpointKind.sessionEnd, now: DateTime(2026, 11, 26, 9));
    await storage.createRestorePoint(p, kind: CheckpointKind.auto, now: now);
    final points = await storage.listRestorePoints('song');
    expect(points.where((x) => x.kind == CheckpointKind.manual), hasLength(2));
    expect(points.where((x) => x.kind.thinned), hasLength(3));
  });

  test('the trash waits for revisions on their way, and none lands in the projects folder after it', () async {
    final p = song()..name = 'x' * (2 << 20);  // framed on another isolate: still on its way when Delete runs
    await storage.save(p);
    storage.appendRevision('song', text(p..bpm = 150));
    final batch = await storage.library.trash(['song']);
    storage.appendRevision('song', text(p..bpm = 160));  // a settle right after
    await storage.revisionsWritten();
    expect(await file('song.log').exists(), isFalse);
    expect(await storage.library.restore(batch), 1);
    expect([for (final r in await storage.revisions('song')) r.seq], [1], reason: 'the first went with it; the second had nowhere to go');
    expect((await ProjectStorage(root).load('song'))!.bpm, 150);
    storage.appendRevision('song', text(p..bpm = 170));  // back again: its revisions go on
    await storage.revisionsWritten();
    expect([for (final r in await storage.revisions('song')) r.seq], [1, 3]);
  });

  test('the log goes to the trash and back with its project, counts in its size, and is never a project', () async {
    final p = song();
    await storage.save(p);
    storage.appendRevision('song', text(p..bpm = 150));
    await storage.revisionsWritten();
    final library = ProjectLibrary(root);
    final metas = await library.refresh();
    expect(metas.map((m) => m.id), ['song']);
    expect(metas.single.bytes,
        await file('song.json').length() + await file('song.view.json').length() + await file('song.log').length());
    final batch = await library.trash(['song']);
    expect(await file('song.log').exists(), isFalse);
    expect(await library.restore(batch), 1);
    expect(await file('song.log').exists(), isTrue);
    expect((await ProjectStorage(root).load('song'))!.bpm, 150, reason: 'its unsaved revision came back with it');
    await storage.delete('song');
    expect(await file('song.log').exists(), isFalse);
  });
}
