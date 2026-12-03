// A member's local changes as the sync engine reports them (draft, pending, confirmed, rejected), the engine's
// settings and bounds, and the error a full queue throws.
import '../limits.dart';
import '../ops.dart';

/// Where a local change stands.
enum ChangeStatus {
  /// Held back on this device: made while offline (with [ClientSettings.holdOfflineEdits]), made while other
  /// drafts wait, or refused by the host for want of permission. It shows in the local view and is sent only
  /// when the person publishes it ([SyncClient.publishDrafts]).
  draft,

  /// Sent, or waiting to be sent, and not yet answered.
  pending,

  /// The host confirmed it; [Change.seq] is its place in the session's order.
  confirmed,

  /// The host refused it ([Change.reason], [Change.message]), or the person discarded the draft.
  rejected,

  /// The host settled it so long ago that it no longer remembers whether it confirmed or refused it (its answer
  /// was lost and its dedupe memory has moved on); the confirmed state holds whatever happened.
  unknown,
}

/// One local change at one moment (a value: the engine hands out a new one whenever the change moves on).
class Change {
  const Change({required this.id, required this.status, required this.op, this.clientSeq, this.seq, this.reason, this.message});

  /// The change's id on this device (never reused, kept across restarts).
  final int id;
  final ChangeStatus status;

  /// The op as this member made it; once confirmed, with the host's seq and, after a tie-break, the host's key.
  final Op op;

  /// The op id the host dedupes by (with the member id), set while the change is pending and after.
  final int? clientSeq;
  final int? seq;
  final String? reason;
  final String? message;

  /// Why a draft was discarded.
  static const discarded = 'discarded';

  /// Why an unanswered change became a draft: the host has handled op ids from this member beyond this device's
  /// counter (its store was lost or restored from an older copy), so the change's op id may name another op.
  static const storeBehind = 'store_behind';

  @override
  String toString() => 'Change($id ${status.name}${seq == null ? '' : ' seq $seq'}${reason == null ? '' : ' $reason'})';
}

/// Thrown by [SyncClient.edit] when the local queue is at [ClientSettings.maxLocalChanges] or
/// [ClientSettings.maxLocalBytes]: the person waits for the host to catch up, or discards drafts.
class ClientFull implements Exception {
  const ClientFull(this.message);
  final String message;
  @override
  String toString() => 'ClientFull: $message';
}

/// The sync engine's bounds and timings.
///
/// Assumption: the numbers are this package's own choices (the design names the mechanisms, not the values); the
/// timings suit a phone on a flaky network and a later step can tune them.
class ClientSettings {
  const ClientSettings({
    this.limits = CollabLimits.standard,
    this.maxLocalChanges = 10000,
    this.maxLocalBytes = 64 * 1024 * 1024,
    this.maxBatchOps = 256,
    this.maxBuffered = 8192,
    this.historySize = 256,
    this.resendAfterMs = 2000,
    this.syncEveryMs = 15000,
    this.joinTimeoutMs = 10000,
    this.shadowEveryOps = 256,
    this.maxHostMessageChars = 64 * 1024 * 1024,
    this.holdOfflineEdits = true,
    this.draftOnPermission = true,
  });

  /// The caps every op and every host message is held to (the host's, so what passes here passes there).
  final CollabLimits limits;

  /// The most drafts and unconfirmed changes held at once, and their most bytes as JSON.
  final int maxLocalChanges;
  final int maxLocalBytes;

  /// The most ops in one submit (at most [CollabLimits.maxBatchOps]); one submit is in flight at a time, so the
  /// host sees a member's ops in the order they were made.
  final int maxBatchOps;

  /// The most confirmed ops held while an earlier one is missing; past it the engine drops them and asks again.
  final int maxBuffered;

  /// How many settled changes [SyncClient.history] keeps.
  final int historySize;

  /// How long an unanswered submit, or a gap in the confirmed order, waits before it is sent or asked for again.
  final int resendAfterMs;

  /// How often a connected member asks for anything it missed even when it sees no gap (a lost broadcast leaves
  /// none).
  final int syncEveryMs;

  /// How long a connection may go without a welcome, or a joined one without any state, before it is dropped
  /// for a fresh one.
  final int joinTimeoutMs;

  /// How many confirmed ops go by before the confirmed state is written to the store again.
  final int shadowEveryOps;

  /// The longest host message read from text (a catch-up carries a whole snapshot).
  final int maxHostMessageChars;

  /// Whether changes made while not joined become drafts (true) or wait in the pending queue to be sent at the
  /// next join (false).
  final bool holdOfflineEdits;

  /// Whether a change the host refuses for want of permission becomes a draft (true) or is rejected (false).
  final bool draftOnPermission;

  /// Why these settings can't be used, or null.
  String? get problem {
    if (maxBatchOps < 1 || maxBatchOps > limits.maxBatchOps) return 'maxBatchOps is outside 1..${limits.maxBatchOps}';
    if (maxLocalChanges < 1 || maxLocalBytes < 1 || maxBuffered < 1 || historySize < 0 || shadowEveryOps < 1) return 'a bound is under 1';
    if (resendAfterMs < 1 || syncEveryMs < 1 || joinTimeoutMs < 1) return 'a timing is under 1 ms';
    return null;
  }
}
