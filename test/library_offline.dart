import 'dart:io';
import 'dart:typed_data';
import 'dart:convert';
import 'package:venera/network/library_connection.dart';
import 'package:venera/network/library_models.dart';
import 'package:venera/network/library_offline.dart';

void check(bool ok, String label) {
  if (!ok) throw StateError(label);
  print('PASS $label');
}

class Mock extends LibraryConnection {
  Mock() : super({'serverId': 'bridge:one'});
  final pages = <int>[];
  bool stop = true;
  bool corrupt = false;
  @override
  Future<Uint8List> bookPage(String bookId, int page) async {
    pages.add(page);
    if (stop && page == 2) throw 'interrupted';
    if (corrupt) return Uint8List.fromList(utf8.encode('<html>Login</html>'));
    return base64Decode(
      'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+/aN8AAAAASUVORK5CYII=',
    );
  }

  @override
  Future<Uint8List> seriesThumbnail(String id) async => throw 'unavailable';
}

LibraryBook book(String id, int n) => LibraryBook.fromJson({
  'id': id,
  'name': 'chapter $n',
  'number': n,
  'media': {'pagesCount': 3},
});
Future<void> main() async {
  final server = Mock();
  final id = offlineSeriesId(server.cacheScope, 'a');
  server.data['url'] = 'https://second.invalid';
  check(
    offlineSeriesId(server.cacheScope, 'a') == id &&
        offlineSeriesId('bridge:other', 'a') != id,
    'same server survives URL change, different libraries isolated',
  );
  final dir = await Directory.systemTemp.createTemp('library-offline-');
  try {
    final item = book('../../book/5', 5);
    final task = OfflineChapter(dir, item);
    Future<void> run() =>
        task.save(server, check: () {}, threads: () => 1, progress: (_, _) {});
    try {
      await run();
    } catch (_) {}
    check(
      !task.dest.existsSync() && task.stage.listSync().length == 1,
      'partial chapter is hidden',
    );
    server.stop = false;
    await run();
    check(
      server.pages.join(',') == '1,2,2,3' &&
          task.dest.listSync().length == 3 &&
          task.dest.parent.path == dir.path,
      'resume without refetching page one and isolate paths',
    );
    await run();
    check(server.pages.length == 4, 'skip complete chapter on replay');
    final cover = await task.cover(server, 'a');
    check(
      cover.startsWith('cover.') && File('${dir.path}/$cover').existsSync(),
      'offline fallback artwork',
    );
    final b1 = book('b1', 1);
    final catalog = offlineChapters([b1, item], {task.key: 'old'}, {
      task.key,
      offlineChapterId(b1.id),
    });
    check(
      catalog.keys.last == task.key && catalog.length == 2,
      'merge partial chapters in library order',
    );
    server.corrupt = true;
    final bad = OfflineChapter(dir, b1);
    var failed = false;
    try {
      await bad.save(
        server,
        check: () {},
        threads: () => 2,
        progress: (_, _) {},
      );
    } catch (_) {
      failed = true;
    }
    check(
      failed && !bad.dest.existsSync(),
      'reject HTML masquerading as images',
    );
  } finally {
    await dir.delete(recursive: true);
  }
}
