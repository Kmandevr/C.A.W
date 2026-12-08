// Writing caw-server's own files (the admin list, the AI connector's token, the host identity, settings and
// sessions) so that nobody else on the machine can read or redirect them: each write goes to a fresh, randomly named
// file created exclusively (it fails on anything already there, a planted symbolic link included), made
// owner-only (mode 600) before a byte is written, then renamed over the target, which replaces a link at that
// name instead of writing through it. The folder they live in is kept owner-only (mode 700) too.
import 'dart:io';
import 'dart:math';

final _random = Random.secure();

/// Whether the platform has POSIX file modes (everything but Windows, whose files take their folder's access list).
bool get _posix => !Platform.isWindows;

void _chmod(String mode, String path) {
  final r = Process.runSync('chmod', [mode, '--', path]);
  if (r.exitCode != 0) throw FileSystemException('chmod $mode failed: ${'${r.stderr}'.trim()}', path);
}

/// Creates [dir] (and its parents) when missing and, on POSIX, makes it owner-only (700). Throws
/// [FileSystemException] when it can't. (A folder that is itself a link is the operator's choice, and is kept.)
void ensurePrivateDir(String dir) {
  Directory(dir).createSync(recursive: true);
  if (_posix) _chmod('700', dir);
}

/// Replaces [path] with [text] atomically, readable by the server's user only, without following a symbolic link at
/// [path] or at the temporary name. A missing folder is made with [ensurePrivateDir]. Throws [FileSystemException].
void writePrivateFile(String path, String text) {
  final target = File(path);
  if (!target.parent.existsSync()) ensurePrivateDir(target.parent.path);
  final name = target.uri.pathSegments.last;
  final suffix = List.generate(8, (_) => _random.nextInt(256).toRadixString(16).padLeft(2, '0')).join();
  final tmp = File('${target.parent.path}${Platform.pathSeparator}.$name.$suffix.tmp');
  // Exclusive: fails when anything (a file, or a link to one) already has this name.
  tmp.createSync(exclusive: true);
  try {
    if (_posix) _chmod('600', tmp.path);
    if (FileSystemEntity.isLinkSync(tmp.path)) throw FileSystemException('the temporary file was replaced', tmp.path);
    final f = tmp.openSync(mode: FileMode.writeOnly);
    try {
      f.writeStringSync(text);
      f.flushSync();
    } finally {
      f.closeSync();
    }
    tmp.renameSync(path);
  } catch (_) {
    try {
      if (FileSystemEntity.typeSync(tmp.path, followLinks: false) != FileSystemEntityType.notFound) tmp.deleteSync();
    } on FileSystemException {
      // Best effort: the write failed for its own reason.
    }
    rethrow;
  }
}
