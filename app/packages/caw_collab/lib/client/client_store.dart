// Where a member keeps its sync state across restarts: the pending queue (drafts, unconfirmed changes, the member
// token and the next op id) and the confirmed shadow, each replaced whole and framed with a CRC-32, in memory or
// in files.
import 'dart:io';
import 'dart:typed_data';

import '../host/file_storage.dart';
import '../host/storage.dart';

/// A member's two records. The queue is written on every local change, before the change is sent, so an op id
/// is never reused; the shadow (the last confirmed state) is written now and then, and the host fills in what a
/// stale one lacks.
abstract interface class ClientStore {
  /// The stored queue, or null when there is none or it fails its check.
  Uint8List? readQueue();

  /// Whether a queue is stored at all, readable or not (a damaged one reads as null but is not an empty store).
  bool get hasQueue;

  /// Replaces the queue; durable when it returns, and never half-written.
  void writeQueue(Uint8List bytes);

  /// The stored shadow, or null when there is none or it fails its check.
  Uint8List? readShadow();

  /// Replaces the shadow; durable when it returns, and never half-written.
  void writeShadow(Uint8List bytes);

  /// Forgets both (the member left the session for good).
  void clear();
}

/// A store in memory, for tests and simulations (a "restart" builds a new client over the same store).
class MemoryClientStore implements ClientStore {
  final queue = MemorySnapshotStore();
  final shadow = MemorySnapshotStore();

  @override
  Uint8List? readQueue() => queue.read();
  @override
  bool get hasQueue => queue.framed != null;
  @override
  void writeQueue(Uint8List bytes) => queue.write(bytes);
  @override
  Uint8List? readShadow() => shadow.read();
  @override
  void writeShadow(Uint8List bytes) => shadow.write(bytes);
  @override
  void clear() {
    queue.framed = null;
    shadow.framed = null;
  }
}

/// A store in two files in [dir] (`queue.bin`, `shadow.bin`), each written to a temporary file, fsynced and renamed
/// over the old one ([FileSnapshotStore]).
class FileClientStore implements ClientStore {
  FileClientStore(this.dir)
      : queue = FileSnapshotStore(File('${dir.path}${Platform.pathSeparator}queue.bin')),
        shadow = FileSnapshotStore(File('${dir.path}${Platform.pathSeparator}shadow.bin')) {
    dir.createSync(recursive: true);
  }

  final Directory dir;
  final FileSnapshotStore queue;
  final FileSnapshotStore shadow;

  @override
  Uint8List? readQueue() => queue.read();
  @override
  bool get hasQueue => queue.file.existsSync();
  @override
  void writeQueue(Uint8List bytes) => queue.write(bytes);
  @override
  Uint8List? readShadow() => shadow.read();
  @override
  void writeShadow(Uint8List bytes) => shadow.write(bytes);
  @override
  void clear() {
    for (final f in [queue.file, shadow.file, File('${queue.file.path}.tmp'), File('${shadow.file.path}.tmp')]) {
      if (f.existsSync()) f.deleteSync();
    }
  }
}
