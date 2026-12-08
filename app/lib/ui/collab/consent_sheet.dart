// What a joining person reads and agrees to before C.A.W connects: the host's contribution rights, the copy rule
// (only the host and people they give a copy to keep the song) and what can't be taken back, with the name they
// join under. Shown for every join, an invite's or a nearby session's.
import 'package:caw_collab/caw_collab.dart';
import 'package:flutter/material.dart';

import '../../model/collab/rights.dart';
import '../adaptive_sheet.dart';
import '../haptics.dart';
import '../theme.dart';

/// [fingerprint] in groups of four hex digits, eight to a line.
String groupedKey(String fingerprint) {
  final groups = [for (var i = 0; i < fingerprint.length; i += 4) fingerprint.substring(i, i + 4 > fingerprint.length ? fingerprint.length : i + 4)];
  return [for (var i = 0; i < groups.length; i += 8) groups.skip(i).take(8).join(' ')].join('\n');
}

/// What the person agreed to join with.
class JoinConsent {
  const JoinConsent({required this.name, this.password});
  final String name;
  final String? password;
}

/// Asks before joining [invite]; null when the person doesn't join.
Future<JoinConsent?> showJoinConsent(BuildContext context, InviteLink invite, {String name = ''}) =>
    showDialogOrSheet<JoinConsent>(context: context, builder: (_) => JoinConsentSheet(invite: invite, name: name));

/// Asks before joining a session at [host] (joined by address: no invite, so no rights named until the host's
/// welcome, which the sheet then shows and asks about again).
Future<JoinConsent?> showAddressJoinConsent(BuildContext context, {required String host, required String fingerprint}) =>
    showDialogOrSheet<JoinConsent>(context: context, builder: (_) => JoinConsentSheet.at(host: host, fingerprint: fingerprint));

class JoinConsentSheet extends StatefulWidget {
  JoinConsentSheet({super.key, required InviteLink invite, this.name = ''})
      : host = '${invite.addresses.first}:${invite.port}',
        fingerprint = invite.fingerprint,
        terms = invite.terms;

  /// A join by address: the host as typed, the key trusted for it, and no terms.
  const JoinConsentSheet.at({super.key, required this.host, required this.fingerprint, this.terms, this.name = ''});

  /// Where the host is, the key C.A.W pins, and the rights' word the invite named (null: none).
  final String host, fingerprint;
  final String? terms;
  final String name;

  @override
  State<JoinConsentSheet> createState() => _JoinConsentSheetState();
}

class _JoinConsentSheetState extends State<JoinConsentSheet> {
  late final _name = TextEditingController(text: widget.name);
  final _password = TextEditingController();
  bool _agreed = false, _key = false;

  @override
  void dispose() {
    _name.dispose();
    _password.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final rights = ContributionRights.byWire(widget.terms);
    final shown = rights ?? ContributionRights.ownerReserved;
    final pin = widget.fingerprint;
    Widget para(String text, {Color color = Neon.text, double size = 13, Key? key}) => Padding(
          padding: const EdgeInsets.only(bottom: 8),
          child: Text(text, key: key, style: TextStyle(fontSize: size, color: color)),
        );
    return AlertDialog(
      key: const ValueKey('join-consent'),
      title: const Text('Join this session?'),
      scrollable: true,
      content: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        para('Host ${widget.host}, key ${pin.substring(0, 8)}…${pin.substring(56)}. '
            'C.A.W checks this key before it sends anything.', color: Neon.dim, size: 12),
        Align(
          alignment: Alignment.centerLeft,
          child: TextButton(
            key: const ValueKey('consent-key-toggle'),
            style: TextButton.styleFrom(padding: EdgeInsets.zero, visualDensity: VisualDensity.compact),
            onPressed: () {
              Haptics.tap();
              setState(() => _key = !_key);
            },
            child: Text(_key ? 'Hide the full key' : 'Show the full key'),
          ),
        ),
        if (_key)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: SelectableText(groupedKey(pin), key: const ValueKey('consent-key'), style: Neon.code(size: 12)),
          ),
        Text(shown.label, key: const ValueKey('consent-rights'), style: const TextStyle(fontWeight: FontWeight.w700, color: Neon.yellow)),
        const SizedBox(height: 4),
        para(shown.notice, key: const ValueKey('consent-notice')),
        if (rights == null)
          para('The host hasn\'t said which rights apply yet, so treat the song as all rights reserved.',
              color: Neon.dim, size: 12, key: const ValueKey('consent-unstated')),
        const Text('Who keeps the song', style: TextStyle(fontWeight: FontWeight.w700)),
        const SizedBox(height: 4),
        para(copyRule, key: const ValueKey('consent-copy-rule')),
        para(copyCaveat, color: Neon.dim, size: 12),
        para('The host and the others see the name you give and your device\'s handle; your sounds reach them as you add '
            'them to the song.', color: Neon.dim, size: 12),
        TextField(
          key: const ValueKey('consent-name'),
          controller: _name,
          maxLength: maxAvatarName,
          decoration: const InputDecoration(labelText: 'Your name in the session', counterText: ''),
          onChanged: (_) => setState(() {}),
        ),
        TextField(
          key: const ValueKey('consent-password'),
          controller: _password,
          obscureText: true,
          decoration: const InputDecoration(labelText: 'Session password (only if the host set one)'),
        ),
        const SizedBox(height: 6),
        CheckboxListTile(
          key: const ValueKey('consent-agree'),
          dense: true,
          contentPadding: EdgeInsets.zero,
          controlAffinity: ListTileControlAffinity.leading,
          value: _agreed,
          onChanged: (v) {
            Haptics.tap();
            setState(() => _agreed = v ?? false);
          },
          title: const Text('I understand who keeps the song', style: TextStyle(fontSize: 13)),
        ),
      ]),
      actions: [
        TextButton(key: const ValueKey('consent-cancel'), onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
        FilledButton(
          key: const ValueKey('consent-join'),
          onPressed: !_agreed || cleanAvatarName(_name.text).isEmpty
              ? null
              : () {
                  Haptics.tap();
                  Navigator.pop(context,
                      JoinConsent(name: cleanAvatarName(_name.text), password: _password.text.isEmpty ? null : _password.text));
                },
          child: const Text('Join'),
        ),
      ],
    );
  }
}
