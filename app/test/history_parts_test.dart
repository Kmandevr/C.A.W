// G4 and G5 (lib/model/collab/project_ops.dart, lib/model/history.dart): clip add, split and glue, automation lanes
// and points, routing and renames go through the apply(op) seam, so each is an op step of the undo history that
// undoes and redoes the project exactly; the automation screen's own undo keeps op steps too, and an undo after
// another author's ops takes back only this user's.
import 'dart:convert';

import 'package:caw/model/app_state.dart';
import 'package:caw/model/arrange_edit.dart';
import 'package:caw/model/audio_clips.dart';
import 'package:caw/model/audio_edit.dart';
import 'package:caw/model/clip_automation.dart';
import 'package:caw/model/clip_loop_edit.dart';
import 'package:caw/model/collab/project_ops.dart';
import 'package:caw/model/history.dart';
import 'package:caw/model/instance_ids.dart';
import 'package:caw/model/project.dart';
import 'package:caw/model/routing_edit.dart';
import 'package:caw/model/settings.dart';
import 'package:flutter_test/flutter_test.dart';

// A 16-step pattern: a long note from 0 to 8 and a short one at 8.
const _source = '---\nkind: pattern\nname: Riff\nlength: 16\n---\n0 C3 8 1\n8 E3 2 1\n';

ProjectDoc _project() => ProjectDoc(id: 'p', name: 'p', bpm: 120, modules: [
      ModuleDoc(id: 'pat', name: 'Riff', source: _source),
    ], layers: [
      LayerDoc(id: 'a', name: 'Keys', color: 0, volume: 1, clips: [
        ClipDoc(id: 'c1', patternId: 'pat', startSteps: 0, lengthSteps: 16),
        ClipDoc(id: 'c2', patternId: 'pat', startSteps: 32, lengthSteps: 16),
      ], automation: [
        AutomationLaneDoc(target: 'volume', points: [AutomationPointDoc(step: 0, value: 1), AutomationPointDoc(step: 32, value: 1)]),
      ]),
      LayerDoc(id: 'bus', name: 'Bus', color: 1, isFolder: true, busEnabled: true),
      LayerDoc(id: 'au', name: 'Audio', color: 2, audioClips: [AudioClipDoc(id: 'acl1', assetId: 'x', lengthSeconds: 2)]),
    ], assets: [AudioAssetDoc(id: 'x', path: '/nonexistent/x.wav', name: 'x.wav')])
      ..settleIds();

String _json(ProjectDoc p) => jsonEncode(p.toJson());

void main() {
  late AppState s;
  setUp(() {
    s = AppState(settings: Settings());
    s.project = _project();
    s.starting = false;
    s.history.reset(_json(s.project));
  });
  tearDown(() => s.dispose());

  LayerDoc layer(String id) => s.project.layers.firstWhere((l) => l.id == id);
  ClipDoc clip(String id) => s.project.layers.expand((l) => l.clips).firstWhere((c) => c.id == id);

  /// [edit] as one undo step: it must be an op step (no whole project kept), its undo must give back the project
  /// exactly as it was, and its redo the edited project exactly.
  void opStep(String what, void Function() edit) {
    s.endUndoStep();
    final before = _json(s.project);
    edit();
    s.endUndoStep();
    final after = _json(s.project);
    expect(after, isNot(before), reason: '$what changes the project');
    expect(s.history.undoSteps.last, isA<OpStep>(), reason: '$what is kept as ops, not the whole project');
    expect(s.undo(), isTrue, reason: what);
    expect(_json(s.project), before, reason: 'undoing $what gives back the project exactly');
    expect(s.redo(), isTrue, reason: what);
    expect(_json(s.project), after, reason: 'redoing $what gives back the edited project exactly');
  }

  group('each edit is an op step that undoes and redoes exactly', () {
    test('clips added, duplicated, removed, split, glued, pasted and copied', () {
      opStep('a clip added', () => s.addClip(layer('a'), 'pat', startSteps: 64));
      opStep('a linked duplicate', () => s.duplicateClip(layer('a'), clip('c1'), linked: true));
      opStep('a duplicate with its own pattern', () => s.duplicateClip(layer('a'), clip('c1')));
      opStep('a clip removed', () => s.removeClip(layer('a'), clip('c2')));
      opStep('a split', () {
        s.selectClip(layer('a'), clip('c1'));
        s.seekTo(4);
        expect(s.splitClips(), isTrue);
      });
      opStep('a glue', () {
        s.selectClip(layer('a'), layer('a').clips.first);
        s.selectClip(layer('a'), layer('a').clips[1], additive: true);
        expect(s.glueSelected(), isTrue);
      });
      opStep('a duplicate of the selection', () {
        s.selectClip(layer('a'), layer('a').clips.first);
        expect(s.duplicateSelected(), isTrue);
      });
      opStep('the selection deleted', () {
        s.selectClip(layer('a'), layer('a').clips.first);
        expect(s.deleteSelected(), isTrue);
      });
      opStep('a copy and paste', () {
        s.selectClip(layer('a'), layer('a').clips.first);
        expect(s.copySelectedClips(), isTrue);
        expect(s.pasteClips(layer('a'), 96), isTrue);
      });
      opStep('a copy dragged', () {
        final c = layer('a').clips.first;
        s.selectClip(layer('a'), c);
        s.moveSelectedClips(layer('a'), c, layer('a'), 128, copy: true);
      });
      opStep('a clip\'s name and length', () => s.setClipProperties(layer('a'), layer('a').clips.first, name: 'Verse', lengthSteps: 4));
    });

    test('audio clips split, duplicated and removed', () {
      // An undo or redo loads the project anew (its objects are new): each edit looks its track up again.
      opStep('an audio split', () => expect(s.splitAudioClips(4, selectedOnly: false), isTrue));
      opStep('an audio duplicate', () => s.duplicateAudioClip(layer('au'), layer('au').audioClips.first));
      opStep('an audio clip removed', () => s.removeAudioClip(layer('au'), layer('au').audioClips.last));
    });

    test('automation lanes and their points, on tracks and clips', () {
      opStep('a lane added', () => s.addAutomationLane(layer('a'), 'pan'));
      AutomationLaneDoc lane() => layer('a').automation.first;
      opStep('a point added', () => s.addAutomationPoint(layer('a'), lane(), 8, 0.5));
      opStep('a point moved', () => s.updateAutomationPoint(layer('a'), lane(), 1, 10, 0.25));
      opStep('a point removed', () => s.removeAutomationPoint(layer('a'), lane(), 1));
      opStep('a lane removed', () => s.removeAutomationLane(layer('a'), layer('a').automation.last));
      opStep('a clip lane added', () => s.addClipLane(layer('a'), clip('c1'), 'track', 'pan'));
      opStep('a clip lane point added',
          () => s.addClipLanePoint(layer('a'), clip('c1'), clip('c1').automation.single, 4, 0.5));
      opStep('a clip lane removed', () => s.removeClipLane(layer('a'), clip('c1'), clip('c1').automation.single));
    });

    test('routing: an output, sends added and removed, their flags, a new bus with its send', () {
      opStep('an output', () => expect(s.setOutput(layer('a'), 'bus'), isTrue));
      opStep('a send added', () => expect(s.addSend(layer('a'), 'bus'), isNotNull));
      opStep('a send\'s limiter', () => s.setSendLimiter(layer('a'), 0, false));
      opStep('a send removed', () => s.removeSend(layer('a'), 0));
      opStep('a new bus with a send to it', () => s.newFxBus(FxBusKind.values.first, from: layer('a')));
    });

    test('renames of a track, a pattern and a VCA group', () {
      opStep('a track renamed', () => s.renameLayer(layer('a'), '  Lead  '));
      expect(layer('a').name, 'Lead');
      opStep('a pattern renamed', () => s.renameModule('pat', 'Groove'));
      final g = s.createVcaGroup(['a'])!;
      opStep('a VCA group renamed', () => s.renameVcaGroup(g.id, 'Keys group'));
    });
  });

  test('a name over the cap is cut to it, by an edit and by the project reader', () {
    s.renameLayer(layer('a'), 'x' * 2000);
    expect(layer('a').name.length, kMaxNameLength, reason: 'a long name is cut, not dropped');
    s.renameModule('pat', 'y' * 2000);
    expect(s.project.module('pat')!.name.length, kMaxNameLength);
    s.renameLayer(layer('a'), '');
    expect(layer('a').name.length, kMaxNameLength, reason: 'an empty name is still refused');
    final j = s.project.toJson();
    (j['layers'] as List).first['name'] = 'z' * 5000;
    (j['modules'] as List).first['name'] = 'w' * 5000;
    final read = ProjectDoc.fromJson(jsonDecode(jsonEncode(j)) as Map<String, dynamic>);
    expect(read.layers.first.name.length, kMaxNameLength);
    expect(read.modules.first.name.length, kMaxNameLength);
  });

  group('the burst, holds and validity', () {
    test('a drag of a point in one burst is one step, holding the lane\'s points from before it once', () {
      final a = layer('a');
      final lane = a.automation.single;
      final before = _json(s.project);
      for (var i = 1; i <= 20; i++) {
        s.updateAutomationPoint(a, lane, 1, 32.0 + i, i / 20);
      }
      s.endUndoStep();
      final step = s.history.undoSteps.single as OpStep;
      expect(step.ops, hasLength(1), reason: 'later sets of the same lane add nothing to the inverse');
      expect(s.undo(), isTrue);
      expect(_json(s.project), before);
    });

    test('a hold keeps several structural edits one step, and its undo takes all of them back', () {
      final before = _json(s.project);
      s.holdHistory(true);
      s.addClip(layer('a'), 'pat', startSteps: 64);
      s.renameLayer(layer('a'), 'Lead');
      s.addSend(layer('a'), 'bus');
      s.holdHistory(false);
      expect(s.history.undoSteps.single, isA<OpStep>());
      expect(s.undo(), isTrue);
      expect(_json(s.project), before);
    });

    test('a structural edit with a change outside ops in its burst keeps the whole project', () {
      s.addClip(layer('a'), 'pat', startSteps: 64);
      s.editProject((p) => p.bpm = 90);
      s.endUndoStep();
      expect(s.history.undoSteps.single, isA<SnapshotStep>());
    });

    test('every inverse of an op step applies on its own to the project after it', () {
      s.addClip(layer('a'), 'pat', startSteps: 64);
      s.addSend(layer('a'), 'bus');
      s.renameLayer(layer('a'), 'Lead');
      s.endUndoStep();
      final step = s.history.undoSteps.single as OpStep;
      for (final op in step.ops) {
        final copy = ProjectDoc.fromJson(jsonDecode(_json(s.project)) as Map<String, dynamic>);
        expect(copy.applyOp(detachedOp(op)!), isNotNull, reason: '$op applies alone');
      }
    });

    test('the cap counts what an insert holds', () {
      final p = s.project;
      for (var i = 0; i < 20; i++) {
        layer('a').clips.add(ClipDoc(id: 'n$i', patternId: 'pat', name: 'A clip with a name ' * 4));
      }
      final h = ProjectHistory(maxChars: 2000)..reset(_json(p));
      for (var i = 0; i < 20; i++) {
        h.record([p.applyOp(ProjectDelete('n$i'))!]);  // its inverse holds the clip
        h.begin(coarse: false);
        h.settle(_json(p));
      }
      expect(h.undoSteps.length, lessThan(20), reason: 'the oldest steps went past the cap');
      expect(h.undoSteps.fold<int>(0, (n, step) => n + step.size), lessThanOrEqualTo(2000));
    });
  });

  group('the automation screen\'s own undo', () {
    test('keeps op steps: a lane\'s points go back, other edits made since stay', () {
      final a = layer('a');
      final lane = a.automation.single;
      s.beginAutomationGesture();
      s.updateAutomationPoint(a, lane, 1, 40, 0.5);
      s.updateAutomationPoint(a, lane, 1, 44, 0.25);
      s.endAutomationGesture();
      s.renameLayer(a, 'Lead');
      expect(s.canUndoAutomation, isTrue);
      expect(s.undoAutomation(), isTrue);
      expect(lane.points.map((p) => (p.step, p.value)), [(0.0, 1.0), (32.0, 1.0)]);
      expect(a.name, 'Lead', reason: 'only the lane edits are the automation screen\'s');
      expect(s.redoAutomation(), isTrue);
      expect(lane.points.last.step, 44);
    });

    test('another author\'s change of the lane during this user\'s drag skips its undo (the drag\'s epoch is its start)',
        () {
      final a = layer('a');
      final lane = a.automation.single;
      s.beginAutomationGesture();
      s.updateAutomationPoint(a, lane, 1, 40, 0.5);
      s.applyForeignOps([ProjectSet(lane.uid, OpField.points, [AutomationPointDoc(step: 0, value: 0.1)])]);
      s.endAutomationGesture();
      expect(s.undoAutomation(), isFalse, reason: 'undoing the drag would overwrite their points');
      expect(lane.points.single.value, 0.1);
    });

    test('a drag step on a 10,000-point lane keeps every other point as it is: no copies, no sort', () {
      final a = layer('a');
      final lane = a.automation.single;
      lane.points = [for (var i = 0; i < 10000; i++) AutomationPointDoc(step: i * 2.0, value: 0.5)];
      s.endUndoStep();
      final before = List.of(lane.points);
      final watch = Stopwatch()..start();
      s.beginAutomationGesture();
      for (var i = 0; i < 200; i++) {
        s.updateAutomationPoint(a, lane, 5000, 10000.5 + (i % 2) * 0.5, 0.25);
      }
      s.endAutomationGesture();
      watch.stop();
      for (var i = 0; i < lane.points.length; i++) {
        if (i == 5000) continue;
        expect(identical(lane.points[i], before[i]), isTrue, reason: 'point $i is the same object');
      }
      expect(lane.points[5000].value, 0.25);
      expect(watch.elapsedMilliseconds, lessThan(2000), reason: '200 drag steps on 10k points');
      final c = clip('c1');
      final cl = s.addClipLane(layer('a'), c, 'track', 'pan')!;
      s.setLanePoints(cl.uid, [for (var i = 0; i < 10000; i++) AutomationPointDoc(step: i / 1000, value: 0)]);
      final held = List.of(cl.points);
      s.updateClipLanePoint(layer('a'), c, cl, 10, 0.0105, 0.5);
      expect(identical(cl.points[11], held[11]) && identical(cl.points[9999], held[9999]), isTrue);
      expect(cl.points[10].value, 0.5);
    });

    test('a gesture that changed nothing adds no step', () {
      s.beginAutomationGesture();
      s.endAutomationGesture();
      expect(s.canUndoAutomation, isFalse);
    });

    test('another author\'s change of the same lane since skips the step; another lane\'s does not', () {
      final a = layer('a');
      final lane = a.automation.single;
      s.updateAutomationPoint(a, lane, 1, 40, 0.5);
      s.addAutomationLane(a, 'pan');
      final pan = a.automation.last.uid;
      s.applyForeignOps([ProjectSet(lane.uid, OpField.points, [AutomationPointDoc(step: 0, value: 0.1)])]);
      expect(s.undoAutomation(), isTrue, reason: 'they didn\'t touch the pan lane: its add is undone');
      expect(a.automation.map((l) => l.uid), isNot(contains(pan)));
      expect(s.undoAutomation(), isFalse, reason: 'the volume lane\'s step is skipped: they set its points since');
      expect(lane.points.single.value, 0.1, reason: 'their points stay');
    });
  });

  group('another author\'s ops between this user\'s', () {
    test('a clip they added and a lane they edited stay when this user undoes their own clip and rename', () {
      s.addClip(layer('a'), 'pat', startSteps: 64);
      s.endUndoStep();
      final mine = layer('a').clips.last.id;
      s.applyForeignOps([
        ProjectInsert('a', OpList.clips, kAtEnd, ClipDoc(id: 'theirs', patternId: 'pat', startSteps: 80)),
        ProjectSet(layer('a').automation.single.uid, OpField.points, [AutomationPointDoc(step: 0, value: 0.3)]),
      ]);
      s.renameLayer(layer('a'), 'Lead');
      s.endUndoStep();
      expect(s.undo(), isTrue);
      expect(layer('a').name, 'Keys');
      expect(s.undo(), isTrue);
      expect(layer('a').clips.map((c) => c.id), isNot(contains(mine)));
      expect(layer('a').clips.map((c) => c.id), contains('theirs'), reason: 'their clip stays');
      expect(layer('a').automation.single.points.single.value, 0.3, reason: 'their points stay');
    });

    test('a clip this user added and they then renamed is not removed by undo', () {
      s.addClip(layer('a'), 'pat', startSteps: 64);
      s.endUndoStep();
      final mine = layer('a').clips.last.id;
      s.applyForeignOps([ProjectSet(mine, OpField.name, 'Theirs now')]);
      expect(s.undo(), isFalse);
      expect(clip(mine).name, 'Theirs now');
    });

    test('their lane inside a clip this user added keeps the clip when this user undoes the add', () {
      s.addClip(layer('a'), 'pat', startSteps: 64);
      s.endUndoStep();
      final mine = layer('a').clips.last.id;
      s.applyForeignOps([
        ProjectInsert(mine, OpList.automation, kAtEnd,
            ClipAutomationLaneDoc(targetType: 'track', target: 'pan', points: [AutomationPointDoc(step: 0, value: 0.3)])),
      ]);
      expect(s.undo(), isFalse, reason: 'deleting the clip would take their lane with it');
      expect(clip(mine).automation.single.points.single.value, 0.3);
    });

    test('their lane inside a clip this user deleted and undid keeps the clip on redo', () {
      s.removeClip(layer('a'), clip('c1'));
      s.endUndoStep();
      expect(s.undo(), isTrue);
      s.applyForeignOps([
        ProjectInsert('c1', OpList.automation, kAtEnd,
            ClipAutomationLaneDoc(targetType: 'track', target: 'pan', points: [AutomationPointDoc(step: 0, value: 0.3)])),
      ]);
      expect(s.redo(), isFalse, reason: 'deleting the clip again would take their lane with it');
      expect(clip('c1').automation, hasLength(1));
    });

    test('their point edit in a track lane keeps the track this user added', () {
      s.addLayer();
      s.endUndoStep();
      final mine = s.project.layers.last;
      s.addAutomationLane(mine, 'pan');
      s.endUndoStep();
      final laneUid = mine.automation.single.uid;
      expect(s.undo(), isTrue, reason: 'this user\'s own lane add');
      s.redo();
      s.applyForeignOps([ProjectSet(laneUid, OpField.points, [AutomationPointDoc(step: 0, value: 0.3)])]);
      expect(s.undo(), isFalse, reason: 'the lane holds their points now');
      expect(s.project.layers.map((l) => l.id), contains(mine.id));
    });

    test('their delete of a pattern this user renamed skips the rename', () {
      s.renameModule('pat', 'Groove');
      s.endUndoStep();
      s.applyForeignOps([const ProjectDelete('c1'), const ProjectDelete('c2'), const ProjectDelete('pat')]);
      expect(s.undo(), isFalse);
      expect(s.project.module('pat'), isNull);
    });
  });
}
