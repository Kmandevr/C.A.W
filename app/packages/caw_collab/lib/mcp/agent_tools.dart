// C.A.W's tools for AI clients: read the open project (summary, tracks, any node, pattern code, the schema, templates
// and components), change it through higher-level tools (add a track, write a pattern, set a parameter, a track's mix,
// add a device) or tree ops, follow and undo its own edits, the connector's status, and render and analyse
// (unavailable until the headless engine path exists). Every call passes the user's permissions first.
import 'dart:convert';

import '../ids.dart' show rootId;
import '../tree.dart';
import 'edits.dart';
import 'messages.dart';
import 'more_tools.dart';
import 'permissions.dart';
import 'settings.dart';
import 'tools.dart';
import 'workspace.dart';

/// The guide every client gets (`instructions` in `server/discover` and `initialize`): how the tools fit together. Its
/// first paragraph stands on its own within 512 characters, the part ChatGPT is advised to rely on ([Fact] OpenAI's
/// "Add custom MCP server" guide, checked 2026-12-08); the rest is detail.
const String cawAgentInstructions = '''
C.A.W is a code-driven music workspace; these tools read and edit the music project open in the user's C.A.W app.
Start with caw_status and caw_project_summary, and read before you change. An edit the user has not allowed in advance
waits for their answer in C.A.W: the result says "pending" with a request id; check it later with caw_edit_status.
You cannot answer requests yourself. Your edits can be undone with caw_undo_edit.

Prefer the higher-level tools: caw_add_track (from caw_list_templates), caw_write_pattern, caw_set_parameter (devices'
parameters from caw_list_components), caw_set_track and caw_add_device. For anything else, send tree ops to
caw_propose_edit to see the diff, then to caw_apply_edit; caw_schema explains the tree. Undo your own edits with
caw_undo_edit. For plain requests ("put a kick here") read caw_context first and place with caw_place. Change
what is there with caw_edit_notes (move, resize, delete, velocity, quantize), caw_set_clip (move, trim, loop, fades,
gain, mute), caw_set_tempo (tempo, tempo changes, time signature), caw_set_automation (lanes) and caw_set_track (mix,
output, sends). Listen with
caw_analyse (levels, loudness, spectrum, onsets) and save audio with caw_render; renders may ask the user first, and
when something needs their ears, say so.''';

/// The first paragraph of caw-server's guide, put before [cawAgentInstructions].
const String cawServerInstructionsLead = 'On caw-server these tools read one live session and cannot change it yet.';

/// The connector's tool host, for one AI identity.
class CawAgentTools implements McpToolHost {
  CawAgentTools({required this.workspace, required this.book, required this.settings, this.agent = AgentIdentity.local});

  final AgentWorkspace workspace;
  final AgentEditBook book;
  final ConnectorSettings Function() settings;
  final AgentIdentity agent;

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
    'end': positionSchema,
    'length_beats': {'type': 'number', 'exclusiveMinimum': 0},
    'length_seconds': {'type': 'number', 'exclusiveMinimum': 0, 'maximum': 600},
    'track': {'type': 'string', 'description': 'a track node id: that track alone; left out, the mix'},
    'tail_seconds': {'type': 'number', 'minimum': 0, 'maximum': 10},
  };

  static const _analyseSchema = {'type': 'object', 'properties': _spanProps, 'additionalProperties': false};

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
    },
    'additionalProperties': false,
  };

  static Map<String, Object?> _obj(Map<String, Object?> props, [List<String> required = const []]) =>
      {'type': 'object', 'properties': props, if (required.isNotEmpty) 'required': required, 'additionalProperties': false};

  static const _str = {'type': 'string'};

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
          'project): kind, fields and children, to depth 0-3. Large field values are left out; pass "field" to read one '
          'whole.', inputSchema: _obj({'id': _str, 'depth': {'type': 'integer', 'minimum': 0, 'maximum': 3}, 'field': _str}, ['id']),
          readOnly: true, idempotent: true), AgentCategory.read),
      (McpTool(name: 'caw_read_code', title: 'Read pattern code', description: 'A pattern\'s source by node id; without '
          'an id, every pattern with its name and source length.', inputSchema: _obj({'id': _str}),
          readOnly: true, idempotent: true), AgentCategory.read),
      (const McpTool(name: 'caw_schema', title: 'Project schema', description: 'The project tree\'s node kinds and the '
          'lists each holds, the node-id format and the op format.', inputSchema: _empty, readOnly: true, idempotent: true),
          AgentCategory.read),
      (const McpTool(name: 'caw_list_templates', title: 'Track templates', description: 'The track templates '
          'caw_add_track can start from.', inputSchema: _empty, readOnly: true, idempotent: true), AgentCategory.read),
      (const McpTool(name: 'caw_list_components', title: 'Components', description: 'The instruments and effects a '
          'device can be, with their parameters (id, range, default).', inputSchema: _empty, readOnly: true, idempotent: true),
          AgentCategory.read),
      (McpTool(name: 'caw_propose_edit', title: 'Propose an edit', description: 'Checks tree ops on a copy of the '
          'project and returns the diff and whether it would apply at once or ask the user. Changes nothing.',
          inputSchema: _obj({'ops': _opsSchema}, ['ops']), readOnly: true, idempotent: true), AgentCategory.read),
      (McpTool(name: 'caw_apply_edit', title: 'Apply an edit', description: 'Applies tree ops as one undoable edit, or '
          'asks the user (then "pending"). "label" is shown to the user.',
          inputSchema: _obj({'ops': _opsSchema, 'label': {'type': 'string', 'maxLength': 80}}, ['ops', 'label']),
          destructive: true), null),
      (McpTool(name: 'caw_add_track', title: 'Add a track', description: 'Adds a track, empty or from a track template '
          '(caw_list_templates), at the end.', inputSchema: _obj({'name': _str, 'template': _str})), null),
      (McpTool(name: 'caw_write_pattern', title: 'Write a pattern', description: 'Replaces a pattern\'s source (what '
          'plays too), or adds a pattern when no id is given.', inputSchema: _obj({'id': _str, 'name': _str, 'source': _str}, ['source']),
          destructive: true), null),
      (McpTool(name: 'caw_set_parameter', title: 'Set a parameter', description: 'Sets one parameter of a device '
          '(its node id) to a value in the parameter\'s range.',
          inputSchema: _obj({'device': _str, 'param': _str, 'value': {'type': 'number'}}, ['device', 'param', 'value']),
          idempotent: true), null),
      (McpTool(name: 'caw_set_track', title: 'Set a track', description: 'Changes a track\'s name, volume (0-1), pan '
          '(-1 to 1), mute, solo, colour (0-7) and routing: only what is given. output sends its sound to a bus '
          'folder (its track node id), "master", or "default" (its folder\'s bus, else the master); sends adds or '
          'changes its send to a track (level 0-3.98, 1 is 0 dB; pre fader; mute) or removes it (remove: true, a '
          'delete that asks the user). Routing that would loop is refused.',
          inputSchema: _obj({'track': _str, 'name': _str, 'volume': {'type': 'number'}, 'pan': {'type': 'number'},
            'mute': {'type': 'boolean'}, 'solo': {'type': 'boolean'}, 'color': {'type': 'integer', 'minimum': 0, 'maximum': 7},
            'output': _str,
            'sends': {'type': 'array', 'maxItems': 8, 'items': _obj({'to': _str, 'level': {'type': 'number'},
              'pre': {'type': 'boolean'}, 'mute': {'type': 'boolean'}, 'remove': {'type': 'boolean'}}, ['to'])}},
            ['track']), idempotent: true, destructive: true), null),
      (McpTool(name: 'caw_add_device', title: 'Add a device', description: 'Adds a device of a component '
          '(caw_list_components) to a track as its instrument or an effect, or to the master without a track.',
          inputSchema: _obj({'track': _str, 'component': _str, 'instrument': {'type': 'boolean'}}, ['component'])), null),
      (McpTool(name: 'caw_edit_status', title: 'Request status', description: 'Where one of your requests stands: '
          'pending, allowed, applied, denied, expired, failed or undone.', inputSchema: _obj({'id': _str}, ['id']),
          readOnly: true, idempotent: true), null),
      (const McpTool(name: 'caw_list_edits', title: 'List requests', description: 'Your recent edits and requests, '
          'newest last, with their status and changes.', inputSchema: _empty, readOnly: true, idempotent: true), null),
      (McpTool(name: 'caw_undo_edit', title: 'Undo an edit', description: 'Undoes one of your applied edits, unless '
          'something changed it or was put inside what it added since. Checked like any edit.',
          inputSchema: _obj({'id': _str}, ['id']), destructive: true), null),
      (const McpTool(name: 'caw_render', title: 'Render audio', description: 'Renders a span (start and end, or a length '
          'in beats or seconds; default the loop range, else the song; at most 10 minutes) of the mix or one track to a '
          'WAV, into the project\'s audio files (optionally onto a track as an audio clip) or a folder of the file '
          'library. Returns the path, duration, peak, RMS and integrated loudness. One render at a time.',
          inputSchema: _renderSchema), AgentCategory.render),
      (const McpTool(name: 'caw_analyse', title: 'Analyse audio', description: 'Renders a span of the mix or one track '
          'without keeping it and measures it: peak, RMS, integrated loudness (LUFS), octave-band levels and onset '
          'times.', inputSchema: _analyseSchema, readOnly: true, idempotent: true), AgentCategory.render),
      ...moreToolDefs,
      (cawNoteTool, null),
    ])
      d.$1.name: d,
  };

  @override
  List<McpTool> get tools => [for (final d in _defs.values) d.$1];

  /// The permission category a tool's calls are checked as (null: always allowed, or checked by the edit it makes).
  static AgentCategory? categoryOf(String tool) => _defs[tool]?.$2;

  @override
  Future<ToolResult> call(String name, Map<String, Object?> a, McpCaller caller) async {
    final category = categoryOf(name);
    if (category != null) {
      final Gate g;
      try {
        g = await book.gate(category, name, agent, client: caller.label, label: _gateLabel(name, a));
      } on EditRefused catch (e) {
        return ToolResult.error(e.message);
      }
      if (!g.allowed) return _request(g.request!);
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
      'caw_read_node' || 'caw_read_code' => id is String ? 'Read $id' : 'Read the patterns',
      'caw_render' => 'Render audio',
      'caw_analyse' => 'Analyse audio',
      _ => 'Read: $tool',
    };
  }

  Future<ToolResult> _run(String name, Map<String, Object?> a, McpCaller caller) async {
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
        return _withTree((t) {
          if (t.node(id) == null || !t.isVisible(id)) return null;
          if (field != null) return {'id': id, 'field': field, 'value': t.node(id)!.fields[field]};
          return _node(t, id, depth);
        }, missing: 'No node $id');
      case 'caw_read_code':
        final id = _text(a, 'id', required: false);
        return _withTree((t) {
          if (id == null) {
            return {
              'patterns': [
                for (final p in t.children(rootId, 'patterns'))
                  {'id': p, 'name': t.node(p)!.fields['name'], 'sourceLength': _len(t.node(p)!.fields['source'])},
              ]
            };
          }
          final n = t.node(id);
          if (n == null || n.kind != 'pattern' || !t.isVisible(id)) return null;
          return {'id': id, 'name': n.fields['name'], 'source': n.fields['source']};
        }, missing: 'No pattern $id');
      case 'caw_schema':
        return _withTree((t) => {
              'schema': jsonDecode(t.schema.describe()),
              'nodeIds': 'A lowercase prefix of 1-4 letters and 8 base-36 characters, e.g. t0k3x9q2a. Prefixes: '
                  '${kindPrefixes.entries.map((e) => '${e.key} ${e.value}').join(', ')}. Leave "node" out of an insert '
                  'and the connector makes one. The project node is "root".',
              'keys': 'Children are ordered by fractional keys (base-62 digits 0-9A-Za-z, never ending in 0); leave "key" '
                  'out to append.',
              'fields': 'A node\'s fields are its keys in the project file; tracks, clips, audio clips and patterns also '
                  'keep their own id as field "id" (filled in when left out). Copy an existing node as a template.',
            });
      case 'caw_list_templates':
        return _data({'templates': workspace.trackTemplates()});
      case 'caw_list_components':
        return _data({'components': workspace.components()});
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
        return _action(AddTrackAction(templateId: template, name: trackName),
            'Add track ${trackName ?? template ?? ''}'.trim(), name, caller);
      case 'caw_write_pattern':
        final source = a['source'];
        if (source is! String) throw ArgumentError('source must be a string');
        final id = _text(a, 'id', required: false), pname = _text(a, 'name', required: false);
        return _action(WritePatternAction(id: id, name: pname, source: source),
            id == null ? 'New pattern ${pname ?? ''}'.trim() : 'Rewrite pattern ${pname ?? id}', name, caller);
      case 'caw_set_parameter':
        final value = a['value'];
        if (value is! num || !value.isFinite) throw ArgumentError('value must be a finite number');
        final device = _text(a, 'device')!, param = _text(a, 'param')!;
        return _action(SetParameterAction(device: device, param: param, value: value.toDouble()),
            'Set $param of $device to $value', name, caller);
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
            SetTrackAction(track: track, name: _text(a, 'name', required: false), volume: num01('volume', 0, 1),
                pan: num01('pan', -1, 1), mute: flag('mute'), solo: flag('solo'), color: color as int?,
                output: _text(a, 'output', required: false),
                sends: [for (final s in (sends as List?) ?? const []) AgentSend.parse(s)]),
            'Change track $track', name, caller);
      case 'caw_add_device':
        final inst = a['instrument'];
        if (inst != null && inst is! bool) throw ArgumentError('instrument must be true or false');
        final component = _text(a, 'component')!, track = _text(a, 'track', required: false);
        return _action(AddDeviceAction(track: track, component: component, instrument: inst == true),
            'Add $component to ${track ?? 'the master'}', name, caller);
      case 'caw_edit_status':
        final r = book.byId(_text(a, 'id')!);
        return r == null || r.agent != agent ? ToolResult.error('No request ${a['id']}') : _request(r);
      case 'caw_list_edits':
        return _data({'requests': [for (final r in book.all) if (r.agent == agent) r.toJson()]});
      case 'caw_undo_edit':
        final u = book.undo(_text(a, 'id')!, byUser: false, agent: agent, client: caller.label);
        await book.waitFor(u, Duration(seconds: settings().approvalWaitSeconds));
        return _request(u);
      case 'caw_render':
        return _render(await workspace.renderer.render(a));
      case 'caw_analyse':
        return _render(await workspace.renderer.analyse(a));
      case 'caw_context':
        final c = workspace.context();
        return c == null ? ToolResult.error('No project is open in C.A.W') : _data(c);
      case 'caw_note':
        final kind = AgentMessageKind.byWire(a['kind']), text = a['text'];
        if (kind == null) throw ArgumentError('kind must be plan, reply or question');
        if (text is! String || text.length > 4000) throw ArgumentError('text must be a string of at most 4000 characters');
        final n = messages.add(kind, text, agent: agent, client: caller.label);
        return _data({'shown': true, if (n.cut) 'cutTo': AgentMessages.maxChars});
    }
    final more = moreAction(name, a);
    if (more != null) return _action(more.$1, more.$2, name, caller);
    throw ArgumentError('unknown tool $name');
  }

  Future<ToolResult> _action(AgentAction action, String label, String tool, McpCaller caller) =>
      _submit(book.previewAction(action, agent), label, tool, caller);

  Future<ToolResult> _submit(EditPreview p, String label, String tool, McpCaller caller) async {
    final r = book.submit(p, label: label, tool: tool, agent: agent, client: caller.label);
    await book.waitFor(r, Duration(seconds: settings().approvalWaitSeconds));
    return _request(r, created: p.created);
  }

  // ---------------------------------------------------------------------------------------------------------------

  Map<String, Object?> _status() {
    final s = settings();
    final reads = s.allows(AgentCategory.read, 'caw_project_summary', agent);
    return {
      'connector': 'C.A.W',
      'agent': agent.toJson(),
      'withoutAsking': s.autoAllow.label,
      'allowAlways': [for (final r in s.rules) if (r.agent == agent.id) r.description],
      'limits': {'maxOpsPerEdit': s.maxOpsPerEdit, 'maxRequestBytes': s.maxRequestBytes, 'requestsPerMinute': s.requestsPerMinute},
      'projectOpen': workspace.projectId != null,
      if (workspace.editBlocked != null) 'editsBlocked': workspace.editBlocked,
      'waitingForUser': book.pending.where((r) => r.agent == agent).length,
      'rendering': workspace.renderer is UnavailableRenderer ? 'unavailable' : 'available',
      if (reads) 'app': workspace.status(),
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

  Map<String, Object?> _node(CollabTree t, String id, int depth) {
    final n = t.node(id)!;
    final lists = t.schema.kinds[n.kind]?.lists.keys ?? const <String>[];
    return {
      'id': id,
      'kind': n.kind,
      if (id != rootId) 'parent': n.parent,
      if (id != rootId) 'list': n.list,
      if (id != rootId) 'key': n.key,
      'fields': _fields(n.fields),
      'children': {
        for (final list in lists)
          list: [
            for (final c in t.children(id, list))
              depth > 0 ? _node(t, c, depth - 1) : {'id': c, 'kind': t.node(c)!.kind, 'name': t.node(c)!.fields['name']},
          ],
      },
    };
  }

  /// [fields] with any value over [maxInlineValue] characters of JSON replaced by a note of its size.
  static Map<String, Object?> _fields(Map<String, Object?> fields) => {
        for (final e in fields.entries)
          e.key: () {
            final size = jsonEncode(e.value).length;
            return size > maxInlineValue ? {'omitted': true, 'jsonLength': size} : e.value;
          }(),
      };

  static int _len(Object? v) => v is String ? v.length : 0;

  ToolResult _withTree(Map<String, Object?>? Function(CollabTree) f, {String missing = 'Not found'}) {
    final t = workspace.readTree();
    if (t == null) return ToolResult.error('No project is open in C.A.W');
    final data = f(t);
    return data == null ? ToolResult.error(missing) : _data(data);
  }

  static ToolResult _data(Map<String, Object?> data) {
    final text = const JsonEncoder.withIndent(' ').convert(data);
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
