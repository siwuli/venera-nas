import 'dart:io';
import 'package:archive/archive_io.dart';
import 'package:path/path.dart' as p;

List<ArchiveFile> archivePages(Archive archive) {
  final extension = RegExp(
    r'\.(jpg|jpeg|png|webp|gif|avif|bmp)$',
    caseSensitive: false,
  );
  final pages = archive.files
      .where(
        (f) =>
            f.isFile &&
            !f.isSymbolicLink &&
            !f.name.startsWith('__MACOSX/') &&
            !p.basename(f.name).startsWith('.') &&
            extension.hasMatch(f.name),
      )
      .toList();
  if (pages.isEmpty || pages.length > 5000) throw 'CBZ 中没有图片或页数超过 5000';
  String sortKey(String name) =>
      name.replaceAllMapped(RegExp(r'\d+'), (m) => m[0]!.padLeft(12, '0'));
  pages.sort((a, b) => sortKey(a.name).compareTo(sortKey(b.name)));
  var remaining = 1024 * 1024 * 1024;
  for (final page in pages) {
    if (page.size <= 0 ||
        page.size > 48 * 1024 * 1024 ||
        page.size > remaining) {
      throw 'CBZ 图片大小异常';
    }
    remaining -= page.size;
  }
  return pages;
}

/// Only the ZIP directory and optional first page are needed for importing.
/// Preserve the original compression, names, ComicInfo and other members.
({String ext, List<int> bytes})? inspectOriginal(
  String path,
  int expected,
  bool cover,
) {
  final input = InputFileStream(path);
  try {
    final pages = archivePages(ZipDecoder().decodeStream(input));
    if (expected > 0 && pages.length != expected) {
      throw 'CBZ 页数与漫画库不一致，请刷新目录';
    }
    if (!cover) return null;
    final page = pages.first;
    final bytes = page.content;
    if (bytes.length != page.size || getCrc32(bytes) != page.crc32) {
      throw '封面校验失败';
    }
    return (ext: p.extension(page.name).toLowerCase(), bytes: bytes);
  } on String {
    rethrow;
  } catch (_) {
    throw '文件无法作为 CBZ 打开，请检查原文件';
  } finally {
    input.closeSync();
  }
}

/// Run in a worker isolate. Never use archive member paths on disk.
String extractDavPages((String, String) paths) {
  final input = InputFileStream(paths.$1);
  try {
    final pages = archivePages(ZipDecoder().decodeStream(input));
    String? cover;
    for (final (i, page) in pages.indexed) {
      final bytes = page.content;
      if (bytes.length != page.size || getCrc32(bytes) != page.crc32) {
        throw 'CBZ 图片校验失败';
      }
      final name =
          i.toString().padLeft(5, '0') + p.extension(page.name).toLowerCase();
      File(p.join(paths.$2, name)).writeAsBytesSync(bytes);
      cover ??= name;
      page.clear();
    }
    return cover!;
  } finally {
    input.closeSync();
  }
}
