// The host's storage interfaces (a write-ahead log, a snapshot store, a content-addressed blob store, and the
// bundle a session keeps them in), their length-and-CRC32 framing, and in-memory implementations.
import 'dart:typed_data';

import 'package:caw_services/sha256.dart';

import 'crc32.dart';

/// The most bytes one log record may hold: one op at the collab limits' cap (8 MiB) plus room for its header.
///
/// Assumption: the host writes one record per op, so a record is at most one op plus 1 MiB.
const int maxRecordBytes = 9 * 1024 * 1024;

/// The most bytes a snapshot may hold: the tree's byte cap ([HostSettings.maxTreeBytes]) plus the session's
/// bounded metadata (members, grants, tokens, dedupe memory, invites); a host refuses settings whose worst case
/// passes it.
const int maxSnapshotBytes = 256 * 1024 * 1024;

/// One frame: the payload's length (u32, little-endian), its CRC-32 (u32, little-endian), then the payload.
Uint8List frameRecord(List<int> payload, {int maxBytes = maxRecordBytes}) {
  if (payload.length > maxBytes) throw ArgumentError('a record over $maxBytes bytes');
  final out = Uint8List(8 + payload.length);
  final v = ByteData.sublistView(out);
  v.setUint32(0, payload.length, Endian.little);
  v.setUint32(4, crc32(payload), Endian.little);
  out.setRange(8, out.length, payload);
  return out;
}

/// The whole frames at the start of [bytes], and how many bytes they take. Reading stops at the first frame that
/// is short, over [maxBytes] or fails its CRC: that frame and everything after it are a torn tail.
(List<Uint8List>, int) readFrames(Uint8List bytes, {int maxBytes = maxRecordBytes}) {
  final out = <Uint8List>[];
  final v = ByteData.sublistView(bytes);
  var at = 0;
  while (at + 8 <= bytes.length) {
    final n = v.getUint32(at, Endian.little);
    if (n > maxBytes || at + 8 + n > bytes.length) break;
    final crc = v.getUint32(at + 4, Endian.little);
    if (crc32(bytes, at + 8, at + 8 + n) != crc) break;
    out.add(Uint8List.sublistView(bytes, at + 8, at + 8 + n));
    at += 8 + n;
  }
  return (out, at);
}

/// An append-only log of framed records.
abstract interface class WriteAheadLog {
  /// Appends one record; it is durable only after [sync].
  void append(Uint8List record);

  /// Makes every appended record durable (fsync). The host calls this before it acks.
  void sync();

  /// The durable records in order. A torn or corrupt tail is cut off the log for good.
  List<Uint8List> recover();

  /// Drops every record, durably (a snapshot now covers them).
  void reset();

  void close();
}

/// The latest snapshot, replaced atomically and durably.
abstract interface class SnapshotStore {
  /// The stored snapshot, or null when there is none or it fails its check.
  Uint8List? read();

  /// Replaces the snapshot; durable when it returns, and never half-written.
  void write(Uint8List snapshot);
}

/// Why a blob was refused: a stable [reason] code.
class BlobRefused implements Exception {
  const BlobRefused(this.reason, this.message);
  final String reason;
  final String message;

  static const hashMismatch = 'hash_mismatch';
  static const tooLarge = 'too_large';
  static const quota = 'quota';
  static const restart = 'restart';

  @override
  String toString() => 'BlobRefused($reason): $message';
}

/// Files by content: each blob is stored under its SHA-256, checked on the way in, within a per-blob size limit
/// and a total quota.
abstract class BlobStore {
  BlobStore({required this.maxBlobBytes, required this.quotaBytes});
  final int maxBlobBytes;
  final int quotaBytes;

  bool has(String hash);
  Uint8List? get(String hash);
  Iterable<String> get hashes;
  int get totalBytes;
  void delete(String hash);

  /// Stores [bytes] under its own hash after checking it is [hash] and within the limits. Storing a blob again
  /// changes nothing.
  void put(String hash, Uint8List bytes) {
    if (bytes.length > maxBlobBytes) throw BlobRefused(BlobRefused.tooLarge, 'over $maxBlobBytes bytes');
    final actual = sha256Hex(bytes);
    if (actual != hash) throw const BlobRefused(BlobRefused.hashMismatch, 'the bytes do not have the declared hash');
    if (has(hash)) return;
    if (totalBytes + bytes.length > quotaBytes) throw BlobRefused(BlobRefused.quota, 'over the session quota of $quotaBytes bytes');
    writeBlob(hash, bytes);
  }

  /// Writes a checked blob (the implementation's part).
  void writeBlob(String hash, Uint8List bytes);

  /// [length] bytes of [hash] from [offset] (fewer at its end), or null when it isn't stored.
  Uint8List? read(String hash, int offset, int length);

  /// The hashes with an unfinished upload, and how many bytes those hold in all (counted against the quota).
  Iterable<String> get partials;
  int get partialBytes;

  /// How many bytes of [hash]'s unfinished upload are stored (0 when none).
  int partialLength(String hash);

  // The running SHA-256 of each unfinished upload and how many bytes it has taken, so a commit never reads the
  // whole file again (1 GiB would stall the host's isolate).
  final _running = <String, (Sha256, int)>{};

  /// Appends [bytes] to [hash]'s unfinished upload at [offset], which must be where it ends, and adds them to its
  /// running hash.
  void appendPartial(String hash, int offset, Uint8List bytes) {
    if (offset != partialLength(hash)) throw StateError('the offset is not where the upload ends');
    var r = _running[hash];
    if (offset == 0) r = (Sha256(), 0);
    writePartial(hash, bytes);
    if (r != null && r.$2 == offset) {
      r.$1.add(bytes);
      _running[hash] = (r.$1, offset + bytes.length);
    } else {
      _running.remove(hash);
    }
  }

  /// Moves [hash]'s finished upload into the store once its running SHA-256 is [hash] (atomically, never half
  /// there). A mismatch deletes it and throws [BlobRefused.hashMismatch]; an upload whose running hash was lost
  /// (one from before this store was opened) is deleted and refused with [BlobRefused.restart], to be sent again.
  void commitPartial(String hash) {
    final r = _running.remove(hash);
    if (r == null || r.$2 != partialLength(hash)) {
      deletePartial(hash);
      throw const BlobRefused(BlobRefused.restart, 'the upload\'s check was lost: send it again from the start');
    }
    if (r.$1.hex() != hash) {
      deletePartial(hash);
      throw const BlobRefused(BlobRefused.hashMismatch, 'the bytes do not have the declared hash');
    }
    movePartial(hash);
  }

  /// Drops [hash]'s unfinished upload.
  void deletePartial(String hash) {
    _running.remove(hash);
    removePartial(hash);
  }

  /// Appends to the unfinished file (the implementation's part).
  void writePartial(String hash, Uint8List bytes);

  /// Moves the checked unfinished file into place (the implementation's part).
  void movePartial(String hash);

  /// Deletes the unfinished file (the implementation's part).
  void removePartial(String hash);
}

/// Everything one session's host keeps: a cache of the session, never the owner's project (hosting is not
/// owning, owner 2026-11-27).
abstract interface class HostStorage {
  WriteAheadLog get wal;
  SnapshotStore get snapshots;
  BlobStore get blobs;

  /// Whether anything is stored yet.
  bool get isEmpty;

  /// Deletes everything this session stored.
  void purge();
}

/// A log in memory that models a disk: appended bytes are lost on [crash] unless [sync] ran, except for an
/// optional torn prefix.
class MemoryWal implements WriteAheadLog {
  final _durable = BytesBuilder(copy: false);
  final _pending = BytesBuilder(copy: false);
  int syncs = 0;

  @override
  void append(Uint8List record) => _pending.add(frameRecord(record));

  @override
  void sync() {
    _durable.add(_pending.takeBytes());
    syncs++;
  }

  /// What a power cut leaves: the durable bytes plus the first [tornBytes] of those not yet synced.
  void crash({int tornBytes = 0}) {
    final p = _pending.takeBytes();
    if (tornBytes > 0) _durable.add(Uint8List.sublistView(p, 0, tornBytes.clamp(0, p.length)));
  }

  /// The durable bytes, for tests that damage them.
  Uint8List get bytes => _durable.toBytes();
  set bytes(Uint8List b) {
    _durable.clear();
    _durable.add(b);
  }

  int get pendingBytes => _pending.length;

  @override
  List<Uint8List> recover() {
    _pending.clear();
    final all = _durable.toBytes();
    final (records, valid) = readFrames(all);
    if (valid != all.length) bytes = Uint8List.fromList(Uint8List.sublistView(all, 0, valid));
    return [for (final r in records) Uint8List.fromList(r)];
  }

  @override
  void reset() {
    _durable.clear();
    _pending.clear();
  }

  @override
  void close() {}
}

/// A snapshot store in memory; a write replaces the snapshot whole.
class MemorySnapshotStore implements SnapshotStore {
  /// The stored bytes, framed (tests damage them).
  Uint8List? framed;
  int writes = 0;

  @override
  Uint8List? read() {
    final f = framed;
    if (f == null) return null;
    final (records, valid) = readFrames(f, maxBytes: maxSnapshotBytes);
    return records.length == 1 && valid == f.length ? Uint8List.fromList(records.single) : null;
  }

  @override
  void write(Uint8List snapshot) {
    framed = frameRecord(snapshot, maxBytes: maxSnapshotBytes);
    writes++;
  }
}

/// A blob store in memory.
class MemoryBlobStore extends BlobStore {
  MemoryBlobStore({super.maxBlobBytes = 1 << 30, super.quotaBytes = 4 << 30});
  final _blobs = <String, Uint8List>{};
  final _parts = <String, BytesBuilder>{};

  @override
  bool has(String hash) => _blobs.containsKey(hash);
  @override
  Uint8List? get(String hash) => _blobs[hash];
  @override
  Iterable<String> get hashes => _blobs.keys;
  @override
  int get totalBytes => _blobs.values.fold(0, (a, b) => a + b.length);
  @override
  void delete(String hash) => _blobs.remove(hash);
  @override
  void writeBlob(String hash, Uint8List bytes) => _blobs[hash] = Uint8List.fromList(bytes);

  @override
  Uint8List? read(String hash, int offset, int length) {
    final b = _blobs[hash];
    if (b == null || offset < 0 || length < 0 || offset > b.length) return null;
    return Uint8List.fromList(Uint8List.sublistView(b, offset, offset + length > b.length ? b.length : offset + length));
  }

  @override
  Iterable<String> get partials => _parts.keys;
  @override
  int get partialBytes => _parts.values.fold(0, (a, b) => a + b.length);
  @override
  int partialLength(String hash) => _parts[hash]?.length ?? 0;

  @override
  void writePartial(String hash, Uint8List bytes) => (_parts[hash] ??= BytesBuilder()).add(bytes);

  @override
  void movePartial(String hash) => _blobs[hash] = _parts.remove(hash)!.takeBytes();

  @override
  void removePartial(String hash) => _parts.remove(hash);
}

/// A session's storage in memory: it survives a [HostCore] being thrown away, as a disk would.
class MemoryHostStorage implements HostStorage {
  MemoryHostStorage({int maxBlobBytes = 1 << 30, int quotaBytes = 4 << 30})
      : blobs = MemoryBlobStore(maxBlobBytes: maxBlobBytes, quotaBytes: quotaBytes);

  @override
  final MemoryWal wal = MemoryWal();
  @override
  final MemorySnapshotStore snapshots = MemorySnapshotStore();
  @override
  final MemoryBlobStore blobs;

  bool purged = false;

  @override
  bool get isEmpty => snapshots.framed == null && wal.bytes.isEmpty && blobs.hashes.isEmpty;

  /// A power cut: unsynced log bytes are lost, apart from [tornBytes] of them.
  void crash({int tornBytes = 0}) => wal.crash(tornBytes: tornBytes);

  @override
  void purge() {
    wal.reset();
    snapshots.framed = null;
    for (final h in blobs.hashes.toList()) {
      blobs.delete(h);
    }
    for (final h in blobs.partials.toList()) {
      blobs.deletePartial(h);
    }
    purged = true;
  }
}
