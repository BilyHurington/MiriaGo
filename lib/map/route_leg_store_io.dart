import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

const routeLegStoreSupported = true;

Future<File> _file() async {
  final directory = await getApplicationSupportDirectory();
  return File(p.join(directory.path, 'route_legs.json'));
}

Future<String?> readRouteLegs() async {
  final file = await _file();
  if (!await file.exists()) return null;
  return file.readAsString();
}

/// Written to a temporary file first, so an interrupted write never leaves a
/// half-written cache.
Future<void> writeRouteLegs(String contents) async {
  final file = await _file();
  await file.parent.create(recursive: true);
  final temporary = File(
    '${file.path}.${DateTime.now().microsecondsSinceEpoch}.tmp',
  );
  await temporary.writeAsString(contents, flush: true);
  await temporary.rename(file.path);
}

Future<void> deleteRouteLegs() async {
  final file = await _file();
  if (await file.exists()) await file.delete();
}

Future<int> routeLegsByteCount() async {
  final file = await _file();
  return await file.exists() ? file.length() : 0;
}
