// The seam between a session host and the transport that carries its members' connections (a network listener,
// or the in-memory network for tests), so the standalone host runs the same with either.
import 'host_core.dart';
import 'memory_transport.dart';

/// Carries members' connections to the hosts of one or more sessions.
///
/// The host program asks for each session's [outboxFor] before it builds that session's [HostCore], then
/// [attach]es the host so the transport routes the session's connections to it ([HostCore.connect],
/// [HostCore.receiveText], [HostCore.disconnect]). How a connection names its session is the transport's own
/// business. [start] begins accepting connections and [stop] ends them all.
abstract interface class HostTransport {
  /// A short description for the log (no secrets): its kind and where it listens.
  String get description;

  /// Where the host of [sessionId] sends its messages.
  HostOutbox outboxFor(String sessionId);

  /// Routes the connections of [sessionId] to [host] (a new or recovered one); null drops its connections.
  void attach(String sessionId, HostCore? host);

  Future<void> start();

  /// Closes every connection and stops accepting new ones.
  Future<void> stop();
}

/// A [HostTransport] over in-memory networks, one [MemoryNetwork] per session, for tests and simulations.
/// Messages move only when the test delivers them ([MemoryNetwork.settle]).
class MemoryHostTransport implements HostTransport {
  final _nets = <String, MemoryNetwork>{};

  /// The network that carries [sessionId]'s connections.
  MemoryNetwork network(String sessionId) => _nets.putIfAbsent(sessionId, MemoryNetwork.new);

  @override
  String get description => 'memory';

  @override
  HostOutbox outboxFor(String sessionId) => network(sessionId);

  @override
  void attach(String sessionId, HostCore? host) {
    final n = network(sessionId);
    if (host == null) {
      n.dropAll('host stopped');
    } else {
      n.attach(host);
    }
  }

  @override
  Future<void> start() async {}

  @override
  Future<void> stop() async {
    for (final n in _nets.values) {
      n.dropAll('host stopped');
    }
  }
}
