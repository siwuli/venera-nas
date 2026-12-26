import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';
import 'package:archive/archive_io.dart';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:venera/foundation/json_store.dart';
import 'cbz_stream.dart';
import 'dav_cbz.dart';
import 'library_models.dart';
import 'nas_paths.dart';

String offlineFolderName(String raw) {
  var name = libraryFolder(raw, max: 180).replaceFirst(RegExp(r'[ .]+$'), '');
  if (RegExp(
    r'^(con|prn|aux|nul|com[1-9]|lpt[1-9])(\.|$)',
    caseSensitive: false,
  ).hasMatch(name)) {
    name = '_$name';
  }
  return name;
}

List<String> offlineFolders(LibrarySeries series) {
  final dest = series.destination;
  final raw = dest?['path']?.split('/') ?? [];
  final usable =
      raw.isNotEmpty &&
      raw.length <= 24 &&
      raw.every((s) => s.isNotEmpty && !s.startsWith('.') && !s.contains(r'\'));
  return [
    offlineFolderName(
      dest?['label'] ?? dest?['root'] ?? series.offlineLabel ?? '漫画库',
    ),
    if (usable)
      ...raw.map(offlineFolderName)
    else
      offlineFolderName(series.name),
  ];
}

// The Android picker returns a document tree. Native FileSystemEntity.type
// cannot see these paths, and the provider distinguishes types via listing.
bool documentPath(String path) => path.startsWith('android://');
Future<FileSystemEntityType> _kind(String path) async {
  if (!documentPath(path)) {
    return FileSystemEntity.type(path, followLinks: false);
  }
  if (!await File(path).exists()) return FileSystemEntityType.notFound;
  await for (final entry in Directory(
    p.dirname(path),
  ).list(followLinks: false)) {
    if (entry.path == path) {
      return entry is Directory
          ? FileSystemEntityType.directory
          : FileSystemEntityType.file;
    }
  }
  throw '无法确认所选目录中的文件';
}

Future<void> _ordinaryDirectory(Directory dir) async {
  final t = await _kind(dir.path);
  if (t == FileSystemEntityType.notFound) {
    await dir.create();
  } else if (t != FileSystemEntityType.directory) {
    throw '本地目录不安全或与文件同名';
  }
}

/// The manifest is local to one owned directory. It contains no URLs,
/// credentials or absolute paths. Database IDs remain stable across renames.
class OfflineLayout {
  final Directory base;
  final String relative;
  final String id;
  final Map<String, String> files;
  OfflineLayout._(this.base, this.relative, this.id, this.files);
  OfflineLayout.mapped(Directory base, String id)
    : this._(base, base.path, id, {});
  bool get mapped => documentPath(relative) || p.isAbsolute(relative);
  static const marker = '.venera-offline.json';
  static Future<Map<String, String>?> _read(String base, String id) async {
    final file = File(p.join(base, marker));
    if (!await file.exists() || await FileSystemEntity.isLink(file.path)) {
      return null;
    }
    Object? obj;
    try {
      obj = jsonDecode(utf8.decode(await file.readAsBytes()));
    } on FormatException {
      if (!documentPath(base)) rethrow;
      obj = jsonDecode(
        utf8.decode(await File('${file.path}.bak').readAsBytes()),
      );
    }
    if (obj is! Map || obj['series'] != id) return null;
    final files = Map<String, String>.from(obj['files']);
    for (final name in files.values) {
      if (name.startsWith('.') ||
          !name.toLowerCase().endsWith('.cbz') ||
          name.contains('/') ||
          name.contains(r'\') ||
          name.contains(':')) {
        throw '离线章节路径无效';
      }
    }
    return files;
  }

  Future<void> _commit() async {
    final file = File(p.join(base.path, marker));
    final data = jsonEncode({'series': id, 'files': files});
    if (!documentPath(file.path)) return writeSnapshot(file, data);
    // SAF can't replace an existing file by renaming a temporary snapshot.
    if (await file.exists()) {
      final old = await file.readAsBytes();
      try {
        jsonDecode(utf8.decode(old));
        await File('${file.path}.bak').writeAsBytes(old, flush: true);
      } on FormatException {
        // Keep the previous valid snapshot while restoring the primary.
      }
    }
    await file.writeAsBytes(utf8.encode(data), flush: true);
  }

  static Future<OfflineLayout> source(Directory base, String id) async {
    if (await _kind(base.path) != FileSystemEntityType.directory) {
      throw '本地漫画目录不可用';
    }
    final saved = await _read(base.path, id);
    if (saved == null && await File(p.join(base.path, marker)).exists()) {
      throw '本地目录已用于另一部漫画';
    }
    return OfflineLayout._(base, p.basename(base.path), id, saved ?? {});
  }

  static Future<OfflineLayout> open(
    String root,
    LibrarySeries series,
    String id, {
    String? existing,
  }) async {
    if (existing == null && RegExp(r'^offline-[a-f0-9]{64}$').hasMatch(id)) {
      final legacy = Directory(p.join(root, id));
      if (await _kind(legacy.path) == FileSystemEntityType.directory &&
          await legacy
              .list(followLinks: false)
              .any(
                (e) =>
                    e is Directory &&
                    RegExp(
                      r'^(?:\.partial-)?book-[a-f0-9]{64}(?:-\d+)?$',
                    ).hasMatch(p.basename(e.path)),
              )) {
        existing = id;
      }
    }
    final parts = existing == null ? offlineFolders(series) : p.split(existing);
    if (parts.isEmpty ||
        parts.any(
          (s) => s == '.' || s == '..' || s.isEmpty || p.isAbsolute(s),
        )) {
      throw '本地目录无效';
    }
    var parent = Directory(root);
    for (final component in parts.take(parts.length - 1)) {
      parent = Directory(p.join(parent.path, component));
      await _ordinaryDirectory(parent);
      if (await File(p.join(parent.path, marker)).exists()) {
        throw '本地上级目录已用于另一部漫画';
      }
    }
    for (var i = 1; i <= 999; i++) {
      final name = i == 1 ? parts.last : '${parts.last} ($i)';
      final dir = Directory(p.join(parent.path, name));
      final relative = p.joinAll([...parts.take(parts.length - 1), name]);
      final type = await _kind(dir.path);
      if (type == FileSystemEntityType.notFound) {
        await _ordinaryDirectory(dir);
        final layout = OfflineLayout._(dir, relative, id, {});
        await layout._commit();
        return layout;
      }
      if (type == FileSystemEntityType.directory) {
        final saved = await _read(dir.path, id);
        if (saved != null) return OfflineLayout._(dir, relative, id, saved);
        if (existing == id &&
            name == id &&
            RegExp(r'^offline-[a-f0-9]{64}$').hasMatch(id)) {
          final layout = OfflineLayout._(dir, relative, id, {});
          await layout._commit();
          return layout;
        }
      }
      if (existing != null) throw '本地目录标识不匹配，请检查保存位置';
    }
    throw '同名漫画文件夹过多';
  }

  static Future<File?> lookup(String base, String id, String key) async {
    final name = (await _read(base, id))?[key];
    if (name == null) return null;
    final f = File(p.join(base, name));
    if (await FileSystemEntity.isLink(f.path)) throw '无效的离线文件';
    return f;
  }

  /// Leave manually added files in place, even when removing a whole series.
  static Future<void> removeSeries(
    String base,
    String id,
    List<String> keys,
    String cover, {
    bool onlySelected = false,
  }) async {
    if (await _kind(base) != FileSystemEntityType.directory) return;
    final files = await _read(base, id);
    final legacy =
        p.basename(base) == id &&
        RegExp(r'^offline-[a-f0-9]{64}$').hasMatch(id);
    if (files == null && !legacy) return;
    final owned = {...keys, if (!onlySelected) ...?files?.keys};
    for (final key in owned) {
      final name = files?[key];
      if (name != null) {
        await removeArchive(File(p.join(base, name)));
      } else if (legacy && RegExp(r'^book-[a-f0-9]{64}$').hasMatch(key)) {
        final old = Directory(p.join(base, key));
        if (await _kind(old.path) == FileSystemEntityType.directory) {
          await old.delete(recursive: true);
        }
      }
    }
    await removeStaging(base, owned);
    if (onlySelected &&
        files != null &&
        files.keys.any((key) => !owned.contains(key))) {
      return;
    }
    for (final name in [
      if (RegExp(r'^cover\.[a-zA-Z0-9]+$').hasMatch(cover)) cover,
      if (files != null && documentPath(base)) '$marker.bak',
      if (files != null) marker,
    ]) {
      final file = File(p.join(base, name));
      if (await file.exists()) await file.delete();
    }
    final folder = Directory(base);
    if (await folder.list(followLinks: false).isEmpty) await folder.delete();
  }

  static Future<void> removeStaging(String base, Iterable<String> keys) async {
    final folder = Directory(base);
    if (!await folder.exists()) return;
    final owned = keys.toSet();
    final pattern = RegExp(r'^(?:\.partial-)?(book-[a-f0-9]{64})(?:-\d+)?$');
    await for (final entry in folder.list(followLinks: false)) {
      final match = pattern.firstMatch(p.basename(entry.path));
      if (entry is Directory && match != null && owned.contains(match[1])) {
        await entry.delete(recursive: true);
      }
    }
  }

  static Future<void> discardUnpublished(
    String base,
    String id,
    Set<String> pending,
    Set<String> keep,
  ) async {
    final files = await _read(base, id);
    if (files == null) return;
    final discard = pending.difference(keep).intersection(files.keys.toSet());
    for (final key in discard) {
      await removeArchive(File(p.join(base, files[key]!)));
    }
    await removeStaging(base, discard);
  }

  Future<File> target(
    String key,
    String title, {
    bool prepared = false,
    String? originalName,
  }) async {
    final saved = files[key];
    if (saved != null) {
      final file = File(p.join(base.path, saved));
      if (await FileSystemEntity.isLink(file.path)) throw '无效的离线文件';
      return file;
    }
    final portable =
        originalName != null &&
        !originalName.startsWith('.') &&
        originalName.toLowerCase().endsWith('.cbz') &&
        !RegExp(r'[/\\:*?"<>|\x00-\x1f]').hasMatch(originalName) &&
        !RegExp(
          r'^(con|prn|aux|nul|com[1-9]|lpt[1-9])(\.|$)',
          caseSensitive: false,
        ).hasMatch(originalName) &&
        utf8.encode(originalName).length <= 235;
    final stem = portable
        ? originalName.substring(0, originalName.length - 4)
        : prepared
        ? title
        : offlineFolderName(
            title.replaceFirst(RegExp(r'\.cbz$', caseSensitive: false), ''),
          );
    if (stem.isEmpty ||
        stem.startsWith('.') ||
        stem.contains('/') ||
        stem.contains(r'\') ||
        stem.contains(':')) {
      throw '章节名称无效';
    }
    final names = files.values.map((n) => n.toLowerCase()).toSet();
    for (var n = 1; n <= 999; n++) {
      final name = n == 1
          ? (portable ? originalName : '$stem.cbz')
          : '$stem ($n).cbz';
      final file = File(p.join(base.path, name));
      if (names.contains(name.toLowerCase()) ||
          await _kind(file.path) != FileSystemEntityType.notFound) {
        if (mapped) throw '映射目录已有同名文件，请先重新扫描并检查冲突';
        continue;
      }
      files[key] = name;
      if (!mapped) await _commit();
      return file;
    }
    throw '同名章节过多';
  }
}

typedef ArchiveInfo = ({String series, String chapter, int number});

Future<void> saveOfflineArchive(
  Directory pages,
  File output,
  int count, {
  ArchiveInfo? info,
}) {
  if (documentPath(output.path)) {
    return packChapter(pages, output, count, info: info);
  }
  return Isolate.run(() => packChapter(pages, output, count, info: info));
}

/// Convert a completed directory to an uncompressed ZIP without re-encoding images.
Future<void> packChapter(
  Directory pages,
  File output,
  int count, {
  ArchiveInfo? info,
}) async {
  final entries = <int, File>{};
  await for (final f in pages.list(followLinks: false)) {
    if (f is! File ||
        !RegExp(
          r'^\d+\.(jpg|jpeg|png|webp|gif|avif|bmp)$',
          caseSensitive: false,
        ).hasMatch(p.basename(f.path))) {
      throw '章节目录包含其他文件';
    }
    final number = int.parse(p.basenameWithoutExtension(f.path));
    if (number < 1 || number > count || entries.containsKey(number)) {
      throw '本地章节页码异常';
    }
    entries[number] = f;
  }
  if (entries.length != count) throw '章节图片未收齐';
  Stream<(String, List<int>)> images() async* {
    int size = 0;
    for (var i = 1; i <= count; i++) {
      final image = entries[i]!;
      final length = await image.length();
      if (length == 0 || length > 48 * 1024 * 1024) throw '图片大小异常';
      size += length;
      if (size > 1024 * 1024 * 1024) throw '离线章节超过 1 GiB';
      yield (
        '${i.toString().padLeft(5, '0')}${p.extension(image.path)}',
        await image.readAsBytes(),
      );
    }
    if (info != null) {
      String xml(String text) => const HtmlEscape().convert(
        text.replaceAll(RegExp(r'[\x00-\x1f]'), ' '),
      );
      yield (
        'ComicInfo.xml',
        utf8.encode(
          '<ComicInfo><Title>${xml(info.chapter)}</Title><Series>${xml(info.series)}</Series><Number>${info.number}</Number><PageCount>$count</PageCount></ComicInfo>',
        ),
      );
    }
  }

  if (await _kind(output.path) != FileSystemEntityType.notFound) {
    throw '同名章节已存在';
  }
  if (documentPath(output.path)) {
    await publishDocument(output, cbz(images()));
    return;
  }
  final temp = await output.parent.createTemp('.packing-');
  try {
    final next = File(p.join(temp.path, 'chapter.cbz'));
    await cbz(images()).pipe(next.openWrite());
    if (await _kind(output.path) != FileSystemEntityType.notFound) {
      throw '同名章节已存在';
    }
    await next.rename(output.path);
  } finally {
    await temp.delete(recursive: true);
  }
}

File _pending(File output) =>
    File(p.join(p.dirname(output.path), '.${p.basename(output.path)}.partial'));

Future<void> removeArchive(File output) async {
  final pending = _pending(output);
  if (await FileSystemEntity.isLink(output.path) ||
      await FileSystemEntity.isLink(pending.path)) {
    throw '离线文件为链接，已停止清理';
  }
  if (await output.exists()) await output.delete();
  if (await pending.exists() &&
      utf8.decode(await pending.readAsBytes()) == p.basename(output.path)) {
    await pending.delete();
  }
}

Stream<Uint8List> _documentBytes(File file, {bool allowEmpty = false}) async* {
  final handle = await file.open();
  try {
    var left = await handle.length();
    if (left == 0 && allowEmpty) return;
    if (left <= 0 || left > 1025 * 1024 * 1024) throw '离线文件大小异常';
    while (left > 0) {
      final chunk = await handle.read(left.clamp(1, 512 * 1024));
      if (chunk.isEmpty) throw '离线文件不完整';
      yield chunk;
      left -= chunk.length;
    }
  } finally {
    await handle.close();
  }
}

Future<void> _clearPending(File output, {bool verified = false}) async {
  try {
    final marker = _pending(output);
    if (await marker.exists()) await marker.delete();
  } on FileSystemException {
    // A verified chapter is readable even if a provider refuses to
    // remove the marker. Explicit deletion will retry both files.
    if (!verified && await _pending(output).exists()) throw '清除临时标记失败，请重试';
  }
}

// The original download is already in the resume cache. Compare every byte
// directly instead of computing two SHA-256 digests on the UI isolate.
Future<bool> _matchesOriginal(
  File original,
  File output,
  void Function(int, int)? progress,
) async {
  final source = await original.open();
  try {
    final length = await source.length();
    final buffer = Uint8List(512 * 1024);
    final words = Uint64List.view(buffer.buffer);
    var checked = 0;
    progress?.call(0, length);
    await for (final chunk in _documentBytes(output)) {
      if (checked + chunk.length > length) return false;
      var filled = 0;
      while (filled < chunk.length) {
        final read = await source.readInto(buffer, filled, chunk.length);
        if (read == 0) return false;
        filled += read;
      }
      var i = 0;
      if (chunk.offsetInBytes % 8 == 0) {
        final other = Uint64List.view(
          chunk.buffer,
          chunk.offsetInBytes,
          chunk.length ~/ 8,
        );
        for (var j = 0; j < other.length; j++) {
          if (words[j] != other[j]) return false;
        }
        i = other.length * 8;
      }
      for (; i < chunk.length; i++) {
        if (chunk[i] != buffer[i]) return false;
      }
      checked += chunk.length;
      progress?.call(checked, length);
    }
    return checked == length && length > 0;
  } finally {
    await source.close();
  }
}

Future<void> publishDocument(
  File output,
  Stream<List<int>> blocks, {
  File? compareWith,
  void Function(int, int)? onVerify,
}) async {
  final pending = _pending(output);
  if (await pending.exists() || await output.exists()) throw '离线文件已存在';
  final token = p.basename(output.path);
  var phase = '创建临时标记';
  try {
    await pending.writeAsBytes(utf8.encode(token), flush: true);
    if (utf8.decode(await _pending(output).readAsBytes()) != token) {
      throw '临时标记回读失败，已停止写入';
    }
    phase = '创建 CBZ';
    final created = await output.create(exclusive: true);
    var fullyWritten = false;
    var closeReportedFailure = false;
    Future<Digest?> write() async {
      final sink = await created.open(mode: FileMode.writeOnly);
      try {
        phase = '写入 CBZ';
        Stream<List<int>> transfer() async* {
          await for (final block in blocks) {
            const size = 512 * 1024;
            for (int offset = 0; offset < block.length; offset += size) {
              await sink.writeFrom(
                block,
                offset,
                (offset + size).clamp(0, block.length),
              );
            }
            yield block;
          }
        }

        Digest? digest;
        if (compareWith == null) {
          digest = await sha256.bind(transfer()).single;
        } else {
          await transfer().drain<void>();
        }
        fullyWritten = true;
        phase = '关闭 CBZ';
        return digest;
      } finally {
        // Never close the same descriptor twice. Some SAF providers report
        // a generic error here even when the entire document is readable.
        // Preserve any earlier write error. A completed stream still has to
        // pass the independent full-file check below before publication.
        try {
          await sink.close();
        } on FileSystemException catch (error) {
          if (fullyWritten) {
            if (error.osError != null) rethrow;
            closeReportedFailure = true;
          }
        }
      }
    }

    late Digest? expected;
    try {
      expected = await write();
    } catch (_) {
      // Preserve a potentially complete file if closing the handle failed.
      if (!fullyWritten) await removeArchive(created);
      rethrow;
    }
    phase = closeReportedFailure ? '关闭 CBZ 报错，重新打开并回读' : '回读 CBZ';
    final reopened = File(output.path);
    final verified = compareWith == null
        ? await sha256.bind(_documentBytes(reopened)).single == expected
        : await _matchesOriginal(compareWith, reopened, onVerify);
    if (!verified) {
      throw closeReportedFailure
          ? '关闭 CBZ 报错，回读校验失败，已保留原始页面'
          : 'CBZ 回读校验失败，已保留原始页面';
    }
    await _clearPending(output, verified: true);
  } on FileSystemException catch (error) {
    throw '$phase失败 · ${error.osError?.message ?? error.message}';
  }
}

bool _validChapter(String path, int? pages, bool original) {
  final input = InputFileStream(path);
  try {
    final archive = ZipDecoder().decodeStream(input);
    if (archive.files.isEmpty || (!original && archive.files.length > 5001)) {
      return false;
    }
    var count = 0;
    var remaining = 1024 * 1024 * 1024 + 1024 * 1024;
    for (final entry in original ? archivePages(archive) : archive.files) {
      if (!entry.isFile ||
          entry.isSymbolicLink ||
          entry.size <= 0 ||
          entry.size > 48 * 1024 * 1024 ||
          entry.size > remaining) {
        return false;
      }
      if (entry.name != 'ComicInfo.xml') {
        count++;
        if (!original &&
            p.basenameWithoutExtension(entry.name) !=
                count.toString().padLeft(5, '0')) {
          return false;
        }
      }
      final bytes = entry.content;
      if (bytes.length != entry.size || getCrc32(bytes) != entry.crc32) {
        return false;
      }
      remaining -= entry.size;
      entry.clear();
    }
    if (count > 0 && pages != null && pages > 0 && pages != count) {
      throw '已保存的 CBZ 有 $count 页，与当前目录的 $pages 页不一致，已保留文件';
    }
    return count > 0;
  } on ArchiveException {
    return false;
  } on RangeError {
    return false;
  } finally {
    input.closeSync();
  }
}

Future<bool> chapterPacked(
  File output, {
  int? pages,
  String? cacheRoot,
  bool original = false,
}) async {
  final pending = _pending(output);
  if (!await pending.exists()) return output.exists();
  if (await FileSystemEntity.isLink(pending.path) ||
      utf8.decode(await pending.readAsBytes()) != p.basename(output.path)) {
    throw '临时文件冲突';
  }
  if (!await output.exists()) {
    await _clearPending(output);
    return false;
  }
  final temp =
      await (cacheRoot == null ? Directory.systemTemp : Directory(cacheRoot))
          .createTemp('verify-cbz-');
  try {
    final copy = File(p.join(temp.path, 'check.cbz'));
    await _documentBytes(
      output,
      allowEmpty: true,
    ).cast<List<int>>().pipe(copy.openWrite());
    if (await copy.length() != 0) {
      final path = copy.path;
      if (await Isolate.run(() => _validChapter(path, pages, original))) {
        await _clearPending(output, verified: true);
        return true;
      }
    }
  } finally {
    await temp.delete(recursive: true);
  }
  await removeArchive(output);
  return false;
}

Future<void> _copyDocument(File src, File dst) async {
  await _documentBytes(src).cast<List<int>>().pipe(dst.openWrite());
}

Future<void> clearOfflineCache(
  String cacheRoot, {
  bool expiredOnly = false,
}) async {
  final root = Directory(p.join(cacheRoot, 'offline-pages'));
  if (!await root.exists()) return;
  final cutoff = DateTime.now().subtract(const Duration(days: 1));
  await for (final entry in root.list(followLinks: false)) {
    if (entry is! Directory) continue;
    try {
      if (!expiredOnly || (await entry.stat()).modified.isBefore(cutoff)) {
        await entry.delete(recursive: true);
      }
    } on FileSystemException {
      // Another reader may still be holding a handle.
    }
  }
}

Future<List<File>> offlineImages(File archive, String cacheRoot) async {
  if (!await archive.exists()) throw '本地 CBZ 不存在';
  final saf = documentPath(archive.path);
  final modified = saf
      ? 0
      : (await archive.lastModified()).microsecondsSinceEpoch;
  final root = await Directory(
    p.join(cacheRoot, 'offline-pages'),
  ).create(recursive: true);
  final digest = sha256.convert(
    utf8.encode(jsonEncode([archive.path, await archive.length(), modified])),
  );
  final dir = Directory(p.join(root.path, 'offline-$digest'));
  if (!await dir.exists()) {
    final tmp = await root.createTemp('offline-read-');
    try {
      final local = File(p.join(tmp.path, '.input.cbz'));
      if (saf) await _copyDocument(archive, local);
      final paths = (saf ? local.path : archive.path, tmp.path);
      await Isolate.run(() => extractDavPages(paths));
      if (saf) await local.delete();
      try {
        await tmp.rename(dir.path);
      } on FileSystemException {
        if (!await dir.exists()) rethrow;
      }
    } finally {
      if (await tmp.exists()) await tmp.delete(recursive: true);
    }
  }
  final files = await dir
      .list(followLinks: false)
      .where((e) => e is File)
      .cast<File>()
      .toList();
  files.sort((a, b) => a.path.compareTo(b.path));
  return files;
}
