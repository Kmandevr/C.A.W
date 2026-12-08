// The hosted session's status card: its name, whether people can reach it (over the internet, only on this network,
// or not, with why), the STUN question when it comes up, its address, listing and rights, and under Advanced this
// device's key for people joining by address and each path's state.
import 'dart:async';

import 'package:flutter/material.dart';

import '../../model/collab/link.dart';
import '../../model/collab/reachability.dart';
import '../../model/collab/session.dart';
import '../../platform/nsd.dart' show defaultSessionName;
import '../kit/controls.dart';
import '../theme.dart';
import 'session_card.dart';

/// What a reach state looks like: its colour, icon, headline and the line under it.
({Color color, IconData icon, String title, String line}) reachLook(ReachState s) => switch (s) {
      ReachState.internet => (
          color: Neon.green,
          icon: Icons.public,
          title: 'Reachable over the internet',
          line: 'People on other networks can join with your invite.',
        ),
      ReachState.internetUntested => (
          color: Neon.green,
          icon: Icons.public,
          title: 'Probably reachable over the internet',
          line: 'C.A.W can\'t test this from your own device. Send an invite: if it doesn\'t connect, host on Wi-Fi.',
        ),
      ReachState.checking => (
          color: Neon.dim,
          icon: Icons.hourglass_top,
          title: 'Checking how people can reach you…',
          line: 'This takes a few seconds.',
        ),
      ReachState.thisNetwork => (
          color: Neon.blue,
          icon: Icons.wifi,
          title: 'Only on this network',
          line: 'People on the same Wi-Fi or Ethernet can join.',
        ),
      ReachState.notReachable => (
          color: Neon.pink,
          icon: Icons.cloud_off,
          title: 'Not reachable from other networks',
          line: 'People on other networks can\'t connect yet. Why:',
        ),
    };

String _pathName(ReachPath p) => switch (p) {
      ReachPath.lan => 'This network',
      ReachPath.ipv6 => 'IPv6',
      ReachPath.routerMapping => 'Router port',
      ReachPath.stunAddress => 'Public address',
      ReachPath.relay => 'Relay',
    };

class HostingStatusCard extends StatelessWidget {
  const HostingStatusCard({super.key, required this.session});
  final CollabSession session;

  @override
  Widget build(BuildContext context) {
    final l = session.link;
    final d = session.draft;
    final net = switch (l) { final NetworkLink n => n, _ => null };
    final report = net?.reachability;
    final reach = HostReach.of(net?.hostedAdmission, report);
    final look = reachLook(reach.state);
    final key = net?.hostFingerprint;
    return SessionCard(
      key: const ValueKey('hosting-status'),
      title: 'Hosting',
      icon: Icons.cell_tower,
      color: Neon.green,
      rows: [
        ListTile(
          dense: true,
          title: Text(d.name.trim().isEmpty ? defaultSessionName : d.name.trim()),
          subtitle: Text(
              [
                if (l.address != null) l.address!,
                l.advertised ? 'listed nearby' : 'not listed nearby',
                if (l.rights != null) l.rights!.label,
              ].join(' · '),
              style: const TextStyle(fontSize: 12, color: Neon.dim)),
        ),
        if (net != null)
          Padding(
            key: ValueKey('reach-${reach.state.name}'),
            padding: const EdgeInsets.fromLTRB(8, 0, 8, 6),
            child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Icon(look.icon, size: 18, color: look.color),
              const SizedBox(width: 8),
              Expanded(
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text(look.title, key: const ValueKey('reach-title'),
                      style: TextStyle(fontWeight: FontWeight.w700, color: look.color, fontSize: 13.5)),
                  Text(look.line, style: const TextStyle(fontSize: 12, color: Neon.dim)),
                  for (final w in reach.why)
                    Padding(
                      padding: const EdgeInsets.only(top: 2),
                      child: Text('• $w', style: const TextStyle(fontSize: 12, color: Neon.dim)),
                    ),
                ]),
              ),
            ]),
          ),
        if (net != null && net.needsStunConsent) _StunQuestion(net: net),
      ],
      advanced: [
        if (key != null)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8),
            child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
              KitCopyField(key: const ValueKey('host-key'), label: 'This device\'s key', value: key),
              const CardNote('Someone joining by address sees this key the first time: read it out to them to compare.'),
            ]),
          ),
        if (report != null)
          for (final c in report.checks)
            CardNote('${_pathName(c.path)}: ${c.reason.text}${c.address == null ? '' : ' (${c.address})'}',
                key: ValueKey('reach-path-${c.path.name}'),
                icon: switch (c.outcome) {
                  ReachOutcome.worked => Icons.check_circle_outline,
                  ReachOutcome.failed => Icons.block,
                  ReachOutcome.untested => Icons.help_outline,
                },
                color: c.outcome == ReachOutcome.worked ? Neon.green : null),
        if (key == null && report == null)
          const CardNote('Nothing more to show for this session.'),
      ],
    );
  }
}

/// STUN's first-use question (owner, 2026-12-08: asked, never assumed).
class _StunQuestion extends StatelessWidget {
  const _StunQuestion({required this.net});
  final NetworkLink net;

  @override
  Widget build(BuildContext context) => Padding(
        key: const ValueKey('stun-question'),
        padding: const EdgeInsets.fromLTRB(8, 0, 8, 8),
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          const KitNote(
              'Find your internet address? C.A.W can ask a public STUN server (Cloudflare\'s) which address your '
              'connection comes from. That server sees your IP address, nothing else. You can change this in '
              'Settings › Collaboration.',
              color: Neon.blue),
          const SizedBox(height: 6),
          Wrap(spacing: 8, runSpacing: 6, children: [
            KitButton(
              key: const ValueKey('stun-allow'),
              label: 'Ask the server',
              tone: KitTone.primary,
              onPressed: () => unawaited(net.answerStun(true)),
            ),
            KitButton(key: const ValueKey('stun-deny'), label: 'Don\'t ask', onPressed: () => unawaited(net.answerStun(false))),
          ]),
        ]),
      );
}
