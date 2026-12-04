// A device's Ed25519 key: made once per device, it signs the join and names the member (its member id is derived
// from the public key), with signature checks for the host and a stored form for the app.
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:caw_services/sha256.dart';
import 'package:cryptography/cryptography.dart' show KeyPairType, Signature, SimpleKeyPair, SimplePublicKey;
import 'package:cryptography/dart.dart' show DartEd25519;

import 'der.dart';

final _ed25519 = DartEd25519();

/// The member id a device public key names: the first 128 bits of its SHA-256 as 32 hex digits (a valid author
/// id). Assumption: 128 bits is this package's choice; ids only need to be unique among a session's members.
String memberIdOf(List<int> publicKey) => sha256Hex(publicKey).substring(0, 32);

/// One device's Ed25519 key pair. [toJson] holds the private seed: store it only in app-private storage and never
/// log it ([toString] leaves it out).
class DeviceKey {
  DeviceKey._(this._seed, this._pair, this.publicKey) : memberId = memberIdOf(publicKey);

  final Uint8List _seed;
  final SimpleKeyPair _pair;

  /// The 32-byte public key.
  final Uint8List publicKey;

  /// [memberIdOf] the public key: this device's member id in every session.
  final String memberId;

  /// A new key from a secure random source.
  static Future<DeviceKey> generate([Random? random]) {
    final r = random ?? Random.secure();
    return fromSeed(Uint8List.fromList(List.generate(32, (_) => r.nextInt(256))));
  }

  static Future<DeviceKey> fromSeed(Uint8List seed) async {
    if (seed.length != 32) throw ArgumentError('an Ed25519 seed is 32 bytes');
    final pair = await _ed25519.newKeyPairFromSeed(seed);
    final pub = await pair.extractPublicKey();
    return DeviceKey._(Uint8List.fromList(seed), pair, Uint8List.fromList(pub.bytes));
  }

  /// A 64-byte Ed25519 signature of [message].
  Future<Uint8List> sign(List<int> message) async =>
      Uint8List.fromList((await _ed25519.sign(message, keyPair: _pair)).bytes);

  /// Whether [signature] is [publicKey]'s signature of [message]; malformed input is simply false.
  static Future<bool> verify(List<int> publicKey, List<int> message, List<int> signature) async {
    if (publicKey.length != 32 || signature.length != 64) return false;
    try {
      return await _ed25519.verify(message,
          signature: Signature(signature, publicKey: SimplePublicKey(publicKey, type: KeyPairType.ed25519)));
    } catch (_) {
      return false;
    }
  }

  /// The stored form: `{"v":1,"seed":<base64url>}`. It holds the private key.
  Map<String, Object?> toJson() => {'v': 1, 'seed': b64u(_seed)};

  /// Reads the stored form back; throws [FormatException] when it is malformed.
  static Future<DeviceKey> fromJson(Object? json) async {
    final s = json is Map && json['v'] == 1 && json['seed'] is String ? fromB64u(json['seed'] as String) : null;
    if (s == null || s.length != 32) throw const FormatException('device key is malformed');
    return fromSeed(s);
  }

  static Future<DeviceKey> fromJsonText(String text) async {
    if (text.length > 1024) throw const FormatException('device key is malformed');
    return fromJson(jsonDecode(text));
  }

  @override
  String toString() => 'DeviceKey($memberId)';
}
