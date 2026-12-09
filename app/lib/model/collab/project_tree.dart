// The project as caw_collab's shared tree and back: toTree and fromTree between a ProjectDoc and the project schema,
// one node per track, clip, audio clip, pattern, device, send and automation lane; view-only fields stay local.
//
// The session sheet's track assignment calls [ProjectTree.trackNodes]; the song bridge (song_bridge.dart) both ways.
// It works on the project file's JSON ([ProjectDoc.toJson]), so the tree holds
// exactly what a save writes and [ProjectTree.fromTree] reads it back through [ProjectDoc.fromJson], the file's own
// checked reader.
import 'dart:convert';

import 'package:caw_collab/caw_collab.dart';
import 'package:caw_services/sha256.dart';

import '../project.dart';
import '../project_view.dart';

/// Maps a [ProjectDoc] to a [CollabTree] of [projectSchema] and back.
///
/// Node ids are the project's stable ids: a device's, send's or lane's uid (lib/model/instance_ids.dart) as it is,
/// and a track's, clip's, audio clip's or pattern's id when it is a well-formed node id not already taken; any other
/// (a template's `tpl-host`, an old file's `l1`) gets an id derived from it by hash, the same on every device. Each
/// of those four keeps its own id as its `id` field, which is what [fromTree] reads.
abstract final class ProjectTree {
  /// The schema the tree is checked against.
  static Schema get schema => projectSchema;

  /// The schema's hash, which the session handshake compares so peers with different schemas refuse each other.
  static String get schemaHash => projectSchema.hash;

  /// Fields that belong to one person's view (its sidecar, [ProjectView]), never in the shared tree: [fromTree]
  /// takes them from its `local` project.
  static const viewProjectFields = ProjectView.projectFields;
  static const viewTrackFields = ProjectView.trackFields;
  static const viewLaneFields = ProjectView.laneFields;

  // Project file keys the tree holds as child lists, not fields.
  static const _projectLists = {'layers', 'modules', 'master_components', 'master_component_uids', 'automation'};
  static const _trackLists = {
    'clips', 'audio_clips', 'instrument', 'instrument_uid', 'components', 'component_uids', 'noteComponents',
    'note_component_uids', 'sends', 'send_uids', 'automation',
  };

  /// [doc] as a new tree, built by inserts checked against the schema and the limits. Its ids are settled first,
  /// as a save does ([ProjectDoc.toJson]). Throws [OpRejected] when a value is over the tree's limits.
  static CollabTree toTree(ProjectDoc doc, {String author = 'local'}) {
    final j = jsonDecode(jsonEncode(doc.toJson())) as Map<String, dynamic>;
    final tree = CollabTree(projectSchema);
    var seq = 0;

    // Instance uids are node ids as they are (settleIds makes them unique and well formed); the other ids avoid them.
    final used = <String>{};
    void claim(Object? uids) {
      for (final u in uids is List ? uids : const []) {
        if (u is String) used.add(u);
      }
    }

    claim(j['master_component_uids']);
    for (final lane in _maps(j['automation'])) {
      used.add(_uid(lane['uid']));
    }
    for (final t in _maps(j['layers'])) {
      claim(t['component_uids']);
      claim(t['note_component_uids']);
      claim(t['send_uids']);
      if (t['instrument_uid'] is String) used.add(t['instrument_uid'] as String);
      for (final lane in _maps(t['automation'])) {
        used.add(_uid(lane['uid']));
      }
      for (final c in _maps(t['clips'])) {
        for (final lane in _maps(c['automation'])) {
          used.add(_uid(lane['uid']));
        }
      }
    }

    String nodeFor(Object? id, String prefix) {
      final s = id is String ? id : '';
      if (s != rootId && NodeIds.isValid(s) && used.add(s)) return s;
      for (var n = 0;; n++) {
        final h = sha256Hex(utf8.encode('$prefix:$s:$n'));
        final derived = prefix + List.generate(8, (i) => (int.parse(h.substring(2 * i, 2 * i + 2), radix: 16) % 36).toRadixString(36)).join();
        if (used.add(derived)) return derived;
      }
    }

    final keys = <String, String>{};
    void insert(String parent, String list, String node, String kind, Map<String, Object?> fields) {
      final key = FractionalKeys.between(keys['$parent/$list'], null);
      keys['$parent/$list'] = key;
      tree.apply(InsertOp(parent: parent, list: list, node: node, key: key, kind: kind, fields: fields, author: author,
          clientSeq: ++seq, baseSeq: 0));
    }

    Map<String, Object?> fieldsOf(Map<String, dynamic> m, Set<String> skip) =>
        {for (final e in m.entries) if (!skip.contains(e.key)) e.key: e.value};

    void lanes(String parent, Object? raw) {
      for (final lane in _maps(raw)) {
        insert(parent, 'lanes', _uid(lane['uid']), 'lane', fieldsOf(lane, {'uid', ...viewLaneFields}));
      }
    }

    void devices(String parent, String list, Object? entries, Object? uids) {
      final e = entries is List ? entries : const [];
      final u = uids is List ? uids : const [];
      if (e.length != u.length) throw StateError('a chain whose ids do not match its devices');
      for (var i = 0; i < e.length; i++) {
        final entry = e[i];
        insert(parent, list, _uid(u[i]), 'device', entry is Map<String, dynamic> ? fieldsOf(entry, const {}) : {'id': entry});
      }
    }

    for (final e in j.entries) {
      // The local branch (project_branches.dart) is this device's own, never shared.
      if (_projectLists.contains(e.key) || viewProjectFields.contains(e.key) || e.key == 'branch') continue;
      tree.apply(SetOp(node: rootId, field: e.key, value: e.value, author: author, clientSeq: ++seq, baseSeq: 0));
    }
    for (final m in _maps(j['modules'])) {
      insert(rootId, 'patterns', nodeFor(m['id'], 'p'), 'pattern', fieldsOf(m, const {}));
    }
    devices(rootId, 'master_devices', j['master_components'], j['master_component_uids']);
    lanes(rootId, j['automation']);
    for (final t in _maps(j['layers'])) {
      final track = nodeFor(t['id'], 't');
      insert(rootId, 'tracks', track, 'track', fieldsOf(t, {..._trackLists, ...viewTrackFields}));
      for (final c in _maps(t['clips'])) {
        final clip = nodeFor(c['id'], 'c');
        insert(track, 'clips', clip, 'clip', fieldsOf(c, const {'automation'}));
        lanes(clip, c['automation']);
      }
      for (final c in _maps(t['audio_clips'])) {
        insert(track, 'audio_clips', nodeFor(c['id'], 'ac'), 'audio_clip', fieldsOf(c, const {}));
      }
      if (t['instrument'] != null) devices(track, 'instrument', [t['instrument']], [t['instrument_uid']]);
      devices(track, 'devices', t['components'], t['component_uids']);
      devices(track, 'note_devices', t['noteComponents'], t['note_component_uids']);
      final sends = (t['sends'] as List?) ?? const [];
      final sendUids = (t['send_uids'] as List?) ?? const [];
      if (sends.length != sendUids.length) throw StateError('sends whose ids do not match them');
      for (var i = 0; i < sends.length; i++) {
        insert(track, 'sends', _uid(sendUids[i]), 'send', fieldsOf(sends[i] as Map<String, dynamic>, const {}));
      }
      lanes(track, t['automation']);
    }
    return tree;
  }

  /// The project [tree] holds. The view-only fields come from [local] (the reader's own project: the track or lane
  /// with the same id or uid gives its own), and are left at their defaults where it has none. The project is read
  /// through [ProjectDoc.fromJson], so it is checked and bounded as a file is. [id]: the project's id on this device
  /// instead of the tree's. Throws [ArgumentError] for a tree of another schema.
  static ProjectDoc fromTree(CollabTree tree, {ProjectDoc? local, String? id}) {
    if (tree.schema.hash != projectSchema.hash) throw ArgumentError('the tree has another schema');
    // A node's fields, without the keys the tree's lists and the reader's own view decide: a peer that set them
    // (a view field, a track's `instrument` key) changes nothing.
    Map<String, Object?> fields(String id, [Set<String> skip = const {}]) =>
        {for (final e in tree.node(id)!.fields.entries) if (!skip.contains(e.key)) e.key: e.value};
    final localTracks = {for (final l in local?.layers ?? const <LayerDoc>[]) l.id: l};
    final localLaneHeights = <String, double>{
      for (final l in local?.layers ?? const <LayerDoc>[])
        for (final lane in l.automation)
          lane.uid: ?lane.height,
      for (final lane in local?.automation ?? const <ProjectAutomationLaneDoc>[]) lane.uid: ?lane.height,
    };

    List<Map<String, Object?>> lanes(String parent) => [
          for (final id in tree.children(parent, 'lanes'))
            {...fields(id, {'uid', ...viewLaneFields}), 'uid': id, 'height': ?localLaneHeights[id]},
        ];

    Object device(String id) {
      final f = fields(id);
      return f.length == 1 && f['id'] is String ? f['id']! : f;
    }

    final j = <String, Object?>{...fields(rootId, {..._projectLists, ...viewProjectFields, 'branch'})};
    if (id != null) j['id'] = id;
    if (local != null) {
      j['library_folders'] = local.libraryFolders;
      j['saved_library_searches'] = local.savedLibrarySearches;
      if (local.recentAutomation.isNotEmpty) j['recent_automation'] = local.recentAutomation;
      if (local.branch != null) j['branch'] = local.branch;
      if (local.midiMappings.isNotEmpty) j['midi_mappings'] = [for (final m in local.midiMappings) m.toJson()];
    }
    j['modules'] = [for (final id in tree.children(rootId, 'patterns')) fields(id)];
    final master = tree.children(rootId, 'master_devices');
    j['master_components'] = [for (final id in master) device(id)];
    j['master_component_uids'] = master;
    j['automation'] = lanes(rootId);
    j['layers'] = [
      for (final t in tree.children(rootId, 'tracks'))
        () {
          final track = fields(t, {..._trackLists, ...viewTrackFields});
          final instrument = tree.children(t, 'instrument');
          final fx = tree.children(t, 'devices'), noteFx = tree.children(t, 'note_devices');
          final sends = tree.children(t, 'sends');
          final view = switch (localTracks[track['id']]) {
            final l? => l.toJson(),
            null => const <String, dynamic>{},
          };
          return <String, Object?>{
            ...track,
            for (final k in viewTrackFields)
              if (view.containsKey(k)) k: view[k],
            'clips': [
              for (final c in tree.children(t, 'clips')) {...fields(c, const {'automation'}), 'automation': lanes(c)},
            ],
            'audio_clips': [for (final c in tree.children(t, 'audio_clips')) fields(c)],
            if (instrument.isNotEmpty) ...{'instrument': device(instrument.first), 'instrument_uid': instrument.first},
            'components': [for (final d in fx) device(d)],
            'component_uids': fx,
            'noteComponents': [for (final d in noteFx) device(d)],
            'note_component_uids': noteFx,
            'sends': [for (final s in sends) fields(s)],
            'send_uids': sends,
            'automation': lanes(t),
          };
        }(),
    ];
    // A plain JSON copy: the reader gets mutable maps and lists of the types a decoded file has.
    return ProjectDoc.fromJson(jsonDecode(jsonEncode(j)) as Map<String, dynamic>);
  }

  /// Each track's node id in [doc]'s tree by the track's id ([LayerDoc.id]), as [toTree] gives them: what a session
  /// names a track by (presence, locks, assignment).
  static Map<String, String> trackNodes(ProjectDoc doc) {
    final tree = toTree(doc);
    return {
      for (final n in tree.children(rootId, 'tracks'))
        if (tree.node(n)?.fields['id'] case final String id) id: n,
    };
  }

  static Iterable<Map<String, dynamic>> _maps(Object? raw) =>
      raw is List ? raw.whereType<Map<String, dynamic>>() : const [];

  static String _uid(Object? raw) {
    if (raw is String && NodeIds.isValid(raw) && raw != rootId) return raw;
    throw StateError('an instance id that is not a node id: $raw');
  }
}
