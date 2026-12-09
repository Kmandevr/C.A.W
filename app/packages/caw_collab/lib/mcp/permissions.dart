// What an AI may do without asking (owner, 2026-12-08): each request has a category, the user's auto-allow level lets
// every category up to it through (the default, "edits", lets plain edits land at once and asks for new tracks,
// deletes, renders and native code), and "Allow always" rules let one category (or one tool of it) through for one AI.
// Anything else waits for the user's Allow once, Allow always or Deny. Also who an AI is: the identity its edits carry.
import 'dart:math';

import '../ids.dart' show AuthorIds;

/// What a request does, from the least to the most a user would want to vet.
enum AgentCategory {
  /// Reads the project.
  read('read'),

  /// Adds or changes things inside what is there: notes, clips, patterns, devices, parameters, a track's mix.
  edit('edit'),

  /// Changes the project's structure: a new track (owner, 2026-12-08: new tracks wait for the user like deletes).
  structure('structure'),

  /// Deletes something (a delete op, or an undo that removes what the AI added).
  destructive('destructive'),

  /// Renders or analyses audio (uses the device's CPU and battery; nothing in the project changes).
  render('render'),

  /// Changes or loads native code: a C++ component's source or a native plug-in. Always the top.
  native('native');

  const AgentCategory(this.wire);
  final String wire;

  static AgentCategory? byWire(Object? wire) {
    for (final c in values) {
      if (c.wire == wire) return c;
    }
    return null;
  }
}

/// How far the user lets AI clients act without asking (owner, 2026-12-08: from nothing to everything).
enum AutoAllow {
  /// Every change asks; reads never do (owner, 2026-12-08: "reads must never need permission").
  nothing('nothing', 'Reads only: every change asks'),
  reads('reads', 'Reads only'),
  /// Plain edits land at once; new tracks and deletes ask (the default, owner 2026-12-08).
  edits('edits', 'Reads and edits; new tracks and deletes ask'),

  /// New tracks and deletes too. The wire name predates [AgentCategory.structure] and stays, so saved files read.
  editsAndDeletes('edits_deletes', 'Reads, edits, new tracks and deletes'),
  allButNative('all_but_native', 'Everything except native code'),
  everything('everything', 'Everything, native code included');

  const AutoAllow(this.wire, this.label);
  final String wire;
  final String label;

  /// Whether this level lets [c] through without asking.
  bool allows(AgentCategory c) => switch (this) {
        AutoAllow.nothing || AutoAllow.reads => c == AgentCategory.read,
        AutoAllow.edits => c.index <= AgentCategory.edit.index,
        AutoAllow.editsAndDeletes => c.index <= AgentCategory.destructive.index,
        AutoAllow.allButNative => c != AgentCategory.native,
        AutoAllow.everything => true,
      };

  static AutoAllow byWire(Object? wire, AutoAllow fallback) {
    for (final a in values) {
      if (a.wire == wire) return a;
    }
    return fallback;
  }
}

/// Who an AI is. Every edit carries it, and the ops it makes carry [id] as their author. Today the connector has one
/// identity per token ([local]); an AI as a session member owned by a person is a later step (it needs the host).
class AgentIdentity {
  const AgentIdentity({required this.id, required this.name, this.owner});

  /// The identity of the AI clients that hold this device's connector token.
  static const local = AgentIdentity(id: 'agent', name: 'AI client');

  /// The author id its ops carry (base-62, as [AuthorIds]).
  final String id;

  /// What the user calls it.
  final String name;

  /// The person who owns it (a member id), or null for this device's own user.
  final String? owner;

  bool get isValid => AuthorIds.isValid(id);

  Map<String, Object?> toJson() => {'id': id, 'name': name, if (owner != null) 'owner': owner};

  static AgentIdentity fromJson(Object? j) {
    if (j is! Map || j['id'] is! String || !AuthorIds.isValid(j['id'] as String)) return local;
    final name = j['name'], owner = j['owner'];
    return AgentIdentity(id: j['id'] as String, name: name is String ? name : 'AI client', owner: owner is String ? owner : null);
  }

  @override
  bool operator ==(Object other) => other is AgentIdentity && other.id == id && other.owner == owner;

  @override
  int get hashCode => Object.hash(id, owner);
}

/// An "Allow always" rule: [category] for [agent], for every tool or only [tool].
class AllowRule {
  AllowRule({required this.id, required this.category, this.tool, required this.agent, required this.created});
  final String id;
  final AgentCategory category;
  final String? tool;

  /// The identity id the rule is for.
  final String agent;
  final DateTime created;

  bool matches(AgentCategory c, String tool, AgentIdentity who) =>
      c == category && (this.tool == null || this.tool == tool) && agent == who.id;

  /// A sentence for the settings list.
  String get description => '${category.wire}${tool == null ? '' : ' through $tool'} for $agent';

  Map<String, Object?> toJson() =>
      {'id': id, 'category': category.wire, if (tool != null) 'tool': tool, 'agent': agent, 'created': created.toUtc().toIso8601String()};

  static AllowRule? fromJson(Object? j) {
    if (j is! Map) return null;
    final c = AgentCategory.byWire(j['category']);
    final id = j['id'], tool = j['tool'], agent = j['agent'], created = j['created'];
    if (c == null || id is! String || id.length > 32 || agent is! String || !AuthorIds.isValid(agent)) return null;
    if (tool != null && (tool is! String || tool.length > 64)) return null;
    final at = created is String ? DateTime.tryParse(created) : null;
    return AllowRule(id: id, category: c, tool: tool as String?, agent: agent, created: at ?? DateTime.fromMillisecondsSinceEpoch(0));
  }

  static String newId([Random? random]) {
    final r = random ?? Random.secure();
    const digits = '0123456789abcdefghijklmnopqrstuvwxyz';
    return 'r${List.generate(8, (_) => digits[r.nextInt(36)]).join()}';
  }
}

/// Removes control characters and bidirectional overrides from text an AI wrote (a label, a node name), so an
/// approval prompt can't be made to read differently from what it shows, and cuts it to [max] characters.
String plainAiText(String s, [int max = 80]) {
  final out = StringBuffer();
  for (final r in s.runes) {
    final bad = r < 0x20 || r == 0x7f || (r >= 0x80 && r < 0xa0) || (r >= 0x200b && r <= 0x200f) ||
        (r >= 0x202a && r <= 0x202e) || (r >= 0x2066 && r <= 0x2069) || r == 0xfeff;
    out.write(bad ? ' ' : String.fromCharCode(r));
  }
  final t = out.toString().trim();
  return t.length <= max ? t : '${t.substring(0, max)}…';
}
