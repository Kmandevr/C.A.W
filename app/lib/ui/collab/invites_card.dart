// The hosted session's Invite links card: make an invite link for a role, show, copy and share it, and revoke it; under it the
// door, where devices that knocked with an invite wait to be let in or turned away.
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../model/collab/link.dart';
import '../../model/collab/session.dart';
import '../../platform/save_copy.dart' show shareText;
import '../haptics.dart';
import '../theme.dart';
import 'role_text.dart';
import 'session_card.dart';

class InvitesCard extends StatefulWidget {
  const InvitesCard({super.key, required this.session});
  final CollabSession session;

  @override
  State<InvitesCard> createState() => _InvitesCardState();
}

class _InvitesCardState extends State<InvitesCard> {
  String? _error;
  bool _making = false;

  Future<void> _make() async {
    Haptics.tap();
    final d = widget.session.draft;
    setState(() {
      _error = null;
      _making = true;
    });
    try {
      await widget.session.link.makeInvite(role: d.inviteRole, uses: d.inviteUses);
    } on CollabLinkError catch (e) {
      _error = e.message;
    } finally {
      if (mounted) setState(() => _making = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.session;
    final d = s.draft;
    final invites = s.link.invites;
    return SessionCard(
      key: const ValueKey('invites-card'),
      title: 'Invite links',
      icon: Icons.link,
      color: Neon.yellow,
      rows: [
        const CardNote('An invite link lets one person knock, from this network or another: share it only with them. '
            'It names this device\'s addresses and key.',
            icon: Icons.key),
        for (final i in invites) _InviteRow(invite: i, onRevoke: () => s.link.revokeInvite(i)),
        if (_error != null) CardNote(_error!, color: Neon.pink, icon: Icons.error_outline),
        Padding(
          padding: const EdgeInsets.fromLTRB(8, 4, 8, 8),
          child: OutlinedButton.icon(
            key: const ValueKey('invite-make'),
            onPressed: _making ? null : _make,
            icon: const Icon(Icons.add_link),
            label: Text('Make an invite (${roleLabel(d.inviteRole)}, ${d.inviteUses} ${d.inviteUses == 1 ? 'device' : 'devices'})'),
          ),
        ),
      ],
      advanced: [
        sessionChoice('invite-role-live', 'New invites give', roleSummary(d.inviteRole), d.inviteRole, roleChoices,
            (v) => setState(() => d.inviteRole = v), defaultLabel: roleLabel(HostDraft().inviteRole).toLowerCase()),
        sessionCount('invite-uses-live', 'Devices per invite', 'How many devices may join with one invite.', d.inviteUses,
            (v) => setState(() => d.inviteUses = v), min: 1, max: 20, defaultValue: HostDraft().inviteUses),
      ],
    );
  }
}

class _InviteRow extends StatelessWidget {
  const _InviteRow({required this.invite, required this.onRevoke});
  final SessionInvite invite;
  final VoidCallback onRevoke;

  @override
  Widget build(BuildContext context) {
    final off = invite.revoked;
    final made = TimeOfDay.fromDateTime(invite.made).format(context);
    return Padding(
      key: ValueKey('invite-${invite.hash.substring(0, 12)}'),
      padding: const EdgeInsets.fromLTRB(8, 4, 4, 4),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Row(children: [
          Expanded(
            child: Text('${roleLabel(invite.role)} · ${invite.uses} ${invite.uses == 1 ? 'device' : 'devices'} · $made'
                '${off ? ' · revoked' : ''}',
                style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: off ? Neon.dim : Neon.text)),
          ),
          if (!off) ...[
            IconButton(
              key: const ValueKey('invite-copy'),
              tooltip: 'Copy',
              icon: const Icon(Icons.copy, size: 18),
              onPressed: () {
                Haptics.tap();
                Clipboard.setData(ClipboardData(text: invite.text));
                ScaffoldMessenger.maybeOf(context)?.showSnackBar(const SnackBar(content: Text('Invite copied: send it only to the person invited.')));
              },
            ),
            IconButton(
              key: const ValueKey('invite-share'),
              tooltip: 'Share',
              icon: const Icon(Icons.share, size: 18),
              onPressed: () async {
                Haptics.tap();
                final shared = await shareText(invite.text, subject: 'Join my C.A.W session');
                if (!shared && context.mounted) {
                  ScaffoldMessenger.maybeOf(context)
                      ?.showSnackBar(const SnackBar(content: Text('No share sheet here: the invite was copied instead.')));
                }
              },
            ),
            IconButton(
              key: const ValueKey('invite-revoke'),
              tooltip: 'Revoke',
              icon: const Icon(Icons.link_off, size: 18, color: Neon.pink),
              onPressed: () {
                Haptics.tap();
                onRevoke();
              },
            ),
          ],
        ]),
        AnimatedOpacity(
          duration: const Duration(milliseconds: 200),
          opacity: off ? 0.4 : 1,
          child: SelectableText(invite.text,
              key: const ValueKey('invite-text'), maxLines: 3, style: Neon.code(size: 11, color: off ? Neon.dim : Neon.yellow)),
        ),
      ]),
    );
  }
}

/// Devices that knocked with an invite, waiting: admit or refuse each.
class KnocksCard extends StatelessWidget {
  const KnocksCard({super.key, required this.session});
  final CollabSession session;

  @override
  Widget build(BuildContext context) {
    final knocks = session.link.knocks;
    return SessionCard(
      key: const ValueKey('knocks-card'),
      title: 'At the door',
      icon: Icons.door_front_door_outlined,
      color: Neon.violet,
      trailing: knocks.isEmpty ? null : Text('${knocks.length}', style: const TextStyle(color: Neon.violet, fontWeight: FontWeight.w700)),
      rows: [
        if (knocks.isEmpty)
          const CardNote('No one is waiting. People who use an invite wait here until you let them in.')
        else
          for (final k in knocks)
            ListTile(
              key: ValueKey('knock-${k.id}'),
              dense: true,
              leading: const Icon(Icons.person_outline, color: Neon.violet),
              title: Text(k.handle, style: Neon.code(size: 13)),
              subtitle: Text('from ${k.address}', style: const TextStyle(fontSize: 12, color: Neon.dim)),
              trailing: Row(mainAxisSize: MainAxisSize.min, children: [
                TextButton(
                  key: ValueKey('knock-refuse-${k.id}'),
                  onPressed: () {
                    Haptics.tap();
                    session.link.refuse(k.id);
                  },
                  style: TextButton.styleFrom(foregroundColor: Neon.pink),
                  child: const Text('Refuse'),
                ),
                FilledButton(
                  key: ValueKey('knock-admit-${k.id}'),
                  onPressed: () {
                    Haptics.tap();
                    session.link.admit(k.id);
                  },
                  child: const Text('Let in'),
                ),
              ]),
            ),
      ],
    );
  }
}
