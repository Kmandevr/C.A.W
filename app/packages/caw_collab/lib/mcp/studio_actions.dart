// The studio tools' actions (studio_tools.dart), in workspace.dart's library because AgentAction is sealed.
part of 'workspace.dart';


/// One step of a batch: the tool it came from, its action, and its label.
class BatchStep {
  const BatchStep(this.tool, this.action, this.label);
  final String tool, label;
  final AgentAction action;
}

/// Several actions made in order on one copy of the project and landed as one edit ([runBatchSteps]).
class BatchAction extends AgentAction {
  const BatchAction(this.steps);
  final List<BatchStep> steps;

  @override
  AgentCategory get atLeast => steps.fold(AgentCategory.edit, (c, s) => s.action.atLeast.index > c.index ? s.action.atLeast : c);
}

/// What caw_arrange does.
enum ArrangeKind {
  insertBars('insert_bars'), deleteBars('delete_bars'), copyBars('copy_bars'), moveBars('move_bars');

  const ArrangeKind(this.wire);
  final String wire;
  static ArrangeKind? byWire(Object? v) => values.where((k) => k.wire == v).firstOrNull;
}

/// Bars across every track: [kind] at bar [at] (1-based) for [count] bars, or bars [from]..[to] (included) before
/// bar [dest].
class ArrangeAction extends AgentAction {
  const ArrangeAction(this.kind, {this.at = 1, this.count = 1, this.from = 1, this.to = 1, this.dest = 1});
  final ArrangeKind kind;
  final int at, count, from, to, dest;

  /// The most bars one call inserts, deletes, copies or moves.
  static const maxBars = 1024;

  @override
  AgentCategory get atLeast => kind == ArrangeKind.deleteBars ? AgentCategory.destructive : AgentCategory.edit;
}

/// A modulation assignment ([remove] false) or its removal: the target is device [device]'s [param], or track
/// [track]'s [target] (volume or pan); the source a new modulator of [source] ([ModulateAction.sources]) or the
/// existing [modulator]; [settings] its parameter values (engine ids), [output] its output (a macro's number - 1).
class ModulateAction extends AgentAction {
  const ModulateAction({this.device, this.param, this.track, this.target, this.source, this.modulator, this.depth,
      this.bipolar, this.settings = const {}, this.output = 0, this.remove = false});
  final String? device, param, track, target, source, modulator;
  final double? depth;
  final bool? bipolar;
  final Map<String, double> settings;
  final int output;
  final bool remove;

  /// The kinds of modulator a call can add, and their components (the engine's org.caw.mod.*).
  static const sources = ['lfo', 'envelope', 'steps', 'random', 'macro'];
  static const components = {
    'lfo': 'org.caw.mod.lfo', 'envelope': 'org.caw.mod.envelope', 'steps': 'org.caw.mod.steps',
    'random': 'org.caw.mod.random', 'macro': 'org.caw.mod.macros',
  };

  /// [Fact] engine/src/builtin_modulators.cpp (kLfoShapes, checked 2026-12-09): the LFO's `shape` choices in order,
  /// without Custom (a drawn shape).
  static const lfoShapes = ['sine', 'triangle', 'saw_up', 'saw_down', 'square', 'sample_hold', 'smooth_random'];

  /// [Fact] engine/src/builtin_effects.h (kSyncDivisions, checked 2026-12-09): the `sync` choices in order.
  static const syncDivisions = ['Free', '1/32', '1/16 T', '1/16', '1/16 D', '1/8 T', '1/8', '1/8 D', '1/4 T', '1/4',
    '1/4 D', '1/2 T', '1/2', '1/2 D', '1 bar', '2 bars'];

  @override
  AgentCategory get atLeast => remove ? AgentCategory.destructive : AgentCategory.edit;
}

