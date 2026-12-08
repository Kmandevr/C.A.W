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

import '../../engine/component_info.dart' show NativeComponentInfo;
import '../../engine/engine.dart' show NativeComponentTrust;
import '../app_state.dart';
import '../collab/project_ops.dart' show ProjectDelete, ProjectOp;
import '../collab/project_tree.dart';
import '../collab/tree_diff.dart';
import '../cpp_component.dart';
import '../files_catalog.dart';
import '../native_trust.dart';
import '../pattern_doc.dart' show PatternDoc;
import '../audio_clips.dart' show AudioAssetDoc;
import '../audio_edit.dart';
import '../sample_packs.dart';
import '../collab/rights.dart' show sessionOnlyReason;
import '../device_names.dart';
import '../field_guides.dart';
import 'ai_actions.dart';
import 'ai_edits.dart';
import 'ai_music.dart' as music;
import 'ai_render.dart';
import '../project.dart';
import '../user_presets.dart';
import '../templates.dart';

/// What the workspace needs from the app, so it can be tested without an engine.
abstract interface class AgentProjectHost {
  /// The open project.
  ProjectDoc get project;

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
}

/// The workspace over an [AgentProjectHost].
class AppAgentWorkspace implements AgentWorkspace {
  AppAgentWorkspace(this.host, {this.renderer = const UnavailableRenderer()});

  final AgentProjectHost host;

  @override
  final AgentRenderer renderer;

  static const _cppField = 'cpp_components';

  /// Parameters listed per component in `caw_list_components` (the drums have thousands).
  static const maxListedParams = 64;

  @override
  CollabTree? readTree() => ProjectTree.toTree(host.project, author: AgentIdentity.local.id);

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
    return {...agentContext(host.project, t, host.view), ...music.songPicture(host.project, t)};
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
      ProjectTree.fromTree(next, local: host.project, id: host.project.id);
      return null;
    } on Object catch (e) {
      final text = '$e';
      return text.length > 300 ? '${text.substring(0, 300)}…' : text;
    }
  }

  @override
  void commit(CollabTree next, Set<String> touched, String label, AgentIdentity agent) {
    final ProjectDoc doc;
    try {
      doc = ProjectTree.fromTree(next, local: host.project, id: host.project.id);
    } on Object catch (e) {
      throw StateError('The project reader refused the edit: $e');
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

  /// Device [use] set to [preset]'s values (the rest at their defaults) and saved state, as the preset browser loads
  /// one (lib/ui/devices/kit/presets.dart: DevicePresets.apply).
  void _loadPreset(ComponentUseDoc use, String preset) {
    final p = _devicePreset(use.id, preset);
    use.params
      ..clear()
      ..addAll(p.params);
    use.state = p.state;
    use.stateVersion = p.stateVersion;
    use.preset = p.name;
  }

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
  List<Map<String, Object?>> components({String? role, List<String>? ids, String? search, int offset = 0}) {
    bool wanted(String id, String r) => (ids == null || ids.contains(id)) && (role == null || role == r);
    final q = search?.toLowerCase();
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
            if (c.presets.isNotEmpty) 'presets': [for (final p in c.presets.take(ids == null ? 12 : 64)) p.name],
            if (c.presets.length > 12 && ids == null) 'presetCount': c.presets.length,
            'parameterCount': c.parameters.length,
            if (ids != null) ...parameterPage(c, search: q, offset: offset),
          },
      for (final c in host.project.cppComponents)
        if (wanted(c.componentId, 'project C++ component'))
          {'id': c.componentId, 'name': c.name, 'role': 'project C++ component', 'source': 'project C++'},
    ];
  }

  /// One page of [c]'s parameters for `caw_list_components` with ids: each with its range, unit, a choice
  /// parameter's value labels (`values`, value: label, from the descriptor's choices as the device pages show them),
  /// and what leaves it inert ([inertWhen]).
  static Map<String, Object?> parameterPage(NativeComponentInfo c, {String? search, int offset = 0}) {
    final matching = [
      for (final p in c.parameters)
        if (search == null || '${p.id} ${p.name} ${p.group}'.toLowerCase().contains(search)) p,
    ];
    final page = matching.skip(offset).take(maxListedParams).toList();
    final gates = inertWhen(c);
    String num(double v) => v == v.roundToDouble() ? v.toInt().toString() : '$v';
    return {
      'parameters': [
        for (final p in page)
          {
            'id': p.id, 'name': p.name, 'min': p.min, 'max': p.max, 'default': p.defaultValue,
            if (p.unit.isNotEmpty) 'unit': p.unit,
            if (p.choices.isNotEmpty) 'values': {for (final (i, l) in p.choices.indexed) num(p.min + i): l},
            'inert_when': ?gates[p.id],
          },
      ],
      if (search != null || offset > 0 || matching.length > page.length)
        'page': {'from': offset, 'shown': page.length, 'of': matching.length,
          if (offset + page.length < matching.length) 'next_offset': offset + page.length,
          'hint': 'search narrows by id, name or group ("kit_drive", "b3_")'},
    };
  }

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
          copy.layers.add(LayerDoc(id: newId('l'), name: name ?? 'Track ${copy.layers.length + 1}',
              color: copy.layers.length % LayerDoc.trackColors));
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
        final info = host.components.where((c) => c.id == use.id).firstOrNull;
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
        if (volume != null) l.volume = volume;
        if (pan != null) l.pan = pan;
        if (mute != null) l.mute = mute;
        if (solo != null) l.solo = solo;
        if (color != null) {
          l
            ..color = color
            ..ownColor = true;
        }
        applyRouting(copy, current, l, action);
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
      case SetDeviceAction(:final device, :final preset, :final bypass):
        final use = _devices(copy).where((d) => d.uid == device).firstOrNull;
        if (use == null) throw ArgumentError('No device $device (caw_context lists them)');
        if (preset != null) _loadPreset(use, preset);
        if (bypass != null) use.bypass = bypass;
      case PlaceAction():
        applyPlace(copy, current, action, host.view);
      case EditNotesAction():
        applyEditNotes(copy, current, action, host.view);
      case SetClipAction():
        applySetClip(copy, current, action, host.view);
      case SetTempoAction():
        applySetTempo(copy, action, host.view);
      case SetAutomationAction():
        applySetAutomation(copy, current, action, host.view, (component, param) {
          final p = host.components.where((c) => c.id == component).firstOrNull?.parameters
              .where((p) => p.id == param).firstOrNull;
          return p == null ? null : (min: p.min, max: p.max, defaultValue: p.defaultValue);
        });
    }
    final next = ProjectTree.toTree(copy, author: AgentIdentity.local.id);
    return treeDiff(current, next, author: AgentIdentity.local.id);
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
class AppStateAgentHost implements AgentProjectHost, AgentRenderHost {
  AppStateAgentHost(this.state);
  final AppState state;

  @override
  ProjectDoc get project => state.project;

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
      state.applySessionSong(next, touched);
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
  Directory get audioDirectory => state.audioDirectory;

  @override
  Directory? get libraryRoot => state.samplePacksRoot;

  @override
  String? get renderBlocked => state.mayKeepProject ? null : sessionOnlyReason;

  @override
  void assetAdded(AudioAssetDoc asset) => state.hashAsset(asset).ignore();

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
