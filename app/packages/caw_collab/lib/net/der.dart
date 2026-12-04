// The few DER (ASN.1) pieces the host's self-signed certificate and its private key need, and base64url and hex
// helpers for keys and fingerprints.
import 'dart:convert';
import 'dart:typed_data';

/// One DER element: [tag], then its length and [content].
Uint8List derTlv(int tag, List<int> content) {
  final n = content.length;
  final List<int> len;
  if (n < 0x80) {
    len = [n];
  } else {
    final b = <int>[];
    for (var v = n; v > 0; v >>= 8) {
      b.insert(0, v & 0xff);
    }
    len = [0x80 | b.length, ...b];
  }
  return Uint8List.fromList([tag, ...len, ...content]);
}

Uint8List derSequence(List<List<int>> items) => derTlv(0x30, [for (final i in items) ...i]);
Uint8List derSet(List<List<int>> items) => derTlv(0x31, [for (final i in items) ...i]);

/// An explicit context tag [n] around [inner].
Uint8List derExplicit(int n, List<int> inner) => derTlv(0xa0 | n, inner);

/// A non-negative INTEGER.
Uint8List derInteger(BigInt v) {
  if (v.isNegative) throw ArgumentError.value(v, 'v', 'negative');
  final bytes = bigIntBytes(v);
  return derTlv(0x02, bytes.isEmpty || bytes[0] & 0x80 != 0 ? [0, ...bytes] : bytes);
}

Uint8List derOid(String dotted) {
  final parts = [for (final p in dotted.split('.')) int.parse(p)];
  final out = <int>[parts[0] * 40 + parts[1]];
  for (final p in parts.skip(2)) {
    final b = <int>[p & 0x7f];
    for (var v = p >> 7; v > 0; v >>= 7) {
      b.insert(0, 0x80 | (v & 0x7f));
    }
    out.addAll(b);
  }
  return derTlv(0x06, out);
}

Uint8List derUtf8String(String s) => derTlv(0x0c, utf8.encode(s));
Uint8List derOctetString(List<int> b) => derTlv(0x04, b);

/// A BIT STRING of whole bytes.
Uint8List derBitString(List<int> b) => derTlv(0x03, [0, ...b]);

/// A time as UTCTime up to 2049 and GeneralizedTime from 2050, as RFC 5280 asks.
Uint8List derTime(DateTime t) {
  final u = t.toUtc();
  String two(int v) => v.toString().padLeft(2, '0');
  final rest = '${two(u.month)}${two(u.day)}${two(u.hour)}${two(u.minute)}${two(u.second)}Z';
  if (u.year >= 1950 && u.year < 2050) return derTlv(0x17, ascii.encode('${two(u.year % 100)}$rest'));
  return derTlv(0x18, ascii.encode('${u.year.toString().padLeft(4, '0')}$rest'));
}

/// [v]'s big-endian bytes, without leading zeros (empty for zero).
Uint8List bigIntBytes(BigInt v) {
  final out = <int>[];
  for (var x = v; x > BigInt.zero; x >>= 8) {
    out.insert(0, (x & BigInt.from(0xff)).toInt());
  }
  return Uint8List.fromList(out);
}

/// [b] as a non-negative big-endian number.
BigInt bytesBigInt(List<int> b) {
  var v = BigInt.zero;
  for (final x in b) {
    v = (v << 8) | BigInt.from(x);
  }
  return v;
}

/// [b] as exactly [n] big-endian bytes.
Uint8List fixedBytes(BigInt v, int n) {
  final b = bigIntBytes(v);
  if (b.length > n) throw ArgumentError('over $n bytes');
  return Uint8List(n)..setRange(n - b.length, n, b);
}

/// PEM armour around [der].
String pem(String label, List<int> der) {
  final b = base64.encode(der);
  final lines = [for (var i = 0; i < b.length; i += 64) b.substring(i, i + 64 > b.length ? b.length : i + 64)];
  return '-----BEGIN $label-----\n${lines.join('\n')}\n-----END $label-----\n';
}

/// Unpadded base64url.
String b64u(List<int> b) => base64Url.encode(b).replaceAll('=', '');

/// Unpadded (or padded) base64url to bytes, or null when [s] isn't base64url.
Uint8List? fromB64u(String s) {
  if (!RegExp(r'^[A-Za-z0-9_-]*={0,2}$').hasMatch(s)) return null;
  try {
    return base64Url.decode(base64Url.normalize(s));
  } on FormatException {
    return null;
  }
}

String hexOf(List<int> b) => [for (final x in b) x.toRadixString(16).padLeft(2, '0')].join();

Uint8List? fromHex(String s) {
  if (s.length.isOdd || !RegExp(r'^[0-9a-f]*$').hasMatch(s)) return null;
  return Uint8List.fromList([for (var i = 0; i < s.length; i += 2) int.parse(s.substring(i, i + 2), radix: 16)]);
}
