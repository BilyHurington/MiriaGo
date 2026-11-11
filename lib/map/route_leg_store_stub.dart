// The desktop app and the web build do not cache walking routes.
const routeLegStoreSupported = false;

Future<String?> readRouteLegs() async => null;

Future<void> writeRouteLegs(String contents) async {}

Future<void> deleteRouteLegs() async {}

Future<int> routeLegsByteCount() async => 0;
