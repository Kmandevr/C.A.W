// Design tokens: spacing, radii, type sizes, touch targets and colours by role, so every screen looks like one app.
import 'package:flutter/material.dart';

import 'theme.dart';

/// Spacing steps (logical pixels). Layouts use these instead of loose numbers.
class Space {
  Space._();
  static const double xs = 4, s = 8, m = 12, l = 16, xl = 24;
}

/// Corner radii: small for chips and notes, medium for buttons and cards, large for sheets and panels, each times
/// the theme's corner roundness ([scale]; Settings sets it, 1 as designed, 0 square).
class Radii {
  Radii._();
  static double scale = 1;
  static double get s => 6 * scale;
  static double get m => 10 * scale;
  static double get l => 14 * scale;
}

/// How corners are drawn (owner, 2026-12-02: a polygonal look; Appearance › Corners): Cut (45° cuts at the
/// top-left and bottom-right, like the crow logo's facets; the default), Soft (a slight rounding) or Rounded (the
/// app's earlier rounded corners).
enum CornerStyle {
  cut('Cut'),
  soft('Soft'),
  rounded('Rounded');

  const CornerStyle(this.label);
  final String label;
}

/// The corner shapes every surface, button, chip, clip and track header takes from the [CornerStyle] in force.
/// Settings sets [style]; [cut] is the theme's one cut-size token, scaled by the corner roundness ([Radii.scale]).
class Corners {
  Corners._();
  static CornerStyle style = CornerStyle.cut;

  /// The cut's size on a card or panel, in logical pixels, as designed.
  static const double cutToken = 10;

  /// The cut in force for a surface whose corner would be [radius] round, on an element [extent] tall (or wide,
  /// whichever is smaller): [cutToken] for a panel's radius ([Radii.l]), smaller with a smaller radius, and never
  /// more than a quarter of the element, so a small chip or button gets a small cut (owner: scale it down where it
  /// looks odd).
  static double cut(double radius, {double? extent}) {
    final c = cutToken * Radii.scale * (radius / 14).clamp(0.4, 1.2);
    return extent == null ? c : c.clamp(0.0, extent * 0.25).toDouble();
  }

  /// A Soft corner: a slight rounding, at most 4 px (times the roundness).
  static double soft(double radius) => radius < 4 * Radii.scale ? radius : 4 * Radii.scale;

  /// The shape for a surface with corners [radius] round as designed (Rounded), at most [extent] small, edged with
  /// [side]. With [top] only the top corners change (a sheet rising from the bottom: both are cut).
  static OutlinedBorder shape(double radius, {double? extent, BorderSide side = BorderSide.none, bool top = false}) {
    switch (style) {
      case CornerStyle.cut:
        final c = Radius.circular(cut(radius, extent: extent));
        return BeveledRectangleBorder(side: side, borderRadius: top
            ? BorderRadius.only(topLeft: c, topRight: c)
            : BorderRadius.only(topLeft: c, bottomRight: c));
      case CornerStyle.soft:
        final r = Radius.circular(soft(radius));
        return RoundedRectangleBorder(side: side, borderRadius: top ? BorderRadius.vertical(top: r) : BorderRadius.all(r));
      case CornerStyle.rounded:
        final r = Radius.circular(radius);
        return RoundedRectangleBorder(side: side, borderRadius: top ? BorderRadius.vertical(top: r) : BorderRadius.all(r));
    }
  }

  /// A button's or chip's shape in the [style] in force (Rounded keeps Material's stadium for a button: null).
  static OutlinedBorder? control(double radius, {bool stadium = false}) =>
      style == CornerStyle.rounded && stadium ? null : shape(radius, extent: 36);
}

/// Touch targets: 48 dp when comfortable (Android's guidance), 36 dp when compact.
class Targets {
  Targets._();
  static const double comfortable = 48, compact = 36;
  static double of(BuildContext context) => Neon.compact(context) ? compact : comfortable;
}

/// The type scale. UI text uses the system font, code and numbers the bundled mono ([Neon.code]).
class TypeScale {
  TypeScale._();
  static const double caption = 11, label = 12, body = 14, title = 16;

  /// A section heading: small capitals, spaced, quiet.
  static TextStyle heading() => const TextStyle(fontSize: caption, letterSpacing: 1.4, fontWeight: FontWeight.w700, color: Neon.dim);

  /// A number readout (BPM, lengths, values), in the mono font so digits don't jump.
  static TextStyle number({double size = label, Color color = Neon.text}) => Neon.code(size: size, color: color);
}

/// Colours by meaning (owner, 2026-11-04: track colours plus one accent). Screens use these, not a colour per screen.
class Roles {
  Roles._();

  /// The one main accent: play, primary actions, the selected tab.
  static const Color accent = Neon.green;

  /// Selection, focus and the edit cursor.
  static const Color selection = Neon.blue;

  /// Warnings and edits in progress.
  static const Color warning = Neon.yellow;

  /// Errors, delete, record.
  static const Color danger = Neon.pink;

  /// Automation and modulation.
  static const Color automation = Neon.violet;

  /// Track [i]'s colour, wrapping over the theme's track colours.
  static Color track(int i) => Neon.layer(i);
}

/// The keyboard focus ring (owner, 2026-11-11: the whole app works from the keyboard): the ink colour, which stands
/// out from every surface in a light or dark palette, edged with the selection accent. A focused area gets a softer
/// accent outline; the focused control inside it the full ring.
class KeyRing {
  KeyRing._();
  static const Color color = Neon.ink;
  static const Color accent = Roles.selection;
  static const double width = 2, areaWidth = 1.5;

  /// How far the ring stands off the control it marks.
  static const double gap = 2;
  static double get radius => Radii.s;
}
