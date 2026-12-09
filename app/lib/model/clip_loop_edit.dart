// Edits of a MIDI clip's own loop point and its clip automation lanes and their modes (owner, 2026-11-11), each one undo step.
import 'dart:math' as math;

import 'app_state.dart';
import 'freeze.dart';
import 'arrange_fx.dart';
import 'clip_automation.dart';
import 'collab/project_ops.dart';
import 'project.dart';

extension ClipLoopEdit on AppState {
  /// Sets [clip]'s loop point to [steps] (null or 0: back to its pattern's length). One undo step.
  void setClipLoop(LayerDoc layer, ClipDoc clip, int? steps) {
    if (guardFrozen(layer)) return;
    final next = steps == null || steps <= 0 ? null : steps.clamp(1, project.maxArrangementSteps).toInt();
    if (next == clip.loopSteps) return;
    endUndoStep();
    editLayer(layer, (_) {
      clip.loopSteps = next;
      // The lanes keep to the loop: points past the new end go (a longer loop keeps them all).
      final loop = project.clipLoopSteps(clip).toDouble();
      for (final lane in clip.automation) {
        lane.points = [for (final p in lane.points) if (p.step <= loop) p];  // a new list: an undo step may hold the old
      }
    });
    endUndoStep();
  }

  /// The value [layer]'s target holds at song step [at]: its track or project lane there, else the control's value
  /// (a parameter's default when the project stores none).
  double laneValueAt(LayerDoc layer, String targetType, String target, int? component, double at) {
    final key = automationKey(targetType, target, layerId: layer.id, component: component);
    final base = targetType == 'track'
        ? layer.automation.where((a) => a.target == target).firstOrNull?.points
        : project.automation.where((a) => a.key == key).firstOrNull?.points;
    if (base != null && base.isNotEmpty) {
      final merged = mergeClipLanes(base, 0, const []);
      return pointsValueAt(merged, at);
    }
    return project.controlValue(layer, targetType, target, component) ?? _paramDefault(layer, targetType, target, component);
  }

  double _paramDefault(LayerDoc layer, String targetType, String target, int? component) {
    final use = targetType == 'instrument'
        ? layer.instrument
        : component != null && component >= 0 && component < layer.components.length ? layer.components[component] : null;
    if (use == null) return 0;
    return useInfo(use)?.parameters.where((p) => p.id == target).firstOrNull?.defaultValue ?? 0;
  }

  /// Adds a clip lane on [target] to [clip], flat at the value the target has where the clip starts, across its loop.
  /// The control's own value is stored in the project if it wasn't, so outside the clip the engine returns to it.
  ClipAutomationLaneDoc? addClipLane(LayerDoc layer, ClipDoc clip, String targetType, String target, {int? component}) {
    final existing = clip.automation
        .where((a) => a.targetType == targetType && a.target == target && a.component == component).firstOrNull;
    if (existing != null) return existing;
    final v = laneValueAt(layer, targetType, target, component, clip.startSteps.toDouble());
    final loop = project.clipLoopSteps(clip).toDouble();
    final lane = ClipAutomationLaneDoc(targetType: targetType, target: target, component: component,
        points: [AutomationPointDoc(step: 0, value: v), AutomationPointDoc(step: loop, value: v)]);
    endUndoStep();
    beginAutomationGesture();
    final use = targetType == 'track' || project.controlValue(layer, targetType, target, component) != null
        ? null
        : targetType == 'instrument' ? layer.instrument : layer.components[component!];
    applyAll([
      if (use != null) ProjectSet(use.uid, OpField.param(target), _paramDefault(layer, targetType, target, component)),
      ProjectInsert(clip.id, OpList.automation, kAtEnd, lane),
    ]);
    endAutomationGesture();
    endUndoStep();
    return lane;
  }

  void removeClipLane(LayerDoc layer, ClipDoc clip, ClipAutomationLaneDoc lane) {
    if (guardFrozen(layer)) return;
    endUndoStep();
    beginAutomationGesture();
    apply(ProjectDelete(lane.uid));
    endAutomationGesture();
    endUndoStep();
  }

  /// Sets whether [lane] overrides the track's (or project's) lane inside [clip] or adds to it ([ClipLaneMode]); its
  /// points stay as they are. One undo step.
  void setClipLaneMode(LayerDoc layer, ClipDoc clip, ClipAutomationLaneDoc lane, ClipLaneMode mode) {
    if (guardFrozen(layer)) return;
    if (lane.mode == mode || !clip.automation.contains(lane)) return;
    endUndoStep();
    beginAutomationGesture();
    editLayer(layer, (_) => lane.mode = mode);
    endAutomationGesture();
    endUndoStep();
  }

  double _clampValue(ClipAutomationLaneDoc lane, double value) => lane.isTrack
      ? value.clamp(lane.target == 'volume' ? 0.0 : -1.0, lane.target == 'volume' ? kMaxMixGain : 1.0).toDouble()
      : value.clamp(-1000000.0, 1000000.0).toDouble();

  void addClipLanePoint(LayerDoc layer, ClipDoc clip, ClipAutomationLaneDoc lane, double step, double value) {
    if (guardFrozen(layer)) return;
    final at = step.clamp(0.0, project.clipLoopSteps(clip).toDouble()).toDouble();
    if (lane.points.any((p) => (p.step - at).abs() < 0.01)) return;
    setLanePoints(lane.uid, [...lane.points, AutomationPointDoc(step: at, value: _clampValue(lane, value))]
      ..sort((a, b) => a.step.compareTo(b.step)));
  }

  /// Moves point [index], kept between its neighbours and inside the loop (call inside an automation gesture).
  void updateClipLanePoint(LayerDoc layer, ClipDoc clip, ClipAutomationLaneDoc lane, int index, double step, double value) {
    if (guardFrozen(layer)) return;
    if (index < 0 || index >= lane.points.length) return;
    final points = lane.points;
    final lower = index > 0 ? points[index - 1].step + 0.01 : 0.0;
    final upper = index + 1 < points.length ? points[index + 1].step - 0.01 : project.clipLoopSteps(clip).toDouble();
    apply(ProjectSet(lane.uid, OpField.points, List.of(points)
      ..[index] = points[index].copy(step: step.clamp(lower, math.max(lower, upper)).toDouble(), value: _clampValue(lane, value)),
        owned: true));
  }

  void removeClipLanePoint(LayerDoc layer, ClipDoc clip, ClipAutomationLaneDoc lane, int index) {
    if (guardFrozen(layer)) return;
    if (index < 0 || index >= lane.points.length) return;
    setLanePoints(lane.uid, [...lane.points]..removeAt(index));
  }

  /// "Move to track": [lane]'s values over every pass of [clip] (an add lane's sum with the base) go into the
  /// track's (or project's) lane on the same target, made if there is none, and the clip lane goes. One undo step.
  void moveClipLaneToTrack(LayerDoc layer, ClipDoc clip, ClipAutomationLaneDoc lane) {
    final key = lane.keyOn(layer.id);
    final trackLane = lane.isTrack ? layer.automation.where((a) => a.target == lane.target).firstOrNull : null;
    final projectLane = lane.isTrack ? null : project.automation.where((a) => a.key == key).firstOrNull;
    final base = trackLane?.points ?? projectLane?.points ?? const <AutomationPointDoc>[];
    final value = laneValueAt(layer, lane.targetType, lane.target, lane.component, clip.startSteps.toDouble());
    final span = clipLaneSpan(clip, lane.points, project.clipLoopSteps(clip), mode: lane.mode);
    final merged = mergeClipLanes(base, value, [span], rule: clipAddRuleFor(lane.targetType, lane.target));
    endUndoStep();
    beginAutomationGesture();
    editLayer(layer, (l) {
      clip.automation.remove(lane);
      if (lane.isTrack) {
        if (trackLane != null) {
          trackLane.points = merged;
        } else {
          l.automation.add(AutomationLaneDoc(target: lane.target, points: merged));
        }
      } else if (projectLane != null) {
        projectLane.points = merged;
      } else {
        project.automation.add(ProjectAutomationLaneDoc(targetType: lane.targetType, target: lane.target, layerId: l.id,
            component: lane.component, points: merged));
      }
    });
    endAutomationGesture();
    endUndoStep();
  }

  /// "Move to clip": the track's (or project's) lane [key] on [layer] becomes [clip]'s lane, taking the values over
  /// the clip's first loop on the timeline (from its start, one loop long, in the clip's own time), and the track lane
  /// goes. False when there is no such lane. One undo step.
  bool moveTrackLaneToClip(LayerDoc layer, ClipDoc clip, String key) {
    final trackLane = layer.automation.where((a) => automationKey('track', a.target, layerId: layer.id) == key).firstOrNull;
    final projectLane = trackLane != null ? null : project.automation.where((a) => a.key == key && a.layerId == layer.id).firstOrNull;
    if (trackLane == null && projectLane == null) return false;
    final targetType = trackLane != null ? 'track' : projectLane!.targetType;
    if (targetType != 'track' && targetType != 'instrument' && targetType != 'component') return false;
    final target = trackLane?.target ?? projectLane!.target;
    final component = projectLane?.component;
    final base = mergeClipLanes(trackLane?.points ?? projectLane!.points, 0, const []);
    if (base.isEmpty) return false;
    final loop = project.clipLoopSteps(clip).toDouble();
    final t0 = clip.startSteps.toDouble(), u0 = clip.loop ? clip.sourceOffsetSteps % loop : 0.0;
    final span = math.min(clip.lengthSteps.toDouble(), clip.loop ? loop : loop - u0);
    // The loop's two pieces in clip time: from the offset to the loop's end, then (after a wrap) from its start.
    final pieces = <(double, double, double)>[]; // (timeline from, timeline to, clip time at the start)
    final first = math.min(span, loop - u0);
    pieces.add((t0, t0 + first, u0));
    if (span > first) pieces.add((t0 + first, t0 + span, 0));
    final local = <AutomationPointDoc>[];
    void add(double u, double v, [AutomationPointDoc? from]) {
      if (local.any((p) => (p.step - u).abs() < 0.01)) return;
      local.add(from?.copy(step: u, value: v, fresh: true) ?? AutomationPointDoc(step: u, value: v));
    }

    for (final (a, b, u) in pieces) {
      add(u, pointsValueAt(base, a));
      for (final p in base) {
        if (p.step > a && p.step < b) add(u + p.step - a, p.value, p);
      }
      add(u + b - a, pointsValueAt(base, b, left: true));
    }
    local.sort((a, b) => a.step.compareTo(b.step));
    endUndoStep();
    beginAutomationGesture();
    editLayer(layer, (l) {
      clip.automation.removeWhere((a) => a.targetType == targetType && a.target == target && a.component == component);
      clip.automation.add(ClipAutomationLaneDoc(targetType: targetType, target: target, component: component, points: local));
      if (trackLane != null) {
        l.automation.remove(trackLane);
      } else {
        project.automation.remove(projectLane);
      }
    });
    endAutomationGesture();
    endUndoStep();
    return true;
  }
}
