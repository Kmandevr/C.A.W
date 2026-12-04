// The live session as the screens see it: a ChangeNotifier over a CollabLink that reads roles and copy grants from
// members' grants, composes the grants a role, an assignment and a copy grant make, and answers save and export
// through the copy rule (rights.dart). Behind the collaboration flag (collab_flag.dart).
import 'dart:async';

import 'package:caw_collab/caw_collab.dart';
import 'package:flutter/foundation.dart';

import 'assets.dart';
import 'link.dart';
import 'rights.dart';

/// A member's role as its grants show it: a preset, or custom (any other set of grants).
enum MemberRole { owner, collaborator, worker, viewer, custom }

/// The role presets that can be given (the owner's is never given).
const givableRoles = [Role.collaborator, Role.worker, Role.viewer];

class CollabSession extends ChangeNotifier implements SessionCopyGate {
  CollabSession(this.link) {
    _sub = link.changes.listen((_) => notifyListeners());
  }

  final CollabLink link;
  late final StreamSubscription<void> _sub;

  /// The settings the next hosted session starts with (kept while the sheet is closed).
  final draft = HostDraft();

  /// Called when this device leaves a session whose song it may not keep: the open session copy goes, unsaved.
  Future<void> Function()? onPurge;

  @override
  String? sessionProjectId;

  SessionPhase get phase => link.phase;
  bool get isHosting => phase == SessionPhase.hosting;
  bool get inSession => phase == SessionPhase.hosting || phase == SessionPhase.joined;
  bool get busy => phase == SessionPhase.starting || phase == SessionPhase.connecting || phase == SessionPhase.knocking ||
      phase == SessionPhase.leaving;

  /// Whether this device may keep (save, export, duplicate) the session's song.
  @override
  bool get mayKeepCopy =>
      mayKeepSessionCopy(isHost: isHosting, granted: hasCopyGrant(link.myGrants));

  /// Whether the members' list lets this device change access: the host's owner, or a member given manage_access.
  bool get managesAccess => isHosting || link.myGrants.any((g) => g.capability == Capability.manageAccess && g.scope == rootId);

  // Starting and ending.

  Future<void> host() => link.host(draft);

  Future<void> join(InviteLink invite, {required String name, String? password}) =>
      link.join(invite, name: name, password: password);

  /// Leaves (or ends) the session. A member without a copy grant loses the session copy: [onPurge] runs after the
  /// link has deleted its fetched files.
  Future<void> leave() async {
    final keep = mayKeepCopy;
    await link.leave();
    if (!keep) await onPurge?.call();
    sessionProjectId = null;
    notifyListeners();
  }

  // Members.

  /// [m]'s role from its grants (null grants: not known on this device).
  static MemberRole? roleOf(SessionMember m) {
    final g = m.grants;
    if (g == null) return null;
    if (m.isOwner) return MemberRole.owner;
    // Without the copy grant (render_export, which the copy rule decides apart from the role) a worker's project
    // grants are a viewer's: a worker is told by its assigned tracks.
    final root = {for (final x in g) if (x.scope == rootId && x.capability != Capability.renderExport) x.capability};
    bool same(Role r) {
      final want = r.capabilities.difference({Capability.renderExport});
      return root.length == want.length && root.containsAll(want);
    }

    if (same(Role.collaborator)) return MemberRole.collaborator;
    if (same(Role.viewer)) return assignedOf(m).isEmpty ? MemberRole.viewer : MemberRole.worker;
    return MemberRole.custom;
  }

  /// Whether [grants] hold the copy grant: `render_export` on the project.
  static bool hasCopyGrant(List<Grant> grants) =>
      grants.any((g) => g.capability == Capability.renderExport && g.scope == rootId);

  /// The scopes [m] is assigned (edit_content on a node other than the project).
  static List<String> assignedOf(SessionMember m) =>
      [for (final g in m.grants ?? const <Grant>[]) if (g.capability == Capability.editContent && g.scope != rootId) g.scope];

  /// The grants [role] makes with a copy grant or not and its [assigned] scopes (edit_content and edit_code on each).
  static List<Grant> grantsFor(Role role, {required bool copy, Iterable<String> assigned = const []}) => [
        for (final g in role.grants) if (g.capability != Capability.renderExport) g,
        if (copy) const Grant(Capability.renderExport, rootId),
        for (final s in assigned) ...[Grant(Capability.editContent, s), Grant(Capability.editCode, s)],
      ];

  Role _presetOf(SessionMember m) => switch (roleOf(m)) {
        MemberRole.worker => Role.worker,
        MemberRole.viewer => Role.viewer,
        _ => Role.collaborator,
      };

  /// Gives [m] the [role] preset, keeping its copy grant and assignment.
  Future<bool> setRole(SessionMember m, Role role) =>
      link.setAccess(m.id, grantsFor(role, copy: hasCopyGrant(m.grants ?? const []), assigned: assignedOf(m)));

  /// Gives [m] a copy to keep, or takes the grant back (a copy already kept can't be recalled).
  Future<bool> setCopy(SessionMember m, bool copy) =>
      link.setAccess(m.id, grantsFor(_presetOf(m), copy: copy, assigned: assignedOf(m)));

  /// Assigns [m] the tracks [scopes] (it may edit inside them whatever its role), keeping its role and copy grant.
  Future<bool> assign(SessionMember m, Iterable<String> scopes) =>
      link.setAccess(m.id, grantsFor(_presetOf(m), copy: hasCopyGrant(m.grants ?? const []), assigned: scopes));

  /// Removes [m]: no grants left, disconnected and refused from then on; its session-only copy goes with it.
  Future<bool> remove(SessionMember m) => link.setAccess(m.id, const []);

  /// Who holds the soft lock on [node], or null.
  SessionMember? lockHolder(String node) {
    for (final m in link.members) {
      if (m.locks.contains(node)) return m;
    }
    return null;
  }

  /// The members (not this device) with [node] selected, recording on it or holding its lock: a track's marks.
  List<SessionMember> presentOn(String node) => [
        for (final m in link.members)
          if (!m.isSelf && m.connected && (m.selection.contains(node) || m.recording == node || m.locks.contains(node))) m,
      ];

  /// How many of the session's sounds are still on their way, and how far along they are together (0 to 1).
  (int, double)? get downloading {
    var n = 0, got = 0, size = 0;
    for (final s in link.assets.values) {
      if (s.state != CollabAssetState.downloading && s.state != CollabAssetState.waiting) continue;
      n++;
      got += s.received;
      size += s.size;
    }
    if (n == 0) return null;
    return (n, size == 0 ? 0.0 : got / size);
  }

  @override
  void dispose() {
    _sub.cancel();
    super.dispose();
  }
}
