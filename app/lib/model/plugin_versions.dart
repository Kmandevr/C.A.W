// One plug-in shipped in several formats as one entry: grouping by vendor and name, the default version and fallback.
import '../engine/engine.dart' show PluginFormat;

/// One format's copy of a plug-in, as the browser knows it.
class PluginVersion {
  const PluginVersion({required this.id, required this.name, required this.vendor, required this.format,
      required this.instrument});

  /// The engine's component id (a CLAP id, `vst3.<class id>`, `lv2.<uri>`).
  final String id;
  final String name, vendor;
  final PluginFormat format;
  final bool instrument;
}

/// The order versions are tried in when nothing else decides: the most capable and efficient format first
/// ([Proposal], owner 2026-12-10: "default to the most feature Rich and efficient version"). CLAP carries
/// per-note expression and thread-pool support; VST3 is the most widely shipped; LV2 last.
const List<PluginFormat> pluginFormatPreference = [PluginFormat.clap, PluginFormat.vst3, PluginFormat.lv2];

int _rank(PluginFormat f) {
  final i = pluginFormatPreference.indexOf(f);
  return i < 0 ? pluginFormatPreference.length : i;
}

final RegExp _formatWord = RegExp(r'\b(clap|vst3?|lv2|aap|x64|64[- ]?bit)\b', caseSensitive: false);
final RegExp _notWord = RegExp(r'[^a-z0-9]+');

/// The words that identify a plug-in across formats: lower case, letters and digits only, with format tags such as
/// "(VST3)" or "CLAP" dropped. Empty when nothing is left.
String pluginIdentity(String text) => text.toLowerCase().replaceAll(_formatWord, ' ').replaceAll(_notWord, '');

/// The key two versions share when they are the same plug-in: the same vendor and name, and both instruments or both
/// effects. Null when the vendor or name is unknown: such a version stays an entry of its own, since a bare name
/// ("Reverb") says nothing about who made it.
String? pluginGroupKey(PluginVersion v) {
  final vendor = pluginIdentity(v.vendor), name = pluginIdentity(v.name);
  if (vendor.isEmpty || name.isEmpty) return null;
  return '$vendor|$name|${v.instrument ? 'i' : 'e'}';
}

/// The versions grouped into plug-ins, each group in preference order, groups in the order their first version came.
/// Two versions of one format never share a group (two files of one format are two plug-ins, e.g. two installs).
List<List<PluginVersion>> groupPluginVersions(Iterable<PluginVersion> versions) {
  final groups = <List<PluginVersion>>[];
  final byKey = <String, List<PluginVersion>>{};
  for (final v in versions) {
    final key = pluginGroupKey(v);
    final g = key == null ? null : byKey[key];
    if (g != null && !g.any((o) => o.format == v.format)) {
      g.add(v);
      continue;
    }
    final fresh = [v];
    groups.add(fresh);
    if (key != null && g == null) byKey[key] = fresh;
  }
  for (final g in groups) {
    g.sort((a, b) => _rank(a.format).compareTo(_rank(b.format)));
  }
  return groups;
}

/// Which version of a group to use. [chosen]: the one the user picked by hand (the drop-down), kept while it is in the
/// group and not [unstable]; [saved]: the one a project names, used while it is in the group, so loading a project
/// never swaps formats on its own; else the first in preference order that isn't [unstable], and when every one is,
/// the first. Null for an empty group.
PluginVersion? pickPluginVersion(List<PluginVersion> group,
    {String? chosen, String? saved, Set<String> unstable = const {}}) {
  if (group.isEmpty) return null;
  PluginVersion? find(String? id) => id == null ? null : group.where((v) => v.id == id).firstOrNull;
  if (find(saved) case final v?) return v;
  if (find(chosen) case final v? when !unstable.contains(v.id)) return v;
  return group.where((v) => !unstable.contains(v.id)).firstOrNull ?? group.first;
}

/// The version to fall back to after [failed] proved unstable (it failed to load, its isolated host crashed, or a
/// restart left it out of the chain): the next in preference order not in [unstable]; null when none is left. The
/// caller warns that settings may not carry over between formats (owner, 2026-12-10).
PluginVersion? fallbackPluginVersion(List<PluginVersion> group, String failed, {Set<String> unstable = const {}}) =>
    group.where((v) => v.id != failed && !unstable.contains(v.id)).firstOrNull;
