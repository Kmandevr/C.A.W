// What the session sheet drives: the link to one live session (hosting it here, or joining one), as an interface
// with plain values, so the screens and their tests don't need sockets. LiveCollabLink (live_link.dart) is the real
// one over the in-app host, discovery and the TLS transport.
import 'dart:io';

import 'package:caw_collab/caw_collab.dart';
import 'package:caw_collab/server.dart' show PairLink;

import '../../platform/nsd.dart';
import 'assets.dart';
import 'network_settings.dart';
import 'reachability.dart';
import 'rights.dart';

/// Where this device stands with a session.
enum SessionPhase {
  /// In no session.
  idle,

  /// The host is starting.
  starting,

  /// Hosting a session.
  hosting,

  /// Reaching the host of an invite.
  connecting,

  /// Waiting for the host to let this device in.
  knocking,

  /// In someone else's session.
  joined,

  /// Leaving, or ending the hosted session.
  leaving,
}

/// Who can join a session this device hosts: the session sheet's first choice (owner, 2026-12-08, "Extend Live
/// session sheet"). Anything beyond this network hosts on mobile data too.
enum WhoCanJoin {
  /// Devices on the same Wi-Fi or Ethernet ([NetAdmission.lan]); hosting needs Wi-Fi or Ethernet.
  thisNetwork,

  /// People given an invite, from any network ([NetAdmission.internetInvited], invites only).
  invite,

  /// People with an invite or the session's password, from any network ([NetAdmission.internetInvited] with a
  /// password strong enough for it).
  password;

  /// The host's admission policy for this choice.
  NetAdmission get admission => this == thisNetwork ? NetAdmission.lan : NetAdmission.internetInvited;

  /// The choice a saved policy stands for: anything beyond the LAN as [invite] (the sheet never opens a session to
  /// anyone who reaches it, [NetAdmission.internetOpen]).
  static WhoCanJoin of(NetAdmission a) => a == NetAdmission.lan ? thisNetwork : invite;
}

/// What a session is hosted with: every setting, each with a working default (owner, 2026-11-27: hosting needs no
/// choices).
class HostDraft {
  HostDraft({
    this.who,
    this.name = '',
    this.lobby = Lobby.private,
    this.password = '',
    this.rights = ContributionRights.ownerReserved,
    this.advertise = true,
    this.inviteRole = Role.collaborator,
    this.inviteUses = 1,
    this.openRole = Role.collaborator,
    this.maxMembers = 8,
  });

  /// Who can join; null: as the saved settings say (`CrossNetworkSettings.admission`, this network only unless the
  /// sheet chose otherwise before), with [lobby] and [password] as given.
  WhoCanJoin? who;

  /// The name shown nearby and in the notification; empty: [defaultSessionName], never the project's name.
  String name;

  /// On this network only: invited only (private, the default) or anyone nearby (public).
  Lobby lobby;

  /// A private lobby's password; empty: invites only. Required with [WhoCanJoin.password].
  String password;

  /// The admission policy the session is hosted with: [who]'s, else the [saved] one.
  NetAdmission admissionWith(NetAdmission saved) => who?.admission ?? saved;

  /// The lobby and password the session is hosted with: across networks the lobby is always private, and only
  /// [WhoCanJoin.password] carries a password there.
  Lobby get hostLobby => who == null || who == WhoCanJoin.thisNetwork ? lobby : Lobby.private;
  String get hostPassword => switch (who) {
        null || WhoCanJoin.thisNetwork => lobby == Lobby.private ? password : '',
        WhoCanJoin.invite => '',
        WhoCanJoin.password => password,
      };

  /// Why this draft can't be hosted under the [saved] policy as it is (a missing or weak password), or null.
  String? problem([NetAdmission saved = NetAdmission.lan]) {
    if (who == WhoCanJoin.password && password.isEmpty) return 'Choose a password, or let people join with an invite.';
    return CrossNetworkSettings().passwordProblem(hostPassword, admission: admissionWith(saved));
  }

  ContributionRights rights;

  /// Whether nearby devices see the session listed (its name only; joining still needs an invite).
  bool advertise;

  /// The role a new invite gives, and how many devices may join with it.
  Role inviteRole;
  int inviteUses;

  /// The role someone joining without an invite gets (a public lobby, or the password).
  Role openRole;

  /// The most members connected at once.
  int maxMembers;
}

/// A member of the session as this device sees it.
class SessionMember {
  const SessionMember({
    required this.id,
    this.name,
    this.grants,
    this.connected = true,
    this.isOwner = false,
    this.isSelf = false,
    this.locks = const [],
    this.recording,
    this.selection = const [],
    this.agentOwner,
    this.ownerName,
  });

  /// The member id: the first 128 bits of the device key's hash, which the device proved when it joined (an AI
  /// agent's id instead when [agentOwner] is set: `agentIdOf` its owner's id and its own).
  final String id;

  /// For an AI agent (protocol 1.1): the member id of the person it belongs to, and that person's name.
  final String? agentOwner, ownerName;

  bool get isAgent => agentOwner != null;

  /// The name the member chose (not checked by anyone); null until its presence arrives.
  final String? name;

  /// The member's grants, when this device knows them (the host knows everyone's; a member its own).
  final List<Grant>? grants;
  final bool connected, isOwner, isSelf;

  /// Nodes it holds a soft lock on, the track it records on, and what it has selected.
  final List<String> locks;
  final String? recording;
  final List<String> selection;

  /// The colour the host gives it (the same on every device: no one chooses another's).
  int get color => presenceColorOf(id);

  /// The authenticated handle: the member id's first eight hex digits, which a name can't fake.
  String get handle => memberHandle(id);

  /// "Kim @3f9a-c21b", or the handle alone before the name arrives; an AI agent is "Claude (Kim's AI)", its owner
  /// named by name or, before that arrives, by handle.
  String get label {
    final n = name;
    final o = agentOwner;
    if (o != null) {
      final on = ownerName;
      return agentLabel(n == null || n.isEmpty ? 'AI' : n, on == null || on.isEmpty ? memberHandle(o) : on);
    }
    return n == null || n.isEmpty ? handle : '$n $handle';
  }

  /// The same member with [grants] instead.
  SessionMember withGrants(List<Grant>? grants) => SessionMember(
      id: id, name: name, grants: grants, connected: connected, isOwner: isOwner, isSelf: isSelf, locks: locks,
      recording: recording, selection: selection, agentOwner: agentOwner, ownerName: ownerName);
}

/// A member id's short handle, `@` and its first eight hex digits in two groups.
String memberHandle(String id) => id.length < 8 ? '@$id' : '@${id.substring(0, 4)}-${id.substring(4, 8)}';

/// An invite this device made.
class SessionInvite {
  const SessionInvite({required this.link, required this.role, required this.uses, required this.made, this.revoked = false});
  final InviteLink link;
  final Role role;
  final int uses;
  final DateTime made;
  final bool revoked;

  /// The text to share (a bearer credential: only with the person invited).
  String get text => link.encode();
  String get hash => link.secretHash;

  SessionInvite revoke() => SessionInvite(link: link, role: role, uses: uses, made: made, revoked: true);
}

/// A device waiting at the door.
class SessionKnock {
  const SessionKnock({required this.id, required this.member, required this.address});
  final String id, member, address;
  String get handle => memberHandle(member);
}

/// Why hosting or joining failed, in one line for the sheet.
class CollabLinkError implements Exception {
  const CollabLinkError(this.message);
  final String message;
  @override
  String toString() => message;
}

/// What joining by address found before joining: the host's status, and whether its key is trusted.
class AddressCheck {
  const AddressCheck(
      {required this.address, required this.status, required this.trust, this.savedName, this.versionProblem, this.conflicts = const []});
  final HostAddress address;
  final HostStatus status;

  /// [HostTrust.firstUse]: show [fingerprint] and ask; [HostTrust.changed]: the key is not the one trusted before,
  /// and a join is refused until the user trusts the new one ([NetworkLink.trustHost]).
  final HostTrust trust;
  final String? savedName;

  /// Why this app can't join the host's sessions (versions), or null.
  final VersionRefusal? versionProblem;

  String get fingerprint => status.fingerprint;

  /// [fingerprint] in groups of four: on first use, compare it with what the host's own screen shows
  /// ([NetworkLink.hostFingerprint]) over a channel you trust before trusting it.
  String get fingerprintText => status.fingerprintText;

  /// Other saved servers that last led to the same IP address and port with another key: someone else may be
  /// answering there. Shown as a warning with the first-use question.
  final List<KnownHost> conflicts;
}

/// The link to one session. Every call that changes something says so through [changes].
abstract class CollabLink {
  Stream<void> get changes;
  SessionPhase get phase;

  /// This device's member id (null until its identity is open).
  String? get self;

  /// Why the last session ended or a join failed, if it did; cleared by the next start.
  String? get problem;

  /// The session's contribution rights: the host's choice; as a member, what the host's welcome said once it has
  /// ([rightsFromHost]), until then what the invite said (null: it didn't).
  ContributionRights? get rights;

  /// As a member, what the invite said (what the consent showed; null: it didn't, shown as all rights reserved).
  ContributionRights? get invitedRights;

  /// Whether [rights] are the host's own say (hosting, or a welcome that named them) rather than the invite's
  /// unsigned word.
  bool get rightsFromHost;

  /// Which members the host gives a copy at admission, as its welcome said (null: not said).
  MemberCopies? get hostCopies;

  // Hosting.

  /// Starts hosting with [draft]; throws [CollabLinkError].
  Future<void> host(HostDraft draft);
  List<SessionInvite> get invites;
  Future<SessionInvite> makeInvite({required Role role, required int uses});
  Future<bool> revokeInvite(SessionInvite invite);
  List<SessionKnock> get knocks;
  void admit(String knockId);
  void refuse(String knockId);

  /// The session's members (the host's own device first).
  List<SessionMember> get members;

  /// Changes [member]'s grants (an `access` op from the owner); an empty list removes it.
  Future<bool> setAccess(String member, List<Grant> grants);

  /// Breaks another member's soft lock on [node] (the owner and managers may).
  void breakLock(String node);

  /// The LAN address and port the session listens on, while hosting.
  String? get address;
  bool get advertised;

  // Joining.

  /// Nearby sessions (their names come from anyone on the network: never trusted).
  List<DiscoveredSession> get nearby;
  Future<bool> startDiscovery();
  Future<void> stopDiscovery();

  /// Joins [invite] as [name], with [password] when the host asks for one; throws [CollabLinkError] (not when
  /// [cancelJoin] stopped it: it then returns with the link idle).
  Future<void> join(InviteLink invite, {required String name, String? password});

  /// Gives up a join still connecting or knocking: its connection closes and nothing it reached is kept.
  Future<void> cancelJoin();

  /// This member's own grants (as a member), or the owner's (as the host).
  List<Grant> get myGrants;

  /// The session's declared assets as this device holds them, by content id.
  Map<String, CollabAssetStatus> get assets;

  /// Leaves the session, or ends it when hosting: a member without a copy grant loses its fetched files; one with
  /// it keeps them. The link also goes idle by itself when the host ends the session or removes this member.
  Future<void> leave();
}

/// The session's text chat as a link carries it (protocol 1.2; the live link is one): in memory only, never saved,
/// sent to telemetry or written to the project, and forgotten when the session ends or this device leaves.
abstract interface class ChatLink {
  /// The messages this device has, oldest first.
  List<ChatEntry> get chat;

  /// Others' messages since [markChatRead].
  int get chatUnread;
  void markChatRead();

  /// Whether the session's host relays chat (an older host doesn't).
  bool get chatAvailable;

  /// Why the host refused this device's last message, until the next one (its AI agents' refusals are kept apart:
  /// [agentChatProblem]).
  String? get chatProblem;

  /// Why the host refused this device's AI agent [agent]'s latest message, until its next one.
  String? agentChatProblem(String agent);

  /// Sends [text] as this member, or as its AI agent [as]; returns why it can't go, or null when it went.
  String? sendChat(String text, {String? as});
}

/// Play together as a link carries it (protocol 1.3; the live link is one): this device's side of it while in a
/// session whose host holds it, in memory only. The play bridge (play_together.dart) gives it the engine's clock and
/// takes the leader's commands.
abstract interface class PlayLink {
  /// This device's play-together side, or null outside a session or with a host older than 1.3.
  PlayClient? get playClient;

  /// Whether the host's protocol is known yet (its welcome came): until then a missing [playClient] says nothing.
  bool get playKnown;

  /// This device's steady clock (µs) that clock samples are taken on: the engine's, so a start lands on it.
  int Function() get playClockUs;
  set playClockUs(int Function() clock);

  /// Called with each command from the leader this device follows.
  void Function(PlayCommandNotice command)? onPlayCommand;

  /// Sends a play-together message built for the current epoch; false when not connected or the host is older.
  bool sendPlay(ClientMessage Function(int epoch) build);
}

/// What the song bridge needs of a link for AI members (protocol 1.1): this device's side of the session's agents
/// while in a session (the live link is one; a link without it carries no AI members).
abstract interface class AgentLink {
  AgentMembers? get songAgents;
}

/// What the song bridge (song_bridge.dart) needs of a link besides [CollabLink]: this device's sync client in the
/// session, its sounds and uploads, and every change in them. The live link is one; a link without it (the screens'
/// tests) carries no song.
abstract interface class SongLink {
  /// This device's client in the session while hosting or joined (the same one through a reconnect), else null.
  SyncClient? get songClient;

  /// The session's sounds on this device (fetched on demand into the session's cache).
  CollabAssets? get songAssets;

  /// Sends this device's own sounds the session declared to the host.
  BlobUploader? get songUploader;

  /// The session's id while in one.
  String? get songSessionId;

  /// Each change of the client (with it), and each other event (null): joined again, a sound's state moved.
  Stream<Change?> get songChanges;

  /// Where a sound not on this device is named until it is (a path never made).
  Directory get missingRoot;

  /// Where leaving moved the sounds of session [sessionId] that this device may keep (`<kept>/<id>/blobs`).
  Directory keptSounds(String sessionId);

  /// Whether a dropped connection is being made again.
  bool get reconnecting;
}

/// What the session sheet's network sections and Settings › Collaboration need of a link besides [CollabLink]:
/// hosting across networks, joining by address, the saved servers and pairing a caw-server. The live link is one;
/// a link without it (the screens' older tests) shows none of those sections.
abstract interface class NetworkLink {
  /// The settings for sessions across networks, and saving them (they apply from the next session hosted or joined;
  /// seamless switching at once).
  Future<CrossNetworkSettings> networkSettings();
  Future<void> setNetworkSettings(CrossNetworkSettings s);

  /// Whether this device can host for its own network now: it has a Wi-Fi or Ethernet address, or (desktop) may
  /// listen on every interface. False on a phone on mobile data alone.
  Future<bool> canHostThisNetwork();

  /// How the hosted session can be reached from other networks, while hosting (null otherwise or until known).
  ReachabilityReport? get reachability;

  /// The hosted session's admission policy, while hosting.
  NetAdmission? get hostedAdmission;

  /// Whether the sheet should ask about STUN now, and the user's answer (kept in the settings).
  bool get needsStunConsent;
  Future<void> answerStun(bool allow);

  /// The host key's fingerprint in groups of four while hosting, to read out to someone joining by address.
  String? get hostFingerprint;

  /// The servers joined by address or paired before, newest first; forgetting one.
  Future<List<KnownHost>> savedHosts();
  Future<void> forgetHost(HostAddress address);

  /// Reads [text] as an address and asks the host there for its status; throws [CollabLinkError].
  Future<AddressCheck> checkAddress(String text);

  /// Trusts the key [check] saw for its address and saves the server.
  Future<void> trustHost(AddressCheck check);

  /// Joins session [session] of the host [check] found; throws [CollabLinkError].
  Future<void> joinAddress(AddressCheck check, {required String name, String? password, int session = 0});

  /// Claims the caw-server [link] names with its pairing code, pinned to its key, and saves it as a trusted server;
  /// returns this device's admin id. Throws [CollabLinkError].
  Future<String> pairServer(PairLink link, {String name});
}
