import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

Future<File> _file(String url) async {
  final directory = await getApplicationSupportDirectory();
  final name = sha1.convert(utf8.encode(url)).toString();
  return File(p.join(directory.path, 'map_styles', '$name.json'));
}

/// The last style downloaded from [url], for use without a connection.
Future<String?> readStoredMapStyle(String url) async {
  final file = await _file(url);
  if (!await file.exists()) return null;
  return file.readAsString();
}

Future<void> storeMapStyle(String url, String source) async {
  final file = await _file(url);
  await file.parent.create(recursive: true);
  final temporary = File(
    '${file.path}.${DateTime.now().microsecondsSinceEpoch}.tmp',
  );
  await temporary.writeAsString(source, flush: true);
  await temporary.rename(file.path);
}
