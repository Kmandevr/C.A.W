// caw_host: the standalone session host. Runs the configured collaboration sessions from a config file and flags
// until SIGINT or SIGTERM, then shuts down cleanly. `run` is the whole program, callable from tests.
import 'dart:async';
import 'dart:io';

import 'package:caw_collab/caw_collab.dart';

import 'src/config.dart';
import 'src/identity.dart';
import 'src/server.dart';

/// This program's version (the caw_collab package's).
const hostVersion = '0.1.0';

/// Exit codes: done, a failure while running, and a bad command line or config.
const exitOk = 0, exitFailed = 1, exitBadConfig = 2;

Future<void> main(List<String> args) async => exit(await run(args));

/// Runs the host with [args] and returns its exit code.
///
/// [transport] makes the transport that carries members' connections from the options; by default a [NetHost]
/// (TLS WebSocket) presenting the host identity stored at `identity` (made on first run).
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
  final log = HostLog(o);
  final CawHost host;
  try {
    host = await CawHost.open(options, (transport ?? netTransport)(options), log, passwordCheck: passwordCheck);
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
    if (options.invite) _printInvites(host, options, e);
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

/// Prints a fresh invite link per session to [err] (not the JSON log, which never holds a secret). The link carries
/// the host's certificate fingerprint, so the invited device pins it.
///
/// Nobody is at a headless host to answer a knock, so a device that knocks with one of these links is admitted at
/// once: the operator who printed the link chose to give it to that person. A knock with any other invite (a member's)
/// is not answered here and expires.
void _printInvites(CawHost host, HostOptions options, StringSink err) {
  final net = host.transport;
  if (net is! NetHost) {
    err.writeln('caw_host: invites need the network transport');
    return;
  }
  final operatorInvites = <String>{};
  net.onKnock = (k) {
    if (operatorInvites.contains(k.inviteHash)) net.admit(k.id);
  };
  for (final id in host.sessions.keys) {
    final link = InviteLink.create(
        addresses: [options.advertise ?? options.bind], port: net.port, sessionId: id, fingerprint: net.certificate.fingerprint);
    if (host.sessions[id]!.addInvite(link.secretHash)) {
      operatorInvites.add(link.secretHash);
      err.writeln('caw_host: invite for session $id (a bearer credential: share it only with the person invited): ${link.encode()}');
    } else {
      err.writeln('caw_host: no invite could be made for session $id (too many live invites)');
    }
  }
}
