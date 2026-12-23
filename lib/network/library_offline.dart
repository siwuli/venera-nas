import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:venera/utils/file_type.dart';
import 'bridge_transfer.dart';
import 'library_connection.dart';
import 'library_models.dart';

String _key(List<String> parts) =>
    sha256.convert(utf8.encode(jsonEncode(parts))).toString();
String offlineSeriesId(String scope, String series) =>
    'offline-${_key([scope, series])}';
String offlineChapterId(String book) => 'book-${_key([book])}';

Map<String, String> offlineChapters(
  List<LibraryBook> catalog,
  Map<String, String> old,
  Set<String> saved,
) {
  final result = <String, String>{};
  for (final book in catalog) {
    final key = offlineChapterId(book.id);
    if (saved.contains(key)) result[key] = book.nameLabel;
  }
  for (final entry in old.entries) {
    if (saved.contains(entry.key)) {
      result.putIfAbsent(entry.key, () => entry.value);
    }
  }
  return result;
}

/// Files are staged beside the final chapter. Only a complete chapter is
/// renamed and published to the local database. Never trust server file names.
class OfflineChapter {
  final Directory base;
  final LibraryBook book;
  final Directory? staging;
  OfflineChapter(this.base, this.book, {this.staging});
  String get key => offlineChapterId(book.id);
  Directory get dest => Directory(p.join((staging ?? base).path, key));
  Directory get stage =>
      Directory(p.join((staging ?? base).path, '.partial-$key-${book.pages}'));

  Future<List<File>> _files(Directory dir) async {
    if (await FileSystemEntity.isLink(dir.path)) throw '本地章节路径无效';
    if (!await dir.exists()) return [];
    return await dir
        .list(followLinks: false)
        .where(
          (f) =>
              f is File &&
              RegExp(r'^\d+\.[a-zA-Z0-9]+$').hasMatch(p.basename(f.path)),
        )
        .cast<File>()
        .toList();
  }

  Future<Set<int>> _present(Directory dir) async {
    final saved = <int>{};
    for (final f in await _files(dir)) {
      final page = int.tryParse(p.basenameWithoutExtension(f.path));
      if (page == null || page < 1 || page > book.pages || !saved.add(page)) {
        throw '本地页码异常';
      }
      if (await f.length() == 0) saved.remove(page);
    }
    return saved;
  }

  Future<void> save(
    LibraryConnection server, {
    required void Function() check,
    required void Function(int pages, int bytes) progress,
    required int Function() threads,
  }) async {
    if (book.pages <= 0 || book.pages > 5000 || book.id.isEmpty) {
      throw '章节页数或编号无效';
    }
    if (await FileSystemEntity.isLink(base.path)) throw '本地目录无效';
    if (!await base.exists()) await base.create(recursive: true);
    await staging?.create(recursive: true);
    check();
    if (await dest.exists()) {
      if ((await _present(dest)).length != book.pages) {
        throw '本地章节不完整，请先移除该章再下载';
      }
      progress(book.pages, 0);
      return;
    }
    final saved = await _present(stage);
    await stage.create();
    check();
    progress(saved.length, 0);
    await relayPages(book.pages, threads, (i) async {
      check();
      final page = i + 1;
      if (saved.contains(page)) return;
      final bytes = await server.bookPage(book.id, page);
      check();
      final type = detectFileType(bytes);
      if (!type.mime.startsWith('image/') ||
          !RegExp(r'^\.[a-zA-Z0-9]+$').hasMatch(type.ext)) {
        throw '第 $page 页未返回有效图片';
      }
      final tmp = File(p.join(stage.path, '.$page.tmp'));
      if (await FileSystemEntity.isLink(tmp.path)) throw '临时文件无效';
      // Publish only closed page files. Avoid a separate storage sync for
      // every image on Android, which serializes concurrent page downloads.
      await tmp.writeAsBytes(bytes);
      check();
      await tmp.rename(p.join(stage.path, '$page${type.ext}'));
      saved.add(page);
      progress(saved.length, bytes.length);
    });
    check();
    if (saved.length != book.pages) throw '图片未收齐';
    await stage.rename(dest.path);
  }

  Future<String> cover(
    LibraryConnection server,
    String seriesId, {
    ({String ext, List<int> bytes})? original,
    bool storage = false,
  }) async {
    for (final ext in ['jpg', 'png', 'webp', 'jpeg', 'gif', 'avif', 'bmp']) {
      final file = File(p.join(base.path, 'cover.$ext'));
      if (!await FileSystemEntity.isLink(file.path) &&
          await file.exists() &&
          await file.length() > 0) {
        return p.basename(file.path);
      }
    }
    File? first;
    try {
      if (storage && !server.bridge) throw '使用原文件封面';
      final bytes =
          await (storage
                  ? server.storageCover(seriesId.substring('files:'.length))
                  : server.seriesThumbnail(seriesId))
              .timeout(const Duration(seconds: 8));
      final type = detectFileType(bytes);
      if (type.mime.startsWith('image/') &&
          RegExp(r'^\.[a-zA-Z0-9]+$').hasMatch(type.ext)) {
        final file = File(p.join(base.path, 'cover${type.ext}'));
        if (!await FileSystemEntity.isLink(file.path)) {
          await file.writeAsBytes(bytes, flush: true);
          return p.basename(file.path);
        }
      }
    } catch (_) {
      // Thumbnail permission and page permission may differ.
    }
    if (original != null) {
      final name = 'cover${original.ext}';
      final output = File(p.join(base.path, name));
      if (await FileSystemEntity.isLink(output.path)) throw '封面路径无效';
      await output.writeAsBytes(original.bytes, flush: true);
      return name;
    }
    first = (await _files(
      dest,
    )).firstWhere((f) => p.basenameWithoutExtension(f.path) == '1');
    final name = 'cover${p.extension(first.path)}';
    final output = p.join(base.path, name);
    if (await FileSystemEntity.isLink(output)) throw '封面路径无效';
    await File(output).writeAsBytes(await first.readAsBytes(), flush: true);
    return name;
  }
}
