// Opens a device's editor: full screen with tabs on a phone, a floating glass window on wide screens; the shared frame of every editor.
import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../model/app_state.dart';
import '../../model/arrange_fx.dart';
import '../../model/device_target.dart';
import '../../model/mod_matrix.dart';
import '../../model/project.dart';
import '../arrange/track_color.dart';
import '../glass.dart';
import '../motion.dart';
import '../theme.dart';
import '../tokens.dart';
import 'device_registry.dart';
import 'device_scope.dart';
import 'kit/hero.dart' show MotionTouch;
import 'kit/param_watch.dart';
import 'kit/key_param.dart';
import 'sidechain_bar.dart';
import 'variant_bar.dart';
import 'kit/device_style.dart';
import 'kit/feel.dart';
import '../page_closer.dart';
import '../panel_motion.dart';
import 'kit/presets.dart';
import 'kit/device_footer.dart';
import 'kit/device_header.dart';
import 'visuals/mod_routing.dart';
import 'visuals/mod_sheet.dart';

export 'kit/preset_browser.dart' show DevicePresetChip, showPresetBrowser;

/// True when [size] gets the floating window instead of the full-screen page.
bool deviceEditorWindowed(Size size) => size.width >= 720 && size.height >= 520;

/// The hook the FX stack calls: opens the editor of [layer]'s device [index] (`DeviceTarget.instrumentSlot`, -1,
/// for its instrument). A phone gets a full-screen page (Back returns); a wide screen a floating window.
Future<void> openDeviceEditor(BuildContext context, AppState state, LayerDoc layer, int index) {
  final target = DeviceTarget(state, layer.id, index);
  if (target.use == null) return Future.value();
  final level = Motion.of(context);
  if (deviceEditorWindowed(MediaQuery.sizeOf(context))) {
    return showGeneralDialog<void>(
      context: context,
      routeSettings: closablePage,
      barrierDismissible: true,
      barrierLabel: 'Close the device',
      barrierColor: Colors.black.withValues(alpha: 0.25),
      transitionDuration: Motion.fade(Motion.standard, level),
      // In and out with the theme's entrance and exit kinds (Esc, a tap outside and × all run the exit).
      transitionBuilder: (context, a, _, child) => popupTransition(context, a, child),
      pageBuilder: (context, _, _) => _DeviceWindow(target: target),
    );
  }
  // A page that comes in and goes out as the theme's pages do (panelRoute), whether closed by Back, Esc or ←.
  final page = panelRoute<void>(context, (context) => GlassPage(child: Scaffold(
      backgroundColor: Colors.transparent,
      body: SafeArea(child: DeviceEditor(target: target, onClose: () => Navigator.of(context).maybePop())),
    )));
  _devicePages.add(page);
  return Navigator.of(context).push(page).whenComplete(() => _devicePages.remove(page));
}

/// The full-screen device pages open now (a phone's; the wide screens' floating window is not one).
final _devicePages = <Route<void>>{};

/// Closes the full-screen device page (and any sheet or menu open over it) with its exit animation, so what is
/// behind it shows: Automate from a phone's device page goes to the lane it opened. False, closing nothing, when no
/// such page is open (a wide screen's window stays, as a panel beside the arrangement).
bool closeDevicePage() {
  final open = [for (final r in _devicePages) if (r.isActive && r.navigator != null) r];
  if (open.isEmpty) return false;
  var passed = false;
  open.first.navigator!.popUntil((r) {
    if (passed) return true;
    if (open.contains(r)) passed = true;
    return false;
  });
  return true;
}

/// The floating window on wide screens: drag its header to move it.
class _DeviceWindow extends StatefulWidget {
  const _DeviceWindow({required this.target});
  final DeviceTarget target;

  @override
  State<_DeviceWindow> createState() => _DeviceWindowState();
}

class _DeviceWindowState extends State<_DeviceWindow> {
  Offset _offset = Offset.zero;

  @override
  Widget build(BuildContext context) {
    final screen = MediaQuery.sizeOf(context);
    final size = Size(math.min(1120, screen.width * 0.86), math.min(780, screen.height * 0.86));
    return Stack(children: [
      Positioned(
        left: (screen.width - size.width) / 2 + _offset.dx,
        top: (screen.height - size.height) / 2 + _offset.dy,
        width: size.width,
        height: size.height,
        child: Material(type: MaterialType.transparency, child: DecoratedBox(
          decoration: BoxDecoration(borderRadius: BorderRadius.circular(Radii.l),
            boxShadow: [BoxShadow(color: Colors.black.withValues(alpha: 0.5), blurRadius: 30)]),
          child: GlassOverlay(radius: Radii.l, child: DeviceEditor(
            target: widget.target,
            onClose: () => Navigator.of(context).maybePop(),
            onHeaderDrag: (d) => setState(() {
              final max = Offset((screen.width - size.width) / 2 + size.width - 80, (screen.height - size.height) / 2);
              _offset = Offset((_offset.dx + d.dx).clamp(-max.dx, max.dx), (_offset.dy + d.dy).clamp(-max.dy, max.dy + size.height - 60));
            }),
          )),
        )),
      ),
    ]);
  }
}

/// A device's editor: the faceplate header (the family's badge, name, track, preset browser, A/B compare, bypass,
/// close), its tabs, the mod source strip when
/// the device has a mod matrix, and the selected tab. It reads the device afresh on every change (live edits,
/// undo), and says so when the device is gone.
class DeviceEditor extends StatefulWidget {
  const DeviceEditor({super.key, required this.target, required this.onClose, this.onHeaderDrag});
  final DeviceTarget target;
  final VoidCallback onClose;
  final ValueChanged<Offset>? onHeaderDrag;

  @override
  State<DeviceEditor> createState() => _DeviceEditorState();
}

class _DeviceEditorState extends State<DeviceEditor> {
  int _tab = 0;
  final _dragging = ValueNotifier<ModSource?>(null);
  final _focus = ValueNotifier<ModSource>(ModSource.env1);
  final _assigning = ValueNotifier<ModSource?>(null);
  final _selected = ValueNotifier<int?>(null);

  DeviceTarget get t => widget.target;
  AppState get s => t.state;

  // Play-ahead: the page open keeps its device near the playhead (API 52: a track ahead alone stays ahead, the
  // device's edits landing within tens of ms); a device the engine doesn't run holds the track live as before. The
  // master is no track.
  void _holdIntent() {
    final l = t.layer, use = t.use;
    final int? index = l == null || use == null
        ? null
        : t.isInstrument
            ? (s.componentPlayable(use.id) ? ProjectDoc.instrumentIndex : null)
            : s.engineComponentIndex(l, t.slot);
    if (index == null) {
      s.aheadIntent.holdDevice(this, null, 0);
      s.aheadIntent.holdSet(this, {t.layerId});
    } else {
      s.aheadIntent.holdSet(this, const {});
      s.aheadIntent.holdDevice(this, t.layerId, index);
    }
  }

  @override
  void initState() {
    super.initState();
    _holdIntent();
  }

  @override
  void didUpdateWidget(DeviceEditor old) {
    super.didUpdateWidget(old);
    if (old.target.layerId != t.layerId || old.target.slot != t.slot) _holdIntent();
  }

  @override
  void dispose() {
    s.aheadIntent.release(this);
    _dragging.dispose();
    _focus.dispose();
    _assigning.dispose();
    _selected.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    s.componentCatalog.refreshIfStale();
    // Rebuilt by a value it shows, not by a knob step of a value only that knob shows (param_watch.dart).
    // A finger or button down on it lets its motion move with the song stopped (MotionClock).
    return MotionTouch(child: ParamWatch(target: t, page: true, also: Listenable.merge([s, s.componentCatalog]),
        builder: _build));
  }

  Widget _build(BuildContext context) {
    // A device added or removed before this one moves its engine index: the hold follows it (a no-op when unchanged).
    _holdIntent();
    final use = t.use, layer = t.layer;
    if (use == null || layer == null) {
      return _frame(context, title: 'Device', color: Neon.dim, body: const Center(child: Text(
        'This device is no longer on the track.', style: TextStyle(color: Neon.dim))));
    }
    final info = t.info;
    final entry = DeviceEditors.of(use.id, info);
    if (entry.presets.isNotEmpty) DevicePresets.register(use.id, entry.presets);
    final style = entry.family == null ? null : deviceStyle(entry.family!);
    final color = entry.accent ?? style?.primary ?? trackColor(s, layer);
    if (info == null) {
      return _frame(context, title: t.label, color: color, style: style, body: Center(child: Text(
        s.engine == null ? 'Controls appear when the engine runs' : 'Loading controls…',
        style: const TextStyle(color: Neon.dim))));
    }
    final sections = entry.sections(t);
    final tab = _tab.clamp(0, sections.length - 1);
    final matrix = ModMatrix(t);
    final hasMatrix = matrix.slotCount > 0;
    final modTab = sections.indexWhere((x) => x.showsSources || x.id == 'mod');
    return DeviceScope(
      target: t,
      matrix: hasMatrix ? matrix : null,
      dragging: _dragging,
      accent: color,
      secondary: style?.secondary ?? color,
      focusSource: _focus,
      assigning: hasMatrix ? _assigning : null,
      selectedSlot: _selected,
      openSource: modTab < 0 ? null : (src) {
        _focus.value = src;
        setState(() => _tab = modTab);
      },
      child: Builder(builder: (context) => _frame(context, title: t.label, color: color, style: style, bypass: true,
        tabs: sections.length > 1 ? sections : null, tab: tab, stripAtBottom: sections[tab].stripAtBottom,
        strip: hasMatrix ? Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          const ModSourceStrip(),
          const ModAssignBanner(),
        ]) : null,
        body: AnimatedSwitcher(
          duration: Motion.fade(Motion.standard, Motion.of(context)),
          child: KeyedSubtree(key: ValueKey('device-page-${sections[tab].id}'), child: sections[tab].builder(context)),
        ),
      )),
    );
  }

  Widget _frame(BuildContext context, {required String title, required Color color, required Widget body,
      DeviceStyle? style, bool bypass = false, List<DeviceSection>? tabs, int tab = 0, Widget? strip,
      bool stripAtBottom = false}) {
    final layer = t.layer;
    final second = style?.secondary ?? color;
    final close = IconButton(key: const ValueKey('device-close'), tooltip: 'Close', iconSize: 20,
        onPressed: widget.onClose,
        icon: Icon(widget.onHeaderDrag == null ? Icons.arrow_back : Icons.close));
    // The device shell's header (power, name, preset bar, A/B, ear, ⋯); a device not loaded yet gets its name only.
    final header = bypass
        ? DeviceHeader(target: t, color: color, style: style, leading: close, subtitle: layer?.name, shortcuts: true,
            onDrag: widget.onHeaderDrag, wideAt: 600)
        : GestureDetector(
            behavior: HitTestBehavior.opaque,
            onPanUpdate: widget.onHeaderDrag == null ? null : (d) => widget.onHeaderDrag!(d.delta),
            child: SizedBox(height: 48, child: Row(children: [
              close,
              const SizedBox(width: 4),
              Expanded(child: Text(title, maxLines: 1, overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 13, fontWeight: FontWeight.w800, color: color))),
            ])));
    return DeviceFingers.counter(child: DeviceKeyArea(label: '$title device', child: Column(key: const ValueKey('device-editor'), crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      header,
      Container(height: 2, decoration: BoxDecoration(gradient: LinearGradient(colors: Neon.ramp([
        color.withValues(alpha: 0.0), color.withValues(alpha: 0.8), second.withValues(alpha: 0.8), second.withValues(alpha: 0.0)])))),
      if (bypass) VariantBar(target: t, color: color),
      if (bypass) SidechainBar(target: t, color: color),
      if (tabs != null) SizedBox(height: 34, child: Row(children: [
        for (var i = 0; i < tabs.length; i++)
          Expanded(child: _Tab(section: tabs[i], selected: i == tab, color: color, onTap: () => setState(() => _tab = i))),
      ])),
      Container(height: 1, color: Neon.ink.withValues(alpha: 0.06)),
      if (!stripAtBottom) ?strip,
      Expanded(child: AnimatedOpacity(
        duration: Motion.fade(Motion.small, Motion.of(context)),
        opacity: t.bypass ? 0.55 : 1,
        child: body)),
      if (stripAtBottom && strip != null) DecoratedBox(
        key: const ValueKey('device-strip-bottom'),
        decoration: BoxDecoration(border: Border(top: BorderSide(color: Neon.ink.withValues(alpha: 0.06)))),
        child: strip),
      if (bypass) const DeviceFooter(),
    ])));
  }
}

class _Tab extends StatelessWidget {
  const _Tab({required this.section, required this.selected, required this.color, required this.onTap});
  final DeviceSection section;
  final bool selected;
  final Color color;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => Semantics(
    selected: selected,
    button: true,
    child: InkWell(
      key: ValueKey('device-tab-${section.id}'),
      onTap: () {
        Motion.tick();
        onTap();
      },
      child: AnimatedContainer(
        duration: Motion.fade(Motion.small, Motion.of(context)),
        decoration: BoxDecoration(border: Border(bottom: BorderSide(color: selected ? color : Colors.transparent, width: 2))),
        alignment: Alignment.center,
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          Icon(section.icon, size: 15, color: selected ? color : Neon.dim),
          const SizedBox(width: 4),
          Flexible(child: Text(section.label, maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(
            fontSize: 11, letterSpacing: 0.8, fontWeight: FontWeight.w800, color: selected ? Neon.text : Neon.dim))),
        ]),
      ),
    ),
  );
}
