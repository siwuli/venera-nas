import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';
import 'package:path/path.dart' as p;
import 'dav_cbz.dart';
import 'library_connection.dart';
import 'library_models.dart';
import 'offline_layout.dart';

const _maxFile = 1024 * 1024 * 1024;

// Coalesce small TLS reads before crossing the Android document provider.
// Backpressure bounds memory even when the card is slower than the network.
Stream<Uint8List> _blocks(Stream<List<int>> input) async* {
  const size = 512 * 1024;
  var block = Uint8List(size);
  var used = 0;
  await for (final bytes in input) {
    var pos = 0;
    while (pos < bytes.length) {
      final n = (bytes.length - pos).clamp(0, size - used);
      block.setRange(used, used + n, bytes, pos);
      pos += n;
      used += n;
      if (used == size) {
        yield block;
        block = Uint8List(size);
        used = 0;
      }
    }
  }
  if (used > 0) yield Uint8List.sublistView(block, 0, used);
}

/// A paused transfer consists of one byte prefix and its representation
/// validator. Never join ranges from different versions of a book.
class OriginalArchive {
  final Directory stage;
  final LibraryBook book;
  OriginalArchive(this.stage, this.book);
  File get file => File(p.join(stage.path, 'original.part'));
  File get _meta => File(p.join(stage.path, 'response.json'));

  Future<void> fetch(
    LibraryConnection server, {
    required void Function() check,
    required void Function(int saved, int total, int delta) progress,
    File? document,
    Future<void> Function()? beforePublish,
    void Function(int, int)? onVerify,
  }) async {
    check();
    if (book.sizeBytes > _maxFile) throw '原文件超过 1 GiB';
    for (final path in [stage.path, file.path, _meta.path]) {
      if (await FileSystemEntity.isLink(path)) throw '下载缓存路径异常';
    }
    await stage.create(recursive: true);
    final key = jsonEncode([
      server.cacheScope,
      book.id,
      book.storagePath,
      book.revision,
      book.sizeBytes,
    ]);
    var start = 0;
    String? tag;
    int? priorTotal;
    if (await _meta.exists() && await file.exists()) {
      try {
        final saved = jsonDecode(await _meta.readAsString());
        if (saved is Map && saved['key'] == key) {
          final validator = saved['etag'];
          if (validator is String &&
              RegExp(r'^"[^"\r\n]+"$').hasMatch(validator)) {
            tag = validator;
          }
          if (saved['total'] is int) priorTotal = saved['total'];
          if (tag != null || book.revision.isNotEmpty) {
            start = await file.length();
          }
        }
      } on FormatException {
        // Interrupted while saving headers: request the whole file.
      }
    }
    // A pause may happen between transfer and publication (e.g. TF card
    // unavailable). Revalidate a complete prefix with a single byte.
    if (start > (priorTotal ?? _maxFile)) start = 0;
    if (start > 0 && start == priorTotal) start--;
    check();
    try {
      for (;;) {
        final res = await server.originalResponse(book, {
          'Accept-Encoding': 'identity',
          if (start > 0) 'Range': 'bytes=$start-',
          if (start > 0 && tag != null) 'If-Range': tag,
        });
        final code = res.statusCode;
        if (code == 416 && start > 0) {
          await res.listen(null).cancel();
          start = 0;
          check();
          continue;
        }
        var total = res.contentLength;
        final etag = res.headers.value('etag');
        try {
          check();
          if (code == 403 || code == 401) throw '没有原文件下载权限（$code），请检查账号或令牌';
          if (code == 404) throw '找不到原始 CBZ，请刷新目录后重试';
          if (code == 206) {
            final range = RegExp(
              r'^bytes (\d+)-(\d+)/(\d+)$',
            ).firstMatch(res.headers.value('content-range') ?? '');
            if (start == 0 ||
                range == null ||
                int.parse(range[1]!) != start ||
                (tag != null && etag != tag)) {
              throw '续传响应不匹配，已停止合并';
            }
            total = int.parse(range[3]!);
            if (int.parse(range[2]!) != total - 1 ||
                total <= start ||
                (priorTotal != null && total != priorTotal) ||
                (res.contentLength >= 0 &&
                    res.contentLength != total - start)) {
              throw '原文件大小或续传范围已变化';
            }
          } else if (code == 200) {
            start =
                0; // Changed validator, or server does not implement ranges.
          } else {
            throw '原文件下载失败（$code）';
          }
          if (total < 0 && book.sizeBytes > 0) total = book.sizeBytes;
          if (total == 0 || total > _maxFile) throw '原文件为空或超过 1 GiB';
          if (book.sizeBytes > 0 && total != book.sizeBytes) {
            throw '原文件大小已变化，请刷新漫画库';
          }
          if (start == 0) await file.writeAsBytes([]);
          await _meta.writeAsString(
            jsonEncode({
              'key': key,
              'etag': etag,
              if (total > 0) 'total': total,
            }),
            flush: true,
          );
        } catch (_) {
          await res.listen(null).cancel();
          rethrow;
        }
        var consumed = false;
        Stream<List<int>> receive() async* {
          var saved = start;
          progress(document == null ? saved : 0, total, 0);
          if (document != null && start > 0) {
            var copied = 0;
            await for (final b in _blocks(file.openRead(0, start))) {
              check();
              yield b;
              copied += b.length;
              progress(copied, total, 0);
            }
          }
          final out = await file.open(mode: FileMode.writeOnlyAppend);
          try {
            if (await out.length() != start) {
              await out.truncate(start);
              await out.setPosition(start);
            }
            consumed = true;
            final stream = res.timeout(const Duration(seconds: 45));
            await for (final bytes
                in document == null ? stream : _blocks(stream)) {
              check();
              saved += bytes.length;
              if (saved > _maxFile || (total > 0 && saved > total)) {
                throw '原文件超出预期长度';
              }
              await out.writeFrom(bytes);
              if (document != null) yield bytes;
              progress(saved, total, bytes.length);
            }
          } finally {
            await out.close();
          }
          check();
          if (saved == 0 || (total > 0 && total != saved)) throw '传输中断，请继续下载';
          await beforePublish?.call();
          check();
        }

        try {
          if (document == null) {
            await receive().drain<void>();
          } else {
            await publishDocument(
              document,
              receive(),
              compareWith: file,
              onVerify: onVerify,
            );
          }
        } finally {
          if (!consumed) await res.listen(null).cancel();
        }
        return;
      }
    } on TimeoutException {
      throw '原文件下载超时，请继续下载';
    } on IOException catch (e) {
      if (e is FileSystemException) rethrow;
      throw '原文件传输中断，请检查连接后继续';
    }
  }

  Future<({String ext, List<int> bytes})?> inspect(bool cover) async {
    final path = file.path;
    final pages = book.pages;
    try {
      return await Isolate.run(() => inspectOriginal(path, pages, cover));
    } catch (_) {
      // Never resume from a prefix known to contain a damaged archive.
      if (await _meta.exists()) await _meta.delete();
      rethrow;
    }
  }

  Future<void> publish(File output) async {
    if ((!documentPath(output.path) &&
            await FileSystemEntity.type(output.path, followLinks: false) !=
                FileSystemEntityType.notFound) ||
        await output.exists()) {
      throw '同名章节已存在';
    }
    if (documentPath(output.path)) {
      await publishDocument(
        output,
        _blocks(file.openRead()),
        compareWith: file,
      );
    } else {
      await file.rename(output.path);
    }
  }
}
