// caw_host: the earlier name of caw-server (bin/caw_server.dart), kept so scripts and `dart run caw_collab:caw_host`
// keep working; it runs caw-server with the same arguments. The released program is named caw-server.
import 'dart:io';

import 'caw_server.dart' as server;

export 'caw_server.dart' hide main;

Future<void> main(List<String> args) async => exit(await server.run(args));
