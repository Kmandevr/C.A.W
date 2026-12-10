// The live session as the screens see it: a ChangeNotifier over a CollabLink that reads roles and copy grants from
// members' grants, composes the grants a role, an assignment and a copy grant make (shown at once, until the host
// confirms them), answers save and export through the copy rule (rights.dart), drops a session-only copy however the
// session ends (or hands a kept one to the song bridge, song_bridge.dart), and checks the host's own contribution
// rights against the invite's. Behind the collaboration flag (collab_flag.dart).
import 'dart:async';

import 'package:caw_collab/caw_collab.dart';
import 'package:flutter/foundation.dart';

import '../project.dart' show ProjectDoc;
import 'assets.dart';
import 'link.dart';
import 'project_tree.dart';
import 'rights.dart';

/// A member's role as its grants show it: a preset, or custom (any other set of grants).
enum MemberRole { owner, collaborator, worker, viewer, custom }

/// The role presets that can be given (the owner's is never given).
const givableRoles = [Role.collaborator, Role.worker, Role.viewer];

class CollabSession extends ChangeNotifier implements SessionCopyGate {
  CollabSession(this.link, {this.onDispose, this.confirmWithin = const Duration(seconds: 10)}) {
    _sub = link.changes.listen((_) => _onLink());
  }

  final CollabLink link;
  late final StreamSubscription<void> _sub;

  /// Runs when the session is disposed (the live link's own teardown).
  final Future<void> Function()? onDispose;

  /// How long an access change may wait for the host's confirmation before it counts as failed.
  final Duration confirmWithin;

  /// The settings the next hosted session starts with (kept while the sheet is closed).
  final draft = HostDraft();

  /// Called when this device leaves a session whose song it may not keep, or the host ends it or removes this
  /// device: the open session copy goes, unsaved.
  Future<void> Function()? onPurge;

  /// Called when this device leaves a session whose song it may keep (the host, or a member given a copy), before
  /// the session's own state is forgotten: the song bridge takes the kept sounds into the library.
  Future<void> Function()? onKeep;

  /// Whether the last session this device left kept its song (null: none left yet).
  bool? lastKept;

  @override
  String? sessionProjectId;

  /// Why the last access change failed, until the next one.
  String? accessError;

  bool _active = false, _owned = false, _accepted = false;
  List<Grant> _lastGrants = const [];
  Future<void>? _settling;
  final _pending = <String, ({List<Grant> grants, Timer timer})>{};

  SessionPhase get phase => link.phase;
  bool get isHosting => phase == SessionPhase.hosting;
  bool get inSession => phase == SessionPhase.hosting || phase == SessionPhase.joined;
  bool get busy => phase == SessionPhase.starting || phase == SessionPhase.connecting || phase == SessionPhase.knocking ||
      phase == SessionPhase.leaving;

  /// Whether this device started the session it is in (recorded when hosting starts, kept until it is left): the
  /// owner keeps the song through the leaving phase too.
  bool get ownsSession => _owned || isHosting;

  /// This device's grants: the latest that were not none (a removal empties them, but a copy given can't be
  /// taken back).
  List<Grant> get _grants {
    final g = link.myGrants;
    if (g.isNotEmpty && inSession) _lastGrants = g;
    return _lastGrants;
  }

  /// Whether this device may keep (save, export, duplicate) the session's song.
  @override
  bool get mayKeepCopy => mayKeepSessionCopy(isHost: ownsSession, granted: holdsCopyGrant(_grants));

  /// Whether the members' list lets this device change access: the host's owner, or a member given manage_access.
  bool get managesAccess => isHosting || link.myGrants.any((g) => g.capability == Capability.manageAccess && g.scope == rootId);

  // Chat (protocol 1.2; in memory only, never saved: ChatLink).

  ChatLink? get _chatLink => switch (link) {
        final ChatLink l => l,
        _ => null,
      };

  int _chatWatchers = 0;

  /// Whether this session has chat: in a session, over a link that carries it.
  bool get hasChat => inSession && _chatLink != null;

  /// Whether the host relays chat (an older host's C.A.W doesn't).
  bool get chatAvailable => hasChat && _chatLink!.chatAvailable;

  /// The messages, oldest first.
  List<ChatEntry> get chat => hasChat ? _chatLink!.chat : const [];

  /// Others' messages not seen yet: none while the chat is on screen ([watchChat]).
  int get chatUnread => hasChat && _chatWatchers == 0 ? _chatLink!.chatUnread : 0;

  /// Why the host refused this device's last message, until the next one.
  String? get chatProblem => hasChat ? _chatLink!.chatProblem : null;

  /// Sends [text]; returns why it can't go, or null when it went.
  String? sendChat(String text) {
    final l = _chatLink;
    if (l == null || !inSession) return 'You are not in a session.';
    final why = l.sendChat(text);
    notifyListeners();
    return why;
  }

  /// The chat is on screen: messages count as read while any watcher is ([unwatchChat] when it goes).
  void watchChat() {
    _chatWatchers++;
    _chatLink?.markChatRead();
    _notifySoon();
  }

  void unwatchChat() {
    if (_chatWatchers > 0) _chatWatchers--;
    _notifySoon();
  }

  // Play together (protocol 1.3; in memory only: PlayLink, play_together.dart).

  PlayLink? get _playLink => switch (link) {
        final PlayLink l => l,
        _ => null,
      };

  /// Whether this session can show play together: in a session, over a link that carries it.
  bool get hasPlay => inSession && _playLink != null;

  /// This device's play-together side, or null outside a session or with a host older than 1.3 ([playUnsupported]).
  PlayClient? get play => hasPlay ? _playLink!.playClient : null;

  /// Whether the host is known to be too old for play together.
  bool get playUnsupported => hasPlay && _playLink!.playKnown && _playLink!.playClient == null;

  /// [id] as the members list shows it now, or by its handle once it has left.
  SessionMember memberOf(String id) => link.members.where((m) => m.id == id).firstOrNull ?? SessionMember(id: id, connected: false);

  /// The member's name for play together's lines: the name it chose, else its handle.
  String playName(String id) {
    final n = memberOf(id).name;
    return n == null || n.isEmpty ? memberHandle(id) : n;
  }

  String? _sendPlay(ClientMessage Function(PlayClient c, int epoch) build) {
    final l = _playLink, c = play;
    if (l == null || c == null) return 'Play together isn\'t available in this session.';
    if (!l.sendPlay((e) => build(c, e))) return 'Not connected to the host right now: try again in a moment.';
    notifyListeners();
    return null;
  }

  /// Asks the others to follow this device's transport; returns why it can't go, or null when it went.
  String? askToLead() => _sendPlay((c, e) => c.ask(e));

  /// Follows the member asking ([PlayClient.askedBy]), or declines.
  String? answerPlay({required bool accept}) {
    final who = play?.askedBy;
    if (who == null) return 'That request is over.';
    return _sendPlay((c, e) => accept ? c.accept(e, who) : c.decline(e, who));
  }

  /// Stops leading, stops following, or takes this device's request back.
  String? endPlay() => _sendPlay((c, e) => c.end(e));

  bool _disposed = false;

  // Watching starts in a widget's initState and ends in its dispose, both while the tree is being built: the badge
  // and the menu hear of it once that is over.
  void _notifySoon() => scheduleMicrotask(() {
        if (!_disposed) notifyListeners();
      });

  /// Who sent [e], as the members list shows them now ("Kim @3f9a-c21b", an AI as "Claude (Kim's AI)"), or by the
  /// name it had when it wrote, beside its authenticated handle, once it has left.
  SessionMember chatSender(ChatEntry e) =>
      link.members.where((m) => m.id == e.member).firstOrNull ?? SessionMember(id: e.member, name: e.name, connected: false);

  void _onLink() {
    if (_chatWatchers > 0) _chatLink?.markChatRead();
    final p = link.phase;
    if (p == SessionPhase.hosting) _owned = true;
    if (inSession) {
      _active = true;
      _grants;
    }
    if (p == SessionPhase.idle && _active) unawaited(_settle());
    _reconcile();
    notifyListeners();
  }

  // Starting and ending.

  Future<void> host() async {
    lastKept = null;  // the last session's ending is not this one's
    await link.host(draft);
    _owned = true;
    _active = true;
  }

  Future<void> join(InviteLink invite, {required String name, String? password}) async {
    _accepted = false;
    lastKept = null;  // the last session's ending is not this one's
    await link.join(invite, name: name, password: password);
    if (inSession) _active = true;
  }

  /// Gives up a join still connecting or knocking.
  Future<void> cancelJoin() => link.cancelJoin();

  /// Leaves (or ends) the session. A member without a copy grant loses the session copy: [onPurge] runs after the
  /// link has deleted its fetched files. The same happens when the link goes idle by itself (the host ended the
  /// session or removed this device).
  Future<void> leave() async {
    if (inSession) {
      _active = true;
      _grants;
    }
    await link.leave();
    await _settle();
  }

  /// Once per session, however it ended: a session-only copy goes, and the session's own state is forgotten.
  Future<void> _settle() {
    final running = _settling;
    if (running != null) return running;
    if (!_active) return Future.value();
    _active = false;
    final f = _settling = _purge();
    return f.whenComplete(() {
      if (identical(_settling, f)) _settling = null;
    });
  }

  Future<void> _purge() async {
    final keep = lastKept = mayKeepCopy;
    try {
      if (keep) {
        await onKeep?.call();
      } else {
        await onPurge?.call();
      }
    } finally {
      sessionProjectId = null;
      _owned = false;
      _accepted = false;
      _lastGrants = const [];
      _clearPending();
      notifyListeners();
    }
  }

  // The contribution rights as the host said them.

  /// Whether the host's own rights (its welcome) differ from what the invite said and the consent showed.
  bool get rightsDiffer {
    if (phase != SessionPhase.joined || !link.rightsFromHost) return false;
    final shown = link.invitedRights ?? ContributionRights.ownerReserved;
    final said = link.rights ?? ContributionRights.ownerReserved;
    if (said != shown) return true;
    final copies = link.hostCopies;
    return copies != null && copies != said.memberCopies;
  }

  /// Whether this member must agree again before going on (or leave): the host's rights are not the consent's.
  bool get needsConsent => rightsDiffer && !_accepted;

  /// The member agreed to the host's own rights.
  void acceptRights() {
    _accepted = true;
    notifyListeners();
  }

  // Members.

  /// The session's members, with access changes still waiting for the host shown as made.
  List<SessionMember> get members => [
        for (final m in link.members)
          if (_pending[m.id] case final p?) m.withGrants(p.grants) else m,
      ];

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
  static bool hasCopyGrant(List<Grant> grants) => holdsCopyGrant(grants);

  /// The scopes [m] is assigned (edit_content on a node other than the project).
  static List<String> assignedOf(SessionMember m) =>
      [for (final g in m.grants ?? const <Grant>[]) if (g.capability == Capability.editContent && g.scope != rootId) g.scope];

  /// The grants [role] makes with a copy grant or not and its [assigned] scopes (edit_content and edit_code on each).
  static List<Grant> grantsFor(Role role, {required bool copy, Iterable<String> assigned = const []}) => [
        for (final g in role.grants) if (g.capability != Capability.renderExport) g,
        if (copy) const Grant(Capability.renderExport, rootId),
        for (final s in assigned) ...[Grant(Capability.editContent, s), Grant(Capability.editCode, s)],
      ];

  /// [m]'s grants as this device last set or saw them.
  List<Grant> _current(SessionMember m) =>
      _pending[m.id]?.grants ?? link.members.where((x) => x.id == m.id).firstOrNull?.grants ?? m.grants ?? const [];

  /// Gives [m] the [role] preset, keeping its copy grant and assignment (in a shared-with-credit session everyone
  /// holds the copy grant from admission, so a role change keeps it too).
  Future<bool> setRole(SessionMember m, Role role) {
    final cur = _current(m);
    return _apply(m, grantsFor(role, copy: holdsCopyGrant(cur), assigned: assignedOf(m.withGrants(cur))));
  }

  /// Gives [m] a copy to keep, or takes the grant back (a copy already kept can't be recalled); every other grant
  /// stays as it is, a custom set included.
  Future<bool> setCopy(SessionMember m, bool copy) => _apply(m, [
        for (final g in _current(m)) if (!(g.capability == Capability.renderExport && g.scope == rootId)) g,
        if (copy) const Grant(Capability.renderExport, rootId),
      ]);

  /// Assigns [m] the tracks [scopes] (it may edit inside them whatever its role); every grant on the project stays.
  Future<bool> assign(SessionMember m, Iterable<String> scopes) => _apply(m, [
        for (final g in _current(m))
          if (g.scope == rootId || (g.capability != Capability.editContent && g.capability != Capability.editCode)) g,
        for (final s in scopes) ...[Grant(Capability.editContent, s), Grant(Capability.editCode, s)],
      ]);

  /// Removes [m]: no grants left, disconnected and refused from then on; its session-only copy goes with it.
  Future<bool> remove(SessionMember m) => _apply(m, const []);

  /// Sends [grants] for [m] and shows them at once; they stay shown until the host's list agrees, and are dropped
  /// with [accessError] when the change can't be sent or isn't confirmed within [confirmWithin].
  Future<bool> _apply(SessionMember m, List<Grant> grants) async {
    accessError = null;
    _pending.remove(m.id)?.timer.cancel();
    late final ({List<Grant> grants, Timer timer}) entry;
    entry = (
      grants: grants,
      timer: Timer(confirmWithin, () {
        if (!identical(_pending[m.id], entry)) return;
        _pending.remove(m.id);
        accessError = 'The host didn\'t confirm the change for ${m.label}: try again.';
        notifyListeners();
      }),
    );
    _pending[m.id] = entry;
    notifyListeners();
    final ok = await link.setAccess(m.id, grants);
    if (!ok && identical(_pending[m.id], entry)) {
      entry.timer.cancel();
      _pending.remove(m.id);
      accessError = 'Couldn\'t change ${m.label}\'s access: the session isn\'t connected.';
      notifyListeners();
    }
    _reconcile();
    return ok;
  }

  /// Drops each waiting change the host's list now shows.
  void _reconcile() {
    if (_pending.isEmpty) return;
    final now = {for (final m in link.members) m.id: m.grants};
    for (final id in _pending.keys.toList()) {
      final want = _pending[id]!.grants;
      final has = now[id];
      final done = now.containsKey(id) ? has != null && _sameGrants(has, want) : want.isEmpty;
      if (done) _pending.remove(id)!.timer.cancel();
    }
  }

  static bool _sameGrants(List<Grant> a, List<Grant> b) {
    String k(Grant g) => '${g.capability.name}@${g.scope}';
    final x = {for (final g in a) k(g)}, y = {for (final g in b) k(g)};
    return x.length == y.length && x.containsAll(y);
  }

  void _clearPending() {
    for (final p in _pending.values) {
      p.timer.cancel();
    }
    _pending.clear();
  }

  // Tracks.

  ProjectDoc? _nodesOf;
  Map<String, String> _nodes = const {};

  /// The session's node id of track [trackId] in [doc] ([ProjectTree.trackNodes]), worked out once per project
  /// state; outside a session the track's own id.
  String trackNode(ProjectDoc doc, String trackId) {
    if (!inSession) return trackId;
    if (!identical(doc, _nodesOf)) {
      _nodesOf = doc;
      try {
        _nodes = ProjectTree.trackNodes(doc);
      } on Object {
        _nodes = const {};
      }
    }
    return _nodes[trackId] ?? trackId;
  }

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
    _disposed = true;
    _sub.cancel();
    _clearPending();
    final d = onDispose;
    if (d != null) unawaited(d());
    super.dispose();
  }
}
