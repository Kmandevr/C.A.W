// Settings › Look and feel (#244; look, feel and motion in one section, owner 2026-12-10): Theme (a live preview of the
// families to pick from, Mode, the theme editor, corners), Glass and meters, Layout, Motion, What edits animate, and
// Touch and haptics.
import 'package:flutter/material.dart';

import '../../model/settings.dart';
import '../glass.dart';
import '../haptics.dart';
import '../motion.dart';
import '../panel_motion.dart';
import '../theme.dart';
import '../theme_editor.dart';
import '../tokens.dart';
import 'settings_deps.dart';
import 'settings_registry.dart';
import 'settings_widgets.dart';

class LookSettings extends StatelessWidget {
  const LookSettings({super.key, required this.deps});
  final SettingsDeps deps;

  @override
  Widget build(BuildContext context) {
    final s = deps.settings;
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      SettingsCardView(card: SettingsCard.theme, rows: [
      // The families as live pictures (owner, 2026-12-10): each one drawn in its own colours, the chosen one lit.
      SettingRow(id: 'look.family', child: ThemeFamilyPicker(settings: s)),
      settingChoice<LookMode>('look.mode', s.lookMode, [for (final m in LookMode.values) (m, m.label)],
          (v) => s.setLookMode(v),
          icon: Icons.contrast,
          subtitle: s.lookMode == LookMode.system
              ? 'Follows the system: ${s.platformBrightness == Brightness.light ? 'light' : 'dark'} now'
              : 'Only the palette changes; the look, layout and behaviour stay'),
      settingAction('look.theme',
          icon: Icons.palette, iconColor: Neon.pink, subtitle: s.themeName,
          onTap: () => Navigator.of(context)
              .push(panelRoute<void>(context, (_) => GlassPage(child: ThemeEditor(settings: s))))),
      settingChoice<CornerStyle>('look.corners', s.corners, [for (final c in CornerStyle.values) (c, c.label)],
          (v) => s.update((x) => x.corners = v),
          icon: Icons.change_history,
          subtitle: switch (s.corners) {
            CornerStyle.cut => 'Cut: 45° cuts at the top-left and bottom-right, like the crow\'s facets',
            CornerStyle.soft => 'Soft: a slight rounding',
            CornerStyle.rounded => 'Rounded: the rounder corners the app had before',
          }),
      ]),
      SettingsCardView(card: SettingsCard.glass, rows: [
      settingSwitch('look.glass', s.glass, (v) => s.update((x) => x.glass = v),
          icon: Icons.blur_on,
          subtitle: s.activeTheme.flat
              ? 'Off in the Jackdaw theme'
              : Neon.performanceMode >= 3
              ? 'Off while the Minimal profile is on'
              : 'See-through panels, tracks and controls over a soft background'),
      settingSwitch('look.blur', s.glassBlur, s.glass ? (v) => s.update((x) => x.glassBlur = v) : null,
          icon: Icons.blur_linear,
          subtitle: Neon.performanceMode >= 2
              ? 'Off while the Lightweight or Minimal profile is on'
              : 'Blur behind sheets and menus; off keeps the glass look and costs far less'),
      settingAmount('look.glow', s,
          value: s.reactiveGlow, divisions: 20, icon: Icons.graphic_eq,
          show: (v) => v == 0 ? 'Off' : '${(v * 100).round()}%', set: (x, v) => x.reactiveGlow = v, reset: 0.35),
      settingDropdown<double>(
        'look.meterFall',
        Settings.meterFalls.contains(s.meterFall) ? s.meterFall : null,
        const [(48.0, 'Slow'), (96.0, 'Medium'), (144.0, 'Fast'), (192.0, 'Very fast')],
        (v) => s.update((x) => x.meterFall = v),
        icon: Icons.align_vertical_bottom,
        subtitle: '${s.meterFall.round()} dB per second',
      ),
      ]),
      SettingsCardView(card: SettingsCard.layout, rows: [
      settingChoice<LayoutMode>('look.layout', s.layoutMode, [for (final m in LayoutMode.values) (m, m.label)],
          (v) => s.update((x) => x.layoutMode = v),
          icon: Icons.desktop_windows,
          subtitle: switch (s.layoutMode) {
            LayoutMode.auto => 'Auto: the desktop layout on a big window (DeX, an external display, a tablet)',
            LayoutMode.phone => 'Phone: always the phone layout',
            LayoutMode.desktop => 'Desktop: the rail, docking panels and floating windows, even on a phone',
          }),
      settingChoice<Density>('look.density', s.density,
          const [(Density.comfortable, 'Comfortable'), (Density.compact, 'Compact')],
          (v) => s.update((x) => x.density = v),
          icon: Icons.density_medium,
          subtitle: s.compact ? 'Compact: more on screen' : 'Comfortable: 48 dp touch targets'),
        settingSwitch('look.leftHanded', s.leftHanded, (v) => s.update((x) => x.leftHanded = v),
            icon: Icons.front_hand_outlined,
            subtitle: s.leftHanded
                ? 'Play and Record on the left of the transport, the side rail on the right'
                : 'Off: Play and Record on the right, the side rail on the left'),
      settingAmount('look.focusShare', s,
          value: s.focusPanelShare, min: Settings.minFocusPanelShare, max: Settings.maxFocusPanelShare,
          icon: Icons.vertical_split_outlined, show: (v) => '${(v * 100).round()}%',
          set: (x, v) => x.focusPanelShare = v, reset: Settings.defaultFocusPanelShare),
      settingSwitch('feel.quickActions', s.quickActions, (v) => s.update((x) => x.quickActions = v),
          icon: Icons.touch_app),
      ]),
      SettingsCardView(card: SettingsCard.motion, rows: [
      settingChoice<MotionLevel>('feel.motion', s.motion,
          const [(MotionLevel.full, 'Full'), (MotionLevel.reduced, 'Reduced'), (MotionLevel.off, 'Off')],
          (v) => s.update((x) => x.motion = v),
          icon: Icons.animation,
          subtitle: Motion.minimalProfile
              ? 'Off while the Minimal profile is on (drags, snapping and presses still move)'
              : switch (s.motion) {
                  MotionLevel.full => 'Smooth, distance-aware animations and snapping',
                  MotionLevel.reduced => 'Fades only: nothing slides, grows or springs',
                  MotionLevel.off => 'Only what helps: drag ghosts, snapping and press feedback',
                }),
      settingChoice<EditMotionStyle>('feel.editStyle', s.editMotionStyle,
          [for (final v in EditMotionStyle.values) (v, v.label)],
          s.motion == MotionLevel.off ? null : (v) => s.update((x) => x.editMotionStyle = v),
          icon: Icons.auto_awesome_motion,
          subtitle: s.motion == MotionLevel.off
              ? 'Off with Motion off'
              : s.editMotionStyle == EditMotionStyle.subtle
                  ? 'Subtle: short, quiet eases'
                  : 'Playful: a little longer, with a small overshoot'),
      settingSwitch('feel.startupAnimation', s.fullStartupAnimation, (v) => s.update((x) => x.fullStartupAnimation = v),
          icon: Icons.play_circle_outline),
      ]),
      SettingsCardView(card: SettingsCard.editAnimations, rows: [
      for (final k in EditMotionKind.values)
        settingSwitch('feel.edit.${k.name}', s.editMotionKinds.contains(k),
            s.motion == MotionLevel.off
                ? null
                : (v) => s.update((x) => x.editMotionKinds = v ? {...x.editMotionKinds, k} : ({...x.editMotionKinds}..remove(k))),
            icon: Icons.animation_outlined),
      ]),
      SettingsCardView(card: SettingsCard.touch, rows: [
      settingSwitch('feel.haptics', s.haptics, (v) => s.update((x) => x.haptics = v), icon: Icons.vibration),
      settingAmount('feel.hapticStrength', s,
          value: s.hapticStrength, divisions: 10, icon: Icons.vibration, enabled: s.haptics,
          show: (v) => '${(v * 100).round()}%', set: (x, v) => x.hapticStrength = v, reset: Settings().hapticStrength,
          subtitle: s.haptics ? null : 'Off with Haptics off',
          // A tick at the new strength, so it can be felt.
          onEnd: () {
            Haptics.reset();
            Haptics.tap();
          }),
      settingChoice<bool>('feel.knobDrag', s.knobSideways, const [(true, 'Sideways'), (false, 'Up and down')],
          (v) => s.update((x) => x.knobSideways = v),
          icon: Icons.swap_horiz,
          subtitle: s.knobSideways
              ? 'Drag a knob left or right; swipe up or down to scroll. Hold first for fine moves'
              : 'Hold a knob a moment, then drag up or down'),
      settingChoice<LongPressMenuStyle>('feel.longPress', s.longPressMenu,
          const [(LongPressMenuStyle.list, 'List'), (LongPressMenuStyle.ring, 'Ring')],
          (v) => s.update((x) => x.longPressMenu = v),
          icon: Icons.radio_button_checked),
      ]),
    ]);
  }
}

/// The theme families as small live pictures (owner, 2026-12-10): each a sketch of the app (a bar, two clips, a
/// knob) in that family's colours for the Mode in force, scrolling sideways; a tap chooses it. 48 dp and more each.
class ThemeFamilyPicker extends StatelessWidget {
  const ThemeFamilyPicker({super.key, required this.settings});
  final Settings settings;

  @override
  Widget build(BuildContext context) {
    final s = settings;
    final level = Motion.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(Space.s, Space.xs, Space.s, Space.s),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Row(children: [
          const Icon(Icons.palette_outlined, size: 20, color: Neon.dim),
          const SizedBox(width: Space.m),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(settingEntry('look.family')!.title, style: const TextStyle(fontSize: TypeScale.body)),
              Text(s.isStarter(s.themeName) ? '${s.themeName}: a built-in family, light and dark' : '${s.themeName}: your own theme',
                  style: const TextStyle(fontSize: TypeScale.label, color: Neon.dim)),
            ]),
          ),
        ]),
        const SizedBox(height: Space.s),
        SizedBox(
          height: 76,
          child: ListView(
            key: const ValueKey('theme-families'),
            scrollDirection: Axis.horizontal,
            children: [
              for (final t in s.themes)
                Padding(
                  padding: const EdgeInsets.only(right: Space.s),
                  child: Semantics(
                    button: true,
                    selected: t.name == s.themeName,
                    label: t.name,
                    child: GestureDetector(
                      key: ValueKey('theme-${t.name}'),
                      onTap: () {
                        Haptics.tap();
                        s.chooseTheme(t.name);
                      },
                      child: AnimatedContainer(
                        duration: Motion.fade(Motion.standard, level),
                        width: 88,
                        decoration: BoxDecoration(
                          borderRadius: BorderRadius.circular(8),
                          border: Border.all(
                              color: t.name == s.themeName ? Neon.green : Neon.line.withValues(alpha: 0.4),
                              width: t.name == s.themeName ? 2 : 1),
                        ),
                        child: ClipRRect(
                          borderRadius: BorderRadius.circular(7),
                          child: Column(children: [
                            Expanded(child: CustomPaint(size: Size.infinite, painter: _ThemeSketch(t.shown(s.showsLight)))),
                            Container(
                              color: t.shown(s.showsLight)['panel'],
                              width: double.infinity,
                              padding: const EdgeInsets.symmetric(vertical: 2),
                              child: Text(t.name,
                                  textAlign: TextAlign.center,
                                  maxLines: 1,
                                  softWrap: false,
                                  overflow: TextOverflow.fade,
                                  style: TextStyle(fontSize: 11, color: t.shown(s.showsLight)['text'])),
                            ),
                          ]),
                        ),
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ]),
    );
  }
}

class _ThemeSketch extends CustomPainter {
  _ThemeSketch(this.t);
  final CawTheme t;

  @override
  void paint(Canvas canvas, Size size) {
    canvas.drawRect(Offset.zero & size, Paint()..color = t['bg']);
    canvas.drawRect(Rect.fromLTWH(0, 0, size.width, 8), Paint()..color = t['panel']);
    final w = size.width;
    final clip = RRect.fromRectAndRadius(Rect.fromLTWH(6, 14, w * 0.45, 10), const Radius.circular(3));
    canvas.drawRRect(clip, Paint()..color = t['green'].withValues(alpha: 0.8));
    canvas.drawRRect(clip.shift(Offset(w * 0.3, 14)), Paint()..color = t['pink'].withValues(alpha: 0.8));
    canvas.drawCircle(Offset(w - 14, 22), 7, Paint()
      ..color = t['blue']
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2);
  }

  @override
  bool shouldRepaint(_ThemeSketch old) => old.t != t;
}
