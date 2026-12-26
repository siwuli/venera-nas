import 'dart:ffi';
import 'dart:io';
import 'package:sqlite3/open.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:venera/network/library_connection.dart';
import 'package:venera/network/storage_mapping.dart';
import 'package:path/path.dart' as p;

const count = 1567;
const root = 'android://CARD:漫画/venera';

class _Library extends LibraryConnection {
  _Library() : super({'serverId': 'test'});
  @override
  Future<List<Map>> storageMetadata(String folder) async {
    assert(folder == 'books/作品');
    return [
      for (var i = 1; i <= count; i++) {'name': '$i.cbz', 'sizeBytes': i * 100},
    ];
  }
}

class _Handle implements RandomAccessFile {
  static int closed = 0;
  final int size;
  _Handle(this.size);
  @override
  Future<int> length() async => size;
  @override
  Future<void> close() async {
    closed++;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('scan read CBZ data');
}

class _Document implements File {
  @override
  final String path;
  final bool listed;
  _Document(this.path, {this.listed = false});
  // Directory-query URIs on the reader report zero for every entry.
  @override
  Future<int> length() async => 0;
  @override
  Future<RandomAccessFile> open({FileMode mode = FileMode.read}) async {
    if (listed || mode != FileMode.read) {
      throw FileSystemException('bad handle');
    }
    return _Handle(int.parse(p.basenameWithoutExtension(path)) * 100);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('unexpected file operation');
}

class _Tree implements Directory {
  @override
  final String path;
  _Tree(this.path);
  @override
  Future<bool> exists() async => true;
  @override
  Stream<FileSystemEntity> list({
    bool recursive = false,
    bool followLinks = true,
  }) async* {
    if (p.basename(path) == '长篇') {
      yield _Tree(p.join(path, '作品'));
    } else {
      for (int i = 1; i <= count; i++) {
        yield _Document(p.join(path, '$i.cbz'), listed: true);
      }
    }
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('unexpected directory operation');
}

Future<void> main() async {
  if (Platform.isWindows) {
    open.overrideFor(
      OperatingSystem.windows,
      () => DynamicLibrary.open('winsqlite3.dll'),
    );
  }
  final db = sqlite3.openInMemory();
  try {
    final server = _Library();
    final store = MappingStore(db);
    const labels = {'books': '长篇', 'other': '短篇'};
    final plan = store.plan(server, labels, root);
    assert(plan.length == 2 && plan.every((m) => m.automatic));
    final auto = plan.first;
    assert(auto.local == p.join(root, '长篇') && auto.remote == 'books');
    assert(store.list(server.cacheScope).isEmpty);
    await IOOverrides.runZoned(
      () async {
        final scanner = MappingScanner(
          server,
          auto,
          check: () {},
          status: (_) {},
        );
        final folder = await scanner.scan().single;
        assert(
          folder.chapters.length == count &&
              folder.chapters.every((c) => c.matched),
        );
        assert(
          scanner.skipped == 0 && scanner.errors == 0 && scanner.hashes == 0,
        );
        assert(_Handle.closed == count);
        print(
          'auto: ${folder.chapters.length} matched, ${scanner.skipped} skipped',
        );
        store.save(StorageMapping('test', 'books', auto.local));
        final manual = store.plan(server, labels, root);
        assert(manual.length == 2 && !manual.first.automatic);
        final retry = MappingScanner(
          server,
          manual.first,
          check: () {},
          status: (_) {},
        );
        final again = await retry.scan(onlyFolder: 'books/作品').single;
        assert(
          again.chapters.length == count &&
              again.chapters.every((c) => c.matched),
        );
        assert(_Handle.closed == count * 2);
        print(
          'manual: ${again.chapters.length} matched, ${retry.skipped} skipped',
        );
      },
      createDirectory: _Tree.new,
      createFile: _Document.new,
    );
  } finally {
    db.dispose();
  }
}
