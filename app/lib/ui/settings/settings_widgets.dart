// Settings' building blocks on the control kit: a group's glass card that folds (#244; 2026-12-10), a row that a search can scroll to and flash, and its switch, segmented, choice-field, value-field and action forms (48 dp targets).
import 'package:flutter/material.dart';

import '../../model/settings.dart';
import '../kit/controls.dart';
import '../haptics.dart';
import '../motion.dart';
import '../theme.dart';
import '../tokens.dart';
import '../widgets.dart';
import 'settings_registry.dart';

/// The setting a search jumped to: its row scrolls into view and flashes once.
class SettingsHighlight extends InheritedWidget {
  const SettingsHighlight({super.key, required this.id, this.flashed, required super.child});
  final String? id;

  /// The ids that have flashed on this visit (the section body's), so a row rebuilt by its group folding and
  /// opening again doesn't flash twice.
  final Set<String>? flashed;

  static String? of(BuildContext context) => context.dependOnInheritedWidgetOfExactType<SettingsHighlight>()?.id;

  /// Whether [id]'s row should flash now; true once per visit (and every time with no [flashed] to remember it).
  static bool takeFlash(BuildContext context, String id) {
    final h = context.getInheritedWidgetOfExactType<SettingsHighlight>();
    if (h == null || h.id != id) return false;
    return h.flashed?.add(id) ?? true;
  }

  @override
  bool updateShouldNotify(SettingsHighlight old) => old.id != id;
}

/// One setting's row, keyed by its registry [id] (`setting-<id>`). When it is the highlighted one it scrolls into
/// view and its background flashes the section's colour for a moment.
class SettingRow extends StatefulWidget {
  SettingRow({required this.id, required this.child}) : super(key: ValueKey('setting-$id'));
  final String id;
  final Widget child;

  @override
  State<SettingRow> createState() => _SettingRowState();
}

class _SettingRowState extends State<SettingRow> with SingleTickerProviderStateMixin {
  late final AnimationController _flash = AnimationController(vsync: this, duration: const Duration(milliseconds: 1400));
  String? _shown;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final id = SettingsHighlight.of(context);
    if (id == widget.id && _shown != id && SettingsHighlight.takeFlash(context, id!)) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        final level = Motion.of(context);
        Scrollable.ensureVisible(context, alignment: 0.25, duration: Motion.move(Motion.panel, level));
        _flash.forward(from: 0);
      });
    }
    _shown = id;
  }

  @override
  void dispose() {
    _flash.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final color = settingEntry(widget.id)?.section.color ?? Neon.green;
    return AnimatedBuilder(
      animation: _flash,
      child: widget.child,
      builder: (context, child) {
        // Up quickly, then fading: a pulse, not a blink.
        final t = _flash.value;
        final a = _flash.isAnimating ? (t < 0.15 ? t / 0.15 : 1 - (t - 0.15) / 0.85) * 0.28 : 0.0;
        return DecoratedBox(
          decoration: BoxDecoration(
            color: color.withValues(alpha: a),
            borderRadius: BorderRadius.circular(10),
            border: a > 0 ? Border.all(color: color.withValues(alpha: a * 2.4)) : null,
          ),
          // The row's ink paints over the flash, not under it.
          child: Material(type: MaterialType.transparency, child: child),
        );
      },
    );
  }
}

String _title(String id) => settingEntry(id)?.title ?? id;
String _description(String id) => settingEntry(id)?.description ?? '';

/// A row's side padding inside its card.
const _rowPad = EdgeInsets.symmetric(horizontal: Space.s);

/// The widest a value field grows on a wide page (the kit mockup's fields sit in a grid, not across a desktop).
const double settingFieldMaxWidth = 360;

/// A dim line under a control: what it does or what its value means now.
Widget _under(String text, {double left = 0}) => text.isEmpty
    ? const SizedBox.shrink()
    : Padding(
        padding: EdgeInsets.only(left: left, top: Space.xs),
        child: Text(text, style: const TextStyle(fontSize: TypeScale.label, color: Neon.dim)),
      );

/// The icon column of a row whose control sits under its title (a value field, segments).
const double _iconInset = 20 + Space.m;

/// A setting with a switch (the kit's [KitSwitch]): the whole 48 dp row toggles it; left and right arrows turn it
/// off and on ([SettingsKeyArea]).
Widget settingSwitch(String id, bool value, ValueChanged<bool>? onChanged,
        {String? subtitle, IconData? icon, Widget? below}) =>
    SettingRow(
      id: id,
      child: _withBelow(below, Padding(
        padding: _rowPad,
        child: KitRow(
          title: _title(id),
          subtitle: subtitle ?? _description(id),
          icon: icon,
          onTap: onChanged == null ? null : () => onChanged(!value),
          // The row is the one focus stop; the switch shows the state and takes a tap of its own.
          trailing: ExcludeFocus(
            child: KitSwitch(key: ValueKey('switch-$id'), value: value, onChanged: onChanged, label: _title(id)),
          ),
        ),
      )),
    );

/// [row] with [below] (a [SettingReveal]) under it, inside the same setting row.
Widget _withBelow(Widget? below, Widget row) =>
    below == null ? row : Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [row, below]);

/// A setting with a few choices (owner, 2026-12-10: "I don't love just clicking buttons for things, drop downs are a
/// bit better when it has stuff like two to four choices"): the kit's choice field, as wide as its row up to its cap,
/// its caption the setting's title. Drag it sideways to step through the choices, tap it for the list. Keyed
/// `choice-<id>`. [below] (a [SettingReveal]) sits under it, inside the row.
Widget settingChoice<T>(String id, T value, List<(T, String)> choices, ValueChanged<T>? onChanged,
        {String? subtitle, IconData? icon, Widget? below}) =>
    _fieldRow(id, settingChoiceField(ValueKey('choice-$id'), _title(id), value, choices, onChanged),
        subtitle: subtitle, icon: icon, below: below);

/// A kit choice field over [choices] (drag to step, tap for the list), applied once the gesture ends; a value not among
/// them shows as a dash. Settings' choices use it instead of a row of buttons (owner, 2026-12-10).
Widget settingChoiceField<T>(Key key, String label, T? value, List<(T, String)> choices, ValueChanged<T>? onChanged) {
  final at = choices.indexWhere((c) => c.$1 == value);
  final missing = at < 0;
  return KitValueField.choice(
    key: key,
    label: label,
    options: [if (missing) '—', for (final c in choices) c.$2],
    index: missing ? 0 : at,
    onChanged: onChanged == null ? null : (_) {},
    onChangeEnd: onChanged == null
        ? null
        : (v) {
            final i = v.round() - (missing ? 1 : 0);
            if (i < 0 || i >= choices.length || choices[i].$1 == value) return;
            onChanged(choices[i].$1);
          },
  );
}

/// A row whose control is a kit value field: the field (its caption the setting's title) beside the icon, the
/// description under it.
Widget _fieldRow(String id, Widget field, {String? subtitle, IconData? icon, Widget? below}) => SettingRow(
      id: id,
      child: _withBelow(below, Padding(
        padding: _rowPad.copyWith(top: Space.xs, bottom: Space.s),
        child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          if (icon != null) ...[
            Padding(padding: const EdgeInsets.only(top: 19), child: Icon(icon, size: 20, color: Neon.dim)),
            const SizedBox(width: Space.m),
          ],
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: settingFieldMaxWidth),
                  child: SizedBox(width: double.infinity, child: field)),
              _under(subtitle ?? _description(id)),
            ]),
          ),
        ]),
      )),
    );

/// A setting with a list of choices (the kit's choice field, owner 2026-12-08: it replaces drop-downs and rows of
/// buttons): drag it sideways to step through them, tap it for the list. A long choice (an audio device's name) has
/// the field's full width, so it never squeezes the title. A value not among [choices] (a saved device that is gone)
/// shows as a dash until another is chosen. The choice is applied once the gesture ends, so a drag across a list of
/// devices opens only the one it stops on.
Widget settingDropdown<T>(String id, T? value, List<(T, String)> choices, ValueChanged<T>? onChanged,
        {String? subtitle, IconData? icon}) =>
    _fieldRow(id, settingChoiceField(ValueKey('dropdown-$id'), _title(id), value, choices, onChanged),
        subtitle: subtitle, icon: icon);

/// Reads a typed value for a field shown as [show]: the number in it, a percentage back to 0 to 1.
double? Function(String) _reader(String Function(double) show, double max) => (text) {
      final n = double.tryParse(text.replaceAll(RegExp(r'[^0-9.\-]'), ''));
      if (n == null) return null;
      return show(max).contains('%') && max <= 2 ? n / 100 : n;
    };

/// A kit value field for one number of [settings] (owner 2026-12-08: "drag to scrub, tap to type, double-tap to
/// reset"): [Settings.adjust] while it moves (shown, not saved), saved when the gesture ends; a double-tap puts back
/// [reset]. [divisions] sets its step (a hundredth of the range when null). Keyed `slider-<key>`.
Widget settingValueField(String key, String label, Settings settings,
        {required double value,
        required double min,
        required double max,
        int? divisions,
        required String Function(double) show,
        required void Function(Settings, double) set,
        double? reset,
        bool enabled = true,
        VoidCallback? onEnd}) =>
    KitValueField(
      key: ValueKey('slider-$key'),
      label: label,
      value: value.clamp(min, max).toDouble(),
      min: min,
      max: max,
      step: (max - min) / (divisions ?? 100),
      perPixel: (max - min) / 240,
      decimals: 2,
      format: show,
      parse: _reader(show, max),
      defaultValue: reset,
      onChanged: enabled ? (v) => settings.adjust((s) => set(s, v)) : null,
      onChangeEnd: enabled
          ? (_) {
              settings.save();
              onEnd?.call();
            }
          : null,
    );

/// A setting with a value: its [settingValueField] (the setting's title as its caption) and the description under it.
Widget settingSlider(String id, Settings settings,
        {required double value,
        required double min,
        required double max,
        int? divisions,
        required String Function(double) show,
        required void Function(Settings, double) set,
        double? reset,
        bool enabled = true,
        String? subtitle,
        IconData? icon,
        VoidCallback? onEnd}) =>
    _fieldRow(
      id,
      settingValueField(id, _title(id), settings,
          value: value,
          min: min,
          max: max,
          divisions: divisions,
          show: show,
          set: set,
          reset: reset,
          enabled: enabled,
          onEnd: onEnd),
      subtitle: subtitle,
      icon: icon,
    );

/// A felt amount (owner, 2026-12-10: "some can be sliders"; a volume, a strength, a share): the kit's slider, moved
/// with [Settings.adjust] while it moves and saved when the gesture ends; a double-tap puts back [reset]. Keyed
/// `amount-<id>`; its row shows the description under it. Exact numbers take [settingSlider] (a value field).
Widget settingAmount(String id, Settings settings,
        {required double value,
        double min = 0,
        double max = 1,
        int? divisions,
        required String Function(double) show,
        required void Function(Settings, double) set,
        double? reset,
        bool enabled = true,
        String? subtitle,
        IconData? icon,
        String? label,
        VoidCallback? onEnd}) =>
    _fieldRow(id, settingAmountField(id, label ?? _title(id), settings,
            value: value, min: min, max: max, divisions: divisions, show: show, set: set, reset: reset,
            enabled: enabled, onEnd: onEnd),
        subtitle: subtitle, icon: icon);

/// [settingAmount]'s slider alone (for a value shown inside another row), keyed `amount-<key>`.
Widget settingAmountField(String key, String label, Settings settings,
        {required double value,
        double min = 0,
        double max = 1,
        int? divisions,
        required String Function(double) show,
        required void Function(Settings, double) set,
        double? reset,
        bool enabled = true,
        VoidCallback? onEnd}) =>
    KitSlider(
      key: ValueKey('amount-$key'),
      label: label,
      value: value.clamp(min, max).toDouble(),
      min: min,
      max: max,
      divisions: divisions,
      format: show,
      defaultValue: reset,
      onChanged: enabled ? (v) => settings.adjust((s) => set(s, v)) : null,
      onChangeEnd: enabled
          ? (_) {
              settings.save();
              onEnd?.call();
            }
          : null,
    );

/// From this width a [SettingPair] sits side by side.
const double settingPairWidth = 560;

/// Two related small settings in one row where they fit (owner, 2026-12-10: "side-by-side pairs"; the sample rate
/// with the buffer size, the grid with snapping), one over the other on a narrow page.
class SettingPair extends StatelessWidget {
  const SettingPair({super.key, required this.left, required this.right});
  final Widget left, right;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
        builder: (context, box) => box.maxWidth >= settingPairWidth
            ? Row(crossAxisAlignment: CrossAxisAlignment.start, children: [Expanded(child: left), Expanded(child: right)])
            : Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [left, right]),
      );
}

/// [child] when [shown], else nothing, growing and fading in and out through the motion tokens: a control that only
/// matters for one value of the row above it (the Fixed curve's velocity).
class SettingReveal extends StatelessWidget {
  const SettingReveal({super.key, required this.shown, required this.child, this.indent = _iconInset});
  final bool shown;
  final Widget child;
  final double indent;

  @override
  Widget build(BuildContext context) {
    final level = Motion.of(context);
    return AnimatedSize(
      duration: Motion.move(Motion.panel, level),
      curve: Curves.easeOutCubic,
      alignment: Alignment.topCenter,
      child: AnimatedSwitcher(
        duration: Motion.fade(Motion.standard, level),
        child: shown
            ? Padding(
                key: const ValueKey('reveal-on'),
                padding: EdgeInsets.fromLTRB(Space.s + indent, 0, Space.s, Space.s),
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: settingFieldMaxWidth),
                      child: SizedBox(width: double.infinity, child: child)),
                ),
              )
            : const SizedBox(width: double.infinity, key: ValueKey('reveal-off')),
      ),
    );
  }
}

/// A setting that opens something (a sheet, a page) or shows a value: a 48 dp kit row, with a chevron when it opens
/// something.
Widget settingAction(String id, {String? subtitle, IconData? icon, Color? iconColor, VoidCallback? onTap, Widget? trailing}) =>
    SettingRow(
      id: id,
      child: Padding(
        padding: _rowPad,
        child: KitRow(
          key: ValueKey('action-$id'),
          title: _title(id),
          subtitle: subtitle ?? _description(id),
          icon: icon,
          iconColor: iconColor,
          onTap: onTap,
          trailing: trailing ?? (onTap == null ? null : const Icon(Icons.chevron_right, color: Neon.dim)),
        ),
      ),
    );

/// A heading inside a section page.
Widget settingHeading(String text) => Heading(text);


/// The settings whose groups' folds are remembered ([Settings.settingsFolds]); a section's page provides it. Without
/// it (a group built alone) a fold lasts while the group shows.
class SettingsFoldScope extends InheritedWidget {
  const SettingsFoldScope({super.key, required this.settings, required super.child});
  final Settings settings;

  static Settings? of(BuildContext context) => context.getInheritedWidgetOfExactType<SettingsFoldScope>()?.settings;

  @override
  bool updateShouldNotify(SettingsFoldScope old) => old.settings != settings;
}

/// One group of settings (#244; owner 2026-12-10: "make things collapsible"): a heading in its section's colour, a
/// faint line under it, and its rows; the 48 dp heading (the group's icon, its title, and while folded how many settings it holds) folds its
/// [rows] away and back, through the motion tokens. Folded rows are not built. Whether it is folded is remembered per
/// group across restarts ([Settings.settingsFolds]); a group marked [SettingsCard.folded] starts folded. A search
/// result in a folded group opens it for that visit, so the row is there to scroll to and flash (the saved choice
/// stays). [footer] (a note) sits under the rows, inside the card.
class SettingsCardView extends StatefulWidget {
  SettingsCardView({required this.card, required this.rows, this.footer}) : super(key: ValueKey('card-${card.name}'));
  final SettingsCard card;
  final List<Widget> rows;
  final Widget? footer;

  @override
  State<SettingsCardView> createState() => _SettingsCardViewState();
}

class _SettingsCardViewState extends State<SettingsCardView> {
  bool? _open;
  String? _seen;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final card = widget.card;
    _open ??= !(SettingsFoldScope.of(context)?.settingsGroupFolded(card.name, byDefault: card.folded) ?? card.folded);
    // A search result inside the group opens it.
    final id = SettingsHighlight.of(context);
    if (id != null && id != _seen && settingEntry(id)?.card == card) _open = true;
    _seen = id;
  }

  void _toggle() {
    Haptics.tap();
    final open = !(_open ?? true);
    setState(() => _open = open);
    final settings = SettingsFoldScope.of(context);
    if (settings == null) return;
    settings.settingsFolds[widget.card.name] = !open;
    settings.save();
  }

  @override
  Widget build(BuildContext context) {
    final card = widget.card;
    final c = card.section.color;
    final level = Motion.of(context);
    final open = _open ?? true;
    final count = card.entries.where(settingAvailable).length;
    // A light group (owner, 2026-12-10: boxed cards per group felt "a bit too sectioned"): a heading that folds, a
    // faint line under it in the section's colour, and space between groups; no card around the rows.
    return Padding(
      padding: const EdgeInsets.only(top: Space.s, bottom: Space.m),
      child: Material(type: MaterialType.transparency, child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Semantics(
            button: true,
            expanded: open,
            child: InkWell(
              key: ValueKey('group-${card.name}'),
              onTap: _toggle,
              child: Container(
                constraints: const BoxConstraints(minHeight: kitTarget),
                padding: const EdgeInsets.fromLTRB(12, 4, 8, 4),
                child: Row(children: [
                  Icon(card.icon, size: 15, color: c, shadows: [Shadow(color: c.withValues(alpha: 0.6), blurRadius: 8)]),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(card.title.toUpperCase(),
                        style: TextStyle(fontSize: 11.5, letterSpacing: 1.3, fontWeight: FontWeight.w700, color: c)),
                  ),
                  // How much is folded away, shown only while folded.
                  AnimatedSwitcher(
                    duration: Motion.fade(Motion.standard, level),
                    child: open || count == 0
                        ? const SizedBox.shrink()
                        : Padding(
                            key: const ValueKey('count'),
                            padding: const EdgeInsets.only(left: 8),
                            child: Text(count == 1 ? '1 setting' : '$count settings',
                                style: TextStyle(fontSize: TypeScale.label, color: Neon.dim)),
                          ),
                  ),
                  const SizedBox(width: 4),
                  AnimatedRotation(
                    turns: open ? 0.5 : 0,
                    duration: Motion.move(Motion.standard, level),
                    child: Icon(Icons.expand_more, size: 20, color: c),
                  ),
                ]),
              ),
            ),
          ),
          Container(
            height: 1,
            margin: const EdgeInsets.symmetric(horizontal: Space.s),
            decoration: BoxDecoration(
                gradient: LinearGradient(colors: [c.withValues(alpha: 0.45), c.withValues(alpha: 0)])),
          ),
          AnimatedSize(
            duration: Motion.move(Motion.panel, level),
            curve: Curves.easeOutCubic,
            alignment: Alignment.topCenter,
            child: AnimatedSwitcher(
              duration: Motion.fade(Motion.standard, level),
              child: !open
                  ? const SizedBox(width: double.infinity, key: ValueKey('fold-shut'))
                  : Padding(
                      key: ValueKey('fold-${card.name}'),
                      padding: const EdgeInsets.only(top: Space.xs),
                      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [...widget.rows, ?widget.footer]),
                    ),
            ),
          ),
        ])),
    );
  }
}
