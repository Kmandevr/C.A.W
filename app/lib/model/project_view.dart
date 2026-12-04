// One person's view of a project (track heights, collapse, library folders, MIDI mappings) in its `<id>.view.json` sidecar.
import 'dart:convert';

/// The view-only fields of the project file and the sidecar that holds them.
///
/// [ProjectDoc.toJson] still writes the whole project (undo snapshots, restore points, export and the live tree's
/// reader all see it whole); [split] divides that JSON when it is saved and [merge] puts the two back together when
/// it is read. The live-collaboration tree (lib/model/collab/project_tree.dart) leaves the same fields out.
abstract final class ProjectView {
  /// Project-level view fields.
  static const projectFields = {'library_folders', 'saved_library_searches', 'recent_automation', 'midi_mappings'};

  /// A track's view fields.
  static const trackFields = {'collapsed', 'space_below', 'show_lanes', 'show_takes', 'take_height', 'collapse', 'height'};

  /// An automation lane's view fields (the project's lanes and tracks' lanes; clip lanes have none).
  static const laneFields = {'height'};

  /// The sidecar's format marker and version; a sidecar of another version is ignored.
  static const format = 'caw_project_view';
  static const version = 1;

  /// A sidecar over this many bytes is not read (the project loads with the view its own file has, or defaults).
  static const maxBytes = 4 << 20;
  static const maxTracks = 16384;
  static const maxLanes = 262144;

  /// The sidecar's file name for project [id], beside `<id>.json`.
  static String fileName(String id) => '$id.view.json';

  /// [project] (a project file's JSON, [ProjectDoc.toJson]) split into the shared file's JSON and the sidecar's.
  /// [project] is left as it is. The sidecar lists every track (in order, by id) so a track it names takes its view
  /// from it alone; lanes are listed by uid only when they have a height.
  static (Map<String, dynamic>, Map<String, dynamic>) split(Map<String, dynamic> project) {
    final shared = <String, dynamic>{
      for (final e in project.entries)
        if (!projectFields.contains(e.key)) e.key: e.value,
    };
    final lanes = <Map<String, dynamic>>[];
    List<Object?> laneList(Object? raw) => [
          for (final lane in raw is List ? raw : const [])
            if (lane is Map<String, dynamic>)
              () {
                final out = {for (final e in lane.entries) if (!laneFields.contains(e.key)) e.key: e.value};
                if (lane['uid'] is String && lane['height'] != null) lanes.add({'uid': lane['uid'], 'height': lane['height']});
                return out;
              }()
            else
              lane,
        ];
    final tracks = <Map<String, dynamic>>[];
    if (project.containsKey('automation')) shared['automation'] = laneList(project['automation']);
    if (project['layers'] is List) {
      shared['layers'] = [
        for (final t in project['layers'] as List)
          if (t is Map<String, dynamic>)
            () {
              tracks.add({'id': t['id'], for (final k in trackFields) if (t.containsKey(k)) k: t[k]});
              return <String, dynamic>{
                for (final e in t.entries)
                  if (!trackFields.contains(e.key)) e.key: e.key == 'automation' ? laneList(e.value) : e.value,
              };
            }()
          else
            t,
      ];
    }
    final view = <String, dynamic>{
      format: version,
      'project': project['id'],
      'fields': {for (final k in projectFields) if (project.containsKey(k)) k: project[k]},
      'tracks': tracks,
      'lanes': lanes,
    };
    return (shared, view);
  }

  /// [text] (a project file's JSON text) split as [split] does, as (shared file text, sidecar text). Runs in an
  /// isolate at a save.
  static (String, String) splitText(String text) {
    final (shared, view) = split(jsonDecode(text) as Map<String, dynamic>);
    return (jsonEncode(shared), jsonEncode(view));
  }

  /// The project file's JSON [project] with the view of [sidecar] (its text, untrusted: size-limited and checked
  /// field by field) put back, changed in place and returned. A missing, oversized, damaged or other project's
  /// sidecar changes nothing, so the project keeps the view its own file has (an old project's) or the defaults;
  /// a load never fails because of it. A track the sidecar names takes all its view fields from it; a track it
  /// doesn't (one added elsewhere) keeps the file's.
  static Map<String, dynamic> merge(Map<String, dynamic> project, String? sidecar) {
    final view = _read(sidecar, project['id']);
    if (view == null) return project;

    final fields = view['fields'];
    for (final k in projectFields) {
      project.remove(k);
      final v = fields is Map ? fields[k] : null;
      if (_fits(k, v)) project[k] = v;
    }

    // Each track's view, by id, taken in order (two tracks with one id each get their own).
    final tracks = <String, List<Map>>{};
    final rawTracks = view['tracks'];
    for (final t in (rawTracks is List ? rawTracks : const []).take(maxTracks)) {
      if (t is Map && t['id'] is String) (tracks[t['id'] as String] ??= []).add(t);
    }
    final heights = <String, Object>{};
    final rawLanes = view['lanes'];
    for (final lane in (rawLanes is List ? rawLanes : const []).take(maxLanes)) {
      if (lane is Map && lane['uid'] is String && _scalar(lane['height'])) heights[lane['uid'] as String] = lane['height'] as Object;
    }

    void lanes(Object? raw, {required bool owned}) {
      for (final lane in raw is List ? raw : const []) {
        if (lane is! Map<String, dynamic>) continue;
        final h = heights[lane['uid']];
        if (h != null) {
          lane['height'] = h;
        } else if (owned) {
          lane.remove('height');
        }
      }
    }

    lanes(project['automation'], owned: true);
    final layers = project['layers'];
    for (final t in layers is List ? layers : const []) {
      if (t is! Map<String, dynamic>) continue;
      final queue = tracks[t['id']];
      final own = queue == null || queue.isEmpty ? null : queue.removeAt(0);
      if (own != null) {
        for (final k in trackFields) {
          t.remove(k);
          if (_scalar(own[k])) t[k] = own[k];
        }
      }
      lanes(t['automation'], owned: own != null);
    }
    return project;
  }

  static Map? _read(String? text, Object? id) {
    if (text == null || text.length > maxBytes) return null;
    try {
      final j = jsonDecode(text);
      if (j is! Map || j[format] != version || j['project'] != id) return null;
      return j;
    } catch (_) {
      return null;
    }
  }

  // A project field's value of the type the project file's reader expects (it checks what is inside).
  static bool _fits(String key, Object? v) => switch (key) {
        'saved_library_searches' => v is Map,
        _ => v is List,
      };

  // Track and lane view fields are numbers, flags or short names.
  static bool _scalar(Object? v) => v is num || v is bool || (v is String && v.length <= 64);
}
