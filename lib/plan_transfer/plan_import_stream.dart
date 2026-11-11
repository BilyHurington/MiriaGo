import 'dart:typed_data';


/// Reads a whole plan file; packages of any size are accepted.
Future<Uint8List> readPlanImportStream(Stream<List<int>> stream) async {
  final bytes = BytesBuilder(copy: false);
  await for (final chunk in stream) {
    bytes.add(chunk);
  }
  return bytes.takeBytes();
}
