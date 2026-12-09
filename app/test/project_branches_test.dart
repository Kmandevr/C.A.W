// Local branches (owner, 2026-12-09): create, switch, merge into main (replace and by track, with conflicts and a
// restore point of main first), discard, undo of a merge, old projects as main, and the branch kept out of the tree.
import 'dart:io';

import 'package:caw/model/app_state.dart';
import 'package:caw/model/collab/project_tree.dart';
import 'package:caw/model/project.dart';
import 'package:caw/model/project_branches.dart';
import 'package:caw/model/revision_log.dart';
import 'package:caw/model/settings.dart';
import 'package:caw/model/storage.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  setUp(() async => root = await Directory.systemTemp.createTemp('caw-branches-'));
  tearDown(() async {
    if (await root.exists()) await root.delete(recursive: true);
  });

  Future<(AppState, ProjectStorage)> open() async {
    final storage = ProjectStorage(root);
    await storage.save(ProjectDoc(id: 'p', name: 'Song', bpm: 120, layers: [
      LayerDoc(id: 'a', name: 'Drums', color: 0),
      LayerDoc(id: 'b', name: 'Bass', color: 1),
    ]));
    await storage.setLastOpened('p');
    final s = AppState(settings: Settings()..autosaveMs = 30000);
    addTearDown(s.dispose);
    await s.openStorage(storage);
    return (s, storage);
  }

  LayerDoc track(AppState s, String id) => s.project.layers.firstWhere((l) => l.id == id);

  test('an old project is on main, and the branch field stays out of the shared tree', () async {
    final (s, _) = await open();
    expect(s.currentBranch, mainBranch);
    expect([for (final b in await s.listBranches()) (b.name, b.current)], [(mainBranch, true)]);
    final doc = ProjectDoc.fromJson({...s.project.toJson(), 'branch': 'idea'});
    expect(doc.branch, 'idea');
    final tree = ProjectTree.toTree(doc);
    expect(ProjectTree.fromTree(tree, local: s.project, id: 'p').branch, isNull, reason: 'the local branch decides');
    expect(ProjectTree.fromTree(tree, local: doc, id: 'p').branch, 'idea');
    expect(ProjectTree.toTree(doc).node('root')!.fields.containsKey('branch'), isFalse);
  });

  test('create opens the branch; switch keeps each side; discard returns to main', () async {
    final (s, storage) = await open();
    expect(await s.createBranch('Wild idea'), isNull);
    expect(s.currentBranch, 'Wild idea');
    expect(await s.createBranch('wild idea'), contains('already'));
    expect(await s.createBranch('main'), isNotNull);
    s.editProject((p) => p.bpm = 170);
    expect(await s.switchBranch(mainBranch), isNull);
    expect(s.project.bpm, 120);
    expect(s.currentBranch, mainBranch);
    expect(await s.switchBranch('Wild idea'), isNull);
    expect(s.project.bpm, 170);
    await s.flush();
    expect((await storage.load('p'))!.branch, 'Wild idea', reason: 'the file says which branch it holds');
    expect(await s.discardBranch('Wild idea'), isNull);
    expect(s.currentBranch, mainBranch);
    expect(s.project.bpm, 120);
    expect([for (final b in await s.listBranches()) b.name], [mainBranch]);
  });

  test('merge with main unchanged replaces main, keeps a restore point, and undoes in one step', () async {
    final (s, storage) = await open();
    await s.createBranch('idea');
    s.editProject((p) {
      p.bpm = 90;
      p.layers.add(LayerDoc(id: 'c', name: 'Pad', color: 2));
    });
    final (merge, why) = await s.mergeBranchIntoMain('idea');
    expect(why, isNull);
    expect(merge!.replaced, isTrue);
    expect(s.currentBranch, mainBranch);
    expect(s.project.bpm, 90);
    expect(s.project.layers.map((l) => l.id), ['a', 'b', 'c']);
    final points = await storage.listRestorePoints('p');
    expect(points.first.kind, CheckpointKind.preRestore);
    expect(points.first.label, 'Before merging idea');
    expect((await storage.loadRestorePoint('p', points.first.id))!.bpm, 120);
    // Merged from the branch, one undo goes back to before the merge: on the branch as it was.
    expect(s.undo(), isTrue);
    expect((s.currentBranch, s.project.bpm), ('idea', 90));
    // Merged from main, one undo gives main back.
    await s.switchBranch(mainBranch);
    await s.mergeBranchIntoMain('idea');
    expect(s.undo(), isTrue);
    expect((s.currentBranch, s.project.bpm, s.project.layers.length), (mainBranch, 120, 2));
    expect([for (final b in await s.listBranches()) b.name], [mainBranch, 'idea'], reason: 'the branch stays');
  });

  test('when both sides changed, merge goes by track and lists the conflicts', () async {
    final (s, _) = await open();
    await s.createBranch('idea');
    s.editProject((p) {
      track(s, 'a').volume = 0.3;  // only the branch
      track(s, 'b').pan = -0.5;    // both: a conflict
    });
    await s.switchBranch(mainBranch);
    s.editProject((p) {
      track(s, 'b').pan = 0.5;
      p.layers.add(LayerDoc(id: 'm', name: 'Main only', color: 3));
      p.key = 'C major';
    });
    final (merge, why) = await s.mergeBranchIntoMain('idea');
    expect(why, isNull);
    expect(merge!.replaced, isFalse);
    expect(track(s, 'a').volume, 0.3);
    expect(track(s, 'b').pan, -0.5, reason: 'a conflict takes the branch\'s version');
    expect(track(s, 'm').name, 'Main only');
    expect(s.project.key, 'C major');
    expect(merge.conflicts, ['track "Bass"']);
    expect(merge.fromBranch, contains('track "Drums"'));
    expect(merge.fromMain, containsAll(['track "Main only"', 'the song\'s key']));
  });

  test('replace takes the branch whole even when main changed', () async {
    final (s, _) = await open();
    await s.createBranch('idea');
    await s.switchBranch(mainBranch);
    s.editProject((p) => p.layers.add(LayerDoc(id: 'm', name: 'Main only', color: 3)));
    final (merge, _) = await s.mergeBranchIntoMain('idea', replace: true);
    expect(merge!.replaced, isTrue);
    expect(s.project.layers.map((l) => l.id), ['a', 'b']);
  });

  test('mergeBranch keeps main\'s bookkeeping and deletions on one side', () {
    final base = {'id': 'p', 'name': 'S', 'layers': [{'id': 'a', 'name': 'A'}, {'id': 'b', 'name': 'B'}]};
    final main = {'id': 'p', 'name': 'S', 'time_spent_s': 50, 'layers': [{'id': 'a', 'name': 'A'}]};
    final branch = {'id': 'p', 'name': 'S', 'time_spent_s': 10, 'branch': 'x',
      'layers': [{'id': 'a', 'name': 'A2'}, {'id': 'b', 'name': 'B'}]};
    final m = mergeBranch(base: base, main: main, branch: branch);
    expect(m.json['layers'], [{'id': 'a', 'name': 'A2'}]);
    expect(m.json['time_spent_s'], 50);
    expect(m.json.containsKey('branch'), isFalse);
  });

  test('a branch name is checked', () {
    expect(ProjectBranchStore.nameProblem('ok name-1'), isNull);
    expect(ProjectBranchStore.nameProblem('../x'), isNotNull);
    expect(ProjectBranchStore.nameProblem('Main'), isNotNull);
    expect(ProjectBranchStore.nameProblem('a' * 40), isNotNull);
  });
}
