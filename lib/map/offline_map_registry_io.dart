import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

Future<File> _file() async {
  final directory = await getApplicationSupportDirectory();
  return File(p.join(directory.path, 'offline_map_regions.json'));
}

/// Ids of the offline regions whose download finished.
Future<Set<int>> readCompletedOfflineRegions() async {
  final file = await _file();
  if (!await file.exists()) return {};
  try {
    final decoded = jsonDecode(await file.readAsString());
    return {
      for (final id in (decoded as Map)['completed'] as List)
        if (id is int) id,
    };
  } on FormatException {
    return {};
  }
}

Future<void> writeCompletedOfflineRegions(Set<int> ids) async {
  final file = await _file();
  await file.parent.create(recursive: true);
  final temporary = File(
    '${file.path}.${DateTime.now().microsecondsSinceEpoch}.tmp',
  );
  await temporary.writeAsString(
    jsonEncode({
      'version': 1,
      'completed': [...ids],
    }),
    flush: true,
  );
  await temporary.rename(file.path);
}
