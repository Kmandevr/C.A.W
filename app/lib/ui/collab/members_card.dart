// The session's Members card: everyone with their colour, authenticated handle, role, copy grant and what they hold;
// the host (or a member given access) opens a member in place to change the role, the copy grant and the tracks
// assigned, break the member's locks, or remove them.
import 'package:caw_collab/caw_collab.dart';
import 'package:flutter/material.dart';

import '../../model/collab/rights.dart';
import '../../model/collab/session.dart';
import '../../model/collab/link.dart';
import '../haptics.dart';
import '../motion.dart';
import '../theme.dart';
import 'presence_marks.dart';
import 'role_text.dart';
import 'session_card.dart';

/// A track the host may assign: its node id and name.
typedef SessionTrack = ({String id, String name});

class MembersCard extends StatelessWidget {
  const MembersCard({super.key, required this.session, this.tracks = const []});
  final CollabSession session;
  final List<SessionTrack> tracks;

  @override
  Widget build(BuildContext context) {
    final members = session.members;
    final error = session.accessError;
    final rights = session.link.rights;
    return SessionCard(
      key: const ValueKey('members-card'),
      title: 'Members',
      icon: Icons.group,
      color: Neon.pink,
      trailing: Text('${members.where((m) => m.connected).length}', style: const TextStyle(color: Neon.pink, fontWeight: FontWeight.w700)),
      rows: [
        if (rights != null) CardNote('${rights.label}. $copyRule', icon: Icons.gavel),
        if (error != null) CardNote(error, key: const ValueKey('members-error'), color: Neon.pink, icon: Icons.error_outline),
        for (final m in members) _MemberTile(key: ValueKey(m.id), session: session, member: m, tracks: tracks),
      ],
    );
  }
}

class _MemberTile extends StatefulWidget {
  const _MemberTile({super.key, required this.session, required this.member, required this.tracks});
  final CollabSession session;
  final SessionMember member;
  final List<SessionTrack> tracks;

  @override
  State<_MemberTile> createState() => _MemberTileState();
}

class _MemberTileState extends State<_MemberTile> {
  bool _open = false;

  SessionMember get m => widget.member;
  CollabSession get s => widget.session;

  bool get _editable => s.managesAccess && !m.isSelf && !m.isOwner && m.grants != null;

  Future<void> _remove() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: Text('Remove ${memberLabel(m)}?'),
        content: const Text('They are disconnected and can\'t come back with this session\'s invites. Their session-only copy is '
            'removed from their device; a copy you gave them can\'t be taken back.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c, false), child: const Text('Cancel')),
          FilledButton(
              key: const ValueKey('member-remove-confirm'),
              style: FilledButton.styleFrom(backgroundColor: Neon.pink),
              onPressed: () => Navigator.pop(c, true),
              child: const Text('Remove')),
        ],
      ),
    );
    if (ok == true) await s.remove(m);
  }

  @override
  Widget build(BuildContext context) {
    final role = CollabSession.roleOf(m);
    final grants = m.grants;
    final copy = m.isOwner || (grants != null && CollabSession.hasCopyGrant(grants));
    final assigned = CollabSession.assignedOf(m);
    final level = Motion.of(context);
    final status = [
      memberRoleLabel(role),
      if (grants != null) copy ? 'keeps a copy' : 'session-only copy',
      if (!m.connected) 'away',
      if (m.recording != null) 'recording',
      if (m.locks.isNotEmpty) 'editing ${m.locks.length}',
      if (assigned.isNotEmpty) '${assigned.length} assigned',
    ].join(' · ');
    return Column(key: ValueKey('member-${m.id}'), crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      ListTile(
        dense: true,
        leading: MemberAvatar(member: m, ring: m.recording != null || m.locks.isNotEmpty),
        title: Text.rich(TextSpan(children: [
          TextSpan(text: m.name == null || m.name!.isEmpty ? '' : '${m.name} ', style: const TextStyle(fontWeight: FontWeight.w600)),
          TextSpan(text: m.handle, style: Neon.code(size: 12, color: Neon.dim)),
          if (m.isSelf) const TextSpan(text: '  (you)', style: TextStyle(color: Neon.dim, fontSize: 12)),
        ])),
        subtitle: Text(status, key: ValueKey('member-status-${m.id}'), style: const TextStyle(fontSize: 12, color: Neon.dim)),
        trailing: _editable || (s.managesAccess && m.locks.isNotEmpty && !m.isSelf)
            ? AnimatedRotation(
                turns: _open ? 0.5 : 0, duration: Motion.move(Motion.standard, level), child: const Icon(Icons.expand_more, size: 18))
            : null,
        onTap: _editable || (s.managesAccess && m.locks.isNotEmpty && !m.isSelf)
            ? () {
                Haptics.tap();
                setState(() => _open = !_open);
              }
            : null,
      ),
      AnimatedSize(
        duration: Motion.move(Motion.panel, level),
        curve: Curves.easeOutCubic,
        alignment: Alignment.topCenter,
        child: !_open ? const SizedBox(width: double.infinity) : _details(role, copy, assigned),
      ),
    ]);
  }

  Widget _details(MemberRole? role, bool copy, List<String> assigned) {
    final preset = switch (role) { MemberRole.worker => Role.worker, MemberRole.viewer => Role.viewer, _ => Role.collaborator };
    return Padding(
      key: ValueKey('member-details-${m.id}'),
      padding: const EdgeInsets.only(left: 12),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        if (_editable) ...[
          sessionChoice<Role>('role-${m.id}', 'Role', role == MemberRole.custom ? 'Custom grants now; a preset replaces them.' : roleSummary(preset),
              preset, roleChoices, (r) => s.setRole(m, r), defaultLabel: 'what their invite gave'),
          sessionSwitch('copy-${m.id}', 'May keep a copy', 'Save and export the song, and keep it after the session.',
              copy, (v) => s.setCopy(m, v), defaultOn: s.link.rights?.membersKeepCopy ?? false),
          if (widget.tracks.isNotEmpty)
            ListTile(
              dense: true,
              contentPadding: const EdgeInsets.symmetric(horizontal: 8),
              title: const Text('Assigned tracks'),
              subtitle: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                const Text('They may edit inside these whatever their role. Default: none.', style: TextStyle(color: Neon.dim, fontSize: 12)),
                const SizedBox(height: 4),
                Wrap(spacing: 6, runSpacing: 4, children: [
                  for (final t in widget.tracks)
                    FilterChip(
                      key: ValueKey('assign-${m.id}-${t.id}'),
                      label: Text(t.name),
                      selected: assigned.contains(t.id),
                      onSelected: (on) => s.assign(m, on ? {...assigned, t.id} : (assigned.toList()..remove(t.id))),
                    ),
                ]),
              ]),
            ),
        ],
        for (final node in m.locks)
          ListTile(
            dense: true,
            leading: Icon(Icons.lock, size: 16, color: memberColor(m)),
            title: Text('Holds the lock on ${_trackName(node)}'),
            trailing: TextButton(
              key: ValueKey('break-lock-$node'),
              onPressed: () {
                Haptics.tap();
                s.link.breakLock(node);
              },
              child: const Text('Break lock'),
            ),
          ),
        if (_editable)
          Align(
            alignment: Alignment.centerLeft,
            child: TextButton.icon(
              key: ValueKey('member-remove-${m.id}'),
              style: TextButton.styleFrom(foregroundColor: Neon.pink),
              onPressed: _remove,
              icon: const Icon(Icons.person_remove_outlined, size: 18),
              label: const Text('Remove from the session'),
            ),
          ),
      ]),
    );
  }

  String _trackName(String node) => widget.tracks.where((t) => t.id == node).firstOrNull?.name ?? 'a part of the song';
}
