// The AI screens' plain words (owner, 2026-12-08: permissions neither hyper-specific nor too broad): each category
// as what it lets an AI do, the auto-allow levels' short labels, and who is asking.
import 'package:caw_collab/mcp.dart';
import 'package:flutter/material.dart';

import '../theme.dart';

/// What [c] lets an AI do, as the end of "Claude wants to …" ("edit the song").
String categoryAction(AgentCategory c) => switch (c) {
  AgentCategory.read => 'read the song',
  AgentCategory.edit => 'edit the song',
  AgentCategory.structure => 'add or bring back tracks',
  AgentCategory.destructive => 'delete things',
  AgentCategory.render => 'render or analyse audio',
  AgentCategory.native => 'run or change code on this device',
};

/// The same as a title ("Edit the song").
String categoryTitle(AgentCategory c) {
  final a = categoryAction(c);
  return '${a[0].toUpperCase()}${a.substring(1)}';
}

/// The category's colour, by meaning: reads quiet, edits the accent, deletes and native code the danger colour.
Color categoryColor(AgentCategory c) => switch (c) {
  AgentCategory.read => Neon.blue,
  AgentCategory.edit => Neon.green,
  AgentCategory.structure => Neon.green,
  AgentCategory.destructive => Neon.pink,
  AgentCategory.render => Neon.yellow,
  AgentCategory.native => Neon.pink,
};

IconData categoryIcon(AgentCategory c) => switch (c) {
  AgentCategory.read => Icons.visibility_outlined,
  AgentCategory.edit => Icons.edit_outlined,
  AgentCategory.structure => Icons.playlist_add,
  AgentCategory.destructive => Icons.delete_outline,
  AgentCategory.render => Icons.graphic_eq,
  AgentCategory.native => Icons.memory,
};

/// The auto-allow level's label on its segment.
String levelShort(AutoAllow a) => switch (a) {
  AutoAllow.nothing => 'Nothing',
  AutoAllow.reads => 'Reads',
  AutoAllow.edits => 'Edits',
  AutoAllow.editsAndDeletes => 'Edits and deletes',
  AutoAllow.allButNative => 'All but code',
  AutoAllow.everything => 'Everything',
};

/// What the AI calls itself (the client's own name), or its identity's name.
String aiName(AgentRequest r) => r.client.trim().isEmpty ? r.agent.name : r.client.trim();

/// The Allow always button's text: exactly what it covers ("Always allow Claude to edit the song").
String allowAlwaysText(AgentRequest r) => 'Always allow ${aiName(r)} to ${categoryAction(r.category)}';

/// A rule as the settings list shows it: what it lets through, then how far.
(String, String) ruleWords(AllowRule r) => (
  categoryTitle(r.category),
  r.tool == null ? 'Every request of this kind, from AI clients with this token' : 'Only through ${r.tool}',
);
