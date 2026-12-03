// caw_host: the standalone session host. Runs the configured collaboration sessions from a config file and flags
// until SIGINT or SIGTERM, then shuts down cleanly. `run` is the whole program, callable from tests.
import 'dart:async';
import 'dart:io';

import 'package:caw_collab/caw_collab.dart';

import 'src/config.dart';
import 'src/server.dart';

/// This program's version (the caw_collab package's).
const hostVersion = '0.1.0';

/// Exit codes: done, a failure while running, and a bad command line or config.
const exitOk = 0, exitFailed = 1, exitBadConfig = 2;

Future<void> main(List<String> args) async => exit(await run(args));

/// Runs the host with [args] and returns its exit code.
///
/// [transport] makes the transport that carries members' connections from the options. This build has no network
/// listener of its own, so without one the host refuses to serve (`--check`, `--help` and `--version` still work).
/// [stop] ends the run as SIGINT or SIGTERM do; [onStarted] sees the host once every session is open.
Future<int> run(
  List<String> args, {
  HostTransport Function(HostOptions options)? transport,
  Future<void>? stop,
  void Function(CawHost host)? onStarted,
  StringSink? out,
  StringSink? err,
  PasswordCheck passwordCheck = isolatePasswordCheck,
}) async {
  final o = out ?? stdout, e = err ?? stderr;
  final Invocation inv;
  try {
    inv = parseInvocation(args);
  } on ConfigError catch (x) {
    e.writeln('caw_host: $x');
    return exitBadConfig;
  }
  if (inv.help) {
    o.writeln(usage);
    return exitOk;
  }
  if (inv.version) {
    o.writeln('caw_host $hostVersion (session protocol $collabProtocol)');
    return exitOk;
  }
  final options = inv.options!;
  if (transport == null && !options.check) {
    e.writeln('caw_host: this build has no network listener; run with --check to check a config and its sessions');
    return exitBadConfig;
  }
  final log = HostLog(o);
  final CawHost host;
  try {
    host = await CawHost.open(options, transport?.call(options) ?? MemoryHostTransport(), log, passwordCheck: passwordCheck);
  } on ConfigError catch (x) {
    e.writeln('caw_host: $x');
    return exitBadConfig;
  } on Object catch (x) {
    e.writeln('caw_host: could not open the sessions: $x');
    return exitFailed;
  }
  if (options.check) {
    await host.shutdown();
    e.writeln('caw_host: the config and ${options.sessions.length} session(s) are fine');
    return exitOk;
  }

  final done = Completer<String>();
  final subs = <StreamSubscription<ProcessSignal>>[];
  for (final signal in [ProcessSignal.sigint, ProcessSignal.sigterm]) {
    try {
      subs.add(signal.watch().listen((s) {
        if (!done.isCompleted) done.complete(s.toString());
      }));
    } on SignalException {
      // Windows can't watch SIGTERM; Ctrl+C (SIGINT) still stops the host there.
    }
  }
  stop?.then((_) {
    if (!done.isCompleted) done.complete('stop');
  });
  try {
    await host.start();
    onStarted?.call(host);
    final why = await done.future;
    log.event('host_stopping', {'by': why});
    return exitOk;
  } on Object catch (x) {
    e.writeln('caw_host: the host failed: ${x.runtimeType}');
    return exitFailed;
  } finally {
    for (final s in subs) {
      await s.cancel();
    }
    await host.shutdown();
  }
}
