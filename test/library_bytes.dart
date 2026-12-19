import 'package:venera/network/library_bytes.dart';

Future<void> main() async {
  final data = await readLibraryBytes(
    Stream.fromIterable([
      [1, 2],
      [3],
    ]),
    3,
  );
  if (data.join(',') != '1,2,3') throw StateError('data mismatch');
  print('PASS exact byte limit');
  var closed = false;
  Stream<List<int>> source() async* {
    try {
      yield [1, 2];
      yield [3, 4];
      throw StateError('continued reading after limit');
    } finally {
      closed = true;
    }
  }

  try {
    await readLibraryBytes(source(), 3);
    throw StateError('size limit ignored');
  } on String {
    if (!closed) throw StateError('stream leaked');
    print('PASS oversized response cancels the stream immediately');
  }
}
