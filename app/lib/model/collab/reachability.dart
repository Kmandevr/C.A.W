// What a hosted session's paths in from other networks look like: for each path (the local network, global IPv6,
// a router mapping, the STUN-seen address, relays) whether it worked, failed or is untested, with one plain reason.
// Nothing is called reachable without a test: a mapping the router granted is "untested" until a connection through
// it is seen. [HostReach] sums it up in one state for the session sheet.
import 'package:caw_collab/caw_collab.dart' show NetAdmission;

/// One way in to the host.
enum ReachPath {
  /// The local network: devices on the same Wi-Fi or Ethernet.
  lan,

  /// A global IPv6 address of this device.
  ipv6,

  /// A port the router opened (PCP, NAT-PMP or UPnP).
  routerMapping,

  /// The public address a STUN server saw (no NAT between this device and the internet).
  stunAddress,

  /// A forwarder the owner runs.
  relay,
}

enum ReachOutcome {
  /// A connection through this path reached this host.
  worked,

  /// Known not to work, for [ReachReason].
  failed,

  /// Not tried, or the try could not tell.
  untested,
}

/// Why a path is as it is, each with a sentence a person can act on ([text]).
enum ReachReason {
  listening('This device is listening on its local network.'),
  lanOnly('The session takes only devices on this network: choose "People with an invite" or "With a password" to host across networks.'),
  kindOff('This kind of address is switched off in the settings.'),
  mappingOff('Router port opening is switched off in the settings.'),
  mappingPending('Asking the router to open the port...'),
  mapped('The router opened the port; not yet seen working from outside.'),
  noMapping('The router opened no port.'),
  noGateway('No router was found on this network.'),
  gatewayNeedsConfirmation('The router could not be identified for certain: confirm it before C.A.W asks it to open a port.'),
  routerUnsupported('The router does not offer port opening (PCP, NAT-PMP and UPnP are off or missing).'),
  routerRefused('The router refused to open the port.'),
  portConflict('Another device already uses that port on the router.'),
  cgnat('Your internet provider shares one public address between customers (carrier-grade NAT): an opened port does not reach this device.'),
  doubleNat('There is a second router between this one and the internet (double NAT): an opened port does not reach this device.'),
  mobileData('This device is on mobile data: carriers rarely let connections in, so use IPv6, a relay, or an invite to a host on Wi-Fi.'),
  noGlobalIpv6('This device has no global IPv6 address.'),
  ipv6Firewall('This device has a global IPv6 address; a router or carrier firewall may still block connections in.'),
  stunNotAllowed('Finding the public address needs your permission to ask a public STUN server.'),
  stunDenied('You chose not to ask a public STUN server.'),
  stunOff('STUN is switched off in the settings.'),
  stunFailed('No STUN server answered.'),
  stunBehindNat('The public address is a router\'s, not this device\'s: it needs a router mapping.'),
  stunDirect('This device has a public address of its own.'),
  noRelay('No relay is set up.'),
  relaySet('A relay is set up; not yet seen working.'),
  selfTestPassed('Reached this host through its outside address.'),
  hairpinInconclusive('Could not reach the outside address from this device; many routers do not loop connections back, so this does not show it fails for others.'),
  error('Something went wrong while checking.');

  const ReachReason(this.text);
  final String text;
}

/// One path's state: [outcome] for [reason], with the address it concerns when there is one.
class ReachCheck {
  const ReachCheck(this.path, this.outcome, this.reason, {this.address});
  final ReachPath path;
  final ReachOutcome outcome;
  final ReachReason reason;
  final String? address;

  @override
  String toString() => 'ReachCheck(${path.name}: ${outcome.name}, ${reason.name}${address == null ? '' : ' $address'})';
}

/// Every path's state at [at].
class ReachabilityReport {
  ReachabilityReport(List<ReachCheck> checks, {DateTime? at})
      : checks = List.unmodifiable(checks),
        at = at ?? DateTime.now();

  final List<ReachCheck> checks;
  final DateTime at;

  ReachCheck? operator [](ReachPath p) => checks.where((c) => c.path == p).firstOrNull;

  /// Whether a path from outside this network has been seen working.
  bool get outsideWorked => checks.any((c) => c.path != ReachPath.lan && c.outcome == ReachOutcome.worked);

  /// Whether the user must answer something before more can be tried (STUN consent, a guessed router).
  bool get needsUser =>
      checks.any((c) => c.reason == ReachReason.stunNotAllowed || c.reason == ReachReason.gatewayNeedsConfirmation);

  @override
  String toString() => 'ReachabilityReport(${checks.join(', ')})';
}

/// The hosted session's reach in one state, for the session sheet (owner, 2026-12-08: "reachable over the internet /
/// only on this network / not reachable, why").
enum ReachState {
  /// A path from outside was seen working.
  internet,

  /// A path from outside exists (an opened port, a global IPv6 address, a public address, a relay) but this device
  /// can't confirm it works: many routers and carriers can only be tested from outside.
  internetUntested,

  /// Still finding out (asking the router).
  checking,

  /// Only devices on this network can join (the session was hosted for this network only).
  thisNetwork,

  /// No path from outside: [HostReach.why] says why.
  notReachable,
}

/// [state] with the reasons behind it, each a sentence a person can act on.
class HostReach {
  const HostReach(this.state, this.why);
  final ReachState state;
  final List<String> why;

  /// The reasons an outside path might work but is untested.
  static const _plausible = {
    ReachReason.mapped, ReachReason.ipv6Firewall, ReachReason.relaySet, ReachReason.stunDirect, ReachReason.hairpinInconclusive,
  };

  /// Sums up [report] for a session hosted under [admission].
  static HostReach of(NetAdmission? admission, ReachabilityReport? report) {
    if (admission == null || admission == NetAdmission.lan) {
      return const HostReach(ReachState.thisNetwork, ['People on the same Wi-Fi or Ethernet can join. To host across networks, end the session and choose who can join.']);
    }
    if (report == null) return const HostReach(ReachState.checking, []);
    final outside = [for (final c in report.checks) if (c.path != ReachPath.lan) c];
    if (outside.any((c) => c.outcome == ReachOutcome.worked)) {
      return HostReach(ReachState.internet, [for (final c in outside) if (c.outcome == ReachOutcome.worked) c.reason.text]);
    }
    final plausible = [for (final c in outside) if (c.outcome == ReachOutcome.untested && _plausible.contains(c.reason)) c.reason.text];
    if (plausible.isNotEmpty) return HostReach(ReachState.internetUntested, plausible);
    if (outside.any((c) => c.reason == ReachReason.mappingPending)) return const HostReach(ReachState.checking, []);
    final why = <String>[
      for (final c in outside)
        if (c.outcome == ReachOutcome.failed || c.reason == ReachReason.stunNotAllowed || c.reason == ReachReason.gatewayNeedsConfirmation)
          c.reason.text,
    ];
    return HostReach(ReachState.notReachable, why.toSet().toList());
  }
}
