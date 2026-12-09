// The session messages between members and the host, each carrying the sender's epoch, and their JSON codec
// (decoders treat their input as untrusted and throw nothing but CollabDecodeError).
import 'dart:convert';
import 'dart:typed_data';

import '../blobs.dart';
import '../chat.dart';
import '../codec.dart';
import '../ids.dart';
import '../limits.dart';
import '../ops.dart';
import '../play.dart';
import '../presence.dart';
import 'agents.dart';
import 'permissions.dart';
import 'session.dart';
import 'settings.dart' show MemberCopies, isTermsWord;
import 'versions.dart';

// ---------------------------------------------------------------------------------------------------------------
// Member to host

/// A message from a member. [epoch] is the host epoch the member last knew (0 before it knew any).
sealed class ClientMessage {
  const ClientMessage(this.epoch);
  final int epoch;
  String get type;
  Map<String, Object?> body();
  Map<String, Object?> toJson() => {'t': type, 'epoch': epoch, ...body()};
}

/// The join handshake. [token] is the member's token: proposed at its first hello (at least 32 random
/// characters), or issued by the host in that first welcome, and required on every later hello. [lastSeq] asks to resume after that seq (null: send everything). [score] is the member's
/// self-reported capability score for the successor ranking (the host clamps it and ranks by role first).
final class Hello extends ClientMessage {
  const Hello({
    required int epoch,
    required this.member,
    required this.version,
    this.password,
    this.invite,
    this.token,
    this.lastSeq,
    this.score = 0,
  }) : super(epoch);
  final String member;
  final VersionInfo version;
  final String? password;
  final String? invite;
  final String? token;
  final int? lastSeq;
  final double score;

  @override
  String get type => 'hello';
  @override
  Map<String, Object?> body() => {
        'member': member,
        'app': version.appVersion,
        'format': version.format.toJson(),
        'protocol': version.protocol.toString(),
        if (password != null) 'password': password,
        if (invite != null) 'invite': invite,
        if (token != null) 'token': token,
        if (lastSeq != null) 'lastSeq': lastSeq,
        'score': score,
      };
}

/// Ops for the host to order.
final class Submit extends ClientMessage {
  const Submit({required int epoch, required this.ops}) : super(epoch);
  final List<Op> ops;
  @override
  String get type => 'submit';
  @override
  Map<String, Object?> body() => {'ops': [for (final o in ops) o.toJson()]};
}

/// Send what came after [fromSeq] again.
final class Resume extends ClientMessage {
  const Resume({required int epoch, required this.fromSeq}) : super(epoch);
  final int fromSeq;
  @override
  String get type => 'resume';
  @override
  Map<String, Object?> body() => {'fromSeq': fromSeq};
}

/// Register an invite: the hash of its secret ([inviteSecretHash]), the role it gives (at most the sender's),
/// how many joins it admits (one by default) and how long it lasts (null: the host's default).
final class CreateInvite extends ClientMessage {
  const CreateInvite({required int epoch, required this.secretHash, required this.role, this.maxUses = 1, this.ttlMs}) : super(epoch);
  final String secretHash;
  final Role role;
  final int maxUses;
  final int? ttlMs;
  @override
  String get type => 'invite';
  @override
  Map<String, Object?> body() => {'secretHash': secretHash, 'role': role.wire, 'maxUses': maxUses, if (ttlMs != null) 'ttlMs': ttlMs};
}

/// Proof that a newer host took over: its [epoch] and [proof] ([fenceProof]), as the new host's welcome carried
/// them. A host that checks it stops accepting anything, for good.
final class FenceNotice extends ClientMessage {
  const FenceNotice({required int epoch, required this.proof}) : super(epoch);
  final String proof;
  @override
  String get type => 'fence';
  @override
  Map<String, Object?> body() => {'proof': proof};
}

/// Leaving.
final class Bye extends ClientMessage {
  const Bye({required int epoch}) : super(epoch);
  @override
  String get type => 'bye';
  @override
  Map<String, Object?> body() => const {};
}

/// This member's presence ([PresenceSender]): [counter] grows with each one (older ones are dropped); absent parts
/// are unchanged, [selection] replaces the last, [recording] applies when [setsRecording] (null: stopped), and
/// [knobs] are live values.
final class PresenceSend extends ClientMessage {
  const PresenceSend(
      {required int epoch, required this.counter, this.avatar, this.selection, this.setsRecording = false, this.recording, this.knobs = const [],
      this.as})
      : super(epoch);
  final int counter;

  /// The agent of the sender's this presence is for (protocol 1.1; null: the sender's own).
  final String? as;
  final Avatar? avatar;
  final List<String>? selection;
  final bool setsRecording;
  final String? recording;
  final List<KnobValue> knobs;
  @override
  String get type => 'presence';
  @override
  Map<String, Object?> body() => {
        'n': counter,
        if (avatar != null) 'avatar': avatar!.toJson(),
        if (selection != null) 'selection': selection,
        if (setsRecording) 'rec': recording,
        if (knobs.isNotEmpty) 'knobs': [for (final k in knobs) k.toJson()],
        if (as != null) 'as': as,
      };
}

/// Take (or renew) the soft lock on [node], or give it back. With [force] a take breaks another member's lock,
/// which only the owner or a member who manages access may do.
final class LockRequest extends ClientMessage {
  const LockRequest({required int epoch, required this.node, required this.take, this.force = false}) : super(epoch);
  final String node;
  final bool take;
  final bool force;
  @override
  String get type => 'lock';
  @override
  Map<String, Object?> body() => {'node': node, 'take': take, if (force) 'force': true};
}

/// How far the host has blob [hash] (before an upload, or to resume one).
final class BlobQuery extends ClientMessage {
  const BlobQuery({required int epoch, required this.hash}) : super(epoch);
  final String hash;
  @override
  String get type => 'blob_query';
  @override
  Map<String, Object?> body() => {'hash': hash};
}

/// One chunk of an upload: [data] (at most [blobChunkBytes]) at [offset].
final class BlobPut extends ClientMessage {
  const BlobPut({required int epoch, required this.hash, required this.offset, required this.data}) : super(epoch);
  final String hash;
  final int offset;
  final Uint8List data;
  @override
  String get type => 'blob_put';
  @override
  Map<String, Object?> body() => {'hash': hash, 'offset': offset, 'data': encodeChunk(data)};
}

/// Asks for the chunk of blob [hash] that starts at [offset].
final class BlobGet extends ClientMessage {
  const BlobGet({required int epoch, required this.hash, required this.offset}) : super(epoch);
  final String hash;
  final int offset;
  @override
  String get type => 'blob_get';
  @override
  Map<String, Object?> body() => {'hash': hash, 'offset': offset};
}

/// Brings (or updates) one of the sender's AI agents into the session as its own member (protocol 1.1): the
/// attestation the sender's device key signed. The host answers with [AgentAnswer].
final class AgentJoin extends ClientMessage {
  const AgentJoin({required int epoch, required this.attestation}) : super(epoch);
  final AgentAttestation attestation;
  @override
  String get type => 'agent_join';
  @override
  Map<String, Object?> body() => {'attestation': attestation.toJson()};
}

/// Takes the sender's agent [localId] out of the session (protocol 1.1); its ops stay, with its author id.
final class AgentLeave extends ClientMessage {
  const AgentLeave({required int epoch, required this.localId}) : super(epoch);
  final String localId;
  @override
  String get type => 'agent_leave';
  @override
  Map<String, Object?> body() => {'local': localId};
}

/// Undoes confirmed ops [seqs] by [author] (protocol 1.1). The host makes the inverses, as the sender's ops (or its
/// agent [as]'s) under op ids [clientSeq], [clientSeq] + 1, … (the sender keeps [seqs].length ids for them), when the
/// sender may undo that author's ops and nothing later depends on them. Answered with [UndoAnswer].
final class UndoRequest extends ClientMessage {
  const UndoRequest({required int epoch, required this.author, required this.seqs, required this.clientSeq, this.as}) : super(epoch);
  final String author;
  final List<int> seqs;
  final int clientSeq;
  final String? as;
  @override
  String get type => 'undo';
  @override
  Map<String, Object?> body() => {'author': author, 'seqs': seqs, 'clientSeq': clientSeq, if (as != null) 'as': as};
}

/// A chat message (protocol 1.2; chat.dart): [counter] grows with each one this member sends (its refusal names it);
/// the host stamps the member it admitted ([ChatEntry.member]), never trusting a sender field. [as] sends as one of
/// the sender's AI agents.
final class ChatSend extends ClientMessage {
  const ChatSend({required int epoch, required this.counter, required this.text, this.as}) : super(epoch);
  final int counter;
  final String text;
  final String? as;
  @override
  String get type => 'chat';
  @override
  Map<String, Object?> body() => {'n': counter, 'text': text, if (as != null) 'as': as};
}

/// Play together (protocol 1.3; play.dart): a request or an answer. [leader] names the member whose request an
/// accept or decline answers; [rtt] is the sender's round trip to the host (µs) for the leader's start margin. The
/// host stamps the member it admitted; there is no `as`, so an AI agent never leads or answers.
final class PlaySend extends ClientMessage {
  const PlaySend({required int epoch, required this.counter, required this.kind, this.leader, this.rtt}) : super(epoch);
  final int counter;
  final PlayAsk kind;
  final String? leader;
  final int? rtt;
  @override
  String get type => 'play';
  @override
  Map<String, Object?> body() => {'n': counter, 'k': kind.name, if (leader != null) 'leader': leader, if (rtt != null) 'rtt': rtt};
}

/// The leader's transport command (protocol 1.3): [step] in sixteenth steps, and for a start the host-clock time
/// [at] (µs) it plays at; [join] marks a start only for followers not playing yet.
final class PlayCommandSend extends ClientMessage {
  const PlayCommandSend({required int epoch, required this.counter, required this.kind, required this.step, this.at, this.join = false})
      : super(epoch);
  final int counter;
  final PlayCue kind;
  final double step;
  final int? at;
  final bool join;
  @override
  String get type => 'play_cmd';
  @override
  Map<String, Object?> body() => {'n': counter, 'k': kind.name, 'step': step, if (at != null) 'at': at, if (join) 'join': true};
}

/// A clock ping (protocol 1.3): the host answers at once with its steady clock ([ClockPong]).
final class ClockPing extends ClientMessage {
  const ClockPing({required int epoch, required this.counter}) : super(epoch);
  final int counter;
  @override
  String get type => 'clock';
  @override
  Map<String, Object?> body() => {'n': counter};
}

// ---------------------------------------------------------------------------------------------------------------
// Host to member

/// A message from the host, carrying its epoch.
sealed class HostMessage {
  const HostMessage(this.epoch);
  final int epoch;
  String get type;
  Map<String, Object?> body();
  Map<String, Object?> toJson() => {'t': type, 'epoch': epoch, ...body()};
}

/// The join is accepted: the session, the member's grants and the host's position. [token] is issued once, at
/// a member's first admission when it proposed none: the member keeps it and sends it on every later hello. [fence] is this host's
/// proof of its epoch ([fenceProof]) when it is a successor, for members to show an older host. [lastClientSeq]
/// is the highest op id (clientSeq) the host has handled from this member (0 for none; absent from an older
/// host): a member whose own counter is behind it lost its store and starts above it, so no op id is reused.
final class Welcome extends HostMessage {
  const Welcome({required int epoch, required this.sessionId, required this.seq, required this.grants, required this.owner, this.token, this.fence, this.lastClientSeq, this.terms, this.copies, this.protocol}) : super(epoch);
  final String sessionId;
  final int seq;
  final List<Grant> grants;
  final String owner;
  final String? token;
  final String? fence;
  final int? lastClientSeq;

  /// The session's contribution terms word and which members get the copy grant ([MemberCopies.wire]), from the
  /// host's settings (absent from an older host): what the member checks the invite's unsigned word against.
  final String? terms;
  final String? copies;

  /// The host's protocol (absent from a 1.0 host): a member sends agent messages only to a host of 1.1 or later.
  final ProtocolVersion? protocol;
  @override
  String get type => 'welcome';
  @override
  Map<String, Object?> body() => {
        'sessionId': sessionId,
        'seq': seq,
        'grants': [for (final g in grants) g.toJson()],
        'owner': owner,
        if (token != null) 'token': token,
        if (fence != null) 'fence': fence,
        if (lastClientSeq != null) 'lastClientSeq': lastClientSeq,
        if (terms != null) 'terms': terms,
        if (copies != null) 'copies': copies,
        if (protocol != null) 'protocol': protocol.toString(),
      };
}

/// Catching up: with a [snapshot] (the tree at [snapshotSeq], which replaces the member's state), then [ops] in
/// seq order.
final class Catchup extends HostMessage {
  const Catchup({required int epoch, this.snapshotSeq, this.snapshot, required this.ops}) : super(epoch);
  final int? snapshotSeq;
  final Object? snapshot;
  final List<Op> ops;
  @override
  String get type => 'catchup';
  @override
  Map<String, Object?> body() => {
        if (snapshot != null) 'snapshotSeq': snapshotSeq,
        if (snapshot != null) 'snapshot': snapshot,
        'ops': [for (final o in ops) o.toJson()],
      };
}

/// The member's op [clientSeq] is confirmed as [seq]. [key] is set when the host changed an insert's or move's
/// key (the tie-break).
final class Ack extends HostMessage {
  const Ack({required int epoch, required this.clientSeq, required this.seq, this.key}) : super(epoch);
  final int clientSeq;
  final int seq;
  final String? key;
  @override
  String get type => 'ack';
  @override
  Map<String, Object?> body() => {'clientSeq': clientSeq, 'seq': seq, if (key != null) 'key': key};
}

/// The member's op [clientSeq] was refused, with a stable [reason].
final class Reject extends HostMessage {
  const Reject({required int epoch, required this.clientSeq, required this.reason, required this.message}) : super(epoch);
  final int clientSeq;
  final String reason;
  final String message;
  @override
  String get type => 'reject';
  @override
  Map<String, Object?> body() => {'clientSeq': clientSeq, 'reason': reason, 'message': message};
}

/// Others' confirmed ops, in seq order.
final class Ops extends HostMessage {
  const Ops({required int epoch, required this.ops}) : super(epoch);
  final List<Op> ops;
  @override
  String get type => 'ops';
  @override
  Map<String, Object?> body() => {'ops': [for (final o in ops) o.toJson()]};
}

/// One ranked successor.
class Successor {
  const Successor(this.member, this.score);
  final String member;
  final double score;
  Map<String, Object?> toJson() => {'member': member, 'score': score};
}

/// Who would host next, in order; [state] goes only to the members on the list.
final class SessionUpdate extends HostMessage {
  const SessionUpdate({required int epoch, required this.successors, this.state}) : super(epoch);
  final List<Successor> successors;
  final SessionState? state;
  @override
  String get type => 'session';
  @override
  Map<String, Object?> body() => {'successors': [for (final s in successors) s.toJson()], if (state != null) 'state': state!.toJson()};
}

/// The host refuses the join or ends the connection, with a stable [reason] and a [message] for the person.
final class Refused extends HostMessage {
  const Refused({required int epoch, required this.reason, required this.message}) : super(epoch);
  final String reason;
  final String message;

  static const invalid = 'invalid';
  static const notJoined = 'not_joined';
  static const wrongPassword = 'wrong_password';
  static const rateLimited = 'rate_limited';
  static const sessionFull = 'session_full';
  static const removed = 'removed';
  static const replaced = 'replaced';
  static const staleHost = 'stale_host';
  static const sessionEnded = 'session_ended';
  static const noSession = 'no_session';
  static const unauthorized = 'unauthorized';
  static const epochAhead = 'epoch_ahead';
  static const busy = 'busy';
  static const locked = 'locked';

  /// The host's operator disconnected the member for a while (the server's admin protocol).
  static const kicked = 'kicked';

  @override
  String get type => 'refused';
  @override
  Map<String, Object?> body() => {'reason': reason, 'message': message};
}

/// Another member's presence: its whole state (avatar, selection, recording, the soft locks it holds) and the live
/// knob values since the last notice; [gone] when it left. [counter] grows per member (older ones are dropped).
final class PresenceNotice extends HostMessage {
  const PresenceNotice(
      {required int epoch, required this.member, required this.counter, this.avatar, this.selection = const [], this.recording,
      this.locks = const [], this.knobs = const [], this.gone = false})
      : super(epoch);
  final String member;
  final int counter;
  final Avatar? avatar;
  final List<String> selection;
  final String? recording;
  final List<String> locks;
  final List<KnobValue> knobs;
  final bool gone;
  @override
  String get type => 'presence';
  @override
  Map<String, Object?> body() => {
        'member': member,
        'n': counter,
        if (gone) 'gone': true,
        if (avatar != null) 'avatar': avatar!.toJson(),
        if (selection.isNotEmpty) 'selection': selection,
        if (recording != null) 'rec': recording,
        if (locks.isNotEmpty) 'locks': locks,
        if (knobs.isNotEmpty) 'knobs': [for (final k in knobs) k.toJson()],
      };
}

/// The answer to a [LockRequest]: [granted] for [leaseMs] at [lockEpoch] (which `text` ops on the node carry), or
/// why not ([reason]) and who holds it ([holder]).
final class LockAnswer extends HostMessage {
  const LockAnswer(
      {required int epoch, required this.node, required this.granted, this.holder, required this.lockEpoch, required this.leaseMs, this.reason})
      : super(epoch);
  final String node;
  final bool granted;
  final String? holder;
  final int lockEpoch;
  final int leaseMs;
  final String? reason;

  static const held = 'held';
  static const released = 'released';
  static const notHeld = 'not_held';
  static const unknownNode = 'unknown_node';
  static const permission = 'permission';
  static const tooMany = 'too_many';

  /// The owner or a manager took it from this member.
  static const broken = 'broken';

  /// This member held it for the longest time one may ([PresenceSettings.maxLockHoldMs]).
  static const tooLong = 'too_long';

  /// This member held it for the longest time and must wait before taking it again.
  static const cooldown = 'cooldown';

  @override
  String get type => 'lock';
  @override
  Map<String, Object?> body() => {
        'node': node,
        'granted': granted,
        if (holder != null) 'holder': holder,
        'lockEpoch': lockEpoch,
        'leaseMs': leaseMs,
        if (reason != null) 'reason': reason,
      };
}

/// How far the host has blob [hash] of [size] bytes: [offset] bytes so far, or all of it ([complete]). Sent to the
/// uploader after each chunk, and to everyone when a blob completes.
final class BlobStatus extends HostMessage {
  const BlobStatus({required int epoch, required this.hash, required this.offset, required this.size, required this.complete}) : super(epoch);
  final String hash;
  final int offset;
  final int size;
  final bool complete;
  @override
  String get type => 'blob_status';
  @override
  Map<String, Object?> body() => {'hash': hash, 'offset': offset, 'size': size, 'complete': complete};
}

/// One chunk of blob [hash] (of [size] bytes in all) at [offset].
final class BlobData extends HostMessage {
  const BlobData({required int epoch, required this.hash, required this.offset, required this.size, required this.data}) : super(epoch);
  final String hash;
  final int offset;
  final int size;
  final Uint8List data;
  @override
  String get type => 'blob_data';
  @override
  Map<String, Object?> body() => {'hash': hash, 'offset': offset, 'size': size, 'data': encodeChunk(data)};
}

/// A blob request refused, with a stable [reason] (`BlobReason`).
final class BlobError extends HostMessage {
  const BlobError({required int epoch, required this.hash, required this.reason, required this.message}) : super(epoch);
  final String hash;
  final String reason;
  final String message;
  @override
  String get type => 'blob_error';
  @override
  Map<String, Object?> body() => {'hash': hash, 'reason': reason, 'message': message};
}

/// An agent in the session (protocol 1.1, sent only to members who said 1.1): its owner's [attestation] (which any
/// member can check) and the grants it acts with now ([grants]: its owner's, narrowed by the owner and capped by the
/// host); [gone] when it left (with its owner, or taken out).
final class AgentNotice extends HostMessage {
  const AgentNotice({required int epoch, required this.attestation, this.grants = const [], this.gone = false}) : super(epoch);
  final AgentAttestation attestation;
  final List<Grant> grants;
  final bool gone;
  String get agent => attestation.agent;
  @override
  String get type => 'agent';
  @override
  Map<String, Object?> body() => {
        'attestation': attestation.toJson(),
        'grants': [for (final g in grants) g.toJson()],
        if (gone) 'gone': true,
      };
}

/// The answer to an [AgentJoin] or [AgentLeave]: [accepted] with the agent's id and grants, and the highest op id
/// the host has handled from it ([lastClientSeq]), or why not ([reason], [message]).
final class AgentAnswer extends HostMessage {
  const AgentAnswer(
      {required int epoch, required this.localId, required this.agent, required this.accepted, this.grants = const [], this.lastClientSeq = 0,
      this.reason, this.message})
      : super(epoch);
  final String localId;
  final String agent;
  final bool accepted;
  final List<Grant> grants;
  final int lastClientSeq;
  final String? reason, message;

  static const invalid = 'invalid';
  static const unsupported = 'unsupported';
  static const tooMany = 'too_many';
  static const removed = 'removed';
  static const taken = 'taken';
  static const left = 'left';

  @override
  String get type => 'agent_answer';
  @override
  Map<String, Object?> body() => {
        'local': localId,
        'agent': agent,
        'accepted': accepted,
        'grants': [for (final g in grants) g.toJson()],
        'lastClientSeq': lastClientSeq,
        if (reason != null) 'reason': reason,
        if (message != null) 'message': message,
      };
}

/// The answer to an [UndoRequest] [clientSeq]: [done] with the seqs the inverses were confirmed as, or why not.
final class UndoAnswer extends HostMessage {
  const UndoAnswer({required int epoch, required this.clientSeq, required this.done, this.seqs = const [], this.reason, this.message}) : super(epoch);
  final int clientSeq;
  final bool done;
  final List<int> seqs;
  final String? reason, message;

  /// The sender may not undo that author's ops (only its own, its agents', or anyone's as the session's owner or a
  /// member who manages access).
  static const notAllowed = 'not_allowed';

  /// A later change depends on one of them, it is too old, or it can't be undone.
  static const conflict = 'conflict';

  /// The inverses were refused on their way in (a permission, a limit), as an op would be.
  static const refused = 'refused';
  static const invalid = 'invalid';

  @override
  String get type => 'undo_answer';
  @override
  Map<String, Object?> body() => {
        'clientSeq': clientSeq,
        'done': done,
        'seqs': seqs,
        if (reason != null) 'reason': reason,
        if (message != null) 'message': message,
      };
}

/// Chat messages (protocol 1.2), sent to every member who said 1.2, the sender too: one as it is posted, or the
/// recent ones ([history]) after a welcome. Kept in memory only, on both sides.
final class ChatNotice extends HostMessage {
  const ChatNotice({required int epoch, required this.entries, this.history = false}) : super(epoch);
  final List<ChatEntry> entries;
  final bool history;
  @override
  String get type => 'chat';
  @override
  Map<String, Object?> body() => {'entries': [for (final e in entries) e.toJson()], if (history) 'history': true};
}

/// The host refused this member's chat message [counter]: [reason] is one of the constants below.
final class ChatRefused extends HostMessage {
  const ChatRefused({required int epoch, required this.counter, required this.reason, required this.message}) : super(epoch);
  final int counter;
  final String reason, message;

  /// Empty, too long, or holding control or direction characters ([chatTextProblem]).
  static const invalid = 'invalid';

  /// Faster than [ChatSettings.perSecond] allows.
  static const rate = 'rate';

  /// The sender may not chat as that agent.
  static const permission = 'permission';

  @override
  String get type => 'chat_refused';
  @override
  Map<String, Object?> body() => {'n': counter, 'reason': reason, 'message': message};
}

/// Play together's state (protocol 1.3), sent to every member who said 1.3 whenever it changes, and after a welcome
/// while it is active; [why] names why it ended or a request closed ([PlayWhy]).
final class PlayNotice extends HostMessage {
  const PlayNotice({required int epoch, required this.state, this.why}) : super(epoch);
  final PlayState state;
  final String? why;
  @override
  String get type => 'play';
  @override
  Map<String, Object?> body() => {'state': state.toJson(), if (why != null) 'why': why};
}

/// The leader's command (protocol 1.3), stamped by the host with the leader it admitted ([from]), sent to its
/// followers only.
final class PlayCommandNotice extends HostMessage {
  const PlayCommandNotice({required int epoch, required this.from, required this.kind, required this.step, this.at, this.join = false})
      : super(epoch);
  final String from;
  final PlayCue kind;
  final double step;
  final int? at;
  final bool join;
  @override
  String get type => 'play_cmd';
  @override
  Map<String, Object?> body() => {'from': from, 'k': kind.name, 'step': step, if (at != null) 'at': at, if (join) 'join': true};
}

/// The host refused this member's play-together message [counter]: [reason] is one of the constants below.
final class PlayRefused extends HostMessage {
  const PlayRefused({required int epoch, required this.counter, required this.reason, required this.message}) : super(epoch);
  final int counter;
  final String reason, message;

  /// Faster than [PlaySettings] allow.
  static const rate = 'rate';

  /// Someone else leads or asks now.
  static const busy = 'busy';

  /// Nobody else connected can follow.
  static const alone = 'alone';

  /// The request answered is over.
  static const stale = 'stale';

  /// A command from a member who doesn't lead.
  static const notLeader = 'not_leader';

  /// A start too far from the host's clock.
  static const invalid = 'invalid';

  @override
  String get type => 'play_refused';
  @override
  Map<String, Object?> body() => {'n': counter, 'reason': reason, 'message': message};
}

/// The host's answer to [ClockPing] [counter]: its steady clock [at] (µs) when it answered.
final class ClockPong extends HostMessage {
  const ClockPong({required int epoch, required this.counter, required this.at}) : super(epoch);
  final int counter;
  final int at;
  @override
  String get type => 'clock';
  @override
  Map<String, Object?> body() => {'n': counter, 'at': at};
}

// ---------------------------------------------------------------------------------------------------------------
// Codec

/// A message as JSON text.
String encodeMessage(Object message) => switch (message) {
      ClientMessage m => jsonEncode(m.toJson()),
      HostMessage m => jsonEncode(m.toJson()),
      _ => throw ArgumentError('not a session message'),
    };

// A message, its ops list and an op's map add 3 levels; a snapshot adds snapshot, nodes, node and fields.
int _depth(CollabLimits l, {bool snapshot = false}) => l.maxDepth + 3 + 3 + (snapshot ? 4 : 0);

/// Decodes a member's message from untrusted [text]: at most one batch's worth of characters plus 64 KiB.
ClientMessage decodeClientMessage(String text, [CollabLimits limits = CollabLimits.standard]) {
  final v = parseJsonLimited(text, maxChars: limits.maxOpBytes + 65536, maxDepth: _depth(limits));
  return _wrap(() => _client(v, limits));
}

/// Decodes a host's message from untrusted [text] of at most [maxChars] (a catch-up holds a whole snapshot).
HostMessage decodeHostMessage(String text, {CollabLimits limits = CollabLimits.standard, int maxChars = 64 * 1024 * 1024}) {
  final v = parseJsonLimited(text, maxChars: maxChars, maxDepth: _depth(limits, snapshot: true));
  return _wrap(() => _host(v, limits));
}

T _wrap<T>(T Function() f) {
  try {
    return f();
  } on FormatException catch (e) {
    throw CollabDecodeError(e.message);
  }
}

Never _bad(String why) => throw CollabDecodeError(why);

T _f<T>(Map m, String k) {
  final v = m[k];
  if (v is! T) _bad('$k is missing or malformed');
  return v;
}

T? _opt<T>(Map m, String k) {
  final v = m[k];
  if (v == null) return null;
  if (v is! T) _bad('$k is malformed');
  return v;
}

int _seqField(Map m, String k) {
  final v = _f<int>(m, k);
  if (v < 0) _bad('$k is negative');
  return v;
}

List<Op> _ops(Map m, CollabLimits limits) {
  final l = _f<List>(m, 'ops');
  if (l.length > limits.maxBatchOps) _bad('over ${limits.maxBatchOps} ops');
  return [for (final o in l) opFromJson(o, limits)];
}

String _hashField(Map m) {
  final h = _f<String>(m, 'hash');
  if (!isBlobHash(h)) _bad('hash is not a SHA-256');
  return h;
}

String _nodeField(Map m, String k) {
  final n = _f<String>(m, k);
  if (!NodeIds.isValid(n)) _bad('$k is not a node id');
  return n;
}

List<String> _nodeList(Map m, String k) {
  final l = _opt<List>(m, k) ?? const [];
  if (l.length > maxSelection) _bad('$k names over $maxSelection nodes');
  return [
    for (final n in l)
      if (n is String && NodeIds.isValid(n)) n else _bad('$k holds a malformed node id'),
  ];
}

List<KnobValue> _knobs(Map m) {
  final l = _opt<List>(m, 'knobs') ?? const [];
  if (l.length > maxKnobsPerMessage) _bad('over $maxKnobsPerMessage knob values');
  return [for (final k in l) KnobValue.fromJson(k)];
}

String? _recField(Map m) {
  final r = m['rec'];
  if (r == null) return null;
  if (r is! String || !NodeIds.isValid(r)) _bad('rec is not a node id');
  return r;
}

String? _agentField(Map m, String k) {
  final a = _opt<String>(m, k);
  if (a != null && !isAgentId(a)) _bad('$k is not an agent id');
  return a;
}

List<Grant> _grants(Map m, CollabLimits limits) {
  final l = _opt<List>(m, 'grants') ?? const [];
  if (l.length > 256) _bad('too many grants');
  return [for (final g in l) grantFromJson(g)];
}

ClientMessage _client(Object? v, CollabLimits limits) {
  if (v is! Map) _bad('a message is not an object');
  final epoch = _seqField(v, 'epoch');
  switch (_f<String>(v, 't')) {
    case 'hello':
      final member = _f<String>(v, 'member');
      if (!AuthorIds.isValid(member)) _bad('member is not an author id');
      final format = _f<Map>(v, 'format');
      final protocol = ProtocolVersion.parse(_f<String>(v, 'protocol'));
      if (protocol == null) _bad('protocol is not major.minor');
      final score = _f<num>(v, 'score').toDouble();
      final app = _f<String>(v, 'app');
      final password = _opt<String>(v, 'password');
      final invite = _opt<String>(v, 'invite');
      final token = _opt<String>(v, 'token');
      if (app.length > 64 || (password?.length ?? 0) > 1024 || (invite?.length ?? 0) > 256 || (token?.length ?? 0) > 256) {
        _bad('a hello field is too long');
      }
      final lastSeq = _opt<int>(v, 'lastSeq');
      if ((lastSeq ?? 0) < 0) _bad('lastSeq is negative');
      return Hello(
        epoch: epoch,
        member: member,
        version: VersionInfo(
            appVersion: app,
            format: ProjectFormat(fileVersion: _seqField(format, 'fileVersion'), schemaHash: _f<String>(format, 'schemaHash')),
            protocol: protocol),
        password: password,
        invite: invite,
        token: token,
        lastSeq: lastSeq,
        score: score.isFinite ? score : 0,
      );
    case 'submit':
      return Submit(epoch: epoch, ops: _ops(v, limits));
    case 'resume':
      return Resume(epoch: epoch, fromSeq: _seqField(v, 'fromSeq'));
    case 'invite':
      final h = _f<String>(v, 'secretHash');
      final r = Role.byWire(_f<String>(v, 'role'));
      final uses = _opt<int>(v, 'maxUses') ?? 1;
      final ttl = _opt<int>(v, 'ttlMs');
      if (!RegExp(r'^[0-9a-f]{64}$').hasMatch(h) || r == null || uses < 1 || (ttl ?? 1) < 1) _bad('an invite is malformed');
      return CreateInvite(epoch: epoch, secretHash: h, role: r, maxUses: uses, ttlMs: ttl);
    case 'fence':
      final proof = _f<String>(v, 'proof');
      if (!RegExp(r'^[0-9a-f]{64}$').hasMatch(proof)) _bad('a fence proof is malformed');
      return FenceNotice(epoch: epoch, proof: proof);
    case 'bye':
      return Bye(epoch: epoch);
    case 'presence':
      final avatar = v['avatar'];
      final sel = v.containsKey('selection') ? _nodeList(v, 'selection') : null;
      return PresenceSend(
          epoch: epoch, counter: _seqField(v, 'n'), avatar: avatar == null ? null : Avatar.fromJson(avatar), selection: sel,
          setsRecording: v.containsKey('rec'), recording: _recField(v), knobs: _knobs(v), as: _agentField(v, 'as'));
    case 'lock':
      return LockRequest(epoch: epoch, node: _nodeField(v, 'node'), take: _f<bool>(v, 'take'), force: _opt<bool>(v, 'force') ?? false);
    case 'blob_query':
      return BlobQuery(epoch: epoch, hash: _hashField(v));
    case 'blob_put':
      return BlobPut(epoch: epoch, hash: _hashField(v), offset: _seqField(v, 'offset'), data: decodeChunk(_f<String>(v, 'data')));
    case 'blob_get':
      return BlobGet(epoch: epoch, hash: _hashField(v), offset: _seqField(v, 'offset'));
    case 'agent_join':
      return AgentJoin(epoch: epoch, attestation: AgentAttestation.fromJson(v['attestation']));
    case 'agent_leave':
      final l = _f<String>(v, 'local');
      if (!isValidAgentLocalId(l)) _bad('local is not an agent id');
      return AgentLeave(epoch: epoch, localId: l);
    case 'undo':
      final author = _f<String>(v, 'author');
      if (!AuthorIds.isValid(author)) _bad('author is not an author id');
      final seqs = _f<List>(v, 'seqs');
      if (seqs.isEmpty || seqs.length > limits.maxBatchOps) _bad('an undo names 1 to ${limits.maxBatchOps} changes');
      final cs = _seqField(v, 'clientSeq');
      if (cs < 1) _bad('clientSeq is under 1');
      return UndoRequest(
          epoch: epoch, author: author, clientSeq: cs, as: _agentField(v, 'as'),
          seqs: [for (final s in seqs) if (s is int && s > 0) s else _bad('a seq is malformed')]);
    case 'chat':
      final text = _f<String>(v, 'text');
      if (text.length > maxChatChars * 2 + 64) _bad('a chat message is too long');
      return ChatSend(epoch: epoch, counter: _seqField(v, 'n'), text: text, as: _agentField(v, 'as'));
    case 'play':
      final kind = PlayAsk.byWire(_f<String>(v, 'k'));
      if (kind == null) _bad('unknown play kind');
      final leader = _opt<String>(v, 'leader');
      if (leader != null && !AuthorIds.isValid(leader)) _bad('leader is not an author id');
      if ((kind == PlayAsk.accept || kind == PlayAsk.decline) && leader == null) _bad('an answer names no leader');
      final rtt = _opt<int>(v, 'rtt');
      if (rtt != null && (rtt < 0 || rtt > maxPlayRttUs)) _bad('rtt is out of range');
      return PlaySend(epoch: epoch, counter: _seqField(v, 'n'), kind: kind, leader: leader, rtt: rtt);
    case 'play_cmd':
      final (kind, step, at, join) = _playCue(v);
      return PlayCommandSend(epoch: epoch, counter: _seqField(v, 'n'), kind: kind, step: step, at: at, join: join);
    case 'clock':
      return ClockPing(epoch: epoch, counter: _seqField(v, 'n'));
    default:
      _bad('unknown message ${v['t']}');
  }
}

HostMessage _host(Object? v, CollabLimits limits) {
  if (v is! Map) _bad('a message is not an object');
  final epoch = _seqField(v, 'epoch');
  switch (_f<String>(v, 't')) {
    case 'welcome':
      final last = _opt<int>(v, 'lastClientSeq');
      if ((last ?? 0) < 0) _bad('lastClientSeq is negative');
      final terms = _opt<String>(v, 'terms'), copies = _opt<String>(v, 'copies');
      if (terms != null && !isTermsWord(terms)) _bad('the terms are not one word of a to z');
      if (copies != null && MemberCopies.byWire(copies) == null) _bad('unknown copies $copies');
      return Welcome(
          epoch: epoch,
          sessionId: _f<String>(v, 'sessionId'),
          seq: _seqField(v, 'seq'),
          grants: [for (final g in _f<List>(v, 'grants')) grantFromJson(g)],
          owner: _f<String>(v, 'owner'),
          token: _opt<String>(v, 'token'),
          fence: _opt<String>(v, 'fence'),
          lastClientSeq: last,
          terms: terms,
          copies: copies,
          protocol: v['protocol'] is String ? ProtocolVersion.parse(v['protocol'] as String) : null);
    case 'catchup':
      final hasSnap = v.containsKey('snapshot');
      return Catchup(
          epoch: epoch, snapshotSeq: hasSnap ? _seqField(v, 'snapshotSeq') : null, snapshot: hasSnap ? v['snapshot'] : null, ops: _ops(v, limits));
    case 'ack':
      return Ack(epoch: epoch, clientSeq: _seqField(v, 'clientSeq'), seq: _seqField(v, 'seq'), key: _opt<String>(v, 'key'));
    case 'reject':
      return Reject(epoch: epoch, clientSeq: _seqField(v, 'clientSeq'), reason: _f<String>(v, 'reason'), message: _f<String>(v, 'message'));
    case 'ops':
      return Ops(epoch: epoch, ops: _ops(v, limits));
    case 'session':
      final s = v['state'];
      return SessionUpdate(epoch: epoch, successors: [
        for (final x in _f<List>(v, 'successors'))
          if (x is Map && x['member'] is String && x['score'] is num)
            Successor(x['member'] as String, (x['score'] as num).toDouble())
          else
            _bad('a successor is malformed'),
      ], state: s == null ? null : SessionState.fromJson(s));
    case 'refused':
      return Refused(epoch: epoch, reason: _f<String>(v, 'reason'), message: _f<String>(v, 'message'));
    case 'presence':
      final member = _f<String>(v, 'member');
      if (!AuthorIds.isValid(member)) _bad('member is not an author id');
      final avatar = v['avatar'];
      return PresenceNotice(
          epoch: epoch, member: member, counter: _seqField(v, 'n'), gone: _opt<bool>(v, 'gone') ?? false,
          avatar: avatar == null ? null : Avatar.fromJson(avatar), selection: _nodeList(v, 'selection'), recording: _recField(v),
          locks: _nodeList(v, 'locks'), knobs: _knobs(v));
    case 'lock':
      final holder = _opt<String>(v, 'holder');
      if (holder != null && !AuthorIds.isValid(holder)) _bad('holder is not an author id');
      final reason = _opt<String>(v, 'reason');
      if ((reason?.length ?? 0) > 64) _bad('reason is too long');
      return LockAnswer(
          epoch: epoch, node: _nodeField(v, 'node'), granted: _f<bool>(v, 'granted'), holder: holder,
          lockEpoch: _seqField(v, 'lockEpoch'), leaseMs: _seqField(v, 'leaseMs'), reason: reason);
    case 'blob_status':
      final size = _seqField(v, 'size'), offset = _seqField(v, 'offset');
      if (size > maxBlobBytes || offset > size) _bad('a blob status is out of range');
      return BlobStatus(epoch: epoch, hash: _hashField(v), offset: offset, size: size, complete: _f<bool>(v, 'complete'));
    case 'blob_data':
      final size = _seqField(v, 'size'), offset = _seqField(v, 'offset');
      if (size > maxBlobBytes || offset > size) _bad('a blob chunk is out of range');
      return BlobData(epoch: epoch, hash: _hashField(v), offset: offset, size: size, data: decodeChunk(_f<String>(v, 'data')));
    case 'blob_error':
      final reason = _f<String>(v, 'reason'), message = _f<String>(v, 'message');
      if (reason.length > 64 || message.length > 1024) _bad('a blob error is too long');
      return BlobError(epoch: epoch, hash: _hashField(v), reason: reason, message: message);
    case 'agent':
      return AgentNotice(
          epoch: epoch, attestation: AgentAttestation.fromJson(v['attestation']), grants: _grants(v, limits),
          gone: _opt<bool>(v, 'gone') ?? false);
    case 'agent_answer':
      final l = _f<String>(v, 'local'), agent = _f<String>(v, 'agent');
      if (!isValidAgentLocalId(l) || !isAgentId(agent)) _bad('an agent answer names a malformed agent');
      final reason = _opt<String>(v, 'reason'), message = _opt<String>(v, 'message');
      if ((reason?.length ?? 0) > 64 || (message?.length ?? 0) > 1024) _bad('an agent answer is too long');
      return AgentAnswer(
          epoch: epoch, localId: l, agent: agent, accepted: _f<bool>(v, 'accepted'), grants: _grants(v, limits),
          lastClientSeq: _seqField(v, 'lastClientSeq'), reason: reason, message: message);
    case 'undo_answer':
      final seqs = _f<List>(v, 'seqs');
      if (seqs.length > limits.maxBatchOps) _bad('an undo answer names too many changes');
      final reason = _opt<String>(v, 'reason'), message = _opt<String>(v, 'message');
      if ((reason?.length ?? 0) > 64 || (message?.length ?? 0) > 1024) _bad('an undo answer is too long');
      return UndoAnswer(
          epoch: epoch, clientSeq: _seqField(v, 'clientSeq'), done: _f<bool>(v, 'done'), reason: reason, message: message,
          seqs: [for (final s in seqs) if (s is int && s > 0) s else _bad('a seq is malformed')]);
    case 'chat':
      final l = _f<List>(v, 'entries');
      if (l.length > maxChatHistory) _bad('over $maxChatHistory chat messages');
      return ChatNotice(epoch: epoch, entries: [for (final e in l) ChatEntry.fromJson(e)], history: _opt<bool>(v, 'history') ?? false);
    case 'chat_refused':
      final reason = _f<String>(v, 'reason'), message = _f<String>(v, 'message');
      if (reason.length > 64 || message.length > 1024) _bad('a chat refusal is too long');
      return ChatRefused(epoch: epoch, counter: _seqField(v, 'n'), reason: reason, message: message);
    case 'play':
      final why = _opt<String>(v, 'why');
      if (why != null && !PlayWhy.all.contains(why)) _bad('unknown play why');
      return PlayNotice(epoch: epoch, state: PlayState.fromJson(v['state']), why: why);
    case 'play_cmd':
      final from = _f<String>(v, 'from');
      if (!AuthorIds.isValid(from)) _bad('from is not an author id');
      final (kind, step, at, join) = _playCue(v);
      return PlayCommandNotice(epoch: epoch, from: from, kind: kind, step: step, at: at, join: join);
    case 'play_refused':
      final reason = _f<String>(v, 'reason'), message = _f<String>(v, 'message');
      if (reason.length > 64 || message.length > 1024) _bad('a play refusal is too long');
      return PlayRefused(epoch: epoch, counter: _seqField(v, 'n'), reason: reason, message: message);
    case 'clock':
      final at = _f<int>(v, 'at');
      if (at < 0 || at > maxPlayClockUs) _bad('a clock answer is out of range');
      return ClockPong(epoch: epoch, counter: _seqField(v, 'n'), at: at);
    default:
      _bad('unknown message ${v['t']}');
  }
}

/// A transport command's kind, step, time and join flag, checked: a start needs a time (µs, at least 0).
(PlayCue, double, int?, bool) _playCue(Map v) {
  final kind = PlayCue.byWire(_f<String>(v, 'k'));
  if (kind == null) _bad('unknown play command');
  final step = _f<num>(v, 'step').toDouble();
  if (!isPlayStep(step)) _bad('step is out of range');
  final at = _opt<int>(v, 'at');
  if (kind == PlayCue.start && (at == null || at < 0 || at > maxPlayClockUs)) _bad('a start names no time in range');
  return (kind, step, kind == PlayCue.start ? at : null, _opt<bool>(v, 'join') ?? false);
}
