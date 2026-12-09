// The live session sheet (behind the collaboration flag): host or join when in no session; while hosting the door,
// invites, the chat, play together and members; as a member the chat, play together, the members and this device's copy rule; and leaving or
// ending, each a glass card of its own.
import 'package:caw_collab/caw_collab.dart' show MemberCopies;
import 'package:flutter/material.dart';

import '../../model/collab/link.dart';
import '../../model/collab/rights.dart';
import '../../model/collab/session.dart';
import '../glass.dart';
import '../haptics.dart';
import '../motion.dart';
import '../theme.dart';
import '../widgets.dart';
import 'address_join.dart';
import 'chat_card.dart';
import 'host_card.dart';
import 'hosting_status.dart';
import 'invites_card.dart';
import 'join_card.dart';
import 'members_card.dart';
import 'play_together_card.dart';
import 'session_card.dart';

/// Opens the session sheet for [session]; [tracks] are the project's tracks the host may assign.
Future<void> showSessionSheet(BuildContext context, CollabSession session, {List<SessionTrack> tracks = const []}) =>
    showGlassSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (c) => Padding(
        padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(c).bottom),
        child: SafeArea(
          top: false,
          child: ConstrainedBox(
            constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(c).height * 0.88),
            child: SessionSheet(session: session, tracks: tracks),
          ),
        ),
      ),
    );

class SessionSheet extends StatelessWidget {
  const SessionSheet({super.key, required this.session, this.tracks = const []});
  final CollabSession session;
  final List<SessionTrack> tracks;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: session,
        builder: (context, _) {
          final phase = session.phase;
          final body = switch (phase) {
            SessionPhase.hosting => _hosting(context),
            SessionPhase.joined => _joined(context),
            SessionPhase.leaving => const Padding(
                key: ValueKey('session-leaving'),
                padding: EdgeInsets.all(24),
                child: Center(child: CircularProgressIndicator()),
              ),
            _ => Column(key: const ValueKey('session-start'), crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                const CardNote('Make music with people: host this song, or join someone\'s with their invite. '
                    'On mobile data too, with an invite.'),
                HostCard(session: session),
                JoinCard(session: session),
                if (session.link is NetworkLink) AddressJoinSections(session: session),
              ]),
          };
          return ListView(
            key: const ValueKey('session-sheet'),
            shrinkWrap: true,
            padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
            children: [
              const Heading('Live session'),
              AnimatedSwitcher(duration: Motion.fade(Motion.panel, Motion.of(context)), child: body),
            ],
          );
        },
      );

  Widget _hosting(BuildContext context) {
    return Column(key: const ValueKey('session-hosting'), crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      HostingStatusCard(session: session),
      KnocksCard(session: session),
      InvitesCard(session: session),
      if (session.hasChat) ChatCard(session: session),
      if (session.hasPlay) PlayTogetherCard(session: session),
      MembersCard(session: session, tracks: tracks),
      _leaveButton(context, hosting: true),
    ]);
  }

  Widget _joined(BuildContext context) {
    final keep = session.mayKeepCopy;
    final rights = session.link.rights;
    if (session.needsConsent) return _rightsChanged(context, rights ?? ContributionRights.ownerReserved);
    return Column(key: const ValueKey('session-joined'), crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      SessionCard(
        key: const ValueKey('joined-status'),
        title: 'In a session',
        icon: Icons.groups,
        color: Neon.blue,
        rows: [
          CardNote((rights ?? ContributionRights.ownerReserved).label, icon: Icons.gavel),
          CardNote(
              keep
                  ? 'The host gave you a copy: you may save, export and keep the song.'
                  : 'Session-only copy: C.A.W doesn\'t save or export it, and removes it when you leave.',
              key: const ValueKey('joined-copy'),
              icon: keep ? Icons.download_done : Icons.lock_clock,
              color: keep ? Neon.green : Neon.yellow),
        ],
      ),
      if (session.hasChat) ChatCard(session: session),
      if (session.hasPlay) PlayTogetherCard(session: session),
      MembersCard(session: session, tracks: tracks),
      _leaveButton(context, hosting: false),
    ]);
  }

  /// The host's own rights (its welcome) are not what the invite said: agree to them again, or leave.
  Widget _rightsChanged(BuildContext context, ContributionRights said) {
    final shown = session.link.invitedRights ?? ContributionRights.ownerReserved;
    final copies = session.link.hostCopies;
    return Column(key: const ValueKey('session-rights-changed'), crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      SessionCard(
        title: 'The host\'s rights differ',
        icon: Icons.gavel,
        color: Neon.yellow,
        rows: [
          CardNote('The invite said "${shown.label}", but the host says:', color: Neon.yellow, icon: Icons.warning_amber),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8),
            child: Text(said.label, key: const ValueKey('rights-host-label'), style: const TextStyle(fontWeight: FontWeight.w700, color: Neon.yellow)),
          ),
          CardNote(said.notice, key: const ValueKey('rights-host-notice')),
          if (copies != null && copies != said.memberCopies)
            CardNote(
                copies == MemberCopies.everyone
                    ? 'The host gives every member a copy of the song.'
                    : copies == MemberCopies.none
                        ? 'The host gives no member a copy unless it chooses to, one person at a time.'
                        : 'The host gives a copy to members whose role carries one.',
                key: const ValueKey('rights-host-copies')),
          const CardNote(copyRule),
          Padding(
            padding: const EdgeInsets.fromLTRB(8, 4, 8, 8),
            child: FilledButton(
              key: const ValueKey('rights-accept'),
              onPressed: () {
                Haptics.tap();
                session.acceptRights();
              },
              child: const Text('I agree to these rights'),
            ),
          ),
        ],
      ),
      _leaveButton(context, hosting: false),
    ]);
  }

  Widget _leaveButton(BuildContext context, {required bool hosting}) => Padding(
        padding: const EdgeInsets.only(top: 8),
        child: OutlinedButton.icon(
          key: const ValueKey('session-leave'),
          style: OutlinedButton.styleFrom(foregroundColor: Neon.pink),
          icon: Icon(hosting ? Icons.stop_circle_outlined : Icons.logout),
          label: Text(hosting ? 'End the session' : 'Leave the session'),
          onPressed: () async {
            Haptics.tap();
            final keep = session.mayKeepCopy;
            final ok = await showDialog<bool>(
              context: context,
              builder: (c) => AlertDialog(
                title: Text(hosting ? 'End the session?' : 'Leave the session?'),
                content: Text(hosting
                    ? 'Everyone is disconnected. Your song stays with you; members without a copy lose theirs.'
                    : keep
                        ? 'You keep your copy of the song.'
                        : 'Your session-only copy and the sounds fetched for it are removed from this device.'),
                actions: [
                  TextButton(onPressed: () => Navigator.pop(c, false), child: const Text('Stay')),
                  FilledButton(
                    key: const ValueKey('session-leave-confirm'),
                    style: FilledButton.styleFrom(backgroundColor: Neon.pink),
                    onPressed: () => Navigator.pop(c, true),
                    child: Text(hosting ? 'End' : 'Leave'),
                  ),
                ],
              ),
            );
            if (ok == true) await session.leave();
          },
        ),
      );
}
