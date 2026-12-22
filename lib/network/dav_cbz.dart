import 'dart:io';
import 'package:archive/archive_io.dart';
import 'package:path/path.dart' as p;

/// Run in a worker isolate. Never use archive member paths on disk.
String extractDavPages((String, String) paths) {
  final input = InputFileStream(paths.$1);
  try {
    final archive = ZipDecoder().decodeStream(input);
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
    String? cover;
    for (final (i, page) in pages.indexed) {
      if (page.size <= 0 ||
          page.size > 48 * 1024 * 1024 ||
          page.size > remaining) {
        throw 'CBZ 图片大小异常';
      }
      final bytes = page.content;
      if (bytes.length != page.size || getCrc32(bytes) != page.crc32) {
        throw 'CBZ 图片校验失败';
      }
      remaining -= page.size;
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
