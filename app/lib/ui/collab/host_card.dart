// The session sheet's Host card: the session's name, who can join (this network only, or across networks with an
// invite or a password, which also hosts on mobile data), the lobby and password, contribution rights and LAN
// listing, with the invite and member defaults under Advanced, and the button that starts hosting. On a phone
// without Wi-Fi it explains how to host instead of failing.
import 'dart:async';

import 'package:caw_collab/caw_collab.dart';
import 'package:flutter/material.dart';

import '../../model/collab/link.dart';
import '../../model/collab/network_settings.dart' show CrossNetworkSettings;
import '../../model/collab/rights.dart';
import '../../model/collab/session.dart';
import '../../platform/nsd.dart' show NsdLimits, defaultSessionName;
import '../haptics.dart';
import '../kit/controls.dart';
import '../motion.dart';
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

  /// Whether this device can host for its own network (Wi-Fi or Ethernet); null until known or without a network
  /// link.
  bool? _here;

  HostDraft get d => widget.session.draft;
  NetworkLink? get _net => switch (widget.session.link) { final NetworkLink n => n, _ => null };
  WhoCanJoin get _who => d.who ?? WhoCanJoin.thisNetwork;

  @override
  void initState() {
    super.initState();
    final n = _net;
    if (n != null) unawaited(_look(n, seed: true));
  }

  /// Reads the remembered choice (once, when none is made yet) and whether this network can be hosted on.
  Future<void> _look(NetworkLink n, {bool seed = false}) async {
    NetAdmission? saved;
    bool? here;
    try {
      if (seed) saved = (await n.networkSettings()).admission;
      here = await n.canHostThisNetwork();
    } on Object {
      // Unknown: hosting says what went wrong if it does.
    }
    if (!mounted) return;
    setState(() {
      if (saved != null) d.who ??= WhoCanJoin.of(saved);
      _here = here;
    });
  }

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
    d.who = _who;
    final problem = d.problem();
    setState(() => _error = problem);
    if (problem != null) return;
    final n = _net;
    if (_who == WhoCanJoin.thisNetwork && n != null) {
      // Not on Wi-Fi now: the card explains how to host on mobile data instead of a failed start.
      await _look(n);
      if (_here == false) return;
    }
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
        sessionChoice<WhoCanJoin>('who', 'Who can join', null, _who, const [
          (WhoCanJoin.thisNetwork, 'This network only'),
          (WhoCanJoin.invite, 'People with an invite'),
          (WhoCanJoin.password, 'With a password'),
        ], (v) => _set(() {
          d.who = v;
          _error = null;
        }), defaultLabel: 'this network only', wrap: true),
        AnimatedSize(
          duration: Motion.move(Motion.panel, Motion.of(context)),
          curve: Curves.easeOutCubic,
          alignment: Alignment.topCenter,
          child: Column(key: ValueKey('who-${_who.name}'), crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            ...switch (_who) {
              WhoCanJoin.thisNetwork => [
                  if (_here == false) _mobileData() else
                    const CardNote('Devices on the same Wi-Fi or Ethernet. Hosting needs Wi-Fi or Ethernet.',
                        key: ValueKey('who-note'), icon: Icons.wifi),
                  sessionChoice<Lobby>('lobby', 'On this network', null, d.lobby,
                      const [(Lobby.private, 'Invited only'), (Lobby.public, 'Anyone nearby')], (v) => _set(() => d.lobby = v),
                      defaultLabel: 'invited only'),
                  if (d.lobby == Lobby.private) _passwordField(required: false),
                ],
              WhoCanJoin.invite => [
                  const CardNote('Works on mobile data: people join over the internet with your invite. '
                      'You let each one in, and the sheet shows whether others can reach you once you host.',
                      key: ValueKey('who-note'), icon: Icons.public, color: Neon.green),
                ],
              WhoCanJoin.password => [
                  const CardNote('Works on mobile data: people join over the internet with your invite or the password. '
                      'The sheet shows whether others can reach you once you host.',
                      key: ValueKey('who-note'), icon: Icons.public, color: Neon.green),
                  _passwordField(required: true),
                ],
            },
          ]),
        ),
        sessionChoice<ContributionRights>('rights', 'Contribution rights', d.rights.notice, d.rights,
            [for (final r in ContributionRights.values) (r, r.label)], (v) => _set(() => d.rights = v),
            defaultLabel: ContributionRights.ownerReserved.label.toLowerCase(), wrap: true),
        sessionSwitch('advertise', 'List it nearby', 'Devices on this Wi-Fi see its name; joining still needs an invite.',
            d.advertise, (v) => _set(() => d.advertise = v), defaultOn: defaults.advertise),
        const CardNote('Only the host and people they give a copy to keep the song.', icon: Icons.gavel),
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
        if (_error != null) CardNote(_error!, key: const ValueKey('host-error'), color: Neon.pink, icon: Icons.error_outline),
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

  Widget _passwordField({required bool required}) => Padding(
        padding: const EdgeInsets.fromLTRB(8, 0, 8, 4),
        child: TextField(
          key: const ValueKey('host-password'),
          controller: _password,
          obscureText: true,
          decoration: InputDecoration(
              labelText: required ? 'Password' : 'Password (optional)',
              helperMaxLines: 2,
              helperText: required
                  ? 'At least ${CrossNetworkSettings.minPasswordChars} characters, or ${CrossNetworkSettings.minPassphraseWords} words.'
                  : 'Lets people join without an invite. Default: none (invites only).'),
          onChanged: (v) => _set(() {
            d.password = v;
            _error = null;
          }),
        ),
      );

  /// This network only, on a device without Wi-Fi or Ethernet: why it can't host so, and the way that works.
  Widget _mobileData() => Padding(
        key: const ValueKey('host-mobile-data'),
        padding: const EdgeInsets.fromLTRB(8, 4, 8, 6),
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          const KitNote('You\'re not on Wi-Fi, so this phone can\'t host for this network only. To host on mobile data, '
              'let people join with an invite: they join over the internet.', color: Neon.yellow),
          const SizedBox(height: 6),
          Align(
            alignment: Alignment.centerLeft,
            child: KitButton(
              key: const ValueKey('host-use-invites'),
              label: 'Host with an invite',
              icon: Icons.public,
              tone: KitTone.primary,
              onPressed: () => _set(() {
                d.who = WhoCanJoin.invite;
                _error = null;
              }),
            ),
          ),
        ]),
      );
}
