// Claiming a caw-server: one-time pairing codes (expiring, a few wrong tries per address), the `caw://pair` link a
// QR code carries (where to reach the server, its certificate fingerprint and the code), and the stored list of
// admins (their device keys) with the optional admin password, the backup way in.
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import '../codec.dart' show parseJsonLimited;
import '../host/password.dart';
import '../limits.dart' show CollabDecodeError;
import '../net/address.dart' show netAddressGroup;
import '../net/der.dart';
import '../net/device_key.dart' show memberIdOf;
import '../net/invite.dart';
import 'private_file.dart';

/// Crockford's base32 digits: no I, L, O or U, so a code read aloud or off a screen is hard to get wrong.
const _digits = '0123456789ABCDEFGHJKMNPQRSTVWXYZ';

/// One pairing code: [code] as shown (`XXXXX-XXXXX`, 50 random bits), until [expiresAt] (ms since the epoch).
class PairingCode {
  PairingCode._(this.code, this.expiresAt);
  final String code;
  final int expiresAt;

  /// The code without its dash, as compared.
  String get _bare => code.replaceAll('-', '');
}

/// What a pairing attempt with a code came to.
enum PairCheck {
  /// The code matched a live one, which is now used up (and dropped).
  ok,

  /// No live code matched; the address that tried lost one of its tries.
  wrong,

  /// No code is live (none issued, all expired or used).
  none,

  /// The address that tried has no tries left for now ([PairingCodes.tryWindow]); the code was not compared.
  limited,
}

/// The live pairing codes. A code is used once and then dropped. Wrong tries are counted per address
/// ([netAddressGroup]: an IPv6 address by its /64) across every code, never against the codes themselves: a stranger
/// who guesses wrong uses up their own tries, not the code a person on the server's network is about to type.
/// 50 random bits leave guessing from many addresses hopeless.
class PairingCodes {
  PairingCodes({int Function()? clock, Random? random, this.tryWindow = const Duration(hours: 1)})
      : _clock = clock ?? (() => DateTime.now().millisecondsSinceEpoch),
        _random = random ?? Random.secure();

  final int Function() _clock;
  final Random _random;
  final _codes = <PairingCode>[];

  /// How long an address's wrong tries count, from its first.
  final Duration tryWindow;
  final _tries = <String, ({int since, int count})>{};

  /// The most codes live at once; issuing another drops the oldest.
  static const maxLive = 4;

  /// The most addresses whose tries are remembered; past it the oldest is forgotten.
  static const maxTracked = 4096;

  /// A new code valid for [lifetime].
  PairingCode issue({required Duration lifetime}) {
    _prune();
    if (_codes.length >= maxLive) _codes.removeAt(0);
    final chars = List.generate(10, (_) => _digits[_random.nextInt(32)]).join();
    final c = PairingCode._('${chars.substring(0, 5)}-${chars.substring(5)}', _clock() + lifetime.inMilliseconds);
    _codes.add(c);
    return c;
  }

  /// The codes still usable (not expired, not used).
  List<PairingCode> get live {
    _prune();
    return List.unmodifiable(_codes);
  }

  /// Whether any code is live (so an unclaimed server need not print a new one).
  bool get pending => live.isNotEmpty;

  /// How many wrong tries the address [from] has left, of [limit].
  int triesLeft(String from, int limit) {
    final t = _triesOf(netAddressGroup(from));
    return t == null ? limit : (limit - t.count).clamp(0, limit);
  }

  /// Checks [presented] (any case, dashes and spaces ignored, O read as 0 and I or L as 1), sent from the address
  /// [from], against the live codes, in time that doesn't depend on where a guess differs. The address may make
  /// [tries] wrong tries within [tryWindow].
  PairCheck check(String presented, {required String from, required int tries}) {
    final usable = live;
    if (usable.isEmpty) return PairCheck.none;
    final group = netAddressGroup(from);
    final t = _triesOf(group);
    if (t != null && t.count >= tries) return PairCheck.limited;
    final p = normalizePairingCode(presented);
    PairingCode? hit;
    for (final c in usable) {
      if (constantTimeEquals(utf8.encode(p), utf8.encode(c._bare))) hit = c;
    }
    if (hit != null) {
      _codes.remove(hit);
      return PairCheck.ok;
    }
    if (t == null && _tries.length >= maxTracked) {
      _tries.remove(_tries.entries.reduce((a, b) => a.value.since <= b.value.since ? a : b).key);
    }
    _tries[group] = (since: t?.since ?? _clock(), count: (t?.count ?? 0) + 1);
    return PairCheck.wrong;
  }

  /// Drops every code (the addresses' tries stay counted).
  void clear() => _codes.clear();

  ({int since, int count})? _triesOf(String group) {
    final t = _tries[group];
    if (t == null) return null;
    if (_clock() - t.since >= tryWindow.inMilliseconds) {
      _tries.remove(group);
      return null;
    }
    return t;
  }

  void _prune() {
    final now = _clock();
    _codes.removeWhere((c) => c.expiresAt <= now);
  }
}

/// [code] as compared: upper case, without dashes or spaces, O as 0 and I or L as 1 (at most 32 characters kept).
String normalizePairingCode(String code) {
  final s = code.length > 32 ? code.substring(0, 32) : code;
  return s.toUpperCase().replaceAll(RegExp(r'[\s-]'), '').replaceAll('O', '0').replaceAll(RegExp('[IL]'), '1');
}

/// What a C.A.W device needs to claim a server: where to reach it ([candidates]), the SHA-256 of its certificate
/// ([fingerprint], which the device pins) and a pairing [code]. The QR code at the server's first start carries it.
///
/// Form: `caw://pair?v=1&c=<kind:host:port>,...&f=<fingerprint, base64url>&k=<code>`.
/// Assumption: the scheme, fields and limits are this package's own, alike to the invite link's.
class PairLink {
  PairLink({required List<InviteCandidate> candidates, required this.fingerprint, required this.code})
      : candidates = List.unmodifiable(candidates) {
    if (candidates.isEmpty || candidates.length > maxCandidates) throw ArgumentError('pair link: 1 to $maxCandidates candidates');
    if (fromHex(fingerprint)?.length != 32) throw ArgumentError('pair link: the fingerprint is not 64 hex digits');
    if (!RegExp(r'^[0-9A-Z]{5}-[0-9A-Z]{5}$').hasMatch(code)) throw ArgumentError('pair link: the code is malformed');
  }

  static const prefix = 'caw://pair?';
  static const version = 1;
  static const maxLength = 512;

  /// The most candidates a link carries (it must stay a QR code a phone reads off a terminal).
  static const maxCandidates = 4;

  final List<InviteCandidate> candidates;

  /// The server certificate's SHA-256 as 64 lowercase hex digits.
  final String fingerprint;
  final String code;

  String encode() => '${prefix}v=$version&c=${candidates.map((c) => c.encode()).join(',')}'
      '&f=${b64u(fromHex(fingerprint)!)}&k=$code';

  @override
  String toString() => 'PairLink(${candidates.join(',')})'; // never the code

  static final _value = RegExp(r'^[A-Za-z0-9._:,-]*$');

  /// Parses an untrusted link; throws [FormatException] (and nothing else) for anything malformed, over
  /// [maxLength], with unknown or repeated fields or of another version.
  static PairLink parse(String text) {
    Never bad(String why) => throw FormatException('pair link: $why');
    if (text.length > maxLength) bad('over $maxLength characters');
    if (!text.startsWith(prefix)) bad('not a C.A.W pairing link');
    final fields = <String, String>{};
    for (final part in text.substring(prefix.length).split('&')) {
      final eq = part.indexOf('=');
      if (eq <= 0) bad('a field is malformed');
      final k = part.substring(0, eq), v = part.substring(eq + 1);
      if (!const {'v', 'c', 'f', 'k'}.contains(k)) bad('unknown field');
      if (fields.containsKey(k)) bad('a repeated field');
      if (!_value.hasMatch(v)) bad('a value has characters a link never uses');
      fields[k] = v;
    }
    if (fields.length != 4) bad('a field is missing');
    if (fields['v'] != '$version') bad('a link of another version: update C.A.W');
    final f = fields['f']!.length == 43 ? fromB64u(fields['f']!) : null;
    if (f == null || f.length != 32) bad('the fingerprint is malformed');
    final items = fields['c']!.split(',');
    if (items.length > maxCandidates) bad('too many candidates');
    final candidates = <InviteCandidate>[];
    try {
      for (final item in items) {
        final first = item.indexOf(':'), last = item.lastIndexOf(':');
        if (first <= 0 || last <= first + 1 || last == item.length - 1) bad('a candidate is malformed');
        final kind = InviteCandidateKind.values.where((k) => k.name == item.substring(0, first)).firstOrNull;
        final port = int.tryParse(item.substring(last + 1));
        if (kind == null || port == null || item.length - last > 6) bad('a candidate is malformed');
        candidates.add(InviteCandidate(kind, item.substring(first + 1, last), port));
      }
      return PairLink(candidates: candidates, fingerprint: hexOf(f), code: fields['k']!);
    } on ArgumentError catch (e) {
      bad('${e.message}');
    }
  }
}

/// One admin: a device whose key may manage the server.
class AdminRecord {
  AdminRecord({required this.publicKey, required this.name, required this.added}) : id = memberIdOf(publicKey);

  /// The device's 32-byte Ed25519 public key, pinned at pairing.
  final Uint8List publicKey;

  /// [memberIdOf] the key.
  final String id;

  /// What the device called itself at pairing (shown in the app), at most [AdminStore.maxNameChars].
  final String name;

  /// When it was added (ms since the epoch).
  final int added;

  Map<String, Object?> toJson() => {'key': b64u(publicKey), 'name': name, 'added': added};
}

/// The server's admins and admin password, kept in one JSON file (written with [writePrivateFile]: atomically,
/// owner-readable only where the platform has such modes, never through a link), or in memory when [path] is null.
class AdminStore {
  AdminStore._(this.path, this._admins, this._password);

  /// An empty store at [path] (nothing written until a change).
  factory AdminStore.empty([String? path]) => AdminStore._(path, [], null);

  /// The most admins a server keeps.
  static const maxAdmins = 16;
  static const maxNameChars = 64;
  static const maxFileBytes = 16 * 1024;

  final String? path;
  final List<AdminRecord> _admins;
  PasswordHash? _password;

  List<AdminRecord> get admins => List.unmodifiable(_admins);

  /// Whether a device has claimed the server.
  bool get claimed => _admins.isNotEmpty;

  /// The admin password's hash, or null when none is set.
  PasswordHash? get password => _password;

  AdminRecord? byId(String id) => _admins.where((a) => a.id == id).firstOrNull;

  /// Reads the store at [path]; a missing file is an empty store. Throws [FormatException] when the file is not a
  /// store (it is never overwritten then: the operator fixes or removes it).
  static AdminStore load(String path) {
    final f = File(path);
    if (!f.existsSync()) return AdminStore._(path, [], null);
    if (f.lengthSync() > maxFileBytes) throw const FormatException('the admin file is too large');
    final Object? j;
    try {
      j = parseJsonLimited(f.readAsStringSync(), maxChars: maxFileBytes, maxDepth: 4);
    } on CollabDecodeError catch (e) {
      throw FormatException('the admin file is not JSON: ${e.message}');
    }
    if (j is! Map || j['v'] != 1 || j['admins'] is! List) throw const FormatException('the admin file is malformed');
    final admins = <AdminRecord>[];
    for (final a in (j['admins'] as List).take(maxAdmins)) {
      final key = a is Map && a['key'] is String ? fromB64u(a['key'] as String) : null;
      final name = a is Map ? a['name'] : null, added = a is Map ? a['added'] : null;
      if (key == null || key.length != 32 || name is! String || name.length > maxNameChars || added is! int) {
        throw const FormatException('an admin in the admin file is malformed');
      }
      if (admins.every((x) => x.id != memberIdOf(key))) admins.add(AdminRecord(publicKey: key, name: name, added: added));
    }
    final pw = j['password'];
    final hash = pw is String ? PasswordHash.parse(pw) : null;
    if (pw != null && hash == null) throw const FormatException('the admin password in the admin file is malformed');
    return AdminStore._(path, admins, hash);
  }

  /// Adds the device with [publicKey] (its name updated when it is already an admin). Throws [StateError] when
  /// [maxAdmins] are there.
  AdminRecord add(Uint8List publicKey, String name, {int? now}) {
    final id = memberIdOf(publicKey);
    final clean = cleanAdminName(name);
    final i = _admins.indexWhere((a) => a.id == id);
    final r = AdminRecord(publicKey: publicKey, name: clean, added: i >= 0 ? _admins[i].added : now ?? DateTime.now().millisecondsSinceEpoch);
    if (i >= 0) {
      _admins[i] = r;
    } else {
      if (_admins.length >= maxAdmins) throw StateError('the server has $maxAdmins admins: remove one first');
      _admins.add(r);
    }
    _save();
    return r;
  }

  /// Removes admin [id]; false when there is none. Throws [StateError] for the last admin (the server would be
  /// unclaimed and print a new pairing code to anyone who can see its console).
  bool remove(String id) {
    final i = _admins.indexWhere((a) => a.id == id);
    if (i < 0) return false;
    if (_admins.length == 1) throw StateError('the last admin can\'t be removed: add another first');
    _admins.removeAt(i);
    _save();
    return true;
  }

  /// Sets (or with null clears) the admin password's hash.
  void setPassword(PasswordHash? hash) {
    _password = hash;
    _save();
  }

  void _save() {
    final p = path;
    if (p == null) return;
    writePrivateFile(p, jsonEncode({
      'v': 1,
      'admins': [for (final a in _admins) a.toJson()],
      'password': ?_password?.encoded,
    }));
  }
}

/// [name] as kept: control characters dropped, trimmed, at most [AdminStore.maxNameChars], or "C.A.W device".
String cleanAdminName(String name) {
  final s = name.replaceAll(RegExp(r'[\x00-\x1f\x7f]'), '').trim();
  if (s.isEmpty) return 'C.A.W device';
  return s.length > AdminStore.maxNameChars ? s.substring(0, AdminStore.maxNameChars) : s;
}
