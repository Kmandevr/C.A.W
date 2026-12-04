// Blob transfer in a session: chunked, resumable upload to the host and fetch from it, each chunk bounded and each
// offset checked, the whole checked against its SHA-256 content id before anything uses it. The host side is
// BlobHost; the member side is BlobUploader, BlobFetcher and SessionBlobCache (a cache tied to one session).
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:caw_services/sha256.dart';

import 'host/host_core.dart' show HostReject;
import 'host/messages.dart';
import 'host/session.dart';
import 'host/storage.dart';
import 'limits.dart';
import 'ops.dart';

/// The largest chunk of a blob one message carries (the design's 1 MiB).
const int blobChunkBytes = 1 << 20;

/// The most base64 characters a chunk may take.
const int maxChunkChars = (blobChunkBytes + 2) ~/ 3 * 4;

final _hash = RegExp(r'^[0-9a-f]{64}$');

/// Whether [hash] is a content id: a SHA-256 in lowercase hex (and so never a path).
bool isBlobHash(String hash) => _hash.hasMatch(hash);

/// A chunk's bytes as message text.
String encodeChunk(List<int> bytes) => base64Encode(bytes);

/// A chunk's bytes from untrusted text: at most [blobChunkBytes].
Uint8List decodeChunk(String text) {
  if (text.length > maxChunkChars) throw const CollabDecodeError('a chunk is too long');
  final Uint8List out;
  try {
    out = base64Decode(text);
  } on FormatException {
    throw const CollabDecodeError('a chunk is not base64');
  }
  if (out.length > blobChunkBytes) throw const CollabDecodeError('a chunk is too long');
  return out;
}

/// Why a blob request was refused (a [BlobError]'s reason).
abstract final class BlobReason {
  static const permission = HostReject.permission;
  static const undeclared = 'undeclared';
  static const notStored = 'not_stored';
  static const invalid = 'invalid';
  static const busy = 'busy';
  static const quota = BlobRefused.quota;
  static const tooLarge = BlobRefused.tooLarge;
  static const hashMismatch = BlobRefused.hashMismatch;
  static const storage = 'storage';
  static const restart = BlobRefused.restart;
}

/// The host's blob-transfer bounds.
///
/// Assumption: the design gives 1 MiB chunks and a per-session quota; the rates, the number of unfinished
/// uploads and each member's share of their bytes, when an idle one may be dropped, and the send backlog are this
/// package's own choices.
class BlobTransferSettings {
  const BlobTransferSettings({
    this.bytesPerSecond = 16 << 20,
    this.burstBytes = 32 << 20,
    this.maxPartials = 16,
    this.maxPartialBytesPerMember = 3 << 29,
    this.partialIdleMs = 2 * 60 * 1000,
    this.maxBacklogBytes = 4 << 20,
    this.rateMemoryMs = 2 * 60 * 1000,
  });

  /// Each member's blob bytes per second, both ways together, and the most at once (a token bucket).
  final int bytesPerSecond;
  final int burstBytes;

  /// The most unfinished uploads the session holds at once, and the most bytes one member's may hold in all.
  final int maxPartials;
  final int maxPartialBytesPerMember;

  /// An unfinished upload is only its starter's to continue. Once it has been idle this long it may be dropped to
  /// make room (for another upload, or under the quota), and then anyone may start that file again.
  final int partialIdleMs;

  /// A fetch is answered `busy` while more than this waits to go out to the member (when the transport knows).
  final int maxBacklogBytes;

  /// How long a member's rate is remembered after it leaves, so reconnecting doesn't refill it.
  final int rateMemoryMs;
}

/// A transport that can tell how many bytes wait to go out on a connection, so the host serves a fetch only to a
/// member that is reading.
abstract interface class HostBacklog {
  int queuedBytes(String connection);
}

class _Bucket {
  _Bucket(this.tokens, this.at);
  double tokens;
  int at;
}

/// The host's blob transfer: it checks each upload chunk (permission, a declared blob, the uploader's own
/// unfinished file, the offset, the size, the session's quota, the member's share and rate), appends it to the
/// blob's unfinished file while hashing it, and moves the whole into the store only when its SHA-256 is the content
/// id; it serves a fetch only of a declared, stored blob, a chunk at a time, to a member who may see the project.
/// It sends nothing itself.
///
/// Who started an unfinished upload is kept in memory only, so a host that starts ([start]) drops every unfinished
/// upload it finds: nobody could prove it is theirs.
class BlobHost {
  BlobHost([this.settings = const BlobTransferSettings()]);
  final BlobTransferSettings settings;
  final _owners = <String, (String, int)>{};
  final _buckets = <String, _Bucket>{};

  /// Drops the unfinished uploads [store] holds from before this host (call once, as the host starts).
  void start(BlobStore store) {
    for (final p in store.partials.toList()) {
      store.deletePartial(p);
    }
    _owners.clear();
  }

  bool _take(String member, int bytes, int now) {
    final b = _buckets[member] ??= _Bucket(settings.burstBytes.toDouble(), now);
    b.tokens = min(settings.burstBytes.toDouble(), b.tokens + (now - b.at) * settings.bytesPerSecond / 1000);
    b.at = now;
    if (b.tokens < bytes) return false;
    b.tokens -= bytes;
    return true;
  }

  bool _idle(String hash, int now) {
    final o = _owners[hash];
    return o == null || now - o.$2 >= settings.partialIdleMs;
  }

  void _drop(BlobStore store, String hash) {
    store.deletePartial(hash);
    _owners.remove(hash);
  }

  // Drops idle unfinished uploads other than [keep], oldest first, until [fits] holds; whether it does.
  bool _makeRoom(BlobStore store, String keep, int now, bool Function() fits) {
    if (fits()) return true;
    final idle = [for (final p in store.partials) if (p != keep && _idle(p, now)) p]
      ..sort((a, b) => (_owners[a]?.$2 ?? 0).compareTo(_owners[b]?.$2 ?? 0));
    for (final p in idle) {
      _drop(store, p);
      if (fits()) return true;
    }
    return false;
  }

  int _bytesOf(String member, BlobStore store) =>
      _owners.entries.where((e) => e.value.$1 == member).fold(0, (a, e) => a + store.partialLength(e.key));

  BlobError _error(int epoch, String hash, String reason, String message) => BlobError(epoch: epoch, hash: hash, reason: reason, message: message);

  /// Where an upload of [m.hash] stands: what the store has (complete or how far).
  HostMessage query(int epoch, BlobQuery m, {required BlobStore store, required BlobOp? declared, required bool mayView}) {
    if (!mayView) return _error(epoch, m.hash, BlobReason.permission, 'You can\'t see this session.');
    if (declared == null) return _error(epoch, m.hash, BlobReason.undeclared, 'No blob op declares this file.');
    if (store.has(m.hash)) return BlobStatus(epoch: epoch, hash: m.hash, offset: declared.size, size: declared.size, complete: true);
    return BlobStatus(epoch: epoch, hash: m.hash, offset: store.partialLength(m.hash), size: declared.size, complete: false);
  }

  /// An upload chunk from [member]. Returns the answer for it and, when the blob just completed, the notice for
  /// everyone else (members waiting for it fetch it then).
  (HostMessage, HostMessage?) put(int epoch, String member, BlobPut m, int now,
      {required BlobStore store, required BlobOp? declared, required bool mayUpload, required int maxBlobBytes}) {
    final hash = m.hash;
    if (!mayUpload) return (_error(epoch, hash, BlobReason.permission, 'You may not add files to this session.'), null);
    if (declared == null) return (_error(epoch, hash, BlobReason.undeclared, 'No blob op declares this file.'), null);
    final size = declared.size;
    if (size > maxBlobBytes || size > store.maxBlobBytes) return (_error(epoch, hash, BlobReason.tooLarge, 'Over $maxBlobBytes bytes.'), null);
    if (store.has(hash)) return (BlobStatus(epoch: epoch, hash: hash, offset: size, size: size, complete: true), null);
    final owner = _owners[hash];
    if (store.partials.contains(hash) && owner?.$1 != member) {
      // Only its starter continues an unfinished upload; once idle it is dropped and anyone may start over.
      if (!_idle(hash, now)) return (_error(epoch, hash, BlobReason.busy, 'Someone else is uploading this file.'), null);
      _drop(store, hash);
    }
    final have = store.partialLength(hash);
    if (have == 0 && !store.partials.contains(hash) &&
        !_makeRoom(store, hash, now, () => store.partials.length < settings.maxPartials)) {
      return (_error(epoch, hash, BlobReason.busy, 'Too many uploads at once: try again shortly.'), null);
    }
    // A resumed upload starts where the host is: any other offset gets the host's, and the member goes on from it.
    if (m.offset != have) return (BlobStatus(epoch: epoch, hash: hash, offset: have, size: size, complete: false), null);
    final n = m.data.length;
    if ((n == 0 && size != 0) || have + n > size) return (_error(epoch, hash, BlobReason.invalid, 'The chunk does not fit the declared size.'), null);
    if (_bytesOf(member, store) + n > settings.maxPartialBytesPerMember) {
      return (_error(epoch, hash, BlobReason.quota, 'Your unfinished uploads hold over ${settings.maxPartialBytesPerMember} bytes.'), null);
    }
    if (!_makeRoom(store, hash, now, () => store.totalBytes + store.partialBytes + n <= store.quotaBytes)) {
      return (_error(epoch, hash, BlobReason.quota, 'Over the session\'s quota of ${store.quotaBytes} bytes.'), null);
    }
    if (!_take(member, n, now)) return (_error(epoch, hash, BlobReason.busy, 'Too fast: try again shortly.'), null);
    try {
      store.appendPartial(hash, have, m.data);
      _owners[hash] = (member, now);
      if (have + n < size) return (BlobStatus(epoch: epoch, hash: hash, offset: have + n, size: size, complete: false), null);
      _owners.remove(hash);
      store.commitPartial(hash);
    } on BlobRefused catch (e) {
      _owners.remove(hash);
      return (_error(epoch, hash, e.reason, e.message), null);
    } on FileSystemException {
      return (_error(epoch, hash, BlobReason.storage, 'The host could not store the chunk.'), null);
    }
    final done = BlobStatus(epoch: epoch, hash: hash, offset: size, size: size, complete: true);
    return (done, done);
  }

  /// A fetch of one chunk of [m.hash] from [m.offset].
  HostMessage get(int epoch, String member, BlobGet m, int now,
      {required BlobStore store, required BlobOp? declared, required bool mayView, int? backlog}) {
    final hash = m.hash;
    if (!mayView) return _error(epoch, hash, BlobReason.permission, 'You can\'t see this session.');
    // Only blobs the session's document declares are served, whatever else the store holds.
    if (declared == null) return _error(epoch, hash, BlobReason.undeclared, 'No blob op declares this file.');
    if (!store.has(hash)) return _error(epoch, hash, BlobReason.notStored, 'Nobody has uploaded this file yet.');
    final size = declared.size;
    if (m.offset > size) return _error(epoch, hash, BlobReason.invalid, 'The offset is past the end.');
    if (backlog != null && backlog > settings.maxBacklogBytes) return _error(epoch, hash, BlobReason.busy, 'Read what was sent first.');
    final n = min(blobChunkBytes, size - m.offset);
    if (!_take(member, n, now)) return _error(epoch, hash, BlobReason.busy, 'Too fast: try again shortly.');
    final Uint8List? data;
    try {
      data = store.read(hash, m.offset, n);
    } on FileSystemException {
      return _error(epoch, hash, BlobReason.storage, 'The host could not read the file.');
    }
    if (data == null || data.length != n) return _error(epoch, hash, BlobReason.storage, 'The host could not read the file.');
    return BlobData(epoch: epoch, hash: hash, offset: m.offset, size: size, data: data);
  }

  /// [member] was removed from the session: its unfinished uploads go now.
  void removed(String member, BlobStore store) {
    for (final h in [for (final e in _owners.entries) if (e.value.$1 == member) e.key]) {
      _drop(store, h);
    }
  }

  /// Housekeeping: forgets rates unused for [BlobTransferSettings.rateMemoryMs] (a member who left and came back
  /// within it keeps its rate).
  void sweep(int now) => _buckets.removeWhere((_, b) => now - b.at >= settings.rateMemoryMs);

  /// Who started [hash]'s unfinished upload, if anyone is known to have.
  String? uploaderOf(String hash) => _owners[hash]?.$1;

  void clear() {
    _owners.clear();
    _buckets.clear();
  }
}

// -----------------------------------------------------------------------------------------------------------------
// The member's side

/// Sends a session message built for the client's current epoch; false when there is no joined connection.
typedef SideSend = bool Function(ClientMessage Function(int epoch) build);

/// The member's cache of one session's blobs: `<root>/<session id>/blobs/<sha256>`, written only through an
/// unfinished `.part` file that is checked against its content id and renamed into place. It belongs to the session,
/// never to the member's library: [purge] removes it when the member leaves (owner, 2026-12-03).
class SessionBlobCache {
  SessionBlobCache._(this.session, this.dir, this.maxBytes);

  /// The cache of [sessionId] under [root]; the id must be a session id, so it can't name another folder. This is
  /// the only way to make one, so [purge] only ever deletes one session's folder.
  factory SessionBlobCache.forSession(Directory root, String sessionId, {int maxBytes = 4 << 30}) {
    if (!isValidSessionId(sessionId)) throw ArgumentError.value(sessionId, 'sessionId', 'not a session id');
    final session = Directory('${root.path}${Platform.pathSeparator}$sessionId');
    return SessionBlobCache._(session, Directory('${session.path}${Platform.pathSeparator}blobs'), maxBytes);
  }

  /// Deletes the caches under [root] of every session but [keep] (the sessions this device is in now): run at the
  /// app's start, so a cache a crash or a forced stop left behind doesn't outlive its session. Only folders named as
  /// a session id and holding nothing but a `blobs` folder are touched. Returns the session ids removed.
  static List<String> sweep(Directory root, {Set<String> keep = const {}}) {
    final out = <String>[];
    if (!root.existsSync()) return out;
    for (final e in root.listSync(followLinks: false)) {
      final name = e.uri.pathSegments.where((p) => p.isNotEmpty).last;
      if (e is! Directory || !isValidSessionId(name) || keep.contains(name)) continue;
      final inside = e.listSync(followLinks: false);
      if (inside.any((x) => x is! Directory || x.uri.pathSegments.where((p) => p.isNotEmpty).last != 'blobs')) continue;
      e.deleteSync(recursive: true);
      out.add(name);
    }
    return out;
  }

  /// The session's folder (`<root>/<session id>`), and its blobs inside it.
  final Directory session;
  final Directory dir;

  /// The most bytes the cache may hold, unfinished files included.
  final int maxBytes;

  File _file(String hash, [String suffix = '']) {
    if (!isBlobHash(hash)) throw ArgumentError.value(hash, 'hash', 'not a SHA-256 in lowercase hex');
    return File('${dir.path}${Platform.pathSeparator}$hash$suffix');
  }

  /// The checked file holding [hash], or null.
  String? pathOf(String hash) {
    final f = _file(hash);
    return f.existsSync() ? f.path : null;
  }

  /// How many bytes of [hash] have arrived so far.
  int partLength(String hash) {
    final f = _file(hash, '.part');
    return f.existsSync() ? f.lengthSync() : 0;
  }

  int get totalBytes {
    if (!dir.existsSync()) return 0;
    var n = 0;
    for (final e in dir.listSync()) {
      if (e is File) n += e.lengthSync();
    }
    return n;
  }

  /// Appends [bytes] at [offset], which must be where the unfinished file ends; refused past [maxBytes].
  void append(String hash, int offset, List<int> bytes) {
    if (offset != partLength(hash)) throw StateError('the offset is not where the file ends');
    if (totalBytes + bytes.length > maxBytes) throw BlobRefused(BlobRefused.quota, 'over the session cache\'s $maxBytes bytes');
    dir.createSync(recursive: true);
    final raf = _file(hash, '.part').openSync(mode: FileMode.append);
    try {
      raf.writeFromSync(bytes);
      raf.flushSync();
    } finally {
      raf.closeSync();
    }
  }

  /// Checks the unfinished file against [hash] and moves it into place (atomically); a mismatch deletes it.
  bool commit(String hash) {
    final part = _file(hash, '.part');
    if (!part.existsSync()) return false;
    if (sha256OfFileSync(part.path) != hash) {
      part.deleteSync();
      return false;
    }
    part.renameSync(_file(hash).path);
    return true;
  }

  void discard(String hash) {
    final f = _file(hash, '.part');
    if (f.existsSync()) f.deleteSync();
  }

  /// Deletes the whole cache (the member left the session).
  void purge() {
    if (session.existsSync()) session.deleteSync(recursive: true);
  }
}

/// Where one fetch stands.
enum BlobFetchState {
  /// Waiting for a free slot.
  queued,

  /// Chunks are arriving.
  downloading,

  /// The host doesn't have the file yet: it is fetched when someone uploads it.
  waiting,

  /// Checked and in the cache.
  done,

  /// Refused, or the bytes didn't match the content id.
  failed,
}

class BlobFetch {
  BlobFetch(this.hash, this.size);
  final String hash;
  final int size;
  BlobFetchState state = BlobFetchState.queued;
  int received = 0;
  String? reason;
  int _askedAt = 0;
  int _retryAt = 0;
}

/// The member's fetches into a [SessionBlobCache]: at most [maxActive] at once, one chunk asked for at a time each,
/// at most one message per [minIntervalMs]; every chunk from the host is checked (a fetch it asked for, the expected
/// offset, the declared size, the chunk cap) and the file is used only after its SHA-256 matches. A dropped
/// connection resumes from what the cache holds ([connected]).
class BlobFetcher {
  BlobFetcher({
    required this.cache,
    required this.send,
    this.maxActive = 2,
    this.minIntervalMs = 125,
    this.timeoutMs = 10000,
    this.retryMs = 2000,
    this.maxBlobBytes = 1 << 30,
    int Function()? clock,
  }) : clock = clock ?? (() => DateTime.now().millisecondsSinceEpoch);

  final SessionBlobCache cache;
  final SideSend send;
  final int maxActive, minIntervalMs, timeoutMs, retryMs, maxBlobBytes;
  final int Function() clock;
  final _fetches = <String, BlobFetch>{};
  int _sentAt = -(1 << 30);

  /// Chunks dropped as malformed or unasked.
  int malformed = 0;

  void Function(BlobFetch fetch)? onChange;

  Map<String, BlobFetch> get fetches => Map.unmodifiable(_fetches);

  /// Fetches [hash] of [size] bytes (its size as the session's blob op declares it), unless the cache holds it.
  BlobFetch request(String hash, int size) {
    final had = _fetches[hash];
    if (had != null && had.state != BlobFetchState.failed) return had;
    final f = _fetches[hash] = BlobFetch(hash, size);
    if (!isBlobHash(hash) || size < 0 || size > maxBlobBytes) {
      _fail(f, BlobReason.invalid);
    } else if (cache.pathOf(hash) != null) {
      f
        ..state = BlobFetchState.done
        ..received = size;
      onChange?.call(f);
    } else {
      f.received = cache.partLength(hash);
      onChange?.call(f);
      _pump();
    }
    return f;
  }

  void _fail(BlobFetch f, String reason) {
    f
      ..state = BlobFetchState.failed
      ..reason = reason;
    if (isBlobHash(f.hash)) cache.discard(f.hash);
    onChange?.call(f);
    _pump();
  }

  bool _ask(BlobFetch f) {
    final now = clock();
    if (now - _sentAt < minIntervalMs) return false;
    f.received = cache.partLength(f.hash);
    if (!send((e) => BlobGet(epoch: e, hash: f.hash, offset: f.received))) return false;
    _sentAt = f._askedAt = now;
    return true;
  }

  void _pump() {
    var active = _fetches.values.where((f) => f.state == BlobFetchState.downloading).length;
    for (final f in _fetches.values) {
      if (active >= maxActive) break;
      if (f.state != BlobFetchState.queued || f._retryAt > clock()) continue;
      if (!_ask(f)) break;
      f.state = BlobFetchState.downloading;
      active++;
      onChange?.call(f);
    }
  }

  /// A blob message from the host (others are ignored).
  void receive(HostMessage m) {
    switch (m) {
      case BlobData():
        _data(m);
      case BlobError():
        final f = _fetches[m.hash];
        if (f == null || f.state != BlobFetchState.downloading) return;
        if (m.reason == BlobReason.notStored) {
          f.state = BlobFetchState.waiting;
          onChange?.call(f);
          _pump();
        } else if (m.reason == BlobReason.busy) {
          f
            ..state = BlobFetchState.queued
            .._retryAt = clock() + retryMs;
          onChange?.call(f);
        } else {
          _fail(f, m.reason);
        }
      case BlobStatus():
        // Someone finished uploading it: waiting fetches go again.
        final f = _fetches[m.hash];
        if (m.complete && f != null && f.state == BlobFetchState.waiting) {
          f.state = BlobFetchState.queued;
          _pump();
        }
      default:
    }
  }

  void _data(BlobData m) {
    final f = _fetches[m.hash];
    final at = f == null ? -1 : cache.partLength(f.hash);
    if (f == null || f.state != BlobFetchState.downloading || m.offset != at || m.size != f.size ||
        m.data.length > blobChunkBytes || at + m.data.length > f.size || (m.data.isEmpty && f.size != 0)) {
      malformed++;
      return;
    }
    try {
      cache.append(f.hash, at, m.data);
    } on BlobRefused catch (e) {
      return _fail(f, e.reason);
    } on FileSystemException {
      return _fail(f, BlobReason.storage);
    }
    f.received = at + m.data.length;
    if (f.received < f.size) {
      onChange?.call(f);
      if (!_ask(f)) f._askedAt = clock() - timeoutMs + minIntervalMs;
      return;
    }
    if (!cache.commit(f.hash)) return _fail(f, BlobReason.hashMismatch);
    f.state = BlobFetchState.done;
    onChange?.call(f);
    _pump();
  }

  /// A new connection: fetches that were under way go on from what the cache holds.
  void connected() {
    for (final f in _fetches.values) {
      if (f.state == BlobFetchState.downloading || f.state == BlobFetchState.waiting) f.state = BlobFetchState.queued;
    }
    _sentAt = -(1 << 30);
    _pump();
  }

  /// Asks again for a chunk that hasn't come within [timeoutMs], and starts queued fetches.
  void tick() {
    final now = clock();
    for (final f in _fetches.values) {
      if (f.state == BlobFetchState.downloading && now - f._askedAt >= timeoutMs) _ask(f);
    }
    _pump();
  }

  /// Stops every fetch and drops what is unfinished.
  void cancelAll() {
    for (final f in _fetches.values) {
      if (f.state != BlobFetchState.done) cache.discard(f.hash);
    }
    _fetches.clear();
  }
}

/// Where one upload stands.
enum BlobUploadState { queued, sending, done, failed }

class BlobUpload {
  BlobUpload(this.hash, this.size, this.read);
  final String hash;
  final int size;
  final Uint8List Function(int offset, int length) read;
  BlobUploadState state = BlobUploadState.queued;

  /// How many bytes the host has.
  int sent = 0;
  String? reason;
  int _askedAt = 0;
  int _retryAt = 0;

  /// The host said where it is, and the next chunk waits for the message interval ([BlobUploader.tick] sends it).
  bool _chunkDue = false;
}

/// The member's uploads: one chunk in flight per upload, at most one message per [minIntervalMs]. Each starts by
/// asking the host how far it has the file ([BlobQuery]), so a dropped connection resumes where the host is.
class BlobUploader {
  BlobUploader({required this.send, this.minIntervalMs = 125, this.timeoutMs = 10000, this.retryMs = 2000, int Function()? clock})
      : clock = clock ?? (() => DateTime.now().millisecondsSinceEpoch);
  final SideSend send;
  final int minIntervalMs, timeoutMs, retryMs;
  final int Function() clock;
  final _uploads = <String, BlobUpload>{};
  int _sentAt = -(1 << 30);

  void Function(BlobUpload upload)? onChange;

  Map<String, BlobUpload> get uploads => Map.unmodifiable(_uploads);

  /// Uploads the file at [path] as [hash] of [size] bytes (declared by a confirmed blob op).
  BlobUpload uploadFile(String hash, int size, String path) => upload(hash, size, (offset, length) {
        final raf = File(path).openSync();
        try {
          raf.setPositionSync(offset);
          return raf.readSync(length);
        } finally {
          raf.closeSync();
        }
      });

  /// Uploads [hash] of [size] bytes, read through [read].
  BlobUpload upload(String hash, int size, Uint8List Function(int offset, int length) read) {
    final had = _uploads[hash];
    if (had != null && had.state != BlobUploadState.failed) return had;
    final u = _uploads[hash] = BlobUpload(hash, size, read);
    _query(u);
    return u;
  }

  bool _query(BlobUpload u) {
    final now = clock();
    if (now - _sentAt < minIntervalMs) return false;
    if (!send((e) => BlobQuery(epoch: e, hash: u.hash))) return false;
    _sentAt = u._askedAt = now;
    u.state = BlobUploadState.sending;
    return true;
  }

  bool _chunk(BlobUpload u) {
    final now = clock();
    if (now - _sentAt < minIntervalMs) return false;
    final n = min(blobChunkBytes, u.size - u.sent);
    final Uint8List data;
    try {
      data = u.read(u.sent, n);
    } on FileSystemException {
      _fail(u, BlobReason.storage);
      return true;
    }
    if (data.length != n) {
      _fail(u, BlobReason.invalid);
      return true;
    }
    if (!send((e) => BlobPut(epoch: e, hash: u.hash, offset: u.sent, data: data))) return false;
    _sentAt = u._askedAt = now;
    u._chunkDue = false;
    return true;
  }

  void _fail(BlobUpload u, String reason) {
    u
      ..state = BlobUploadState.failed
      ..reason = reason;
    onChange?.call(u);
  }

  /// A blob message from the host (others are ignored).
  void receive(HostMessage m) {
    switch (m) {
      case BlobStatus():
        final u = _uploads[m.hash];
        if (u == null || u.state != BlobUploadState.sending) return;
        if (m.size != u.size || m.offset < 0 || m.offset > u.size) return _fail(u, BlobReason.invalid);
        if (m.complete) {
          u
            ..state = BlobUploadState.done
            ..sent = u.size;
          onChange?.call(u);
          return;
        }
        u.sent = m.offset;
        onChange?.call(u);
        // Too soon after the last message: the chunk goes at a later tick (asking again would only bring the same
        // answer back, and on a fast link it always comes inside the interval).
        if (!_chunk(u)) u._chunkDue = true;
      case BlobError():
        final u = _uploads[m.hash];
        if (u == null || u.state != BlobUploadState.sending) return;
        if (m.reason == BlobReason.busy || m.reason == BlobReason.restart) {
          // Busy: later. Restart: the host dropped what it had, and its answer to the next query says so (0).
          u
            ..state = BlobUploadState.queued
            .._retryAt = clock() + (m.reason == BlobReason.busy ? retryMs : 0);
        } else {
          _fail(u, m.reason);
        }
      default:
    }
  }

  /// A new connection: unfinished uploads ask the host how far it got.
  void connected() {
    _sentAt = -(1 << 30);
    for (final u in _uploads.values) {
      if (u.state == BlobUploadState.sending) u.state = BlobUploadState.queued;
      u._chunkDue = false;
    }
    tick();
  }

  /// Sends chunks that waited for the message interval, retries queued uploads and asks again where an answer
  /// hasn't come within [timeoutMs].
  void tick() {
    final now = clock();
    for (final u in _uploads.values) {
      if (u.state == BlobUploadState.sending && u._chunkDue) {
        if (!_chunk(u)) break;
        continue;
      }
      if ((u.state == BlobUploadState.queued && u._retryAt <= now) ||
          (u.state == BlobUploadState.sending && now - u._askedAt >= timeoutMs)) {
        if (!_query(u)) break;
      }
    }
  }
}
