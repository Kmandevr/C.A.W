// The effect browser that "+ FX", "Instrument…", "+ on a wire" and a rack's empty slot open: search, one row of filters, favourites, recents, plug-ins.
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../model/app_state.dart';
import '../../model/chain_templates.dart';
import '../../model/device_names.dart';
import '../../model/effect_recents.dart';
import '../../model/files_catalog.dart';
import '../../model/plugin_library.dart';
import '../../model/plugin_tags.dart';
import '../../model/racks.dart';
import '../adaptive_sheet.dart' show sheetBelowWidth;
import '../arrange/long_press_menu.dart' show MenuAction, MenuLayout, showLongPressMenu;
import '../crow.dart';
import '../devices/effects/effect_catalog.dart';
import '../devices/kit/device_style.dart' show AutoStaccBadge;
import '../frame/sections.dart';
import '../glass.dart';
import '../kit/controls.dart';
import '../motion.dart';
import '../native_trust_sheet.dart';
import '../panel_motion.dart';
import '../theme.dart';
import '../tokens.dart';
import 'asset_views.dart' show assetColor;
import 'tag_editor_sheet.dart';

/// Opens the browser listing [kinds] of assets (instruments: built-in, the project's C++ ones and installed plug-ins;
/// effects: built-in, the project's C++ ones and installed plug-ins) and returns the one picked, or null when closed.
/// [instruments] and [effects] leave either group out; [rackChild] lists only what a rack's slot can hold (built-in
/// effects, no racks). [subtitle] says where the pick goes ("Adds to Bass"). [instrumentsFirst] lists the instruments
/// before the effects (the pick is for a track with nothing to play it yet); otherwise effects come first.
///
/// On a phone (narrower than [sheetBelowWidth]) it is a glass sheet four fifths of the screen tall; wider, a panel in
/// the middle of the window with the filters in a rail on its left, the search taking the keyboard as it opens.
Future<AssetDrag?> showAssetPicker(BuildContext context, AppState state, {required Set<AssetKind> kinds,
    String title = 'Add FX', String? subtitle, bool instruments = true, bool effects = true, bool rackChild = false,
    bool instrumentsFirst = false}) {
  Widget sheet(bool wide) => AssetPickerSheet(state: state, kinds: kinds, title: title, subtitle: subtitle,
      instruments: instruments && !rackChild, effects: effects, rackChild: rackChild, wide: wide,
      instrumentsFirst: instrumentsFirst);
  if (MediaQuery.sizeOf(context).width < sheetBelowWidth) {
    return showGlassSheet<AssetDrag>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (c) {
        final mq = MediaQuery.of(c);
        // A fixed height, so the sheet doesn't jump as a search narrows the list; the keyboard pushes it up.
        final height = math.min(mq.size.height * 0.8, mq.size.height - mq.viewInsets.bottom - mq.padding.top - 48);
        return Padding(
          padding: EdgeInsets.only(bottom: mq.viewInsets.bottom),
          child: SizedBox(height: math.max(240, height), child: sheet(false)),
        );
      },
    );
  }
  return showGeneralDialog<AssetDrag>(
    context: context,
    barrierDismissible: true,
    barrierLabel: 'Close',
    barrierColor: Colors.black.withValues(alpha: 0.45),
    transitionDuration: Motion.fade(Motion.standard, Motion.of(context)),
    pageBuilder: (c, _, _) {
      final size = MediaQuery.sizeOf(c);
      return Center(
        child: SizedBox(
          width: math.min(720, size.width - 32),
          height: math.min(640, size.height * 0.8),
          child: GlassOverlay(key: const ValueKey('fx-browser-panel'), child: Material(
              type: MaterialType.transparency, child: sheet(true))),
        ),
      );
    },
    transitionBuilder: (c, animation, _, child) => popupTransition(c, animation, child),
  );
}

/// One filter of the browser's filter row: everything, the installed plug-ins, one kind of effect, or the devices for
/// one purpose (with its chain templates). One is chosen at a time.
sealed class _Filter {
  const _Filter();
  String get key;
}

class _All extends _Filter {
  const _All();
  @override
  String get key => 'fx-tab-all';
}

class _Plugins extends _Filter {
  const _Plugins();
  @override
  String get key => 'fx-tab-plugins';
}

class _Kind extends _Filter {
  const _Kind(this.category);
  final EffectCategory category;
  @override
  String get key => 'fx-tab-${category.name}';
  @override
  bool operator ==(Object other) => other is _Kind && other.category == category;
  @override
  int get hashCode => category.hashCode;
}

class _Purpose extends _Filter {
  const _Purpose(this.purpose);
  final DevicePurpose purpose;
  @override
  String get key => 'fx-purpose-${purpose.name}';
  @override
  bool operator ==(Object other) => other is _Purpose && other.purpose == purpose;
  @override
  int get hashCode => purpose.hashCode;
}

/// How the browser orders its rows (owner, 2026-12-10: "Effects first, with filters and sorting"), kept between
/// openings ([EffectRecents.sort]).
enum FxSort {
  /// Favourites and Recently used, then the groups in the context's order; a search ranks the best match first.
  suggested('Suggested', 'Suggested', Icons.auto_awesome_outlined),

  /// One list by name.
  name('Name A–Z', 'A–Z', Icons.sort_by_alpha),

  /// A group per kind (plug-in effects under the kind their VST3 category names), each by name.
  kind('Kind', 'Kind', Icons.category_outlined);

  const FxSort(this.label, this.short, this.icon);
  final String label, short;
  final IconData icon;

  static FxSort byName(String? name) => values.where((v) => v.name == name).firstOrNull ?? suggested;
}

/// A line of the list: a group's heading, a chain template, or a device (a [FileAsset] or a [PluginEntry]) in a group.
sealed class _Line {
  const _Line();
}

class _Heading extends _Line {
  const _Heading(this.text);
  final String text;
}

class _TemplateLine extends _Line {
  const _TemplateLine(this.template);
  final ChainTemplate template;
}

class _DeviceLine extends _Line {
  const _DeviceLine(this.row, this.group);
  final Object row;
  final String group;
}

/// The browser's body: the title (and where the pick goes), a close button, the search, the filter row (All, Plug-ins,
/// the kinds of effect that have something to list, then the purposes: "For guitar"...) and the list.
///
/// Sorted Suggested, on All with no search: Favourites and Recently used first, then the built-ins by kind, My effects,
/// Plug-ins and Instruments (Instruments first with [instrumentsFirst]), each only when it has something; Name A–Z and
/// Kind are the other sorts ([FxSort]). A purpose lists its chain templates ([ChainTemplates]) first, then
/// its devices. A search ranks an exact name or tag first ("EQ": Plume on top; [DeviceNames.rank]), groups and rows
/// alike. Every device is the same row: a picture in its kind's colour, its name, a line saying what it is, and a
/// star. A project C++ device that isn't built or trusted yet says so in that line. Installed CLAP and VST3 plug-ins
/// ([PluginLibrary]) are rows like the built-ins': instruments with the instruments, effects in Plug-ins (and under a
/// kind their VST3 sub category names); picking one asks for its trust choice the first time and loads its file
/// ([askPluginLoad]).
///
/// The keyboard: typing goes to the search from anywhere in it, the arrows move a highlight over the rows, Enter picks
/// the highlighted row (with none, the best match) and Escape closes it.
class AssetPickerSheet extends StatefulWidget {
  const AssetPickerSheet({super.key, required this.state, required this.kinds, required this.title, this.subtitle,
    this.instruments = true, this.effects = true, this.rackChild = false, this.wide = false,
    this.instrumentsFirst = false});
  final AppState state;
  final Set<AssetKind> kinds;
  final String title;
  final String? subtitle;
  final bool instruments, effects, rackChild;

  /// The panel's layout: the filters in a rail beside the list, and the search focused as it opens.
  final bool wide;

  /// Instruments before the effects: the pick is for a track that has nothing to play it yet.
  final bool instrumentsFirst;

  @override
  State<AssetPickerSheet> createState() => _AssetPickerSheetState();
}

class _AssetPickerSheetState extends State<AssetPickerSheet> {
  final _search = TextEditingController();
  final _searchFocus = FocusNode(debugLabel: 'fx browser search');
  final _scroll = ScrollController();
  final _activeKey = GlobalKey(debugLabel: 'fx browser active row');
  _Filter _filter = const _All();
  FxSort get _sort => FxSort.byName(state.effectRecents.sort);

  /// The highlighted row's index among the pickable lines (keyboard); null: none.
  int? _active;
  String? _loadingKey;

  /// Where the last press on a row went down (a hold opens its menu there).
  Offset? _down;

  AppState get state => widget.state;

  @override
  void initState() {
    super.initState();
    state.refreshNativeCatalog().then((_) {
      if (mounted) setState(() {});
    });
    // The folders are listed on a helper isolate at most once a minute; the last listing shows meanwhile.
    state.plugins.refresh().then((_) {
      _adoptTags();
      if (mounted) setState(() {});
    }, onError: (Object _) {});
    state.filesFavourites.load().then((_) {
      if (mounted) setState(() {});
    });
    state.effectRecents.load().then((_) {
      if (mounted) setState(() {});
    });
    state.pluginTags.load().then((_) {
      _adoptTags();
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _search.dispose();
    _searchFocus.dispose();
    _scroll.dispose();
    super.dispose();
  }

  String get _q => _search.text.trim().toLowerCase();
  DevicePurpose? get _purpose => switch (_filter) { _Purpose(:final purpose) => purpose, _ => null };

  /// How well the search finds [row] (a [FileAsset] or a [PluginEntry]; lower first; null: not at all), within the
  /// chosen purpose (a plug-in has none).
  int? _rank(Object row) {
    if (row is PluginEntry) {
      if (_purpose != null) return null;
      final q = _q;
      if (q.isEmpty) return 0;
      final name = row.name.toLowerCase();
      final tags = _tagsOf(row).map((t) => t.toLowerCase());
      // Only the tags it shows: a format tag the user hid finds it no more.
      return name == q ? 0 : tags.contains(q) ? 1 : name.contains(q) ? 2 : row.description.toLowerCase().contains(q) ||
          tags.any((t) => t.contains(q)) ? 3 : null;
    }
    final a = row as FileAsset;
    final p = _purpose;
    if (p != null && !(a.native != null && DeviceNames.purposesOf(a.native!.id).contains(p))) return null;
    final q = _q;
    if (q.isEmpty) return 0;
    if (a.builtin && a.native != null) {
      // Its own name or common name exactly beats another device's tag ("reverb": Roost before the convolver).
      final key = tagKeyOfBuiltin(a.native!.id);
      // A common name the user hid finds it no more.
      final hidden = {for (final t in state.pluginTags.hiddenOf(key)) t.toLowerCase()};
      final n = DeviceNames.of(a.native!.id);
      if (n != null && (n.name.toLowerCase() == q || (n.plain.toLowerCase() == q && !hidden.contains(q)))) return -1;
      // The user's own tags find it too (an exact one as well as an exact built-in tag).
      final mine = state.pluginTags.userOf(key).map((t) => t.toLowerCase());
      final own = mine.contains(q) ? 0 : mine.any((t) => t.contains(q)) ? 3 : null;
      final found = EffectCatalog.describe(a.native!).rank(q, a.name, except: hidden);
      return found == null ? own : own == null ? found : math.min(found, own);
    }
    return a.name.toLowerCase().contains(q) || a.type.label.toLowerCase().contains(q) ||
        (a.native?.id.toLowerCase().contains(q) ?? false) ? 3 : null;
  }

  /// [list]'s matches, best first (a stable sort: equal ranks keep their order).
  List<Object> _ranked(List<Object> list) {
    final ranked = [for (final (i, a) in list.indexed) if (_rank(a) case final r?) (r, i, a)];
    if (_q.isNotEmpty) ranked.sort((x, y) => x.$1 != y.$1 ? x.$1.compareTo(y.$1) : x.$2.compareTo(y.$2));
    return [for (final (_, _, a) in ranked) a];
  }

  bool get _listsTemplates =>
      widget.effects && !widget.rackChild && widget.kinds.contains(AssetKind.nativeEffect);

  /// The chain templates to list: the chosen purpose's, or on All with a search those it finds; none in a rack's
  /// picker, the instrument picker or the plain list.
  List<ChainTemplate> get _templates {
    if (!_listsTemplates || _filter is _Kind || _filter is _Plugins) return const [];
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

  /// Whether this sheet lists plug-ins at all (not in a rack's slot, which holds built-ins only).
  bool get _listsPlugins => !widget.rackChild && widget.kinds.contains(AssetKind.nativeEffect);

  /// The installed plug-ins this sheet may list.
  List<PluginEntry> get _plugins => _listsPlugins
      ? pluginRows(state.plugins.entries, instruments: widget.instruments, effects: widget.effects)
      : const [];

  /// Moves tags set on a file before it loaded to the plug-ins it held (after a listing, a load or the tags' read).
  void _adoptTags() => state.pluginTags.adopt(state.plugins.entries);

  bool _pluginFavourite(PluginEntry p) => state.filesFavourites.keys.contains(p.key);

  void _setPluginFavourite(PluginEntry p, bool on) {
    final f = state.filesFavourites;
    if (on && f.keys.length >= FilesFavourites.maxKeys) return;
    setState(() => on ? f.keys.add(p.key) : f.keys.remove(p.key));
    f.save().catchError((_) {});
  }

  /// The filter row: All; Plug-ins where plug-ins can be listed (also when none are installed, to say how to add
  /// some); each kind of effect with something in it; each purpose with a device in it (effects only).
  List<_Filter> _filters(List<FileAsset> builtins, List<PluginEntry> plugins) {
    final kinds = {
      for (final a in builtins) _category(a),
      for (final p in plugins) if (p.instrument != true) ?pluginCategory(p),
    };
    final purposes = {
      for (final a in builtins) ...DeviceNames.purposesOf(a.native!.id),
    };
    return [
      const _All(),
      if (_listsPlugins) const _Plugins(),
      for (final c in EffectCategory.values) if (kinds.contains(c)) _Kind(c),
      if (widget.effects)
        for (final p in DevicePurpose.values) if (purposes.contains(p)) _Purpose(p),
    ];
  }

  String _nameOf(Object row) => (row is PluginEntry ? row.name : _title(row as FileAsset).$1).toLowerCase();

  /// [list] by name (case aside).
  List<Object> _byName(List<Object> list) => [...list]..sort((a, b) => _nameOf(a).compareTo(_nameOf(b)));

  List<(String, List<Object>)> _groups(List<FileAsset> builtins, List<PluginEntry> plugins) {
    final native = widget.kinds.contains(AssetKind.nativeEffect);
    final pluginEffects = [for (final p in plugins) if (p.instrument != true) p];
    final sort = _sort;
    // Suggested keeps the search's ranking; the other sorts go by name.
    List<Object> order(List<Object> l) => sort == FxSort.suggested ? _ranked(l) : _byName(_ranked(l));
    switch (_filter) {
      case _Kind(:final category):
        return [(category.label, order([
          for (final a in builtins) if (_category(a) == category) a,
          for (final p in pluginEffects) if (pluginCategory(p) == category) p,
        ]))];
      case _Plugins():
        return [('Plug-ins', order(plugins))];
      case _All() || _Purpose():
        break;
    }
    final instruments = <Object>[
      if (widget.instruments) ...[
        if (native) ...state.builtinAssets.where((a) => a.drag != null && a.isInstrument),
        if (native) ...state.cppAssets.where((a) => a.drag != null && a.isInstrument),
        for (final p in plugins) if (p.instrument == true) p,
      ],
    ];
    final myEffects = <Object>[
      if (widget.effects && !widget.rackChild && native) ...state.cppAssets.where((a) => a.drag != null && !a.isInstrument),
    ];
    if (sort == FxSort.name) {
      final all = _byName(_ranked([...instruments, ...builtins, ...myEffects, ...plugins.where((p) => p.instrument != true)]));
      return [if (all.isNotEmpty) ('A–Z', all)];
    }
    // Kind: plug-in effects join the kind their VST3 category names; the rest stay in Plug-ins.
    final byKind = sort == FxSort.kind;
    final effectGroups = <(String, List<Object>)>[
      for (final c in EffectCategory.values) (c.label, [
        for (final a in builtins) if (_category(a) == c) a,
        if (byKind) for (final p in pluginEffects) if (pluginCategory(p) == c) p,
      ]),
      ('My effects', myEffects),
      // Installed plug-ins: the effects, and the files not loaded yet (either kind).
      ('Plug-ins', [for (final p in pluginEffects) if (!byKind || pluginCategory(p) == null) p]),
    ];
    final instrumentGroup = ('Instruments', instruments);
    final instrumentsFirst = widget.instrumentsFirst || !widget.effects;
    final byId = <String, Object>{
      for (final p in plugins) ?p.componentId: p,
      for (final a in builtins) a.native!.id: a,
    };
    final browsing = _q.isEmpty && !byKind;
    final groups = <(String, List<Object>)>[
      if (browsing) ('Favourites', [
        for (final a in builtins) if (state.isFavourite(a)) a,
        if (widget.instruments)
          for (final a in state.builtinAssets) if (a.drag != null && a.isInstrument && state.isFavourite(a)) a,
        for (final p in plugins) if (_pluginFavourite(p)) p,
      ]),
      if (browsing) ('Recently used', [for (final id in state.effectRecents.ids) ?byId[id]]),
      // Effects first (owner, 2026-12-10), unless the track has nothing to play it yet.
      if (instrumentsFirst) instrumentGroup,
      ...effectGroups,
      if (!instrumentsFirst) instrumentGroup,
    ];
    final shown = [for (final (name, list) in groups) if (order(list) case final l when l.isNotEmpty) (name, l)];
    // Suggested: a search puts the group holding the best match first (the rest keep their order).
    if (_q.isNotEmpty && !byKind) {
      int best((String, List<Object>) g) => _rank(g.$2.first) ?? 99;
      final sorted = [for (final (i, g) in shown.indexed) (best(g), i, g)]
        ..sort((x, y) => x.$1 != y.$1 ? x.$1.compareTo(y.$1) : x.$2.compareTo(y.$2));
      return [for (final (_, _, g) in sorted) g];
    }
    return shown;
  }

  /// The list's lines: the templates, then each group under its heading (a kind or Plug-ins, chosen, has none: the
  /// filter names it).
  List<_Line> _lines(List<ChainTemplate> templates, List<(String, List<Object>)> groups) {
    final headed = _filter is! _Kind && _filter is! _Plugins;
    return [
      if (templates.isNotEmpty) ...[const _Heading('Chain templates'), for (final t in templates) _TemplateLine(t)],
      for (final (name, list) in groups) ...[
        if (headed) _Heading(name),
        for (final row in list) _DeviceLine(row, name),
      ],
    ];
  }

  void _setSort(FxSort v) {
    if (v == _sort) return;
    setState(() {
      state.effectRecents.setSort(v.name);
      _active = null;
    });
    if (_scroll.hasClients) _scroll.jumpTo(0);
  }

  /// The sort (a kit button showing the one in force; its menu offers the three).
  /// The sort, as a compact drop-down (owner, 2026-12-10: "drop downs are a bit better when it has stuff like two to
  /// four choices"): what is in force and a caret; a tap opens the kit menu with the three.
  Widget _sortButton({bool expand = false}) => Builder(builder: (context) {
        final sort = _sort;
        Future<void> open() async {
          final box = context.findRenderObject() as RenderBox?;
          final at = box == null ? Offset.zero : box.localToGlobal(box.size.bottomLeft(Offset.zero));
          final v = await showLongPressMenu<FxSort>(context, at: at, title: 'Sort', layout: MenuLayout.sheetOrPopover,
              actions: [for (final s in FxSort.values) MenuAction(s, s.label, s.icon, checked: s == sort)]);
          if (v != null && mounted) _setSort(v);
        }

        final shape = Corners.shape(Radii.s, extent: kitTarget);
        final field = Material(
          type: MaterialType.transparency,
          child: Ink(
            decoration: ShapeDecoration(shape: shape, color: Neon.ink.withValues(alpha: 0.05)),
            child: InkWell(
              key: const ValueKey('fx-browser-sort'),
              customBorder: shape,
              onTap: open,
              child: SizedBox(
                height: kitTarget,
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: Space.m),
                  child: Row(mainAxisSize: expand ? MainAxisSize.max : MainAxisSize.min, children: [
                    Icon(sort.icon, size: 18, color: Neon.dim),
                    const SizedBox(width: 6),
                    Flexible(
                      fit: expand ? FlexFit.tight : FlexFit.loose,
                      child: AnimatedSwitcher(
                        duration: Motion.fade(Motion.small, Motion.usabilityOf(context)),
                        layoutBuilder: (current, previous) =>
                            Stack(alignment: Alignment.centerLeft, children: [...previous, ?current]),
                        child: Text(sort.short, key: ValueKey(sort), maxLines: 1, overflow: TextOverflow.fade,
                            softWrap: false,
                            style: const TextStyle(fontSize: TypeScale.label, fontWeight: FontWeight.w600)),
                      ),
                    ),
                    const SizedBox(width: 2),
                    const Icon(Icons.expand_more, size: 18, color: Neon.dim),
                  ]),
                ),
              ),
            ),
          ),
        );
        return Semantics(button: true, label: 'Sort: ${sort.label}', child: Tooltip(message: 'Sort', child: field));
      });

  void _setFilter(_Filter f) {
    if (f == _filter) return;
    setState(() {
      _filter = f;
      _active = null;
    });
    if (_scroll.hasClients) _scroll.jumpTo(0);
  }

  void _pickTemplate(ChainTemplate t) =>
      Navigator.of(context).pop(AssetDrag(AssetKind.chainTemplate, t.id, t.name));

  void _pick(FileAsset a) {
    if (a.builtin && a.native != null && !a.isInstrument) state.effectRecents.use(a.native!.id);
    Navigator.of(context).pop(a.drag);
  }

  void _pickLine(_Line l) => switch (l) {
        _TemplateLine(:final template) => _pickTemplate(template),
        _DeviceLine(row: final PluginEntry p) => _pickPlugin(p),
        _DeviceLine(row: final FileAsset a) => _pick(a),
        _ => null,
      };

  /// A plug-in row: its file's trust choice (asked the first time) and load, then the plug-in it names, or for a
  /// file row the first one this picker takes (an effect, else an instrument where the picker lists those); the
  /// file's other plug-ins are listed by name from then on.
  Future<void> _pickPlugin(PluginEntry p) async {
    if (_loadingKey != null) return;
    setState(() => _loadingKey = p.key);
    try {
      final held = await askPluginLoad(context, state, p.file);
      if (held != null) _adoptTags();
      if (held == null || !mounted) return;
      // A plug-in's own row adds that plug-in or nothing; only a file row takes the first that fits.
      final chosen = p.componentId != null
          ? held.where((c) => c.id == p.componentId).firstOrNull
          : (widget.effects ? held.where((c) => !c.instrument).firstOrNull : null) ??
              (widget.instruments ? held.where((c) => c.instrument).firstOrNull : null);
      if (chosen == null) {
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text(p.componentId != null
            ? '${p.name} is no longer in its file.'
            : '${p.name} holds no ${widget.effects ? 'effect' : 'instrument'}.')));
        return;
      }
      if (!chosen.instrument) state.effectRecents.use(chosen.id);
      Navigator.of(context).pop(AssetDrag(AssetKind.nativeEffect, chosen.id, chosen.name.isEmpty ? chosen.id : chosen.name,
          instrument: chosen.instrument));
    } finally {
      if (mounted) setState(() => _loadingKey = null);
    }
  }

  // ---------- keyboard ----------

  List<_Line> _shownLines = const [];
  List<int> get _pickable => [for (final (i, l) in _shownLines.indexed) if (l is! _Heading) i];

  KeyEventResult _key(FocusNode _, KeyEvent e) {
    if (e is! KeyDownEvent && e is! KeyRepeatEvent) return KeyEventResult.ignored;
    final k = e.logicalKey;
    if (k == LogicalKeyboardKey.escape) {
      Navigator.of(context).maybePop();
      return KeyEventResult.handled;
    }
    final pickable = _pickable;
    if (k == LogicalKeyboardKey.arrowDown || k == LogicalKeyboardKey.arrowUp) {
      if (pickable.isEmpty) return KeyEventResult.handled;
      final down = k == LogicalKeyboardKey.arrowDown;
      final at = _active == null ? -1 : pickable.indexOf(_active!);
      final next = at < 0 ? (down ? 0 : pickable.length - 1) : (at + (down ? 1 : -1)).clamp(0, pickable.length - 1);
      setState(() => _active = pickable[next]);
      WidgetsBinding.instance.addPostFrameCallback((_) => _showActive(pickable[next]));
      return KeyEventResult.handled;
    }
    if (k == LogicalKeyboardKey.enter || k == LogicalKeyboardKey.numpadEnter) {
      final i = _active ?? pickable.firstOrNull;
      if (i != null && i < _shownLines.length) _pickLine(_shownLines[i]);
      return KeyEventResult.handled;
    }
    // Type to search: a character typed anywhere in the browser goes to the search.
    final ch = e.character;
    if (!_searchFocus.hasFocus && ch != null && ch.isNotEmpty && ch.codeUnitAt(0) >= 0x20 && ch.codeUnitAt(0) != 0x7f &&
        !HardwareKeyboard.instance.isControlPressed && !HardwareKeyboard.instance.isMetaPressed) {
      _search.value = TextEditingValue(text: _search.text + ch, selection: TextSelection.collapsed(offset: _search.text.length + 1));
      _searchFocus.requestFocus();
      _searched();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  /// Scrolls the highlighted row into view: through its context when it is built, else by its estimated place.
  void _showActive(int index) {
    final c = _activeKey.currentContext;
    if (c != null) {
      Scrollable.ensureVisible(c, alignmentPolicy: ScrollPositionAlignmentPolicy.keepVisibleAtEnd,
          duration: Motion.move(Motion.small, Motion.of(context)));
      Scrollable.ensureVisible(c, alignmentPolicy: ScrollPositionAlignmentPolicy.keepVisibleAtStart,
          duration: Motion.move(Motion.small, Motion.of(context)));
    } else if (_scroll.hasClients) {
      _scroll.jumpTo(math.min(index * kitTarget, _scroll.position.maxScrollExtent));
      WidgetsBinding.instance.addPostFrameCallback((_) {
        final c2 = _activeKey.currentContext;
        if (c2 != null && mounted) Scrollable.ensureVisible(c2, alignment: 0.5);
      });
    }
  }

  void _searched() => setState(() => _active = null);

  // ---------- build ----------

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: state,
        builder: (context, _) {
          final builtins = _builtinEffects;
          final plugins = _plugins;
          final filters = _filters(builtins, plugins);
          // A filter that has nothing left (a plug-in removed meanwhile) goes back to All.
          if (!filters.contains(_filter)) _filter = const _All();
          final lines = _shownLines = _lines(_templates, _groups(builtins, plugins));
          final level = Motion.of(context);
          final list = TweenAnimationBuilder<double>(
            // A filter's list comes in with a short fade and slide (none with motion Off).
            key: ValueKey(_filter.key),
            tween: Tween(begin: 0, end: 1),
            duration: Motion.fade(Motion.panel, level),
            curve: Curves.easeOutCubic,
            builder: (context, t, child) => Opacity(
              opacity: 0.2 + 0.8 * t,
              child: Transform.translate(offset: Offset(level == MotionLevel.full ? 16 * (1 - t) : 0, 0), child: child),
            ),
            child: lines.isEmpty ? _empty(plugins) : _list(lines),
          );
          final body = widget.wide
              ? Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                  SizedBox(width: 188, child: _rail(filters)),
                  Container(width: 1, color: Neon.ink.withValues(alpha: 0.06)),
                  Expanded(child: list),
                ])
              : Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                  Row(children: [
                    // The strip fades out at its end beside the sort, so a chip past it reads as "scroll for more", not as cut off.
                    if (filters.length > 1)
                      Expanded(
                        child: ShaderMask(
                          blendMode: BlendMode.dstIn,
                          shaderCallback: (r) => const LinearGradient(
                            colors: [Colors.white, Colors.white, Colors.transparent],
                            stops: [0, 0.86, 1],
                          ).createShader(r),
                          child: _strip(filters),
                        ),
                      )
                    else
                      const Spacer(),
                    Padding(padding: const EdgeInsets.only(left: Space.xs, right: Space.l), child: _sortButton()),
                  ]),
                  Expanded(child: list),
                ]);
          // A scope, so a search that loses the keyboard (a click elsewhere) leaves it here and typing still searches.
          return FocusScope(
            onKeyEvent: _key,
            child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
              _header(),
              Padding(
                padding: const EdgeInsets.fromLTRB(Space.l, 0, Space.l, Space.s),
                child: _searchField(),
              ),
              Expanded(child: body),
            ]),
          );
        },
      );

  Widget _header() => Padding(
        padding: EdgeInsets.fromLTRB(Space.l, widget.wide ? Space.s : 0, Space.xs, Space.xs),
        child: Row(children: [
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
              Text(widget.title, style: const TextStyle(fontSize: TypeScale.title, fontWeight: FontWeight.w700)),
              if (widget.subtitle != null)
                Text(widget.subtitle!, key: const ValueKey('fx-browser-subtitle'),
                    style: const TextStyle(fontSize: TypeScale.label, color: Neon.dim)),
            ]),
          ),
          KitIconButton(icon: Icons.close, tooltip: 'Close', onPressed: () => Navigator.of(context).maybePop()),
        ]),
      );

  Widget _searchField() {
    final line = BorderSide(color: Neon.line);
    final focused = BorderSide(color: Roles.accent.withValues(alpha: 0.7));
    return SizedBox(
      height: kitTarget,
      child: TextField(
        key: const ValueKey('fx-browser-search'),
        controller: _search,
        focusNode: _searchFocus,
        autofocus: widget.wide,
        textInputAction: TextInputAction.search,
        style: const TextStyle(fontSize: TypeScale.body),
        decoration: InputDecoration(
          hintText: widget.effects ? 'Search by name or what it does' : 'Search instruments',
          hintStyle: const TextStyle(color: Neon.dim, fontSize: TypeScale.body),
          prefixIcon: const Icon(Icons.search, size: 20, color: Neon.dim),
          suffixIcon: _search.text.isEmpty
              ? null
              : KitIconButton(
                  key: const ValueKey('fx-browser-search-clear'),
                  icon: Icons.backspace_outlined,
                  tooltip: 'Clear the search',
                  color: Neon.dim,
                  onPressed: () {
                    _search.clear();
                    _searched();
                  },
                ),
          filled: true,
          fillColor: Neon.ink.withValues(alpha: 0.04),
          contentPadding: const EdgeInsets.symmetric(vertical: 14),
          enabledBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(Radii.s), borderSide: line),
          border: OutlineInputBorder(borderRadius: BorderRadius.circular(Radii.s), borderSide: line),
          focusedBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(Radii.s), borderSide: focused),
        ),
        onChanged: (_) => _searched(),
      ),
    );
  }

  // ---------- filters ----------

  /// The phone's filter row: one line that scrolls sideways, fading at its edges.
  Widget _strip(List<_Filter> filters) => SizedBox(
        height: kitTarget,
        child: ShaderMask(
          shaderCallback: (r) => const LinearGradient(
            colors: [Colors.transparent, Colors.black, Colors.black, Colors.transparent],
            stops: [0, 0.03, 0.95, 1],
          ).createShader(r),
          blendMode: BlendMode.dstIn,
          child: ListView(
            key: const ValueKey('fx-browser-tabs'),
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(horizontal: Space.m),
            children: [
              for (final (i, f) in filters.indexed) ...[
                if (f is _Purpose && filters[i - 1] is! _Purpose) _divider(vertical: true),
                _tab(f, rail: false),
              ],
            ],
          ),
        ),
      );

  /// The panel's filter rail: one tab per line, the purposes under a line.
  Widget _rail(List<_Filter> filters) => ListView(
        key: const ValueKey('fx-browser-tabs'),
        padding: const EdgeInsets.fromLTRB(Space.s, Space.xs, Space.s, Space.l),
        children: [
          _sortButton(expand: true),
          _divider(vertical: false),
          for (final (i, f) in filters.indexed) ...[
            if (f is _Purpose && filters[i - 1] is! _Purpose) _divider(vertical: false),
            _tab(f, rail: true),
          ],
        ],
      );

  Widget _divider({required bool vertical}) => vertical
      ? Center(child: Container(width: 1, height: 20, margin: const EdgeInsets.symmetric(horizontal: Space.s),
          color: Neon.line))
      : Container(height: 1, margin: const EdgeInsets.symmetric(horizontal: Space.s, vertical: Space.s),
          color: Neon.line);

  /// A filter tab (the kit mockup's .tab): a 48 dp target around a cut-corner pill, the chosen one in the accent.
  Widget _tab(_Filter f, {required bool rail}) {
    final (label, icon, color) = switch (f) {
      _All() => ('All', Icons.apps, Neon.text),
      _Plugins() => ('Plug-ins', Icons.extension_outlined, Neon.green),
      _Kind(:final category) => (category.label, category.icon, category.color),
      _Purpose(:final purpose) => ('For ${purpose.label.toLowerCase()}', null, Neon.dim),
    };
    final on = f == _filter;
    final level = Motion.usabilityOf(context);
    final pill = AnimatedContainer(
      duration: Motion.fade(Motion.standard, level),
      height: 36,
      padding: const EdgeInsets.symmetric(horizontal: Space.m),
      decoration: ShapeDecoration(
        color: on ? Roles.accent.withValues(alpha: 0.18) : Colors.transparent,
        shape: Corners.shape(Radii.s, extent: 36,
            side: BorderSide(color: on ? Roles.accent.withValues(alpha: 0.55) : Colors.transparent)),
      ),
      child: Row(mainAxisSize: rail ? MainAxisSize.max : MainAxisSize.min, children: [
        if (icon != null) ...[
          Icon(icon, size: 16, color: on ? Roles.accent : color),
          const SizedBox(width: Space.s),
        ],
        rail
            ? Expanded(child: Text(label, style: _tabText(on)))
            : Text(label, style: _tabText(on)),
      ]),
    );
    return Semantics(
      selected: on,
      button: true,
      child: InkWell(
        key: ValueKey(f.key),
        customBorder: Corners.shape(Radii.s, extent: kitTarget),
        onTap: () => _setFilter(on && f is _Purpose ? const _All() : f),
        child: Container(
          constraints: const BoxConstraints(minHeight: kitTarget, minWidth: kitTarget),
          padding: EdgeInsets.symmetric(horizontal: rail ? 0 : 2),
          alignment: Alignment.center,
          child: pill,
        ),
      ),
    );
  }

  TextStyle _tabText(bool on) =>
      TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: on ? Roles.accent : Neon.dim);

  // ---------- the list ----------

  Widget _list(List<_Line> lines) => ListView.builder(
        key: const ValueKey('fx-browser-list'),
        controller: _scroll,
        padding: const EdgeInsets.fromLTRB(Space.s, 0, Space.s, Space.l),
        itemCount: lines.length,
        itemBuilder: (context, i) {
          final active = i == _active;
          final row = switch (lines[i]) {
            _Heading(:final text) => _heading(text),
            _TemplateLine(:final template) => _templateRow(template, active),
            _DeviceLine(row: final PluginEntry p, :final group) => _pluginRow(p, group, active),
            _DeviceLine(row: final FileAsset a, :final group) => _assetRow(a, group, active),
            _DeviceLine() => const SizedBox.shrink(),
          };
          return active ? KeyedSubtree(key: _activeKey, child: row) : row;
        },
      );

  Widget _heading(String text) => Padding(
        padding: const EdgeInsets.fromLTRB(Space.s, Space.m, Space.s, Space.xs),
        child: KitHeading(text),
      );

  /// The empty list: what goes here and how to fill it, beside the perched crow.
  Widget _empty(List<PluginEntry> plugins) {
    final searching = _q.isNotEmpty;
    final String text;
    Widget? action;
    if (searching) {
      final narrowed = _filter is! _All;
      text = narrowed
          ? 'Nothing here matches "${_search.text.trim()}". Search everything instead.'
          : 'Nothing matches "${_search.text.trim()}". Try another word, or what it does: "warm", "wide", "punch".';
      action = KitButton(
        key: const ValueKey('fx-browser-empty-action'),
        label: narrowed ? 'Search everything' : 'Clear the search',
        onPressed: () {
          if (narrowed) {
            _setFilter(const _All());
          } else {
            _search.clear();
            _searched();
          }
        },
      );
    } else if (_filter is _Plugins) {
      text = 'No plug-ins found. C.A.W lists the CLAP and VST3 plug-ins in this device\'s plug-in folders; '
          'add one there, then look again.';
      action = KitButton(
        key: const ValueKey('fx-browser-plugins-rescan'),
        label: 'Look again',
        icon: Icons.refresh,
        onPressed: () => state.plugins.refresh(force: true).then((_) {
          if (mounted) setState(() {});
        }, onError: (Object _) {}),
      );
    } else if (_purpose != null) {
      text = 'Nothing for ${_purpose!.label.toLowerCase()} here yet.';
    } else {
      text = 'Nothing to add here yet.';
    }
    return SingleChildScrollView(
      key: const ValueKey('fx-browser-empty'),
      padding: const EdgeInsets.symmetric(horizontal: Space.l, vertical: Space.xl),
      child: CrowEmptyState(
        text: text,
        crowSize: 40,
        action: action == null ? null : Padding(padding: const EdgeInsets.only(top: Space.m), child: action),
      ),
    );
  }

  /// One row, the same for every device (the kit's menu row with a picture): the [color]ed picture with [icon], the
  /// [name] (wrapping rather than cut) with [badge] beside it, the [line] under it saying what it is (none when the name says it), and [trailing].
  Widget _row({required Key key, required bool active, required VoidCallback onTap, required IconData icon,
      required Color color, required String name, String? line, Color? lineColor, Widget? badge,
      List<String> tags = const [], bool outlined = false, Widget? trailing, ValueChanged<Offset>? onMenu}) {
    final level = Motion.usabilityOf(context);
    return AnimatedContainer(
      duration: Motion.fade(Motion.small, level),
      decoration: ShapeDecoration(
        color: active ? Neon.ink.withValues(alpha: 0.08) : Colors.transparent,
        shape: Corners.shape(Radii.s, extent: kitTarget,
            side: BorderSide(color: active ? Roles.selection.withValues(alpha: 0.6) : Colors.transparent)),
      ),
      child: InkWell(
        key: key,
        customBorder: Corners.shape(Radii.s, extent: kitTarget),
        onTap: onTap,
        onTapDown: onMenu == null ? null : (d) => _down = d.globalPosition,
        onLongPress: onMenu == null ? null : () => onMenu(_down ?? Offset.zero),
        onSecondaryTapUp: onMenu == null ? null : (d) => onMenu(d.globalPosition),
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: kitTarget + 8),
          child: Row(children: [
            const SizedBox(width: Space.s),
            Container(
              width: 32, height: 32,
              decoration: outlined
                  ? ShapeDecoration(shape: Corners.shape(8, extent: 32, side: BorderSide(color: color)))
                  : ShapeDecoration(
                      shape: Corners.shape(8, extent: 32),
                      gradient: LinearGradient(begin: Alignment.topLeft, end: Alignment.bottomRight,
                          colors: Neon.ramp([color.withValues(alpha: 0.85), color.withValues(alpha: 0.4)]))),
              child: Icon(icon, size: 18, color: outlined ? color : Neon.bg)),
            const SizedBox(width: Space.m),
            Expanded(
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: Space.xs),
                child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Wrap(crossAxisAlignment: WrapCrossAlignment.center, spacing: 6, children: [
                    Text(name, style: TextStyle(fontSize: widget.wide ? 13 : TypeScale.body, fontWeight: FontWeight.w600)),
                    for (final t in tags.take(3)) _TagChip(t),
                    if (tags.length > 3) _TagChip('+${tags.length - 3}'),
                    ?badge,
                  ]),
                  if (line != null) Text(line, style: TextStyle(fontSize: TypeScale.label, color: lineColor ?? Neon.dim)),
                ]),
              ),
            ),
            trailing ?? const SizedBox(width: Space.s),
          ]),
        ),
      ),
    );
  }

  /// The star that puts a device in Favourites.
  Widget _star(String id, bool fav, ValueChanged<bool> set) => KitIconButton(
        key: ValueKey('fx-fav-$id'),
        tooltip: fav ? 'Remove from favourites' : 'Add to favourites',
        icon: fav ? Icons.star : Icons.star_border,
        color: fav ? Neon.yellow : Neon.dim,
        onPressed: () => set(!fav),
      );

  /// A chain template: its name and the devices it adds, in order.
  Widget _templateRow(ChainTemplate t, bool active) => _row(
        key: ValueKey('fx-template-${t.id}'),
        active: active,
        onTap: () => _pickTemplate(t),
        icon: Icons.linear_scale,
        color: Neon.yellow,
        outlined: true,
        name: t.name,
        line: [for (final s in t.steps) DeviceNames.name(s.componentId, s.componentId)].join(' → '),
      );

  /// The key [row]'s tags are kept under and the tags it comes with (a built-in's common name, a plug-in's format
  /// tags); null for a row without tags (a project's C++ device).
  (String, List<String>)? _tagSource(Object row) {
    if (row is PluginEntry) return (tagKeyOfPlugin(row), pluginFormatTags(row));
    final a = row as FileAsset;
    if (!a.builtin || a.native == null) return null;
    final (_, plain) = _title(a);
    return (tagKeyOfBuiltin(a.native!.id), [?plain]);
  }

  /// The tags [row] shows: those it comes with that the user hasn't hidden, then the user's own.
  List<String> _tagsOf(Object row) {
    final s = _tagSource(row);
    return s == null ? const [] : state.pluginTags.shown(s.$1, s.$2);
  }

  /// A row's hold or right-click menu: its star, and "Edit tags…".
  Future<void> _rowMenu(Object row, String name, Offset at, {required bool fav, required ValueChanged<bool> setFav}) async {
    final v = await showLongPressMenu<String>(context, at: at, title: name, layout: MenuLayout.sheetOrPopover, actions: [
      MenuAction('fav', fav ? 'Remove from favourites' : 'Add to favourites', fav ? Icons.star : Icons.star_border),
      const MenuAction('tags', 'Edit tags…', Icons.sell_outlined),
    ]);
    if (!mounted || v == null) return;
    if (v == 'fav') return setFav(!fav);
    final (key, own) = _tagSource(row)!;
    await showTagEditor(context, tags: state.pluginTags, tagKey: key, name: name, own: own);
    if (mounted) setState(() {});
  }

  /// A built-in's own name ("Bittern") and its common name as a tag ("Pipe organ"; owner, 2026-12-10: "the actual
  /// title shouldn't say bittern- pipe organ, it should just say bittern"); search finds it by every tag.
  (String, String?) _title(FileAsset a) {
    final n = a.builtin && a.native != null ? DeviceNames.of(a.native!.id) : null;
    if (n == null) return (a.name, null);
    return (n.name, n.plain.toLowerCase() == n.name.toLowerCase() ? null : n.plain);
  }

  /// A built-in device or a project C++ one.
  Widget _assetRow(FileAsset a, String group, bool active) {
    final (title, _) = _title(a);
    final fav = state.isFavourite(a);
    void setFav(bool on) => setState(() => state.setFavourite(a, on));
    final star = a.builtin ? _star(a.native!.id, fav, setFav) : null;
    final tags = _tagsOf(a);
    final menu = a.builtin && a.native != null
        ? (Offset at) => _rowMenu(a, title, at, fav: fav, setFav: setFav)
        : null;
    if (a.builtin && a.native != null && !a.isInstrument) {
      final e = EffectCatalog.describe(a.native!);
      return _row(
        key: ValueKey('fx-browser-$group-${a.native!.id}'),
        active: active,
        onTap: () => _pick(a),
        icon: e.icon,
        color: e.category.color,
        name: title,
        tags: tags,
        onMenu: menu,
        line: e.description,
        badge: a.native!.isAutoStacc ? const AutoStaccBadge(small: true) : null,
        trailing: star,
      );
    }
    final status = a.type == FileAssetType.cppComponent ? state.cppStatus(a.cpp!) : null;
    // A built-in instrument's name says what it is ("Rook · Drums") and its group that it is one: no line under it.
    final what = a.builtin ? null : (a.isInstrument ? 'C++ instrument' : 'C++ effect');
    return _row(
      key: ValueKey('fx-browser-$group-${a.builtin ? a.native!.id : a.key}'),
      active: active,
      onTap: () => _pick(a),
      icon: a.isInstrument ? Icons.piano : Icons.memory,
      color: a.builtin ? Neon.blue : assetColor(a.type),
      name: title,
      tags: tags,
      onMenu: menu,
      line: status == null ? what : '$what · $status',
      lineColor: status == null ? null : Roles.warning,
      trailing: star,
    );
  }

  /// An installed plug-in, drawn as a built-in is: its picture, name, what it is ("CLAP effect") and a star.
  // One plug-in shipped in several formats is one row per format for now; a format picker would go beside the star.
  Widget _pluginRow(PluginEntry p, String group, bool active) {
    final category = pluginCategory(p);
    final color = category?.color ?? (p.instrument == true ? Neon.blue : Neon.green);
    final icon = category?.icon ?? (p.instrument == true ? Icons.piano : Icons.extension_outlined);
    final loading = _loadingKey == p.key;
    return _row(
      key: ValueKey('fx-browser-$group-${p.key}'),
      active: active,
      onTap: () => _pickPlugin(p),
      icon: icon,
      color: color,
      name: p.name,
      tags: _tagsOf(p),
      onMenu: (at) => _rowMenu(p, p.name, at, fav: _pluginFavourite(p), setFav: (on) => _setPluginFavourite(p, on)),
      line: p.description,
      trailing: AnimatedSwitcher(
        duration: Motion.fade(Motion.small, Motion.usabilityOf(context)),
        child: loading
            ? const SizedBox.square(key: ValueKey('loading'), dimension: kitTarget, child: Center(child: CrowLoader()))
            : _star(p.key, _pluginFavourite(p), (on) => _setPluginFavourite(p, on)),
      ),
    );
  }
}

/// A small tag on a row (the kit mockup's .chip-ro): a device's common name, a plug-in's format tag, the user's own.
class _TagChip extends StatelessWidget {
  const _TagChip(this.text);
  final String text;

  @override
  Widget build(BuildContext context) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
        decoration: ShapeDecoration(shape: Corners.shape(Radii.s, extent: 18, side: BorderSide(color: Neon.line))),
        child: Text(text, style: const TextStyle(fontSize: TypeScale.caption, color: Neon.dim)),
      );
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
