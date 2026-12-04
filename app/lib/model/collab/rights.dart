// Who keeps the song after a live session: the host's contribution-rights choice, the copy rule (owner, 2026-12-03:
// only the host and the people the host gives a copy keep the song) and the gate save and export ask.
//
// [Assumption] The notice texts below wait on a lawyer's check before collaboration is switched on.
import 'package:caw_collab/caw_collab.dart' show Capability, Grant, MemberCopies, rootId;

/// The host's choice of contribution rights for one session, shown to everyone before they join.
enum ContributionRights {
  /// The default: the owner keeps every right, and members get no copy unless the host gives them one.
  ownerReserved('reserved', 'All rights reserved by the owner',
      'The owner keeps all rights to the song and to what you add to it in this session. You get no copy of the song '
          'unless the host gives you one.'),

  /// Members keep a copy, and each person's additions stay credited to them.
  sharedWithCredit('credit', 'Shared with credit',
      'Everyone in the session may keep a copy of the song, and what each person adds stays credited to them.'),

  /// Each person keeps the rights to what they add; the song itself stays the owner's.
  eachKeepsOwn('own', 'Each keeps their own parts',
      'Each person keeps the rights to the parts they add. The song stays the owner\'s: you get no copy of it unless the '
          'host gives you one.');

  const ContributionRights(this.wire, this.label, this.notice);

  /// The word an invite carries for it (`InviteLink.terms`).
  final String wire;
  final String label;

  /// The notice joining people read ([Assumption], pending a lawyer's check).
  final String notice;

  /// Whether every member gets a copy when they join, whatever their role; otherwise only the host's per-person copy
  /// grant gives one.
  bool get membersKeepCopy => this == sharedWithCredit;

  /// The host setting that does it ([HostSettings.memberCopies]): every member's copy grant at admission, or none.
  MemberCopies get memberCopies => membersKeepCopy ? MemberCopies.everyone : MemberCopies.none;

  static ContributionRights? byWire(String? wire) {
    for (final r in values) {
      if (r.wire == wire) return r;
    }
    return null;
  }
}

/// The copy rule, as the consent text says it (owner, 2026-12-03).
const String copyRule = 'Only the host and people they give a copy to keep the song. Everyone else works on a '
    'session-only copy that C.A.W does not save or export, and removes when they leave or are removed.';

/// What the copy rule can't do, said with it.
const String copyCaveat = 'This stops casual copying, not a determined copier: a changed app could keep what it '
    'receives, and a copy someone was given can\'t be taken back.';

/// Whether this device may keep a copy of the session's song: the host always, a member only with a copy grant
/// (`render_export` on the project, given by the rights choice or by the host one person at a time).
bool mayKeepSessionCopy({required bool isHost, required bool granted}) => isHost || granted;

/// Whether [grants] hold the copy grant: `render_export` on the project.
bool holdsCopyGrant(List<Grant> grants) => grants.any((g) => g.capability == Capability.renderExport && g.scope == rootId);

/// What save and export ask while a session's song is open: whether the project [projectId] is a session-only copy
/// this device may not keep. The app's own projects are never held back.
abstract interface class SessionCopyGate {
  /// The project id of the session's song on this device, or null when none is open.
  String? get sessionProjectId;

  /// Whether this device may keep (save, export, duplicate) the session's song.
  bool get mayKeepCopy;
}

/// Why save and export are off for a session-only copy, one line.
const String sessionOnlyReason = 'Session-only copy: the host hasn\'t given you a copy to keep.';

/// What a save, export, render or template of a session-only copy throws in the model (the screens say
/// [sessionOnlyReason] before it gets there).
class SessionCopyRefused implements Exception {
  const SessionCopyRefused();
  String get message => sessionOnlyReason;
  @override
  String toString() => sessionOnlyReason;
}
