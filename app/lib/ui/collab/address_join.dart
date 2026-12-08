// The session sheet's address sections: Join by address (ask a host on any network for its sessions, check its key
// the first time, then join through the consent) and Saved servers (the hosts joined or paired before, and pairing a
// caw-server with the link its QR code carries or its pairing code).
import 'dart:async';

import 'package:caw_collab/caw_collab.dart';
import 'package:caw_collab/server.dart' show PairLink;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../model/collab/link.dart';
import '../../model/collab/session.dart';
import '../haptics.dart';
import '../kit/controls.dart';
import '../theme.dart';
import 'consent_sheet.dart';
import 'session_card.dart';

class AddressJoinSections extends StatefulWidget {
  const AddressJoinSections({super.key, required this.session});
  final CollabSession session;

  @override
  State<AddressJoinSections> createState() => _AddressJoinSectionsState();
}

class _AddressJoinSectionsState extends State<AddressJoinSections> {
  final _address = TextEditingController();
  final _pair = TextEditingController();
  AddressCheck? _check;
  String? _error, _pairError, _paired;
  bool _checking = false, _pairing = false;
  List<KnownHost> _saved = const [];
  StreamSubscription<void>? _sub;

  NetworkLink get net => widget.session.link as NetworkLink;

  @override
  void initState() {
    super.initState();
    unawaited(_loadSaved());
    _sub = widget.session.link.changes.listen((_) => unawaited(_loadSaved()));
  }

  @override
  void dispose() {
    unawaited(_sub?.cancel());
    _address.dispose();
    _pair.dispose();
    super.dispose();
  }

  Future<void> _loadSaved() async {
    try {
      final s = await net.savedHosts();
      if (mounted) setState(() => _saved = s);
    } on Object {
      // Nothing saved can be read: the list stays as it was.
    }
  }

  Future<void> _checkAddress([String? text]) async {
    Haptics.tap();
    if (text != null) _address.text = text;
    setState(() {
      _checking = true;
      _error = null;
      _check = null;
    });
    try {
      final c = await net.checkAddress(_address.text);
      if (mounted) setState(() => _check = c);
    } on CollabLinkError catch (e) {
      if (mounted) setState(() => _error = e.message);
    } finally {
      if (mounted) setState(() => _checking = false);
    }
  }

  Future<void> _trust() async {
    Haptics.tap();
    final c = _check;
    if (c == null) return;
    await net.trustHost(c);
    await _checkAddress(c.address.key);
  }

  Future<void> _join(AddressCheck c, int i) async {
    Haptics.tap();
    final consent = await showAddressJoinConsent(context, host: c.address.key, fingerprint: c.fingerprint);
    if (consent == null || !mounted) return;
    try {
      await net.joinAddress(c, name: consent.name, password: consent.password, session: i);
    } on CollabLinkError catch (e) {
      if (mounted) setState(() => _error = e.message);
    }
  }

  /// A pairing link (what the server's QR code carries), or a code for the server checked and trusted above.
  Future<void> _doPair() async {
    Haptics.tap();
    final text = _pair.text.trim();
    PairLink link;
    if (text.startsWith(PairLink.prefix)) {
      try {
        link = PairLink.parse(text);
      } on FormatException {
        setState(() => _pairError = 'That isn\'t a whole pairing link: copy it again from the server.');
        return;
      }
    } else {
      final c = _check;
      if (c == null || c.trust != HostTrust.trusted) {
        setState(() => _pairError = 'Type the server\'s address under Join by address, check it and trust its key first '
            '(the server prints its key next to the code).');
        return;
      }
      link = PairLink(candidates: [c.address.candidate], fingerprint: c.fingerprint, code: text);
    }
    setState(() {
      _pairing = true;
      _pairError = null;
      _paired = null;
    });
    try {
      await net.pairServer(link);
      final at = link.candidates.first;
      if (mounted) {
        setState(() {
          _paired = 'Paired with the server at ${HostAddress(at.host, at.port).key}. It\'s saved here, so joining it needs no key check.';
          _pair.clear();
        });
      }
    } on CollabLinkError catch (e) {
      if (mounted) setState(() => _pairError = e.message);
    } finally {
      if (mounted) setState(() => _pairing = false);
    }
  }

  Future<void> _paste(TextEditingController c) async {
    final t = (await Clipboard.getData(Clipboard.kTextPlain))?.text?.trim();
    if (mounted && t != null && t.isNotEmpty) setState(() => c.text = t);
  }

  @override
  Widget build(BuildContext context) {
    final busy = widget.session.busy;
    final c = _check;
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      SessionCard(
        key: const ValueKey('address-card'),
        title: 'Join by address',
        icon: Icons.travel_explore,
        color: Neon.violet,
        rows: [
          const CardNote('For a host on another network, or a server: type its address, like 203.0.113.5 or jam.example.org:7420.',
              icon: Icons.public),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8),
            child: TextField(
              key: const ValueKey('address-field'),
              controller: _address,
              keyboardType: TextInputType.url,
              autocorrect: false,
              style: Neon.code(size: 13),
              onChanged: (_) => setState(() {
                _error = null;
                _check = null;
              }),
              onSubmitted: (_) => _checkAddress(),
              decoration: const InputDecoration(labelText: 'Address', hintText: 'host or host:port'),
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(8, 6, 8, 6),
            child: Align(
              alignment: Alignment.centerLeft,
              child: KitButton(
                key: const ValueKey('address-check'),
                label: _checking ? 'Asking the host…' : 'Find its sessions',
                icon: Icons.search,
                onPressed: _checking || _address.text.trim().isEmpty ? null : _checkAddress,
              ),
            ),
          ),
          if (_error != null) CardNote(_error!, key: const ValueKey('address-error'), color: Neon.pink, icon: Icons.error_outline),
          if (c != null) ..._result(c, busy),
        ],
      ),
      SessionCard(
        key: const ValueKey('servers-card'),
        title: 'Saved servers',
        icon: Icons.dns_outlined,
        color: Neon.blue,
        rows: [
          if (_saved.isEmpty)
            const CardNote('Hosts you join by address or servers you pair show here.', icon: Icons.bookmark_border)
          else
            for (final h in _saved)
              KitRow(
                key: ValueKey('saved-${h.address.key}'),
                icon: Icons.dns_outlined,
                iconColor: Neon.blue,
                title: h.name ?? h.address.key,
                subtitle: '${h.name == null ? '' : '${h.address.key} · '}key ${h.fingerprint.substring(0, 8)}…',
                onTap: () => _checkAddress(h.address.key),
                trailing: KitIconButton(
                  key: ValueKey('saved-forget-${h.address.key}'),
                  icon: Icons.delete_outline,
                  tooltip: 'Forget this server',
                  onPressed: () => unawaited(net.forgetHost(h.address)),
                ),
              ),
          const Padding(padding: EdgeInsets.fromLTRB(8, 8, 8, 0), child: KitHeading('Pair a server')),
          const CardNote(
              'Claim your own caw-server: scan the QR code it shows with your camera app and paste the link here, '
              'or check its address above and type its pairing code.',
              icon: Icons.qr_code_2),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8),
            child: TextField(
              key: const ValueKey('pair-field'),
              controller: _pair,
              autocorrect: false,
              style: Neon.code(size: 12),
              maxLength: PairLink.maxLength,
              onChanged: (_) => setState(() => _pairError = null),
              decoration: InputDecoration(
                labelText: 'Pairing link or code',
                hintText: 'caw://pair?… or XXXXX-XXXXX',
                counterText: '',
                suffixIcon: IconButton(key: const ValueKey('pair-paste'), icon: const Icon(Icons.content_paste), onPressed: () => _paste(_pair)),
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(8, 6, 8, 8),
            child: Align(
              alignment: Alignment.centerLeft,
              child: KitButton(
                key: const ValueKey('pair-start'),
                label: _pairing ? 'Pairing…' : 'Pair',
                icon: Icons.link,
                onPressed: _pairing || _pair.text.trim().isEmpty ? null : _doPair,
              ),
            ),
          ),
          if (_pairError != null) CardNote(_pairError!, key: const ValueKey('pair-error'), color: Neon.pink, icon: Icons.error_outline),
          if (_paired != null) CardNote(_paired!, key: const ValueKey('pair-done'), color: Neon.green, icon: Icons.check_circle_outline),
        ],
      ),
    ]);
  }

  List<Widget> _result(AddressCheck c, bool busy) {
    final trusted = c.trust == HostTrust.trusted;
    return [
      if (c.versionProblem != null)
        CardNote(c.versionProblem!.message, key: const ValueKey('address-version'), color: Neon.pink, icon: Icons.update),
      if (!trusted)
        Padding(
          key: ValueKey('address-trust-${c.trust.name}'),
          padding: const EdgeInsets.fromLTRB(8, 0, 8, 6),
          child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            KitNote(
                c.trust == HostTrust.changed
                    ? 'This host\'s key changed since you last joined: someone else may be answering. Trust the new key '
                        'only if the host confirms it.'
                    : 'First time here. Ask the host to read out the key on their screen (Live session, Hosting, Advanced) '
                        'and compare it with this one:',
                color: c.trust == HostTrust.changed ? Neon.pink : Neon.yellow),
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 6),
              child: SelectableText(c.fingerprintText, key: const ValueKey('address-key'), style: Neon.code(size: 12)),
            ),
            for (final other in c.conflicts)
              CardNote('${other.name ?? other.address.key} answered at this address before with another key.',
                  color: Neon.yellow, icon: Icons.warning_amber),
            Align(
              alignment: Alignment.centerLeft,
              child: KitButton(
                key: const ValueKey('address-trust'),
                label: c.trust == HostTrust.changed ? 'Trust the new key' : 'The key matches: trust it',
                icon: Icons.verified_user_outlined,
                onPressed: _trust,
              ),
            ),
          ]),
        ),
      if (c.status.sessions.isEmpty)
        const CardNote('This host runs no session right now.', key: ValueKey('address-none'))
      else
        for (final (i, s) in c.status.sessions.indexed)
          KitRow(
            key: ValueKey('address-session-$i'),
            icon: Icons.groups_outlined,
            iconColor: Neon.violet,
            title: s.name ?? (c.savedName ?? 'A session'),
            subtitle: [
              switch (s.access) {
                HostAccess.open => 'Open to join',
                HostAccess.password => 'Needs its password',
                HostAccess.invite => 'Needs an invite: ask the host for one',
              },
              if (s.members != null) '${s.members}${s.maxMembers == null ? '' : ' of ${s.maxMembers}'} in it',
            ].join(' · '),
            trailing: KitButton(
              key: ValueKey('address-join-$i'),
              label: 'Join',
              tone: KitTone.primary,
              onPressed: !trusted || busy || c.versionProblem != null || s.access == HostAccess.invite || s.sessionId == null
                  ? null
                  : () => _join(c, i),
            ),
          ),
    ];
  }
}
