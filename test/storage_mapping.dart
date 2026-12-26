import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/open.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:venera/network/library_connection.dart';
import 'package:venera/network/library_offline.dart';
import 'package:venera/network/offline_layout.dart';
import 'package:venera/network/storage_mapping.dart';

class Fake extends LibraryConnection {
  Fake() : super({'serverId': 'test'}) {
    storageIndex = true;
  }
  bool fail = false;
  bool moved = false;
  @override
  Future<List<({String name, bool directory})>> storageList(String path) async {
    if (moved && path == 'books') return [];
    throw 'offline';
  }

  final calls = <String>[];
  @override
  Future<List<Map>> storageMetadata(String folder) async {
    if (fail) throw 'offline';
    assert(folder == 'books/Books');
    return [
      {'name': '2.cbz', 'sizeBytes': 2, 'tag': 'f9a3b4be411e35d5', 'number': 2},
      {'name': '10.cbz', 'sizeBytes': 3, 'number': 10},
      {'name': '11.cbz', 'sizeBytes': 6},
      {'name': '12.cbz', 'sizeBytes': 5},
    ];
  }

  @override
  Future<String?> storageHash(String path, int size) async {
    calls.add(path);
    assert(path == 'books/Books/2.cbz' || path == 'books/Books/12.cbz');
    return sha256.convert([1, 2]).toString();
  }
}

Future<void> main() async {
  if (Platform.isWindows) {
    open.overrideFor(
      OperatingSystem.windows,
      () => DynamicLibrary.open('winsqlite3.dll'),
    );
  }
  final db = sqlite3.openInMemory();
  final root = await Directory.systemTemp.createTemp('mapping-');
  try {
    final server = Fake();
    final store = MappingStore(db);
    final map = StorageMapping('test', 'books', root.path);
    store.save(map);
    assert(MappingStore(db).resolve('test', 'books/Books')?.local == root.path);
    assert(
      store.resolve('test', 'books2') == null &&
          store.resolve('other', 'books') == null,
    );
    try {
      store.save(StorageMapping('test', 'books/Books', root.path));
      throw StateError('overlap');
    } on String catch (_) {}
    try {
      await map.directory('books/../bad', create: true);
      throw StateError('escape');
    } on String catch (_) {}
    final dir = await map.directory('books/Books', create: true);
    File f(String name) => File(p.join(dir.path, name));
    // Intentionally not ZIP files. A scan must not attempt to unpack them.
    f('old.cbz').writeAsBytesSync([1, 2]);
    f('10.cbz').writeAsBytesSync([1, 2, 3]);
    f('11.cbz').writeAsBytesSync([4]);
    f('different.cbz').writeAsBytesSync([1, 2, 3, 4, 5]);
    f('empty.cbz').createSync();
    f('.13.cbz.partial').createSync();
    f('13.cbz').writeAsBytesSync([6]);
    f('.venera-chapters.json').writeAsStringSync(
      jsonEncode({
        'version': 1,
        'chapters': {
          'f9a3b4be411e35d5': {'name': 'old.cbz', 'number': 2},
        },
      }),
    );
    f('cover.jpg').writeAsBytesSync([7]);
    String snapshot() => jsonEncode({
      for (final e in dir.listSync().whereType<File>())
        e.path: e.readAsBytesSync(),
    });
    final before = snapshot();
    MappingScanner scan() =>
        MappingScanner(server, map, check: () {}, status: (_) {});
    final scanner = scan();
    final result = await scanner.scan().single;
    assert(result.cover == 'cover.jpg' && result.base == dir.path);
    assert(
      scanner.skipped == 2 && scanner.conflicts == 1 && scanner.errors == 0,
    );
    assert(
      server.calls.length == 2 && !server.calls.contains('books/Books/10.cbz'),
    );
    assert(result.chapters.length == 4);
    final saved = result.chapters.where((e) => e.matched).toList();
    assert(saved.length == 2 && saved.first.file == f('old.cbz').path);
    assert(saved.first.key == offlineChapterId('books/Books/2.cbz'));
    assert(saved.last.key == offlineChapterId('books/Books/10.cbz'));
    final id = offlineSeriesId('test', 'files:books/Books');
    final tags = <String, String>{};
    final detail = await server.storageDetail('books/Books', {
      'books': 'Books',
    }, tags: tags);
    assert(detail.books.first.id == 'books/Books/2.cbz');
    final tag = storageIdentity(true, 'books/Books', '2.cbz', tags['2.cbz']);
    assert(tag != null && tag == saved.first.identity);
    final episodes = ['ep1', 'ep5'];
    store.identify(id, saved.first.key, 'test', result.folder, tag);
    final secondDevice = MappingStore(db);
    final matches = secondDevice.sourceCopies(
      'test',
      'source',
      '测试42',
      episodes,
    );
    assert(matches.length == 1 && matches['ep5']?.chapter == saved.first.key);
    assert(
      secondDevice.sourceCopies('other', 'source', '测试42', episodes).isEmpty,
    );
    assert(
      secondDevice.sourceCopies('test', 'other', '测试42', episodes).isEmpty,
    );
    assert(
      secondDevice.sourceCopies('test', 'source', '测试43', episodes).isEmpty,
    );
    assert(
      secondDevice
              .sourceCopies(
                'test',
                'source',
                '测试42',
                episodes.reversed.toList(),
              )['ep5']
              ?.series ==
          id,
    );
    secondDevice.clear(id, saved.first.key);
    assert(
      secondDevice.sourceCopies('test', 'source', '测试42', episodes).isEmpty,
    );
    assert(secondDevice.syncIdentities(id, 'test', result));
    assert(!secondDevice.syncIdentities(id, 'test', result));
    assert(
      secondDevice
              .sourceCopies('test', 'source', '测试42', episodes)['ep5']
              ?.series ==
          id,
    );
    assert(storageIdentity(true, 'books/Books', '02.cbz', null) == null);
    final jm = storageIdentity(true, 'books/JM123-test', '02.cbz', null);
    store.identify('jm', 'second', 'test', 'books/JM123-test', jm);
    assert(
      store.sourceCopies('test', 'jm', '123', episodes)['ep5']?.chapter ==
          'second',
    );
    assert(store.sourceCopies('test', 'jm', '12', episodes).isEmpty);
    store.clear('jm');
    assert(store.sourceCopies('test', 'jm', '123', episodes).isEmpty);
    store.identify(
      'dav',
      'last',
      'test',
      'dav',
      storageIdentity(false, 'dav', 'title.cbz', 'e45fdb3b2ff41f5b'),
    );
    assert(
      store.sourceCopies('test', 'dav', 'id', episodes)['ep5']?.chapter ==
          'last',
    );
    store.clear('dav');
    store.track(id, 'test', result.folder, result.base);
    for (final ch in result.chapters) {
      store.assign(id, ch.key, ch.file);
    }
    assert(
      store.tracked(map)['books/Books'] == id && store.protects(root.path),
    );
    assert(store.files(id)[saved.first.key] == saved.first.file);
    assert((await scan().scan().single).chapters.first.key == saved.first.key);
    final layout = OfflineLayout.mapped(dir, id);
    try {
      await layout.target('new', '10');
      throw StateError('overwrite');
    } on String catch (_) {}
    assert((await layout.target('new', '14')).path == f('14.cbz').path);
    server.fail = true;
    final failed = scan();
    assert(await failed.scan().isEmpty && failed.errors == 1);
    server.moved = true;
    final moved = await scan().scan().single;
    assert(
      moved.chapters.length == 4 && moved.chapters.every((e) => !e.matched),
    );
    store.clear(id, saved.first.key);
    assert(store.files(id).length == 3);
    store.clear(id);
    store.unlink(map);
    assert(store.files(id).isEmpty && store.list('test').isEmpty);
    assert(before == snapshot());
    print('storage mapping OK');
  } finally {
    db.dispose();
    await root.delete(recursive: true);
  }
}
