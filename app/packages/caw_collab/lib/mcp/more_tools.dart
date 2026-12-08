// The connector's tools for plain requests and the user's own edits (owner, 2026-12-08: "put a kick here", and "pretty
// much anything that a user can do"): where the user is (caw_context), and the higher-level edits beyond the first
// five, each read from the AI's arguments into an AgentAction the app turns into ops with its own model. Kept apart
// from agent_tools.dart, which lists them and sends their calls here.
import 'permissions.dart';
import 'tools.dart';
import 'workspace.dart';

const _str = {'type': 'string'};
const _num = {'type': 'number'};

Map<String, Object?> _obj(Map<String, Object?> props, [List<String> required = const []]) =>
    {'type': 'object', 'properties': props, if (required.isNotEmpty) 'required': required, 'additionalProperties': false};

/// A position: "playhead", a bar and beat (from 1), or sixteenth steps from the start.
const Map<String, Object?> positionSchema = {
  'description': '"playhead", {"bar": 1.., "beat": 1..} (the beat in the bar\'s own signature units, fractions '
      'allowed) or {"steps": sixteenths from the start}',
  'anyOf': [
    {'type': 'string', 'enum': ['playhead']},
    {
      'type': 'object',
      'properties': {'bar': {'type': 'integer', 'minimum': 1}, 'beat': {'type': 'number', 'minimum': 1}, 'steps': {'type': 'number', 'minimum': 0}},
      'additionalProperties': false,
    },
  ],
};

const Map<String, Object?> _noteSchema = {
  'type': 'object',
  'properties': {
    'pitch': {'type': 'number', 'minimum': 0, 'maximum': 127, 'description': 'MIDI note number; 60 is middle C'},
    'start_beats': {'type': 'number', 'minimum': 0, 'description': 'quarter notes after the position'},
    'length_beats': {'type': 'number', 'exclusiveMinimum': 0},
    'velocity': {'type': 'number', 'minimum': 0, 'maximum': 1},
  },
  'required': ['pitch'],
  'additionalProperties': false,
};

/// The tools this file adds, with the category their calls are checked as (null: checked by the edit they make).
final List<(McpTool, AgentCategory?)> moreToolDefs = [
  (const McpTool(name: 'caw_context', title: 'Where the user is', description: 'The playhead (bar, beat, seconds), '
      'whether it plays, the selected tracks, clips and notes, the loop range and time selection, the tempo and the '
      'time signature: what "here", "this track" or "this clip" mean in the user\'s request.',
      inputSchema: {'type': 'object', 'additionalProperties': false}, readOnly: true, idempotent: true), AgentCategory.read),
  (McpTool(name: 'caw_place', title: 'Place notes or a clip', description: 'Places notes (or a clip of an existing '
      'pattern) on a track at a position: the playhead, a bar and beat, or steps. Notes go into the pattern of the '
      'clip playing there (every clip of that pattern hears them), or into a new pattern clip from the bar\'s start '
      'when none plays there. One undoable edit.',
      inputSchema: _obj({
        'track': _str,
        'at': positionSchema,
        'notes': {'type': 'array', 'items': _noteSchema, 'maxItems': AgentNote.maxPerCall},
        'pattern': {..._str, 'description': 'a pattern node id: place a clip of it instead of notes'},
        'length_beats': {..._num, 'description': 'a new clip\'s length (default: whole bars around the notes)'},
      }, ['track'])), null),
];

/// The action and label of [name]'s call with arguments [a] when it is one of this file's edit tools, else null.
/// Throws [ArgumentError] for arguments that don't fit.
(AgentAction, String)? moreAction(String name, Map<String, Object?> a) {
  switch (name) {
    case 'caw_place':
      final track = _text(a, 'track')!;
      final at = AgentPosition.parse(a['at']);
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
      final where = at.isPlayhead ? 'at the playhead' : at.bar != null ? 'at bar ${at.bar} beat ${_n(at.beat!)}' : 'at step ${_n(at.steps!)}';
      return (
        PlaceAction(track: track, at: at, notes: notes, pattern: pattern, lengthBeats: (length as num?)?.toDouble()),
        pattern != null ? 'Place pattern $pattern $where' : 'Place ${notes.length} note${notes.length == 1 ? '' : 's'} $where',
      );
  }
  return null;
}

String _n(double v) => v == v.roundToDouble() ? '${v.round()}' : '$v';

String? _text(Map<String, Object?> a, String k, {bool required = true}) {
  final v = a[k];
  if (v == null && !required) return null;
  if (v is! String || v.isEmpty || v.length > 256) throw ArgumentError('$k must be a non-empty string of at most 256 characters');
  return v;
}
