// Blob transfer in a session (caw_collab blobs.dart) and a member's assets (lib/model/collab/assets.dart): chunked
// upload and fetch, resume after a dropped connection, hash checks, caps, permissions, the session-scoped cache and
// the "downloading" state in the model.
import 'dart:io';
import 'dart:typed_data';

import 'package:caw/model/asset_ids.dart';
import 'package:caw/model/audio_clips.dart';
import 'package:caw/model/collab/assets.dart';
import 'package:caw/model/project.dart';
import 'package:caw_collab/caw_collab.dart';
import 'package:caw_services/sha256.dart';
import 'package:flutter_test/flutter_test.dart';

import 'collab_host_fixture.dart';

Uint8List bytesOf(int n, [int seed = 7]) => Uint8List.fromList(List.generate(n, (i) => (i * 31 + seed) & 0xff));

const mib = 1 << 20;

/// Wires [m]'s presence and blob messages to [into] and gives a send for its connection.
SideSend sendFor(HostRig rig, TestMember m) => (build) {
      final c = m.conn;
      if (c == null || !rig.net.isOpen(c) || !m.joined) return false;
      rig.net.post(c, build(m.epoch));
      return true;
    };

BlobOp declare(TestMember m, String hash, int size) =>
    BlobOp(hash: hash, size: size, format: 'wav', author: m.id, clientSeq: m.nextCs(), baseSeq: m.applied);

Future<(HostRig, TestMember, TestMember)> session({HostSettings settings = const HostSettings(), MemoryHostStorage? storage}) async {
  final rig = HostRig(settings: settings, hostStorage: storage);
  final o = TestMember(rig.net, owner)..join();
  final k = TestMember(rig.net, 'kim')..join();
  await rig.net.settle();
  return (rig, o, k);
}

/// An uploader for [m], fed its blob messages.
BlobUploader uploaderFor(HostRig rig, TestMember m) {
  final u = BlobUploader(send: sendFor(rig, m), minIntervalMs: 0, clock: rig.clock.call);
  final was = m.onSide;
  m.onSide = (x) {
    was?.call(x);
    u.receive(x);
  };
  return u;
}

BlobFetcher fetcherFor(HostRig rig, TestMember m, SessionBlobCache cache) {
  final f = BlobFetcher(cache: cache, send: sendFor(rig, m), minIntervalMs: 0, clock: rig.clock.call);
  final was = m.onSide;
  m.onSide = (x) {
    was?.call(x);
    f.receive(x);
  };
  return f;
}

int puts(List<String> log) => log.where((t) => t == 'blob_put').length;

void main() {
  useTestFloor();
  late Directory tmp;
  setUp(() => tmp = Directory.systemTemp.createTempSync('caw_blobs'));
  tearDown(() => tmp.deleteSync(recursive: true));

  group('upload and fetch', () {
    test('a file goes up in 1 MiB chunks and comes down checked into the session cache', () async {
      final (rig, o, k) = await session();
      final data = bytesOf(2 * mib + mib ~/ 2);
      final hash = sha256Hex(data);
      o.submit([declare(o, hash, data.length)]);
      await rig.net.settle();
      final u = uploaderFor(rig, o);
      final sent = <int>[];
      u.upload(hash, data.length, (off, n) {
        sent.add(n);
        return Uint8List.sublistView(data, off, off + n);
      });
      await rig.net.settle();
      expect(u.uploads[hash]!.state, BlobUploadState.done);
      expect(sent, [mib, mib, mib ~/ 2]);
      expect(rig.storage.blobs.get(hash), data);
      expect(rig.storage.blobs.partials, isEmpty);
      // Everyone else heard it is complete.
      expect(k.side.whereType<BlobStatus>().single.complete, isTrue);

      final cache = SessionBlobCache.forSession(tmp, 'sess1');
      final f = fetcherFor(rig, k, cache);
      f.request(hash, data.length);
      await rig.net.settle();
      expect(f.fetches[hash]!.state, BlobFetchState.done);
      final path = cache.pathOf(hash)!;
      expect(path, startsWith(tmp.path));
      expect(File(path).readAsBytesSync(), data);
      expect(File('$path.part').existsSync(), isFalse);
    });

    test('with a message interval, an answer inside it still moves the upload on at the next tick', () async {
      final (rig, o, _) = await session();
      final data = bytesOf(2 * mib + 10);
      final hash = sha256Hex(data);
      o.submit([declare(o, hash, data.length)]);
      await rig.net.settle();
      final u = BlobUploader(send: sendFor(rig, o), minIntervalMs: 125, clock: rig.clock.call);
      final was = o.onSide;
      o.onSide = (x) {
        was?.call(x);
        u.receive(x);
      };
      u.upload(hash, data.length, (off, n) => Uint8List.sublistView(data, off, off + n));
      // Each answer comes at once (a fast link): the chunk waits for the interval, never another query.
      for (var i = 0; i < 20 && u.uploads[hash]!.state != BlobUploadState.done; i++) {
        await rig.net.settle();
        rig.clock.now += 130;
        u.tick();
      }
      expect(u.uploads[hash]!.state, BlobUploadState.done);
      expect(rig.storage.blobs.get(hash), data);
    });

    test('an empty file goes up and comes down', () async {
      final (rig, o, k) = await session();
      final hash = sha256Hex(const <int>[]);
      o.submit([declare(o, hash, 0)]);
      await rig.net.settle();
      final u = uploaderFor(rig, o)..upload(hash, 0, (_, _) => Uint8List(0));
      await rig.net.settle();
      expect(u.uploads[hash]!.state, BlobUploadState.done);
      final cache = SessionBlobCache.forSession(tmp, 'sess1');
      final f = fetcherFor(rig, k, cache)..request(hash, 0);
      await rig.net.settle();
      expect(f.fetches[hash]!.state, BlobFetchState.done);
      expect(File(cache.pathOf(hash)!).lengthSync(), 0);
    });

    test('an upload resumes where the host is after a dropped connection', () async {
      final (rig, o, _) = await session();
      final data = bytesOf(3 * mib);
      final hash = sha256Hex(data);
      o.submit([declare(o, hash, data.length)]);
      await rig.net.settle();
      final u = uploaderFor(rig, o);
      final reads = <int>[];
      u.upload(hash, data.length, (off, n) {
        reads.add(off);
        return Uint8List.sublistView(data, off, off + n);
      });
      while (rig.storage.blobs.partialLength(hash) < mib) {
        expect(await rig.net.deliver(), isTrue);
      }
      rig.net.hangUp(o.conn!);
      o.joined = false;
      await rig.net.settle();
      expect(rig.storage.blobs.has(hash), isFalse);
      o.join();
      await rig.net.settle();
      u.connected();
      await rig.net.settle();
      expect(u.uploads[hash]!.state, BlobUploadState.done);
      expect(rig.storage.blobs.get(hash), data);
      // The first chunk was read once before the drop (and maybe its successor, lost with the connection), never
      // again from the start.
      expect(reads.where((r) => r == 0).length, 1);
    });

    test('a fetch resumes from what the cache holds after a dropped connection', () async {
      final (rig, o, k) = await session();
      final data = bytesOf(3 * mib, 3);
      final hash = sha256Hex(data);
      o.submit([declare(o, hash, data.length)]);
      await rig.net.settle();
      uploaderFor(rig, o).upload(hash, data.length, (off, n) => Uint8List.sublistView(data, off, off + n));
      await rig.net.settle();
      final cache = SessionBlobCache.forSession(tmp, 'sess1');
      final f = fetcherFor(rig, k, cache);
      final asked = <int>[];
      k.onSide = ((was) => (HostMessage m) {
            if (m is BlobData) asked.add(m.offset);
            was!(m);
          })(k.onSide);
      f.request(hash, data.length);
      while (cache.partLength(hash) < mib) {
        expect(await rig.net.deliver(), isTrue);
      }
      rig.net.hangUp(k.conn!);
      k.joined = false;
      await rig.net.settle();
      expect(f.fetches[hash]!.state, BlobFetchState.downloading);
      k.join();
      await rig.net.settle();
      f.connected();
      await rig.net.settle();
      expect(f.fetches[hash]!.state, BlobFetchState.done);
      expect(File(cache.pathOf(hash)!).readAsBytesSync(), data);
      expect(asked, [0, mib, 2 * mib]);
    });

    test('a chunk at the wrong offset gets the host\'s offset back, and nothing is appended', () async {
      final (rig, o, _) = await session();
      final data = bytesOf(2 * mib);
      final hash = sha256Hex(data);
      o.submit([declare(o, hash, data.length)]);
      await rig.net.settle();
      rig.net.post(o.conn!, BlobPut(epoch: o.epoch, hash: hash, offset: mib, data: Uint8List.sublistView(data, mib)));
      await rig.net.settle();
      final s = o.side.whereType<BlobStatus>().single;
      expect((s.offset, s.complete), (0, false));
      expect(rig.storage.blobs.partialLength(hash), 0);
      // A chunk that would run past the declared size is refused.
      rig.net.post(o.conn!, BlobPut(epoch: o.epoch, hash: hash, offset: 0, data: Uint8List(mib)));
      rig.net.post(o.conn!, BlobPut(epoch: o.epoch, hash: hash, offset: mib, data: Uint8List(mib)));
      rig.net.post(o.conn!, BlobPut(epoch: o.epoch, hash: hash, offset: 2 * mib, data: Uint8List(1)));
      await rig.net.settle();
      expect(o.side.whereType<BlobError>().map((e) => e.reason), [BlobReason.hashMismatch]);
    });
  });

  group('hash checks', () {
    test('an upload whose bytes don\'t match the content id is refused and never stored', () async {
      final (rig, o, k) = await session();
      final data = bytesOf(mib + 10);
      final hash = sha256Hex(data);
      o.submit([declare(o, hash, data.length)]);
      await rig.net.settle();
      final wrong = Uint8List.fromList(data)..[5] ^= 1;
      final u = uploaderFor(rig, o)..upload(hash, data.length, (off, n) => Uint8List.sublistView(wrong, off, off + n));
      await rig.net.settle();
      expect(u.uploads[hash]!.state, BlobUploadState.failed);
      expect(u.uploads[hash]!.reason, BlobReason.hashMismatch);
      expect(rig.storage.blobs.has(hash), isFalse);
      expect(rig.storage.blobs.partials, isEmpty);
      // Nobody else was told it is there.
      expect(k.side.whereType<BlobStatus>(), isEmpty);
    });

    test('fetched bytes that don\'t match are thrown away, and unasked or out-of-place chunks are dropped', () {
      final cache = SessionBlobCache.forSession(tmp, 'sess1');
      final sends = <ClientMessage>[];
      final f = BlobFetcher(cache: cache, send: (b) {
        sends.add(b(1));
        return true;
      }, minIntervalMs: 0);
      final good = bytesOf(100);
      final hash = sha256Hex(good);
      f.request(hash, 100);
      expect(sends.single, isA<BlobGet>());
      final other = sha256Hex(bytesOf(5));
      f.receive(BlobData(epoch: 1, hash: other, offset: 0, size: 5, data: bytesOf(5)));
      f.receive(BlobData(epoch: 1, hash: hash, offset: 10, size: 100, data: bytesOf(10)));
      f.receive(BlobData(epoch: 1, hash: hash, offset: 0, size: 200, data: bytesOf(10)));
      f.receive(BlobData(epoch: 1, hash: hash, offset: 0, size: 100, data: bytesOf(101)));
      expect(f.malformed, 4);
      expect(cache.partLength(hash), 0);
      f.receive(BlobData(epoch: 1, hash: hash, offset: 0, size: 100, data: bytesOf(100, 9)));
      expect(f.fetches[hash]!.state, BlobFetchState.failed);
      expect(f.fetches[hash]!.reason, BlobReason.hashMismatch);
      expect(cache.pathOf(hash), isNull);
      expect(cache.partLength(hash), 0);
    });
  });

  group('caps', () {
    test('chunks over 1 MiB and hashes that are not content ids are refused by the codec', () {
      String put(String hash, int bytes) =>
          '{"t":"blob_put","epoch":1,"hash":"$hash","offset":0,"data":"${encodeChunk(Uint8List(bytes))}"}';
      expect(decodeClientMessage(put('a' * 64, mib)), isA<BlobPut>());
      expect(() => decodeClientMessage(put('a' * 64, mib + 1)), throwsA(isA<CollabDecodeError>()));
      expect(() => decodeClientMessage(put('../../etc/passwd', 1)), throwsA(isA<CollabDecodeError>()));
      expect(() => decodeClientMessage(put('A' * 64, 1)), throwsA(isA<CollabDecodeError>()));
      expect(() => decodeClientMessage('{"t":"blob_get","epoch":1,"hash":"${'a' * 64}","offset":-1}'), throwsA(isA<CollabDecodeError>()));
      expect(() => decodeHostMessage('{"t":"blob_data","epoch":1,"hash":"${'a' * 64}","offset":5,"size":4,"data":""}'),
          throwsA(isA<CollabDecodeError>()));
    });

    test('the session quota, the largest blob and the unfinished uploads are capped', () async {
      final (rig, o, _) = await session(
          settings: const HostSettings(maxBlobBytes: 3 * mib, blobTransfer: BlobTransferSettings(maxPartials: 1)),
          storage: MemoryHostStorage(quotaBytes: 2 * mib + 10));
      final a = bytesOf(mib + 50, 1), b = bytesOf(mib, 2), big = bytesOf(4 * mib, 3);
      final ha = sha256Hex(a), hb = sha256Hex(b), hbig = sha256Hex(big);
      o.submit([declare(o, ha, a.length), declare(o, hb, b.length), declare(o, hbig, big.length)]);
      await rig.net.settle();
      rig.net.post(o.conn!, BlobPut(epoch: o.epoch, hash: hbig, offset: 0, data: Uint8List.sublistView(big, 0, mib)));
      rig.net.post(o.conn!, BlobPut(epoch: o.epoch, hash: ha, offset: 0, data: Uint8List.sublistView(a, 0, mib)));
      // A second unfinished upload waits for the first.
      rig.net.post(o.conn!, BlobPut(epoch: o.epoch, hash: hb, offset: 0, data: Uint8List.sublistView(b, 0, 10)));
      rig.net.post(o.conn!, BlobPut(epoch: o.epoch, hash: ha, offset: mib, data: Uint8List.sublistView(a, mib)));
      await rig.net.settle();
      expect(o.side.whereType<BlobError>().map((e) => e.reason), [BlobReason.tooLarge, BlobReason.busy]);
      expect(rig.storage.blobs.has(ha), isTrue);
      // b would pass the quota (a holds mib + 50 of its 2 mib + 10).
      final u = uploaderFor(rig, o)..upload(hb, b.length, (off, n) => Uint8List.sublistView(b, off, off + n));
      await rig.net.settle();
      expect(u.uploads[hb]!.reason, BlobReason.quota);
      expect(rig.storage.blobs.totalBytes, mib + 50);
    });

    test('a member over its byte rate is told to wait, and the uploader retries', () async {
      final (rig, o, _) = await session(
          settings: const HostSettings(blobTransfer: BlobTransferSettings(bytesPerSecond: mib, burstBytes: mib)));
      final data = bytesOf(2 * mib);
      final hash = sha256Hex(data);
      o.submit([declare(o, hash, data.length)]);
      await rig.net.settle();
      final u = uploaderFor(rig, o)..upload(hash, data.length, (off, n) => Uint8List.sublistView(data, off, off + n));
      await rig.net.settle();
      expect(o.side.whereType<BlobError>().single.reason, BlobReason.busy);
      expect(u.uploads[hash]!.state, BlobUploadState.queued);
      rig.clock.now += 2000;
      u.tick();
      await rig.net.settle();
      expect(u.uploads[hash]!.state, BlobUploadState.done);
    });

    test('an abandoned unfinished upload is someone else\'s to resume, or gives its place up, after the idle time', () {
      final store = MemoryBlobStore();
      final h = BlobHost(const BlobTransferSettings(maxPartials: 1, partialIdleMs: 1000));
      final a = bytesOf(20, 1), b = bytesOf(20, 2);
      BlobOp op(Uint8List d) => BlobOp(hash: sha256Hex(d), size: 20, format: 'wav', author: owner, clientSeq: 1, baseSeq: 0);
      HostMessage put(String who, Uint8List d, int off, int now) =>
          h.put(1, who, BlobPut(epoch: 1, hash: sha256Hex(d), offset: off, data: Uint8List.sublistView(d, off, off + 10)), now,
              store: store, declared: op(d), mayUpload: true, maxBlobBytes: 100).$1;
      expect(put('kim', a, 0, 0), isA<BlobStatus>());
      expect((put('sam', a, 10, 500) as BlobError).reason, BlobReason.busy);
      expect((put('sam', b, 0, 500) as BlobError).reason, BlobReason.busy);
      expect((put('sam', b, 0, 1000) as BlobStatus).offset, 10);
      expect(store.partials, [sha256Hex(b)]);
    });

    test('idle unfinished uploads give way under the quota, and each member\'s unfinished bytes are capped', () {
      final store = MemoryBlobStore(quotaBytes: 100);
      final h = BlobHost(const BlobTransferSettings(partialIdleMs: 1000, maxPartialBytesPerMember: 70));
      final a = bytesOf(80, 1), b = bytesOf(60, 2), c = bytesOf(40, 3);
      BlobOp op(Uint8List d) => BlobOp(hash: sha256Hex(d), size: d.length, format: 'wav', author: owner, clientSeq: 1, baseSeq: 0);
      HostMessage put(String who, Uint8List d, int off, int n, int now) =>
          h.put(1, who, BlobPut(epoch: 1, hash: sha256Hex(d), offset: off, data: Uint8List.sublistView(d, off, off + n)), now,
              store: store, declared: op(d), mayUpload: true, maxBlobBytes: 1000).$1;
      expect(put('kim', a, 0, 60, 0), isA<BlobStatus>());
      // kim's share: 60 held, 20 more would pass 70.
      expect((put('kim', c, 0, 20, 10) as BlobError).reason, BlobReason.quota);
      // sam's 60 would pass the session's 100 while kim's upload is live...
      expect((put('sam', b, 0, 60, 500) as BlobError).reason, BlobReason.quota);
      // ...and takes its room once kim's has been idle.
      expect((put('sam', b, 0, 60, 1000) as BlobStatus).complete, isTrue);
      expect(store.partials, isEmpty);
      expect(store.has(sha256Hex(b)), isTrue);
    });

    test('a removed member\'s unfinished uploads are deleted', () async {
      final (rig, o, k) = await session();
      final data = bytesOf(2 * mib);
      final hash = sha256Hex(data);
      o.submit([declare(o, hash, data.length)]);
      await rig.net.settle();
      rig.net.post(k.conn!, BlobPut(epoch: k.epoch, hash: hash, offset: 0, data: Uint8List.sublistView(data, 0, mib)));
      await rig.net.settle();
      expect(rig.storage.blobs.partials, [hash]);
      o.submit([AccessOp(member: 'kim', grants: const [], author: owner, clientSeq: o.nextCs(), baseSeq: 0)]);
      await rig.net.settle();
      expect(rig.storage.blobs.partials, isEmpty);
    });

    test('a host that starts drops unfinished uploads nobody can claim; the uploader starts again', () async {
      final (rig, o, _) = await session();
      final data = bytesOf(2 * mib);
      final hash = sha256Hex(data);
      o.submit([declare(o, hash, data.length)]);
      await rig.net.settle();
      rig.net.post(o.conn!, BlobPut(epoch: o.epoch, hash: hash, offset: 0, data: Uint8List.sublistView(data, 0, mib)));
      await rig.net.settle();
      expect(rig.storage.blobs.partialLength(hash), mib);
      rig.recover();
      expect(rig.storage.blobs.partials, isEmpty);
      o.joined = false;
      o.join();
      await rig.net.settle();
      final u = uploaderFor(rig, o)..upload(hash, data.length, (off, n) => Uint8List.sublistView(data, off, off + n));
      await rig.net.settle();
      expect(u.uploads[hash]!.state, BlobUploadState.done);
      expect(rig.storage.blobs.get(hash), data);
    });

    test('only the uploader continues its upload, across a disconnect, until it has been idle', () async {
      final (rig, o, k) = await session(settings: const HostSettings(blobTransfer: BlobTransferSettings(partialIdleMs: 60000)));
      final data = bytesOf(2 * mib);
      final hash = sha256Hex(data);
      o.submit([declare(o, hash, data.length)]);
      await rig.net.settle();
      rig.net.post(k.conn!, BlobPut(epoch: k.epoch, hash: hash, offset: 0, data: Uint8List.sublistView(data, 0, mib)));
      await rig.net.settle();
      rig.net.hangUp(k.conn!);
      k.joined = false;
      await rig.net.settle();
      // The owner can't append junk to kim's upload, nor restart it, while it is kim's.
      rig.net.post(o.conn!, BlobPut(epoch: o.epoch, hash: hash, offset: mib, data: Uint8List(mib)));
      rig.net.post(o.conn!, BlobPut(epoch: o.epoch, hash: hash, offset: 0, data: Uint8List(mib)));
      await rig.net.settle();
      expect(o.side.whereType<BlobError>().map((e) => e.reason), [BlobReason.busy, BlobReason.busy]);
      expect(rig.storage.blobs.partialLength(hash), mib);
      k.join();
      await rig.net.settle();
      final u = uploaderFor(rig, k)..upload(hash, data.length, (off, n) => Uint8List.sublistView(data, off, off + n));
      await rig.net.settle();
      expect(u.uploads[hash]!.state, BlobUploadState.done);
      expect(rig.storage.blobs.get(hash), data);

      // An idle upload is dropped for whoever comes next, who starts it over.
      final other = bytesOf(2 * mib, 4);
      final h2 = sha256Hex(other);
      o.submit([declare(o, h2, other.length)]);
      await rig.net.settle();
      rig.net.post(k.conn!, BlobPut(epoch: k.epoch, hash: h2, offset: 0, data: Uint8List.sublistView(other, 0, mib)));
      await rig.net.settle();
      rig.clock.now += 60000;
      rig.net.post(o.conn!, BlobPut(epoch: o.epoch, hash: h2, offset: mib, data: Uint8List.sublistView(other, mib)));
      await rig.net.settle();
      final st = o.side.whereType<BlobStatus>().last;
      expect((st.hash, st.offset, st.complete), (h2, 0, false));
      expect(rig.storage.blobs.partials, isEmpty);
    });

    test('a member\'s byte rate is kept when it reconnects', () async {
      final (rig, o, k) = await session(
          settings: const HostSettings(blobTransfer: BlobTransferSettings(bytesPerSecond: 1024, burstBytes: mib)));
      final data = bytesOf(mib);
      final hash = sha256Hex(data);
      o.submit([declare(o, hash, data.length)]);
      await rig.net.settle();
      rig.storage.blobs.put(hash, data);
      rig.net.post(k.conn!, BlobGet(epoch: k.epoch, hash: hash, offset: 0));
      await rig.net.settle();
      expect(k.side.whereType<BlobData>(), hasLength(1));
      rig.net.hangUp(k.conn!);
      k.joined = false;
      await rig.net.settle();
      k.join();
      await rig.net.settle();
      rig.net.post(k.conn!, BlobGet(epoch: k.epoch, hash: hash, offset: 0));
      await rig.net.settle();
      expect(k.side.whereType<BlobError>().single.reason, BlobReason.busy);
    });

    test('a fetch is refused while the member\'s backlog is large', () {
      final store = MemoryBlobStore();
      final data = bytesOf(100);
      final hash = sha256Hex(data);
      store.put(hash, data);
      final op = BlobOp(hash: hash, size: 100, format: 'wav', author: owner, clientSeq: 1, baseSeq: 0);
      final h = BlobHost();
      HostMessage get(int? backlog) => h.get(1, 'kim', BlobGet(epoch: 1, hash: hash, offset: 0), 0, store: store, declared: op, mayView: true, backlog: backlog);
      expect((get(8 << 20) as BlobError).reason, BlobReason.busy);
      expect((get(0) as BlobData).data, data);
      expect((h.get(1, 'kim', BlobGet(epoch: 1, hash: hash, offset: 101), 0, store: store, declared: op, mayView: true) as BlobError).reason,
          BlobReason.invalid);
    });

    test('the member\'s session cache has a byte cap', () {
      final cache = SessionBlobCache.forSession(tmp, 'sess1', maxBytes: 50);
      final f = BlobFetcher(cache: cache, send: (b) => true, minIntervalMs: 0);
      final data = bytesOf(100);
      final hash = sha256Hex(data);
      f.request(hash, 100);
      f.receive(BlobData(epoch: 1, hash: hash, offset: 0, size: 100, data: data));
      expect(f.fetches[hash]!.reason, BlobReason.quota);
      expect(cache.totalBytes, 0);
    });
  });

  group('permissions and scope', () {
    test('only members who may add content upload, and only declared blobs', () async {
      final (rig, o, k) = await session();
      final data = bytesOf(10);
      final hash = sha256Hex(data);
      rig.net.post(o.conn!, BlobPut(epoch: o.epoch, hash: hash, offset: 0, data: data));
      await rig.net.settle();
      expect(o.side.whereType<BlobError>().single.reason, BlobReason.undeclared);
      o.submit([declare(o, hash, 10), AccessOp(member: 'kim', grants: Role.viewer.grants, author: owner, clientSeq: o.nextCs(), baseSeq: 0)]);
      await rig.net.settle();
      rig.net.post(k.conn!, BlobPut(epoch: k.epoch, hash: hash, offset: 0, data: data));
      await rig.net.settle();
      expect(k.side.whereType<BlobError>().single.reason, BlobReason.permission);
      expect(rig.storage.blobs.has(hash), isFalse);
      expect(rig.storage.blobs.partials, isEmpty);
    });

    test('a connection that has not joined is refused', () async {
      final rig = HostRig();
      final m = TestMember(rig.net, 'kim');
      m.conn = rig.net.open(m);
      rig.net.post(m.conn!, BlobGet(epoch: 1, hash: 'a' * 64, offset: 0));
      await rig.net.settle();
      expect(m.refusals, [Refused.notJoined]);
    });

    test('a fetch serves only blobs the session declares; a viewer may fetch', () async {
      final (rig, o, k) = await session();
      final secret = bytesOf(10, 1), shared = bytesOf(10, 2);
      final hs = sha256Hex(secret), hd = sha256Hex(shared);
      rig.storage.blobs.put(hs, secret);
      o.submit([declare(o, hd, 10), AccessOp(member: 'kim', grants: Role.viewer.grants, author: owner, clientSeq: o.nextCs(), baseSeq: 0)]);
      await rig.net.settle();
      rig.storage.blobs.put(hd, shared);
      rig.net.post(k.conn!, BlobGet(epoch: k.epoch, hash: hs, offset: 0));
      rig.net.post(k.conn!, BlobGet(epoch: k.epoch, hash: hd, offset: 0));
      await rig.net.settle();
      expect(k.side.whereType<BlobError>().single.reason, BlobReason.undeclared);
      expect(k.side.whereType<BlobData>().single.data, shared);
    });

    test('ids never name a path outside the cache or the store', () {
      expect(() => SessionBlobCache.forSession(tmp, '../evil'), throwsArgumentError);
      final cache = SessionBlobCache.forSession(tmp, 'sess1');
      expect(() => cache.pathOf('../../x'), throwsArgumentError);
      final store = FileBlobStore(Directory('${tmp.path}/store'));
      expect(() => store.appendPartial('../${'a' * 61}', 0, Uint8List(1)), throwsArgumentError);
      final f = BlobFetcher(cache: cache, send: (b) => true);
      expect(f.request('../x', 1).state, BlobFetchState.failed);
    });
  });

  group('on disk', () {
    test('the file store keeps unfinished uploads apart and moves a checked one into place', () {
      final store = FileBlobStore(Directory('${tmp.path}/store'));
      final data = bytesOf(3000);
      final hash = sha256Hex(data);
      store.appendPartial(hash, 0, Uint8List.sublistView(data, 0, 1000));
      expect(() => store.appendPartial(hash, 500, Uint8List(1)), throwsStateError);
      store.appendPartial(hash, 1000, Uint8List.sublistView(data, 1000));
      expect(store.partials, [hash]);
      expect(store.partialBytes, 3000);
      expect(store.hashes, isEmpty);
      store.commitPartial(hash);
      expect(store.hashes, [hash]);
      expect(store.partials, isEmpty);
      expect(store.read(hash, 2990, 100), Uint8List.sublistView(data, 2990));
      final bad = sha256Hex(bytesOf(4));
      store.appendPartial(bad, 0, bytesOf(4, 1));
      expect(() => store.commitPartial(bad), throwsA(isA<BlobRefused>().having((e) => e.reason, 'reason', BlobRefused.hashMismatch)));
      expect(store.partials, isEmpty);
      expect(store.has(bad), isFalse);
    });

    test('a commit hashes as chunks arrive; an upload whose running hash was lost is refused to be sent again', () {
      final dir = Directory('${tmp.path}/store');
      final data = bytesOf(3000);
      final hash = sha256Hex(data);
      final first = FileBlobStore(dir)..appendPartial(hash, 0, Uint8List.sublistView(data, 0, 1000));
      // The file changes behind the store's back: the running hash, not the file, decides.
      File('${dir.path}/$hash.part').writeAsBytesSync(Uint8List(1000));
      first.appendPartial(hash, 1000, Uint8List.sublistView(data, 1000));
      first.commitPartial(hash);
      expect(first.has(hash), isTrue);
      final h2 = sha256Hex(bytesOf(10, 1));
      FileBlobStore(dir).appendPartial(h2, 0, bytesOf(10, 1));
      expect(() => FileBlobStore(dir).commitPartial(h2), throwsA(isA<BlobRefused>().having((e) => e.reason, 'reason', BlobRefused.restart)));
      expect(FileBlobStore(dir).partials, isEmpty);
    });

    test('the startup sweep removes other sessions\' caches and leaves the rest alone', () {
      final root = Directory('${tmp.path}/caches');
      for (final id in ['old1', 'old2', 'live']) {
        final c = SessionBlobCache.forSession(root, id);
        final d = bytesOf(5);
        c.append(sha256Hex(d), 0, d);
      }
      Directory('${root.path}/not a session/blobs').createSync(recursive: true);
      File('${root.path}/odd/notes.txt')
        ..parent.createSync(recursive: true)
        ..writeAsStringSync('x');
      expect(SessionBlobCache.sweep(root, keep: {'live'})..sort(), ['old1', 'old2']);
      expect(root.listSync().map((e) => e.uri.pathSegments.where((p) => p.isNotEmpty).last).toSet(), {'live', 'not a session', 'odd'});
      expect(SessionBlobCache.sweep(Directory('${tmp.path}/none')), isEmpty);
    });

    test('leaving removes the session cache', () {
      final cache = SessionBlobCache.forSession(tmp, 'sess1');
      final data = bytesOf(10);
      final hash = sha256Hex(data);
      cache.append(hash, 0, data);
      expect(cache.commit(hash), isTrue);
      expect(Directory('${tmp.path}/sess1').existsSync(), isTrue);
      cache.purge();
      expect(Directory('${tmp.path}/sess1').existsSync(), isFalse);
    });
  });

  group('the model\'s downloading state', () {
    test('an asset is missing, then downloading, waiting, and cached once its bytes check; leaving removes it', () async {
      final (rig, o, k) = await session();
      final data = bytesOf(mib + 1);
      final hash = sha256Hex(data);
      o.submit([declare(o, hash, data.length)]);
      await rig.net.settle();
      final cache = SessionBlobCache.forSession(tmp, 'sess1');
      final assets = CollabAssets(cache: cache, fetcher: fetcherFor(rig, k, cache), declared: () => k.tree.blobs);
      final seen = <CollabAssetState>[];
      assets.onChange = (id, s) => seen.add(s.state);
      expect(assets.statusOf(hash).state, CollabAssetState.missing);
      expect(assets.need(hash).state, CollabAssetState.downloading);
      await rig.net.settle();
      // Nobody has uploaded it yet.
      expect(assets.statusOf(hash).state, CollabAssetState.waiting);
      expect(assets.statusOf(hash).usable, isFalse);
      uploaderFor(rig, o).upload(hash, data.length, (off, n) => Uint8List.sublistView(data, off, off + n));
      await rig.net.settle();
      final s = assets.statusOf(hash);
      expect(s.state, CollabAssetState.cached);
      expect(s.progress, 1);
      expect(File(s.path!).readAsBytesSync(), data);
      expect(seen, containsAllInOrder([CollabAssetState.downloading, CollabAssetState.waiting, CollabAssetState.downloading, CollabAssetState.cached]));
      assets.leave();
      expect(assets.statusOf(hash).state, CollabAssetState.missing);
      expect(Directory('${tmp.path}/sess1').existsSync(), isFalse);
    });

    test('a file this device already holds is used, an undeclared id is never fetched, and a project lists its states', () async {
      final own = File('${tmp.path}/own.wav')..writeAsBytesSync(bytesOf(20));
      final hash = sha256Hex(bytesOf(20));
      final paths = AssetPathCache(hasher: (p) async => sha256Hex(File(p).readAsBytesSync()));
      await paths.remember(own.path, hash);
      final cache = SessionBlobCache.forSession(tmp, 'sess1');
      final sends = <ClientMessage>[];
      final other = 'b' * 64;
      final declared = {
        hash: BlobOp(hash: hash, size: 20, format: 'wav', author: owner, clientSeq: 1, baseSeq: 0),
        other: BlobOp(hash: other, size: 5, format: 'wav', author: owner, clientSeq: 2, baseSeq: 0),
      };
      final assets = CollabAssets(
          cache: cache, fetcher: BlobFetcher(cache: cache, send: (b) {
        sends.add(b(1));
        return true;
      }, minIntervalMs: 0),
          declared: () => declared, paths: paths);
      expect(assets.need(hash).state, CollabAssetState.local);
      expect(assets.need(hash).path, own.path);
      expect(assets.need('c' * 64).reason, BlobReason.undeclared);
      expect(sends, isEmpty);
      final p = ProjectDoc(id: 'p', name: 'p', layers: [], assets: [
        AudioAssetDoc(id: 'a1', path: own.path, name: 'own', sha256: hash),
        AudioAssetDoc(id: 'a2', path: '/elsewhere/x.wav', name: 'x', sha256: other),
      ]);
      expect(assets.statusesFor(p).map((id, s) => MapEntry(id, s.state)), {hash: CollabAssetState.local, other: CollabAssetState.missing});
      expect(assets.unavailableIn(p), {other});
      assets.need(other);
      expect(assets.unavailableIn(p), {other});
      expect(assets.statusOf(other).state, CollabAssetState.downloading);
      expect(sends.single, isA<BlobGet>());
    });
  });
}
