// A session member's assets (hidden groundwork for live collaboration: nothing in the app joins a session yet):
// where each content id the session's project needs is on this device, on-demand fetch of the missing ones into the
// session's own cache, and each one's state ("downloading" until its bytes are checked against the id).
import 'package:caw_collab/caw_collab.dart';

import '../asset_ids.dart';
import '../project.dart';
import '../project_dependencies.dart';

/// Where one content id stands on this device.
enum CollabAssetState {
  /// A file of this device holds it (the member's own copy, found by its content).
  local,

  /// The session's cache holds it, checked.
  cached,

  /// Not here and not asked for yet.
  missing,

  /// Being fetched (or queued for it): the clip plays silence until it is here.
  downloading,

  /// The host doesn't have it yet: it is fetched once someone uploads it.
  waiting,

  /// The fetch was refused or the bytes didn't match the id ([CollabAssetStatus.reason]).
  failed,
}

/// One content id's state, with how far a fetch got.
class CollabAssetStatus {
  const CollabAssetStatus(this.state, {this.path, this.received = 0, this.size = 0, this.reason});
  final CollabAssetState state;

  /// Where to read it, once [state] is local or cached.
  final String? path;
  final int received;
  final int size;
  final String? reason;

  bool get usable => path != null;
  double get progress => size == 0 ? (usable ? 1 : 0) : received / size;
}

/// A member's assets in one session. The session's blob ops ([declared], by content id) say which ids exist and
/// their sizes; [need] fetches one on demand. Fetched files live only in the session's [cache], never in the
/// project library, and [leave] deletes them (owner, 2026-12-03: only the host and members granted a copy keep the
/// song). [keepCopy] records whether this member was granted a copy; moving a cached file into the library is a
/// later step that must check it, and the cache is purged on leave either way.
class CollabAssets {
  CollabAssets({required this.cache, required this.fetcher, required this.declared, this.paths, this.keepCopy = false}) {
    fetcher.onChange = (f) => onChange?.call(f.hash, statusOf(f.hash));
  }

  final SessionBlobCache cache;
  final BlobFetcher fetcher;

  /// The session's declared blobs by content id (the member's confirmed tree's `blobs`).
  final Map<String, BlobOp> Function() declared;

  /// This device's own files by content: a file the member already has is used, not fetched.
  final AssetPathCache? paths;
  final bool keepCopy;

  /// Called when an id's state moves.
  void Function(String id, CollabAssetStatus status)? onChange;

  /// Where [id] stands now.
  CollabAssetStatus statusOf(String id) {
    final size = declared()[id]?.size ?? 0;
    final own = isBlobHash(id) ? paths?.knownPath(id, allow: isSafeLocalPath) : null;
    if (own != null) return CollabAssetStatus(CollabAssetState.local, path: own, received: size, size: size);
    final cached = isBlobHash(id) ? cache.pathOf(id) : null;
    if (cached != null) return CollabAssetStatus(CollabAssetState.cached, path: cached, received: size, size: size);
    final f = fetcher.fetches[id];
    if (f == null) return CollabAssetStatus(CollabAssetState.missing, size: size);
    return switch (f.state) {
      BlobFetchState.queued || BlobFetchState.downloading => CollabAssetStatus(CollabAssetState.downloading, received: f.received, size: f.size),
      BlobFetchState.waiting => CollabAssetStatus(CollabAssetState.waiting, received: f.received, size: f.size),
      BlobFetchState.failed => CollabAssetStatus(CollabAssetState.failed, size: f.size, reason: f.reason),
      // Done but gone from the cache (purged): missing again.
      BlobFetchState.done => CollabAssetStatus(CollabAssetState.missing, size: size),
    };
  }

  /// The id is needed now (a clip is about to play it): fetched unless it is here or under way. An id no blob op
  /// of the session declares is never fetched.
  CollabAssetStatus need(String id) {
    final s = statusOf(id);
    if (s.usable || s.state == CollabAssetState.downloading || s.state == CollabAssetState.waiting) return s;
    final op = declared()[id];
    if (op == null || !isBlobHash(id)) return CollabAssetStatus(CollabAssetState.failed, reason: BlobReason.undeclared);
    fetcher.request(id, op.size);
    return statusOf(id);
  }

  /// Every content id [project] references, with its state.
  Map<String, CollabAssetStatus> statusesFor(ProjectDoc project) => {
        for (final id in [for (final r in projectAssetRefs(project)) ?r.assetId]) id: statusOf(id),
      };

  /// The ids [project] references that can't be played yet (missing, downloading, waiting or failed).
  Set<String> unavailableIn(ProjectDoc project) => {
        for (final e in statusesFor(project).entries)
          if (!e.value.usable) e.key,
      };

  /// The member left the session: fetches stop and the session's cache is deleted.
  void leave() {
    fetcher.cancelAll();
    cache.purge();
  }
}
