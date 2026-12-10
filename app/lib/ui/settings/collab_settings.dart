// Settings › Collaboration (behind the collaboration flag; owner, 2026-12-08), built with the control kit: router port
// opening, STUN with its consent, switching to a better path by itself, and under More the fixed port, being listed,
// the address kinds invites carry, the port self-test, a host key per network, relays and the connection limits.
// Every value is the live link's (network_settings.dart), saved as it changes.
import 'dart:async';

import 'package:caw_collab/caw_collab.dart';
import 'package:flutter/material.dart';

import '../../model/collab/link.dart';
import '../../model/collab/network_settings.dart';
import '../kit/controls.dart';
import '../theme.dart';
import 'settings_deps.dart';
import 'settings_registry.dart';
import 'settings_widgets.dart';

class CollabSettings extends StatefulWidget {
  const CollabSettings({super.key, required this.deps});
  final SettingsDeps deps;

  @override
  State<CollabSettings> createState() => _CollabSettingsState();
}

class _CollabSettingsState extends State<CollabSettings> {
  CrossNetworkSettings? _s;
  final _relay = TextEditingController();
  String? _relayError;

  NetworkLink? get _net => switch (widget.deps.collab?.link) { final NetworkLink n => n, _ => null };

  @override
  void initState() {
    super.initState();
    final n = _net;
    if (n != null) {
      unawaited(n.networkSettings().then((s) {
        if (mounted) setState(() => _s = s);
      }, onError: (Object _) {}));
    }
  }

  @override
  void dispose() {
    _relay.dispose();
    super.dispose();
  }

  void _change(CrossNetworkSettings next) {
    setState(() => _s = next);
    unawaited(_net?.setNetworkSettings(next));
  }

  void _addRelay() {
    final s = _s!;
    try {
      final a = HostAddress.parse(_relay.text);
      if (s.relays.contains(a)) return;
      if (s.relays.length >= CrossNetworkSettings.maxRelays) {
        setState(() => _relayError = 'At most ${CrossNetworkSettings.maxRelays} relays.');
        return;
      }
      _relay.clear();
      _relayError = null;
      _change(s.copyWith(relays: [...s.relays, a]));
    } on AddressJoinError catch (e) {
      setState(() => _relayError = e.message);
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = _s;
    if (s == null) {
      return SettingsCardView(card: SettingsCard.collabNetwork, rows: [
        KitRow(
          key: const ValueKey('collab-unavailable'),
          title: 'Across networks',
          subtitle: _net == null ? 'Not available on this device' : 'Loading…',
        ),
      ]);
    }
    final d = CrossNetworkSettings();
    Widget onOff(String id, String title, String subtitle, bool value, bool def, CrossNetworkSettings Function(bool v) set) => SettingRow(
          id: id,
          child: KitRow(
            title: title,
            subtitle: '$subtitle Default: ${def ? 'on' : 'off'}.',
            trailing: KitSwitch(key: ValueKey(id), value: value, label: title, onChanged: (v) => _change(set(v))),
          ),
        );
    Widget count(String key, String title, int value, int lo, int hi, int def, CrossNetworkSettings Function(int v) set) => KitRow(
          key: ValueKey('collab-limit-$key'),
          title: title,
          subtitle: 'Default: $def.',
          trailing: Row(mainAxisSize: MainAxisSize.min, children: [
            KitIconButton(
                key: ValueKey('collab-limit-$key-less'),
                icon: Icons.remove,
                tooltip: 'Fewer',
                onPressed: value <= lo ? null : () => _change(set(value - 1))),
            SizedBox(width: 32, child: Text('$value', textAlign: TextAlign.center, key: ValueKey('collab-limit-$key-value'))),
            KitIconButton(
                key: ValueKey('collab-limit-$key-more'),
                icon: Icons.add,
                tooltip: 'More',
                onPressed: value >= hi ? null : () => _change(set(value + 1))),
          ]),
        );
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
     SettingsCardView(
      card: SettingsCard.collabNetwork,
      rows: [
        onOff('collab.portOpening', 'Open a port on the router',
            'When you host for people on other networks, C.A.W asks your router to let them in. Never on this network only.',
            s.openRouterPort, d.openRouterPort, (v) => s.copyWith(openRouterPort: v)),
        SettingRow(
          id: 'collab.stun',
          child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            const KitRow(
                title: 'Find my internet address (STUN)',
                subtitle: 'C.A.W asks a public STUN server which address your connection comes from. That server sees your '
                    'IP address, nothing else. Default: ask first.'),
            settingChoiceField<StunMode>(const ValueKey('collab.stun'), 'STUN', s.stun,
                const [(StunMode.ask, 'Ask first'), (StunMode.on, 'Allow'), (StunMode.off, 'Never')],
                (v) => _change(s.copyWith(stun: v))),
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text('Server: ${s.stunServers.isEmpty ? 'none' : s.stunServers.first.encode()}',
                  style: const TextStyle(fontSize: 12, color: Neon.dim)),
            ),
          ]),
        ),
        onOff('collab.autoSwitch', 'Switch to a better connection by itself',
            'In a session, C.A.W moves to a clearly faster way to the host without a gap.', s.seamlessSwitching,
            d.seamlessSwitching, (v) => s.copyWith(seamlessSwitching: v)),
      ],
     ),
     SettingsCardView(
      card: SettingsCard.collabAdvanced,
      rows: [
        onOff('collab.fixedPort', 'Fixed port', 'Host on port ${s.port} instead of any free one, for a router rule you set yourself.',
            s.fixedPort, d.fixedPort, (v) => s.copyWith(fixedPort: v)),
        onOff('collab.listed', 'Show the session to people who ask',
            'Someone who asks your address from another network sees its name and how many are in it.', s.listed, d.listed,
            (v) => s.copyWith(listed: v)),
        SettingRow(
          id: 'collab.kinds',
          child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            const KitRow(title: 'Addresses in invites', subtitle: 'Which kinds of address an invite carries. Default: all.'),
            Wrap(spacing: 6, runSpacing: 4, children: [
              for (final (k, label) in const [
                (InviteCandidateKind.lan, 'This network'),
                (InviteCandidateKind.v6, 'IPv6'),
                (InviteCandidateKind.ext, 'Router port'),
                (InviteCandidateKind.relay, 'Relays'),
              ])
                FilterChip(
                  key: ValueKey('collab-kind-${k.name}'),
                  label: Text(label),
                  selected: s.candidateKinds.contains(k),
                  onSelected: (on) => _change(s.copyWith(
                      candidateKinds: on ? {...s.candidateKinds, k} : {for (final x in s.candidateKinds) if (x != k) x})),
                ),
            ]),
          ]),
        ),
        onOff('collab.selfTest', 'Test the router port', 'Once the port is open, try it from this device.', s.selfTest, d.selfTest,
            (v) => s.copyWith(selfTest: v)),
        onOff('collab.keyPerNetwork', 'A new host key per network',
            'Makes this device harder to recognise across networks; people trust a new key each time.', s.newKeyPerNetwork,
            d.newKeyPerNetwork, (v) => s.copyWith(newKeyPerNetwork: v)),
        SettingRow(
          id: 'collab.relays',
          child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            const KitRow(title: 'Relays', subtitle: 'Forwarders you run that pass connections through to this device. Default: none.'),
            for (final r in s.relays)
              KitRow(
                key: ValueKey('collab-relay-${r.key}'),
                title: r.key,
                trailing: KitIconButton(
                  icon: Icons.delete_outline,
                  tooltip: 'Remove this relay',
                  onPressed: () => _change(s.copyWith(relays: [for (final x in s.relays) if (x != r) x])),
                ),
              ),
            Row(children: [
              Expanded(
                child: TextField(
                  key: const ValueKey('collab-relay-field'),
                  controller: _relay,
                  autocorrect: false,
                  style: Neon.code(size: 13),
                  onSubmitted: (_) => _addRelay(),
                  decoration: InputDecoration(labelText: 'Relay address', hintText: 'host:port', errorText: _relayError),
                ),
              ),
              KitIconButton(key: const ValueKey('collab-relay-add'), icon: Icons.add, tooltip: 'Add the relay', onPressed: _addRelay),
            ]),
          ]),
        ),
        SettingRow(
          id: 'collab.limits',
          child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            const KitRow(title: 'Connection limits', subtitle: 'How many connections a session you host takes at once.'),
            count('all', 'In all', s.maxConnections, 1, 256, d.maxConnections, (v) => s.copyWith(maxConnections: v)),
            count('address', 'From one address', s.maxConnectionsPerAddress, 1, 64, d.maxConnectionsPerAddress,
                (v) => s.copyWith(maxConnectionsPerAddress: v)),
            count('outside', 'From other networks', s.maxOffNetworkConnections, 0, 256, d.maxOffNetworkConnections,
                (v) => s.copyWith(maxOffNetworkConnections: v)),
          ]),
        ),
      ],
     ),
    ]);
  }
}
