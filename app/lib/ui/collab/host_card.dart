// The session sheet's Host card: the session's name, lobby and password, contribution rights and LAN listing, with
// the invite and member defaults under Advanced, and the button that starts hosting.
import 'package:caw_collab/caw_collab.dart';
import 'package:flutter/material.dart';

import '../../model/collab/link.dart';
import '../../model/collab/rights.dart';
import '../../model/collab/session.dart';
import '../../platform/nsd.dart' show NsdLimits, defaultSessionName;
import '../haptics.dart';
import '../theme.dart';
import 'role_text.dart';
import 'session_card.dart';

class HostCard extends StatefulWidget {
  const HostCard({super.key, required this.session});
  final CollabSession session;

  @override
  State<HostCard> createState() => _HostCardState();
}

class _HostCardState extends State<HostCard> {
  late final _name = TextEditingController(text: widget.session.draft.name);
  late final _password = TextEditingController(text: widget.session.draft.password);
  String? _error;

  HostDraft get d => widget.session.draft;

  @override
  void dispose() {
    _name.dispose();
    _password.dispose();
    super.dispose();
  }

  void _set(VoidCallback f) => setState(f);

  Future<void> _start() async {
    Haptics.tap();
    d.name = _name.text;
    d.password = _password.text;
    setState(() => _error = null);
    try {
      await widget.session.host();
    } on CollabLinkError catch (e) {
      if (mounted) setState(() => _error = e.message);
    }
  }

  @override
  Widget build(BuildContext context) {
    final busy = widget.session.busy;
    final defaults = HostDraft();
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [SessionCard(
      key: const ValueKey('host-card'),
      title: 'Host',
      icon: Icons.cell_tower,
      color: Neon.green,
      rows: [
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8),
          child: TextField(
            key: const ValueKey('host-name'),
            controller: _name,
            maxLength: NsdLimits.maxNameChars,
            decoration: const InputDecoration(
                labelText: 'Session name', hintText: defaultSessionName, counterText: '',
                helperMaxLines: 2,
                helperText: 'Shown nearby and in the notification. Default: "$defaultSessionName", never the project\'s name.'),
            onChanged: (v) => d.name = v,
          ),
        ),
        sessionChoice<Lobby>('lobby', 'Who may join', null, d.lobby,
            const [(Lobby.private, 'Invited only'), (Lobby.public, 'Anyone nearby')], (v) => _set(() => d.lobby = v),
            defaultLabel: 'invited only'),
        if (d.lobby == Lobby.private)
          Padding(
            padding: const EdgeInsets.fromLTRB(8, 0, 8, 4),
            child: TextField(
              key: const ValueKey('host-password'),
              controller: _password,
              obscureText: true,
              decoration: const InputDecoration(
                  labelText: 'Password (optional)',
                  helperMaxLines: 2,
                  helperText: 'Lets people join without an invite. Default: none (invites only).'),
              onChanged: (v) => d.password = v,
            ),
          ),
        sessionChoice<ContributionRights>('rights', 'Contribution rights', d.rights.notice, d.rights,
            [for (final r in ContributionRights.values) (r, r.label)], (v) => _set(() => d.rights = v),
            defaultLabel: ContributionRights.ownerReserved.label.toLowerCase(), wrap: true),
        sessionSwitch('advertise', 'List it nearby', 'Devices on this Wi-Fi see its name; joining still needs an invite.',
            d.advertise, (v) => _set(() => d.advertise = v), defaultOn: defaults.advertise),
        const CardNote(
            'Local network only: hosting needs Wi-Fi or Ethernet, and only devices on the same network can join. '
            'Only the host and people they give a copy to keep the song.',
            icon: Icons.wifi),
      ],
      advanced: [
        sessionChoice<Role>('invite-role', 'New invites give', roleSummary(d.inviteRole), d.inviteRole, roleChoices,
            (v) => _set(() => d.inviteRole = v), defaultLabel: roleLabel(defaults.inviteRole).toLowerCase()),
        sessionCount('invite-uses', 'Devices per invite', 'How many devices may join with one invite.', d.inviteUses,
            (v) => _set(() => d.inviteUses = v), min: 1, max: 20, defaultValue: defaults.inviteUses),
        sessionChoice<Role>('open-role', 'Joining without an invite gives', 'With the password, or in a session open to anyone nearby.',
            d.openRole, roleChoices, (v) => _set(() => d.openRole = v), defaultLabel: roleLabel(defaults.openRole).toLowerCase()),
        sessionCount('max-members', 'Most people at once', 'You count as one.', d.maxMembers, (v) => _set(() => d.maxMembers = v),
            min: 2, max: 32, defaultValue: defaults.maxMembers),
      ],
    ), Padding(
      padding: const EdgeInsets.fromLTRB(8, 0, 8, 8),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        if (_error != null) CardNote(_error!, color: Neon.pink, icon: Icons.error_outline),
        FilledButton.icon(
          key: const ValueKey('host-start'),
          onPressed: busy ? null : _start,
          icon: busy
              ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
              : const Icon(Icons.play_arrow),
          label: Text(busy ? 'Starting…' : 'Host this session'),
        ),
      ]),
    )]);
  }
}
