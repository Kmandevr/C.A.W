// The AI connector's swing: caw_set_swing, caw_set_song's and caw_set_track's swing, and the swing each part plays with as caw_context and caw_read_notes report it.
import 'package:caw_collab/caw_collab.dart';
import 'package:caw_collab/mcp.dart';

import '../project.dart';
import '../swing.dart';

/// An AI's swing as a part's setting: null follows, [Swing.straight] is off.
Swing? swingSetting(AgentSwing a) {
  if (a.follow) return null;
  if (a.off) return Swing.straight;
  return Swing(amount: a.amount, grid: a.grid, offGrid: switch (a.offGrid) {
    'snap' => SwingOffGrid.snap, 'proportional' => SwingOffGrid.proportional, _ => SwingOffGrid.auto,
  });
}

/// [SetSwingAction] on [copy] ([current] its tree): the song's swing, and each node's (a track, clip or pattern).
void applySetSwing(ProjectDoc copy, CollabTree current, SetSwingAction a) {
  final s = swingSetting(a.swing);
  if (a.project) copy.swing = s ?? Swing.straight;
  for (final id in a.ids) {
    final n = current.node(id);
    final own = n == null || !current.isVisible(id) ? null : n.fields['id'];
    switch (n?.kind) {
      case 'track' when own is String:
        final l = copy.layers.where((l) => l.id == own).firstOrNull;
        if (l == null) throw ArgumentError('No track $id');
        l.swing = s;
      case 'clip' when own is String:
        final c = copy.layers.expand((l) => l.clips).where((c) => c.id == own).firstOrNull;
        if (c == null) throw ArgumentError('No clip $id');
        c.swing = s;
      case 'pattern' when own is String:
        final m = copy.modules.where((m) => m.id == own).firstOrNull;
        if (m == null) throw ArgumentError('No pattern $id');
        m.swing = s;
      default:
        throw ArgumentError('$id is not a track, clip or pattern (caw_context lists them)');
    }
  }
}

/// How the connector reports a swing: "straight", or its amount, grid and how off-grid notes move.
Object swingReport(Swing s) => !s.on
    ? 'straight'
    : {'amount': s.amount, 'grid': s.grid == 8 ? '1/8' : '1/16', 'offgrid': s.snaps ? 'snap' : 'proportional'};

/// A part's own setting as the connector reports it: "follow", "off" or the swing.
Object swingSettingReport(Swing? s) => s == null ? 'follow' : !s.on ? 'off' : swingReport(s);

/// The swing clip [c] of track [l] plays with (nearest first: the clip's, its pattern's, the track's, the song's).
Swing clipSwing(ProjectDoc p, LayerDoc l, ClipDoc c) =>
    resolveSwing([c.swing, p.modules.where((m) => m.id == c.patternId).firstOrNull?.swing, l.swing, p.swing]);
