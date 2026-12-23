import 'dart:io';
import 'package:archive/archive.dart';
import 'package:venera/network/nas_paths.dart';
import 'package:path/path.dart' as p;
import 'package:venera/network/offline_layout.dart';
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
  int active = 0, peak = 0;
  bool stop = true;
  bool corrupt = false;
  @override
  Future<Uint8List> bookPage(String bookId, int page) async {
    pages.add(page);
    active++;
    if (active > peak) peak = active;
    await Future<void>.delayed(const Duration(milliseconds: 5));
    active--;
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
    final series = LibrarySeries.fromJson({
      'id': 's',
      'name': '作品',
      'destination': {'root': 'shelf1', 'label': '长篇', 'path': '分类/作品'},
    });
    final layout = await OfflineLayout.open(dir.path, series, id);
    check(
      layout.relative == p.join('长篇', '分类', '作品'),
      'honor library label and nested NAS folders',
    );
    final output = await layout.target(task.key, '05.cbz');
    await saveOfflineArchive(task.dest, output, 3);
    final pages = await offlineImages(output, dir.path);
    check(
      p.basename(output.path) == '05.cbz' &&
          pages.length == 3 &&
          base64Encode(await pages.first.readAsBytes()) ==
              base64Encode(
                await File(p.join(task.dest.path, '1.png')).readAsBytes(),
              ),
      'round trip chapter CBZ and numbered images',
    );
    final second = await OfflineLayout.open(
      dir.path,
      series,
      id,
      existing: layout.relative,
    );
    final restored = await OfflineLayout.lookup(second.base.path, id, task.key);
    final other = await second.target('different', '05');
    check(
      restored?.path == output.path &&
          (await second.target(task.key, 'changed title')).path ==
              output.path &&
          p.basename(other.path) == '05 (2).cbz',
      'stable mapping and duplicate titles',
    );
    await packChapter(task.dest, other, 3);
    await restored!.delete();
    check(
      other.existsSync() && (await offlineImages(other, dir.path)).length == 3,
      'removing a chapter leaves its sibling readable',
    );
    await clearOfflineCache(dir.path);
    check(
      !pages.first.existsSync() &&
          (await offlineImages(other, dir.path)).length == 3,
      'regenerate pages from CBZ after cache cleanup',
    );
    final unsafe = await second.target('unsafe', r'../../..\evil:b.cbz');
    check(
      unsafe.parent.path == layout.base.path &&
          !p.basename(unsafe.path).contains(':'),
      'contain unsafe file names',
    );
    final third = await OfflineLayout.open(dir.path, series, 'another');
    check(
      third.relative != layout.relative && other.existsSync(),
      'same title from another server is isolated',
    );
    final personal = await File(
      p.join(layout.base.path, 'extra.txt'),
    ).writeAsString('keep');
    await OfflineLayout.removeSeries(layout.base.path, id, [
      task.key,
      'different',
    ], 'cover.jpg');
    check(
      !other.existsSync() && personal.existsSync(),
      'keep unrelated files when removing a whole series',
    );
    final direct = LibrarySeries.fromJson({
      'id': 's',
      'name': '作品',
      'offlineLabel': '个人收藏',
    });
    check(offlineFolders(direct).join('/') == '个人收藏/作品', 'direct Komga layout');
    final legacy = offlineSeriesId(server.cacheScope, 'legacy');
    final old = Directory(
      p.join(
        dir.path,
        legacy,
        task.stage.path.split(Platform.pathSeparator).last,
      ),
    );
    await old.create(recursive: true);
    final upgrade = await OfflineLayout.open(dir.path, series, legacy);
    check(
      upgrade.relative == legacy &&
          old.existsSync() &&
          await OfflineLayout.lookup(upgrade.base.path, legacy, task.key) ==
              null,
      'preserve legacy partial directories',
    );
    final large = LibraryBook.fromJson({
      'id': 'many',
      'name': '16',
      'media': {'pagesCount': 20},
    });
    final parallel = OfflineChapter(third.base, large);
    await parallel.save(
      server,
      check: () {},
      threads: () => 16,
      progress: (_, _) {},
    );
    check(
      server.peak == 16 && parallel.dest.listSync().length == 20,
      'use the configured 16 concurrent requests',
    );
    final sourceDir = await Directory(p.join(dir.path, 'source')).create();
    final owner = offlineSeriesId('source-1', 'comic');
    final local = await OfflineLayout.source(sourceDir, owner);
    final key = offlineChapterId('episode');
    final title = chapterStem('demo', 12, '01');
    final localBook = await local.target(key, title, prepared: true);
    await saveOfflineArchive(
      task.dest,
      localBook,
      3,
      info: (series: 'A & B', chapter: '01', number: 12),
    );
    final reopened = await OfflineLayout.source(sourceDir, owner);
    final target = await reopened.target(key, 'changed', prepared: true);
    final xml = utf8.decode(
      ZipDecoder()
          .decodeBytes(await target.readAsBytes())
          .findFile('ComicInfo.xml')!
          .content,
    );
    check(
      await chapterPacked(target) &&
          p.basename(target.path) == '01.cbz' &&
          (await offlineImages(target, dir.path)).length == 3 &&
          xml.contains('<Number>12</Number>') &&
          xml.contains('A &amp; B') &&
          (await OfflineLayout.lookup(sourceDir.path, owner, key))?.path ==
              target.path,
      'source to phone preserves CBZ name, ID and ComicInfo ordinal after restart',
    );
    check(
      chapterStem('demo', 5, '第180话.cbz') == '第180话' &&
          chapterStem('demo', 5, '../a:b') == '_a_b' &&
          chapterStem('jm', 5, 'other') == '05',
      'portable Bridge and local stems',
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
