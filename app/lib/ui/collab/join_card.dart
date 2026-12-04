// The session sheet's Join card: sessions listed nearby (a name from anyone on the network, so never trusted) and the
// invite link to paste, which alone says where to connect and which key to pin; every join goes through the consent.
import 'dart:async';

import 'package:caw_collab/caw_collab.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../model/collab/link.dart';
import '../../model/collab/session.dart';
import '../../platform/nsd.dart';
import '../haptics.dart';
import '../theme.dart';
import 'consent_sheet.dart';
import 'session_card.dart';

class JoinCard extends StatefulWidget {
  const JoinCard({super.key, required this.session});
  final CollabSession session;

  @override
  State<JoinCard> createState() => _JoinCardState();
}

class _JoinCardState extends State<JoinCard> {
  final _invite = TextEditingController();
  final _focus = FocusNode();
  DiscoveredSession? _picked;
  String? _error;
  bool _listing = false;

  CollabLink get link => widget.session.link;

  @override
  void initState() {
    super.initState();
    unawaited(link.startDiscovery().then((ok) {
      if (mounted) setState(() => _listing = ok);
    }));
  }

  @override
  void dispose() {
    unawaited(link.stopDiscovery());
    _invite.dispose();
    _focus.dispose();
    super.dispose();
  }

  Future<void> _paste() async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final t = data?.text?.trim();
    if (!mounted) return;
    if (t != null && t.isNotEmpty) setState(() => _invite.text = t);
  }

  void _pick(DiscoveredSession s) {
    Haptics.tap();
    setState(() {
      _picked = s;
      _error = null;
    });
    _focus.requestFocus();
  }

  Future<void> _join() async {
    final InviteLink invite;
    try {
      invite = InviteLink.parse(_invite.text.trim());
    } on InviteFormatError catch (e) {
      setState(() => _error = 'That isn\'t a C.A.W invite (${e.message}).');
      return;
    }
    setState(() => _error = null);
    final consent = await showJoinConsent(context, invite);
    if (consent == null || !mounted) return;
    try {
      await widget.session.join(invite, name: consent.name, password: consent.password);
    } on CollabLinkError catch (e) {
      if (mounted) setState(() => _error = e.message);
    }
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: widget.session,
        builder: (context, _) {
          final nearby = link.nearby;
          final picked = _picked;
          final busy = widget.session.busy;
          final mismatch = picked != null && _invite.text.isNotEmpty && _mismatch(picked);
          return SessionCard(
            key: const ValueKey('join-card'),
            title: 'Join',
            icon: Icons.login,
            color: Neon.blue,
            rows: [
              if (nearby.isEmpty)
                CardNote(_listing ? 'Looking for sessions on this network…' : 'Nothing is listed nearby here: paste an invite.',
                    icon: Icons.radar)
              else
                for (final s in nearby)
                  ListTile(
                    key: ValueKey('nearby-${s.serviceName}'),
                    dense: true,
                    selected: identical(s, picked),
                    leading: Icon(Icons.cell_tower, color: s.compatible ? Neon.blue : Neon.dim, size: 20),
                    title: Text(s.displayName),
                    subtitle: Text(
                        s.compatible ? '${s.address}:${s.port} · ask its host for the invite' : 'Needs another C.A.W version',
                        style: const TextStyle(fontSize: 12, color: Neon.dim)),
                    onTap: s.compatible ? () => _pick(s) : null,
                  ),
              if (picked != null)
                const CardNote('A name listed nearby can be anyone\'s: joining takes the host\'s invite, which proves its key.',
                    icon: Icons.shield_outlined, color: Neon.yellow),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 8),
                child: TextField(
                  key: const ValueKey('join-invite'),
                  controller: _invite,
                  focusNode: _focus,
                  minLines: 1,
                  maxLines: 3,
                  maxLength: InviteLink.maxLength,
                  style: Neon.code(size: 12),
                  onChanged: (_) => setState(() => _error = null),
                  decoration: InputDecoration(
                    labelText: 'Invite link',
                    hintText: 'caw://join?…',
                    counterText: '',
                    suffixIcon: IconButton(key: const ValueKey('join-paste'), icon: const Icon(Icons.content_paste), onPressed: _paste),
                  ),
                ),
              ),
              if (mismatch)
                const CardNote('This invite is for another device than the one picked; C.A.W joins the invite\'s.',
                    icon: Icons.info_outline, color: Neon.yellow),
              if (_error != null || link.problem != null)
                CardNote(_error ?? link.problem!, key: const ValueKey('join-error'), color: Neon.pink, icon: Icons.error_outline),
              Padding(
                padding: const EdgeInsets.fromLTRB(8, 4, 8, 8),
                child: FilledButton.icon(
                  key: const ValueKey('join-start'),
                  onPressed: busy || _invite.text.trim().isEmpty ? null : _join,
                  icon: const Icon(Icons.login),
                  label: Text(switch (widget.session.phase) {
                    SessionPhase.connecting => 'Connecting…',
                    SessionPhase.knocking => 'Waiting for the host to let you in…',
                    _ => 'Join',
                  }),
                ),
              ),
              if (widget.session.phase == SessionPhase.connecting || widget.session.phase == SessionPhase.knocking)
                Padding(
                  padding: const EdgeInsets.fromLTRB(8, 0, 8, 8),
                  child: OutlinedButton.icon(
                    key: const ValueKey('join-cancel'),
                    onPressed: () {
                      Haptics.tap();
                      unawaited(widget.session.cancelJoin());
                    },
                    icon: const Icon(Icons.close),
                    label: const Text('Cancel'),
                  ),
                ),
            ],
          );
        },
      );

  bool _mismatch(DiscoveredSession s) {
    try {
      final i = InviteLink.parse(_invite.text.trim());
      return i.port != s.port || !i.addresses.contains(s.address);
    } on InviteFormatError {
      return false;
    }
  }
}
