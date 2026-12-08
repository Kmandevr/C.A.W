// What the session sheet drives: the link to one live session (hosting it here, or joining one), as an interface
// with plain values, so the screens and their tests don't need sockets. LiveCollabLink (live_link.dart) is the real
// one over the in-app host, discovery and the TLS transport.
import 'dart:io';

import 'package:caw_collab/caw_collab.dart';

import '../../platform/nsd.dart';
import 'assets.dart';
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

/// What a session is hosted with: every setting, each with a working default (owner, 2026-11-27: hosting needs no
/// choices).
class HostDraft {
  HostDraft({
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

  /// The name shown nearby and in the notification; empty: [defaultSessionName], never the project's name.
  String name;
  Lobby lobby;

  /// A private lobby's password; empty: invites only.
  String password;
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
