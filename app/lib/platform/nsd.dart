// LAN discovery of live-collaboration sessions over DNS-SD: a hosting device advertises its session as `_caw._tcp`
// with a TXT record of non-secret facts only (the protocol version, a display name the host chose and a prefix of
// its certificate's fingerprint), and a joiner lists what the network offers. Joining still takes an invite or a
// knock: a record names no session id, no address list beyond the host's own and no secret. Android goes through
// NsdManager (LanDiscovery.kt, over "caw/nsd"); other platforms have none yet. Records come from anyone on the
// network, so they are parsed as untrusted input with strict bounds.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:caw_collab/caw_collab.dart' show ProtocolVersion, collabProtocol;
import 'package:flutter/services.dart';

/// The DNS-SD service type C.A.W sessions are advertised under.
const String cawServiceType = '_caw._tcp';

/// The TXT keys an advertisement carries, and the only ones a discovered record is read for.
abstract final class SessionTxt {
  /// The collab protocol version, `major.minor`.
  static const version = 'v';

  /// The session's display name.
  static const name = 'n';

  /// The first [fingerprintPrefixLength] hex digits of the host certificate's SHA-256 fingerprint.
  static const fingerprint = 'f';

  static const keys = {version, name, fingerprint};
}

/// Bounds on what is advertised and read back.
abstract final class NsdLimits {
  /// A display name's characters; a DNS-SD instance name is at most 63 bytes, which [maxNameBytes] keeps too.
  static const maxNameChars = 40;
  static const maxNameBytes = 63;

  /// How many hex digits of the fingerprint a record carries: enough to match an invite's pin, not a secret.
  static const fingerprintPrefixLength = 16;

  /// A discovered record's TXT entries, one value's bytes and all of them together (RFC 6763 §6.1 and §6.2
  /// recommend keeping a TXT record under 200 bytes; this allows some slack and drops anything bigger).
  static const maxTxtEntries = 16;
  static const maxTxtKeyChars = 9;
  static const maxTxtValueBytes = 255;
  static const maxTxtBytes = 1300;

  /// How many sessions a discovery lists at once; more are ignored until one goes.
  static const maxSessions = 32;
}

final _control = RegExp('[\\u0000-\\u001f\\u007f-\\u009f\\u200e\\u200f\\u2028\\u2029\\u202a-\\u202e\\u2066-\\u2069]');
final _space = RegExp(r'\s+');
final _hex = RegExp(r'^[0-9a-f]+$');
final _version = RegExp(r'^(\d{1,3})\.(\d{1,3})$');

/// [name] made safe to show and to advertise: control and direction-override characters removed, white space
/// collapsed, at most [NsdLimits.maxNameChars] characters and [NsdLimits.maxNameBytes] UTF-8 bytes; null when
/// nothing is left.
String? cleanSessionName(String name) {
  var s = name.replaceAll(_space, ' ').replaceAll(_control, '').replaceAll(_space, ' ').trim();
  final runes = s.runes.toList();
  if (runes.length > NsdLimits.maxNameChars) s = String.fromCharCodes(runes.take(NsdLimits.maxNameChars)).trim();
  while (utf8.encode(s).length > NsdLimits.maxNameBytes) {
    final r = s.runes.toList()..removeLast();
    s = String.fromCharCodes(r).trim();
  }
  return s.isEmpty ? null : s;
}

/// What a hosting device advertises. It holds only non-secret facts by construction: an invite's secret, the
/// owner's token, the session id and a password have no place in it.
class SessionAdvert {
  SessionAdvert._(this.displayName, this.port, this.fingerprintPrefix);

  /// An advert for a host listening on [port] with the certificate whose fingerprint is [fingerprint] (64 hex
  /// digits), shown as [displayName] (cleaned by [cleanSessionName]; "C.A.W session" when nothing is left).
  factory SessionAdvert({required String displayName, required int port, required String fingerprint}) {
    if (port < 1 || port > 65535) throw ArgumentError.value(port, 'port');
    final f = fingerprint.toLowerCase();
    if (f.length != 64 || !_hex.hasMatch(f)) throw ArgumentError('the fingerprint is not 64 hex digits');
    return SessionAdvert._(cleanSessionName(displayName) ?? 'C.A.W session', port, f.substring(0, NsdLimits.fingerprintPrefixLength));
  }

  final String displayName;
  final int port;
  final String fingerprintPrefix;

  /// The TXT record.
  Map<String, String> get txt => {
        SessionTxt.version: '${collabProtocol.major}.${collabProtocol.minor}',
        SessionTxt.name: displayName,
        SessionTxt.fingerprint: fingerprintPrefix,
      };

  /// The platform channel's arguments.
  Map<String, Object> toChannel() => {'type': cawServiceType, 'name': displayName, 'port': port, 'txt': txt};
}

/// A session another device advertises on the network: where to reach it and what it says about itself. Its
/// fields are untrusted until an invite's pinned fingerprint confirms the host.
class DiscoveredSession {
  const DiscoveredSession({
    required this.serviceName,
    required this.address,
    required this.port,
    required this.protocol,
    required this.displayName,
    required this.fingerprintPrefix,
  });

  /// The DNS-SD instance name (the key a later "lost" names).
  final String serviceName;
  final String address;
  final int port;
  final ProtocolVersion protocol;
  final String displayName;
  final String fingerprintPrefix;

  /// Whether this app speaks the session's protocol (the same major version).
  bool get compatible => protocol.major == collabProtocol.major;

  /// Whether the host's record agrees with an invite's (or a pin's) full fingerprint.
  bool matchesFingerprint(String fingerprint) => fingerprint.toLowerCase().startsWith(fingerprintPrefix);
}

/// A discovered record from the platform channel, or null when it is malformed, oversized or lacks a field:
/// `{name: String, host: String, port: int, txt: {String: bytes or String}}`.
DiscoveredSession? parseDiscoveredSession(Object? raw) {
  if (raw is! Map) return null;
  final name = raw['name'], host = raw['host'], port = raw['port'], txt = raw['txt'];
  if (name is! String || host is! String || port is! int || txt is! Map) return null;
  if (name.length > NsdLimits.maxNameBytes * 2 || host.length > 64) return null;
  final service = cleanSessionName(name);
  if (service == null || utf8.encode(name).length > NsdLimits.maxNameBytes) return null;
  if (port < 1 || port > 65535) return null;
  final addr = InternetAddress.tryParse(host);
  if (addr == null || addr.isMulticast || addr.rawAddress.every((b) => b == 0)) return null;
  if (addr.type == InternetAddressType.IPv4 && addr.rawAddress.every((b) => b == 255)) return null;
  final fields = parseSessionTxt(txt);
  if (fields == null) return null;
  final v = _version.firstMatch(fields[SessionTxt.version] ?? '');
  final f = fields[SessionTxt.fingerprint] ?? '';
  if (v == null || f.length != NsdLimits.fingerprintPrefixLength || !_hex.hasMatch(f)) return null;
  final display = cleanSessionName(fields[SessionTxt.name] ?? '') ?? service;
  return DiscoveredSession(
      serviceName: name,
      address: addr.address,
      port: port,
      protocol: ProtocolVersion(int.parse(v.group(1)!), int.parse(v.group(2)!)),
      displayName: display,
      fingerprintPrefix: f);
}

/// A TXT record's known keys as text, or null when the record breaks a bound ([NsdLimits]) or a known value is
/// not UTF-8. Unknown keys are counted against the bounds and otherwise ignored.
Map<String, String>? parseSessionTxt(Map<Object?, Object?> txt) {
  if (txt.length > NsdLimits.maxTxtEntries) return null;
  final out = <String, String>{};
  var total = 0;
  for (final e in txt.entries) {
    final k = e.key, v = e.value;
    if (k is! String || k.isEmpty || k.length > NsdLimits.maxTxtKeyChars) return null;
    final List<int> bytes;
    if (v == null) {
      bytes = const [];
    } else if (v is Uint8List) {
      bytes = v;
    } else if (v is String) {
      if (v.length > NsdLimits.maxTxtValueBytes) return null;
      bytes = utf8.encode(v);
    } else if (v is List && v.length <= NsdLimits.maxTxtValueBytes && v.every((b) => b is int && b >= 0 && b < 256)) {
      bytes = v.cast<int>();
    } else {
      return null;
    }
    if (bytes.length > NsdLimits.maxTxtValueBytes) return null;
    total += k.length + 1 + bytes.length;
    if (total > NsdLimits.maxTxtBytes) return null;
    if (!SessionTxt.keys.contains(k.toLowerCase())) continue;
    try {
      out[k.toLowerCase()] = utf8.decode(bytes);
    } on FormatException {
      return null;
    }
  }
  return out;
}

/// LAN discovery: advertising this device's session and listing others'.
abstract class LanDiscovery {
  /// Advertises [advert] (one at a time: a new one replaces the last); true once the platform accepted it.
  Future<bool> register(SessionAdvert advert);

  /// Stops advertising.
  Future<void> unregister();

  /// Starts listing sessions on the network ([sessions] then carries each change); false when it can't.
  Future<bool> startDiscovery();

  /// Stops listing, and empties the list.
  Future<void> stopDiscovery();

  /// The sessions found, newest list on each change.
  Stream<List<DiscoveredSession>> get sessions;

  /// The sessions found now.
  List<DiscoveredSession> get current;

  /// This device's IPv4 address on its Wi-Fi or Ethernet network, for a host to bind to; null when it is on
  /// neither, or the platform can't tell.
  Future<String?> lanAddress();
}

/// Where there is no DNS-SD yet (Windows: a later step) and in the desktop test builds.
class NoLanDiscovery implements LanDiscovery {
  const NoLanDiscovery();
  @override
  Future<bool> register(SessionAdvert advert) async => false;
  @override
  Future<void> unregister() async {}
  @override
  Future<bool> startDiscovery() async => false;
  @override
  Future<void> stopDiscovery() async {}
  @override
  Stream<List<DiscoveredSession>> get sessions => const Stream.empty();
  @override
  List<DiscoveredSession> get current => const [];
  @override
  Future<String?> lanAddress() async => null;
}

/// Android's NsdManager over "caw/nsd": `register`, `unregister`, `startDiscovery` and `stopDiscovery` go to the
/// platform, and it calls back `found` (a resolved record) and `lost` (`{name}`).
class ChannelLanDiscovery implements LanDiscovery {
  ChannelLanDiscovery({MethodChannel? channel}) : _channel = channel ?? const MethodChannel('caw/nsd') {
    _channel.setMethodCallHandler(_onCall);
  }

  final MethodChannel _channel;
  final _found = <String, DiscoveredSession>{};
  final _changes = StreamController<List<DiscoveredSession>>.broadcast();
  bool _discovering = false;

  Future<Object?> _onCall(MethodCall call) async {
    if (!_discovering) return null;
    switch (call.method) {
      case 'found':
        final s = parseDiscoveredSession(call.arguments);
        if (s == null) return null;
        if (!_found.containsKey(s.serviceName) && _found.length >= NsdLimits.maxSessions) return null;
        _found[s.serviceName] = s;
        _emit();
      case 'lost':
        final a = call.arguments;
        final name = a is Map ? a['name'] : null;
        if (name is String && _found.remove(name) != null) _emit();
    }
    return null;
  }

  void _emit() => _changes.add(current);

  Future<T?> _call<T>(String method, [Object? args]) async {
    try {
      return await _channel.invokeMethod<T>(method, args);
    } on PlatformException {
      return null;
    } on MissingPluginException {
      return null;
    }
  }

  @override
  Future<bool> register(SessionAdvert advert) async => await _call<bool>('register', advert.toChannel()) ?? false;

  @override
  Future<void> unregister() => _call<void>('unregister');

  @override
  Future<bool> startDiscovery() async {
    _discovering = true;
    final ok = await _call<bool>('startDiscovery', {'type': cawServiceType}) ?? false;
    if (!ok) _discovering = false;
    return ok;
  }

  @override
  Future<void> stopDiscovery() async {
    _discovering = false;
    await _call<void>('stopDiscovery');
    if (_found.isNotEmpty) {
      _found.clear();
      _emit();
    }
  }

  @override
  Stream<List<DiscoveredSession>> get sessions => _changes.stream;

  @override
  List<DiscoveredSession> get current => List.unmodifiable(_found.values);

  @override
  Future<String?> lanAddress() async {
    final a = await _call<String>('lanAddress');
    return a != null && a.length <= 15 && InternetAddress.tryParse(a)?.type == InternetAddressType.IPv4 ? a : null;
  }
}

LanDiscovery platformLanDiscovery() => Platform.isAndroid ? ChannelLanDiscovery() : const NoLanDiscovery();
