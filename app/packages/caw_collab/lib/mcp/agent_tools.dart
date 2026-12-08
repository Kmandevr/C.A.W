// C.A.W's tools for AI clients: read the open project (summary, tracks, any node, pattern code, the schema), propose
// and apply edits as ops on the project tree, follow and undo its own edits, the session's status, and render and
// analyse (unavailable until the headless engine path exists).
import 'dart:convert';

import '../ids.dart' show rootId;
import '../tree.dart';
import 'edits.dart';
import 'settings.dart';
import 'tools.dart';
import 'workspace.dart';

/// The guide every client gets (`instructions` in `server/discover` and `initialize`): how the tools fit together.
const String cawAgentInstructions = '''
C.A.W is a code-driven music workspace; this connector edits the project open in the user's C.A.W app.
Start with caw_status and caw_project_summary; caw_schema explains the project tree.
The project is a tree: the root "project" node holds tracks, patterns (code and note patterns, field "source"),
master_devices and lanes; a track holds clips, audio_clips, instrument (one device), devices, note_devices, sends
and lanes. Read nodes with caw_read_node and pattern code with caw_read_code; copy an existing node's fields as a
template when you add one.
To change the project, send ops (set, insert, move, delete, revive) to caw_propose_edit to see the diff, then to
caw_apply_edit. Depending on the user's settings an edit applies at once (undo it with caw_undo_edit) or waits for
the user to approve it in C.A.W: then the result says "pending"; poll caw_edit_status. You cannot approve edits.
Rendering and analysis are not available in this version: build and render in your own tools where you can.''';

/// The connector's tool host.
class CawAgentTools implements McpToolHost {
  CawAgentTools({required this.workspace, required this.book, required this.settings});

  final AgentWorkspace workspace;
  final AgentEditBook book;
  final ConnectorSettings Function() settings;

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
        'key?}. delete: {op, node}. revive: {op, node}.',
    'items': {
      'type': 'object',
      'properties': {
        'op': {'type': 'string', 'enum': ['set', 'insert', 'move', 'delete', 'revive', 'text']},
      },
      'required': ['op'],
    },
  };

  static final List<McpTool> _tools = [
    const McpTool(
        name: 'caw_status',
        title: 'Connector status',
        description: 'What the connector allows now (read-only, ask, direct), its limits, whether a project is open, '
            'edits waiting for the user, and whether rendering is available.',
        inputSchema: _empty,
        readOnly: true,
        idempotent: true),
    const McpTool(
        name: 'caw_project_summary',
        title: 'Project summary',
        description: 'The open project: its own fields (tempo, key, name...), and its tracks and patterns by id and name.',
        inputSchema: _empty,
        readOnly: true,
        idempotent: true),
    const McpTool(
        name: 'caw_list_tracks',
        title: 'List tracks',
        description: 'Every track with its fields and how many clips, devices, sends and lanes it holds.',
        inputSchema: _empty,
        readOnly: true,
        idempotent: true),
    const McpTool(
        name: 'caw_read_node',
        title: 'Read a node',
        description: 'One node of the project tree (use "root" for the project): kind, fields and children, to depth '
            '0-3. Large field values are left out; pass "field" to read one whole.',
        inputSchema: {
          'type': 'object',
          'properties': {
            'id': {'type': 'string'},
            'depth': {'type': 'integer', 'minimum': 0, 'maximum': 3},
            'field': {'type': 'string'},
          },
          'required': ['id'],
          'additionalProperties': false,
        },
        readOnly: true,
        idempotent: true),
    const McpTool(
        name: 'caw_read_code',
        title: 'Read pattern code',
        description: 'A pattern\'s source (C.A.W pattern or sound code) by node id; without an id, every pattern with '
            'its name and source length.',
        inputSchema: {
          'type': 'object',
          'properties': {'id': {'type': 'string'}},
          'additionalProperties': false,
        },
        readOnly: true,
        idempotent: true),
    const McpTool(
        name: 'caw_schema',
        title: 'Project schema',
        description: 'The project tree\'s node kinds and the lists each holds, the node-id format and the op format.',
        inputSchema: _empty,
        readOnly: true,
        idempotent: true),
    const McpTool(
        name: 'caw_propose_edit',
        title: 'Propose an edit',
        description: 'Checks ops on a copy of the project and returns the diff and the permission it would need. '
            'Changes nothing.',
        inputSchema: {
          'type': 'object',
          'properties': {'ops': _opsSchema},
          'required': ['ops'],
          'additionalProperties': false,
        },
        readOnly: true,
        idempotent: true),
    const McpTool(
        name: 'caw_apply_edit',
        title: 'Apply an edit',
        description: 'Applies ops as one undoable edit, or queues it for the user\'s approval (then "pending"; poll '
            'caw_edit_status). "label" is shown to the user.',
        inputSchema: {
          'type': 'object',
          'properties': {
            'ops': _opsSchema,
            'label': {'type': 'string', 'maxLength': 80},
          },
          'required': ['ops', 'label'],
          'additionalProperties': false,
        },
        destructive: true),
    const McpTool(
        name: 'caw_edit_status',
        title: 'Edit status',
        description: 'Where one of your edits stands: pending, applied, rejected, expired, failed or undone.',
        inputSchema: {
          'type': 'object',
          'properties': {'id': {'type': 'string'}},
          'required': ['id'],
          'additionalProperties': false,
        },
        readOnly: true,
        idempotent: true),
    const McpTool(
        name: 'caw_list_edits',
        title: 'List edits',
        description: 'Your recent edits, newest last, with their status and changes.',
        inputSchema: _empty,
        readOnly: true,
        idempotent: true),
    const McpTool(
        name: 'caw_undo_edit',
        title: 'Undo an edit',
        description: 'Undoes one of your applied edits, unless something changed what it changed since. Needs the same '
            'permission as an edit (it may wait for approval).',
        inputSchema: {
          'type': 'object',
          'properties': {'id': {'type': 'string'}},
          'required': ['id'],
          'additionalProperties': false,
        },
        destructive: true),
    const McpTool(
        name: 'caw_render',
        title: 'Render audio',
        description: 'Renders part of the project to audio. Not available in this version: the result says so.',
        inputSchema: {
          'type': 'object',
          'properties': {
            'start_beats': {'type': 'number'},
            'length_beats': {'type': 'number'},
            'track': {'type': 'string'},
          },
          'additionalProperties': false,
        },
        readOnly: true),
    const McpTool(
        name: 'caw_analyse',
        title: 'Analyse audio',
        description: 'Measures part of the project (loudness, spectrum). Not available in this version: the result '
            'says so.',
        inputSchema: {
          'type': 'object',
          'properties': {
            'start_beats': {'type': 'number'},
            'length_beats': {'type': 'number'},
            'track': {'type': 'string'},
          },
          'additionalProperties': false,
        },
        readOnly: true),
  ];

  @override
  List<McpTool> get tools => _tools;

  @override
  Future<ToolResult> call(String name, Map<String, Object?> a, McpCaller caller) async {
    switch (name) {
      case 'caw_status':
        return _data(_status());
      case 'caw_project_summary':
        return _withTree((t) => _summary(t));
      case 'caw_list_tracks':
        return _withTree((t) => {'tracks': [for (final id in t.children(rootId, 'tracks')) _brief(t, id, counts: true)]});
      case 'caw_read_node':
        final id = _str(a, 'id')!;
        final depth = _int(a, 'depth') ?? 1;
        if (depth < 0 || depth > 3) throw ArgumentError('depth must be 0 to 3');
        final field = _str(a, 'field', required: false);
        return _withTree((t) {
          final node = id == 'root' ? rootId : id;
          if (t.node(node) == null || !t.isVisible(node)) return null;
          if (field != null) return {'id': id, 'field': field, 'value': t.node(node)!.fields[field]};
          return _node(t, node, depth);
        }, missing: 'No node $id');
      case 'caw_read_code':
        final id = _str(a, 'id', required: false);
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
                  'and the connector makes one.',
              'keys': 'Children are ordered by fractional keys (base-62 digits 0-9A-Za-z, never ending in 0); leave "key" '
                  'out to append.',
              'fields': 'A node\'s fields are its keys in the project file; tracks, clips, audio clips and patterns also '
                  'keep their own id as field "id" (filled in when left out). Copy an existing node as a template.',
            });
      case 'caw_propose_edit':
        final ops = _ops(a);
        try {
          final p = book.preview(ops);
          final permission = book.permissionFor(p.category);
          return _data({
            'changes': p.lines,
            'category': p.category.wire,
            'permission': permission.wire,
            if (p.created.isNotEmpty) 'createdIds': p.created,
          });
        } on EditRefused catch (e) {
          return ToolResult.error(e.message);
        }
      case 'caw_apply_edit':
        final ops = _ops(a);
        final label = _str(a, 'label')!;
        try {
          final e = book.submit(ops, label: label, client: caller.label);
          await book.waitFor(e, Duration(seconds: settings().approvalWaitSeconds));
          return _edit(e);
        } on EditRefused catch (e) {
          return ToolResult.error(e.message);
        }
      case 'caw_edit_status':
        final e = book.byId(_str(a, 'id')!);
        return e == null ? ToolResult.error('No edit ${a['id']}') : _edit(e);
      case 'caw_list_edits':
        return _data({'edits': [for (final e in book.all) e.toJson()]});
      case 'caw_undo_edit':
        try {
          final u = book.undo(_str(a, 'id')!, byUser: false, client: caller.label);
          await book.waitFor(u, Duration(seconds: settings().approvalWaitSeconds));
          return _edit(u);
        } on EditRefused catch (e) {
          return ToolResult.error(e.message);
        }
      case 'caw_render':
        return _render(await workspace.renderer.render(a));
      case 'caw_analyse':
        return _render(await workspace.renderer.analyse(a));
    }
    throw ArgumentError('unknown tool $name');
  }

  // ---------------------------------------------------------------------------------------------------------------

  Map<String, Object?> _status() {
    final s = settings();
    return {
      'connector': 'C.A.W',
      'permissions': {
        'read': 'allowed',
        'edits': s.edits.wire,
        'deletes': s.effectiveDestructive.wire,
        'nativeCode': s.edits == AgentPermission.blocked ? 'blocked' : 'ask unless the user already trusts it',
      },
      'limits': {'maxOpsPerEdit': s.maxOpsPerEdit, 'maxRequestBytes': s.maxRequestBytes, 'requestsPerMinute': s.requestsPerMinute},
      'projectOpen': workspace.readTree() != null,
      if (workspace.editBlocked != null) 'editsBlocked': workspace.editBlocked,
      'pendingEdits': book.pending.length,
      'rendering': workspace.renderer is UnavailableRenderer ? 'unavailable' : 'available',
      'app': workspace.status(),
    };
  }

  Map<String, Object?> _summary(CollabTree t) {
    final root = t.node(rootId)!;
    return {
      'project': _fields(root.fields),
      'tracks': [for (final id in t.children(rootId, 'tracks')) _brief(t, id)],
      'patterns': [for (final id in t.children(rootId, 'patterns')) _brief(t, id)],
      'masterDevices': t.children(rootId, 'master_devices').length,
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
      'id': id == rootId ? 'root' : id,
      'kind': n.kind,
      if (id != rootId) 'parent': n.parent == rootId ? 'root' : n.parent,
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
    var text = const JsonEncoder.withIndent(' ').convert(data);
    if (text.length > maxResultChars) {
      return ToolResult.error('The result is ${text.length} characters, over $maxResultChars: read less at once '
          '(a smaller depth, or one field)');
    }
    return ToolResult.data(data, text);
  }

  ToolResult _edit(AgentEdit e) {
    final j = e.toJson();
    final next = switch (e.status) {
      EditStatus.pending => 'Waiting for the user to approve it in C.A.W. Ask again with caw_edit_status.',
      EditStatus.applied => 'Applied. Undo with caw_undo_edit if needed.',
      EditStatus.rejected => 'The user declined it.',
      EditStatus.expired => 'Nobody answered in time.',
      EditStatus.failed => 'It no longer applies to the project as it is now.',
      EditStatus.undone => 'Undone.',
    };
    final data = {...j, 'next': next, if (e.preview.created.isNotEmpty) 'createdIds': e.preview.created};
    return e.status == EditStatus.failed || e.status == EditStatus.rejected || e.status == EditStatus.expired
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

  static String? _str(Map<String, Object?> a, String k, {bool required = true}) {
    final v = a[k];
    if (v == null && !required) return null;
    if (v is! String || v.isEmpty || v.length > 256) throw ArgumentError('$k must be a non-empty string');
    return v;
  }

  static int? _int(Map<String, Object?> a, String k) {
    final v = a[k];
    if (v == null) return null;
    if (v is! int) throw ArgumentError('$k must be an integer');
    return v;
  }
}
