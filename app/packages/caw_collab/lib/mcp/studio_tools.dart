// The connector's studio tools (owner-approved 2026-12-09): pointing the user at a spot (caw_cue), several edits as
// one (caw_batch), bars inserted, deleted, copied or moved across every track (caw_arrange), the user's other projects
// read-only (caw_list_projects, and `project` on caw_context, caw_read_notes and caw_harmony), a device heard on its
// own (caw_audition), modulation in one call (caw_modulate) and a span measured before and after (caw_compare).
// Kept apart from agent_tools.dart, which lists them and sends their calls here.
import 'agent_guide.dart' show ToolHelp;
import 'more_tools.dart' show positionSchema;
import 'permissions.dart';
import 'tools.dart';
import 'workspace.dart';

const _str = {'type': 'string'};
const _num = {'type': 'number'};
const _bar = {'type': 'integer', 'minimum': 1, 'maximum': 100000};

Map<String, Object?> _obj(Map<String, Object?> props, [List<String> required = const []]) =>
    {'type': 'object', 'properties': props, if (required.isNotEmpty) 'required': required, 'additionalProperties': false};

/// The edit tools a batch may hold: those whose call is one [AgentAction] made at once.
const batchTools = {
  'caw_add_track', 'caw_write_pattern', 'caw_set_parameter', 'caw_set_track', 'caw_add_device', 'caw_set_device',
  'caw_place', 'caw_edit_notes', 'caw_set_clip', 'caw_set_tempo', 'caw_set_automation', 'caw_set_song', 'caw_delete',
  'caw_arrange', 'caw_modulate',
};

/// The most steps one batch holds.
const maxBatchSteps = 32;

/// caw_batch's arguments in one line, for its description and its errors.
const batchShape = 'Shape: {"steps": [{"tool": "caw_set_track", "args": {...}}, ...]} (also read: "calls" for steps, '
    '"name" for tool, "arguments" for args).';

/// caw_batch's step list (as `steps` or its alias `calls`).
final _batchSteps = <String, Object?>{'type': 'array', 'minItems': 1, 'maxItems': maxBatchSteps, 'items': {
  'type': 'object',
  'properties': {
    'tool': {'type': 'string', 'enum': batchTools.toList()..sort()},
    'args': {'type': 'object', 'description': 'the tool\'s own arguments'},
    'name': {'type': 'string', 'enum': batchTools.toList()..sort(), 'description': 'the same as tool'},
    'arguments': {'type': 'object', 'description': 'the same as args'},
  },
  'additionalProperties': false,
}};

/// The reads that take `project` to read another saved project instead of the open one.
const otherProjectReads = {'caw_context', 'caw_read_notes', 'caw_harmony'};

/// The studio tools that measure through the renderer ([AgentMixer]), with a job id when slow.
const studioMixTools = {'caw_audition', 'caw_compare'};

/// The tools this file adds, with the category their calls are checked as (null: checked by the edit they make).
final List<(McpTool, AgentCategory?)> studioToolDefs = [
  (McpTool(name: 'caw_cue', title: 'Point the user at a spot', description: 'Sets the loop range to bars from_bar..to_bar '
      '(optional), moves the playhead (at, default from_bar) and optionally starts playback, with an optional question '
      'shown to the user. The loop is one undoable edit; the playhead and playback are the user\'s to change again.',
      inputSchema: _obj({
        'from_bar': _bar,
        'to_bar': {..._bar, 'description': 'the last bar, included (default from_bar)'},
        'at': positionSchema,
        'play': {'type': 'boolean'},
        'question': {..._str, 'maxLength': 1500, 'description': 'shown to the user as your question (caw_note)'},
      })), null),
  (McpTool(name: 'caw_batch', title: 'Several edits as one', description: 'Runs up to $maxBatchSteps edit calls in order '
      'and lands them as ONE undoable edit: if one fails nothing lands and the error names the step. Asks once, at the '
      'highest category among its steps. $batchShape Steps: ${(batchTools.toList()..sort()).join(', ')}.',
      inputSchema: _obj({
        'steps': _batchSteps,
        'calls': {..._batchSteps, 'description': 'the same as steps'},
      }), destructive: true), null),
  (McpTool(name: 'caw_arrange', title: 'Arrange bars', description: 'Bars across every track: insert_bars (at, count: '
      'everything from bar at moves later: clips, automation, markers, tempo and time-signature changes, the loop), '
      'delete_bars (at, count: what is in them goes, the rest moves up), copy_bars and move_bars (bars from..to, '
      'included, go in before bar dest; the music from dest moves later). Clips crossing an edge are split there. One '
      'undoable edit.',
      inputSchema: _obj({
        'action': {'type': 'string', 'enum': [for (final k in ArrangeKind.values) k.wire]},
        'at': _bar,
        'count': {'type': 'integer', 'minimum': 1, 'maximum': ArrangeAction.maxBars},
        'from': _bar,
        'to': {..._bar, 'description': 'the last bar, included'},
        'dest': {..._bar, 'description': 'the copy or the moved bars go in before this bar (as numbered now)'},
      }, ['action']), destructive: true), null),
  (const McpTool(name: 'caw_list_projects', title: 'Other projects', description: 'The user\'s saved projects: id, '
      'name, last edited, tracks, tempo and whether it is the open one. Pass an id as project to caw_context, '
      'caw_read_notes or caw_harmony to read that project without opening it.',
      inputSchema: {'type': 'object', 'additionalProperties': false}, readOnly: true, idempotent: true), AgentCategory.read),
  (McpTool(name: 'caw_audition', title: 'Audition a device', description: 'Plays notes (default C3, C4 and C5) through '
      'one track\'s instrument and its effects, or a component with params, offline, and measures each note: '
      'brightness (spectral centroid), attack, decay and T60, the pitch heard, and the main harmonics\' levels. '
      'Nothing is kept.',
      inputSchema: _obj({
        'track': {..._str, 'description': 'a track node id: its instrument and effects'},
        'component': {..._str, 'description': 'instead of track: an instrument component id'},
        'params': {'type': 'object', 'description': 'with component: its parameter values'},
        'notes': {'type': 'array', 'maxItems': 16, 'items': _obj({
          'pitch': {'description': 'a MIDI number (60 is middle C) or a note name: A4, C#3, Db3', 'anyOf': [
            {'type': 'number', 'minimum': 0, 'maximum': 127}, {'type': 'string', 'maxLength': 4}]},
          'length_beats': {'type': 'number', 'exclusiveMinimum': 0, 'maximum': 16},
          'velocity': {'type': 'number', 'minimum': 0, 'maximum': 1},
        }, ['pitch'])},
        'job': {..._str, 'description': 'a job id a call answered "rendering" with: its result'},
      }), readOnly: true, idempotent: true), AgentCategory.read),
  (McpTool(name: 'caw_modulate', title: 'Modulate a parameter', description: 'Assigns a modulator (lfo, envelope, '
      'steps, random or a macro; or an existing modulator by id) to a device parameter, or to a track\'s volume or pan, '
      'with its rate or sync, shape and depth; or remove: true takes the assignments to that target away. One '
      'undoable edit.',
      inputSchema: _obj({
        'device': {..._str, 'description': 'a device node id'},
        'param': _str,
        'track': {..._str, 'description': 'instead of device: a track node id, with target'},
        'target': {'type': 'string', 'enum': ['volume', 'pan']},
        'source': {'type': 'string', 'enum': ModulateAction.sources},
        'modulator': {..._str, 'description': 'an existing modulator\'s id (a result\'s "modulator") instead of source'},
        'depth': {..._num, 'minimum': -1, 'maximum': 1, 'description': 'how far it moves the knob\'s travel (default 0.25)'},
        'bipolar': {'type': 'boolean', 'description': 'both ways around the knob (default: lfo and random)'},
        'shape': {'type': 'string', 'enum': ModulateAction.lfoShapes},
        'rate_hz': {..._num, 'minimum': 0.01, 'maximum': 40},
        'sync': {'type': 'string', 'enum': ModulateAction.syncDivisions, 'description': 'a note length; "Free" uses rate_hz'},
        'retrigger': {'type': 'boolean', 'description': 'lfo: restart on each note'},
        'attack': {..._num, 'description': 'envelope: seconds'},
        'decay': {..._num, 'description': 'envelope: seconds'},
        'sustain': {..._num, 'minimum': 0, 'maximum': 1},
        'release': {..._num, 'description': 'envelope: seconds'},
        'steps': {'type': 'array', 'minItems': 1, 'maxItems': 16, 'items': {'type': 'number', 'minimum': 0, 'maximum': 1}},
        'smooth': {..._num, 'minimum': 0, 'maximum': 1},
        'macro': {'type': 'integer', 'minimum': 1, 'maximum': 8},
        'value': {..._num, 'minimum': 0, 'maximum': 1, 'description': 'macro: its knob'},
        'remove': {'type': 'boolean'},
      }), destructive: true), null),
  (McpTool(name: 'caw_compare', title: 'Before and after', description: 'mark: true measures a span (the mix, and each '
      'track with per_track) and returns a baseline id; against: id measures the same span again and returns the '
      'deltas: LUFS, true peak, crest, octave bands (bands: "third" for third-octave ones) and stereo width; '
      'focus_hz adds the level in a band a sixth of an octave wide around that frequency, to check a narrow EQ move. '
      'Changes nothing.',
      inputSchema: _obj({
        'mark': {'type': 'boolean'},
        'against': {..._str, 'description': 'a baseline id from mark'},
        'start': positionSchema,
        'end': {'description': 'not included; default the loop range, else the song, cut to 20 s'},
        'length_beats': _num,
        'per_track': {'type': 'boolean'},
        'bands': {'type': 'string', 'enum': ['octave', 'third'], 'description': 'mark: octave (default) or '
            'third-octave bands (25 Hz to 20 kHz)'},
        'focus_hz': {..._num, 'minimum': 20, 'maximum': 20000, 'description': 'mark: also the level in a band a '
            'sixth of an octave wide around this frequency (focusDb)'},
        'job': {..._str, 'description': 'a job id a call answered "rendering" with: its result'},
      }), readOnly: true, idempotent: true), AgentCategory.read),
];

/// Runs [apply] on each step of [b] in order; a step's [ArgumentError] comes back naming the step.
void runBatchSteps(BatchAction b, void Function(AgentAction action) apply) {
  for (var i = 0; i < b.steps.length; i++) {
    final s = b.steps[i];
    if (s.action is BatchAction) throw ArgumentError('step ${i + 1}: a batch holds no batch');
    try {
      apply(s.action);
    } on ArgumentError catch (e) {
      throw ArgumentError('step ${i + 1} (${s.tool}): ${e.message}');
    }
  }
}

// ---------------------------------------------------------------------------------------------------------------
// What the app adds for these tools (a workspace or renderer that has them implements them).

/// The transport, for caw_cue.
abstract interface class AgentTransport {
  /// Moves the playhead to [at] (song position) and starts playback when [play]; answers where it is and whether it
  /// plays. Throws [ArgumentError] for a position that doesn't fit.
  Map<String, Object?> cue(AgentPosition at, {bool play = false});
}

/// The user's other saved projects, read-only, for caw_list_projects and `project` on the reads.
abstract interface class AgentProjectLibrary {
  /// Each saved project: `{id, name, modified, tracks, bpm, open}`.
  Future<List<Map<String, Object?>>> listProjects();

  /// A read-only workspace over saved project [id] (its context, notes and harmony), or null when there is none.
  /// Throws [EditRefused] when its file can't be read.
  Future<AgentWorkspace?> readOnlyProject(String id);
}

// ---------------------------------------------------------------------------------------------------------------
// Reading the AI's arguments.

/// The action and label of [name]'s call with arguments [a] when it is one of this file's edit tools, else null.
/// Throws [ArgumentError] for arguments that don't fit.
(AgentAction, String)? studioAction(String name, Map<String, Object?> a) => switch (name) {
      'caw_arrange' => _arrange(a),
      'caw_modulate' => _modulate(a),
      _ => null,
    };

int? _int(Map<String, Object?> a, String k, {int lo = 1, int hi = 100000}) {
  final v = a[k];
  if (v == null) return null;
  if (v is! int || v < lo || v > hi) throw ArgumentError('$k must be a whole number from $lo to $hi');
  return v;
}

(AgentAction, String) _arrange(Map<String, Object?> a) {
  final kind = ArrangeKind.byWire(a['action']);
  if (kind == null) throw ArgumentError('action must be one of ${ArrangeKind.values.map((k) => k.wire).join(', ')}');
  switch (kind) {
    case ArrangeKind.insertBars || ArrangeKind.deleteBars:
      final at = _int(a, 'at') ?? (throw ArgumentError('${kind.wire} needs at (a bar)'));
      final count = _int(a, 'count', hi: ArrangeAction.maxBars) ?? 1;
      if (a['from'] != null || a['to'] != null || a['dest'] != null) throw ArgumentError('${kind.wire} takes at and count');
      final bars = count == 1 ? 'bar $at' : 'bars $at-${at + count - 1}';
      return (ArrangeAction(kind, at: at, count: count),
          kind == ArrangeKind.insertBars ? 'Insert $count bar${count == 1 ? '' : 's'} at bar $at' : 'Delete $bars');
    case ArrangeKind.copyBars || ArrangeKind.moveBars:
      final from = _int(a, 'from') ?? (throw ArgumentError('${kind.wire} needs from, to and dest (bars)'));
      final to = _int(a, 'to') ?? from;
      final dest = _int(a, 'dest') ?? (throw ArgumentError('${kind.wire} needs dest: the bar it goes in before'));
      if (to < from) throw ArgumentError('to must be at or after from');
      if (to - from + 1 > ArrangeAction.maxBars) throw ArgumentError('at most ${ArrangeAction.maxBars} bars a call');
      if (a['at'] != null || a['count'] != null) throw ArgumentError('${kind.wire} takes from, to and dest');
      if (kind == ArrangeKind.moveBars && dest >= from && dest <= to + 1) {
        throw ArgumentError('bars $from-$to are already there: dest must be before bar $from or after bar ${to + 1}');
      }
      final bars = from == to ? 'bar $from' : 'bars $from-$to';
      return (ArrangeAction(kind, from: from, to: to, dest: dest),
          '${kind == ArrangeKind.copyBars ? 'Copy' : 'Move'} $bars before bar $dest');
  }
}

(AgentAction, String) _modulate(Map<String, Object?> a) {
  String? text(String k) {
    final v = a[k];
    if (v == null) return null;
    if (v is! String || v.isEmpty || v.length > 256) throw ArgumentError('$k must be a non-empty string');
    return v;
  }
  double? number(String k, double lo, double hi) {
    final v = a[k];
    if (v == null) return null;
    if (v is! num || !v.isFinite || v < lo || v > hi) throw ArgumentError('$k must be a number from $lo to $hi');
    return v.toDouble();
  }
  bool? flag(String k) {
    final v = a[k];
    if (v != null && v is! bool) throw ArgumentError('$k must be true or false');
    return v as bool?;
  }
  final device = text('device'), param = text('param'), track = text('track'), target = text('target');
  if ((device == null) == (track == null)) throw ArgumentError('give device and param, or track and target');
  if (device != null && (param == null || target != null)) throw ArgumentError('a device target needs param (and no target)');
  if (track != null && (target == null || param != null)) throw ArgumentError('a track target is volume or pan: give target');
  if (target != null && target != 'volume' && target != 'pan') throw ArgumentError('target is volume or pan');
  final what = device != null ? '$param' : '$target';
  final remove = flag('remove') ?? false;
  final source = text('source'), modulator = text('modulator');
  if (remove) {
    const allowed = {'device', 'param', 'track', 'target', 'modulator', 'remove'};
    final extra = a.keys.where((k) => !allowed.contains(k)).toList();
    if (extra.isNotEmpty) throw ArgumentError('remove takes the target (and modulator) only, not ${extra.join(', ')}');
    return (ModulateAction(device: device, param: param, track: track, target: target, modulator: modulator, remove: true),
        'Remove the modulation of $what');
  }
  if ((source == null) == (modulator == null)) throw ArgumentError('give source (${ModulateAction.sources.join(', ')}) or modulator');
  if (source != null && !ModulateAction.sources.contains(source)) {
    throw ArgumentError('source is one of ${ModulateAction.sources.join(', ')}');
  }
  final settings = <String, double>{};
  final kind = source;
  void only(Set<String> keys, String who) {
    for (final k in const ['shape', 'rate_hz', 'sync', 'retrigger', 'attack', 'decay', 'sustain', 'release', 'steps',
      'smooth', 'macro', 'value']) {
      if (a[k] != null && !keys.contains(k)) throw ArgumentError('$k is not a setting of $who');
    }
  }
  void sync() {
    final s = a['sync'];
    if (s == null) return;
    final i = ModulateAction.syncDivisions.indexOf(s is String ? s : '');
    if (i < 0) throw ArgumentError('sync is one of ${ModulateAction.syncDivisions.join(', ')}');
    settings['sync'] = i.toDouble();
  }
  var output = 0;
  switch (kind) {
    case 'lfo':
      only({'shape', 'rate_hz', 'sync', 'retrigger'}, 'an lfo');
      final shape = a['shape'];
      if (shape != null) {
        final i = ModulateAction.lfoShapes.indexOf(shape is String ? shape : '');
        if (i < 0) throw ArgumentError('shape is one of ${ModulateAction.lfoShapes.join(', ')}');
        settings['shape'] = i.toDouble();
      }
      if (number('rate_hz', 0.01, 40) case final r?) settings['rate'] = r;
      sync();
      if (flag('retrigger') case final r?) settings['mode'] = r ? 1 : 0;
    case 'envelope':
      only({'attack', 'decay', 'sustain', 'release'}, 'an envelope');
      if (number('attack', 0.001, 10) case final v?) settings['attack'] = v;
      if (number('decay', 0.001, 10) case final v?) settings['decay'] = v;
      if (number('sustain', 0, 1) case final v?) settings['sustain'] = v;
      if (number('release', 0.001, 10) case final v?) settings['release'] = v;
    case 'steps':
      only({'steps', 'sync', 'rate_hz'}, 'steps');
      final steps = a['steps'];
      if (steps != null) {
        if (steps is! List || steps.isEmpty || steps.length > 16 || steps.any((x) => x is! num || !x.isFinite || x < 0 || x > 1)) {
          throw ArgumentError('steps is a list of 1-16 values from 0 to 1');
        }
        settings['steps'] = steps.length.toDouble();
        for (var i = 0; i < steps.length; i++) {
          settings['s${i + 1}'] = (steps[i] as num).toDouble();
        }
      }
      if (number('rate_hz', 0.05, 40) case final r?) settings['rate'] = r;
      sync();
    case 'random':
      only({'rate_hz', 'sync', 'smooth'}, 'random');
      if (number('rate_hz', 0.05, 40) case final r?) settings['rate'] = r;
      sync();
      if (number('smooth', 0, 1) case final v?) settings['smooth'] = v;
    case 'macro':
      only({'macro', 'value'}, 'a macro');
      final m = _int(a, 'macro', hi: 8) ?? 1;
      output = m - 1;
      if (number('value', 0, 1) case final v?) settings['macro$m'] = v;
    default:
      // An existing modulator: its settings stay; only the link is made.
      only(const {}, 'an existing modulator (change its knobs with caw_set_parameter on its device)');
  }
  return (
    ModulateAction(device: device, param: param, track: track, target: target, source: source, modulator: modulator,
        depth: number('depth', -1, 1), bipolar: flag('bipolar'), settings: settings, output: output),
    'Modulate $what with ${source ?? modulator}',
  );
}

/// Each studio tool's help (agent_guide.dart's [cawToolHelp] takes them in).
const Map<String, ToolHelp> studioToolHelp = {
  'caw_cue': ToolHelp(
    'Point the user at a spot: loop bars X-Y, move the playhead there and play, with a question ("Does the bass '
        'sit right here?").',
    '{"from_bar": 9, "to_bar": 12, "play": true, "question": "Is this fill too busy?"}',
    'The loop range is an undoable edit; the playhead and playback are the user\'s again at once. Never asks above '
        'the default level.'
  ),
  'caw_batch': ToolHelp(
    'Several edits that belong together as one undoable step: place, edit_notes, set_clip, set_parameter, '
        'set_automation, set_track, set_device, add_device and the like.',
    '{"steps": [{"tool": "caw_set_track", "args": {"track": "l0k3x9q2a", "volume": 0.7}}, {"tool": "caw_set_parameter", "args": {"device": "d0k3x9q2a", "param": "cutoff", "value": 0.4}}]}',
    'Steps run in order on the same copy; one failing step lands nothing and names itself. It asks once, at the '
        'highest category of its steps. A step can\'t use a node an earlier step adds (its id is made on landing).'
  ),
  'caw_arrange': ToolHelp(
    'Make room, cut, duplicate or reorder whole bars across all tracks (clips, automation, markers, tempo, '
        'signatures and the loop move with them).',
    '{"action": "copy_bars", "from": 9, "to": 16, "dest": 17}',
    'Bars are as numbered now; copy and move insert (nothing is overwritten); delete_bars asks. Clips crossing an '
        'edge are split there (a split clip keeps its pattern).'
  ),
  'caw_list_projects': ToolHelp(
    'The user\'s other saved projects, to borrow ideas from: then caw_context, caw_read_notes or caw_harmony with '
        '"project": id read one without opening it.',
    '{}',
    'Read-only: nothing in another project changes, and caw_analyse renders only the open one.'
  ),
  'caw_audition': ToolHelp(
    'Hear what a track\'s instrument (with its effects) or a component does, per note: brightness, attack, decay, '
        'T60, the pitch heard and the harmonics.',
    '{"track": "l0k3x9q2a", "notes": [{"pitch": 48, "length_beats": 2}]}',
    'Offline, nothing kept; sends, buses and the master are left out. A "rendering" answer gives a job.'
  ),
  'caw_modulate': ToolHelp(
    'Move a knob over time in one call: an LFO (rate or sync, shape), envelope, steps, random or a macro, with depth; '
        'remove: true takes it off.',
    '{"device": "d0k3x9q2a", "param": "cutoff", "source": "lfo", "sync": "1/4", "shape": "triangle", "depth": 0.3}',
    'depth is a share of the knob\'s travel (-1 to 1); lfo and random swing both ways unless bipolar: false. The '
        'project\'s modulators and links are its root fields "modulators" and "modulation" (caw_read_node {"id": "root", "fields": '
        '["modulators"]}); pass a modulator\'s id as modulator to reuse it.'
  ),
  'caw_compare': ToolHelp(
    'Measure before you change the mix (mark), then after (against): the deltas show what your change did.',
    '{"mark": true, "start": {"bar": 9}, "end": {"bar": 13}, "per_track": true, "bands": "third", "focus_hz": 450}',
    'against re-measures the span (and bands and focus) the mark used; baselines last while the app runs. Octave '
        'bands are too coarse for a narrow EQ move: give focus_hz at its frequency, or bands: "third".'
  ),
};
