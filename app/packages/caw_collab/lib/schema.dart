// The schema a tree checks ops against: node kinds, their fields' types and the lists they hold; and the project
// schema, with a node per track, clip, pattern, device, send and automation lane.
import 'dart:convert';

import 'package:caw_services/sha256.dart';

import 'values.dart';

/// What a field may hold.
enum FieldType {
  /// Any value.
  json,

  /// A whole text: given by an insert's initial fields, then written only by `text` ops (which carry the soft
  /// lock's epoch); a `set` may only clear it with null.
  text,
  string,
  integer,

  /// An int or a double.
  number,
  boolean,
}

/// One field's type and, for numbers, its range.
class FieldSpec {
  const FieldSpec(this.type, {this.min, this.max});
  final FieldType type;
  final num? min;
  final num? max;

  /// Why [value] doesn't fit, or null when it does. Null always fits: it clears the field.
  String? problem(Object? value) {
    if (value == null) return null;
    final ok = switch (type) {
      FieldType.json => true,
      FieldType.text || FieldType.string => value is String,
      FieldType.integer => value is int,
      FieldType.number => value is num,
      FieldType.boolean => value is bool,
    };
    if (!ok) return 'not a ${type.name}';
    if (value is num && ((min != null && value < min!) || (max != null && value > max!))) return 'out of range';
    return null;
  }

  Map<String, Object?> describe() => {'type': type.name, if (min != null) 'min': min, if (max != null) 'max': max};
}

/// One node kind: its known fields and the lists of children it holds, each naming the kinds it accepts.
///
/// A field the kind doesn't name is kept as it is, never dropped (the design's rule that the tree preserves
/// unknown fields), and only the generic value limits apply to it.
class KindSpec {
  const KindSpec(this.name, {this.fields = const {}, this.lists = const {}, this.single = const {}});
  final String name;
  final Map<String, FieldSpec> fields;
  final Map<String, Set<String>> lists;

  /// The lists of [lists] that hold at most one visible node (a track's instrument): the tree refuses an insert,
  /// move or revive that would put a second one there.
  final Set<String> single;

  Map<String, Object?> describe() => {
        'fields': {for (final e in fields.entries) e.key: e.value.describe()},
        'lists': {for (final e in lists.entries) e.key: (e.value.toList()..sort())},
        if (single.isNotEmpty) 'single': (single.toList()..sort()),
      };
}

/// The kinds a tree accepts, the root's kind and a version.
class Schema {
  Schema({required this.version, required this.rootKind, required List<KindSpec> kinds})
      : kinds = {for (final k in kinds) k.name: k} {
    if (!this.kinds.containsKey(rootKind)) throw ArgumentError('the root kind $rootKind is not a kind');
  }

  final int version;
  final String rootKind;
  final Map<String, KindSpec> kinds;

  /// Why a [childKind] node can't sit in a [parentKind] node's [list], or null when it can.
  String? childProblem(String parentKind, String list, String childKind) {
    final accepts = kinds[parentKind]?.lists[list];
    if (accepts == null) return '$parentKind has no list $list';
    if (!accepts.contains(childKind)) return '$list in $parentKind does not take $childKind';
    return null;
  }

  /// Whether [parentKind]'s [list] holds at most one visible node ([KindSpec.single]).
  bool isSingle(String parentKind, String list) => kinds[parentKind]?.single.contains(list) ?? false;

  /// Why [value] can't be [field] of a [kind] node, or null when it can.
  String? fieldProblem(String kind, String field, Object? value) {
    final spec = kinds[kind]?.fields[field];
    if (spec == null) return null;
    final p = spec.problem(value);
    return p == null ? null : '$kind.$field is $p';
  }

  /// Whether [field] of a [kind] node is a text field (one a `text` op may write).
  bool isText(String kind, String field) => kinds[kind]?.fields[field]?.type == FieldType.text;

  /// The schema's canonical description: the same schema always gives the same text.
  String describe() => canonicalJson({
        'version': version,
        'root': rootKind,
        'kinds': {for (final k in kinds.values) k.name: k.describe()},
      });

  /// SHA-256 of [describe], for the session handshake's schema hash.
  String get hash => sha256Hex(utf8.encode(describe()));
}

/// The project schema: one node per track, clip, audio clip, pattern, device, send and automation lane, so two
/// people editing different ones never write the same node. A node's fields are its JSON keys in the project file,
/// each its own field (a change to a track's volume and one to its name don't meet); the app's adapter
/// (`lib/model/collab/project_tree.dart`) maps the project to it and back.
///
/// The root `project` holds the project's own fields and the lists `tracks`, `patterns`, `master_devices` (the
/// master's effects) and `lanes` (project automation lanes). A `track` holds `clips`, `audio_clips`, `instrument`
/// (none or one device: a single list, so two people adding one at once can't both land), `devices` (its effects), `note_devices` (its per-note effects), `sends` and `lanes` (its
/// own automation lanes); a `clip` holds `lanes` (its clip automation).
///
/// Assumption: fields are left undeclared (any JSON value, kept as it is): the project file's own reader bounds and
/// checks them when the tree becomes a project again. Values inside a node stay whole: a lane's points, a
/// device's parameters and samples, a pattern's notes, the tempo map, markers, VCA groups and modulation.
final Schema projectSchema = Schema(version: 2, rootKind: 'project', kinds: const [
  KindSpec('project', lists: {
    'tracks': {'track'},
    'patterns': {'pattern'},
    'master_devices': {'device'},
    'lanes': {'lane'},
  }),
  KindSpec('track', lists: {
    'clips': {'clip'},
    'audio_clips': {'audio_clip'},
    'instrument': {'device'},
    'devices': {'device'},
    'note_devices': {'device'},
    'sends': {'send'},
    'lanes': {'lane'},
  }, single: {'instrument'}),
  KindSpec('clip', lists: {'lanes': {'lane'}}),
  KindSpec('audio_clip'),
  KindSpec('pattern'),
  KindSpec('device'),
  KindSpec('send'),
  KindSpec('lane'),
]);
