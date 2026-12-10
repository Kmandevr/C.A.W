// C.A.W's tools for AI clients: read the open project (summary, tracks, any node, pattern text, notes in bars and
// beats, harmony, the schema, templates and components), change it through higher-level tools (add a track, write a
// pattern, set a parameter, a track's mix, add a device) or tree ops, follow and undo its own edits, the connector's
// status and guide, and render and analyse. Every call passes the user's permissions first.
import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import '../ids.dart' show rootId;
import '../tree.dart';
import '../ops.dart' show InsertOp, MoveOp, Op, SetOp, TextOp;
import 'agent_guide.dart';
import 'bounce_tools.dart';
import 'branch_tools.dart';
import 'chat_tools.dart';
import 'context_tools.dart';
import 'edits.dart';
import 'messages.dart';
import 'more_tools.dart';
import 'native_tools.dart';
import 'permissions.dart';
import 'settings.dart';
import 'studio_tools.dart';
import 'tools.dart';
import 'workspace.dart';

/// The guide every client gets (`instructions` in `server/discover` and `initialize`), the same full guide caw_help
/// returns: [cawGuideLead] (it stands on its own within 512 characters), the workflow, the facts and every tool with
/// an example call and its pitfalls, about 9,000 characters. [Assumption] No client documents a limit on
/// `instructions`; a client that keeps only the start keeps the lead, which points to the tools.
final String cawAgentInstructions = cawGuide(CawAgentTools.toolNames, full: true);

/// The first paragraph of caw-server's guide, put before [cawAgentInstructions].
const String cawServerInstructionsLead = 'On caw-server these tools read one live session and cannot change it yet.';

/// The connector's tool host, for one AI identity.
class CawAgentTools implements McpToolHost {
  CawAgentTools({required this.workspace, required this.book, required this.settings, this.agent = AgentIdentity.local,
      this.renderReplyWait = const Duration(seconds: 60), this.context, this.branches, this.chat});

  /// The live session's chat (caw_chat_read, caw_chat_send); null where there is none (caw-server, tests).
  final AgentChat? chat;

  final AgentWorkspace workspace;

  /// The open project's local branches (caw_branch); null where there are none (caw-server, tests).
  final AgentBranches? branches;

  /// The user's context on this device (persona, about me, files, the user notes); null where there is none
  /// (caw-server, tests).
  final AgentContextStore? context;
  final AgentEditBook book;
  final ConnectorSettings Function() settings;
  final AgentIdentity agent;

  /// How long a render or analysis call waits before it answers "rendering" with a job id to ask again with: well
  /// under the public tunnel's wait ([Assumption] Cloudflare's proxy gives up after about 100 s; its error 524 page
  /// cites 100-120 s, checked 2026-12-08), so a long render never loses its answer.
  final Duration renderReplyWait;

  final _jobs = <String, Future<RenderOutcome>>{};
  int _jobSeq = 0;
  /// The AI's notes to the user (`caw_note`), for the app's activity panel.
  final AgentMessages messages = AgentMessages();

  /// The most characters one tool result carries.
  static const maxResultChars = 200000;

  /// Field values longer than this (as JSON) are left out of a node listing; caw_read_node with `field` reads one.
  static const maxInlineValue = 2000;

  static const _empty = {'type': 'object', 'additionalProperties': false};

  static const _opsSchema = {
    'type': 'array',
    'minItems': 1,
    'description': 'Ops applied in order. set: {op, node, field, value}. insert: {op, parent, list, kind, fields, '
        'node?, key?} (node id and key are made when left out; a key left out appends). move: {op, node, parent, list, '
        'key?}. delete: {op, node}. revive: {op, node}. The project node is "root".',
    'items': {
      'type': 'object',
      'properties': {
        'op': {'type': 'string', 'enum': ['set', 'insert', 'move', 'delete', 'revive', 'text']},
      },
      'required': ['op'],
    },
  };

  static const _spanProps = {
    'start': positionSchema,
    'end': {'description': 'not included; or length_beats / length_seconds. Default: the loop range, else the song'},
    'length_beats': {'type': 'number'},
    'length_seconds': {'type': 'number', 'maximum': 600},
    'track': {'type': 'string', 'description': 'that track alone; left out, the mix'},
    'tail_seconds': {'type': 'number', 'maximum': 10},
    'pre_roll_bars': _preRoll,
  };

  static const _preRoll = {'type': 'number', 'minimum': 0, 'maximum': 8, 'description': 'played first and cut off, '
      'so effects are warm (default 2)'};

  static const _jobProp = {'type': 'string', 'description': 'a job id a call answered "rendering" with: its result'};

  static const _analyseSchema = {
    'type': 'object',
    'properties': {
      ..._spanProps,
      'timing': {'type': 'boolean', 'description': 'each track\'s attacks against its notes, early and late in ms'},
      'job': _jobProp,
    },
    'additionalProperties': false,
  };

  static const _renderSchema = {
    'type': 'object',
    'properties': {
      ..._spanProps,
      'destination': {'type': 'string', 'enum': ['project', 'library'], 'description': 'project: the project\'s audio '
          'files (default); library: a folder of the file library (sample packs)'},
      'folder': {'type': 'string', 'description': 'the library folder (a sample pack) to save into'},
      'name': {'type': 'string', 'maxLength': 64},
      'place_track': {'type': 'string', 'description': 'put the file on this track as an audio clip'},
      'place_at': positionSchema,
      'job': _jobProp,
    },
    'additionalProperties': false,
  };

  static Map<String, Object?> _obj(Map<String, Object?> props, [List<String> required = const []]) =>
      {'type': 'object', 'properties': props, if (required.isNotEmpty) 'required': required, 'additionalProperties': false};

  static const _str = {'type': 'string'};

  /// A sidechain key's fields ([AgentKey.parse]): `layer` is read as `track`, as a device's key reads back.
  static const _keyProps = {
    'track': {'type': 'string', 'description': 'the key track\'s id'},
    'layer': {'type': 'string', 'description': 'the same as track'},
    'tap': {'type': 'string', 'enum': ['pre', 'post']},
  };

  /// Each tool with the category the permission check gives it (null: always allowed, it shows only the AI's own
  /// requests and the connector's settings; edit tools are checked by what the edit does).
  static final Map<String, (McpTool, AgentCategory?)> _defs = {
    for (final d in <(McpTool, AgentCategory?)>[
      (const McpTool(name: 'caw_status', title: 'Connector status', description: 'What runs without asking, the limits, '
          'whether a project is open, requests waiting for the user, and whether rendering is available.',
          inputSchema: _empty, readOnly: true, idempotent: true), null),
      (const McpTool(name: 'caw_project_summary', title: 'Project summary', description: 'The open project: its own '
          'fields (tempo, key, name...), and its tracks and patterns by id and name.',
          inputSchema: _empty, readOnly: true, idempotent: true), AgentCategory.read),
      (const McpTool(name: 'caw_list_tracks', title: 'List tracks', description: 'Every track with its fields and how '
          'many clips, devices, sends and lanes it holds.', inputSchema: _empty, readOnly: true, idempotent: true),
          AgentCategory.read),
      (McpTool(name: 'caw_read_node', title: 'Read a node', description: 'One node of the project tree ("root" for the '
          'project): kind, fields and children, to depth 0-3. Large values are left out; "fields" reads them. A device\'s '
          'params list only values away from their defaults unless all: true.',
          inputSchema: _obj({'id': _str, 'depth': {'type': 'integer', 'minimum': 0, 'maximum': 3}, 'field': _str,
            'fields': {'type': 'array', 'items': _str, 'maxItems': 64, 'description': 'only these, whole: a field, a '
                'path ("params.a1_level") or a prefix ("params.a1_*")'},
            'all': {'type': 'boolean', 'description': 'a device\'s params at their defaults too'}}, ['id']),
          readOnly: true, idempotent: true), AgentCategory.read),
      (McpTool(name: 'caw_read_code', title: 'Read pattern text', description: 'A pattern\'s text by node id (header, then "at '
          'note(s) len vel extras" lines in sixteenth steps), as caw_write_pattern takes it. Without an id, every '
          'pattern\'s name and text length.', inputSchema: _obj({'id': {..._str, 'description': 'a pattern node id'}}),
          readOnly: true, idempotent: true), AgentCategory.read),
      (McpTool(name: 'caw_read_notes', title: 'Read notes', description: 'A pattern\'s notes (pattern or clip id): its '
          'text and length, each note with bar and beat (1-based), name, MIDI number, length, velocity and MPE bend, and '
          'the clips playing it.',
          inputSchema: _obj({'id': {..._str, 'description': 'a pattern or clip node id'}}, ['id']),
          readOnly: true, idempotent: true), AgentCategory.read),
      (McpTool(name: 'caw_harmony', title: 'Harmony', description: 'What sounds across the pitched tracks over a span '
          '(default the loop range, else 32 bars), per step and per bar: pitches (bends and transpose applied), the '
          'bass, a chord label, and the key the notes play with its confidence.',
          inputSchema: _obj({
            'start': positionSchema,
            'end': {...positionSchema, 'description': 'where it ends, not included ({"bar": 17} ends after bar 16)'},
            'length_beats': {'type': 'number', 'exclusiveMinimum': 0, 'description': 'instead of end'},
            'step_beats': {'type': 'number', 'minimum': 0.25, 'maximum': 64, 'description': 'one row per this many beats (default 1)'},
            'tracks': {'type': 'array', 'items': _str, 'description': 'track node ids (default: every track)'},
          }), readOnly: true, idempotent: true), AgentCategory.read),
      (const McpTool(name: 'caw_schema', title: 'Project schema', description: 'The project tree\'s node kinds and the '
          'lists each holds, the node-id format and the op format.', inputSchema: _empty, readOnly: true, idempotent: true),
          AgentCategory.read),
      (const McpTool(name: 'caw_list_templates', title: 'Track templates', description: 'The track templates '
          'caw_add_track can start from: the starters, the user\'s own, and one per built-in instrument (Piano and the '
          'other Starling, Nightingale, Curlew and Woodpecker models, the organ, drums, synths) with its presets.',
          inputSchema: _empty, readOnly: true, idempotent: true), AgentCategory.read),
      (const McpTool(name: 'caw_list_components', title: 'Components', description: 'The catalogue of instruments and '
          'effects a device can be: id, name, role, a one-line description, models, presets and how many parameters '
          '(caw_component_params gives them).', inputSchema: {
            'type': 'object',
            'properties': {
              'role': {'type': 'string', 'description': 'only this role: instrument, effect, event_processor, utility...'},
              'ids': {'type': 'array', 'items': {'type': 'string'}, 'maxItems': 64, 'description': 'only these'},
            },
            'additionalProperties': false,
          }, readOnly: true, idempotent: true), AgentCategory.read),
      (const McpTool(name: 'caw_component_params', title: 'Component parameters', description: 'A component\'s '
          'parameters in full: name, group, unit, range, default, scale, choice labels and what leaves one inert. '
          'Filter by prefix, group, ids or search; a drum kit\'s pads come once as a template.', inputSchema: {
            'type': 'object',
            'properties': {
              'component': {'type': 'string'},
              'prefix': {'type': 'string', 'description': 'ids starting with this ("a1_" for Rook\'s pad A1)'},
              'group': {'type': 'string', 'description': 'a group ("kit/drive", "a1/click", or "click" for every pad\'s)'},
              'ids': {'type': 'array', 'items': {'type': 'string'}, 'maxItems': 256},
              'search': {'type': 'string', 'description': 'held in the id, name or group'},
            },
            'required': ['component'],
            'additionalProperties': false,
          }, readOnly: true, idempotent: true), AgentCategory.read),
      (const McpTool(name: 'caw_device_params', title: 'Device values', description: 'A device\'s values as they play '
          '(its own, else its preset\'s) that differ from the defaults, with choice labels; prefix narrows them.', inputSchema: {
            'type': 'object',
            'properties': {
              'device': {'type': 'string', 'description': 'the device\'s node id'},
              'prefix': {'type': 'string'},
              'all': {'type': 'boolean', 'description': 'values at their defaults too'},
            },
            'required': ['device'],
            'additionalProperties': false,
          }, readOnly: true, idempotent: true), AgentCategory.read),
      (McpTool(name: 'caw_propose_edit', title: 'Propose an edit', description: 'Checks tree ops on a copy of the '
          'project and returns the diff and whether it would apply at once or ask the user. Changes nothing.',
          inputSchema: _obj({'ops': _opsSchema}, ['ops']), readOnly: true, idempotent: true), AgentCategory.read),
      (McpTool(name: 'caw_apply_edit', title: 'Apply an edit', description: 'Applies tree ops as one undoable edit, or '
          'asks the user (then "pending"). "label" is shown to the user.',
          inputSchema: _obj({'ops': _opsSchema, 'label': {'type': 'string', 'maxLength': 80}}, ['ops', 'label']),
          destructive: true), null),
      (McpTool(name: 'caw_add_track', title: 'Add a track', description: 'Adds a track, empty or from a track template '
          '(caw_list_templates; an instrument template takes one of its presets), at the end. A new track asks the user '
          'at the default level.', inputSchema: _obj({'name': _str, 'template': {..._str, 'description': 'a template id '
          'from caw_list_templates'}, 'preset': {..._str, 'description': 'an instrument template\'s preset name'},
          'folder': {'type': 'boolean', 'description': 'an empty folder track (a group: its bus mixes its tracks)'},
          'parent': {..._str, 'description': 'a folder track\'s id to put it in'}})), null),
      (McpTool(name: 'caw_write_pattern', title: 'Write a pattern', description: 'Replaces a pattern\'s notes with '
          'pattern text, or adds a pattern when no id is given (it plays once caw_place puts a clip of it). The text '
          'starts with its header, e.g. "---\\ncaw: 1\\nkind: pattern\\nname: Keys\\nlength: 16\\n---\\n0 C4,E4,G4 4 0.8"; '
          'the name argument, else the header\'s name, names it.',
          inputSchema: _obj({'id': {..._str, 'description': 'a pattern node id; left out: a new pattern'}, 'name': _str,
            'source': {..._str, 'description': 'the whole pattern text, header included'}}, ['source']),
          destructive: true), null),
      (McpTool(name: 'caw_set_parameter', title: 'Set a parameter', description: 'Sets one parameter of a device '
          '(its node id) to a value in the parameter\'s range.',
          inputSchema: _obj({'device': _str, 'param': _str, 'parameter': {..._str, 'description': 'the same as param'},
            'value': {'type': 'number'}}, ['device', 'value']),
          idempotent: true), null),
      (McpTool(name: 'caw_set_track', title: 'Set a track', description: 'Changes only the given parts of a track: name, '
          'volume and pan, mute, solo, colour, output (a bus folder\'s track id, "master" or "default"), sends and swing. '
          'Gains are linear: 1 is 0 dB, 0.5 about -6 dB, 3.98 the most (+12 dB). Routing that would loop is refused.',
          inputSchema: _obj({'track': _str, 'name': _str, 'volume': {'type': 'number', 'minimum': 0, 'maximum': agentMaxTrackGain, 'description': 'Linear gain: 1 is 0 dB, 0 silent, 3.98 is +12 dB.'},
            'pan': {'type': 'number', 'minimum': -1, 'maximum': 1},
            'mute': {'type': 'boolean'}, 'solo': {'type': 'boolean'}, 'color': {'type': 'integer', 'minimum': 0, 'maximum': 7},
            'output': _str,
            'parent': {..._str, 'description': 'a folder track\'s id to move it into, or "root" to take it out'},
            'index': {'type': 'integer', 'minimum': 0, 'description': 'its place among its folder\'s tracks, 0 first'},
            'length_beats': {'type': 'number', 'minimum': 0, 'description': 'an old clipless track\'s length; 0 follows the loop'},
            'swing': AgentSwing.schema,
            'sends': {'type': 'array', 'maxItems': 8, 'items': _obj({'to': _str,
              'level': {'type': 'number', 'minimum': 0, 'maximum': AgentSend.maxLevel, 'description': 'Linear gain as volume.'},
              'pre': {'type': 'boolean', 'description': 'Pre fader.'}, 'mute': {'type': 'boolean'},
              'remove': {'type': 'boolean', 'description': 'Removes the send (a delete: asks the user).'}}, ['to'])}},
            ['track']), idempotent: true, destructive: true), null),
      (McpTool(name: 'caw_add_device', title: 'Add a device', description: 'Adds a device of a component '
          '(caw_list_components) to a track as its instrument or an effect, or to the master without a track, '
          'optionally from a preset (caw_list_presets). replace swaps a track\'s instrument in one step.',
          inputSchema: _obj({'track': _str, 'component': _str, 'instrument': {'type': 'boolean'},
            'replace': {'type': 'boolean', 'description': 'with instrument: in place of the track\'s instrument (asks '
                'when that one is a third-party or C++ component)'},
            'preset': {..._str, 'description': 'a preset of the component: its "preset" from caw_list_presets'},
            'key': {'description': 'a sidechain key: ${AgentKey.shape}', 'type': 'object',
              'properties': _keyProps, 'additionalProperties': false},},
              ['component'])), null),
      (McpTool(name: 'caw_set_device', title: 'Set a device', description: 'Loads a preset (caw_list_presets) into a '
          'device, bypasses it, sets its sidechain key, or moves it in its chain or to another track. One undoable edit.',
          inputSchema: _obj({'device': {..._str, 'description': 'the device\'s node id'},
            'preset': {..._str, 'description': 'its "preset" from caw_list_presets'}, 'bypass': {'type': 'boolean'},
            'index': {'type': 'integer', 'minimum': 0, 'description': 'its place in its chain, 0 first'},
            'track': {..._str, 'description': 'move it to this track\'s effects, or "master"'},
            'key': {'description': 'a sidechain key ${AgentKey.shape}, or false to remove it',
              'anyOf': [{'type': 'boolean', 'const': false}, {'type': 'object', 'properties': _keyProps,
              'additionalProperties': false}]}},
              ['device']), idempotent: true), null),
      (McpTool(name: 'caw_list_presets', title: 'Presets', description: 'Presets to apply: the built-in ones and the '
          'user\'s own device and track presets ("My presets"), each with the "preset" value caw_add_device and '
          'caw_set_device take, and a track preset\'s template for caw_add_track.',
          inputSchema: _obj({'component': {..._str, 'description': 'only this component\'s'},
            'kind': {'type': 'string', 'enum': ['device', 'track']}}), readOnly: true, idempotent: true),
          AgentCategory.read),
      (McpTool(name: 'caw_edit_status', title: 'Request status', description: 'Where one of your requests stands: '
          'pending, allowed, applied, denied, expired, failed or undone.', inputSchema: _obj({'id': _str}, ['id']),
          readOnly: true, idempotent: true), null),
      (McpTool(name: 'caw_list_edits', title: 'List requests', description: 'Your recent edits and requests on '
          'the open project, newest last, with their status and changes; all_projects: true lists every project.',
          inputSchema: _obj({'all_projects': {'type': 'boolean'}}), readOnly: true, idempotent: true), null),
      (McpTool(name: 'caw_undo_edit', title: 'Undo an edit', description: 'Undoes one of your applied edits, unless '
          'something changed it or was put inside what it added since. Checked like any edit.',
          inputSchema: _obj({'id': _str}, ['id']), destructive: true), null),
      (const McpTool(name: 'caw_render', title: 'Render audio', description: 'Renders a span of the mix or one track '
          'to a WAV in the project (optionally onto a track) or the file library; asks the user. See caw_help.',
          inputSchema: _renderSchema), AgentCategory.render),
      (const McpTool(name: 'caw_analyse', title: 'Analyse audio', description: 'Renders a span of the mix or one track '
          'and measures it: peak, RMS, crest, stereo (a track\'s too), LUFS, octave bands, onsets, a phone-speaker view, pitch classes '
          'per beat, root and key, loudness and peak per bar, and with timing each track\'s attacks against its notes. '
          'Default span: the loop range, else the song, cut to 20 s; keep spans short.',
          inputSchema: _analyseSchema, readOnly: true, idempotent: true), AgentCategory.read),
      (McpTool(name: 'caw_duplicate_project', title: 'Duplicate the project', description: 'Copies the open project '
          'as the app\'s Duplicate does, under name (default "<name> copy"); open: true makes the copy the open project.',
          inputSchema: _obj({'name': {'type': 'string', 'minLength': 1, 'maxLength': 120}, 'open': {'type': 'boolean'}})),
          AgentCategory.structure),
      (const McpTool(name: 'caw_help', title: 'Guide', description: 'The full guide: the workflow, the facts about '
          'C.A.W\'s projects (pattern text, MPE bends, loop range, clip loops, what asks the user, render limits) and '
          'every tool with an example call and its pitfalls.', inputSchema: _empty, readOnly: true, idempotent: true), null),
      ...moreToolDefs,
      ...nativeToolDefs,
      (branchTool, null),
      (bounceTool, AgentCategory.render),
      ...mixToolDefs,
      (cawNoteTool, null),
      ...chatToolDefs,
      ...contextToolDefs,
      ...studioToolDefs,
    ])
      d.$1.name: d,
  };

  @override
  List<McpTool> get tools => _tools;

  /// Every tool as listed: a tool that changes something also takes `request_key` (a repeat with the same key
  /// answers with the first call's result) and `label` (what the user sees for the edit).
  static final List<McpTool> _tools = [
    for (final d in _defs.values)
      _revisionReads.contains(d.$1.name)
          ? _withProject(_withSince(d.$1))
          : d.$1.readOnly || d.$1.name == 'caw_help' || d.$1.name == 'caw_status' ? d.$1 : _withCallerArgs(d.$1),
  ];

  /// The reads that take `if_changed_since` and answer with the project's `revision`.
  static const _revisionReads = {'caw_context', 'caw_project_summary', 'caw_list_tracks', 'caw_read_node',
    'caw_read_code', 'caw_read_notes', 'caw_harmony'};

  /// [t] with `project` when it is one of the reads that can read another saved project ([otherProjectReads]).
  static McpTool _withProject(McpTool t) => !otherProjectReads.contains(t.name) ? t : McpTool(name: t.name, title: t.title,
      description: t.description, inputSchema: {
        ...t.inputSchema,
        'properties': {
          ...?(t.inputSchema['properties'] as Map?)?.cast<String, Object?>(),
          'project': {'type': 'string', 'description': 'another saved project\'s id (caw_list_projects), read-only'},
        },
      }, readOnly: t.readOnly, destructive: t.destructive, idempotent: t.idempotent);

  static McpTool _withSince(McpTool t) => McpTool(name: t.name, title: t.title, description: t.description,
      inputSchema: {
        ...t.inputSchema,
        'properties': {
          ...?(t.inputSchema['properties'] as Map?)?.cast<String, Object?>(),
          'if_changed_since': {'type': 'integer', 'description': 'a revision'},
        },
      },
      readOnly: t.readOnly, destructive: t.destructive, idempotent: t.idempotent);

  /// The project's revision: it moves whenever the tree or what reads show beside it (the view) differs from when it
  /// was last asked. It starts from the clock, so a restarted connector never repeats an earlier number.
  int? _revision() {
    final t = workspace.readTree();
    if (t == null) return null;
    final seen = '${t.snapshotText()}\u0000${workspace.viewKey}';
    if (seen != _seen) {
      _seen = seen;
      _rev++;
    }
    return _rev;
  }

  String? _seen;
  int _rev = DateTime.now().millisecondsSinceEpoch ~/ 1000;

  static McpTool _withCallerArgs(McpTool t) {
    final props = Map<String, Object?>.of((t.inputSchema['properties'] as Map?)?.cast<String, Object?>() ?? const {});
    props['request_key'] = {'type': 'string', 'maxLength': 64, 'description': 'a repeat gives the first result'};
    props.putIfAbsent('label', () => {'type': 'string', 'maxLength': 80, 'description': 'shown to the user'});
    return McpTool(name: t.name, title: t.title, description: t.description,
        inputSchema: {...t.inputSchema, 'properties': props}, readOnly: t.readOnly, destructive: t.destructive,
        idempotent: t.idempotent);
  }

  /// Results by request key (agent, client and key), the latest [_maxKeys].
  final _keyed = <String, Future<ToolResult>>{};
  static const _maxKeys = 200;

  /// Every tool's name, in the order tools/list gives them.
  static Iterable<String> get toolNames => _defs.keys;

  /// The permission category a tool's calls are checked as (null: always allowed, or checked by the edit it makes).
  static AgentCategory? categoryOf(String tool) => _defs[tool]?.$2;

  @override
  Future<ToolResult> call(String name, Map<String, Object?> a, McpCaller caller) {
    final key = a['request_key'];
    final label = name == 'caw_apply_edit' ? null : a['label'];
    if (key != null && (key is! String || key.isEmpty || key.length > 64)) {
      throw ArgumentError('request_key must be a string of 1-64 characters');
    }
    if (label != null && (label is! String || label.length > 80)) throw ArgumentError('label must be a string of up to 80');
    if (key == null && label == null) return _call(name, a, caller);
    final rest = Map<String, Object?>.of(a)..remove('request_key');
    if (name != 'caw_apply_edit') rest.remove('label');
    Future<ToolResult> run() => runZoned(() => _call(name, rest, caller),
        zoneValues: {#cawLabel: label == null ? null : plainAiText(label as String, 80)});
    if (key == null) return run();
    final id = '${agent.id}\u0000${caller.label}\u0000$name\u0000$key';
    final earlier = _keyed[id];
    if (earlier != null) return earlier;
    final f = run();
    _keyed[id] = f;
    if (_keyed.length > _maxKeys) _keyed.remove(_keyed.keys.first);
    // A call that failed outright (bad arguments) can be sent again with its key.
    f.catchError((Object _) {
      _keyed.remove(id);
      return ToolResult.error('');
    }).ignore();
    return f;
  }

  Future<ToolResult> _call(String name, Map<String, Object?> a, McpCaller caller) async {
    final category = categoryOf(name);
    // Asking for a render's result is no new render: it was allowed when it started.
    final polling = (name == 'caw_render' || name == 'caw_analyse' || name == 'caw_bounce' || _mixTools.contains(name)) &&
        a.length == 1 &&
        a['job'] != null;
    if (category != null && !polling) {
      final Gate g;
      try {
        // A chat message is shown in the prompt (never saved) and a one-time allow holds for that text alone.
        final chatText = name == chatSendTool.name && a['text'] is String ? a['text'] as String : null;
        g = await book.gate(category, name, agent, client: caller.label, label: _gateLabel(name, a),
            detail: chatText, binding: chatText == null ? null : chatBinding(chatText));
      } on EditRefused catch (e) {
        return ToolResult.error(e.message);
      }
      if (!g.allowed) return _request(g.request!);
      final allowed = g.request;
      if (allowed != null) {
        // The allowed request ends when the call it let through does.
        try {
          final r = await _run(name, a, caller);
          book.finished(allowed, failure: r.isError ? r.text : null);
          return r;
        } on EditRefused catch (e) {
          book.finished(allowed, failure: e.message);
          return ToolResult.error(e.message);
        } catch (e) {
          book.finished(allowed, failure: '$e');
          rethrow;
        }
      }
    }
    try {
      return await _run(name, a, caller);
    } on EditRefused catch (e) {
      return ToolResult.error(e.message);
    }
  }

  static String _gateLabel(String tool, Map<String, Object?> a) {
    final id = a['id'];
    return switch (tool) {
      'caw_read_node' || 'caw_read_code' || 'caw_read_notes' => id is String ? 'Read $id' : 'Read the patterns',
      'caw_harmony' => 'Read the harmony',
      'caw_duplicate_project' => 'Duplicate the project${a['open'] == true ? ' and open the copy' : ''}',
      'caw_render' => 'Render audio',
      'caw_bounce' => 'Bounce ${a['source'] is String ? plainAiText(a['source'] as String, 40) : ''} to audio',
      'caw_analyse' => 'Analyse audio',
      'caw_chat_read' => 'Read the session chat',
      'caw_chat_send' => chatSendLabel,
      _ => 'Read: $tool',
    };
  }

  Future<ToolResult> _run(String name, Map<String, Object?> a, McpCaller caller) async {
    if (a['project'] != null && otherProjectReads.contains(name)) return _otherProject(name, a);
    if (!_revisionReads.contains(name)) return _runTool(name, a, caller);
    final since = a['if_changed_since'];
    if (since != null && since is! int) throw ArgumentError('if_changed_since is a revision number (caw_context gives it)');
    final before = _revision();
    if (since != null && since == before) return _data({'unchanged': true, 'revision': before});
    final r = await _runTool(name, {...a}..remove('if_changed_since'), caller);
    final data = r.structured;
    if (r.isError || data == null || before == null) return r;
    return _data({...data, 'revision': before});
  }

  Future<ToolResult> _runTool(String name, Map<String, Object?> a, McpCaller caller) async {
    switch (name) {
      case 'caw_status':
        return _data(_status());
      case 'caw_project_summary':
        return _withTree(_summary);
      case 'caw_list_tracks':
        return _withTree((t) => {'tracks': [for (final id in t.children(rootId, 'tracks')) _brief(t, id, counts: true)]});
      case 'caw_read_node':
        final id = _text(a, 'id')!;
        final depth = _int(a, 'depth') ?? 1;
        if (depth < 0 || depth > 3) throw ArgumentError('depth must be 0 to 3');
        final field = _text(a, 'field', required: false);
        final only = _strings(a, 'fields', 64);
        final everything = _flag(a, 'all') ?? false;
        return _withTree((t) {
          if (t.node(id) == null || !t.isVisible(id)) return null;
          final fields = _shownFields(t, id, everything);
          if (field != null) return {'id': id, 'field': field, 'value': fields[field]};
          final times = const {'clip', 'audio_clip', 'lane'}.contains(t.node(id)!.kind) ? workspace.clipTimes(id) : null;
          final out = {..._node(t, id, depth, shown: fields), 'time': ?times};
          // Only the fields asked, whole (no cut), for this node: a field, a path into a map field, or a prefix.
          if (only != null) {
            out['fields'] = {
              for (final f in only) f: ?_fieldPath(fields, f),
            };
          }
          return out;
        }, missing: 'No node $id');
      case 'caw_read_code':
        final id = _text(a, 'id', required: false);
        return _withTree((t) {
          if (id == null) {
            return {
              'patterns': [
                for (final p in t.children(rootId, 'patterns'))
                  {'id': p, 'name': t.node(p)!.fields['name'], 'sourceLength': _len(_textOrNull(t, p))},
              ]
            };
          }
          final n = t.node(id);
          if (n == null || n.kind != 'pattern' || !t.isVisible(id)) return null;
          return {'id': id, 'name': n.fields['name'], 'source': _patternText(t, id), 'format': 'pattern text: a header '
              'between --- lines, then "at note(s) len vel extras" lines, at and len in sixteenth steps (4 a beat)'};
        }, missing: 'No pattern $id');
      case 'caw_read_notes':
        final id = _text(a, 'id')!;
        if (workspace.readTree() == null) return ToolResult.error('No project is open in C.A.W');
        final notes = workspace.readNotes(id);
        return notes == null ? ToolResult.error('No pattern or clip $id (caw_context lists them)') : _data(notes);
      case 'caw_harmony':
        final h = workspace.harmony(a);
        return h == null ? ToolResult.error('No project is open in C.A.W') : _data(h);
      case 'caw_help':
        final guide = cawGuide(toolNames, full: true);
        return ToolResult.data({'guide': guide}, guide);
      case 'caw_schema':
        return _withTree((t) {
          final seen = _fieldsByKind(t);
          final schema = jsonDecode(t.schema.describe()) as Map<String, Object?>;
          return {
            'schema': {
              ...schema,
              'kinds': {
                for (final e in (schema['kinds'] as Map).entries)
                  e.key: {...e.value as Map, 'fields': seen[e.key]?.fields.toList() ?? const <String>[],
                    if (seen[e.key]?.example != null) 'exampleId': seen[e.key]!.example},
              },
            },
            'fieldsNote': 'fields lists the field names this project\'s nodes of each kind hold (any JSON value; the '
                'project file\'s reader checks them). A track, clip, audio clip or pattern keeps its own id as field "id".',
            'nodeIds': 'A node id is the project\'s own id for it (a lowercase prefix of 1-4 letters and 8 base-36 '
                'characters): read ids from caw_context or caw_read_node (exampleId shows one per kind), never build '
                'them. Leave "node" out of an insert and the connector makes one (prefixes for new ids: '
                '${kindPrefixes.entries.map((e) => '${e.key} ${e.value}').join(', ')}). The project node is "root".',
            'keys': 'Children are ordered by fractional keys (base-62 digits 0-9A-Za-z, never ending in 0); leave "key" '
                'out to append.',
          };
        });
      case 'caw_list_templates':
        return _data({'templates': workspace.trackTemplates()});
      case 'caw_list_components':
        final ids = _strings(a, 'ids', 64);
        return _data({'components': workspace.components(role: _text(a, 'role', required: false), ids: ids)});
      case 'caw_component_params':
        final component = _text(a, 'component')!;
        final r = workspace.componentParams(component, prefix: _text(a, 'prefix', required: false),
            group: _text(a, 'group', required: false), ids: _strings(a, 'ids', 256),
            search: _text(a, 'search', required: false));
        return r == null ? ToolResult.error('No component $component (caw_list_components)') : _data(r);
      case 'caw_device_params':
        final device = _text(a, 'device')!;
        final r = workspace.deviceParams(device, prefix: _text(a, 'prefix', required: false), all: _flag(a, 'all') ?? false);
        return r == null ? ToolResult.error('No device $device (caw_context lists them)') : _data(r);
      case 'caw_propose_edit':
        final p = book.preview(_ops(a), agent: agent);
        return _data({
          'changes': p.lines,
          'category': p.category.wire,
          'wouldApply': settings().allows(p.category, 'caw_apply_edit', agent) ? 'at once' : 'after the user allows it',
          if (p.created.isNotEmpty) 'createdIds': p.created,
        });
      case 'caw_apply_edit':
        final label = _text(a, 'label')!;
        return _submit(book.preview(_ops(a), agent: agent), label, name, caller);
      case 'caw_add_track':
        final template = _text(a, 'template', required: false), trackName = _text(a, 'name', required: false);
        final preset = _text(a, 'preset', required: false);
        if (preset != null && template == null) throw ArgumentError('preset goes with an instrument template');
        return _action(
            AddTrackAction(templateId: template, name: trackName, preset: preset, folder: _flag(a, 'folder') ?? false,
                parent: _text(a, 'parent', required: false)),
            '${_flag(a, 'folder') == true ? 'Add folder' : 'Add track'} ${trackName ?? template ?? ''}'.trim(), name, caller);
      case 'caw_write_pattern':
        final source = a['source'];
        if (source is! String) throw ArgumentError('source must be a string');
        final id = _text(a, 'id', required: false), pname = _text(a, 'name', required: false);
        return _action(WritePatternAction(id: id, name: pname, source: source),
            id == null ? 'New pattern ${pname ?? _headerName(source) ?? ''}'.trim()
                : 'Rewrite pattern ${pname ?? _headerName(source) ?? id}', name, caller);
      case 'caw_set_parameter':
        final value = a['value'];
        if (value is! num || !value.isFinite) throw ArgumentError('value must be a finite number');
        // "parameter" is taken for "param" (AIs write either); both must agree.
        final p1 = _text(a, 'param', required: false), p2 = _text(a, 'parameter', required: false);
        if (p1 != null && p2 != null && p1 != p2) throw ArgumentError('param and parameter differ: give one');
        final param = p1 ?? p2 ?? (throw ArgumentError('param is required'));
        final device = _text(a, 'device')!;
        return _action(SetParameterAction(device: device, param: param, value: value.toDouble()),
            'Set ${_nameOf(device)} $param to ${_num(value)}', name, caller);
      case 'caw_set_track':
        double? num01(String k, double lo, double hi) {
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
        final track = _text(a, 'track')!;
        final color = a['color'];
        if (color != null && (color is! int || color < 0 || color > 7)) throw ArgumentError('color must be 0 to 7');
        final sends = a['sends'];
        if (sends != null && (sends is! List || sends.length > 8)) throw ArgumentError('sends must be an array of at most 8');
        return _action(
            SetTrackAction(track: track, name: _text(a, 'name', required: false), volume: num01('volume', 0, agentMaxTrackGain),
                pan: num01('pan', -1, 1), mute: flag('mute'), solo: flag('solo'), color: color as int?,
                output: _text(a, 'output', required: false),
                sends: [for (final s in (sends as List?) ?? const []) AgentSend.parse(s)],
                parent: _text(a, 'parent', required: false),
                index: _int(a, 'index'), lengthBeats: num01('length_beats', 0, 1048576),
                swing: a['swing'] == null ? null : AgentSwing.parse(a['swing'])),
            'Change ${_nameOf(track)}: ${_trackChanges(a)}', name, caller);
      case 'caw_add_device':
        final inst = _flag(a, 'instrument'), replace = _flag(a, 'replace');
        if (replace == true && inst != true) throw ArgumentError('replace goes with instrument: true');
        final component = _text(a, 'component')!, track = _text(a, 'track', required: false);
        final preset = _text(a, 'preset', required: false);
        return _action(
            AddDeviceAction(track: track, component: component, instrument: inst == true, replace: replace == true,
                preset: preset, replacesThirdParty: replace == true && track != null && _thirdPartyInstrument(track),
                key: a['key'] == null ? null : AgentKey.parse(a['key'])),
            '${replace == true ? 'Swap the instrument of' : 'Add $component${preset == null ? '' : ' ($preset)'} to'} '
                '${track == null ? 'the master' : _nameOf(track)}${replace == true ? ' for $component' : ''}',
            name, caller);
      case 'caw_set_device':
        final device = _text(a, 'device')!, preset = _text(a, 'preset', required: false), bypass = _flag(a, 'bypass');
        final rawKey = a['key'];
        final key = rawKey == null || rawKey == false ? null : AgentKey.parse(rawKey);
        final index = _int(a, 'index'), to = _text(a, 'track', required: false);
        if (index != null && index < 0) throw ArgumentError('index must be 0 or more');
        if (preset == null && bypass == null && !a.containsKey('key') && index == null && to == null) {
          throw ArgumentError('give preset, bypass, key, index or track');
        }
        return _action(SetDeviceAction(device: device, preset: preset, bypass: bypass, key: key, clearKey: rawKey == false,
            index: index, toTrack: to),
            [if (preset != null) 'Load preset $preset into ${_nameOf(device)}',
              if (bypass != null) '${bypass ? 'Bypass' : 'Un-bypass'} ${_nameOf(device)}',
              if (key != null) 'Key ${_nameOf(device)} from ${_nameOf(key.track)} (${key.pre ? 'pre' : 'post'} fader)',
              if (rawKey == false) 'Remove the key of ${_nameOf(device)}',
              if (to != null || index != null) 'Move ${_nameOf(device)}${to == null ? '' : ' to ${to == 'master' ? 'the master' : _nameOf(to)}'}'].join('; '), name, caller);
      case 'caw_list_presets':
        final kind = _text(a, 'kind', required: false);
        if (kind != null && kind != 'device' && kind != 'track') throw ArgumentError('kind is device or track');
        return _data({'presets': workspace.presets(component: _text(a, 'component', required: false), kind: kind)});
      case 'caw_edit_status':
        final r = book.byId(_text(a, 'id')!);
        return r == null || r.agent != agent ? ToolResult.error('No request ${a['id']}') : _request(r);
      case 'caw_list_edits':
        final all = a['all_projects'] == true;
        return _data({
          'project': workspace.projectId,
          'requests': [for (final r in book.all) if (r.agent == agent && (all || r.projectId == workspace.projectId)) r.toJson()],
        });
      case 'caw_undo_edit':
        final u = book.undo(_text(a, 'id')!, byUser: false, agent: agent, client: caller.label);
        await book.waitFor(u, Duration(seconds: settings().approvalWaitSeconds));
        return _request(u);
      case 'caw_render' || 'caw_analyse' || 'caw_bounce':
        final job = a['job'];
        if (job != null) {
          if (a.length != 1) throw ArgumentError('job goes alone');
          final f = job is String ? _jobs[job] : null;
          if (f == null) return ToolResult.error('No render job $job (a job\'s result is given once)');
          return _awaitRender(f, name, caller, job as String);
        }
        final r = workspace.renderer;
        if (name == 'caw_bounce' && r is! AgentBouncer) {
          return _render(const RenderOutcome.unavailable('C.A.W has no renderer here to bounce with'));
        }
        return _awaitRender(switch (name) {
          'caw_render' => r.render(a),
          'caw_bounce' => (r as AgentBouncer).bounce(a),
          _ => r.analyse(a),
        }, name, caller);
      case 'caw_branch':
        return branchToolCall(a, branches: branches, workspace: workspace, book: book, agent: agent,
            client: caller.label);
      case 'caw_level' || 'caw_master' || 'caw_mix_check' || 'caw_audition' || 'caw_compare':
        return _mix(name, a, caller);
      case 'caw_cue':
        return _cue(a, caller);
      case 'caw_batch':
        return _batch(a, caller);
      case 'caw_list_projects':
        final lib = workspace is AgentProjectLibrary ? workspace as AgentProjectLibrary : null;
        if (lib == null) return ToolResult.error('C.A.W can\'t list other projects here');
        return _data({'projects': await lib.listProjects()});
      case 'caw_context':
        final c = workspace.context();
        if (c == null) return ToolResult.error('No project is open in C.A.W');
        final user = await userContextBrief(context);
        // The AI note first, then the user's persona and about me (owner, 2026-12-08), then the song.
        return _data(user == null ? c : {if (c.containsKey('ai_note')) 'ai_note': c['ai_note'], 'user_context': user, ...c});
      case 'caw_duplicate_project':
        final copyName = _text(a, 'name', required: false)?.trim();
        if (copyName != null && (copyName.isEmpty || copyName.length > 120)) throw ArgumentError('name must be 1-120 characters');
        final open = _flag(a, 'open') ?? false;
        final c = await workspace.duplicateProject(name: copyName == null ? null : plainAiText(copyName, 120), open: open);
        return _data({...c, if (open) 'next': 'The copy is now the open project: read caw_context again.'});
      case 'caw_music_guide' || 'caw_context_files' || 'caw_set_user_notes':
        try {
          return _data((await contextToolCall(name, a, context, messages, agent: agent, client: caller.label))!);
        } on StateError catch (e) {
          return ToolResult.error(e.message);
        }
      case 'caw_chat_read' || 'caw_chat_send':
        return chatToolCall(name, a, chat, agent)!;
      case 'caw_note':
        final kind = AgentMessageKind.byWire(a['kind']), text = a['text'];
        if (kind == null || kind == AgentMessageKind.notes) throw ArgumentError('kind must be plan, reply or question');
        if (text is! String || text.length > 4000) throw ArgumentError('text must be a string of at most 4000 characters');
        final n = messages.add(kind, text, agent: agent, client: caller.label);
        return _data({'shown': true, if (n.cut) 'cutTo': AgentMessages.maxChars});
    }
    final more = moreAction(name, a) ?? nativeAction(name, a) ?? studioAction(name, a);
    if (more != null) return _action(more.$1, more.$2, name, caller);
    throw ArgumentError('unknown tool $name');
  }

  static const _mixTools = {'caw_level', 'caw_master', 'caw_mix_check', ...studioMixTools};
  final _mixJobs = <String, Future<ToolResult>>{};

  /// caw_level, caw_master and caw_mix_check: the renderer measures (and plans an edit, made here like any edit, so
  /// it asks when the user's level says so); past [renderReplyWait] the answer is a job id to ask again with.
  Future<ToolResult> _mix(String name, Map<String, Object?> a, McpCaller caller) async {
    final job = a['job'];
    Future<ToolResult> f;
    if (job != null) {
      if (a.length != 1) throw ArgumentError('job goes alone');
      final earlier = job is String ? _mixJobs.remove(job) : null;
      if (earlier == null) return ToolResult.error('No job $job (a job\'s result is given once)');
      f = earlier;
    } else {
      final r = workspace.renderer;
      if (r is! AgentMixer) return _render(const RenderOutcome.unavailable('C.A.W has no renderer here: measure in your own tools'));
      if (workspace.readTree() == null) return ToolResult.error('No project is open in C.A.W');
      final mixer = r as AgentMixer;
      f = () async {
        final out = await mixer.mix(name, a);
        if (!out.available || out.action == null) return _render(out);
        final edit = await _action(out.action!, out.actionLabel ?? name, name, caller);
        final e = edit.structured ?? const <String, Object?>{};
        final data = {...out.toJson(), 'edit': {for (final k in const ['id', 'status', 'category', 'reason', 'next']) k: ?e[k]}};
        return ToolResult(jsonEncode(data), structured: data, isError: edit.isError);
      }();
    }
    try {
      return await f.timeout(renderReplyWait);
    } on TimeoutException {
      final id = job is String ? job : 'mix${++_jobSeq}';
      _mixJobs[id] = f;
      while (_mixJobs.length > 8) {
        _mixJobs.remove(_mixJobs.keys.first);
      }
      return _data({'status': 'rendering', 'job': id, 'next': 'Still measuring in C.A.W. Call $name with {"job": "$id"}.'});
    }
  }

  Future<ToolResult> _action(AgentAction action, String label, String tool, McpCaller caller) {
    // Inside caw_batch a step's action is collected, not made ([_batch]).
    final batch = Zone.current[#cawBatch];
    if (batch is List<BatchStep>) {
      batch.add(BatchStep(tool, action, label));
      return Future.value(const ToolResult(''));
    }
    return _submit(book.previewAction(action, agent), (Zone.current[#cawLabel] as String?) ?? label, tool, caller);
  }

  /// caw_batch: each step is read by its own tool into an action, then all of them land as one edit (checked once,
  /// at the highest category among them). A step that doesn't read or apply lands nothing and names itself.
  Future<ToolResult> _batch(Map<String, Object?> a, McpCaller caller) async {
    // `calls`, and a step's `name` and `arguments`, are read as `steps`, `tool` and `args` (an MCP tools/call's own
    // names, which an AI reaches for by analogy).
    if (a.containsKey('steps') && a.containsKey('calls')) throw ArgumentError('give steps or calls, not both. $batchShape');
    // Other top-level keys (a client's `_meta` and the like) are ignored.
    final raw = a['steps'] ?? a['calls'];
    if (raw is! List || raw.isEmpty || raw.length > maxBatchSteps) {
      throw ArgumentError('steps is a list of 1-$maxBatchSteps steps. $batchShape');
    }
    final steps = <BatchStep>[];
    final tree = workspace.readTree();
    final set = <String, double>{};
    final unchanged = <String>[];
    // Devices a step other than a parameter set may have changed (a preset load): their later parameter steps are
    // not checked against the values from before the batch. Any other kind of step leaves every later one unchecked.
    final touched = <String>{};
    var anyTouched = false;
    for (var i = 0; i < raw.length; i++) {
      final s = raw[i];
      if (s is! Map) return ToolResult.error('step ${i + 1}: each step is an object. $batchShape');
      if ((s.containsKey('tool') && s.containsKey('name')) || (s.containsKey('args') && s.containsKey('arguments'))) {
        return ToolResult.error('step ${i + 1}: give tool or name, args or arguments, not both. $batchShape');
      }
      final tool = s['tool'] ?? s['name'], args = s['args'] ?? s['arguments'];
      if (tool is! String || !batchTools.contains(tool)) {
        return ToolResult.error('step ${i + 1}: tool must be one of ${(batchTools.toList()..sort()).join(', ')}. '
            '$batchShape');
      }
      if (args is! Map) return ToolResult.error('step ${i + 1} ($tool): args must be an object. $batchShape');
      final got = <BatchStep>[];
      try {
        await runZoned(() => _runTool(tool, {for (final e in args.entries) '${e.key}': e.value}, caller),
            zoneValues: {#cawBatch: got});
      } on ArgumentError catch (e) {
        return ToolResult.error('step ${i + 1} ($tool): ${e.message}');
      }
      if (got.length != 1) return ToolResult.error('step ${i + 1} ($tool): makes no edit a batch can hold');
      steps.add(got.single);
      // A parameter set to the value it has (counting the steps before it) changes nothing: inside a batch that is
      // no failure, only reported (tester, 1.1.4-alpha.7: a resent batch failed whole as "That changes nothing").
      switch (got.single.action) {
        case SetParameterAction(:final device, :final param, :final value):
          final k = '$device\u0000$param';
          final params = tree?.node(device)?.fields['params'];
          final now = set.containsKey(k)
              ? set[k]
              : anyTouched || touched.contains(device) ? null : (params is Map ? params[param] : null);
          if (now is num && now.toDouble() == value) unchanged.add('step ${i + 1} ($tool)');
          set[k] = value;
        case SetDeviceAction(:final device):
          touched.add(device);
          set.removeWhere((k, _) => k.startsWith('$device\u0000'));
        default:
          anyTouched = true;
          set.clear();
      }
    }
    // Every step changes nothing: each is listed (when the apply finds that, every step, flagged or not).
    ToolResult same({bool all = false}) => _data({'status': 'unchanged',
      'unchanged': all ? [for (var i = 0; i < steps.length; i++) 'step ${i + 1} (${steps[i].tool})'] : unchanged,
      'next': 'Every step sets what the project already has: nothing changed.'});
    if (unchanged.length == steps.length) return same();
    final label = steps.length == 1 ? steps.single.label : '${steps.length} edits: ${steps.map((s) => s.label).join('; ')}';
    final ToolResult r;
    try {
      r = await _action(BatchAction(steps), label.length > 80 ? '${label.substring(0, 79)}…' : label, 'caw_batch', caller);
    } on EditRefused catch (e) {
      if (e.message == noChangeRefusal) return same(all: true);
      rethrow;
    }
    final data = r.structured;
    if (unchanged.isEmpty || data == null) return r;
    final out = {...data, 'unchanged': unchanged};
    return ToolResult(jsonEncode(out), structured: out, isError: r.isError);
  }

  /// caw_cue: the loop range as an edit (when given), then the playhead and playback, then the question.
  Future<ToolResult> _cue(Map<String, Object?> a, McpCaller caller) async {
    int? bar(String k) {
      final v = a[k];
      if (v == null) return null;
      if (v is! int || v < 1 || v > 100000) throw ArgumentError('$k must be a bar number from 1');
      return v;
    }
    final from = bar('from_bar'), to = bar('to_bar') ?? from;
    if (to != null && from == null) throw ArgumentError('to_bar goes with from_bar');
    if (from != null && to! < from) throw ArgumentError('to_bar must be at or after from_bar');
    final play = a['play'], question = a['question'];
    if (play != null && play is! bool) throw ArgumentError('play must be true or false');
    if (question != null && (question is! String || question.isEmpty || question.length > 1500)) {
      throw ArgumentError('question is text of at most 1500 characters');
    }
    final at = a['at'] != null ? AgentPosition.parse(a['at']) : from != null ? AgentPosition.barBeat(from) : null;
    final transport = workspace is AgentTransport ? workspace as AgentTransport : null;
    if (transport == null && (at != null || play == true)) return ToolResult.error('C.A.W has no transport here');
    if (from == null && at == null && play != true && question == null) {
      throw ArgumentError('give from_bar, at, play or question');
    }
    final out = <String, Object?>{};
    var loopSet = false;
    if (from != null) {
      try {
        final r = await _action(
            SetSongAction(loopOn: true, loopStart: AgentPosition.barBeat(from), loopEnd: AgentPosition.barBeat(to! + 1)),
            from == to ? 'Loop bar $from' : 'Loop bars $from-$to', 'caw_cue', caller);
        if (r.isError || r.structured?['status'] != 'applied') return r;
        out['loop'] = {'from_bar': from, 'to_bar': to, 'edit': r.structured!['id']};
        loopSet = true;
      } on EditRefused catch (e) {
        // The loop already there (a cue sent again): no failure, the playhead still moves.
        if (e.message != noChangeRefusal) rethrow;
        out['loop'] = {'from_bar': from, 'to_bar': to, 'unchanged': true};
      }
    }
    if (!loopSet && (at != null || play == true)) {
      // Moving the playhead changes nothing in the project: checked as a plain edit, which runs at the default level.
      final Gate g;
      try {
        g = await book.gate(AgentCategory.edit, 'caw_cue', agent, client: caller.label, label: 'Move the playhead');
      } on EditRefused catch (e) {
        return ToolResult.error(e.message);
      }
      if (!g.allowed) return _request(g.request!);
      if (g.request != null) book.finished(g.request!);
    }
    if (at != null || play == true) {
      try {
        out['transport'] = transport!.cue(at ?? const AgentPosition.playhead(), play: play == true);
      } on EditRefused catch (e) {
        return ToolResult.error(e.message);
      }
    }
    if (question is String) {
      messages.add(AgentMessageKind.question, question, agent: agent, client: caller.label);
      out['question'] = 'shown';
    }
    return _data(out);
  }

  /// A read of another saved project ([otherProjectReads] with `project`), never the open one's state.
  Future<ToolResult> _otherProject(String name, Map<String, Object?> a) async {
    final id = _text(a, 'project')!;
    if (a['if_changed_since'] != null) throw ArgumentError('if_changed_since reads the open project only');
    final lib = workspace is AgentProjectLibrary ? workspace as AgentProjectLibrary : null;
    if (lib == null) return ToolResult.error('C.A.W can\'t read other projects here');
    final AgentWorkspace? other;
    try {
      other = await lib.readOnlyProject(id);
    } on EditRefused catch (e) {
      return ToolResult.error(e.message);
    }
    if (other == null) return ToolResult.error('No project $id (caw_list_projects)');
    final rest = {...a}..remove('project');
    final Map<String, Object?>? r = switch (name) {
      'caw_context' => other.context(),
      'caw_read_notes' => other.readNotes(_text(rest, 'id')!),
      _ => other.harmony(rest),
    };
    return r == null ? ToolResult.error('Nothing like that in project $id') : _data({'project': id, 'readOnly': true, ...r});
  }

  Future<ToolResult> _submit(EditPreview p, String label, String tool, McpCaller caller) async {
    // The new nodes' ids before the ops are released (an applied edit drops them).
    const named = {'track', 'pattern', 'clip', 'audio_clip', 'device', 'send', 'lane'};
    final made = [
      for (final op in p.ops)
        if (op is InsertOp && named.contains(op.kind)) {'id': op.node, 'kind': op.kind},
    ];
    final ops = List.of(p.ops);
    final r = book.submit(p, label: label, tool: tool, agent: agent, client: caller.label);
    await book.waitFor(r, Duration(seconds: settings().approvalWaitSeconds));
    final res = _request(r, created: p.created);
    if (res.structured == null) return res;
    final applied = r.status == RequestStatus.applied;
    if (made.isEmpty && !applied) return res;
    final warnings = applied ? workspace.warningsFor({for (final op in ops) ?_opNode(op)}) : const <String>[];
    final data = {
      ...res.structured!,
      if (made.isNotEmpty) 'created': made,
      if (applied) 'state': ?_stateAfter(ops),
      if (applied) 'revision': ?_revision(),
      if (warnings.isNotEmpty) 'warnings': warnings,
    };
    return ToolResult(jsonEncode(data), structured: data, isError: res.isError);
  }

  static String? _opNode(Op op) => switch (op) {
        InsertOp(:final node) || SetOp(:final node) || TextOp(:final node) || MoveOp(:final node) => node,
        _ => null,
      };

  /// The compact new state of what [ops] changed, so the AI need not read it again: by node id, its kind and name
  /// and the fields set (a new node's every field), long values given by length. At most 16 nodes.
  Map<String, Object?>? _stateAfter(List<Op> ops) {
    final t = workspace.readTree();
    if (t == null) return null;
    final changed = <String, Set<String>?>{}; // null: the whole node (inserted)
    void field(String node, String f) {
      if (changed.containsKey(node) && changed[node] == null) return;
      (changed[node] ??= <String>{}).add(f);
    }
    for (final op in ops) {
      switch (op) {
        case InsertOp(:final node):
          changed[node] = null;
        case SetOp(:final node, field: final f) || TextOp(:final node, field: final f):
          field(node, f);
        case MoveOp(:final node):
          changed.putIfAbsent(node, () => <String>{});
        default:
      }
    }
    Object? cut(Object? v) {
      final size = jsonEncode(v).length;
      return size > 300 ? {'jsonLength': size} : v;
    }
    final out = <String, Object?>{};
    for (final MapEntry(key: id, value: only) in changed.entries) {
      final n = t.node(id);
      if (n == null || !t.isVisible(id)) continue;
      if (out.length == 16) {
        out['more'] = changed.length - 16;
        break;
      }
      final shown = _shownFields(t, id, false);
      out[id] = {
        'kind': n.kind,
        if (n.fields['name'] != null) 'name': n.fields['name'],
        for (final MapEntry(:key, :value) in shown.entries)
          if (key != 'name' && (only == null || only.contains(key))) key: cut(value),
      };
    }
    return out.isEmpty ? null : out;
  }

  // ---------------------------------------------------------------------------------------------------------------

  Map<String, Object?> _status() {
    final s = settings();
    final reads = s.allows(AgentCategory.read, 'caw_project_summary', agent);
    return {
      'connector': 'C.A.W',
      'agent': agent.toJson(),
      'withoutAsking': s.autoAllow.label,
      'permissions': _permissions(s),
      'limits': {'maxOpsPerEdit': s.maxOpsPerEdit, 'maxRequestBytes': s.maxRequestBytes, 'requestsPerMinute': s.requestsPerMinute},
      'projectOpen': workspace.projectId != null,
      if (workspace.editBlocked != null) 'editsBlocked': workspace.editBlocked,
      'waitingForUser': book.pending.where((r) => r.agent == agent).length,
      // A render already running is named (AI tester, 2026-12-10: "available" while one held the only slot).
      'rendering': switch (workspace.renderer) {
        UnavailableRenderer() => 'unavailable',
        final AgentRenderBusy r when r.running != null => 'busy',
        _ => 'available',
      },
      if (workspace.renderer case final AgentRenderBusy r when r.running != null)
        'renderRunning': {'tool': r.running!.$1, 'seconds': r.running!.$2},
      if (reads) 'app': workspace.status(),
    };
  }

  /// What happens to each kind of call for this AI, with the app's level and its "Allow always" rules folded into
  /// one statement per category: "without asking", "asks", or "asks, except through" the tools allowed always.
  Map<String, String> _permissions(ConnectorSettings s) {
    final mine = [for (final r in s.rules) if (r.agent == agent.id) r];
    return {
      for (final c in AgentCategory.values)
        c.wire: s.autoAllow.allows(c) || mine.any((r) => r.category == c && r.tool == null)
            ? 'without asking'
            : switch ([for (final r in mine) if (r.category == c && r.tool != null) r.tool!]) {
                [] => 'asks',
                final tools => 'asks, except through ${tools.join(', ')} (allowed always)',
              },
    };
  }

  Map<String, Object?> _summary(CollabTree t) {
    final root = t.node(rootId)!;
    return {
      'project': _fields(root.fields),
      'tracks': [for (final id in t.children(rootId, 'tracks')) _brief(t, id)],
      'patterns': [for (final id in t.children(rootId, 'patterns')) _brief(t, id)],
      'masterDevices': [for (final id in t.children(rootId, 'master_devices')) _brief(t, id)],
      'lanes': t.children(rootId, 'lanes').length,
      'units': 'Fields ending in _steps count sixteenth notes (4 a beat). loop_bars is the song\'s minimum length, not '
          'the loop range (loop_start_steps to loop_end_steps). key is a label the user set: caw_context and '
          'caw_harmony give the key the notes play, and every span in bars and beats. "midi" is the stored pattern: '
          'read it as text with caw_read_code or caw_read_notes.',
    };
  }

  Map<String, Object?> _brief(CollabTree t, String id, {bool counts = false}) {
    final n = t.node(id)!;
    return {
      'id': id,
      'kind': n.kind,
      if (n.fields['name'] != null) 'name': n.fields['name'],
      if (counts) 'fields': _fields(n.fields),
      if (counts)
        'children': {
          for (final list in t.schema.kinds[n.kind]?.lists.keys ?? const <String>[]) list: t.children(id, list).length,
        },
    };
  }

  /// Node [id]'s fields as a read shows them: a device's params only where they differ from the defaults (unless
  /// [all]), as the app's device values tell.
  Map<String, Object?> _shownFields(CollabTree t, String id, bool all) {
    final n = t.node(id)!;
    final params = n.fields['params'];
    if (all || n.kind != 'device' || params is! Map) return n.fields;
    final played = workspace.deviceParams(id)?['values'];
    if (played is! List) return n.fields;
    final moved = {for (final v in played) if (v is Map) v['id']};
    final kept = {for (final e in params.entries) if (moved.contains(e.key)) e.key: e.value};
    return {...n.fields, 'params': kept, if (kept.length < params.length) 'params_at_default': params.length - kept.length};
  }

  /// [f] of [fields]: a field, "field.key" for one entry of a map field, or "field.prefix*" for its entries starting
  /// with the prefix; null when there is none.
  static Object? _fieldPath(Map<String, Object?> fields, String f) {
    if (fields.containsKey(f)) return fields[f];
    final dot = f.indexOf('.');
    if (dot <= 0) return null;
    final map = fields[f.substring(0, dot)];
    final key = f.substring(dot + 1);
    if (map is! Map) return null;
    if (key.endsWith('*')) {
      final prefix = key.substring(0, key.length - 1);
      return {for (final e in map.entries) if ('${e.key}'.startsWith(prefix)) e.key: e.value};
    }
    return map[key];
  }

  Map<String, Object?> _node(CollabTree t, String id, int depth, {Map<String, Object?>? shown}) {
    final n = t.node(id)!;
    final lists = t.schema.kinds[n.kind]?.lists.keys ?? const <String>[];
    return {
      'id': id,
      'kind': n.kind,
      if (id != rootId) 'parent': n.parent,
      if (id != rootId) 'list': n.list,
      if (id != rootId) 'key': n.key,
      'fields': _fields(shown ?? _shownFields(t, id, false)),
      'children': {
        for (final list in lists)
          list: [
            for (final c in t.children(id, list))
              depth > 0 ? _node(t, c, depth - 1) : {'id': c, 'kind': t.node(c)!.kind, 'name': t.node(c)!.fields['name']},
          ],
      },
    };
  }

  /// The most entries of a map field (a device's parameters) a listing shows.
  static const maxInlineEntries = 24;

  /// [fields] with a map of more than [maxInlineEntries] entries (a drum kit's thousands of parameters) cut to its
  /// first ones and a count, and any other value over [maxInlineValue] characters of JSON replaced by a note of its
  /// size; caw_read_node with `field` reads one whole.
  static Map<String, Object?> _fields(Map<String, Object?> fields) => {
        for (final e in fields.entries)
          e.key: () {
            final v = e.value;
            if (v is Map && v.length > maxInlineEntries) {
              return {'entries': v.length, 'first': Map.fromEntries(v.entries.take(maxInlineEntries)),
                'readWhole': 'caw_read_node with field "${e.key}"'};
            }
            final size = jsonEncode(v).length;
            return size > maxInlineValue ? {'omitted': true, 'jsonLength': size} : v;
          }(),
      };

  static int _len(Object? v) => v is String ? v.length : 0;

  /// The field names each kind's visible nodes hold in [t], with one node id per kind.
  static String _num(num v) => v == v.roundToDouble() ? v.toInt().toString() : v.toStringAsFixed(3).replaceFirst(RegExp(r'0+$'), '');

  static String _db(num gain) => gain <= 0 ? '-inf dB' : '${(20 * math.log(gain) / math.ln10).toStringAsFixed(1)} dB';

  /// What a caw_set_track call changes, value by value ("volume 0.5 (-6.0 dB), mute on").
  String _trackChanges(Map<String, Object?> a) => [
        if (a['name'] is String) 'name "${plainAiText(a['name'] as String, 40)}"',
        if (a['volume'] is num) 'volume ${_num(a['volume'] as num)} (${_db(a['volume'] as num)})',
        if (a['pan'] is num) 'pan ${_num(a['pan'] as num)}',
        if (a['mute'] is bool) 'mute ${a['mute'] == true ? 'on' : 'off'}',
        if (a['solo'] is bool) 'solo ${a['solo'] == true ? 'on' : 'off'}',
        if (a['color'] is int) 'colour ${a['color']}',
        if (a['swing'] != null) 'swing ${AgentSwing.parse(a['swing']).label}',
        if (a['parent'] is String) a['parent'] == 'root' ? 'out of its folder' : 'into ${_nameOf(a['parent'] as String)}',
        if (a['output'] is String) 'output ${a['output'] == 'master' || a['output'] == 'default' ? a['output'] : _nameOf(a['output'] as String)}',
        for (final x in (a['sends'] as List?) ?? const [])
          if (x is Map && x['to'] is String)
            x['remove'] == true ? 'remove send to ${_nameOf(x['to'] as String)}'
                : 'send to ${_nameOf(x['to'] as String)}${x['level'] is num ? ' at ${_num(x['level'] as num)} (${_db(x['level'] as num)})' : ''}',
      ].join(', ');

  /// Whether [track]'s instrument is anything but a built-in component (unknown counts as third-party).
  bool _thirdPartyInstrument(String track) {
    final t = workspace.readTree();
    final inst = t?.children(track, 'instrument').where(t.isVisible).firstOrNull;
    final id = inst == null ? null : t!.node(inst)!.fields['id'];
    if (id is! String) return false;
    final c = workspace.components(ids: [id]).where((c) => c['id'] == id).firstOrNull;
    return c?['source'] != 'built-in';
  }

  static List<String>? _strings(Map<String, Object?> a, String k, int most) {
    final v = a[k];
    if (v == null) return null;
    if (v is! List || v.isEmpty || v.length > most || v.any((x) => x is! String)) {
      throw ArgumentError('$k is a list of 1-$most strings');
    }
    return v.cast<String>();
  }

  static bool? _flag(Map<String, Object?> a, String k) {
    final v = a[k];
    if (v != null && v is! bool) throw ArgumentError('$k must be true or false');
    return v as bool?;
  }

  /// A node's name for a label the user reads ("Piano", "Drums: Compressor"), else its id.
  String _nameOf(String id) {
    final t = workspace.readTree();
    final n = t?.node(id);
    if (t == null || n == null) return id;
    String? named(String node) {
      final f = t.node(node)?.fields;
      final v = f?['name'] ?? f?['title'];
      return v is String && v.trim().isNotEmpty ? plainAiText(v, 40) : null;
    }
    final component = n.fields['id'];
    final own = n.kind == 'device'
        ? (component is String ? plainAiText(component, 60) : null)
        : named(id);
    if (n.kind == 'device') {
      final track = named(n.parent);
      if (track != null) return '$track: ${own ?? 'device'}';
    }
    return own ?? id;
  }

  /// The `name:` line of pattern text's header, if it has one.
  static String? _headerName(String source) {
    final m = RegExp(r'^---\s*\n(?:[^\n]*\n)*?name:[ \t]*([^\n#]{1,64})', multiLine: false).firstMatch(source);
    final v = m?.group(1)?.trim();
    return v == null || v.isEmpty ? null : plainAiText(v, 64);
  }

  static Map<String, ({Set<String> fields, String? example})> _fieldsByKind(CollabTree t) {
    final out = <String, ({Set<String> fields, String? example})>{};
    void walk(String id, int depth) {
      final n = t.node(id);
      if (n == null || depth > 8) return;
      final e = out[n.kind] ??= (fields: <String>{}, example: id == rootId ? null : id);
      e.fields.addAll(n.fields.keys);
      for (final list in t.schema.kinds[n.kind]?.lists.keys ?? const <String>[]) {
        for (final c in t.children(id, list)) {
          walk(c, depth + 1);
        }
      }
    }
    walk(rootId, 0);
    return out;
  }

  String? _textOrNull(CollabTree t, String id) {
    try {
      return _patternText(t, id);
    } on EditRefused {
      return null;
    }
  }

  /// Pattern [id]'s text: the tree's `source` when it holds one, else the workspace's reading of its stored MIDI.
  String? _patternText(CollabTree t, String id) {
    final s = t.node(id)?.fields['source'];
    return s is String ? s : workspace.patternText(id);
  }

  ToolResult _withTree(Map<String, Object?>? Function(CollabTree) f, {String missing = 'Not found'}) {
    final t = workspace.readTree();
    if (t == null) return ToolResult.error('No project is open in C.A.W');
    final data = f(t);
    return data == null ? ToolResult.error(missing) : _data(data);
  }

  static ToolResult _data(Map<String, Object?> data) {
    // Compact JSON, in the text too: [Fact] MCP 2025-06-18 and later (server/tools, "Structured Content", checked
    // 2026-12-08) say a tool returning structured content SHOULD also return it serialized in a TextContent block for
    // backwards compatibility, and many clients show the model only the text, so both stay, without indentation.
    final text = jsonEncode(data);
    if (text.length > maxResultChars) {
      return ToolResult.error('The result is ${text.length} characters, over $maxResultChars: read less at once '
          '(a smaller depth, or one field)');
    }
    return ToolResult.data(data, text);
  }

  ToolResult _request(AgentRequest r, {List<String> created = const []}) {
    final next = switch (r.status) {
      RequestStatus.pending => r.isEdit
          ? 'Waiting for the user to allow it in C.A.W. Ask again with caw_edit_status.'
          : 'Waiting for the user to allow it in C.A.W. Call this tool again later.',
      RequestStatus.allowed => 'The user allowed it once: call the tool again.',
      RequestStatus.applied => 'Applied. Undo with caw_undo_edit if needed.',
      RequestStatus.done => 'Done.',
      RequestStatus.denied => 'The user denied it.',
      RequestStatus.expired => 'Nobody answered in time.',
      RequestStatus.failed => 'It no longer applies to the project as it is now.',
      RequestStatus.undone => 'Undone.',
    };
    final data = {...r.toJson(), 'next': next, if (created.isNotEmpty) 'createdIds': created};
    final bad = r.status == RequestStatus.failed || r.status == RequestStatus.denied || r.status == RequestStatus.expired;
    return bad || (!r.isEdit && r.status == RequestStatus.pending)
        ? ToolResult(jsonEncode(data), structured: data, isError: true)
        : _data(data);
  }

  /// [f]'s result when it comes within [renderReplyWait]; else "rendering" with a job id to call [tool] again with.
  Future<ToolResult> _awaitRender(Future<RenderOutcome> f, String tool, McpCaller caller, [String? job]) async {
    final RenderOutcome out;
    try {
      out = await f.timeout(renderReplyWait);
    } on TimeoutException {
      final id = job ?? 'render${++_jobSeq}';
      _jobs[id] = f;
      while (_jobs.length > 8) {
        _jobs.remove(_jobs.keys.first);
      }
      return _data({'status': 'rendering', 'job': id,
        'next': 'Still rendering in C.A.W. Call $tool with {"job": "$id"} for the result.'});
    }
    if (job != null) _jobs.remove(job);
    // A bounce's edit (caw_bounce): the file and its track in one undoable edit; the render was allowed, so it applies.
    if (out.action case final BounceAction bounce when out.available) {
      try {
        final p = book.previewAction(bounce, agent);
        final r = book.submit(p, label: out.actionLabel ?? 'Bounce to audio', tool: tool, agent: agent,
            client: caller.label, preAllowed: true);
        return _data({...out.toJson(), 'edit': r.id, 'status': r.status.wire, if (r.reason != null) 'reason': r.reason});
      } on EditRefused catch (e) {
        return ToolResult.error('The bounce rendered but could not go into the project: ${e.message}');
      }
    }
    final audio = out.addToProject;
    if (audio == null) return _render(out);
    // The file goes into the project as one of the AI's edits: in caw_list_edits, undone with caw_undo_edit (which
    // takes the asset and its clip out again). The render was allowed, so it applies at once.
    try {
      final p = book.previewAction(AddAudioAction(audio), agent);
      final r = book.submit(p, label: 'Render "${plainAiText(audio.name, 60)}" into the project', tool: tool, agent: agent,
          client: caller.label, preAllowed: true);
      return _data({...out.toJson(), 'edit': r.id, 'status': r.status.wire, if (r.reason != null) 'reason': r.reason});
    } on EditRefused catch (e) {
      return ToolResult.error('The file rendered but could not go into the project: ${e.message}');
    }
  }

  static ToolResult _render(RenderOutcome r) => r.available
      ? _data(r.toJson())
      : ToolResult(r.reason ?? 'unavailable', structured: r.toJson(), isError: true);

  static Object? _ops(Map<String, Object?> a) {
    final ops = a['ops'];
    if (ops is! List) throw ArgumentError('ops must be an array');
    return ops;
  }

  static String? _text(Map<String, Object?> a, String k, {bool required = true}) {
    final v = a[k];
    if (v == null && !required) return null;
    if (v is! String || v.isEmpty || v.length > 256) throw ArgumentError('$k must be a non-empty string of at most 256 characters');
    return v;
  }

  static int? _int(Map<String, Object?> a, String k) {
    final v = a[k];
    if (v == null) return null;
    if (v is! int) throw ArgumentError('$k must be an integer');
    return v;
  }
}
