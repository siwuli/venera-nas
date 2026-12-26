import 'dart:convert';
import 'dart:io';
import 'package:path/path.dart' as path;
import 'package:venera/network/cbz_stream.dart';
import 'package:venera/network/library_offline.dart';
import 'package:venera/network/offline_layout.dart';

// Simulate an Android document provider returning an error from close(2)
// after every write succeeded. Reopening by path must use the real file.
class _FailingCloseFile implements File {
  final File file;
  final bool corrupt;
  int closes = 0;
  _FailingCloseFile(this.file, {this.corrupt = false});
  @override
  String get path => file.path;
  @override
  Future<bool> exists() => file.exists();
  @override
  Future<File> create({bool recursive = false, bool exclusive = false}) async {
    await file.create(recursive: recursive, exclusive: exclusive);
    return this;
  }

  @override
  Future<FileSystemEntity> delete({bool recursive = false}) =>
      file.delete(recursive: recursive);
  @override
  Future<RandomAccessFile> open({FileMode mode = FileMode.read}) async =>
      _FailingCloseHandle(this, await file.open(mode: mode));
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FailingCloseHandle implements RandomAccessFile {
  final _FailingCloseFile owner;
  final RandomAccessFile handle;
  _FailingCloseHandle(this.owner, this.handle);
  @override
  Future<RandomAccessFile> writeFrom(
    List<int> buffer, [
    int start = 0,
    int? end,
  ]) => handle.writeFrom(buffer, start, end);
  @override
  Future<void> close() async {
    owner.closes++;
    await handle.close();
    if (owner.corrupt) {
      final bytes = await owner.file.readAsBytes();
      bytes[100] ^= 1;
      await owner.file.writeAsBytes(bytes);
    }
    throw FileSystemException('Failed to perform the operation.', owner.path);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void check(bool ok, String message) {
  if (!ok) throw StateError(message);
  print('PASS $message');
}

Future<void> main(List<String> args) async {
  final root = await Directory.systemTemp.createTemp('cbz-recovery-');
  try {
    final base = await Directory(path.join(root.path, '漫画')).create();
    const id = 'test-series';
    final layout = await OfflineLayout.source(base, id);
    final first = offlineChapterId('first');
    final last = offlineChapterId('last');
    final book = await layout.target(first, '第01话');
    final partial = File(path.join(base.path, '.第01话.cbz.partial'));
    if (args.isNotEmpty) {
      final index = jsonDecode(
        await File(path.join(args.first, OfflineLayout.marker)).readAsString(),
      );
      final key = (index['files'] as Map).keys.single as String;
      final existing = await OfflineLayout.lookup(
        args.first,
        index['series'],
        key,
      );
      check(
        existing != null &&
            path.basename(existing.path) == path.basename(book.path),
        'real device manifest locates the pending chapter',
      );
      await File(path.join(args.first, '第01话.cbz')).copy(book.path);
      await File(path.join(args.first, '.第01话.cbz.partial')).copy(partial.path);
      final bytes = await book.length();
      check(
        await chapterPacked(book, pages: 38, cacheRoot: root.path) &&
            !partial.existsSync() &&
            book.lengthSync() == bytes,
        'recover real device archive with 38 pages',
      );
      check(
        (await offlineImages(book, root.path)).length == 38,
        'read all pages from recovered copy',
      );
      await book.delete();
    }
    final image = List<int>.generate(700000, (index) => index % 256);
    Stream<List<int>> archive() => cbz(Stream.value(('00001.png', image)));
    Stream<List<int>> interrupted() async* {
      yield image;
      throw const FileSystemException('write error');
    }

    final reference = File(path.join(root.path, 'reference'));
    await archive().pipe(reference.openWrite());
    final provider = _FailingCloseFile(book);
    await publishDocument(provider, archive());
    check(
      provider.closes == 1 &&
          !partial.existsSync() &&
          (await offlineImages(book, root.path)).length == 1,
      'close error after full write: verify and publish without retrying close',
    );
    await book.delete();
    await publishDocument(
      _FailingCloseFile(book),
      reference.openRead(),
      compareWith: reference,
    );
    check(
      !partial.existsSync() && book.lengthSync() == reference.lengthSync(),
      'direct verification handles close failure',
    );
    await book.delete();
    try {
      await publishDocument(
        _FailingCloseFile(book, corrupt: true),
        reference.openRead(),
        compareWith: reference,
      );
      throw StateError('corruption accepted');
    } on String catch (e) {
      check(
        e.contains('校验失败') && partial.existsSync(),
        'direct verification detects same-size corruption',
      );
    }
    await removeArchive(book);
    final broken = _FailingCloseFile(book, corrupt: true);
    try {
      await publishDocument(broken, archive());
      throw StateError('accepted damaged CBZ after close failed');
    } on String catch (error) {
      check(
        error.contains('校验失败') &&
            broken.closes == 1 &&
            partial.existsSync() &&
            book.existsSync(),
        'same-size corruption after close error stays pending',
      );
    }
    check(
      !await chapterPacked(book, pages: 1),
      'corrupted file requires repacking',
    );
    try {
      await publishDocument(_FailingCloseFile(book), interrupted());
      throw StateError('accepted incomplete write after close failed');
    } on String catch (error) {
      check(
        error.contains('write error') &&
            !book.existsSync() &&
            !partial.existsSync(),
        'close error does not mask a write failure',
      );
    }

    try {
      await publishDocument(book, interrupted());
      throw StateError('did not report the write failure');
    } on String catch (error) {
      check(
        error.contains('写入 CBZ') && !book.existsSync() && !partial.existsSync(),
        'failed write cleans partial data and reports the failing step',
      );
    }
    await partial.writeAsString('第01话.cbz');
    await book.create();
    check(
      !await chapterPacked(book, pages: 1) && !book.existsSync(),
      'empty interrupted file can be retried',
    );
    await publishDocument(book, archive());
    check(
      !await partial.exists() && (await book.length()) > image.length,
      'stream, close and verify document',
    );
    await partial.writeAsString('第01话.cbz');
    try {
      await chapterPacked(book, pages: 2);
      throw StateError('did not detect changed catalog');
    } on String catch (error) {
      check(
        error.contains('已保留文件') && book.existsSync() && partial.existsSync(),
        'changed page count preserves a valid archive',
      );
    }
    check(
      await chapterPacked(book, pages: 1) && !await partial.exists(),
      'completed write interrupted before marker cleanup',
    );
    final extra = await layout.target(last, '第02话');
    await publishDocument(extra, archive());
    final marker = File(path.join(base.path, '.第02话.cbz.partial'));
    await marker.writeAsString('第02话.cbz');
    final bytes = await extra.readAsBytes();
    bytes[100] ^= 1;
    await extra.writeAsBytes(bytes);
    check(
      !await chapterPacked(extra, pages: 1) && !await extra.exists(),
      'CRC mismatch cannot publish',
    );
    await extra.writeAsBytes(bytes.take(2500).toList());
    await marker.writeAsString('第02话.cbz');
    check(
      !await chapterPacked(extra, pages: 1) && !await extra.exists(),
      'truncated ZIP cannot publish',
    );
    final foreign = await File(
      path.join(base.path, '外部.cbz'),
    ).writeAsString('keep');
    final stage = await Directory(
      path.join(base.path, '.partial-$last-1'),
    ).create();
    final packedPages = await Directory(path.join(base.path, last)).create();
    await publishDocument(extra, archive());
    await marker.writeAsBytes(utf8.encode('第02话.cbz'));
    await OfflineLayout.discardUnpublished(
      base.path,
      id,
      {first, last},
      {first},
    );
    check(
      !extra.existsSync() &&
          !marker.existsSync() &&
          !stage.existsSync() &&
          !packedPages.existsSync() &&
          book.existsSync(),
      'cancel drops unpublished chapter and both image directories',
    );
    await publishDocument(extra, archive());
    await OfflineLayout.removeSeries(
      base.path,
      id,
      [last],
      '',
      onlySelected: true,
    );
    check(
      book.existsSync() &&
          !extra.existsSync() &&
          (await OfflineLayout.lookup(base.path, id, first))?.path == book.path,
      'cancel before registration preserves unrelated indexed chapters',
    );
    await publishDocument(extra, archive());
    await OfflineLayout.removeSeries(base.path, id, [first], 'cover.jpg');
    check(
      !extra.existsSync() && !book.existsSync() && foreign.existsSync(),
      'series removal includes last unregistered CBZ and preserves unrelated files',
    );
  } finally {
    await root.delete(recursive: true);
  }
}
