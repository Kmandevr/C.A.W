// Who is here, in the project's own screens: a member's avatar in its host-given colour, the strip of everyone in
// the session (with the chat's unread count), a track header's marks (selecting, recording, holding the lock) and the "downloading" chip for sounds
// still on their way. Each shows the member's authenticated handle with the name it chose.
import 'package:flutter/material.dart';

import '../../model/collab/link.dart';
import '../../model/collab/session.dart';
import '../motion.dart';
import '../theme.dart';
import 'chat_card.dart' show ChatUnreadBadge;

/// The colour the host gives a member (one of the 16 `presenceColorOf` gives, spread over the theme's track colours
/// and their lighter shades, so every theme draws them).
Color memberColor(SessionMember m) {
  final i = m.color;
  final base = Neon.layer(i);
  return i < Neon.layers.length ? base : Color.lerp(base, Colors.white, 0.35)!;
}

/// "Kim @3f9a-c21b", or the handle alone before the name arrives.
String memberLabel(SessionMember m) => m.label;

/// A round avatar: the name's first letter on the member's colour, with its label as the tooltip.
class MemberAvatar extends StatelessWidget {
  const MemberAvatar({super.key, required this.member, this.size = 26, this.ring = false});
  final SessionMember member;
  final double size;

  /// A ring around it (the member holds a lock or is recording).
  final bool ring;

  @override
  Widget build(BuildContext context) {
    final c = memberColor(member);
    final n = member.name;
    final letter = n == null || n.isEmpty ? member.id.substring(0, 1).toUpperCase() : n.characters.first.toUpperCase();
    return Tooltip(
      message: memberLabel(member),
      child: AnimatedOpacity(
        duration: Motion.fade(Motion.standard, Motion.of(context)),
        opacity: member.connected ? 1 : 0.45,
        child: Container(
          key: ValueKey('avatar-${member.id}'),
          width: size,
          height: size,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            color: c.withValues(alpha: 0.85),
            border: Border.all(color: ring ? Neon.ink : Neon.bg, width: ring ? 2 : 1),
          ),
          child: Text(letter, style: TextStyle(fontSize: size * 0.46, fontWeight: FontWeight.w800, color: Neon.bg)),
        ),
      ),
    );
  }
}

/// Everyone in the session as overlapping avatars, this device first, with the unread chat count; tapping opens the
/// session sheet.
class PresenceStrip extends StatelessWidget {
  const PresenceStrip({super.key, required this.session, this.onTap, this.max = 5});
  final CollabSession session;
  final VoidCallback? onTap;
  final int max;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: session,
        builder: (context, _) {
          final level = Motion.of(context);
          final members = session.inSession ? session.link.members.where((m) => m.connected).toList() : const <SessionMember>[];
          final shown = members.take(max).toList();
          final more = members.length - shown.length;
          final strip = members.isEmpty
              ? const SizedBox.shrink(key: ValueKey('presence-none'))
              : InkWell(
                  key: const ValueKey('presence-strip'),
                  onTap: onTap,
                  borderRadius: BorderRadius.circular(16),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                    child: Row(mainAxisSize: MainAxisSize.min, children: [
                      SizedBox(
                        width: 22.0 + 16.0 * (shown.length - 1),
                        height: 24,
                        child: Stack(children: [
                          for (var i = 0; i < shown.length; i++)
                            Positioned(left: 16.0 * i, child: MemberAvatar(member: shown[i], size: 22, ring: shown[i].recording != null)),
                        ]),
                      ),
                      if (more > 0) Padding(
                        padding: const EdgeInsets.only(left: 4),
                        child: Text('+$more', style: const TextStyle(fontSize: 11, color: Neon.dim)),
                      ),
                      if (session.chatUnread > 0) ...[
                        const SizedBox(width: 6),
                        ChatUnreadBadge(count: session.chatUnread),
                      ],
                      if (session.downloading case (final n, final p)?) ...[
                        const SizedBox(width: 6),
                        DownloadingChip(count: n, progress: p),
                      ],
                    ]),
                  ),
                );
          return AnimatedSwitcher(duration: Motion.fade(Motion.standard, level), child: strip);
        },
      );
}

/// Sounds still on their way to this device: their clips play silence until they arrive.
class DownloadingChip extends StatelessWidget {
  const DownloadingChip({super.key, required this.count, required this.progress});
  final int count;
  final double progress;

  @override
  Widget build(BuildContext context) => Tooltip(
        message: 'Downloading $count ${count == 1 ? 'sound' : 'sounds'}: '
            '${count == 1 ? 'its clips play' : 'their clips play'} silence until ${count == 1 ? 'it arrives' : 'they arrive'}',
        child: Row(key: const ValueKey('downloading-chip'), mainAxisSize: MainAxisSize.min, children: [
          SizedBox(
            width: 12,
            height: 12,
            child: CircularProgressIndicator(strokeWidth: 2, value: progress <= 0 ? null : progress, color: Neon.blue),
          ),
          const SizedBox(width: 4),
          Text('Downloading $count', style: const TextStyle(fontSize: 11, color: Neon.blue)),
        ]),
      );
}

/// A track header's marks: the avatars of the members on this track (its node id [node]), a lock when one holds
/// it and a red dot when one records on it. Nothing outside a session.
class TrackPresenceMarks extends StatelessWidget {
  const TrackPresenceMarks({super.key, required this.session, required this.node});
  final CollabSession session;
  final String node;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: session,
        builder: (context, _) {
          final here = session.inSession ? session.presentOn(node) : const <SessionMember>[];
          final holder = here.where((m) => m.locks.contains(node)).firstOrNull;
          final recording = here.any((m) => m.recording == node);
          final marks = here.isEmpty
              ? const SizedBox.shrink(key: ValueKey('marks-none'))
              : Row(key: ValueKey('track-marks-$node'), mainAxisSize: MainAxisSize.min, children: [
                  if (recording) const Padding(
                    padding: EdgeInsets.only(right: 3),
                    child: Icon(Icons.fiber_manual_record, size: 10, color: Neon.pink),
                  ),
                  if (holder != null) Tooltip(
                    message: '${memberLabel(holder)} is editing this',
                    child: Icon(Icons.lock, key: ValueKey('track-lock-$node'), size: 12, color: memberColor(holder)),
                  ),
                  for (final m in here.take(3)) Padding(
                    padding: const EdgeInsets.only(left: 2),
                    child: MemberAvatar(member: m, size: 14, ring: m.recording == node),
                  ),
                ]);
          return AnimatedSwitcher(duration: Motion.fade(Motion.standard, Motion.of(context)), child: marks);
        },
      );
}
