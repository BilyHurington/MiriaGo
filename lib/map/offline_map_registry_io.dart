import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

typedef OfflineMapRegistry = ({Set<int> completed, String? tileTemplate});

Future<File> _file() async {
  final directory = await getApplicationSupportDirectory();
  return File(p.join(directory.path, 'offline_map_regions.json'));
}

/// The offline regions whose download finished, and the OpenFreeMap tile
/// template of the latest one. Unreadable contents count as empty.
Future<OfflineMapRegistry> readOfflineMapRegistry() async {
  try {
    final file = await _file();
    if (!await file.exists()) return (completed: <int>{}, tileTemplate: null);
    final decoded = jsonDecode(await file.readAsString()) as Map;
    final template = decoded['tileTemplate'];
    return (
      completed: {
        for (final id in decoded['completed'] as List)
          if (id is int) id,
      },
      tileTemplate: template is String ? template : null,
    );
  } on Object {
    return (completed: <int>{}, tileTemplate: null);
  }
}

Future<void> writeOfflineMapRegistry(OfflineMapRegistry registry) async {
  final file = await _file();
  await file.parent.create(recursive: true);
  final temporary = File(
    '${file.path}.${DateTime.now().microsecondsSinceEpoch}.tmp',
  );
  await temporary.writeAsString(
    jsonEncode({
      'version': 1,
      'completed': [...registry.completed],
      'tileTemplate': ?registry.tileTemplate,
    }),
    flush: true,
  );
  await temporary.rename(file.path);
}
