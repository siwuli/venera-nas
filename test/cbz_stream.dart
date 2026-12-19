import 'dart:collection';
import 'package:venera/network/cbz_stream.dart';

// Exercise the 4 GiB boundary without allocating or iterating through it.
class LargePage extends ListBase<int> {
  @override
  int get length => 0xffffffff - 80;
  @override
  set length(int _) => throw UnsupportedError('immutable');
  @override
  int operator [](int index) => throw StateError('read before size check');
  @override
  void operator []=(int index, int value) =>
      throw UnsupportedError('immutable');
}

Future<void> reject(List<(String, List<int>)> entries, String reason) async {
  try {
    await cbz(Stream.fromIterable(entries)).drain<void>();
  } on String catch (error) {
    if (!error.contains('ZIP32')) rethrow;
    print('PASS $reason');
    return;
  }
  throw StateError('accepted $reason');
}

Future<void> main() async {
  await reject([], 'no entries');
  await reject([
    ('', [1]),
  ], 'empty file name');
  await reject([('a.jpg', [])], 'empty page');
  await reject([
    ('a.jpg', LargePage()),
  ], 'central directory exceeds ZIP32 limit');
}
