// The effect browser that "+ FX", "Instrument…", "+ on a wire" and a rack's empty slot open: category tabs, search, favourites, recents, plug-ins.
import 'package:flutter/material.dart';

import '../../model/app_state.dart';
import '../../model/chain_templates.dart';
import '../../model/device_names.dart';
import '../../model/effect_recents.dart';
import '../../model/files_catalog.dart';
import '../../model/plugin_library.dart';
import '../../model/racks.dart';
import '../devices/effects/effect_catalog.dart';
import '../devices/kit/device_style.dart' show AutoStaccBadge;
import '../frame/sections.dart';
import '../glass.dart';
import '../native_trust_sheet.dart';
import '../theme.dart';
import '../tokens.dart';
import 'asset_actions.dart';
import 'asset_views.dart';

/// Slides up a half sheet listing [kinds] of assets (instruments: built-in and the project's C++ ones; effects:
/// built-in and the project's C++ effects; patterns) and returns the one tapped, or null when
/// dismissed. [instruments] and [effects] leave either group out; [rackChild] lists only what a rack's slot can hold
/// (built-in effects, no racks).
Future<AssetDrag?> showAssetPicker(BuildContext context, AppState state, {required Set<AssetKind> kinds,
    String title = 'Add FX', bool instruments = true, bool effects = true, bool rackChild = false}) {
  final height = MediaQuery.sizeOf(context).height;
  return showGlassSheet<AssetDrag>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    constraints: BoxConstraints(maxHeight: height * 0.72, maxWidth: 640),
    builder: (_) => AssetPickerSheet(state: state, kinds: kinds, title: title, instruments: instruments && !rackChild,
        effects: effects, rackChild: rackChild),
  );
}

/// The sheet's body: a title, search, purpose chips ([DevicePurpose]), category tabs (All, then [EffectCategory]'s),
/// and the list. On All with no search: Favourites and Recently used first, then Instruments, the built-ins by
/// category and My effects (each only when it has something). A purpose chip lists that purpose's chain templates
/// ([ChainTemplates]) first, then only its devices. A search ranks an exact name or tag first ("EQ": Plume on top;
/// [DeviceNames.rank]), groups and rows alike. Each built-in shows its icon, name and one-line description ([EffectCatalog]) and a
/// star. A project C++ effect that isn't built or trusted yet is still listed, with a badge saying so. Installed
/// CLAP and VST3 plug-ins ([PluginLibrary]) look like the built-ins: instruments with the instruments, effects in
/// Plug-ins (and in a category tab their VST3 sub category names); picking one asks for its trust choice the first
/// time and loads its file ([askPluginLoad]).
class AssetPickerSheet extends StatefulWidget {
  const AssetPickerSheet({super.key, required this.state, required this.kinds, required this.title,
    this.instruments = true, this.effects = true, this.rackChild = false});
  final AppState state;
  final Set<AssetKind> kinds;
  final String title;
  final bool instruments, effects, rackChild;

  @override
  State<AssetPickerSheet> createState() => _AssetPickerSheetState();
}

class _AssetPickerSheetState extends State<AssetPickerSheet> {
  String _query = '';
  EffectCategory? _tab;  // null: All
  DevicePurpose? _purpose;  // null: every purpose

  AppState get state => widget.state;

  @override
  void initState() {
    super.initState();
    state.refreshNativeCatalog().then((_) {
      if (mounted) setState(() {});
    });
    // The folders are listed on a helper isolate at most once a minute; the last listing shows meanwhile.
    state.plugins.refresh().then((_) {
      if (mounted) setState(() {});
    }, onError: (Object _) {});
    state.filesFavourites.load().then((_) {
      if (mounted) setState(() {});
    });
    state.effectRecents.load().then((_) {
      if (mounted) setState(() {});
    });
  }

  String get _q => _query.trim().toLowerCase();

  /// How well the search finds [row] (a [FileAsset] or a [PluginEntry]; lower first; null: not at all), within the
  /// chosen purpose (a plug-in has none).
  int? _rank(Object row) {
    if (row is PluginEntry) {
      if (_purpose != null) return null;
      final q = _q;
      if (q.isEmpty) return 0;
      final name = row.name.toLowerCase();
      return name == q ? 0 : name.contains(q) ? 2 : row.description.toLowerCase().contains(q) ||
          row.categories.any((c) => c.toLowerCase().contains(q)) ? 3 : null;
    }
    final a = row as FileAsset;
    final p = _purpose;
    if (p != null && !(a.native != null && DeviceNames.purposesOf(a.native!.id).contains(p))) return null;
    final q = _q;
    if (q.isEmpty) return 0;
    if (a.builtin && a.native != null) return EffectCatalog.describe(a.native!).rank(q, a.name);
    return a.name.toLowerCase().contains(q) || a.type.label.toLowerCase().contains(q) ||
        (a.native?.id.toLowerCase().contains(q) ?? false) ? 3 : null;
  }

  /// [list]'s matches, best first (a stable sort: equal ranks keep their order).
  List<Object> _ranked(List<Object> list) {
    final ranked = [for (final (i, a) in list.indexed) if (_rank(a) case final r?) (r, i, a)];
    if (_q.isNotEmpty) ranked.sort((x, y) => x.$1 != y.$1 ? x.$1.compareTo(y.$1) : x.$2.compareTo(y.$2));
    return [for (final (_, _, a) in ranked) a];
  }

  /// The chain templates to list: the chosen purpose's, or with a search those it finds; none in a rack's picker,
  /// the instrument picker or the plain list.
  List<ChainTemplate> get _templates {
    if (!widget.effects || widget.rackChild || _tab != null || !widget.kinds.contains(AssetKind.nativeEffect)) return const [];
    final q = _q, p = _purpose;
    if (p == null && q.isEmpty) return const [];
    return [
      for (final t in p == null ? ChainTemplates.all : ChainTemplates.forPurpose(p))
        if (q.isEmpty || t.name.toLowerCase().contains(q) || t.summary.toLowerCase().contains(q)) t,
    ];
  }

  EffectCategory _category(FileAsset a) => EffectCatalog.describe(a.native!).category;

  /// The built-in effects this sheet may list.
  List<FileAsset> get _builtinEffects => [
        if (widget.effects && widget.kinds.contains(AssetKind.nativeEffect))
          for (final a in state.builtinAssets)
            if (a.drag != null && !a.isInstrument && (!widget.rackChild || canGoInRack(a.native!))) a,
      ];

  /// The installed plug-ins this sheet may list (none in a rack's slot, which holds built-ins only).
  List<PluginEntry> get _plugins => widget.rackChild || !widget.kinds.contains(AssetKind.nativeEffect)
      ? const []
      : pluginRows(state.plugins.entries, instruments: widget.instruments, effects: widget.effects);

  bool _pluginFavourite(PluginEntry p) => state.filesFavourites.keys.contains(p.key);

  void _setPluginFavourite(PluginEntry p, bool on) {
    final f = state.filesFavourites;
    if (on && f.keys.length >= FilesFavourites.maxKeys) return;
    setState(() => on ? f.keys.add(p.key) : f.keys.remove(p.key));
    f.save().catchError((_) {});
  }

  List<(String, List<Object>)> _groups() {
    final k = widget.kinds;
    final modules = state.moduleAssets;
    final native = k.contains(AssetKind.nativeEffect);
    final builtins = _builtinEffects;
    final plugins = _plugins;
    final pluginEffects = [for (final p in plugins) if (p.instrument != true) p];
    final tab = _tab;
    if (tab != null) {
      return [(tab.label, _ranked([
        for (final a in builtins) if (_category(a) == tab) a,
        for (final p in pluginEffects) if (pluginCategory(p) == tab) p,
      ]))];
    }
    final byId = <String, Object>{
      for (final p in plugins) ?p.componentId: p,
      for (final a in builtins) a.native!.id: a,
    };
    final browsing = _q.isEmpty;
    final groups = <(String, List<Object>)>[
      if (browsing) ('Favourites', [
        for (final a in builtins) if (state.isFavourite(a)) a,
        for (final p in plugins) if (_pluginFavourite(p)) p,
      ]),
      if (browsing) ('Recently used', [for (final id in state.effectRecents.ids) ?byId[id]]),
      // Instruments first, as REAPER puts the instrument first in a track's FX chain.
      if (widget.instruments) ('Instruments', [
        if (native) ...state.builtinAssets.where((a) => a.drag != null && a.isInstrument),
        if (native) ...state.cppAssets.where((a) => a.drag != null && a.isInstrument),
        for (final p in plugins) if (p.instrument == true) p,
      ]),
      for (final c in EffectCategory.values) (c.label, [for (final a in builtins) if (_category(a) == c) a]),
      if (widget.effects && !widget.rackChild) ('My effects', [
        if (native) ...state.cppAssets.where((a) => a.drag != null && !a.isInstrument),
      ]),
      // Installed plug-ins: the effects, and the files not loaded yet (either kind).
      ('Plug-ins', pluginEffects),
      if (k.contains(AssetKind.pattern) && !widget.rackChild)
        ('Patterns', modules),
      // Packs: the app has no packs yet, so there is no group.
    ];
    final shown = [for (final (name, list) in groups) if (_ranked(list) case final l when l.isNotEmpty) (name, l)];
    // A search puts the group holding the best match first (the rest keep their order).
    if (_q.isNotEmpty) {
      int best((String, List<Object>) g) => _rank(g.$2.first) ?? 99;
      final order = [for (final (i, g) in shown.indexed) (best(g), i, g)]
        ..sort((x, y) => x.$1 != y.$1 ? x.$1.compareTo(y.$1) : x.$2.compareTo(y.$2));
      return [for (final (_, _, g) in order) g];
    }
    return shown;
  }

  void _pickTemplate(ChainTemplate t) =>
      Navigator.of(context).pop(AssetDrag(AssetKind.chainTemplate, t.id, t.name));

  void _pick(FileAsset a) {
    if (a.builtin && a.native != null && !a.isInstrument) state.effectRecents.use(a.native!.id);
    Navigator.of(context).pop(a.drag);
  }

  bool _loadingPlugin = false;

  /// A plug-in row: its file's trust choice (asked the first time) and load, then the plug-in it names, or for a
  /// file row the first one this picker takes (an effect, else an instrument where the picker lists those); the
  /// file's other plug-ins are listed by name from then on.
  Future<void> _pickPlugin(PluginEntry p) async {
    if (_loadingPlugin) return;
    _loadingPlugin = true;
    try {
      final held = await askPluginLoad(context, state, p.file);
      if (held == null || !mounted) return;
      // A plug-in's own row adds that plug-in or nothing; only a file row takes the first that fits.
      final chosen = p.componentId != null
          ? held.where((c) => c.id == p.componentId).firstOrNull
          : (widget.effects ? held.where((c) => !c.instrument).firstOrNull : null) ??
              (widget.instruments ? held.where((c) => c.instrument).firstOrNull : null);
      if (chosen == null) {
        setState(() {});
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text(p.componentId != null
            ? '${p.name} is no longer in its file.'
            : '${p.name} holds no ${widget.effects ? 'effect' : 'instrument'}.')));
        return;
      }
      if (!chosen.instrument) state.effectRecents.use(chosen.id);
      Navigator.of(context).pop(AssetDrag(AssetKind.nativeEffect, chosen.id, chosen.name.isEmpty ? chosen.id : chosen.name,
          instrument: chosen.instrument));
    } finally {
      _loadingPlugin = false;
    }
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: state,
        builder: (context, _) {
          final groups = _groups();
          final templates = _templates;
          final actions = FilesActions(context: context, state: state, onOpenBuilder: () {}, onSelect: (_) {});
          final empty = templates.isEmpty && (groups.isEmpty || groups.every((g) => g.$2.isEmpty));
          return Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(Space.l, 0, Space.s, Space.xs),
              child: Row(children: [
                Expanded(child: Text(widget.title, style: const TextStyle(fontSize: TypeScale.title, fontWeight: FontWeight.w600))),
                IconButton(
                  tooltip: 'Close',
                  iconSize: 18,
                  constraints: const BoxConstraints.tightFor(width: 40, height: 40),
                  onPressed: () => Navigator.of(context).pop(),
                  icon: const Icon(Icons.close),
                ),
              ]),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: Space.m),
              child: SizedBox(
                height: 34,
                child: TextField(
                  key: const ValueKey('fx-browser-search'),
                  style: const TextStyle(fontSize: TypeScale.label),
                  decoration: InputDecoration(
                    isDense: true,
                    hintText: 'Search name, what it does…',
                    prefixIcon: const Icon(Icons.search, size: 16),
                    prefixIconConstraints: const BoxConstraints(minWidth: 30),
                    contentPadding: const EdgeInsets.symmetric(vertical: 6),
                    border: OutlineInputBorder(borderRadius: BorderRadius.circular(Radii.s)),
                  ),
                  onChanged: (v) => setState(() => _query = v),
                ),
              ),
            ),
            if (_builtinEffects.isNotEmpty || widget.instruments) _purposes(),
            if (_builtinEffects.isNotEmpty) _tabs(),
            const SizedBox(height: Space.xs),
            Flexible(
              child: empty
                  ? Padding(
                      padding: const EdgeInsets.all(Space.xl),
                      child: Text(_q.isNotEmpty ? 'Nothing matches.' : _purpose != null ? 'Nothing for ${_purpose!.label} here yet.'
                          : (_tab == null ? 'Nothing to add yet.' : 'No ${_tab!.label} effects yet.'),
                          textAlign: TextAlign.center, style: const TextStyle(color: Neon.dim)),
                    )
                  : ListView(
                      shrinkWrap: true,
                      padding: const EdgeInsets.fromLTRB(Space.s, 0, Space.s, Space.l),
                      children: [
                        if (templates.isNotEmpty) ...[
                          Padding(
                            padding: const EdgeInsets.fromLTRB(Space.s, Space.s, Space.s, 2),
                            child: Text('CHAIN TEMPLATES', style: TypeScale.heading()),
                          ),
                          for (final t in templates) _templateRow(t),
                        ],
                        for (final (name, list) in groups) ...[
                          if (_tab == null)
                            Padding(
                              padding: const EdgeInsets.fromLTRB(Space.s, Space.s, Space.s, 2),
                              child: Text(name.toUpperCase(), style: TypeScale.heading()),
                            ),
                          for (final row in list)
                            switch (row) {
                              PluginEntry p => _pluginRow(p, name),
                              FileAsset a when a.builtin && a.native != null && !a.isInstrument =>
                                _effectRow(context, a, actions, name),
                              _ => _row(context, row as FileAsset, actions),
                            },
                        ],
                      ],
                    ),
            ),
          ]);
        },
      );

  Widget _tabs() => SizedBox(
        height: 40,
        child: ListView(
          key: const ValueKey('fx-browser-tabs'),
          scrollDirection: Axis.horizontal,
          padding: const EdgeInsets.fromLTRB(Space.m, Space.xs, Space.m, 0),
          children: [
            _tabChip(null, 'All', Icons.apps, Neon.text),
            for (final c in EffectCategory.values) _tabChip(c, c.label, c.icon, c.color),
          ],
        ),
      );

  /// The purpose chips (Guitar, Vocals, ...): a tap picks one, a second tap shows every purpose again.
  Widget _purposes() => SizedBox(
        height: 40,
        child: ListView(
          key: const ValueKey('fx-browser-purposes'),
          scrollDirection: Axis.horizontal,
          padding: const EdgeInsets.fromLTRB(Space.m, Space.xs, Space.m, 0),
          children: [
            for (final p in DevicePurpose.values)
              Padding(
                padding: const EdgeInsets.only(right: Space.xs),
                child: FilterChip(
                  key: ValueKey('fx-purpose-${p.name}'),
                  visualDensity: VisualDensity.compact,
                  materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  label: Text(p.label, style: TextStyle(fontSize: 11, color: _purpose == p ? Neon.bg : Neon.text)),
                  selected: _purpose == p,
                  selectedColor: Neon.yellow,
                  showCheckmark: false,
                  onSelected: (_) => setState(() => _purpose = _purpose == p ? null : p),
                ),
              ),
          ],
        ),
      );

  /// A chain template: its name, what it does and the devices it adds, in order.
  Widget _templateRow(ChainTemplate t) => InkWell(
        key: ValueKey('fx-template-${t.id}'),
        borderRadius: BorderRadius.circular(Radii.s),
        onTap: () => _pickTemplate(t),
        child: SizedBox(
          height: 48,
          child: Row(children: [
            const SizedBox(width: Space.s),
            Container(
              width: 30, height: 30,
              decoration: BoxDecoration(borderRadius: BorderRadius.circular(8), border: Border.all(color: Neon.yellow)),
              child: const Icon(Icons.linear_scale, size: 17, color: Neon.yellow)),
            const SizedBox(width: Space.s),
            Expanded(child: Column(mainAxisAlignment: MainAxisAlignment.center, crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(t.name, maxLines: 1, overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: TypeScale.label, fontWeight: FontWeight.w600)),
                Text([for (final s in t.steps) DeviceNames.name(s.componentId, s.componentId)].join(' → '),
                    maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 10, color: Neon.dim)),
              ])),
            const SizedBox(width: Space.s),
          ]),
        ),
      );

  Widget _tabChip(EffectCategory? c, String label, IconData icon, Color color) {
    final on = _tab == c;
    return Padding(
      padding: const EdgeInsets.only(right: Space.xs),
      child: ChoiceChip(
        key: ValueKey('fx-tab-${c?.name ?? 'all'}'),
        visualDensity: VisualDensity.compact,
        materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
        avatar: Icon(icon, size: 14, color: on ? Neon.bg : color),
        label: Text(label, style: TextStyle(fontSize: 11, color: on ? Neon.bg : Neon.text)),
        selected: on,
        selectedColor: color,
        showCheckmark: false,
        onSelected: (_) => setState(() => _tab = c),
      ),
    );
  }

  /// A built-in effect: its picture, name, one-line description, a star and (if it has one) a preview.
  Widget _effectRow(BuildContext context, FileAsset a, FilesActions actions, String group) {
    final e = EffectCatalog.describe(a.native!);
    final color = e.category.color;
    final fav = state.isFavourite(a);
    final previewing = actions.isPreviewing(a);
    return InkWell(
      key: ValueKey('fx-browser-$group-${a.native!.id}'),
      borderRadius: BorderRadius.circular(Radii.s),
      onTap: () => _pick(a),
      child: SizedBox(
        height: 48,
        child: Row(children: [
          const SizedBox(width: Space.s),
          Container(
            width: 30, height: 30,
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(8),
              gradient: LinearGradient(begin: Alignment.topLeft, end: Alignment.bottomRight,
                colors: Neon.ramp([color.withValues(alpha: 0.85), color.withValues(alpha: 0.4)]))),
            child: Icon(e.icon, size: 17, color: Neon.bg)),
          const SizedBox(width: Space.s),
          Expanded(child: Column(mainAxisAlignment: MainAxisAlignment.center, crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(children: [
                Flexible(child: Text(a.name, maxLines: 1, overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: TypeScale.label, fontWeight: FontWeight.w600))),
                if (a.native!.isAutoStacc) ...[const SizedBox(width: 6), const AutoStaccBadge(small: true)],
              ]),
              Text(e.description, maxLines: 1, overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 10, color: Neon.dim)),
            ])),
          IconButton(
            key: ValueKey('fx-fav-${a.native!.id}'),
            tooltip: fav ? 'Remove from favourites' : 'Add to favourites',
            iconSize: 18,
            constraints: const BoxConstraints.tightFor(width: 40, height: 44),
            onPressed: () => setState(() => state.setFavourite(a, !fav)),
            icon: Icon(fav ? Icons.star : Icons.star_border, color: fav ? Neon.yellow : Neon.dim),
          ),
          if (a.previewable)
            IconButton(
              tooltip: previewing ? 'Stop preview' : 'Preview',
              iconSize: 18,
              constraints: const BoxConstraints.tightFor(width: 40, height: 44),
              onPressed: () => actions.togglePreview(a),
              icon: Icon(previewing ? Icons.stop : Icons.play_arrow, color: Neon.green),
            ),
        ]),
      ),
    );
  }

  /// An installed plug-in, drawn as a built-in effect is: its picture, name, one-line description and a star.
  Widget _pluginRow(PluginEntry p, String group) {
    final category = pluginCategory(p);
    final color = category?.color ?? (p.instrument == true ? Neon.blue : Neon.green);
    final icon = category?.icon ?? (p.instrument == true ? Icons.piano : Icons.extension_outlined);
    final fav = _pluginFavourite(p);
    return InkWell(
      key: ValueKey('fx-browser-$group-${p.key}'),
      borderRadius: BorderRadius.circular(Radii.s),
      onTap: () => _pickPlugin(p),
      child: SizedBox(
        height: 48,
        child: Row(children: [
          const SizedBox(width: Space.s),
          Container(
            width: 30, height: 30,
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(8),
              gradient: LinearGradient(begin: Alignment.topLeft, end: Alignment.bottomRight,
                colors: Neon.ramp([color.withValues(alpha: 0.85), color.withValues(alpha: 0.4)]))),
            child: Icon(icon, size: 17, color: Neon.bg)),
          const SizedBox(width: Space.s),
          Expanded(child: Column(mainAxisAlignment: MainAxisAlignment.center, crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(p.name, maxLines: 1, overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: TypeScale.label, fontWeight: FontWeight.w600)),
              Text(p.description, maxLines: 1, overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 10, color: Neon.dim)),
            ])),
          IconButton(
            key: ValueKey('fx-fav-${p.key}'),
            tooltip: fav ? 'Remove from favourites' : 'Add to favourites',
            iconSize: 18,
            constraints: const BoxConstraints.tightFor(width: 40, height: 44),
            onPressed: () => _setPluginFavourite(p, !fav),
            icon: Icon(fav ? Icons.star : Icons.star_border, color: fav ? Neon.yellow : Neon.dim),
          ),
        ]),
      ),
    );
  }

  Widget _row(BuildContext context, FileAsset a, FilesActions actions) {
    final status = a.type == FileAssetType.cppComponent ? state.cppStatus(a.cpp!) : null;
    final previewing = actions.isPreviewing(a);
    return InkWell(
      borderRadius: BorderRadius.circular(Radii.s),
      onTap: () => _pick(a),
      child: SizedBox(
        height: 36,
        child: Row(children: [
          const SizedBox(width: Space.s),
          AssetIcon(type: a.type, size: 22, badge: false, warning: status != null),
          const SizedBox(width: Space.s),
          Expanded(child: Text(a.name, maxLines: 1, overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: TypeScale.label))),
          if (status != null)
            Padding(padding: const EdgeInsets.only(right: Space.xs), child: TypeBadge(status, color: Neon.yellow)),
          TypeBadge(a.isInstrument ? 'INST' : a.type.badge,
              color: assetColor(a.type)),
          if (a.previewable)
            IconButton(
              tooltip: previewing ? 'Stop preview' : 'Preview',
              iconSize: 18,
              constraints: const BoxConstraints.tightFor(width: 40, height: 36),
              onPressed: () => actions.togglePreview(a),
              icon: Icon(previewing ? Icons.stop : Icons.play_arrow, color: Neon.green),
            )
          else
            const SizedBox(width: Space.s),
        ]),
      ),
    );
  }
}

/// The browser tab a plug-in effect reads as, from its VST3 sub categories (moduleinfo.json); null when none fits.
EffectCategory? pluginCategory(PluginEntry p) {
  if (p.instrument == true) return null;
  for (final c in p.categories) {
    switch (c.toLowerCase()) {
      case 'dynamics': return EffectCategory.dynamics;
      case 'eq' || 'filter': return EffectCategory.eqFilter;
      case 'distortion': return EffectCategory.drive;
      case 'modulation': return EffectCategory.modulation;
      case 'reverb' || 'delay' || 'spatial' || 'surround': return EffectCategory.space;
      case 'pitch shift': return EffectCategory.pitchTime;
      case 'analyzer' || 'tools' || 'restoration': return EffectCategory.utility;
    }
  }
  return null;
}
