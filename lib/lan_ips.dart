// This device's local IPv4 addresses. Web has no access to them.
export 'lan_ips_stub.dart' if (dart.library.io) 'lan_ips_io.dart';
