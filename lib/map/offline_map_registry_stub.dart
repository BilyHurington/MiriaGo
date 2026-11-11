typedef OfflineMapRegistry = ({Set<int> completed, String? tileTemplate});

Future<OfflineMapRegistry> readOfflineMapRegistry() async =>
    (completed: <int>{}, tileTemplate: null);

Future<void> writeOfflineMapRegistry(OfflineMapRegistry registry) async {}
