// caw-server: C.A.W's dedicated server. With no options it keeps a data folder, listens on every interface, opens
// its port on the router, prints a pairing code and QR code, serves its sessions and the admin protocol (and the AI
// connector when on) until SIGINT or SIGTERM, restarting in place when an admin asks; with --config it runs the
// sessions a config file names, as the earlier caw_host did. `run` is the whole program, callable from tests.
import 'dart:async';
import 'dart:io';

import 'package:caw_collab/caw_collab.dart';

import 'src/config.dart';
import 'src/control.dart';
import 'src/identity.dart';
import 'src/server.dart';

/// This program's version (the caw_collab package's).
const hostVersion = serverVersion;

/// Exit codes: done, a failure while running, and a bad command line or config.
const exitOk = 0, exitFailed = 1, exitBadConfig = 2;

Future<void> main(List<String> args) async => exit(await run(args));

/// Runs the server with [args] and returns its exit code.
///
/// [transport] (--config runs only) makes the transport that carries members' connections from the options; by
/// default a [NetHost] (TLS WebSocket) presenting the host identity stored at `identity` (made on first run).
/// [stop] ends the run as SIGINT or SIGTERM do; [onStarted] sees the host once every session is open, and
/// [onServer] the one-command server (again after each restart). [passwordIterations] is what new admin and session
/// passwords are hashed with (tests lower it).
Future<int> run(
  List<String> args, {
  HostTransport Function(HostOptions options)? transport,
  Future<void>? stop,
  void Function(CawHost host)? onStarted,
  void Function(CawServer server)? onServer,
  StringSink? out,
  StringSink? err,
  PasswordCheck passwordCheck = isolatePasswordCheck,
  int passwordIterations = PasswordHash.defaultIterations,
}) async {
  final o = out ?? stdout, e = err ?? stderr;
  final Invocation inv;
  try {
    inv = parseInvocation(args);
  } on ConfigError catch (x) {
    e.writeln('caw-server: $x');
    return exitBadConfig;
  }
  if (inv.help) {
    o.writeln(usage);
    return exitOk;
  }
  if (inv.version) {
    o.writeln('caw-server $hostVersion (session protocol $collabProtocol)');
    return exitOk;
  }
  if (inv.server case final server?) {
    return _runServer(server, o, e, stop, onStarted, onServer, passwordCheck, passwordIterations);
  }
  final options = inv.options!;
  final log = HostLog(o);
  final CawHost host;
  try {
    host = await CawHost.open(options, (transport ?? netTransport)(options), log, passwordCheck: passwordCheck);
  } on ConfigError catch (x) {
    e.writeln('caw-server: $x');
    return exitBadConfig;
  } on Object catch (x) {
    e.writeln('caw-server: could not open the sessions: $x');
    return exitFailed;
  }
  if (options.check) {
    await host.shutdown();
    e.writeln('caw-server: the config and ${options.sessions.length} session(s) are fine');
    return exitOk;
  }

  final (done, subs) = _stopSignals(stop);
  try {
    await host.start();
    if (options.invite) _printInvites(host, options, e);
    onStarted?.call(host);
    final why = await done.future;
    log.event('host_stopping', {'by': why});
    return exitOk;
  } on Object catch (x) {
    e.writeln('caw-server: the host failed: ${x.runtimeType}');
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
    err.writeln('caw-server: invites need the network transport');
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
      err.writeln('caw-server: invite for session $id (a bearer credential: share it only with the person invited): ${link.encode()}');
    } else {
      err.writeln('caw-server: no invite could be made for session $id (too many live invites)');
    }
  }
}

/// Completes with what stopped the run: SIGINT, SIGTERM or [stop].
(Completer<String>, List<StreamSubscription<ProcessSignal>>) _stopSignals(Future<void>? stop) {
  final done = Completer<String>();
  final subs = <StreamSubscription<ProcessSignal>>[];
  for (final signal in [ProcessSignal.sigint, ProcessSignal.sigterm]) {
    try {
      subs.add(signal.watch().listen((s) {
        if (!done.isCompleted) done.complete(s.toString());
      }));
    } on SignalException {
      // Windows can't watch SIGTERM; Ctrl+C (SIGINT) still stops the server there.
    }
  }
  stop?.then((_) {
    if (!done.isCompleted) done.complete('stop');
  });
  return (done, subs);
}

/// The one-command server: opens and starts it, and opens it again on each admin restart, until stopped.
Future<int> _runServer(ServerInvocation inv, StringSink out, StringSink err, Future<void>? stop, void Function(CawHost host)? onStarted,
    void Function(CawServer server)? onServer, PasswordCheck passwordCheck, int passwordIterations) async {
  final log = HostLog(out);
  final (done, subs) = _stopSignals(stop);
  var first = true;
  try {
    while (true) {
      final CawServer server;
      try {
        server = await CawServer.open(inv, log, err, passwordCheck: passwordCheck, passwordIterations: passwordIterations);
      } on ConfigError catch (x) {
        err.writeln('caw-server: $x');
        return exitBadConfig;
      } on Object catch (x) {
        err.writeln('caw-server: could not open the server: $x');
        return exitFailed;
      }
      if (inv.check) {
        await server.shutdown();
        err.writeln('caw-server: the settings and ${server.host.sessions.length} session(s) are fine');
        return exitOk;
      }
      try {
        await server.start(firstRun: first);
        first = false;
        onStarted?.call(server.host);
        onServer?.call(server);
        final why = await Future.any([done.future, server.restartRequested]);
        if (why == 'restart') {
          log.event('server_restarting');
          await server.shutdown();
          continue;
        }
        log.event('host_stopping', {'by': why});
        return exitOk;
      } on Object catch (x) {
        err.writeln('caw-server: the server failed: ${x.runtimeType}');
        return exitFailed;
      } finally {
        await server.shutdown();
      }
    }
  } finally {
    for (final s in subs) {
      await s.cancel();
    }
  }
}
