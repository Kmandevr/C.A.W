// The open project as the AI connector's workspace: the project as a caw_collab tree, checked back through the
// project file's own reader, and an AI's edit applied as another author's change (no step of the user's undo; the
// user's own steps skip what it changed). Native code: a C++ component's source or dependencies, or a device that loads
// one, asks unless the user's existing trust choice covers that exact source (in a live session it always asks).
// Higher-level actions are made with the app's own model on a copy of the project and turned into tree ops. In a
// live session the edit goes to the session as the AI's own member's ops (collab/agent_sink.dart).
import 'dart:convert';
import 'dart:io';

import 'package:caw_collab/caw_collab.dart';
import 'package:caw_collab/mcp.dart';

import '../../engine/component_info.dart' show ComponentParameterInfo, NativeComponentInfo;
import '../../engine/engine.dart' show NativeComponentTrust;
import '../app_state.dart';
import '../collab/project_ops.dart' show OpList, ProjectDelete, ProjectDocOps, ProjectMove, ProjectOp, kProjectNode;
import '../collab/project_tree.dart';
import '../collab/tree_diff.dart';
import '../cpp_component.dart';
import '../files_catalog.dart';
import '../native_trust.dart';
import '../pattern_doc.dart' show PatternDoc;
import '../audio_clips.dart' show AudioAssetDoc, AudioClipDoc;
import '../audio_edit.dart';
import '../sample_packs.dart';
import '../collab/rights.dart' show sessionOnlyReason;
import '../device_names.dart';
import '../field_guides.dart';
import 'ai_actions.dart';
import 'ai_bounce.dart' show applyBounce;
import 'ai_edits.dart';
import 'ai_mix.dart' show applyLevel, applyMasterChain;
import 'ai_native.dart';
import 'ai_swing.dart';
import 'ai_music.dart' as music;
import 'ai_render.dart';
import 'ai_studio.dart';
import '../project.dart';
import '../project_library.dart' show ProjectMeta;
import '../routing.dart' show ComponentKeyDoc, RoutingPlan;
import '../routing_edit.dart' show componentKeyParams;
import '../user_presets.dart';
import '../templates.dart';

/// What the workspace needs from the app, so it can be tested without an engine.
abstract interface class AgentProjectHost {
  /// The open project.
  ProjectDoc get project;

  /// A number that moves whenever [project] changes in place (an edit, a value moved), or null when the host can't
  /// tell: with it, the workspace keeps the project's tree between reads instead of rebuilding it for each.
  int? get projectGen;

  /// Why the project can't take an edit now, or null.
  String? get editBlocked;

  /// Whether the open project is a live session's song ([AgentWorkspace.liveSession]).
  bool get liveSession;

  /// Makes [next] the open project as [agent]'s edit; [touched] names what it changed. In a live session it goes to
  /// the session as the agent's own member's ops.
  void applyAgentProject(ProjectDoc next, Iterable<ProjectOp> touched, AgentIdentity agent);

  /// The user's trust choice for exactly [fingerprint] of [componentId] (null: none, it would ask).
  NativeComponentTrust? trustFor(String componentId, String fingerprint);

  /// Name, tempo and the like for `caw_status`.
  Map<String, Object?> status();

  /// The track templates (bundled and the user's).
  List<TemplateDoc> get trackTemplates;

  /// The engine's built-in and loaded components.
  List<NativeComponentInfo> get components;

  /// The user's own presets ("My presets"), device and track.
  List<UserPreset> get userPresets;

  /// The playhead and what the user has selected ([AgentWorkspace.context], and "playhead" positions).
  AgentView get view;

  /// Copies the open project as the app's Duplicate does (a new id, [name] or "`<name>` copy"), saved; [open] opens
  /// the copy. Throws [EditRefused] where the project may not be kept.
  Future<({String id, String name})> duplicateProject({String? name, required bool open});
}

/// Parameters that repeat per slot (`a1_body_decay` ... `d16_body_decay`): the slots, the names after the slot,
/// grouped by the descriptor's group under the slot ("a1/body" gives "body"), and every id they cover.
class SlotFamily {
  SlotFamily(this.slots, this.suffixes, this.byGroup, this.ids);
  final List<String> slots, suffixes;
  final Map<String, List<String>> byGroup;
  final Set<String> ids;

  /// "a1-a16, b1-b16..." for the slots.
  String get slotsText {
    final runs = <String>[];
    var i = 0;
    final re = RegExp(r'^([a-z]+)(\d+)$');
    while (i < slots.length) {
      final m = re.firstMatch(slots[i])!;
      var j = i;
      while (j + 1 < slots.length) {
        final n = re.firstMatch(slots[j + 1])!;
        if (n.group(1) != m.group(1) || int.parse(n.group(2)!) != int.parse(re.firstMatch(slots[j])!.group(2)!) + 1) break;
        j++;
      }
      runs.add(i == j ? slots[i] : '${slots[i]}-${slots[j]}');
      i = j + 1;
    }
    return runs.join(', ');
  }
}

/// [c]'s slot families: ids `<letters><number>_<name>` whose slots (at least 4) share one set of names.
List<SlotFamily> slotFamilies(NativeComponentInfo c) {
  final re = RegExp(r'^([a-z]+\d+)_(.+)$');
  final bySlot = <String, List<ComponentParameterInfo>>{};
  for (final p in c.parameters) {
    final m = re.firstMatch(p.id);
    if (m != null) (bySlot[m.group(1)!] ??= []).add(p);
  }
  final byShape = <String, List<String>>{};
  for (final e in bySlot.entries) {
    final key = e.value.map((p) => p.id.substring(e.key.length)).join(',');
    (byShape[key] ??= []).add(e.key);
  }
  return [
    for (final slots in byShape.values)
      if (slots.length >= 4)
        () {
          final first = bySlot[slots.first]!;
          final byGroup = <String, List<String>>{};
          for (final p in first) {
            final g = p.group.contains('/') ? p.group.substring(p.group.indexOf('/') + 1) : (p.group.isEmpty ? 'other' : p.group);
            (byGroup[g] ??= []).add(p.id.substring(slots.first.length + 1));
          }
          return SlotFamily(slots, [for (final p in first) p.id.substring(slots.first.length + 1)], byGroup,
              {for (final s in slots) for (final p in bySlot[s]!) p.id});
        }(),
  ];
}

/// The workspace over an [AgentProjectHost].
class AppAgentWorkspace implements AgentWorkspace, AgentTransport, AgentProjectLibrary {
  AppAgentWorkspace(this.host, {this.renderer = const UnavailableRenderer()});

  @override
  Map<String, Object?> cue(AgentPosition at, {bool play = false}) => studioCue(host, at, play: play);

  @override
  Future<List<Map<String, Object?>>> listProjects() => studioListProjects(host);

  @override
  Future<AgentWorkspace?> readOnlyProject(String id) => studioReadOnly(host, id, this);

  final AgentProjectHost host;

  @override
  final AgentRenderer renderer;

  static const _cppField = 'cpp_components';

  /// Parameters listed per component in `caw_list_components` (the drums have thousands).
  static const maxListedParams = 64;

  /// The tree of the project as it was at ([_treeOf], [_treeGen]), and the project [check] read from tree [_checked]
  /// (at [_checkedChanges] of its changes) for [commit] to reuse: a call reads the tree several times and an edit
  /// checks and then commits the same tree, each a whole-project conversion on the UI isolate otherwise.
  CollabTree? _tree;
  ProjectDoc? _treeOf, _checkedDoc, _checkedOf;
  int? _treeGen, _checkedGen;
  CollabTree? _checked;
  int _checkedChanges = -1;

  @override
  CollabTree? readTree() {
    final p = host.project, gen = host.projectGen;
    if (gen == null) return ProjectTree.toTree(p, author: AgentIdentity.local.id);
    if (_tree == null || !identical(_treeOf, p) || _treeGen != gen) {
      _tree = ProjectTree.toTree(p, author: AgentIdentity.local.id);
      _treeOf = p;
      _treeGen = gen;
    }
    return _tree!.copy();
  }

  /// [next] as a project of the open one, reusing what [check] read when nothing changed since.
  ProjectDoc _fromTree(CollabTree next) {
    final p = host.project, gen = host.projectGen;
    final kept = _checkedDoc;
    if (kept != null && gen != null && identical(_checked, next) && _checkedChanges == next.changes &&
        identical(_checkedOf, p) && _checkedGen == gen) {
      return kept;
    }
    final doc = ProjectTree.fromTree(next, local: p, id: p.id);
    if (gen != null) {
      _checked = next;
      _checkedChanges = next.changes;
      _checkedDoc = doc;
      _checkedOf = p;
      _checkedGen = gen;
    }
    return doc;
  }

  @override
  String? get projectId => host.project.id;

  @override
  Map<String, Object?> status() => host.status();

  @override
  String? get editBlocked => host.editBlocked;

  @override
  bool get liveSession => host.liveSession;

  @override
  Map<String, Object?>? context() {
    final t = readTree();
    if (t == null) return null;
    final note = host.project.aiNote;
    return {
      // First, so every AI reads what an earlier one learnt before the song itself (owner, 2026-12-08).
      'ai_note': note ?? 'None yet: at the end, write what you learnt about this song and the user\'s style with '
          'caw_set_song ai_note',
      ...agentContext(host.project, t, host.view),
      ...music.songPicture(host.project, t),
    };
  }

  @override
  String? patternText(String pattern) {
    final t = readTree();
    if (t == null || t.node(pattern)?.kind != 'pattern') return null;
    final m = music.moduleOfNode(host.project, t, pattern);
    return m == null ? null : music.patternOf(m)?.text ?? m.source;
  }

  @override
  Map<String, Object?>? readNotes(String node) {
    final t = readTree();
    return t == null ? null : music.readNotes(host.project, t, node);
  }

  @override
  Map<String, Object?>? harmony(Map<String, Object?> args) {
    final t = readTree();
    return t == null ? null : music.harmony(host.project, t, args, host.view);
  }

  @override
  Map<String, Object?>? clipTimes(String node) {
    final t = readTree();
    return t == null ? null : music.clipTimesOfNode(host.project, t, node);
  }

  @override
  String? check(CollabTree next) {
    if (_components(next.node(rootId)?.fields[_cppField]) == null) {
      return 'cpp_components must be a list of components, each with its own non-empty component_id';
    }
    try {
      _fromTree(next);
      return null;
    } on TypeError catch (e) {
      // A value inside a field (a lane's points, a device's params) of the wrong JSON type: say so, not a Dart cast.
      final m = RegExp(r"type '(\w+)[^']*' is not a subtype of type '(\w+)").firstMatch('$e');
      return m == null
          ? 'a value has the wrong type'
          : 'a value inside a field is ${_jsonKind(m[1]!)} where the project takes ${_jsonKind(m[2]!)}: check the '
              'nested values the edit sets (caw_schema, or read the field first)';
    } on Object catch (e) {
      final text = '$e';
      return text.length > 300 ? '${text.substring(0, 300)}…' : text;
    }
  }

  static String _jsonKind(String dart) => switch (dart) {
        'String' => 'a string',
        'int' || 'double' || 'num' => 'a number',
        'bool' => 'true or false',
        'List' => 'a list',
        'Map' || '_Map' || 'LinkedHashMap' => 'an object',
        'Null' => 'null',
        _ => 'another type',
      };

  @override
  void commit(CollabTree next, Set<String> touched, String label, AgentIdentity agent) {
    final ProjectDoc doc;
    try {
      doc = _fromTree(next);
    } on Object catch (e) {
      throw StateError('The project reader refused the edit: $e');
    } finally {
      _checked = _checkedDoc = _checkedOf = null;  // the doc becomes the project: never handed out twice
    }
    // Conservative: every touched node counts as changed as a whole, so none of the user's own undo steps puts back
    // something the AI changed since.
    host.applyAgentProject(doc, [for (final id in touched) ProjectDelete(_projectId(next, id))], agent);
  }

  /// The project's own id for node [id] (a track's, clip's or pattern's `id` field), else the node id (a device's,
  /// send's or lane's uid).
  static String _projectId(CollabTree t, String id) {
    final f = t.node(id)?.fields['id'];
    return f is String ? f : id;
  }

  // ---------------------------------------------------------------------------------------------------------------
  // Native code

  /// The project's C++ components by component id, or null when [value] isn't a list of them with distinct,
  /// non-empty component ids (such a list is refused, never trusted).
  static Map<String, CppComponentDoc>? _components(Object? value) {
    if (value == null) return const {};
    if (value is! List) return null;
    final out = <String, CppComponentDoc>{};
    try {
      for (final c in value) {
        if (c is! Map) return null;
        final doc = CppComponentDoc.fromJson(Map<String, dynamic>.from(c));
        if (doc.componentId.isEmpty || out.containsKey(doc.componentId)) return null;
        out[doc.componentId] = doc;
      }
    } on Object {
      return null;
    }
    return out;
  }

  /// The component a device op makes a device load, when it is one of the project's C++ components.
  static String? _deviceComponent(Op op, CollabTree before) {
    final cpp = _components(before.node(rootId)?.fields[_cppField]) ?? const {};
    Object? id;
    if (op is InsertOp && op.kind == 'device') id = op.fields['id'];
    if (op is SetOp && op.field == 'id' && before.node(op.node)?.kind == 'device') id = op.value;
    if (op is ReviveOp && before.node(op.node)?.kind == 'device') id = before.node(op.node)!.fields['id'];
    return id is String && cpp.containsKey(id) ? id : null;
  }

  @override
  bool isNative(Op op, CollabTree before) =>
      (op is SetOp && op.node == rootId && op.field == _cppField) || _deviceComponent(op, before) != null;

  bool _trusted(CppComponentDoc c) =>
      host.trustFor(c.componentId, NativeTrustStore.sourceFingerprint(c)) == NativeComponentTrust.trusted;

  @override
  bool nativeTrusted(Op op, CollabTree before) {
    final had = _components(before.node(rootId)?.fields[_cppField]);
    final device = _deviceComponent(op, before);
    if (device != null) return had != null && _trusted(had[device]!);
    if (op is! SetOp) return false;
    final now = _components(op.value);
    if (now == null || had == null) return false;
    for (final c in now.values) {
      final old = had[c.componentId];
      final sameSource = old != null && NativeTrustStore.sourceFingerprint(old) == NativeTrustStore.sourceFingerprint(c);
      // A new component's dependencies count as unchanged only when it has none.
      final sameDeps = jsonEncode(old?.dependencies ?? const <String, String>{}) == jsonEncode(c.dependencies);
      if (sameSource && sameDeps) continue;  // unchanged
      if (!sameDeps || !_trusted(c)) return false;
    }
    return true;
  }

  @override
  List<NativeChange> describeNative(Op op, CollabTree before) {
    final had = _components(before.node(rootId)?.fields[_cppField]) ?? const {};
    final device = _deviceComponent(op, before);
    if (device != null) {
      // A device that loads a component: the whole source the user would be trusting.
      return [
        for (final f in had[device]!.files.entries) NativeChange(component: device, file: f.key, before: f.value, after: f.value),
      ];
    }
    if (op is! SetOp) return const [];
    final now = _components(op.value) ?? const {};
    final out = <NativeChange>[];
    for (final id in {...had.keys, ...now.keys}) {
      final a = had[id], b = now[id];
      for (final file in {...?a?.files.keys, ...?b?.files.keys}) {
        final x = a?.files[file], y = b?.files[file];
        if (x != y) out.add(NativeChange(component: id, file: file, before: x, after: y));
      }
      final da = a == null ? null : const JsonEncoder.withIndent('  ').convert(a.dependencies);
      final db = b == null ? null : const JsonEncoder.withIndent('  ').convert(b.dependencies);
      if (da != db) out.add(NativeChange(component: id, file: '(dependencies)', before: da, after: db));
    }
    return out;
  }

  // ---------------------------------------------------------------------------------------------------------------
  // Higher-level actions

  @override
  List<Map<String, Object?>> trackTemplates() => [
        for (final t in host.trackTemplates) {'id': t.id, 'name': t.name, 'summary': t.summary},
        for (final i in instrumentTemplates()) i.toJson(),
        for (final p in host.userPresets)
          if (p.kind == UserPresetKind.track)
            {'id': 'preset:${p.id}', 'name': p.name, 'summary': 'The user\'s track preset${_presetSummary(p)}'},
      ];

  /// What a user preset holds, for a listing (", Starling with Compressor, Reverb").
  String _presetSummary(UserPreset p) {
    String name(PresetDevice d) => DeviceNames.title(d.componentId, d.componentId);
    final inst = p.instrument ?? p.device;
    return [
      if (inst != null) ', ${name(inst)}',
      if (p.effects.isNotEmpty) ' with ${p.effects.map(name).join(', ')}',
      if (p.category.isNotEmpty) ' (${p.category})',
    ].join();
  }

  @override
  List<Map<String, Object?>> presets({String? component, String? kind}) {
    final out = <Map<String, Object?>>[];
    if (kind != 'track') {
      for (final c in host.components) {
        if (c.presets.isEmpty || (component != null && c.id != component)) continue;
        if (component == null) {
          out.add({'kind': 'device', 'source': 'built-in', 'component': c.id, 'name': DeviceNames.title(c.id, c.name),
            'presets': [for (final p in c.presets) p.name]});
        } else {
          for (final p in c.presets) {
            out.add({'preset': p.name, 'name': p.name, 'kind': 'device', 'source': 'built-in', 'component': c.id,
              if (p.description.isNotEmpty) 'description': p.description});
          }
        }
      }
    }
    for (final p in host.userPresets) {
      if (kind != null && p.kind.name != kind) continue;
      final comp = p.kind == UserPresetKind.device ? p.componentId : p.instrument?.componentId;
      if (component != null && comp != component) continue;
      out.add({
        'preset': 'user:${p.id}',
        'name': p.name,
        'kind': p.kind.name,
        'source': 'user',
        'component': ?comp,
        if (p.category.isNotEmpty) 'category': p.category,
        if (p.kind == UserPresetKind.track) ...{
          'template': 'preset:${p.id}',
          'effects': [for (final e in p.effects) e.componentId],
        },
      });
    }
    return out;
  }

  /// A preset of [component] by its `preset` value: "user:ID" (the user's device preset) or a built-in one's name;
  /// a user preset's name is taken too when no built-in has it. Its values and saved state, or an error naming
  /// what there is.
  ({Map<String, double> params, String? state, int stateVersion, String? name}) _devicePreset(String component, String preset) {
    final info = host.components.where((c) => c.id == component).firstOrNull;
    final users = [for (final p in host.userPresets) if (p.kind == UserPresetKind.device && p.componentId == component) p];
    final user = preset.startsWith('user:')
        ? users.where((p) => 'user:${p.id}' == preset).firstOrNull
        : (info?.presets.any((p) => p.name == preset) ?? false)
            ? null
            : users.where((p) => p.name.toLowerCase() == preset.toLowerCase()).firstOrNull;
    if (user != null) {
      final d = user.device!;
      return (params: Map.of(d.params), state: d.state, stateVersion: d.stateVersion, name: null);
    }
    if (preset == 'Init') return (params: <String, double>{}, state: null, stateVersion: 1, name: null);
    final built = info?.presets.where((p) => p.name == preset).firstOrNull;
    if (built == null) {
      final names = [...?info?.presets.map((p) => p.name), for (final p in users) 'user:${p.id} (${p.name})'];
      throw ArgumentError('$component has no preset "$preset"${names.isEmpty ? '' : ': ${names.take(30).join(', ')}'} '
          '(caw_list_presets)');
    }
    return (params: Map.of(built.params), state: null, stateVersion: 1, name: built.name);
  }

  /// Device [use] set to [preset] as the preset browser loads one (lib/ui/devices/kit/presets.dart:
  /// DevicePresets.apply): every parameter of the variant it plays (a merged device's preset names its variant, whose
  /// knobs differ: Talon's Bus ratio is a pick of four) at the preset's value, else the default; the preset's saved
  /// state when it has one; and no preset name left, since every value is set.
  void _loadPreset(ComponentUseDoc use, String preset) {
    final p = _devicePreset(use.id, preset);
    final info = _infoFor(use.id, preset == 'Init' ? use.params : p.params);
    final values = info == null
        ? p.params
        : {for (final q in info.parameters) q.id: p.params[q.id] ?? q.defaultValue};
    use.params
      ..clear()
      ..addAll(values);
    if (p.state != null) {
      use.state = p.state;
      use.stateVersion = p.stateVersion;
    }
    use.preset = null;
  }

  /// [component]'s descriptor for [params]: a merged device's variant (its knobs and ranges), else the component's.
  NativeComponentInfo? _infoFor(String component, Map<String, double> params) =>
      host.components.where((c) => c.id == component).firstOrNull?.forValues(params);

  /// One track template per built-in instrument (a merged instrument's every model: Starling's piano, guitar and
  /// harp...), so "add a piano" finds a piano: `instrument:<component>` or `instrument:<component>:<variant>`.
  List<InstrumentTemplate> instrumentTemplates() {
    final out = <InstrumentTemplate>[];
    for (final c in host.components) {
      if (!c.builtin || c.role != 'instrument') continue;
      final names = DeviceNames.of(c.id);
      final title = names?.title ?? c.name;
      final variant = c.parameters.where((p) => p.id == 'variant').firstOrNull;
      if (variant != null && variant.choices.isNotEmpty) {
        for (final (i, model) in variant.choices.indexed) {
          final presets = [for (final p in c.presets) if ((p.params['variant'] ?? 0).round() == i) p];
          out.add(InstrumentTemplate('instrument:${c.id}:$i', model, c.id, i, presets.map((p) => p.name).toList(),
              '$title, model $model${presets.isEmpty ? '' : ', preset "${presets.first.name}" unless one is named'}'));
        }
      } else {
        out.add(InstrumentTemplate('instrument:${c.id}', names?.plain ?? c.name, c.id, null,
            [for (final p in c.presets) p.name], '$title${c.presets.isEmpty ? '' : ', with ${c.presets.length} presets'}'));
      }
    }
    return out;
  }

  @override
  List<Map<String, Object?>> components({String? role, List<String>? ids}) {
    bool wanted(String id, String r) => (ids == null || ids.contains(id)) && (role == null || role == r);
    return [
      for (final c in host.components)
        if (wanted(c.id, c.role))
          {
            'id': c.id,
            'name': DeviceNames.title(c.id, c.name),
            'role': c.role,
            'source': c.builtin ? 'built-in' : 'third-party',
            'description': ?(fieldGuides[c.id]?.what ?? DeviceNames.of(c.id)?.plain),
            if (c.variants.isNotEmpty || c.parameters.any((p) => p.id == 'variant' && p.choices.isNotEmpty))
              'models': c.parameters.firstWhere((p) => p.id == 'variant').choices,
            if (c.presets.isNotEmpty) 'presets': [for (final p in c.presets.take(ids == null ? 12 : 200)) p.name],
            if (c.presets.length > 12 && ids == null) 'presetCount': c.presets.length,
            'parameterCount': c.parameters.length,
          },
      for (final c in host.project.cppComponents)
        if (wanted(c.componentId, 'project C++ component'))
          {'id': c.componentId, 'name': c.name, 'role': 'project C++ component', 'source': 'project C++'},
    ];
  }

  @override
  Map<String, Object?>? componentParams(String component,
      {String? prefix, String? group, List<String>? ids, String? search}) {
    final c = host.components.where((c) => c.id == component).firstOrNull;
    if (c == null) return null;
    final q = search?.toLowerCase();
    final filtered = prefix != null || group != null || ids != null || q != null;
    bool keep(ComponentParameterInfo p) =>
        (prefix == null || p.id.startsWith(prefix)) &&
        (group == null || p.group == group || p.group.startsWith('$group/') || p.group.endsWith('/$group')) &&
        (ids == null || ids.contains(p.id)) &&
        (q == null || '${p.id} ${p.name} ${p.group}'.toLowerCase().contains(q));
    // Repeated sets (Rook's 64 pads of 217 parameters each) are given once as a template unless a filter asks.
    final families = filtered ? const <SlotFamily>[] : slotFamilies(c);
    final inFamily = {for (final f in families) ...f.ids};
    final gates = inertWhen(c);
    final list = [for (final p in c.parameters) if (!inFamily.contains(p.id) && keep(p)) parameterJson(p, gates)];
    return {
      'component': c.id,
      'name': DeviceNames.title(c.id, c.name),
      'parameterCount': c.parameters.length,
      'note': ?componentNotes[c.id],
      'parameters': list,
      if (filtered) 'matched': list.length,
      if (families.isNotEmpty)
        'repeated': [
          for (final f in families)
            {
              'slots': f.slotsText,
              'count': f.slots.length,
              'per_slot': f.suffixes.length,
              'ids': '<slot>_<name>: ${f.slots.first}_${f.suffixes.first} ... ${f.slots.last}_${f.suffixes.last}',
              'names_by_group': f.byGroup,
              'detail': 'prefix "${f.slots.first}_" gives one slot\'s parameters with ranges and labels (group '
                  '"${f.slots.first}/${f.byGroup.keys.firstOrNull ?? ''}" one group of it); every slot has the same set',
            },
        ],
    };
  }

  @override
  Future<Map<String, Object?>> duplicateProject({String? name, required bool open}) async {
    final c = await host.duplicateProject(name: name, open: open);
    return {'id': c.id, 'name': c.name, 'opened': open};
  }

  @override
  List<String> warningsFor(Set<String> nodes) {
    final t = readTree();
    if (t == null) return const [];
    final p = host.project;
    final layers = <String>{};
    for (final id in nodes) {
      final n = t.node(id);
      final track = n?.kind == 'send' ? t.node(n!.parent) : n;
      if (track?.kind == 'track' && track!.fields['id'] is String) layers.add(track.fields['id'] as String);
    }
    if (layers.isEmpty) return const [];
    final plan = RoutingPlan.of(p);
    String nameOf(String id) => p.layers.where((l) => l.id == id).firstOrNull?.name ?? id;
    return [
      for (final l in p.layers)
        if (layers.contains(l.id))
          for (final s in l.sends)
            if (!s.mute && s.to == plan.outputOf(l))
              '${l.name} sends to ${nameOf(s.to)}, which it already outputs to: it is heard there twice (remove the '
                  'send, or set its output elsewhere)',
    ];
  }

  @override
  String get viewKey {
    final v = host.view;
    // While playing, the playhead moves every moment: only that it plays counts.
    return [v.playing ? 'playing' : v.playheadStep, v.selectedTrack, (v.selectedClips.toList()..sort()).join(','),
      v.timeSelection, v.selectedNotes?.pattern, v.selectedNotes?.notes.join(',')].join('|');
  }

  /// How many values a device may hold at their defaults and still have them listed by a read ([deviceParams]).
  static const heldDefaultsShown = 32;

  @override
  Map<String, Object?>? deviceParams(String device, {String? prefix, bool all = false}) {
    final use = _devices(host.project).where((d) => d.uid == device).firstOrNull;
    if (use == null) return null;
    final base = host.components.where((c) => c.id == use.id).firstOrNull;
    final preset = use.preset == null ? null : base?.presets.where((p) => p.name == use.preset).firstOrNull;
    // The variant the device plays: a merged device's knobs and ranges are its variant's.
    final info = base?.forValues({...?preset?.params, ...use.params});
    final values = <Map<String, Object?>>[];
    var unchanged = 0;
    final listed = info?.parameters ?? const <ComponentParameterInfo>[];
    // Only what moved from the defaults, unless every value is asked for (a kit holds thousands). A value the project
    // holds at the default is shown too (set over a preset, or by a batch: tester, 2026-12-09, a read after four
    // values showed one), unless the device holds more of those than [heldDefaultsShown] (a preset load writes every
    // value): those are then counted with the inherited defaults.
    final many = !all;
    final shown = [for (final p in listed) if (prefix == null || p.id.startsWith(prefix)) p];
    final heldDefaults = shown.where((p) => use.params[p.id] == p.defaultValue).length;
    final showHeld = heldDefaults <= heldDefaultsShown;
    for (final p in shown) {
      final own = use.params[p.id], fromPreset = preset?.params[p.id];
      final v = own ?? fromPreset ?? p.defaultValue;
      final from = own != null ? 'set' : fromPreset != null ? 'preset' : 'default';
      if (many && v == p.defaultValue && (own == null || !showHeld)) {
        unchanged++;
        continue;
      }
      values.add({
        'id': p.id,
        'value': v,
        if (p.choices.isNotEmpty) 'label': p.choices[(v - p.min).round().clamp(0, p.choices.length - 1)],
        if (p.unit.isNotEmpty) 'unit': p.unit,
        'from': from,
      });
    }
    // Values the project holds for parameters the component doesn't list (an unknown or C++ component).
    for (final e in use.params.entries) {
      if (listed.any((p) => p.id == e.key) || (prefix != null && !e.key.startsWith(prefix))) continue;
      values.add({'id': e.key, 'value': e.value, 'from': 'set'});
    }
    return {
      'device': device,
      'component': use.id,
      'name': DeviceNames.title(use.id, info?.name ?? use.id),
      if (use.preset != null) 'preset': use.preset,
      'bypass': use.bypass,
      'values': values,
      if (many && unchanged > 0) 'left_out': '$unchanged parameters at their defaults (all: true lists them too)',
      'how': 'each value is the project\'s own (from: set), else the preset\'s (from: preset), else the default: what '
          'the engine plays',
    };
  }

  static String _num(double v) => v == v.roundToDouble() ? v.toInt().toString() : '$v';

  /// One parameter as `caw_list_components` gives it. A long choice list (a pad's 131 note values) is cut to its
  /// first and last labels with the count.
  static Map<String, Object?> parameterJson(ComponentParameterInfo p, Map<String, String> gates) => {
        'id': p.id, 'name': p.name,
        if (p.group.isNotEmpty) 'group': p.group,
        'min': p.min, 'max': p.max, 'default': p.defaultValue,
        if (p.step > 0) 'step': p.step,
        'scale': p.exponential ? 'exp' : 'linear',
        if (p.unit.isNotEmpty) 'unit': p.unit,
        if (p.choices.isNotEmpty && p.choices.length <= 32)
          'values': {for (final (i, l) in p.choices.indexed) _num(p.min + i): l},
        if (p.choices.length > 32) ...{
          'values': {
            for (final (i, l) in p.choices.indexed)
              if (i < 8 || i >= p.choices.length - 2) _num(p.min + i): l,
          },
          'values_cut': '${p.choices.length} values: value min + i is label i; the middle ones follow the same pattern',
        },
        'inert_when': ?gates[p.id],
      };

  /// What a component's parameters alone don't say, by component id, from the app's own code (cited per entry).
  static const componentNotes = {
    // lib/model/drums.dart: padId, padNote, drumPadCount; the descriptor's mode, base_note and <pad>_note choices.
    'org.caw.drums': 'Rook has 64 pads, A1-A16, B1-B16, C1-C16 and D1-D16, whose parameters are slots a1...d16 '
        '(A1 is a1). In Kit mode (mode 0) a pad whose <pad>_note is Auto (0) plays on MIDI note base_note + n - 1 for '
        'the n-th pad (base_note 36: A1 is C2, A2 C#2, A3 D2...); 1 is Off, 2 any note no other pad takes, 3 + k '
        'note k. Single mode (1) plays A1 pitched by the note. <pad>_type names the drum (Kick, Snare, Closed hat...); '
        'its sound is the layers switched on (<pad>_body_on, _sub_on, _click_on, _noise_on, _metal_on, _res_on, '
        '_fm_on, _phys_on, _tex_on, _smp_on) through drive, filter, eq and dynamics. pc1-pc16 are the Acoustic kit '
        'kind\'s pieces (kit_kind 3).',
    // engine/src/eq_bands.h: kEqTypes and eqTypeHasGain.
    'org.caw.eq': 'Eight bands, b1...b8, each on/off (<band>_on), a type, frequency, gain, Q and channel. Types: 0 Bell, '
        '1 Low shelf, 2 High shelf, 3/4/5/12 Low cut 12/24/48/96 dB per octave (a high-pass), 6/7/8/13 High cut (a '
        'low-pass), 9 Notch, 10 Band-pass, 11 Tilt. A band\'s gain acts only for Bell, the shelves and Tilt.',
  };

  /// Parameters a switch leaves inert, with when: a choice parameter whose first value is "Off" turns off the others
  /// of its group (Rook's kit_drive_type over kit_drive and kit_drive_mix) when its id ends in _type, _mode or _on or
  /// names the group (Flock's filter); an "_on" switch with no group turns off the parameters sharing its id prefix
  /// (the EQ's b1_on over b1_freq...). [Assumption] read from the descriptor's groups and ids: the descriptor states no
  /// dependencies, so a device can differ.
  static Map<String, String> inertWhen(NativeComponentInfo c) {
    final out = <String, String>{};
    for (final g in c.parameters) {
      if (g.choices.length < 2 || !const {'off', 'none'}.contains(g.choices.first.toLowerCase())) continue;
      final groupTail = g.group.split('/').last;
      final gateLike = RegExp(r'_(type|mode|on)$').hasMatch(g.id) || (g.group.isNotEmpty && g.id == groupTail);
      if (!gateLike) continue;
      final when = '${g.id} is ${g.min == g.min.roundToDouble() ? g.min.toInt() : g.min} (${g.choices.first})';
      final prefix = g.id.endsWith('_on') ? g.id.substring(0, g.id.length - 2) : null;
      for (final p in c.parameters) {
        if (p.id == g.id) continue;
        final sameGroup = g.group.isNotEmpty && p.group == g.group;
        final samePrefix = g.group.isEmpty && prefix != null && p.id.startsWith(prefix);
        if (sameGroup || samePrefix) out[p.id] = when;
      }
    }
    return out;
  }

  @override
  List<Op> opsFor(AgentAction action, CollabTree current) {
    final copy = ProjectDoc.fromJson(jsonDecode(jsonEncode(host.project.toJson())) as Map<String, dynamic>);
    // A batch's steps are made in order on the same copy, then diffed once: one edit.
    if (action is BatchAction) {
      runBatchSteps(action, (step) => _apply(copy, current, step));
    } else {
      _apply(copy, current, action);
    }
        final next = ProjectTree.toTree(copy, author: AgentIdentity.local.id);
    return treeDiff(current, next, author: AgentIdentity.local.id);
  }

  /// [action] made on [copy] (the project the AI's edit is made on), [current] the open project's tree.
  void _apply(ProjectDoc copy, CollabTree current, AgentAction action) {
    final before = {for (final l in copy.layers) l.id};
    switch (action) {
      case AddTrackAction(:final templateId, :final name, :final preset) when templateId?.startsWith('instrument:') ?? false:
        final t = instrumentTemplates().where((t) => t.id == templateId).firstOrNull;
        if (t == null) throw ArgumentError('No track template $templateId (caw_list_templates)');
        final info = host.components.firstWhere((c) => c.id == t.component);
        final presetName = preset ?? (t.variant != null && t.presets.isNotEmpty ? t.presets.first : null);
        final p = presetName == null ? null : info.presets.where((p) => p.name == presetName).firstOrNull;
        if (presetName != null && (p == null || !t.presets.contains(presetName))) {
          throw ArgumentError('$templateId has no preset "$presetName": ${t.presets.take(30).join(', ')}');
        }
        copy.layers.add(LayerDoc(id: newId('l'), name: name ?? t.name, color: copy.layers.length % LayerDoc.trackColors,
            instrument: ComponentUseDoc(t.component, {...?p?.params, if (t.variant != null) 'variant': t.variant!.toDouble()},
                false, null, 1, p?.name)));
      case AddTrackAction(:final templateId, :final name) when templateId?.startsWith('preset:') ?? false:
        final p = host.userPresets
            .where((p) => p.kind == UserPresetKind.track && 'preset:${p.id}' == templateId).firstOrNull;
        if (p == null) throw ArgumentError('No track preset $templateId (caw_list_presets)');
        // As the preset browser loads one onto a new track (UserPresets.applyTrackPreset): its instrument and effects.
        copy.layers.add(LayerDoc(id: newId('l'), name: name ?? p.name, color: copy.layers.length % LayerDoc.trackColors,
            instrument: p.instrument?.toUse())
          ..components.addAll([for (final e in p.effects) e.toUse()]));
      case AddTrackAction(:final templateId) when action.folder && templateId != null:
        throw ArgumentError('folder: true makes an empty folder: leave template out');
      case AddTrackAction(:final preset) when preset != null:
        throw ArgumentError('preset goes with an instrument template (instrument:...)');
      case AddTrackAction(:final templateId, :final name):
        if (templateId != null) {
          final t = host.trackTemplates.where((t) => t.id == templateId).firstOrNull;
          if (t == null) throw ArgumentError('No track template $templateId (caw_list_templates)');
          final prepared = prepareTrackTemplate(t);
          if (prepared == null) throw ArgumentError('Track template $templateId has no tracks');
          prepared.apply(copy);
          if (name != null) prepared.layers.first.name = name;
        } else {
          // A folder as Arrange's "Add folder" makes one (AppState.addFolder): a group whose bus mixes its tracks.
          copy.layers.add(LayerDoc(id: newId('l'), name: name ?? (action.folder ? 'Group' : 'Track ${copy.layers.length + 1}'),
              color: copy.layers.length % LayerDoc.trackColors, isFolder: action.folder, busEnabled: true));
        }
      case WritePatternAction(:final id, :final name, :final source):
        // The project keeps only modules whose source is pattern code: anything else would delete the pattern.
        if (!isPatternSource(source)) {
          throw ArgumentError('source must be pattern code, starting with its header (---, kind: pattern, length, '
              '---): keep the header the pattern has now (caw_read_code)');
        }
        // The name argument wins, then the header's name: line; the header is rewritten to match.
        final parsed = PatternDoc.parse(source).doc;
        final header = parsed?.name.trim() ?? '';
        final wanted = name ?? (header.isEmpty ? null : header);
        if (id == null) {
          final given = wanted == null ? numberedPatternName(copy, '') : uniquePatternName(copy, wanted);
          final text = parsed == null || given == header ? source : parsed.setName(given).serialize();
          copy.modules.add(ModuleDoc(id: newId('m'), name: given, source: text));
        } else {
          final m = copy.modules.where((m) => m.id == _projectIdOf(current, id, 'pattern')).firstOrNull;
          if (m == null) throw ArgumentError('No pattern $id');
          final text = parsed != null && wanted != null && wanted != header ? parsed.setName(wanted).serialize() : source;
          m
            ..source = text
            ..runSource = text;
          if (wanted != null) m.name = wanted;
        }
      case SetParameterAction(:final device, :final param, :final value):
        final use = _devices(copy).where((d) => d.uid == device).firstOrNull;
        if (use == null) throw ArgumentError('No device $device');
        final base = host.components.where((c) => c.id == use.id).firstOrNull;
        final named = use.preset == null ? null : base?.presets.where((p) => p.name == use.preset).firstOrNull;
        final info = base?.forValues({...?named?.params, ...use.params, if (param == 'variant') param: value});
        if (info != null) {
          final p = info.parameters.where((p) => p.id == param).firstOrNull;
          if (p == null) throw ArgumentError('${use.id} has no parameter $param (caw_list_components)');
          if (value < p.min || value > p.max) throw ArgumentError('$param must be from ${p.min} to ${p.max}');
        }
        use.params[param] = value;
      case SetTrackAction(:final track, :final name, :final volume, :final pan, :final mute, :final solo, :final color):
        final l = copy.layers.where((l) => l.id == _projectIdOf(current, track, 'track')).firstOrNull;
        if (l == null) throw ArgumentError('No track $track');
        if (name != null) l.name = name;
        if (volume != null) l.volume = volume; // on an automated track the fader trims the lane
        if (pan != null) l.pan = pan;
        if (mute != null) l.mute = mute;
        if (solo != null) l.solo = solo;
        if (color != null) {
          l
            ..color = color
            ..ownColor = true;
        }
        if (action.swing case final s?) l.swing = swingSetting(s);
        if (action.parent case final parent?) _moveTrack(copy, current, l, parent);
        applyRouting(copy, current, l, action);
        applyTrackPlace(copy, l, action);
      case AddDeviceAction(:final track, :final component, :final instrument, :final replace, :final preset):
        final known = host.components.any((c) => c.id == component) ||
            copy.cppComponents.any((c) => c.componentId == component);
        if (!known) throw ArgumentError('No component $component (caw_list_components)');
        final use = ComponentUseDoc(component);
        if (preset != null) _loadPreset(use, preset);
        if (track == null) {
          if (instrument) throw ArgumentError('The master has no instrument');
          copy.masterComponents.add(use);
        } else {
          final l = copy.layers.where((l) => l.id == _projectIdOf(current, track, 'track')).firstOrNull;
          if (l == null) throw ArgumentError('No track $track');
          if (l.isFolder) throw ArgumentError('Track $track is a folder: it plays no instrument');
          if (instrument) {
            final old = l.instrument;
            if (old != null && !replace) {
              throw ArgumentError('Track $track has an instrument: pass replace: true to swap it');
            }
            if (old != null) {
              // The same device node, its fields rewritten (a delete and an insert in one list would clash). Swapping
              // out a third-party or C++ component asks the user: AddDeviceAction.atLeast.
              use.uid = old.uid;
              copy.automation.removeWhere((a) => a.targetType == 'instrument' && a.layerId == l.id);
            }
            l.instrument = use;
          } else {
            l.components.add(use);
          }
        }
        if (action.key != null) _setKey(copy, current, use, action.key);
      case AddAudioAction(:final audio):
        final asset = AudioAssetDoc.fromJson(audio.asset);
        if (asset == null) throw ArgumentError('The rendered file has no usable asset');
        copy.assets.add(asset);
        if (audio.layer != null) {
          final l = copy.layers.where((l) => l.id == audio.layer).firstOrNull;
          if (l == null || l.isFolder) throw ArgumentError('The track to place the render on is gone');
          l.audioClips.add(AudioClipDoc(id: audio.clipId ?? newId('ac'), assetId: asset.id, startSteps: audio.atStep ?? 0,
              lengthSeconds: asset.seconds, name: audio.name));
        }
      case BounceAction():
        applyBounce(copy, action);
      case SetDeviceAction(:final device, :final preset, :final bypass, :final key, :final clearKey):
        final use = _devices(copy).where((d) => d.uid == device).firstOrNull;
        if (use == null) throw ArgumentError('No device $device (caw_context lists them)');
        if (preset != null) _loadPreset(use, preset);
        if (bypass != null) use.bypass = bypass;
        if (key != null || clearKey) _setKey(copy, current, use, key);
        if (action.index != null || action.toTrack != null) applyDeviceMove(copy, current, action);
      case PlaceAction():
        applyPlace(copy, current, action, host.view);
      case EditNotesAction():
        applyEditNotes(copy, current, action, host.view);
      case SetClipAction() when current.node(action.clip)?.kind == 'audio_clip' && (action.audioOnly || action.splitAt != null):
        applyAudioClipNative(copy, current, action, host.view);
        if (action.splitAt == null && _hasClipChanges(action)) applySetClip(copy, current, action, host.view);
      case SetClipAction(:final take, :final splitAt, :final join) when take != null || splitAt != null || join.isNotEmpty:
        applyClipNative(copy, current, action, host.view);
        if (splitAt == null && join.isEmpty && _hasClipChanges(action)) applySetClip(copy, current, action, host.view);
      case SetClipAction():
        applySetClip(copy, current, action, host.view);
      case SetSongAction():
        applySetSong(copy, action, host.view);
      case SetSwingAction():
        applySetSwing(copy, current, action);
      case DeleteAction():
        applyDelete(copy, current, action);
      case DuplicatePatternAction():
        applyDuplicatePattern(copy, current, action);
      case LevelAction():
        applyLevel(copy, current, action);
      case MasterChainAction(:final devices):
        for (final d in devices) {
          if (!host.components.any((c) => c.id == d.component)) throw ArgumentError('No component ${d.component} here');
        }
        applyMasterChain(copy, action);
      case SetTempoAction():
        applySetTempo(copy, action, host.view);
      case ArrangeAction():
        applyArrange(copy, action);
      case ModulateAction():
        applyModulate(copy, current, action, host.components);
      case BatchAction():
        throw ArgumentError('a batch holds no batch');
      case SetAutomationAction():
        applySetAutomation(copy, current, action, host.view, (component, param) {
          final p = host.components.where((c) => c.id == component).firstOrNull?.parameters
              .where((p) => p.id == param).firstOrNull;
          return p == null ? null : (min: p.min, max: p.max, defaultValue: p.defaultValue);
        });
    }
    if (action case AddTrackAction(:final parent?)) {
      for (final l in [for (final l in copy.layers) if (!before.contains(l.id) && l.parentId == null) l]) {
        _moveTrack(copy, current, l, parent);
      }
    }
  }

  /// Whether [a] changes more of its clip than the take.
  static bool _hasClipChanges(SetClipAction a) => a.start != null || a.track != null || a.lengthBeats != null ||
      a.loop != null || a.loopBeats != null || a.offsetBeats != null || a.fadeIn != null || a.fadeOut != null ||
      a.fadeInCurve != null || a.fadeOutCurve != null || a.gainDb != null || a.mute != null || a.lock != null ||
      a.name != null;

  /// Moves [l] (with what is inside it) into folder track [parent] (node id), at the end of its tracks, or out of
  /// any folder for "root" (to the end of the song), through the project's own move (ProjectMove: no folder goes
  /// into itself).
  void _moveTrack(ProjectDoc copy, CollabTree current, LayerDoc l, String parent) {
    bool inside(LayerDoc x, String folderId) {
      var p = x.parentId;
      for (var d = 0; p != null && d < copy.layers.length; d++) {
        if (p == folderId) return true;
        p = copy.layers.where((y) => y.id == p).firstOrNull?.parentId;
      }
      return false;
    }
    String target = kProjectNode;
    var at = copy.layers.length;
    if (parent != 'root') {
      final id = _projectIdOf(current, parent, 'track');
      final folder = id == null ? null : copy.layers.where((x) => x.id == id).firstOrNull;
      if (folder == null || !folder.isFolder) throw ArgumentError('$parent is not a folder track');
      target = folder.id;
      at = copy.layers.indexOf(folder) + 1;
      while (at < copy.layers.length && inside(copy.layers[at], folder.id)) {
        at++;
      }
      // The index counts the tracks left once the moved block is out.
      final block = [for (final x in copy.layers) if (identical(x, l) || inside(x, l.id)) x];
      at -= copy.layers.take(at).where(block.contains).length;
    } else {
      final block = [for (final x in copy.layers) if (identical(x, l) || inside(x, l.id)) x];
      at -= block.length;
    }
    if (copy.applyOp(ProjectMove(l.id, target, OpList.layers, at)) == null) {
      throw ArgumentError('${l.name} can\'t go there (a folder can\'t go inside itself)');
    }
  }

  /// Keys effect [use] from [key]'s track (null: no key), as the app's key picker does (RoutingEdit.setComponentKey:
  /// the loop check, and the parameters a compressor, gate, ducker or ring mod changes with it).
  void _setKey(ProjectDoc copy, CollabTree current, ComponentUseDoc use, AgentKey? key) {
    final layer = copy.layers.where((l) => l.components.contains(use)).firstOrNull;
    if (layer == null) throw ArgumentError('Only an effect on a track takes a sidechain key');
    String? source;
    if (key != null) {
      // A track's node id, or its project id as a device's stored key names it ({"layer", "tap"}).
      source = _projectIdOf(current, key.track, 'track') ??
          copy.layers.where((l) => l.id == key.track).firstOrNull?.id;
      if (source == null) throw ArgumentError('No track ${key.track}');
      if (!RoutingPlan.of(copy).canKey(layer, source)) {
        throw ArgumentError('${layer.name} can\'t be keyed from that track: it is the same track, plays nothing, or '
            'the key would make a loop');
      }
    }
    use.params.addAll(componentKeyParams(use, source != null));
    use.key = source == null ? null : ComponentKeyDoc(source, pre: key!.pre);
  }

  /// The project's own id of node [node] of [kind] (a track's or pattern's `id` field).
  static String? _projectIdOf(CollabTree t, String node, String kind) {
    final n = t.node(node);
    if (n == null || n.kind != kind || !t.isVisible(node)) return null;
    final id = n.fields['id'];
    return id is String ? id : null;
  }

  static Iterable<ComponentUseDoc> _devices(ProjectDoc p) sync* {
    yield* p.masterComponents;
    for (final l in p.layers) {
      if (l.instrument != null) yield l.instrument!;
      yield* l.components;
      yield* l.noteComponents;
    }
  }
}

/// A track template made from a built-in instrument (and a merged instrument's model, [variant]).
class InstrumentTemplate {
  const InstrumentTemplate(this.id, this.name, this.component, this.variant, this.presets, this.summary);
  final String id, name, component, summary;
  final int? variant;
  final List<String> presets;

  Map<String, Object?> toJson() => {'id': id, 'name': name, 'summary': summary, 'instrument': component,
    if (presets.isNotEmpty) 'presets': presets.take(40).toList()};
}

/// [AgentProjectHost] over the running app.
class AppStateAgentHost implements AgentProjectHost, AgentRenderHost, AgentStudioHost {
  AppStateAgentHost(this.state);
  final AppState state;

  @override
  void cueTransport(double step, {required bool play}) {
    state.seekTo(step);
    if (play && !state.meters.playing) state.togglePlay();
  }

  @override
  Future<List<ProjectMeta>> savedProjects() async {
    final library = state.storage?.library;
    return library == null ? const [] : await library.refresh();
  }

  @override
  Future<ProjectDoc?> readSavedProject(String id) async {
    final library = state.storage?.library;
    // Only an id the library lists: never a path the AI makes up.
    if (library == null || !(await library.refresh()).any((m) => m.id == id)) return null;
    return readProjectFileForAgent('${library.root.path}${Platform.pathSeparator}$id.json');
  }

  @override
  ProjectDoc get project => state.project;

  @override
  int? get projectGen => state.docGen;

  @override
  String? get editBlocked {
    if (state.starting) return 'C.A.W is still starting';
    if (state.sessionSongWaits) return 'The user is recording or previewing: try again in a moment';
    return null;
  }

  @override
  bool get liveSession => state.agentSessionSink?.takesAgentEdits ?? false;

  /// In a live session the edit goes up as the agent member's ops through this device's link (the song bridge);
  /// outside one it applies as another author's change.
  @override
  void applyAgentProject(ProjectDoc next, Iterable<ProjectOp> touched, AgentIdentity agent) {
    final sink = state.agentSessionSink;
    if (sink != null && sink.takesAgentEdits) {
      sink.pushAgentEdit(next, agent);
    } else {
      state.applySessionSong(next, touched, coalesce: true);
    }
  }

  @override
  NativeComponentTrust? trustFor(String componentId, String fingerprint) =>
      state.nativeComponents?.trust.decide(componentId, fingerprint);

  @override
  Map<String, Object?> status() => {
        'project': state.project.name,
        'bpm': state.project.bpm,
        'tracks': state.project.layers.length,
        'patterns': state.project.modules.length,
      };

  @override
  List<TemplateDoc> get trackTemplates => state.trackTemplates;

  @override
  List<NativeComponentInfo> get components => state.nativeCatalog;

  @override
  List<UserPreset> get userPresets => state.userPresets.all;

  @override
  String engineJson(ProjectDoc p) => state.engineJsonOf(p);

  @override
  int get sampleRate => state.settings.sampleRate;

  @override
  Future<void> engineSettled() => state.settleEngine();

  @override
  Directory get audioDirectory => state.audioDirectory;

  @override
  Directory? get libraryRoot => state.samplePacksRoot;

  @override
  String? get renderBlocked => state.mayKeepProject ? null : sessionOnlyReason;

  @override
  void assetAdded(AudioAssetDoc asset) => state.hashAsset(asset).ignore();

  @override
  Future<({String id, String name})> duplicateProject({String? name, required bool open}) async {
    if (!state.mayKeepProject) throw const EditRefused(sessionOnlyReason);
    final copy = await state.duplicateProject(name: name, open: open);
    if (copy == null) throw const EditRefused('C.A.W could not copy the project');
    return (id: copy.id, name: copy.name);
  }

  @override
  AgentView get view => AgentView(
        playheadStep: state.playheadStep,
        playing: state.meters.playing,
        selectedTrack: state.selectedLayerId,
        selectedClips: {...state.selectedClipIds, ?state.selectedClipId},
        timeSelection: switch ((state.timeSelectionStart, state.timeSelectionEnd)) {
          (final int a, final int b) => (a, b),
          _ => null,
        },
      );
}
