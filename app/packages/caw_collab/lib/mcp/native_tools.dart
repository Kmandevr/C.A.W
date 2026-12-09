// The connector's tools for what the user does in the app beyond notes and clips (owner, 2026-12-08: "every tool at
// its disposal that it can do natively"): the song's own settings (key, master volume, loop range, markers and
// sections) and deletes; and levelling, mastering and a mix check, which measure and act in one call. Each edit call
// is read into an AgentAction the app makes with its own model; agent_tools.dart lists them and sends their calls here.
import 'more_tools.dart' show positionSchema;
import 'permissions.dart';
import 'tools.dart';
import 'workspace.dart';

const _str = {'type': 'string'};

Map<String, Object?> _obj(Map<String, Object?> props, [List<String> required = const []]) =>
    {'type': 'object', 'properties': props, if (required.isNotEmpty) 'required': required, 'additionalProperties': false};

/// The tools this file adds, with the category their calls are checked as (null: checked by the edit they make).
final List<(McpTool, AgentCategory?)> nativeToolDefs = [
  (McpTool(name: 'caw_set_song', title: 'Song settings', description: 'The song\'s own settings, only those given: '
      'its key label, the master volume (linear, 1 is 0 dB), the loop range (false removes it), markers and sections '
      '(a marker with end is a section; with id it changes or removes that one), and ai_note. One undoable edit.',
      inputSchema: _obj({
        'key': {..._str, 'description': '"A minor", "F# major"'},
        'master_volume': {'type': 'number', 'minimum': 0, 'maximum': agentMaxTrackGain},
        'loop': {'description': '{on?, start?, end?} or false', 'anyOf': [
          {'type': 'boolean', 'const': false},
          _obj({'on': {'type': 'boolean'}, 'start': positionSchema, 'end': positionSchema}),
        ]},
        'markers': {'type': 'array', 'maxItems': 64, 'items': _obj({'id': _str, 'at': positionSchema,
          'end': positionSchema, 'name': _str, 'color': {'type': 'integer', 'minimum': 0, 'maximum': 7},
          'remove': {'type': 'boolean'}})},
        'ai_note': {..._str, 'maxLength': 4000, 'description': 'the whole AI note: what you learnt about this song and '
            'the user\'s style, for the next AI ("" clears it)'},
        'swing': AgentSwing.schema,
      }), destructive: true, idempotent: true), null),
  (McpTool(name: 'caw_duplicate_pattern', title: 'Duplicate a pattern', description: 'A new pattern copied from '
      'another: name (default "<name> copy"), transpose in semitones, and optionally only a range of it (from_bar..to_bar, '
      'both included, or from_beats..to_beats, the end not included), moved to start the copy. Place it with caw_place.',
      inputSchema: _obj({
        'pattern': {..._str, 'description': 'the pattern node id to copy'},
        'name': {..._str, 'minLength': 1, 'maxLength': 120},
        'transpose': {'type': 'integer', 'minimum': -48, 'maximum': 48},
        'from_bar': {'type': 'integer', 'minimum': 1},
        'to_bar': {'type': 'integer', 'minimum': 1},
        'from_beats': {'type': 'number', 'minimum': 0},
        'to_beats': {'type': 'number', 'exclusiveMinimum': 0},
      }, ['pattern'])), null),
  (McpTool(name: 'caw_set_swing', title: 'Swing', description: 'Swing as a playback setting: the song\'s (project: '
      'true) and the own swing of tracks, clips or patterns by node id. Off-beat notes play late on a 1/8 or 1/16 grid; '
      'no note moves in a pattern, so "follow" or another amount puts it back. A part\'s own swing wins over the '
      'song\'s (nearest first: clip, pattern, track, song). One undoable edit.',
      inputSchema: _obj({
        'project': {'type': 'boolean', 'description': 'set the song\'s swing'},
        'ids': {'type': 'array', 'maxItems': 64, 'items': _str, 'description': 'track, clip or pattern node ids'},
        'swing': AgentSwing.schema,
      }, ['swing']), idempotent: true), null),
  (McpTool(name: 'caw_delete', title: 'Delete', description: 'Deletes by node id: tracks (tracks in a deleted folder '
      'move up), clips, audio clips, devices, patterns no clip plays, automation lanes, sends, and markers by their '
      'id. Asks the user like any delete; one undoable edit.',
      inputSchema: _obj({'ids': {'type': 'array', 'items': _str, 'minItems': 1, 'maxItems': 64}}, ['ids']),
      destructive: true), null),
];

const Map<String, Object?> _span = {
  'start': positionSchema,
  'end': {'description': 'not included; default the loop range, else the song, cut to 20 s'},
  'length_beats': {'type': 'number'},
  'pre_roll_bars': {'type': 'number', 'minimum': 0, 'maximum': 8, 'description': 'played first and cut off (default 2)'},
  'job': {'type': 'string', 'description': 'a job id a call answered "rendering" with: its result'},
};

/// The levelling, mastering and mix-check tools: each renders and measures in the call ([AgentMixer]).
final List<(McpTool, AgentCategory?)> mixToolDefs = [
  (McpTool(name: 'caw_level', title: 'Level tracks', description: 'Measures each track\'s loudness, sets the faders '
      'to targets (LUFS, or dB against another track) or balances them (a fader trims its volume automation), '
      're-measures, and returns a before and after table. One undoable edit.',
      inputSchema: _obj({
        ..._span,
        'targets': {'type': 'array', 'maxItems': 64, 'items': _obj({'track': _str,
          'lufs': {'type': 'number', 'minimum': -60, 'maximum': 0},
          'db': {'type': 'number', 'minimum': -40, 'maximum': 40, 'description': 'against relative_to'},
          'relative_to': {..._str, 'description': 'a track id'}}, ['track'])},
        'balance': {'type': 'boolean', 'description': 'every track (or those in tracks) to the same loudness'},
        'tracks': {'type': 'array', 'items': _str, 'maxItems': 64},
      }), destructive: true), null),
  (McpTool(name: 'caw_master', title: 'Master', description: 'Adds or tunes the master chain\'s built-in EQ (a low '
      'cut), compressor and limiter to reach target_lufs (default -14) under true_peak_db (default -1), re-measures and '
      'returns the result. One undoable edit.',
      inputSchema: _obj({
        ..._span,
        'target_lufs': {'type': 'number', 'minimum': -30, 'maximum': -5},
        'true_peak_db': {'type': 'number', 'minimum': -9, 'maximum': 0},
      }), destructive: true), null),
  (McpTool(name: 'caw_mix_check', title: 'Mix check', description: 'Listens to the mix and each track: clipping, '
      'loudness and true peak, phone-speaker audibility per track, masking (tracks loud in the same octave bands), '
      'stereo width and correlation, with suggestions. Changes nothing.',
      inputSchema: _obj(_span), readOnly: true, idempotent: true), AgentCategory.read),
];

/// The action and label of [name]'s call with arguments [a] when it is one of this file's edit tools, else null.
/// Throws [ArgumentError] for arguments that don't fit.
(AgentAction, String)? nativeAction(String name, Map<String, Object?> a) {
  switch (name) {
    case 'caw_set_song':
      final key = a['key'], volume = a['master_volume'], loop = a['loop'], markers = a['markers'], note = a['ai_note'];
      final swing = a['swing'] == null ? null : AgentSwing.parse(a['swing']);
      if (note != null && (note is! String || note.length > 4000)) throw ArgumentError('ai_note is text of at most 4000 characters');
      if (key != null && (key is! String || key.isEmpty || key.length > 24)) throw ArgumentError('key is like "A minor"');
      if (volume != null && (volume is! num || !volume.isFinite || volume < 0 || volume > agentMaxTrackGain)) {
        throw ArgumentError('master_volume is a linear gain from 0 to $agentMaxTrackGain (1 is 0 dB)');
      }
      if (loop != null && loop != false && loop is! Map) throw ArgumentError('loop is {on?, start?, end?} or false');
      if (markers != null && (markers is! List || markers.length > 64)) throw ArgumentError('markers is a list of up to 64');
      final l = loop is Map ? loop : null;
      final on = l?['on'];
      if (on != null && on is! bool) throw ArgumentError('loop.on is true or false');
      final action = SetSongAction(
        key: key as String?,
        masterVolume: (volume as num?)?.toDouble(),
        clearLoop: loop == false,
        loopOn: on as bool?,
        loopStart: l?['start'] == null ? null : AgentPosition.parse(l!['start']),
        loopEnd: l?['end'] == null ? null : AgentPosition.parse(l!['end']),
        markers: [for (final m in (markers as List?) ?? const []) AgentMarker.parse(m)],
        aiNote: note as String?,
        swing: swing,
      );
      if (key == null && volume == null && loop == null && action.markers.isEmpty && note == null && swing == null) {
        throw ArgumentError('give key, master_volume, loop, markers, ai_note or swing');
      }
      return (action, [
        if (key != null) 'Key $key',
        if (volume != null) 'Master volume $volume',
        if (loop == false) 'Remove the loop range' else if (loop != null) 'Loop range',
        if (action.markers.isNotEmpty) '${action.markers.length} marker change${action.markers.length == 1 ? '' : 's'}',
        if (note != null) 'Update the AI note',
        if (swing != null) 'Swing ${swing.label}',
      ].join('; '));
    case 'caw_set_swing':
      final swing = AgentSwing.parse(a['swing']);
      final project = a['project'], ids = a['ids'];
      if (project != null && project is! bool) throw ArgumentError('project is true or false');
      if (ids != null && (ids is! List || ids.length > 64 || ids.any((x) => x is! String || x.isEmpty))) {
        throw ArgumentError('ids is a list of up to 64 node ids (tracks, clips or patterns)');
      }
      final list = ((ids as List?) ?? const []).cast<String>().toSet().toList();
      if (project != true && list.isEmpty) throw ArgumentError('give project: true or ids');
      if (project == true && swing.follow) throw ArgumentError('the song has nothing to follow: give "off" or an amount');
      return (SetSwingAction(project: project == true, ids: list, swing: swing), [
        if (project == true) 'Song swing ${swing.label}',
        if (list.isNotEmpty) 'Swing ${swing.label} on ${list.length == 1 ? list.single : '${list.length} parts'}',
      ].join('; '));
    case 'caw_duplicate_pattern':
      final pattern = a['pattern'], pname = a['name'], transpose = a['transpose'] ?? 0;
      if (pattern is! String || pattern.isEmpty) throw ArgumentError('pattern is a pattern node id');
      if (pname != null && (pname is! String || pname.trim().isEmpty || pname.length > 120)) {
        throw ArgumentError('name is text of 1-120 characters');
      }
      if (transpose is! int || transpose < -48 || transpose > 48) throw ArgumentError('transpose is whole semitones, -48 to 48');
      int? bar(String k) {
        final v = a[k];
        if (v == null) return null;
        if (v is! int || v < 1) throw ArgumentError('$k is a bar number from 1');
        return v;
      }
      double? beats(String k) {
        final v = a[k];
        if (v == null) return null;
        if (v is! num || !v.isFinite || v < 0) throw ArgumentError('$k is a number of beats from 0');
        return v.toDouble();
      }
      final fromBar = bar('from_bar'), toBar = bar('to_bar'), fromBeats = beats('from_beats'), toBeats = beats('to_beats');
      if ((fromBar != null || toBar != null) && (fromBeats != null || toBeats != null)) {
        throw ArgumentError('give the range in bars or in beats, not both');
      }
      if (fromBar != null && toBar != null && toBar < fromBar) throw ArgumentError('to_bar is before from_bar');
      if (fromBeats != null && toBeats != null && toBeats <= fromBeats) throw ArgumentError('to_beats must be after from_beats');
      final action = DuplicatePatternAction(pattern: pattern, name: (pname as String?)?.trim(), transpose: transpose,
          fromBar: fromBar, toBar: toBar, fromSteps: fromBeats == null ? null : fromBeats * 4,
          toSteps: toBeats == null ? null : toBeats * 4);
      return (action, 'Duplicate pattern${pname == null ? '' : ' as $pname'}${transpose == 0 ? '' : ', ${transpose > 0 ? '+' : ''}$transpose semitones'}');
    case 'caw_delete':
      final ids = a['ids'];
      if (ids is! List || ids.isEmpty || ids.length > 64 || ids.any((x) => x is! String || x.isEmpty)) {
        throw ArgumentError('ids is a list of 1-64 node ids');
      }
      return (DeleteAction(ids.cast<String>().toSet().toList()), 'Delete ${ids.length == 1 ? ids.single : '${ids.length} items'}');
  }
  return null;
}
