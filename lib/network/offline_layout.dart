import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:venera/foundation/json_store.dart';
import 'cbz_stream.dart';
import 'dav_cbz.dart';
import 'library_models.dart';
import 'nas_paths.dart';

String _safe(String raw) {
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
    _safe(dest?['label'] ?? dest?['root'] ?? series.offlineLabel ?? '漫画库'),
    if (usable) ...raw.map(_safe) else _safe(series.name),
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
          !name.endsWith('.cbz') ||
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
    String cover,
  ) async {
    if (await _kind(base) != FileSystemEntityType.directory) return;
    final files = await _read(base, id);
    final legacy =
        p.basename(base) == id &&
        RegExp(r'^offline-[a-f0-9]{64}$').hasMatch(id);
    if (files == null && !legacy) return;
    for (final key in keys) {
      final name = files?[key];
      if (name != null) {
        final file = File(p.join(base, name));
        if (await file.exists()) await file.delete();
      } else if (legacy && RegExp(r'^book-[a-f0-9]{64}$').hasMatch(key)) {
        final old = Directory(p.join(base, key));
        if (await _kind(old.path) == FileSystemEntityType.directory) {
          await old.delete(recursive: true);
        }
      }
    }
    for (final name in [
      if (RegExp(r'^cover\.[a-zA-Z0-9]+$').hasMatch(cover)) cover,
      if (files != null) marker,
      if (files != null && documentPath(base)) '$marker.bak',
    ]) {
      final file = File(p.join(base, name));
      if (await file.exists()) await file.delete();
    }
    final folder = Directory(base);
    if (await folder.list(followLinks: false).isEmpty) await folder.delete();
  }

  Future<File> target(String key, String title, {bool prepared = false}) async {
    final saved = files[key];
    if (saved != null) {
      final file = File(p.join(base.path, saved));
      if (await FileSystemEntity.isLink(file.path)) throw '无效的离线文件';
      return file;
    }
    final stem = prepared
        ? title
        : _safe(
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
      final name = n == 1 ? '$stem.cbz' : '$stem ($n).cbz';
      final file = File(p.join(base.path, name));
      if (names.contains(name.toLowerCase()) ||
          await _kind(file.path) != FileSystemEntityType.notFound) {
        continue;
      }
      files[key] = name;
      await _commit();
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
    // SAF implements rename by copying. Mark an interrupted write so a
    // restart never publishes a truncated CBZ as a completed chapter.
    final pending = _pending(output);
    await pending.writeAsBytes(
      utf8.encode(p.basename(output.path)),
      flush: true,
    );
    final created = await output.create(exclusive: true);
    final sink = await created.open(mode: FileMode.write);
    int bytes = 0;
    try {
      await for (final block in cbz(images())) {
        await sink.writeFrom(block);
        bytes += block.length;
      }
      await sink.flush();
    } finally {
      await sink.close();
    }
    if (await created.length() != bytes) throw '离线文件写入不完整';
    await pending.delete();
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

Future<bool> chapterPacked(File output) async {
  if (documentPath(output.path)) {
    final pending = _pending(output);
    if (await pending.exists()) {
      if (utf8.decode(await pending.readAsBytes()) != p.basename(output.path)) {
        throw '临时文件冲突';
      }
      if (await output.exists()) await output.delete();
      await pending.delete();
      return false;
    }
  }
  return output.exists();
}

Future<void> _copyDocument(File src, File dst) async {
  final input = await src.open();
  try {
    final out = await dst.open(mode: FileMode.write);
    try {
      var left = await src.length();
      if (left > 1025 * 1024 * 1024) throw '离线文件过大';
      while (left > 0) {
        final chunk = await input.read(left.clamp(1, 512 * 1024));
        if (chunk.isEmpty) throw '离线文件不完整';
        await out.writeFrom(chunk);
        left -= chunk.length;
      }
    } finally {
      await out.close();
    }
  } finally {
    await input.close();
  }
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
