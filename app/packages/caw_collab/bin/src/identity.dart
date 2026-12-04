// The host's network identity on disk: its P-256 TLS key and self-signed certificate (a HostCertificate as JSON),
// made on first run and reused after, so members' pinned fingerprints keep working across restarts.
import 'dart:convert';
import 'dart:io';

import 'package:caw_collab/caw_collab.dart';

import 'config.dart';

/// The most bytes an identity file may hold.
const maxIdentityBytes = 8 * 1024;

/// Loads the host identity at [path], or makes one and stores it there (readable by its owner only where the
/// platform has such modes). Throws [ConfigError] when the file is unreadable or not an identity: it is never
/// replaced, since that would change what members pinned.
HostCertificate loadOrCreateIdentity(String path) {
  final f = File(path);
  if (f.existsSync()) {
    try {
      if (f.lengthSync() > maxIdentityBytes) throw const FormatException('too large');
      return HostCertificate.fromJson(jsonDecode(f.readAsStringSync()));
    } on FormatException {
      throw ConfigError('the identity file $path is not a host identity; fix or remove it (members pin the old one)');
    } on FileSystemException catch (e) {
      throw ConfigError('the identity file $path can\'t be read: ${e.osError?.message ?? e.message}');
    }
  }
  final cert = HostCertificate.generate();
  try {
    f.parent.createSync(recursive: true);
    final tmp = File('$path.tmp')..writeAsStringSync(jsonEncode(cert.toJson()), flush: true);
    if (!Platform.isWindows) Process.runSync('chmod', ['600', tmp.path]);
    tmp.renameSync(path);
  } on FileSystemException catch (e) {
    throw ConfigError('the identity file $path can\'t be written: ${e.osError?.message ?? e.message}');
  }
  return cert;
}

/// The network transport for [options]: a TLS WebSocket listener on its bind address and port, presenting the
/// identity from [HostOptions.identityFile].
NetHost netTransport(HostOptions options) =>
    NetHost(certificate: loadOrCreateIdentity(options.identityFile), address: options.bind, requestedPort: options.port);
