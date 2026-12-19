import 'dart:convert';
import 'dart:typed_data';

// STORE entries: a single page and the central directory are kept in memory.
final _crcTable = List<int>.generate(256, (n) {
  for (int i = 0; i < 8; i++) {
    n = (n >>> 1) ^ ((n & 1) == 1 ? 0xedb88320 : 0);
  }
  return n;
});
int _crc(List<int> data) {
  int n = 0xffffffff;
  for (final b in data) {
    n = (n >>> 8) ^ _crcTable[(n ^ b) & 255];
  }
  return n ^ 0xffffffff;
}

class _Record {
  final b = BytesBuilder(copy: false);
  void short(int n) =>
      b.add((ByteData(2)..setUint16(0, n, Endian.little)).buffer.asUint8List());
  void word(int n) =>
      b.add((ByteData(4)..setUint32(0, n, Endian.little)).buffer.asUint8List());
}

Stream<List<int>> cbz(Stream<(String, List<int>)> entries) async* {
  int offset = 0, count = 0;
  final index = _Record();
  await for (final (file, bytes) in entries) {
    final name = utf8.encode(file);
    // ZIP32 must also fit the central directory and the end record. Check
    // before computing the CRC or writing an entry that cannot be published.
    final size =
        offset +
        30 +
        name.length +
        bytes.length +
        index.b.length +
        46 +
        name.length +
        22;
    if (bytes.isEmpty ||
        name.isEmpty ||
        name.length > 65535 ||
        ++count >= 65535 ||
        size >= 0xffffffff) {
      throw '章节为空或超过 ZIP32 限制';
    }
    final crc = _crc(bytes);
    final header = _Record()..word(0x04034b50);
    index
      ..word(0x02014b50)
      ..short(20);
    for (final r in [header, index]) {
      r
        ..short(20)
        ..short(0x800)
        ..short(0)
        ..short(0)
        ..short(33)
        ..word(crc)
        ..word(bytes.length)
        ..word(bytes.length)
        ..short(name.length)
        ..short(0);
    }
    index
      ..short(0)
      ..short(0)
      ..short(0)
      ..word(0)
      ..word(offset);
    index.b.add(name);
    header.b.add(name);
    offset += header.b.length + bytes.length;
    yield header.b.takeBytes();
    yield bytes;
  }
  if (count == 0) throw '章节为空或超过 ZIP32 限制';
  final end = _Record()
    ..word(0x06054b50)
    ..short(0)
    ..short(0)
    ..short(count)
    ..short(count)
    ..word(index.b.length)
    ..word(offset)
    ..short(0);
  yield index.b.takeBytes();
  yield end.b.takeBytes();
}
