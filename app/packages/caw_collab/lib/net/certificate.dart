// The host's TLS identity: a P-256 key and a self-signed certificate made on first run, its SHA-256 fingerprint
// (what members pin), its storable form and the dart:io SecurityContext that serves it.
//
// Fact (checked 2026-12-03 with the Dart 3.13.5 SDK): dart:io's TLS (BoringSSL) completes a handshake with a
// P-256 ECDSA certificate but not with an Ed25519 one, so the host's TLS key is P-256 while device keys are Ed25519.
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:caw_services/sha256.dart';
import 'package:pointycastle/api.dart' show PrivateKeyParameter;
import 'package:pointycastle/digests/sha256.dart';
import 'package:pointycastle/ecc/api.dart';
import 'package:pointycastle/ecc/curves/secp256r1.dart';
import 'package:pointycastle/macs/hmac.dart';
import 'package:pointycastle/signers/ecdsa_signer.dart';

import 'der.dart';

const _ecdsaWithSha256 = '1.2.840.10045.4.3.2';
const _ecPublicKey = '1.2.840.10045.2.1';
const _prime256v1 = '1.2.840.10045.3.1.7';
const _commonName = '2.5.4.3';

/// The SHA-256 of a certificate's DER bytes, as 64 lowercase hex digits: what a member pins.
String certificateFingerprint(List<int> der) => sha256Hex(der);

/// A host's key and self-signed certificate. [toJson] holds the private key: store it only in app-private storage
/// and never log it.
class HostCertificate {
  HostCertificate._(this._d, this.der) : fingerprint = certificateFingerprint(der);

  final BigInt _d;

  /// The certificate's DER bytes.
  final Uint8List der;

  /// [certificateFingerprint] of [der].
  final String fingerprint;

  static final _curve = ECCurve_secp256r1();

  /// A new key from a secure random source and a certificate for it, valid from a day ago with no end (RFC 5280's
  /// 9999-12-31): members pin the certificate itself, so its dates and name carry no trust.
  static HostCertificate generate({Random? random, DateTime? now}) {
    final r = random ?? Random.secure();
    final n = _curve.n;
    BigInt d;
    do {
      d = bytesBigInt(List.generate(32, (_) => r.nextInt(256)));
    } while (d == BigInt.zero || d >= n);
    final serial = Uint8List.fromList(List.generate(16, (_) => r.nextInt(256)));
    serial[0] = (serial[0] & 0x7f) | 0x01;
    final from = (now ?? DateTime.now()).toUtc().subtract(const Duration(days: 1));
    return HostCertificate._(d, _certificate(d, bytesBigInt(serial), from));
  }

  static Uint8List _point(BigInt d) => (_curve.G * d)!.getEncoded(false);

  static Uint8List _certificate(BigInt d, BigInt serial, DateTime from) {
    final alg = derSequence([derOid(_ecdsaWithSha256)]);
    final name = derSequence([derSet([derSequence([derOid(_commonName), derUtf8String('C.A.W session host')])])]);
    final spki = derSequence([derSequence([derOid(_ecPublicKey), derOid(_prime256v1)]), derBitString(_point(d))]);
    final tbs = derSequence([
      derExplicit(0, derInteger(BigInt.two)),
      derInteger(serial),
      alg,
      name,
      derSequence([derTime(from), derTime(DateTime.utc(9999, 12, 31, 23, 59, 59))]),
      name,
      spki,
    ]);
    final signer = ECDSASigner(SHA256Digest(), HMac(SHA256Digest(), 64))
      ..init(true, PrivateKeyParameter<ECPrivateKey>(ECPrivateKey(d, _curve)));
    final sig = signer.generateSignature(tbs) as ECSignature;
    return derSequence([tbs, alg, derBitString(derSequence([derInteger(sig.r), derInteger(sig.s)]))]);
  }

  /// The certificate as PEM.
  String get certificatePem => pem('CERTIFICATE', der);

  /// The private key as a SEC1 PEM (RFC 5915).
  String get _keyPem => pem('EC PRIVATE KEY', derSequence([
        derInteger(BigInt.one),
        derOctetString(fixedBytes(_d, 32)),
        derExplicit(0, derOid(_prime256v1)),
        derExplicit(1, derBitString(_point(_d))),
      ]));

  /// A server context that presents this certificate, TLS 1.3 only.
  SecurityContext serverContext() => SecurityContext(withTrustedRoots: false)
    ..minimumTlsProtocolVersion = TlsProtocolVersion.tls1_3
    ..useCertificateChainBytes(certificatePem.codeUnits)
    ..usePrivateKeyBytes(_keyPem.codeUnits);

  /// The stored form: `{"v":1,"key":<base64url scalar>,"cert":<base64url DER>}`. It holds the private key.
  Map<String, Object?> toJson() => {'v': 1, 'key': b64u(fixedBytes(_d, 32)), 'cert': b64u(der)};

  /// Reads the stored form back, checking that the key is in range and is the one the certificate names; throws
  /// [FormatException] otherwise.
  static HostCertificate fromJson(Object? json) {
    if (json is! Map || json['v'] != 1 || json['key'] is! String || json['cert'] is! String) {
      throw const FormatException('host certificate is malformed');
    }
    final k = fromB64u(json['key'] as String), c = fromB64u(json['cert'] as String);
    if (k == null || k.length != 32 || c == null || c.length > 4096) throw const FormatException('host certificate is malformed');
    final d = bytesBigInt(k);
    if (d == BigInt.zero || d >= _curve.n) throw const FormatException('host key is out of range');
    if (!_contains(c, derBitString(_point(d)))) throw const FormatException('host key does not match its certificate');
    return HostCertificate._(d, c);
  }

  static bool _contains(List<int> hay, List<int> needle) {
    outer:
    for (var i = 0; i + needle.length <= hay.length; i++) {
      for (var j = 0; j < needle.length; j++) {
        if (hay[i + j] != needle[j]) continue outer;
      }
      return true;
    }
    return false;
  }
}
