import 'dart:typed_data';

/// Enforce the actual streamed size, even when the server uses chunking
/// or reports the compressed size in Content-Length.
Future<Uint8List> readLibraryBytes(
  Stream<List<int>> source,
  int maximum,
) async {
  final builder = BytesBuilder(copy: false);
  await for (final chunk in source.timeout(const Duration(seconds: 45))) {
    if (chunk.length > maximum - builder.length) throw '服务器返回的数据过大';
    builder.add(chunk);
  }
  return builder.takeBytes();
}
