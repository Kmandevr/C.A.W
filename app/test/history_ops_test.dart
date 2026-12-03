// Tests op-based undo (lib/model/history.dart): a burst of ops keeps their inverses, any other edit keeps the whole
// project, and with a simulated second author (ops applied between this user's) undo and redo revert only this
// user's own ops, skipping what the other author changed or deleted since.
import 'dart:convert';

import 'package:caw/model/app_state.dart';
import 'package:caw/model/arrange_fx.dart';
import 'package:caw/model/collab/project_ops.dart';
import 'package:caw/model/history.dart';
import 'package:caw/model/instance_ids.dart';
import 'package:caw/model/modulation.dart';
import 'package:caw/model/project.dart';
import 'package:caw/model/settings.dart';
import 'package:flutter_test/flutter_test.dart';

import 'perf_fixture.dart';

ProjectDoc _project() => ProjectDoc(id: 'p', name: 'p', bpm: 120, layers: [
      LayerDoc(id: 'a', name: 'A', color: 0, volume: 1, components: [ComponentUseDoc('org.caw.eq', {'gain': 0.5})]),
      LayerDoc(id: 'b', name: 'B', color: 1, volume: 1, components: [ComponentUseDoc('org.caw.comp', {'ratio': 0.2})]),
    ])..settleIds();

String _json(ProjectDoc p) => jsonEncode(p.toJson());

void main() {
  group('ProjectHistory op steps', () {
    late ProjectDoc p;
    late ProjectHistory h;
    ({List<ProjectOp> inverses, String current}) applier(List<ProjectOp> ops) {
      final back = <ProjectOp>[];
      for (final op in ops) {
        if (p.applyOp(op) case final inverse?) back.insert(0, inverse);
      }
      return (inverses: back, current: _json(p));
    }

    /// One edit as the app makes it: the op applied, its inverse recorded, the burst opened by ops.
    void edit(ProjectOp op) {
      h.record([p.applyOp(op)!]);
      h.begin(coarse: false);
    }

    setUp(() {
      p = _project();
      h = ProjectHistory()..reset(_json(p));
    });

    test('a burst of ops keeps their inverses, not the project; undo and redo apply them', () {
      edit(const ProjectSet('a', OpField.volume, 0.5));
      edit(const ProjectSet('a', OpField.volume, 0.3));
      edit(const ProjectSet('b', OpField.pan, -1));
      h.settle(_json(p));
      final step = h.undoSteps.single;
      expect(step, isA<OpStep>());
      expect((step as OpStep).ops, hasLength(2), reason: 'the second volume move adds nothing to the inverse');
      expect(step.size, lessThan(_json(p).length));
      expect(h.undoStep(_json(p), applier), isA<HistoryApplied>());
      expect((p.layers[0].volume, p.layers[1].pan), (1.0, 0.0));
      expect(h.canRedo, isTrue);
      expect(h.redoStep(_json(p), applier), isA<HistoryApplied>());
      expect((p.layers[0].volume, p.layers[1].pan), (0.3, -1.0));
    });

    test('a burst with any edit no op covers keeps the whole project', () {
      edit(const ProjectSet('a', OpField.volume, 0.5));
      p.bpm = 90;
      h.begin();
      h.settle(_json(p));
      expect(h.undoSteps.single, isA<SnapshotStep>());
      final back = h.undoStep(_json(p), applier);
      expect(back, isA<HistoryRestore>());
      expect(jsonDecode((back as HistoryRestore).text)['bpm'], 120);
    });

    test('ops recorded with no step yet (a live drag) go back with the step undone', () {
      edit(const ProjectSet('a', OpField.volume, 0.5));
      h.settle(_json(p));
      h.record([p.applyOp(const ProjectSet('b', OpField.volume, 0.4))!]);  // live, never saved
      expect(h.undoStep(_json(p), applier), isA<HistoryApplied>());
      expect((p.layers[0].volume, p.layers[1].volume), (1.0, 1.0));
      expect(h.redoStep(_json(p), applier), isA<HistoryApplied>());
      expect((p.layers[0].volume, p.layers[1].volume), (0.5, 0.4));
    });

    test('another author\'s set of the same field skips this user\'s inverse; another field does not', () {
      edit(const ProjectSet('a', OpField.volume, 0.5));
      edit(const ProjectSet('a', OpField.pan, 0.5));
      h.settle(_json(p));
      h.foreign([p.applyOp(const ProjectSet('a', OpField.volume, 0.9))!], _json(p));
      expect(h.foreignSince(0), isTrue);
      expect(h.undoStep(_json(p), applier), isA<HistoryApplied>());
      expect(p.layers[0].volume, 0.9, reason: 'their value stays');
      expect(p.layers[0].pan, 0.0, reason: 'this user\'s own pan goes back');
    });

    test('a whole-project step with another author\'s ops after it is skipped', () {
      p.bpm = 90;
      h.begin();
      h.settle(_json(p));
      h.foreign([p.applyOp(const ProjectSet('b', OpField.volume, 0.2))!], _json(p));
      expect(h.undoStep(_json(p), applier), isNull);
      expect((p.bpm, p.layers[1].volume), (90.0, 0.2));
    });
  });

  group('AppState with a second author', () {
    late AppState s;
    setUp(() {
      s = AppState(settings: Settings());
      s.project = _project();
      s.starting = false;
      s.history.reset(_json(s.project));
    });
    tearDown(() => s.dispose());

    LayerDoc layer(String id) => s.project.layers.firstWhere((l) => l.id == id);

    test('undo reverts only this user\'s ops, keeping the other author\'s between them', () {
      s.mixLayer(layer('a'), volume: 0.5);
      s.endUndoStep();
      s.applyForeignOps([const ProjectSet('b', OpField.volume, 0.25)]);
      s.mixLayer(layer('a'), pan: 0.4);
      s.endUndoStep();
      expect(s.history.undoSteps, everyElement(isA<OpStep>()), reason: 'the other author\'s op is no step here');
      expect(s.undo(), isTrue);
      expect((layer('a').volume, layer('a').pan, layer('b').volume), (0.5, 0.0, 0.25));
      expect(s.undo(), isTrue);
      expect((layer('a').volume, layer('b').volume), (1.0, 0.25), reason: 'their volume stays');
      expect(s.undo(), isFalse);
      expect(s.redo(), isTrue);
      expect(s.redo(), isTrue);
      expect((layer('a').volume, layer('a').pan, layer('b').volume), (0.5, 0.4, 0.25));
    });

    test('a knob gesture is an op step; the other author deleting its track skips it, applying nothing', () {
      final b = layer('b');
      s.setNativeParamLive(b, 0, 'ratio', 0.6);
      s.setNativeParamLive(b, 0, 'ratio', 0.8);
      s.commitNativeParams(b);
      s.endUndoStep();
      expect(s.history.undoSteps.single, isA<OpStep>());
      s.applyForeignOps([const ProjectDelete('b')]);
      final after = _json(s.project);
      expect(s.undo(), isFalse, reason: 'the knob\'s device is gone');
      expect(_json(s.project), after);
      expect(s.project.layers.map((l) => l.id), ['a']);
    });

    test('the other author changing the same value since skips this user\'s step, and redo the same', () {
      s.mixLayer(layer('a'), volume: 0.5);
      s.endUndoStep();
      s.applyForeignOps([const ProjectSet('a', OpField.volume, 0.9)]);
      expect(s.undo(), isFalse);
      expect(layer('a').volume, 0.9);

      s.mixLayer(layer('b'), volume: 0.3);
      s.endUndoStep();
      expect(s.undo(), isTrue);
      expect(layer('b').volume, 1.0);
      s.applyForeignOps([const ProjectSet('b', OpField.volume, 0.7)]);
      expect(s.redo(), isFalse, reason: 'redo would overwrite their value');
      expect(layer('b').volume, 0.7);
    });

    test('an edit no op covers is a whole-project step, skipped once the other author edited after it', () {
      s.editProject((p) => p.bpm = 90);
      s.endUndoStep();
      expect(s.history.undoSteps.single, isA<SnapshotStep>());
      s.applyForeignOps([const ProjectSet('b', OpField.volume, 0.2)]);
      expect(s.undo(), isFalse);
      expect((s.project.bpm, layer('b').volume), (90.0, 0.2));
    });

    test('an open burst settles before the other author\'s ops land, so it holds only this user\'s edits', () {
      s.mixLayer(layer('a'), volume: 0.5);  // still open
      s.applyForeignOps([const ProjectSet('b', OpField.volume, 0.2)]);
      expect(s.history.open, isFalse);
      expect(s.undo(), isTrue);
      expect((layer('a').volume, layer('b').volume), (1.0, 0.2));
    });

    test('a device this user added and the other author then turned is not removed by undo', () {
      final use = ComponentUseDoc('org.caw.delay');
      s.insertNativeEffect(layer('a'), use);
      s.endUndoStep();
      s.applyForeignOps([ProjectSet(use.uid, OpField.param('time'), 0.3)]);
      expect(s.undo(), isFalse);
      expect(layer('a').components.last, same(use));
    });

    test('a change made outside ops before a knob\'s commit makes the burst a whole-project step, so it is undone', () {
      final a = layer('a');
      a.components[0].preset = 'Warm';  // set directly, as no op does
      s.setNativeParamLive(a, 0, 'gain', 0.9);
      s.commitNativeParams(a);
      s.endUndoStep();
      expect(s.history.undoSteps.single, isA<SnapshotStep>());
      expect(s.undo(), isTrue);
      expect((layer('a').components[0].preset, layer('a').components[0].params['gain']), (null, 0.5));
    });

    test('an undo of ops loads the project anew, as a whole-project undo did; a removed track comes back whole', () {
      final b = layer('b');
      s.removeLayer(b);
      s.endUndoStep();
      expect(s.undo(), isTrue);
      expect(identical(layer('b'), b), isFalse);
      expect(layer('b').components.single.params['ratio'], 0.2);
      expect(s.redo(), isTrue);
      expect(s.project.layers.map((l) => l.id), ['a']);
    });

    test('without another author, op steps undo exactly as whole-project steps did', () {
      final start = _json(s.project);
      final a = layer('a');
      s.mixLayer(a, volume: 0.5);
      s.setNativeParamLive(a, 0, 'gain', 0.9);
      s.commitNativeParams(a);
      s.endUndoStep();
      s.moveNativeEffect(a, 0, 0);
      s.insertNativeEffect(a, ComponentUseDoc('org.caw.delay'));
      s.endUndoStep();
      final edited = _json(s.project);
      expect(s.history.undoSteps, everyElement(isA<OpStep>()));
      expect(s.undo(), isTrue);
      expect(s.undo(), isTrue);
      expect(_json(s.project), start);
      expect(s.redo(), isTrue);
      expect(s.redo(), isTrue);
      expect(_json(s.project), edited);
    });
  });

  group('review fixes', () {
    late AppState s;
    setUp(() {
      s = AppState(settings: Settings());
      s.project = _project();
      s.starting = false;
      s.history.reset(_json(s.project));
    });
    tearDown(() => s.dispose());

    LayerDoc layer(String id) => s.project.layers.firstWhere((l) => l.id == id);

    test('a project\'s JSON reads back to the same text, so an op step is checked against it directly', () {
      for (final p in [_project(), s.demoProject(), bigProject(s)]) {
        final text = _json(p);
        expect(jsonEncode(ProjectDoc.fromJson(jsonDecode(text) as Map<String, dynamic>).toJson()), text);
      }
    });

    test('the project\'s own stats changing between steps (time spent, folded at a save) keep a knob an op step', () {
      final a = layer('a');
      s.project.timeSpentSeconds += 7;  // as a flush folds the time spent, with no edit
      s.setNativeParamLive(a, 0, 'gain', 0.9);
      s.commitNativeParams(a);
      s.endUndoStep();
      expect(s.history.undoSteps.single, isA<OpStep>());
    });

    test('a project over the check\'s size keeps the whole project for a knob, unchecked', () {
      final a = layer('a');
      a.components[0].state = 'A' * (AppState.verifyMaxChars + 1);
      s.history.reset(_json(s.project));
      s.setNativeParamLive(a, 0, 'gain', 0.9);
      s.commitNativeParams(a);
      s.endUndoStep();
      expect(s.history.undoSteps.single, isA<SnapshotStep>());
      expect(s.undo(), isTrue);
      expect(layer('a').components[0].params['gain'], 0.5);
    });

    test('a device removed and a modulator dragged in one burst: undo puts both back', () {
      s.project.modulators = [ModulatorDoc(id: 'lfo', name: 'LFO', componentId: 'org.caw.mod.lfo', params: {'rate': 0.1})];
      s.history.reset(_json(s.project));
      s.removeNativeEffect(layer('a'), 0);
      s.setModulatorParamLive('lfo', 'rate', 0.9);  // mid-drag: no save yet
      s.endUndoStep();
      expect(s.history.undoSteps.single, isA<SnapshotStep>(), reason: 'a change outside ops makes the burst whole');
      expect(s.undo(), isTrue);
      expect(layer('a').components.single.id, 'org.caw.eq');
      expect(s.project.modulator('lfo')!.params['rate'], 0.1);
    });

    test('a native effect\'s running state stored at a flush makes the next step whole, so undo takes it back', () {
      final a = layer('a');
      s.mixLayer(a, volume: 0.5);
      a.components[0].state = 'QUJD';  // as Engine.componentStates stores it at a flush
      s.changedOutsideOps();
      s.endUndoStep();
      expect(s.history.undoSteps.single, isA<SnapshotStep>());
      expect(s.undo(), isTrue);
      expect((layer('a').volume, layer('a').components[0].state), (1.0, null));
    });

    test('an op step is weighed with the lanes and links it keeps to put back', () {
      final a = layer('a');
      final eq = a.components[0];
      s.project.automation = [
        for (var i = 0; i < 20; i++)
          ProjectAutomationLaneDoc(targetType: 'component', target: 'gain', layerId: 'a', component: 0, points: [
            for (var k = 0; k < 50; k++) AutomationPointDoc(step: k.toDouble(), value: k / 50),
          ]),
      ];
      s.project.settleIds();
      final lanes = jsonEncode([for (final l in s.project.automation) l.toJson(withIds: true)]).length;
      s.history.reset(_json(s.project));
      s.removeNativeEffect(a, 0);
      s.endUndoStep();
      final step = s.history.undoSteps.single as OpStep;
      expect(step.size, greaterThan(lanes));
      expect(s.undo(), isTrue);
      expect(layer('a').components.single.uid, eq.uid);
    });

    test('the plain undo of whole-project steps refuses an op step before taking it, so it stays', () {
      final h = s.history;
      s.mixLayer(layer('a'), volume: 0.5);
      s.endUndoStep();
      expect(() => h.undo(_json(s.project)), throwsStateError);
      expect(h.canUndo, isTrue);
      expect(s.undo(), isTrue);
      expect(layer('a').volume, 1.0);
    });

    test('an undo of ops redraws the screens once', () {
      s.removeNativeEffect(layer('b'), 0);
      s.endUndoStep();
      expect(s.history.undoSteps.single, isA<OpStep>());
      var notified = 0;
      s.addListener(() => notified++);
      expect(s.undo(), isTrue);
      expect(notified, 1);
    });

    test('the other author\'s ops wait while the history is held, so a take stays one step of this user\'s', () {
      s.holdHistory(true);
      s.mixLayer(layer('a'), volume: 0.5);
      expect(s.applyForeignOps([const ProjectSet('b', OpField.volume, 0.2)]), isEmpty);
      expect(layer('b').volume, 1.0, reason: 'not yet');
      s.mixLayer(layer('a'), pan: 0.3);
      s.holdHistory(false);
      expect(layer('b').volume, 0.2, reason: 'applied when the hold ended');
      expect(s.undo(), isTrue);
      expect((layer('a').volume, layer('a').pan, layer('b').volume), (1.0, 0.0, 0.2));
    });
  });
}
