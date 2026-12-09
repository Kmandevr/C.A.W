// The connector's tools for plain requests and the user's own edits (owner, 2026-12-08: "put a kick here", and "pretty
// much anything that a user can do"): where the user is (caw_context), and the higher-level edits beyond the first
// five (caw_place, caw_edit_notes, caw_set_clip, caw_set_tempo, caw_set_automation), each read from the AI's arguments
// into an AgentAction the app turns into ops with its own model. Kept apart from agent_tools.dart, which lists them
// and sends their calls here.
import 'permissions.dart';
import 'tools.dart';
import 'workspace.dart';

const _str = {'type': 'string'};
const _num = {'type': 'number'};

Map<String, Object?> _obj(Map<String, Object?> props, [List<String> required = const []]) =>
    {'type': 'object', 'properties': props, if (required.isNotEmpty) 'required': required, 'additionalProperties': false};

/// A position: "playhead", a bar and beat (from 1), or sixteenth steps from the start.
/// A position: no type list (the reader checks it), to keep tools/list short.
const Map<String, Object?> positionSchema = {'description': '"playhead", {"bar": 9, "beat": 1} (1-based) or {"steps": n}'};

const Map<String, Object?> _noteSchema = {
  'type': 'object',
  'properties': {
    'pitch': {'type': 'number', 'minimum': 0, 'maximum': 127, 'description': 'MIDI note number; 60 is middle C'},
    'start_beats': {'type': 'number', 'minimum': 0, 'description': 'quarter notes after the position'},
    'length_beats': {'type': 'number', 'exclusiveMinimum': 0},
    'velocity': {'type': 'number', 'minimum': 0, 'maximum': 1},
  },
  'additionalProperties': false,
};

/// The tools this file adds, with the category their calls are checked as (null: checked by the edit they make).
final List<(McpTool, AgentCategory?)> moreToolDefs = [
  (const McpTool(name: 'caw_context', title: 'The song and where the user is', description: 'The whole song in '
      'musical terms: tracks with instruments and effects, clips as bars (1-based, inclusive), patterns as text, the '
      'loop range, tempo, time signature, the key the notes play, warnings, the playhead and the selection ("here", '
      '"this clip"), and a revision for if_changed_since.',
      inputSchema: {'type': 'object', 'additionalProperties': false}, readOnly: true, idempotent: true), AgentCategory.read),
  (McpTool(name: 'caw_place', title: 'Place notes or a clip', description: 'Places notes (or a clip of an existing '
      'pattern) on a track at a position. Notes go into the pattern of the clip playing there (every clip of it hears '
      'them), else into a new clip from the bar\'s start.',
      inputSchema: _obj({
        'track': _str,
        'at': {
          'description': '${positionSchema['description']}, or {"loop": true}: a new clip filling the loop range exactly, '
              'looping at the loop length the other clips there use (notes\' start_beats count from the loop\'s start)',
        },
        'notes': {'type': 'array', 'items': _noteSchema, 'maxItems': AgentNote.maxPerCall},
        'pattern': {..._str, 'description': 'a pattern node id: place a clip of it instead of notes'},
        'length_beats': {..._num, 'description': 'a new clip\'s length (default: whole bars around the notes)'},
      }, ['track'])), null),
  (McpTool(name: 'caw_edit_notes', title: 'Edit notes', description: 'Edits the notes of the pattern a clip plays at '
      'a track\'s position, or of a pattern by id (times from its start). add, euclid and random write notes; the '
      'others change those picked in "notes" (pitch, start_beats) or starting within span_beats. delete asks.',
      inputSchema: _obj({
        'action': {'type': 'string', 'enum': [for (final k in NoteEditKind.values) k.wire]},
        'track': _str,
        'pattern': {..._str, 'description': 'a pattern node id instead of track and at (not with at; note times '
            'are from the pattern start)'},
        'at': positionSchema,
        'notes': {'type': 'array', 'items': _noteSchema, 'maxItems': AgentNote.maxPerCall, 'description': 'add: the '
            'notes; otherwise the notes to change, each by pitch (left out: any) and start_beats after the position'},
        'span_beats': {..._num, 'description': 'instead of notes: every note starting this many beats from the position'},
        'by_beats': {..._num, 'description': 'move: later (negative: earlier) by quarter notes'},
        'by_semitones': {..._num, 'description': 'move: up (negative: down)'},
        'length_beats': {..._num, 'description': 'resize: the new length'},
        'by_length_beats': {..._num, 'description': 'resize: longer (negative: shorter) by'},
        'velocity': {..._num, 'description': 'velocity: the new velocity, 0-1'},
        'grid_beats': {..._num, 'description': 'quantize: the grid (default 0.25, sixteenths)'},
        'amount': {..._num, 'description': 'humanize: how much, 0-1 (default 0.1)'},
        'options': {'type': 'object', 'description': 'split: at_beats. euclid: pulses, steps, rotate, pitch, '
            'cell_beats. random: span_beats, cell_beats, low, high, density (0-1), seed (in the project key). '
            'arpeggiate: rate_beats, order (up, down, updown). chord_stamp: seventh. connect: glide (0-1). tremolo: '
            'cycle_beats, depth (0-1), wave (sine, triangle, square), repeat with rate_beats. vibrato: cents, hz, fade '
            '(0-1). invert_pitch: center (MIDI)'},
      }, ['action']), destructive: true), null),
  (McpTool(name: 'caw_set_clip', title: 'Change a clip', description: 'Changes a pattern or audio clip: only what is '
      'given. Move it (start, track), trim, loop, offset, mute, lock, name, pick a take; an audio clip also fades, '
      'gain, reverse, pitch_semitones and pitch_cents, and copy_to (another clip of the same audio there, on '
      'copy_track). split_at (alone) cuts a pattern or audio clip; join (alone) glues pattern clips. A locked clip '
      'changes only after lock: false.',
      inputSchema: _obj({
        'clip': {..._str, 'description': 'a clip or audio clip node id (caw_context, caw_read_node)'},
        'start': {...positionSchema, 'description': 'where it starts: ${positionSchema['description']}'},
        'track': {..._str, 'description': 'a track node id to move it to'},
        'length_beats': _num,
        'loop': {'type': 'boolean'},
        'loop_beats': {..._num, 'description': 'a pattern clip\'s own loop length; 0 loops at its pattern\'s length'},
        'offset_beats': {..._num, 'description': 'a pattern clip: how far into its pattern it starts'},
        'fade_in_seconds': _num,
        'fade_out_seconds': _num,
        'fade_in_curve': {'type': 'string', 'enum': fadeCurves},
        'fade_out_curve': {'type': 'string', 'enum': fadeCurves},
        'gain_db': {..._num, 'description': 'an audio clip\'s gain, -60 (silent) to 12'},
        'mute': {'type': 'boolean'},
        'lock': {'type': 'boolean'},
        'name': _str,
        'take': {'description': 'a take number (1 the oldest), "next" or "prev"', 'anyOf': [{'type': 'integer', 'minimum': 1},
          {'type': 'string', 'enum': ['next', 'prev']}]},
        'split_at': {...positionSchema, 'description': 'split it here (song time); a pattern clip\'s right part gets '
            'its own pattern'},
        'reverse': {'type': 'boolean', 'description': 'an audio clip played backwards'},
        'pitch_semitones': {'type': 'number', 'minimum': -24, 'maximum': 24},
        'pitch_cents': {'type': 'number', 'minimum': -100, 'maximum': 100},
        'copy_to': {...positionSchema, 'description': 'an audio clip: another clip of the same audio, placed here'},
        'copy_track': {..._str, 'description': 'the track for copy_to (default its own)'},
        'join': {'type': 'array', 'items': _str, 'maxItems': 64, 'description': 'clips on its track to glue to it'},
      }, ['clip']), idempotent: true), null),
  (McpTool(name: 'caw_set_tempo', title: 'Set the tempo', description: 'Sets the tempo (bpm; with at, a change '
      'there, ramp gliding to it), removes one (remove_tempo_at), sets the time signature ("7/8") from a bar (default '
      '1) or removes one (remove_time_signature_bar). Clips stay on their steps.',
      inputSchema: _obj({
        'bpm': {'type': 'number', 'minimum': 1, 'maximum': 999},
        'at': positionSchema,
        'ramp': {'type': 'boolean'},
        'remove_tempo_at': positionSchema,
        'time_signature': {'type': 'string', 'pattern': r'^\d{1,2}/\d{1,2}$', 'description': 'e.g. "4/4", "7/8"'},
        'bar': {'type': 'integer', 'minimum': 1},
        'remove_time_signature_bar': {'type': 'integer', 'minimum': 2},
      }), idempotent: true), null),
  (McpTool(name: 'caw_set_automation', title: 'Set automation', description: 'Sets or clears an automation lane\'s '
      'points: a track\'s volume (gain 0-3.98, 1 is 0 dB, times the fader) or pan (-1 to 1) with track and target, or a device\'s '
      'parameter with device and param. set (or add) adds points, replacing one at the same place, and makes the lane; '
      'remove takes out the points at the places given (points: [{at}]); clear removes points from..to, or the whole '
      'lane (asks). caw_read_node on a lane gives its points in bars and beats.',
      inputSchema: _obj({
        'action': {'type': 'string', 'enum': ['set', 'add', 'remove', 'clear']},
        'track': _str,
        'target': {'type': 'string', 'enum': ['volume', 'pan']},
        'device': {..._str, 'description': 'a device node id'},
        'param': _str,
        'points': {
          'type': 'array',
          'maxItems': AgentAutomationPoint.maxPerCall,
          'items': _obj({'at': positionSchema, 'value': _num,
            'curve': {'type': 'string', 'enum': AgentAutomationPoint.curves}}, ['at']),
        },
        'from': positionSchema,
        'to': positionSchema,
      }, ['action']), destructive: true), null),
];

/// The curves an audio clip's fades take (the project file's names).
const fadeCurves = ['linear', 'slow', 'fast', 's_curve', 'equal_power'];

/// The action and label of [name]'s call with arguments [a] when it is one of this file's edit tools, else null.
/// Throws [ArgumentError] for arguments that don't fit.
(AgentAction, String)? moreAction(String name, Map<String, Object?> a) {
  switch (name) {
    case 'caw_place':
      final track = _text(a, 'track')!;
      final rawAt = a['at'];
      final loop = rawAt is Map && rawAt['loop'] == true && rawAt.length == 1;
      final at = loop ? const AgentPosition.playhead() : AgentPosition.parse(rawAt);
      final pattern = _text(a, 'pattern', required: false);
      final raw = a['notes'];
      if (raw != null && raw is! List) throw ArgumentError('notes must be an array');
      final notes = [for (final n in (raw as List?) ?? const []) AgentNote.parse(n)];
      if (notes.length > AgentNote.maxPerCall) throw ArgumentError('at most ${AgentNote.maxPerCall} notes a call');
      if ((pattern == null) == notes.isEmpty) throw ArgumentError('give notes or a pattern, not both or neither');
      final length = a['length_beats'];
      if (length != null && (length is! num || !length.isFinite || length <= 0)) {
        throw ArgumentError('length_beats must be a number above 0');
      }
      if (loop && length != null) throw ArgumentError('a clip at the loop fills the loop range: leave length_beats out');
      final where = loop ? 'over the loop range' : _where(at);
      return (
        PlaceAction(track: track, at: at, notes: notes, pattern: pattern, lengthBeats: (length as num?)?.toDouble(),
            loop: loop),
        pattern != null ? 'Place pattern $pattern $where' : 'Place ${notes.length} note${notes.length == 1 ? '' : 's'} $where',
      );
    case 'caw_edit_notes':
      return _editNotes(a);
    case 'caw_set_clip':
      return _setClip(a);
    case 'caw_set_tempo':
      return _setTempo(a);
    case 'caw_set_automation':
      return _setAutomation(a);
  }
  return null;
}

(AgentAction, String) _editNotes(Map<String, Object?> a) {
  final kind = NoteEditKind.byWire(a['action']);
  if (kind == null) throw ArgumentError('action must be one of ${NoteEditKind.values.map((k) => k.wire).join(', ')}');
  final track = _text(a, 'track', required: false), pattern = _text(a, 'pattern', required: false);
  if ((track == null) == (pattern == null)) throw ArgumentError('give a track (with at) or a pattern, not both');
  if (pattern != null && a['at'] != null) throw ArgumentError('with a pattern, start_beats count from its start: leave at out');
  final at = AgentPosition.parse(a['at']);
  final raw = a['notes'];
  if (raw != null && raw is! List) throw ArgumentError('notes must be an array');
  final list = (raw as List?) ?? const [];
  if (list.length > AgentNote.maxPerCall) throw ArgumentError('at most ${AgentNote.maxPerCall} notes a call');
  double? number(String k, {double lo = -1048576, double hi = 1048576, bool positive = false}) {
    final v = a[k];
    if (v == null) return null;
    if (v is! num || !v.isFinite || v < lo || v > hi || (positive && v <= 0)) {
      throw ArgumentError('$k must be a number ${positive ? 'above 0' : 'from $lo'} to $hi');
    }
    return v.toDouble();
  }
  final span = number('span_beats', lo: 0, positive: true);
  final add = kind == NoteEditKind.add;
  if (add && list.isEmpty) throw ArgumentError('add needs notes');
  if (kind.writes && !add && (list.isNotEmpty || span != null)) throw ArgumentError('${kind.wire} writes new notes: leave notes and span_beats out');
  if (!kind.writes && list.isEmpty == (span == null)) throw ArgumentError('pick the notes with notes or span_beats, not both or neither');
  final rawOptions = a['options'];
  if (rawOptions != null && (rawOptions is! Map || rawOptions.length > 16 ||
      rawOptions.entries.any((e) => e.key is! String || (e.value is! num && e.value is! bool && e.value is! String)))) {
    throw ArgumentError('options is an object of up to 16 numbers, flags or words');
  }
  final action = EditNotesAction(
    kind: kind,
    track: track,
    pattern: pattern,
    at: at,
    notes: add ? [for (final n in list) AgentNote.parse(n)] : const [],
    picks: add ? const [] : [for (final n in list) NotePick.parse(n)],
    spanBeats: span,
    byBeats: number('by_beats') ?? 0,
    bySemitones: number('by_semitones', lo: -127, hi: 127) ?? 0,
    lengthBeats: number('length_beats', lo: 0, positive: true),
    byLengthBeats: number('by_length_beats'),
    velocity: number('velocity', lo: 0, hi: 1),
    gridBeats: number('grid_beats', lo: 0, hi: 64, positive: true),
    amount: number('amount', lo: 0, hi: 1),
    options: {for (final e in ((rawOptions as Map?) ?? const {}).entries) e.key as String: e.value},
  );
  switch (kind) {
    case NoteEditKind.move when action.byBeats == 0 && action.bySemitones == 0:
      throw ArgumentError('move needs by_beats or by_semitones');
    case NoteEditKind.resize when (action.lengthBeats == null) == (action.byLengthBeats == null):
      throw ArgumentError('resize needs length_beats or by_length_beats');
    case NoteEditKind.velocity when action.velocity == null:
      throw ArgumentError('velocity needs velocity (0-1)');
    default:
  }
  final count = list.length;
  final what = list.isEmpty ? 'notes' : '$count note${count == 1 ? '' : 's'}';
  final where = pattern != null ? 'in pattern $pattern' : 'on track $track ${_where(at)}';
  final verb = switch (kind) {
    NoteEditKind.add => 'Add',
    NoteEditKind.invertUp => 'Invert up',
    NoteEditKind.invertDown => 'Invert down',
    NoteEditKind.velocity => 'Set the velocity of',
    NoteEditKind.euclid || NoteEditKind.random => 'Write ${kind.wire} notes',
    NoteEditKind.chordStamp => 'Stamp chords on',
    NoteEditKind.invertPitch => 'Mirror the pitch of',
    _ => '${kind.wire[0].toUpperCase()}${kind.wire.substring(1)}',
  };
  return (action, '$verb $what $where');
}

(AgentAction, String) _setClip(Map<String, Object?> a) {
  final clip = _text(a, 'clip')!;
  double? number(String k, double lo, double hi, {bool positive = false}) {
    final v = a[k];
    if (v == null) return null;
    if (v is! num || !v.isFinite || v < lo || v > hi || (positive && v <= 0)) {
      throw ArgumentError('$k must be a number ${positive ? 'above' : 'from'} $lo to $hi');
    }
    return v.toDouble();
  }
  bool? flag(String k) {
    final v = a[k];
    if (v != null && v is! bool) throw ArgumentError('$k must be true or false');
    return v as bool?;
  }
  String? curve(String k) {
    final v = a[k];
    if (v != null && !fadeCurves.contains(v)) throw ArgumentError('$k must be one of ${fadeCurves.join(', ')}');
    return v as String?;
  }
  final action = SetClipAction(
    clip: clip,
    start: a['start'] == null ? null : AgentPosition.parse(a['start']),
    track: _text(a, 'track', required: false),
    lengthBeats: number('length_beats', 0, 1048576, positive: true),
    loop: flag('loop'),
    loopBeats: number('loop_beats', 0, 1048576),
    offsetBeats: number('offset_beats', 0, 1048576),
    fadeIn: number('fade_in_seconds', 0, 3600),
    fadeOut: number('fade_out_seconds', 0, 3600),
    fadeInCurve: curve('fade_in_curve'),
    fadeOutCurve: curve('fade_out_curve'),
    gainDb: number('gain_db', -60, 12),
    mute: flag('mute'),
    lock: flag('lock'),
    name: _text(a, 'name', required: false),
    take: switch (a['take']) {
      null => null,
      final int n when n >= 1 => n,
      'next' || 'prev' => a['take'],
      _ => throw ArgumentError('take is a take number from 1, "next" or "prev"'),
    },
    splitAt: a['split_at'] == null ? null : AgentPosition.parse(a['split_at']),
    join: switch (a['join']) {
      null => const [],
      final List l when l.isNotEmpty && l.length <= 64 && l.every((x) => x is String) => l.cast<String>(),
      _ => throw ArgumentError('join is a list of 1-64 clip node ids'),
    },
    reverse: flag('reverse'),
    pitchSemitones: number('pitch_semitones', -24, 24),
    pitchCents: number('pitch_cents', -100, 100),
    copyTo: a['copy_to'] == null ? null : AgentPosition.parse(a['copy_to']),
    copyTrack: _text(a, 'copy_track', required: false),
  );
  if (a['copy_track'] != null && a['copy_to'] == null) throw ArgumentError('copy_track goes with copy_to');
  if (a.keys.every((k) => k == 'clip')) throw ArgumentError('give at least one thing to change');
  if ((a['split_at'] != null || a['join'] != null) && a.length > 2) throw ArgumentError('split_at and join each go alone');
  return (action, a['split_at'] != null ? 'Split clip $clip ${_where(action.splitAt!)}'
      : a['join'] != null ? 'Join ${action.join.length + 1} clips'
      : action.copyTo != null ? 'Copy audio clip $clip ${_where(action.copyTo!)}' : 'Change clip $clip');
}

(AgentAction, String) _setTempo(Map<String, Object?> a) {
  final bpm = a['bpm'];
  if (bpm != null && (bpm is! num || !bpm.isFinite || bpm < 1 || bpm > 999)) throw ArgumentError('bpm must be from 1 to 999');
  final ramp = a['ramp'];
  if (ramp != null && ramp is! bool) throw ArgumentError('ramp must be true or false');
  if ((a['at'] != null || ramp != null) && bpm == null) throw ArgumentError('at and ramp go with bpm');
  (int, int)? sig;
  final ts = a['time_signature'];
  if (ts != null) {
    final m = ts is String ? RegExp(r'^(\d{1,2})/(\d{1,2})$').firstMatch(ts.trim()) : null;
    if (m == null) throw ArgumentError('time_signature looks like "4/4" or "7/8"');
    sig = (int.parse(m[1]!), int.parse(m[2]!));
  }
  int? bar(String k, int lo) {
    final v = a[k];
    if (v == null) return null;
    if (v is! int || v < lo) throw ArgumentError('$k must be a whole bar number from $lo');
    return v;
  }
  final from = bar('bar', 1);
  if (from != null && sig == null) throw ArgumentError('bar goes with time_signature');
  final action = SetTempoAction(
    bpm: (bpm as num?)?.toDouble(),
    at: a['at'] == null ? null : AgentPosition.parse(a['at']),
    ramp: ramp as bool?,
    removeTempoAt: a['remove_tempo_at'] == null ? null : AgentPosition.parse(a['remove_tempo_at']),
    signature: sig,
    bar: from ?? 1,
    removeSignatureBar: bar('remove_time_signature_bar', 2),
  );
  if (bpm == null && sig == null && action.removeTempoAt == null && action.removeSignatureBar == null) {
    throw ArgumentError('give bpm, time_signature, remove_tempo_at or remove_time_signature_bar');
  }
  return (
    action,
    [
      if (bpm != null) 'Tempo $bpm BPM${action.at == null ? '' : ' ${_where(action.at!)}'}',
      if (action.removeTempoAt != null) 'Remove the tempo change ${_where(action.removeTempoAt!)}',
      if (sig != null) 'Time signature ${sig.$1}/${sig.$2} from bar ${action.bar}',
      if (action.removeSignatureBar != null) 'Remove the time signature change at bar ${action.removeSignatureBar}',
    ].join('; '),
  );
}

(AgentAction, String) _setAutomation(Map<String, Object?> a) {
  final verb = a['action'] == 'add' ? 'set' : a['action'];
  if (verb != 'set' && verb != 'clear' && verb != 'remove') throw ArgumentError('action must be set, add, remove or clear');
  final track = _text(a, 'track', required: false), device = _text(a, 'device', required: false);
  final target = a['target'], param = _text(a, 'param', required: false);
  if (track != null) {
    if (device != null || param != null) throw ArgumentError('give track and target, or device and param');
    if (target != 'volume' && target != 'pan') throw ArgumentError('target must be volume or pan');
  } else {
    if (device == null || param == null || target != null) throw ArgumentError('give track and target, or device and param');
  }
  final raw = a['points'];
  if (raw != null && raw is! List) throw ArgumentError('points must be an array');
  final list = (raw as List?) ?? const [];
  if (list.length > AgentAutomationPoint.maxPerCall) throw ArgumentError('at most ${AgentAutomationPoint.maxPerCall} points a call');
  if (verb == 'remove') {
    if (list.isEmpty) throw ArgumentError('remove needs points: [{at}]');
    if (a['from'] != null || a['to'] != null) throw ArgumentError('from and to go with clear');
    final at = [
      for (final p in list)
        if (p is Map && p['at'] != null) AgentPosition.parse(p['at']) else throw ArgumentError('each point to remove is {at}'),
    ];
    final lane = track != null ? '$target of track $track' : '$param of device $device';
    return (
      SetAutomationAction(track: track, target: target as String?, device: device, param: param, removeAt: at),
      'Remove ${at.length} automation point${at.length == 1 ? '' : 's'} of $lane',
    );
  }
  final clear = verb == 'clear';
  if (!clear && list.isEmpty) throw ArgumentError('set needs points');
  if (clear && list.isNotEmpty) throw ArgumentError('clear takes from and to, not points');
  if (!clear && (a['from'] != null || a['to'] != null)) throw ArgumentError('from and to go with clear');
  if (clear && (a['from'] == null) != (a['to'] == null)) throw ArgumentError('give both from and to, or neither');
  final action = SetAutomationAction(
    track: track,
    target: target as String?,
    device: device,
    param: param,
    clear: clear,
    points: [for (final p in list) AgentAutomationPoint.parse(p)],
    from: a['from'] == null ? null : AgentPosition.parse(a['from']),
    to: a['to'] == null ? null : AgentPosition.parse(a['to']),
  );
  final lane = track != null ? '$target of track $track' : '$param of device $device';
  return (
    action,
    clear
        ? (action.from == null ? 'Remove the automation of $lane' : 'Clear automation of $lane')
        : 'Automate $lane (${list.length} point${list.length == 1 ? '' : 's'})',
  );
}

String _where(AgentPosition at) =>
    at.isPlayhead ? 'at the playhead' : at.bar != null ? 'at bar ${at.bar} beat ${_n(at.beat!)}' : 'at step ${_n(at.steps!)}';

String _n(double v) => v == v.roundToDouble() ? '${v.round()}' : '$v';

String? _text(Map<String, Object?> a, String k, {bool required = true}) {
  final v = a[k];
  if (v == null && !required) return null;
  if (v is! String || v.isEmpty || v.length > 256) throw ArgumentError('$k must be a non-empty string of at most 256 characters');
  return v;
}
