// What AI clients ask for and its answers: edits (ops on the project tree checked on a copy and shown as a diff) and
// other calls (reads, renders) are let through by the user's auto-allow level or an "Allow always" rule, or wait for
// the user's Allow once, Allow always or Deny, which only the app can give. Applied edits keep their inverses so an AI
// can undo its own edit while nothing has changed or been put inside what it changed. Kept across restarts (bounded).
import 'dart:async';
import 'dart:convert';
import 'dart:math';

import '../codec.dart' show opFromJson, opFromJsonBody;
import '../fractional_key.dart';
import '../ids.dart';
import '../limits.dart';
import '../ops.dart';
import '../tree.dart';
import '../values.dart' show canonicalJson;
import 'native_diff.dart';
import 'permissions.dart';
import 'settings.dart';
import 'workspace.dart';

/// Where a request stands.
enum RequestStatus {
  pending('pending'),

  /// A call other than an edit the user let through once.
  allowed('allowed'),
  applied('applied'),

  /// A call other than an edit that ran after the user allowed it.
  done('done'),
  denied('denied'),
  expired('expired'),
  failed('failed'),
  undone('undone');

  const RequestStatus(this.wire);
  final String wire;

  static RequestStatus? byWire(Object? w) {
    for (final s in values) {
      if (s.wire == w) return s;
    }
    return null;
  }
}

/// The node-id prefix for a kind, as the app's project tree uses them (lib/model/collab/project_tree.dart).
const Map<String, String> kindPrefixes = {
  'track': 'l',
  'clip': 'c',
  'audio_clip': 'ac',
  'pattern': 'm',
  'device': 'd',
  'send': 's',
  'lane': 'al',
};

/// Kinds whose node keeps its own id as its `id` field (the project tree reads it back from there).
const Set<String> _idFieldKinds = {'track', 'clip', 'audio_clip', 'pattern'};

/// Why an edit that changes nothing is refused ([AgentEditBook.previewAction]).
const String noChangeRefusal = 'That changes nothing';

/// The tools whose "Allow always" covers their whole category: they can do anything in it, so a narrower rule
/// would not be narrower.
const Set<String> generalTools = {'caw_apply_edit', 'caw_undo_edit'};

/// One short line saying what [changes] (an edit's change entries, [EditPreview.changes]) do: the change itself when
/// there is one, else counts by what was done to which kind ("added 1 track; changed 3 values on 2 clips"), each key
/// a map field changes (a device's params) counted as a value.
String summarizeChanges(List<Map<String, Object?>> changes) {
  if (changes.isEmpty) return 'no changes';
  if (changes.length == 1) return plainAiText(changes.single['line'] as String? ?? '', 160);
  String plural(String kind, int n) {
    final k = kind.replaceAll('_', ' ');
    return n == 1 ? k : (k.endsWith('s') ? k : '${k}s');
  }
  final verbs = {'insert': 'added', 'delete': 'deleted', 'revive': 'brought back', 'move': 'moved'};
  final counts = <String, Map<String, int>>{};
  final valueNodes = <String, Set<String>>{};
  var values = 0;
  for (final c in changes) {
    final op = c['op'], kind = c['kind'] is String ? c['kind'] as String : 'node';
    if (op == 'set' || op == 'text') {
      // A map field (a device's params) counts each key it changes: one op can set many values.
      final from = c['from'], to = c['to'];
      if (op == 'set' && (from is Map || from == null) && to is Map) {
        final Map<Object?, Object?> was = from is Map ? from : const {};
        final n = {...was.keys, ...to.keys}.where((k) => '${was[k]}' != '${to[k]}' || was.containsKey(k) != to.containsKey(k)).length;
        values += n == 0 ? 1 : n;
      } else {
        values++;
      }
      (valueNodes[kind] ??= {}).add('${c['node']}');
      continue;
    }
    final verb = verbs[op] ?? '$op';
    (counts[verb] ??= {})[kind] = (counts[verb]![kind] ?? 0) + 1;
  }
  final parts = [
    for (final v in counts.entries) '${v.key} ${[for (final k in v.value.entries) '${k.value} ${plural(k.key, k.value)}'].join(', ')}',
    if (values > 0)
      'changed $values value${values == 1 ? '' : 's'} on '
          '${[for (final k in valueNodes.entries) '${k.value.length} ${plural(k.key, k.value.length)}'].join(', ')}',
  ];
  return parts.join('; ');
}

/// An edit checked on a copy of the project. Once it is settled what only the check needed is dropped
/// ([AgentRequest] does): the edited tree and each change's before and after values.
class EditPreview {
  EditPreview(this.ops, this.inverses, this.next, this.touched, this.after, this.hidden, this.changes, this.category,
      this.created, this.native, {String? summary})
      : summary = summary ?? summarizeChanges(changes);

  /// The note of what changed, one short line for the app to show beside the edit (owner, 2026-12-08: "a note of
  /// what changed"); names in it are text from the project or the AI.
  final String summary;

  List<Op> ops;

  /// Each op's inverse, in the order the ops ran (undo applies them reversed).
  List<Op> inverses;

  /// The project's tree with the edit (null once settled).
  CollabTree? next;
  final Set<String> touched;

  /// Each touched node's state after the edit, as canonical JSON (an undo checks nothing has changed it since).
  final Map<String, String> after;

  /// For each node the edit added or brought back (an undo would hide it), what was visible under it after the edit:
  /// an undo is refused if anything else has been put there since.
  final Map<String, Set<String>> hidden;

  /// One entry per op: `line` (readable; names in it are text from the project or the AI), and its parts.
  List<Map<String, Object?>> changes;
  final AgentCategory category;

  /// Node ids the connector made for inserts that gave none.
  final List<String> created;

  /// The native source the edit changes, whole, for the approval prompt (empty once settled).
  List<NativeChange> native;

  List<String> get lines => [for (final c in changes) c['line'] as String];

  void _release({required bool keepUndo}) {
    next = null;
    native = const [];
    changes = [for (final c in changes) {for (final e in c.entries) if (e.key != 'from' && e.key != 'to') e.key: e.value}];
    if (!keepUndo) {
      ops = const [];
      inverses = const [];
      after.clear();
      hidden.clear();
    }
  }
}

/// One request from an AI as the app and the AI see it: an edit ([preview] set) or another call that needed the
/// user's answer.
class AgentRequest {
  AgentRequest._(this.id, this.label, this.tool, this.category, this.agent, this.client, this.at, this.projectId, this.preview);

  final String id;

  /// What the AI says the request is: its own text (cleaned of control and bidirectional characters), to be shown
  /// as the AI's words.
  final String label;
  final String tool;

  /// What it is; an edit approved as another category whose re-check finds native code becomes [AgentCategory.native]
  /// and waits again.
  AgentCategory category;
  final AgentIdentity agent;

  /// The client's self-reported name (display only).
  final String client;
  final DateTime at;
  final String? projectId;
  final EditPreview? preview;
  RequestStatus status = RequestStatus.pending;

  /// What a call other than an edit will send, for the approval prompt (a chat message's text, cleaned and cut):
  /// in memory only, never in [toJson] or [toStorage], so it is never saved with the request.
  String? detail;

  /// What a one-time allow of this request is bound to (a hash of [detail]'s full text): the next call is let
  /// through only when it carries the same.
  String? binding;

  /// Why it was denied, failed or couldn't be undone.
  String? reason;

  /// The edit this one undoes.
  String? undoOf;

  /// A last check before an approved request applies (an undo's "changed since"); a reason refuses it.
  String? Function(CollabTree current)? _guard;

  final _settled = Completer<void>();

  bool get isEdit => preview != null;
  List<String> get lines => preview?.lines ?? (detail == null ? const [] : [detail!]);

  /// The native source changes, each with its whole text and a line diff, for the approval prompt.
  List<Map<String, Object?>> get nativeChanges => [
        for (final n in preview?.native ?? const <NativeChange>[])
          {
            ...n.toJson(),
            'diff': lineDiff(n.before, n.after),
            'hiddenCharacters': hasHiddenCharacters(n.after ?? ''),
          },
      ];

  /// For the AI and the app. `aiText` names the fields that hold text the AI wrote (show it as the AI's words).
  Map<String, Object?> toJson() => {
        'id': id,
        'label': label,
        'tool': tool,
        'category': category.wire,
        'agent': agent.toJson(),
        'client': client,
        'at': at.toUtc().toIso8601String(),
        'status': status.wire,
        if (undoOf != null) 'undoOf': undoOf,
        if (reason != null) 'reason': reason,
        if (isEdit) 'summary': preview!.summary,
        if (isEdit) 'changes': lines,
        'aiText': ['label', if (isEdit) ...['summary', 'changes']],
      };

  /// What is kept across restarts: for an applied edit also what its undo needs.
  Map<String, Object?> toStorage() => {
        ...toJson(),
        if (projectId != null) 'projectId': projectId,
        if (status == RequestStatus.applied && preview != null) ...{
          'inverses': [for (final o in preview!.inverses) o.toJson()],
          'after': preview!.after,
          'hidden': {for (final e in preview!.hidden.entries) e.key: e.value.toList()},
          'touched': preview!.touched.toList(),
        },
      };
}

/// The outcome of [AgentEditBook.gate] for a call other than an edit.
class Gate {
  const Gate._(this.allowed, this.request);
  final bool allowed;

  /// The request the user was asked (null when nothing asked).
  final AgentRequest? request;
}

/// AI clients' requests: the permission check, the approval queue, the applied edits and their undo.
class AgentEditBook {
  AgentEditBook({required this.workspace, required this.settings, DateTime Function()? clock, Random? random})
      : _clock = clock ?? DateTime.now,
        _random = random ?? Random.secure();

  final AgentWorkspace workspace;
  final ConnectorSettings Function() settings;
  final DateTime Function() _clock;
  final Random _random;

  /// The most requests remembered (the oldest settled ones go first) and the most waiting at once.
  static const maxRecords = 100, maxPending = 16;

  final _requests = <String, AgentRequest>{};
  final _once = <String>{};

  /// The allowed request each [_once] entry came from, so the call it lets through can finish it.
  final _onceRequests = <String, AgentRequest>{};
  final _changes = StreamController<AgentRequest>.broadcast(sync: true);

  /// Each request when it is added or changes status: the app's approval prompt and history store listen.
  Stream<AgentRequest> get changes => _changes.stream;

  /// Every remembered request, oldest first.
  List<AgentRequest> get all {
    _expire();
    return List.unmodifiable(_requests.values);
  }

  /// The requests waiting for the user, oldest first.
  List<AgentRequest> get pending => [for (final e in all) if (e.status == RequestStatus.pending) e];

  AgentRequest? byId(String id) {
    _expire();
    return _requests[id];
  }

  // ---------------------------------------------------------------------------------------------------------------
  // Calls other than edits

  /// Whether [agent] may run [tool] ([category]) now: the level or a rule lets it through, a one-time allow given
  /// after an earlier call timed out is used up, or the user is asked and the call waits for the answer.
  ///
  /// [detail] is shown in the prompt and never saved ([AgentRequest.detail]); with [binding] a one-time allow lets
  /// through only a call with the same binding (the same message, say), not any later call of the tool.
  Future<Gate> gate(AgentCategory category, String tool, AgentIdentity agent,
      {required String client, required String label, String? detail, String? binding}) async {
    if (settings().allows(category, tool, agent)) return const Gate._(true, null);
    final key = _onceKey(category, tool, agent, binding);
    if (_once.remove(key)) return Gate._(true, _onceRequests.remove(key));
    _expire();
    if (pending.length >= maxPending) throw const EditRefused('Too many requests are waiting for the user: wait for answers');
    final r = AgentRequest._(_newId(), plainAiText(label), tool, category, agent, plainAiText(client, 64), _clock(),
        workspace.projectId, null)
      ..detail = detail == null ? null : plainAiText(detail, 280)
      ..binding = binding;
    _remember(r);
    _changes.add(r);
    await waitFor(r, Duration(seconds: settings().approvalWaitSeconds));
    if (r.status == RequestStatus.allowed) {
      _once.remove(key);
      _onceRequests.remove(key);
      return Gate._(true, r);
    }
    return Gate._(false, r);
  }

  static String _onceKey(AgentCategory c, String tool, AgentIdentity a, [String? binding]) =>
      '${a.id}/${c.wire}/$tool${binding == null ? '' : '/$binding'}';

  // ---------------------------------------------------------------------------------------------------------------
  // Checking

  /// Checks [raw] (the AI's ops as JSON) on a copy of the open project: each op is read, given a default key or id
  /// where it left one out, and applied in order; then the whole is checked as a project. Throws [EditRefused].
  EditPreview preview(Object? raw, {AgentIdentity agent = AgentIdentity.local}) {
    if (raw is! List || raw.isEmpty) throw const EditRefused('ops must be a non-empty array of ops');
    final tree = _openTree(raw.length);
    final made = <String>{};
    return _check(tree, [for (var i = 0; i < raw.length; i++) _read(raw[i], i, agent, made)], made: made);
  }

  /// Checks ops the app built for an action ([AgentWorkspace.opsFor]).
  EditPreview previewAction(AgentAction action, AgentIdentity agent) {
    final tree = _openTree(0);
    final List<Op> ops;
    try {
      ops = workspace.opsFor(action, tree);  // reads the tree only; the ops then apply to it
    } on ArgumentError catch (e) {
      throw EditRefused('${e.message}');
    }
    if (ops.isEmpty) throw const EditRefused(noChangeRefusal);
    if (ops.length > settings().maxOpsPerEdit) throw EditRefused('${ops.length} ops is over the limit of ${settings().maxOpsPerEdit} per edit');
    return _check(tree, [for (final op in ops) (_) => op.withHeader(author: agent.id, clientSeq: 0, baseSeq: 0)],
        atLeast: action.atLeast);
  }

  CollabTree _openTree(int count) {
    final blocked = workspace.editBlocked;
    if (blocked != null) throw EditRefused(blocked);
    final most = settings().maxOpsPerEdit;
    if (count > most) throw EditRefused('$count ops is over the limit of $most per edit: split it');
    final tree = workspace.readTree();
    if (tree == null) throw const EditRefused('No project is open');
    return tree;
  }

  /// Applies [ops] in order to [tree] (changing it), collecting inverses, the readable changes and the category.
  /// Native checks look at the tree as it is just before each op.
  EditPreview _check(CollabTree tree, List<Op Function(CollabTree)> ops, {Set<String> made = const {}, AgentCategory? atLeast}) {
    final applied = <Op>[], inverses = <Op>[], touched = <String>{}, changes = <Map<String, Object?>>[];
    final native = <NativeChange>[];
    var category = atLeast ?? AgentCategory.edit;
    AgentCategory most(AgentCategory a, AgentCategory b) => a.index >= b.index ? a : b;
    for (var i = 0; i < ops.length; i++) {
      final Op op;
      try {
        op = ops[i](tree);
      } on EditRefused catch (e) {
        throw EditRefused('op $i: ${e.message}');
      }
      final wrong = _wrongType(op, tree);
      if (wrong != null) throw EditRefused('op $i: $wrong');
      final change = _describe(op, tree);
      if (workspace.isNative(op, tree) && (workspace.liveSession || !workspace.nativeTrusted(op, tree))) {
        category = AgentCategory.native;
        native.addAll(workspace.describeNative(op, tree));
      }
      final Op? inverse;
      try {
        inverse = tree.apply(op);
      } on OpRejected catch (e) {
        throw EditRefused('op $i (${op.type.wire}) refused: ${e.message}');
      }
      applied.add(op);
      if (inverse != null) inverses.add(inverse);
      touched.add(_nodeOf(op));
      changes.add(change);
      if (op is DeleteOp) category = most(category, AgentCategory.destructive);
      if (_addsTrack(op, tree)) category = most(category, AgentCategory.structure);
    }
    final problem = workspace.check(tree);
    if (problem != null) throw EditRefused('The result is not a valid project: $problem');
    // What an undo would hide: the nodes this edit added or brought back.
    final hidden = <String, Set<String>>{
      for (final op in applied)
        if (op is InsertOp || op is ReviveOp) _nodeOf(op): _visibleUnder(tree, _nodeOf(op)),
    };
    return EditPreview(applied, inverses, tree, touched, {for (final id in touched) id: _state(tree, id)}, hidden,
        changes, category, [for (final id in made) if (touched.contains(id)) id], native);
  }

  /// Reads op [i] of the AI's list into a function that makes the op against the tree it will apply to (so a key
  /// or id left out is filled from the tree as it stands after the ops before it).
  Op Function(CollabTree) _read(Object? raw, int i, AgentIdentity agent, Set<String> made) {
    if (raw is! Map) throw EditRefused('op $i is not an object');
    final m = <String, Object?>{for (final e in raw.entries) if (e.key is String) e.key as String: e.value};
    final name = m.remove('op');
    final type = name is String ? OpType.byWire(name) : null;
    if (type == null || !const {OpType.set, OpType.insert, OpType.move, OpType.delete, OpType.revive, OpType.text}.contains(type)) {
      throw EditRefused('op $i: "op" must be one of set, insert, move, delete, revive, text');
    }
    return (tree) {
      final body = Map<String, Object?>.of(m);
      if (type == OpType.insert) {
        final kind = body['kind'];
        if (kind is! String) throw const EditRefused('an insert needs a "kind"');
        body['fields'] ??= <String, Object?>{};
        if (body['fields'] is! Map) throw const EditRefused('"fields" must be an object');
        if (body['node'] == null) {
          final id = NodeIds.create(kindPrefixes[kind] ?? 'n', _random);
          body['node'] = id;
          made.add(id);
        }
        if (_idFieldKinds.contains(kind)) {
          final f = <String, Object?>{
            for (final e in (body['fields'] as Map).entries)
              if (e.key is String) e.key as String: e.value,
          };
          f['id'] ??= body['node'];
          body['fields'] = f;
        }
      }
      if (type == OpType.text) body['lockEpoch'] ??= 0;
      if ((type == OpType.insert || type == OpType.move) && body['key'] == null) {
        final parent = body['parent'], list = body['list'];
        if (parent is! String || list is! String) throw const EditRefused('needs "parent" and "list"');
        String? last;
        for (final s in tree.children(parent, list, includeDeleted: true)) {
          final k = tree.node(s)!.key;
          if (last == null || k.compareTo(last) > 0) last = k;
        }
        body['key'] = FractionalKeys.between(last, null);
      }
      try {
        return opFromJsonBody(type, body, CollabLimits.standard).withHeader(author: agent.id, clientSeq: 0, baseSeq: 0);
      } on CollabDecodeError catch (e) {
        throw EditRefused(e.message);
      }
    };
  }

  /// Why [op] gives a field a value of another JSON type than the project holds there (the field's value before a
  /// set, or the same field of a sibling of that kind for an insert), naming the field; null when it fits.
  static String? _wrongType(Op op, CollabTree before) {
    String? kindOf(Object? v) => switch (v) {
          null => null,
          bool() => 'true or false',
          num() => 'a number',
          String() => 'a string',
          List() => 'a list',
          Map() => 'an object',
          _ => null,
        };
    String? clash(String kind, String field, Object? had, Object? value) {
      final want = kindOf(had), got = kindOf(value);
      if (want == null || got == null || want == got) return null;
      return '$kind field "$field" takes $want, not $got (${jsonEncode(value)})';
    }
    switch (op) {
      case SetOp(:final node, :final field, :final value):
        final n = before.node(node);
        return n == null ? null : clash(n.kind, field, n.fields[field], value);
      case InsertOp(:final parent, :final list, :final kind, :final fields):
        final like = [
          for (final id in before.children(parent, list).take(32))
            if (before.node(id)!.kind == kind) before.node(id)!,
        ];
        for (final MapEntry(:key, :value) in fields.entries) {
          final had = like.map((n) => n.fields[key]).where((v) => v != null).firstOrNull;
          final c = clash(kind, key, had, value);
          if (c != null) return c;
        }
        return null;
      default:
        return null;
    }
  }

  /// Whether [op] (already applied to [after]) adds a track: an insert of one, or bringing one back.
  static bool _addsTrack(Op op, CollabTree after) =>
      (op is InsertOp && op.kind == 'track') || (op is ReviveOp && after.node(op.node)?.kind == 'track');

  static String _nodeOf(Op op) => switch (op) {
        SetOp(:final node) || TextOp(:final node) || InsertOp(:final node) || MoveOp(:final node) => node,
        DeleteOp(:final node) || ReviveOp(:final node) => node,
        _ => rootId,
      };

  /// A node's state for an undo's "changed since": by ids (its parent, list and fields), not its position key. The
  /// app's tree is rebuilt from the project on each read, giving every node after an inserted one a new key, so a
  /// key would read as a change (an AI couldn't undo a track it added between others, 2026-12-09).
  static String _state(CollabTree t, String id) {
    final n = t.node(id);
    if (n == null) return 'null';
    return canonicalJson({'kind': n.kind, 'parent': n.parent, 'list': n.list, 'deleted': n.deleted, 'fields': n.fields});
  }

  /// A stored state from before states left out the position key (edits kept across a restart), without it.
  static String _withoutKey(String state) {
    if (!state.contains('"key"')) return state;
    final j = jsonDecode(state);
    return j is Map<String, dynamic> ? canonicalJson(j..remove('key')) : state;
  }

  /// Every visible node under [id].
  static Set<String> _visibleUnder(CollabTree t, String id) {
    final out = <String>{};
    final stack = [id];
    while (stack.isNotEmpty) {
      final at = t.node(stack.removeLast());
      if (at == null) continue;
      for (final list in t.schema.kinds[at.kind]?.lists.keys ?? const <String>[]) {
        for (final c in t.children(at.id, list)) {
          if (out.add(c)) stack.add(c);
        }
      }
    }
    return out;
  }

  static String _name(CollabTree t, String id) {
    final n = t.node(id);
    if (n == null) return id;
    final name = n.fields['name'];
    return name is String && name.isNotEmpty ? '${n.kind} $id "${plainAiText(name, 40)}"' : '${n.kind} $id';
  }

  static String _value(Object? v) => plainAiText(canonicalJson(v), 80);

  /// The change [op] makes to [t] (before it applies), as a line and its parts.
  Map<String, Object?> _describe(Op op, CollabTree t) {
    switch (op) {
      case SetOp(:final node, :final field, :final value):
        final old = t.node(node)?.fields[field];
        return {'op': 'set', 'node': node, 'kind': t.node(node)?.kind, 'field': field, 'from': old, 'to': value,
          'line': 'set ${_name(t, node)} .${plainAiText(field, 64)}: ${_value(old)} -> ${_value(value)}'};
      case TextOp(:final node, :final field, :final value):
        final old = t.node(node)?.fields[field];
        return {'op': 'text', 'node': node, 'kind': t.node(node)?.kind, 'field': field,
          'line': 'rewrite ${_name(t, node)} .${plainAiText(field, 64)} (${old is String ? old.length : 0} -> ${value.length} characters)'};
      case InsertOp(:final node, :final kind, :final parent, :final list, :final fields):
        final name = fields['name'];
        return {'op': 'insert', 'node': node, 'kind': kind, 'parent': parent, 'list': list,
          'line': 'add $kind $node${name is String ? ' "${plainAiText(name, 40)}"' : ''} to ${_name(t, parent)} .$list'};
      case MoveOp(:final node, :final parent, :final list):
        return {'op': 'move', 'node': node, 'kind': t.node(node)?.kind, 'parent': parent, 'list': list,
          'line': 'move ${_name(t, node)} to ${_name(t, parent)} .$list'};
      case DeleteOp(:final node):
        final under = t.node(node) == null ? 0 : _visibleUnder(t, node).length;
        return {'op': 'delete', 'node': node, 'kind': t.node(node)?.kind,
          'line': 'delete ${_name(t, node)}${under > 0 ? ' and $under node${under == 1 ? '' : 's'} under it' : ''}'};
      case ReviveOp(:final node):
        return {'op': 'revive', 'node': node, 'kind': t.node(node)?.kind, 'line': 'bring back ${_name(t, node)}'};
      default:
        return {'op': op.type.wire, 'line': op.type.wire};
    }
  }

  // ---------------------------------------------------------------------------------------------------------------
  // Applying

  /// An edit: applied at once when the level or a rule lets its category through for [tool], else queued for the
  /// user. Throws [EditRefused] when it can't be applied or queued.
  /// [preAllowed]: the user already let the call through (a render's file going into the project).
  AgentRequest submit(EditPreview p, {required String label, required String tool, required AgentIdentity agent, required String client,
      bool preAllowed = false}) =>
      _submit(p, label, tool, agent, client, preAllowed: preAllowed);

  AgentRequest _submit(EditPreview p, String label, String tool, AgentIdentity agent, String client,
      {String? undoOf, String? Function(CollabTree)? guard, bool preAllowed = false}) {
    _expire();
    // In a live session native code always waits for the user: no level, rule or earlier trust lets it through.
    final askNative = p.category == AgentCategory.native && workspace.liveSession;
    final direct = !askNative &&
        (preAllowed || settings().allows(p.category, tool, agent) || _once.remove(_onceKey(p.category, tool, agent)));
    if (!direct) {
      // A retry after a lost reply (a 502 through the tunnel) asks again for what is already waiting: the same
      // client, tool, label and changes get the waiting request back, not a second one. An edit that inserts makes
      // new ids each time, so it differs: request_key covers those (CawAgentTools).
      final cleaned = plainAiText(label.trim().isEmpty ? 'AI edit' : label), from = plainAiText(client, 64);
      final same = pending.where((r) => r.agent == agent && r.client == from && r.tool == tool && r.label == cleaned &&
          r.projectId == workspace.projectId && r.undoOf == undoOf && _sameLines(r.lines, p.lines)).firstOrNull;
      if (same != null) return same;
    }
    if (!direct && pending.length >= maxPending) {
      throw const EditRefused('Too many requests are waiting for the user: wait for answers (caw_edit_status)');
    }
    final r = AgentRequest._(_newId(), plainAiText(label.trim().isEmpty ? 'AI edit' : label), tool, p.category, agent,
        plainAiText(client, 64), _clock(), workspace.projectId, p)
      ..undoOf = undoOf
      .._guard = guard;
    _remember(r);
    if (direct) {
      _commit(r, fresh: false);
    } else {
      _changes.add(r);
    }
    return r;
  }

  static bool _sameLines(List<String> a, List<String> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  /// The call request [r] let through has run: done, or failed with [failure]. Every request ends in a final state.
  void finished(AgentRequest r, {String? failure}) {
    if (r.status != RequestStatus.allowed) return;
    _settle(r, failure == null ? RequestStatus.done : RequestStatus.failed, failure == null ? null : plainAiText(failure, 200));
  }

  /// Waits up to [wait] for [r] to leave pending.
  Future<void> waitFor(AgentRequest r, Duration wait) async {
    if (r.status != RequestStatus.pending || wait == Duration.zero) return;
    await r._settled.future.timeout(wait, onTimeout: () {});
  }

  /// The user's "Allow once": an edit applies to the project as it is now (re-checked: if it no longer applies, or
  /// an undo's target changed since, it fails and nothing changes; if it now changes native code it wasn't asked as,
  /// it stays pending as native code); another call goes ahead, or, if the AI's call
  /// already answered "pending", its next call of that tool does. Null when no pending request has that id.
  AgentRequest? allowOnce(String id) {
    final r = byId(id);
    if (r == null || r.status != RequestStatus.pending) return null;
    if (r.isEdit) {
      _commit(r, fresh: true);
    } else {
      _once.add(_onceKey(r.category, r.tool, r.agent, r.binding));
      _onceRequests[_onceKey(r.category, r.tool, r.agent, r.binding)] = r;
      _settle(r, RequestStatus.allowed, null);
    }
    return r;
  }

  /// The user's "Allow always": a rule for the request's category and agent, through its tool alone unless that tool
  /// can do anything in its category ([generalTools]) or [wholeCategory]; then as [allowOnce]. The caller saves the
  /// settings. Null when no pending request has that id.
  AgentRequest? allowAlways(String id, {bool wholeCategory = false}) {
    final r = byId(id);
    if (r == null || r.status != RequestStatus.pending) return null;
    settings().addRule(r.category, r.agent,
        tool: wholeCategory || generalTools.contains(r.tool) ? null : r.tool, random: _random, now: _clock());
    return allowOnce(id);
  }

  /// The user's "Deny".
  AgentRequest? deny(String id, {String reason = 'The user denied it'}) {
    final r = byId(id);
    if (r == null || r.status != RequestStatus.pending) return null;
    _settle(r, RequestStatus.denied, reason);
    return r;
  }

  /// Denies every pending request (the connector stops).
  void denyAll(String reason) {
    for (final r in pending) {
      _settle(r, RequestStatus.denied, reason);
    }
  }

  void _commit(AgentRequest r, {required bool fresh}) {
    var p = r.preview!;
    try {
      if (fresh) {
        final blocked = workspace.editBlocked;
        if (blocked != null) throw EditRefused(blocked);
        final tree = workspace.readTree();
        if (tree == null) throw const EditRefused('No project is open');
        if (r.projectId != workspace.projectId) throw const EditRefused('Another project is open now');
        final refused = r._guard?.call(tree);
        if (refused != null) throw EditRefused(refused);
        final ops = p.ops;
        final again = _check(tree, [for (final op in ops) (_) => op], atLeast: p.category);
        if (again.category == AgentCategory.native && r.category != AgentCategory.native) {
          // The project changed since it was asked (a live session began, a component's trust went): the approval
          // was not for native code, so it waits again, shown as native code, for an answer that is.
          r.category = AgentCategory.native;
          p.native = again.native;
          _changes.add(r);
          return;
        }
        p = EditPreview(again.ops, again.inverses, again.next, again.touched, again.after, again.hidden, p.changes,
            p.category, p.created, const [], summary: p.summary);
      }
      workspace.commit(p.next!, p.touched, r.label, r.agent);
      // An approval re-ran the ops: what was applied replaces what was checked (on the direct path p is the
      // request's own preview, and clearing it would lose what its undo checks).
      if (!identical(p, r.preview)) {
        r.preview!
          ..ops = p.ops
          ..inverses = p.inverses
          ..after.clear()
          ..after.addAll(p.after)
          ..hidden.clear()
          ..hidden.addAll(p.hidden);
      }
      _settle(r, RequestStatus.applied, null);
    } on EditRefused catch (x) {
      _settle(r, RequestStatus.failed, x.message);
    } on StateError catch (x) {
      _settle(r, RequestStatus.failed, x.message);
    }
  }

  void _settle(AgentRequest r, RequestStatus status, String? reason) {
    r
      ..status = status
      ..reason = reason
      .._guard = null;
    r.preview?._release(keepUndo: status == RequestStatus.applied);
    if (!r._settled.isCompleted) r._settled.complete();
    _changes.add(r);
  }

  /// Why undoing [e] on [tree] would overwrite something, or null when it wouldn't.
  String? _undoProblem(AgentRequest e, CollabTree tree) {
    final p = e.preview!;
    final changed = [for (final n in p.after.entries) if (_state(tree, n.key) != _withoutKey(n.value)) n.key];
    if (changed.isNotEmpty) {
      return 'Changed since edit ${e.id}: ${changed.take(8).map((n) => _name(tree, n)).join(', ')}'
          '${changed.length > 8 ? ' and ${changed.length - 8} more' : ''}. Undo would overwrite those changes';
    }
    for (final h in p.hidden.entries) {
      final added = _visibleUnder(tree, h.key).difference(h.value);
      if (added.isNotEmpty) {
        return 'Since edit ${e.id}, ${added.take(8).map((n) => _name(tree, n)).join(', ')} '
            '${added.length == 1 ? 'was' : 'were'} put inside ${_name(tree, h.key)}. Undo would hide '
            '${added.length == 1 ? 'it' : 'them'}';
      }
    }
    return null;
  }

  /// Undoes applied edit [id]: its inverses, reversed, as a new edit with the category they really have (removing
  /// what the edit added is a delete). Refused when anything changed what it changed, or was put inside what it
  /// added, since. [byUser]: the user asked in the app, so no approval is needed; otherwise it goes through the
  /// permission check like any edit (its "changed since" check runs again when it is approved).
  AgentRequest undo(String id, {required bool byUser, AgentIdentity agent = AgentIdentity.local, String client = 'AI client'}) {
    final e = byId(id);
    if (e == null || !e.isEdit) throw EditRefused('No edit $id');
    if (e.status != RequestStatus.applied) throw EditRefused('Edit $id is ${e.status.wire}, not applied');
    if (!byUser && e.agent != agent) throw EditRefused('Edit $id is another AI\'s');
    if (e.projectId != workspace.projectId) throw EditRefused('Edit $id was made on another project');
    if (e.preview!.inverses.isEmpty) throw EditRefused('Edit $id can no longer be undone here (its undo was not kept)');
    final tree = workspace.readTree();
    if (tree == null) throw const EditRefused('No project is open');
    final problem = _undoProblem(e, tree);
    if (problem != null) throw EditRefused(problem);
    final p = _check(tree, [for (final op in e.preview!.inverses.reversed) (_) => op]);
    if (byUser) {
      final blocked = workspace.editBlocked;
      if (blocked != null) throw EditRefused(blocked);
      workspace.commit(p.next!, p.touched, 'Undo ${e.label}', e.agent);
      _settle(e, RequestStatus.undone, null);
      return e;
    }
    final u = _submit(p, 'Undo: ${e.label}', 'caw_undo_edit', agent, client,
        undoOf: e.id, guard: (t) => e.status == RequestStatus.applied ? _undoProblem(e, t) : 'Edit ${e.id} is ${e.status.wire} now');
    _watchUndo(u, e);
    return u;
  }

  void _watchUndo(AgentRequest u, AgentRequest of) {
    void done() {
      if (u.status == RequestStatus.applied && of.status == RequestStatus.applied) _settle(of, RequestStatus.undone, null);
    }

    if (u.status != RequestStatus.pending) {
      done();
    } else {
      u._settled.future.then((_) => done());
    }
  }

  String _newId() {
    const digits = '0123456789abcdefghijklmnopqrstuvwxyz';
    String id;
    do {
      id = 'e${List.generate(6, (_) => digits[_random.nextInt(36)]).join()}';
    } while (_requests.containsKey(id));
    return id;
  }

  void _remember(AgentRequest r) {
    _requests[r.id] = r;
    if (_requests.length <= maxRecords) return;
    for (final old in _requests.values.toList()) {
      if (_requests.length <= maxRecords) break;
      if (old.status != RequestStatus.pending) _requests.remove(old.id);
    }
  }

  void _expire() {
    final limit = Duration(minutes: settings().pendingExpiryMinutes);
    final now = _clock();
    for (final r in _requests.values.toList()) {
      if (r.status == RequestStatus.pending && now.difference(r.at) >= limit) {
        _settle(r, RequestStatus.expired, 'Nobody answered within ${limit.inMinutes} minutes');
      }
    }
  }

  // ---------------------------------------------------------------------------------------------------------------
  // Keeping across restarts

  /// The settled requests, newest last, as stored data.
  List<Map<String, Object?>> toStorage() =>
      [for (final r in _requests.values) if (r.status != RequestStatus.pending) r.toStorage()];

  /// Puts back what [toStorage] gave (untrusted: anything malformed is skipped). Requests already here stay.
  void restore(Object? stored) {
    if (stored is! List) return;
    for (final j in stored.take(maxRecords)) {
      final r = _fromStorage(j);
      if (r != null && !_requests.containsKey(r.id)) _remember(r);
    }
  }

  AgentRequest? _fromStorage(Object? j) {
    if (j is! Map) return null;
    final id = j['id'], label = j['label'], tool = j['tool'], at = j['at'];
    final category = AgentCategory.byWire(j['category']);
    final status = RequestStatus.byWire(j['status']);
    if (id is! String || id.length > 16 || label is! String || tool is! String || category == null || status == null ||
        status == RequestStatus.pending || at is! String) {
      return null;
    }
    final when = DateTime.tryParse(at);
    if (when == null) return null;
    EditPreview? p;
    final changes = j['changes'];
    if (changes is List) {
      final lines = [for (final c in changes) if (c is String) {'line': plainAiText(c, 400)}];
      var ops = const <Op>[];
      final after = <String, String>{}, hidden = <String, Set<String>>{};
      final touched = <String>{};
      var applied = status == RequestStatus.applied;
      if (applied) {
        try {
          ops = [for (final o in j['inverses'] as List) opFromJson(o)];
          (j['after'] as Map).forEach((k, v) => after[k as String] = v as String);
          (j['hidden'] as Map).forEach((k, v) => hidden[k as String] = {for (final x in v as List) x as String});
          touched.addAll([for (final t in j['touched'] as List) t as String]);
        } on Object {
          applied = false;  // what its undo needs is damaged: it is history only
        }
      }
      final summary = j['summary'];
      p = EditPreview(const [], applied ? ops : const [], null, touched, after, hidden, lines, category, const [], const [],
          summary: summary is String ? plainAiText(summary, 200) : null);
    }
    final projectId = j['projectId'];
    final r = AgentRequest._(id, plainAiText(label), plainAiText(tool, 64), category, AgentIdentity.fromJson(j['agent']),
        plainAiText(j['client'] is String ? j['client'] as String : 'AI client', 64), when,
        projectId is String ? projectId : null, p)
      ..status = status
      ..reason = j['reason'] is String ? plainAiText(j['reason'] as String, 400) : null
      ..undoOf = j['undoOf'] is String ? j['undoOf'] as String : null;
    if (!r._settled.isCompleted) r._settled.complete();
    return r;
  }
}
