// This device's collaboration identity: its Ed25519 device key and, once it hosts, its TLS certificate, each made
// on first use and kept in app-private storage (the app support folder) through atomic writes.
//
// Assumption: the app has no platform secure storage yet (no keystore plugin), so the keys are plain files in the
// app support folder, which Android keeps private to the app and desktop systems keep under the user's profile.
// Moving them into the platform keystore is a later step. They are never logged or sent anywhere.
import 'dart:convert';
import 'dart:io';

import 'package:caw_collab/caw_collab.dart';
import 'package:path_provider/path_provider.dart';

import '../atomic_file.dart';

/// This device's keys for live collaboration.
class CollabIdentity {
  CollabIdentity._(this._dir, this.deviceKey);

  final Directory _dir;

  /// The device key: it signs every join, and its member id names this device in every session.
  final DeviceKey deviceKey;

  HostCertificate? _certificate;

  /// This device's member id.
  String get memberId => deviceKey.memberId;

  static final String _sep = Platform.pathSeparator;
  static File _keyFile(Directory d) => File('${d.path}${_sep}device_key.json');
  static File _certFile(Directory d) => File('${d.path}${_sep}host_certificate.json');

  /// Loads the identity from `collab/` in the app support folder (or [base] in tests), making the device key on
  /// first use. A stored key that can't be read is set aside as `.broken` and a new one made, so the device joins
  /// as a new member rather than not at all.
  static Future<CollabIdentity> open({Directory? base}) async {
    base ??= await getApplicationSupportDirectory();
    final dir = Directory('${base.path}${_sep}collab');
    await dir.create(recursive: true);
    final f = _keyFile(dir);
    DeviceKey? key;
    if (await f.exists()) {
      try {
        key = await DeviceKey.fromJsonText(await f.readAsString());
      } on Object {
        await _setAside(f);
      }
    }
    if (key == null) {
      key = await DeviceKey.generate();
      await writeFileAtomically(f, jsonEncode(key.toJson()));
    }
    return CollabIdentity._(dir, key);
  }

  /// The certificate this device hosts with, made on first use and the same at every later run, so members'
  /// pins keep matching. With [scope] (1 to 40 of `a-z0-9-`; the setting "a new host key per network and policy"),
  /// one of its own for that scope, kept as `host_certificate_<scope>.json`; at most [maxScopes] are kept, the least
  /// recently used deleted first.
  Future<HostCertificate> hostCertificate({String? scope}) async {
    if (scope != null) return _scoped(scope);
    final have = _certificate;
    if (have != null) return have;
    return _certificate = await _load(_certFile(_dir));
  }

  static const maxScopes = 16;
  static final _scope = RegExp(r'^[a-z0-9-]{1,40}$');

  Future<HostCertificate> _scoped(String scope) async {
    if (!_scope.hasMatch(scope)) throw ArgumentError.value(scope, 'scope');
    final f = File('${_dir.path}${_sep}host_certificate_$scope.json');
    final cert = await _load(f);
    try {
      await f.setLastModified(DateTime.now());
      final all = [
        for (final e in _dir.listSync())
          if (e is File && RegExp(r'host_certificate_[a-z0-9-]+\.json$').hasMatch(e.path)) e,
      ]..sort((a, b) => b.lastModifiedSync().compareTo(a.lastModifiedSync()));
      for (final old in all.skip(maxScopes)) {
        old.deleteSync();
      }
    } on FileSystemException {
      // Pruned at the next use.
    }
    return cert;
  }

  Future<HostCertificate> _load(File f) async {
    HostCertificate? cert;
    if (await f.exists()) {
      try {
        final text = await f.readAsString();
        if (text.length <= 16384) cert = HostCertificate.fromJson(jsonDecode(text));
      } on Object {
        cert = null;
      }
      if (cert == null) await _setAside(f);
    }
    if (cert == null) {
      cert = HostCertificate.generate();
      await writeFileAtomically(f, jsonEncode(cert.toJson()));
    }
    return cert;
  }

  static Future<void> _setAside(File f) async {
    try {
      await f.rename('${f.path}.broken');
    } on Object {
      await f.delete();
    }
  }
}
