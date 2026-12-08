// The dedicated server's library (caw-server's side and the app's): its settings, pairing and admins, the admin
// protocol's wire format, server side and device side, and the terminal QR code. Pure Dart; nothing in the app uses
// it yet.
library;

export 'server/admin_client.dart';
export 'server/admin_protocol.dart';
export 'server/admin_service.dart';
export 'server/pairing.dart';
export 'server/private_file.dart';
export 'server/qr.dart';
export 'server/server_settings.dart';
