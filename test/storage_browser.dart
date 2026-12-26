import 'dart:io';
import 'dart:ffi';
import 'package:sqlite3/open.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:venera/network/library_connection.dart';
import 'package:venera/network/library_offline.dart';
import 'package:venera/network/storage_mapping.dart';
import 'package:venera/network/storage_browser.dart';

class Library extends LibraryConnection {
  Library() : super({'serverId': 'test'}) {
    originalFile = true;
    storageIndex = true;
  }
  final calls = <String>[];
  bool offline = false;
  @override
  Future<Map<String, String>> libraries() async {
    calls.add('roots');
    return {'books': '长篇', 'extra': '短篇'};
  }

  @override
  Future<List<({String name, bool directory})>> storageList(String path) async {
    calls.add(path);
    if (offline) throw 'offline';
    return [
      (name: '10.cbz', directory: false),
      (name: '2.cbz', directory: false),
      (name: 'a', directory: true),
      (name: 'other.png', directory: false),
    ];
  }

  @override
  Future<List<Map>> storageMetadata(String folder) async {
    calls.add('index $folder');
    return [
      for (final n in [1, 2, 3]) {'name': '$n.cbz', 'sizeBytes': 1},
    ];
  }
}

Future<void> main() async {
  final server = Library();
  final browser = StorageBrowser(server);
  await Future.wait([browser.list(''), browser.list('')]);
  assert(
    server.calls.length == 1 &&
        browser.cached('')!.entries.any((e) => e.label == '长篇'),
  );
  browser.folder = 'books';
  browser.filters['books'] = 'a';
  final files = await browser.list('books');
  assert(
    files.entries.length == 3 &&
        files.entries.first.directory &&
        files.entries[1].chapter == offlineChapterId('books/2.cbz'),
  );
  final reopened = StorageBrowser(server);
  assert(reopened.folder == 'books' && reopened.filters['books'] == 'a');
  assert(
    identical(files, await reopened.list('books')) && server.calls.length == 2,
  );
  await reopened.list('books', refresh: true);
  assert(server.calls.length == 3 && server.calls.last == 'books');
  server.offline = true;
  try {
    await browser.list('books', refresh: true);
    throw StateError('expected error');
  } on String catch (e) {
    assert(e == 'offline');
  }
  assert(browser.cached('books') != null);
  assert(StorageBrowser(Library()).cached('books') == null);
  server.data['serverId'] = 'different';
  assert(
    browser.cached('books') == null &&
        browser.folder == '' &&
        browser.filters.isEmpty,
  );
  server.data['serverId'] = 'test';
  server.offline = false;
  server.calls.clear();
  if (Platform.isWindows) {
    open.overrideFor(
      OperatingSystem.windows,
      () => DynamicLibrary.open('winsqlite3.dll'),
    );
  }
  final db = sqlite3.openInMemory();
  final dir = await Directory.systemTemp.createTemp('scan-test');
  try {
    final mapping = StorageMapping('test', 'books', dir.path);
    final store = MappingStore(db);
    for (final name in ['a', 'b']) {
      await Directory('${dir.path}/$name').create();
      await File('${dir.path}/$name/1.cbz').writeAsBytes([42]);
    }
    MappingScanner scan() => MappingScanner(
      server,
      mapping,
      check: () {},
      status: (_) {},
      checkpoints: store,
    );
    final first = scan();
    await for (final folder in first.scan()) {
      first.acknowledge(folder);
      break;
    }
    assert(server.calls.length == 1);
    final next = scan();
    await for (final folder in next.scan()) {
      next.acknowledge(folder);
    }
    assert(
      server.calls.toSet().length == 2 &&
          server.calls.length == 2 &&
          next.unchanged == 1,
    );
    await File('${dir.path}/a/2.cbz').writeAsBytes([21]);
    final changed = scan();
    final only = await changed.scan().single;
    assert(
      only.folder == 'books/a' &&
          only.chapters.length == 2 &&
          server.calls.length == 3,
    );
    changed.acknowledge(only);
    assert(await scan().scan().isEmpty && server.calls.length == 3);
    store.clear(offlineSeriesId('test', 'files:books/a'));
    assert((await scan().scan().single).folder == 'books/a');
    store.finishScan(mapping, success: false);
    assert(MappingStore(db).lastScan(mapping) == 0);
    print(
      'PASS listing cache, failures, scope, resume, incremental scan and invalidation',
    );
  } finally {
    db.dispose();
    await dir.delete(recursive: true);
  }
}
