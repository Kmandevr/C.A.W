// A SyncClient's connection over the in-memory network (MemoryNetwork), for tests and simulations.
import '../host/memory_transport.dart';
import '../host/messages.dart';
import 'sync_client.dart';

/// One connection from [client] to the host behind [net]; [open] makes it and starts the client's hello.
class MemoryClientLink implements MemoryEndpoint, ClientTransport {
  MemoryClientLink._(this.net, this.client);
  final MemoryNetwork net;
  final SyncClient client;
  late final String conn;

  /// Opens a connection from [address] and hands it to [client], which sends its hello.
  static MemoryClientLink open(MemoryNetwork net, SyncClient client, {String address = '10.0.0.1', String? identity}) {
    final l = MemoryClientLink._(net, client);
    l.conn = net.open(l, address: address, identity: identity);
    client.connect(l);
    return l;
  }

  @override
  void onMessage(HostMessage message) => client.receive(message, this);

  @override
  void onClose(String reason) => client.closed(this, reason);

  @override
  void send(ClientMessage message) => net.post(conn, message);

  @override
  void close() => net.hangUp(conn);
}
