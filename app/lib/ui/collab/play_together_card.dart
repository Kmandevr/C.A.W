// Play together's screens (owner, 2026-12-09: these exact designs): the Play together card in the session sheet
// beside Chat, showing its state ("Off", "Leading", "Following Kim") with Ask to lead and a way to stop or leave;
// the Accept / Decline banner at the top of the app ("Kim asks to lead playback"); and the transport's small chip
// ("● Following Kim", "Leading") while it is on. Each animates in and out through the theme's motion tokens.
import 'package:caw_collab/caw_collab.dart' show PlayClient, PlayWhy;
import 'package:flutter/material.dart';

import '../../model/collab/session.dart';
import '../glass.dart';
import '../kit/controls.dart';
import '../motion.dart';
import '../theme.dart';
import '../tokens.dart';
import 'collab_scope.dart';
import 'session_card.dart';

/// Play together's state in a word or two: "Off", "Asking…", "Leading", "Following Kim".
String playStateLabel(CollabSession s, PlayClient c) {
  if (c.leading) return 'Leading';
  final f = c.followed;
  if (f != null) return 'Following ${s.playName(f)}';
  if (c.asking) return 'Asking…';
  return 'Off';
}

/// Why play together last ended or a request closed, in a line.
String? playWhyText(String? why) => switch (why) {
      PlayWhy.ended => 'Play together ended.',
      PlayWhy.left => 'The leader left the session: play together ended.',
      PlayWhy.declined => 'Everyone declined.',
      PlayWhy.expired => 'Nobody answered in time.',
      PlayWhy.cancelled => 'The request was taken back.',
      PlayWhy.alone => 'Nobody follows any more: play together ended.',
      _ => null,
    };

String _names(CollabSession s, Iterable<String> ids) {
  final n = [for (final id in ids) s.playName(id)];
  if (n.length <= 1) return n.join();
  return '${n.sublist(0, n.length - 1).join(', ')} and ${n.last}';
}

/// The session sheet's Play together card: hidden until the host's protocol is known; a note with a host too old.
class PlayTogetherCard extends StatefulWidget {
  const PlayTogetherCard({super.key, required this.session});
  final CollabSession session;

  @override
  State<PlayTogetherCard> createState() => _PlayTogetherCardState();
}

class _PlayTogetherCardState extends State<PlayTogetherCard> {
  String? _error;

  void _do(String? Function() action) => setState(() => _error = action());

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: widget.session,
        builder: (context, _) {
          final s = widget.session;
          final c = s.play;
          final level = Motion.of(context);
          if (c == null && !s.playUnsupported) return const SizedBox.shrink(key: ValueKey('play-card-none'));
          final label = c == null ? 'Off' : playStateLabel(s, c);
          final on = c != null && (c.leading || c.following);
          return SessionCard(
            key: const ValueKey('play-card'),
            title: 'Play together',
            icon: Icons.sync,
            color: Neon.green,
            trailing: Padding(
              padding: const EdgeInsets.only(right: 6),
              child: AnimatedSwitcher(
                duration: Motion.fade(Motion.standard, level),
                child: Text(label,
                    key: ValueKey('play-state-$label'),
                    style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w700, color: on ? Neon.green : Neon.dim)),
              ),
            ),
            rows: [
              AnimatedSize(
                duration: Motion.move(Motion.panel, level),
                curve: Curves.easeOutCubic,
                alignment: Alignment.topCenter,
                child: AnimatedSwitcher(
                  duration: Motion.fade(Motion.standard, level),
                  child: c == null
                      ? const CardNote('The host runs an older C.A.W without play together: ask them to update.',
                          key: ValueKey('play-unavailable'), icon: Icons.info_outline)
                      : _body(s, c),
                ),
              ),
              AnimatedSwitcher(
                duration: Motion.fade(Motion.standard, level),
                child: (_error ?? c?.problem) == null
                    ? const SizedBox(width: double.infinity, key: ValueKey('play-ok'))
                    : CardNote((_error ?? c?.problem)!, key: const ValueKey('play-problem'), color: Neon.pink, icon: Icons.error_outline),
              ),
            ],
          );
        },
      );

  Widget _buttons(List<Widget> buttons) => Padding(
        padding: const EdgeInsets.fromLTRB(8, 2, 8, 6),
        child: Wrap(spacing: Space.s, runSpacing: Space.s, alignment: WrapAlignment.end, children: buttons),
      );

  Widget _body(CollabSession s, PlayClient c) {
    final st = c.state;
    final rows = <Widget>[];
    final String key;
    if (c.leading) {
      key = 'leading';
      rows.add(CardNote('Your Play, Stop and position drive ${_names(s, st.followers.keys)}.', icon: Icons.sync, color: Neon.green));
      if (c.asking) rows.add(CardNote('Waiting for ${_names(s, st.asked)} to answer.', icon: Icons.hourglass_top));
      rows.add(_buttons([
        if (!c.asking)
          KitButton(key: const ValueKey('play-ask'), label: 'Ask the others', icon: Icons.person_add_alt, onPressed: () => _do(s.askToLead)),
        KitButton(key: const ValueKey('play-end'), label: 'Stop leading', icon: Icons.stop_circle_outlined, tone: KitTone.danger,
            onPressed: () => _do(s.endPlay)),
      ]));
    } else if (c.following) {
      key = 'following';
      final who = s.playName(c.followed!);
      rows.add(CardNote('$who\'s Play, Stop and position drive yours. Your own transport waits until you stop following.',
          icon: Icons.sync, color: Neon.green));
      rows.add(_buttons([
        KitButton(key: const ValueKey('play-end'), label: 'Stop following', icon: Icons.logout, tone: KitTone.danger,
            onPressed: () => _do(s.endPlay)),
      ]));
    } else if (c.askedBy != null) {
      key = 'asked';
      rows.add(CardNote('${s.playName(c.askedBy!)} asks to lead playback.', icon: Icons.campaign_outlined, color: Neon.green));
      rows.add(_buttons([
        KitButton(key: const ValueKey('play-decline'), label: 'Decline', onPressed: () => _do(() => s.answerPlay(accept: false))),
        KitButton(key: const ValueKey('play-accept'), label: 'Accept', tone: KitTone.primary,
            onPressed: () => _do(() => s.answerPlay(accept: true))),
      ]));
    } else if (c.asking) {
      key = 'asking';
      rows.add(CardNote('Waiting for ${_names(s, st.asked)} to answer.', icon: Icons.hourglass_top));
      rows.add(_buttons([
        KitButton(key: const ValueKey('play-end'), label: 'Take it back', onPressed: () => _do(s.endPlay)),
      ]));
    } else {
      key = 'off';
      final other = st.leader ?? st.asker;
      final why = playWhyText(c.why);
      if (why != null) rows.add(CardNote(why, key: const ValueKey('play-why'), icon: Icons.info_outline));
      rows.add(CardNote(
          st.leader != null
              ? '${s.playName(st.leader!)} leads playback now.'
              : other != null
                  ? '${s.playName(other)} is asking to lead.'
                  : 'Ask to lead: everyone who accepts hears your Play, Stop and position as their own.',
          icon: Icons.sync));
      rows.add(_buttons([
        KitButton(
            key: const ValueKey('play-ask'),
            label: 'Ask to lead',
            icon: Icons.campaign_outlined,
            tone: KitTone.primary,
            onPressed: other == null ? () => _do(s.askToLead) : null),
      ]));
    }
    if (st.unsupported.isNotEmpty) {
      rows.add(CardNote('Not supported by ${_names(s, st.unsupported)} (an older C.A.W).',
          key: const ValueKey('play-unsupported'), icon: Icons.block, color: Neon.yellow));
    }
    return Column(key: ValueKey('play-$key'), crossAxisAlignment: CrossAxisAlignment.stretch, children: rows);
  }
}

/// The banner at the top of the app while someone asks this device to follow: "Kim asks to lead playback", with
/// Decline and Accept. Nothing otherwise (outside a session, or with the flag off).
class PlayRequestBanner extends StatelessWidget {
  const PlayRequestBanner({super.key, this.session});

  /// The session (default: the app's, [CollabScope]).
  final CollabSession? session;

  @override
  Widget build(BuildContext context) {
    final s = session ?? CollabScope.of(context);
    if (s == null) return const SizedBox.shrink();
    return ListenableBuilder(
      listenable: s,
      builder: (context, _) {
        final level = Motion.of(context);
        final who = s.play?.askedBy;
        return AnimatedSize(
          duration: Motion.move(Motion.panel, level),
          curve: Curves.easeOutCubic,
          alignment: Alignment.topCenter,
          child: AnimatedSwitcher(
            duration: Motion.fade(Motion.standard, level),
            child: who == null
                ? const SizedBox(width: double.infinity, key: ValueKey('play-banner-none'))
                : Padding(
                    key: const ValueKey('play-banner'),
                    padding: const EdgeInsets.fromLTRB(8, 6, 8, 2),
                    child: SizedBox(
                      width: double.infinity,
                      child: GlassPanel(
                        radius: Radii.l,
                        tint: Neon.green,
                        child: Material(
                          type: MaterialType.transparency,
                          child: Padding(
                            padding: const EdgeInsets.fromLTRB(12, 4, 6, 4),
                            child: LayoutBuilder(builder: (context, box) {
                              final text = Row(children: [
                                const Icon(Icons.sync, size: 18, color: Neon.green),
                                const SizedBox(width: 8),
                                Expanded(
                                  child: Text('${s.playName(who)} asks to lead playback',
                                      key: const ValueKey('play-banner-text'),
                                      style: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w700, color: Neon.text)),
                                ),
                              ]);
                              final buttons = Row(mainAxisSize: MainAxisSize.min, children: [
                                KitButton(
                                    key: const ValueKey('play-banner-decline'),
                                    label: 'Decline',
                                    onPressed: () => s.answerPlay(accept: false)),
                                const SizedBox(width: Space.s),
                                KitButton(
                                    key: const ValueKey('play-banner-accept'),
                                    label: 'Accept',
                                    tone: KitTone.primary,
                                    onPressed: () => s.answerPlay(accept: true)),
                              ]);
                              // A phone puts the buttons under the line; a wide screen beside it.
                              if (box.maxWidth < 480) {
                                return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                                  Padding(padding: const EdgeInsets.symmetric(vertical: 6), child: text),
                                  Align(alignment: Alignment.centerRight, child: buttons),
                                ]);
                              }
                              return Row(children: [Expanded(child: text), buttons]);
                            }),
                          ),
                        ),
                      ),
                    ),
                  ),
          ),
        );
      },
    );
  }
}

/// The transport's chip while play together is on: "● Following Kim" or "Leading"; a tap opens the session sheet.
class PlayTogetherChip extends StatelessWidget {
  const PlayTogetherChip({super.key, this.session, this.onTap});
  final CollabSession? session;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final s = session ?? CollabScope.of(context);
    if (s == null) return const SizedBox.shrink();
    return ListenableBuilder(
      listenable: s,
      builder: (context, _) {
        final level = Motion.of(context);
        final c = s.play;
        final f = c?.followed;
        final text = c == null ? null : c.leading ? 'Leading' : f != null ? 'Following ${s.playName(f)}' : null;
        return AnimatedSwitcher(
          duration: Motion.fade(Motion.standard, level),
          transitionBuilder: (child, a) => ScaleTransition(scale: a, child: FadeTransition(opacity: a, child: child)),
          child: text == null
              ? const SizedBox.shrink(key: ValueKey('play-chip-none'))
              : Padding(
                  key: ValueKey('play-chip-$text'),
                  padding: const EdgeInsets.symmetric(horizontal: 4),
                  child: Tooltip(
                    message: f != null ? 'Play together: ${s.playName(f)} leads your transport' : 'Play together: you lead',
                    child: InkWell(
                      key: const ValueKey('play-chip'),
                      onTap: onTap,
                      borderRadius: BorderRadius.circular(12),
                      child: Container(
                        constraints: const BoxConstraints(maxWidth: 150),
                        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                        decoration: BoxDecoration(
                          color: Neon.green.withValues(alpha: 0.16),
                          borderRadius: BorderRadius.circular(12),
                          border: Border.all(color: Neon.green.withValues(alpha: 0.6)),
                        ),
                        child: Row(mainAxisSize: MainAxisSize.min, children: [
                          if (f != null) ...[
                            Container(width: 7, height: 7, decoration: const BoxDecoration(color: Neon.green, shape: BoxShape.circle)),
                            const SizedBox(width: 5),
                          ],
                          Flexible(
                            child: Text(text,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(fontSize: 11.5, fontWeight: FontWeight.w700, color: Neon.green)),
                          ),
                        ]),
                      ),
                    ),
                  ),
                ),
        );
      },
    );
  }
}
