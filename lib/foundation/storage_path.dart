import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

/// Android may return a primary and several secondary app-owned locations.
/// Never infer a writable mount from the picker ID alone.
List<String> secondaryStorage(List<String> locations, String? primary) {
  final first = primary ?? locations.firstOrNull;
  return locations
      .where((s) => s != first && s.startsWith('/') && s.isNotEmpty)
      .toSet()
      .map((s) => p.posix.join(s, 'local'))
      .toList();
}

/// Recognize only the ExternalStorageProvider volume:relative form.
/// A converted path still has to pass the write test.
String? documentMount(String path, String? primary) {
  final m = RegExp(r'^android://([A-Za-z0-9_-]+):(.+)$').firstMatch(path);
  if (m == null) return null;
  final volume = m[1]!;
  final parts = m[2]!.split('/');
  if (parts.any(
    (s) =>
        s.trim().isEmpty ||
        s == '.' ||
        s == '..' ||
        s.contains(r'\') ||
        s.contains(':') ||
        s.contains('\x00'),
  )) {
    return null;
  }
  final mount = volume == 'primary'
      ? primary
      : RegExp(r'^[a-fA-F0-9]{4,32}(?:-[a-fA-F0-9]{4,32})*$').hasMatch(volume)
      ? '/storage/$volume'
      : null;
  if (mount == null || !mount.startsWith('/')) return null;
  return p.posix.joinAll([mount, ...parts]);
}

String? relativeStoragePath(String root, String? location) {
  if (location == null) return null;
  final prefix = root.endsWith('/') || root.endsWith(r'\')
      ? root
      : '$root${Platform.pathSeparator}';
  if (!location.startsWith(prefix)) return null;
  final rest = location.substring(prefix.length);
  return safeRelativeStoragePath(rest) ? rest : null;
}

bool safeRelativeStoragePath(String path) =>
    path.isNotEmpty &&
    !path.contains(':') &&
    path
        .split(RegExp(r'[/\\]'))
        .every((s) => s.isNotEmpty && s != '.' && s != '..');

String storageFailure(Object e) {
  if (e is String) return e;
  if (e is FileSystemException) {
    final code = e.osError?.errorCode;
    final reason = switch (code) {
      28 || 122 => '可用空间不足',
      13 || 1 => '没有读写权限，请重新选择文件夹',
      30 => '目录只读，请检查 TF 卡',
      2 || 19 => '路径不可用，请检查 TF 卡或重新授权',
      5 => '存储设备读写错误，请检查 TF 卡',
      36 => '文件名过长',
      _ => e.message.isEmpty ? '无法读写，请检测本地目录' : e.message,
    };
    return '本地存储 · $reason${code == null ? '' : '（$code）'}';
  }
  return '无法访问本地目录，请重新授权或改用 TF 卡应用目录';
}

Future<void> checkStorage(Directory dir) async {
  if (!await dir.exists()) throw '目录不可访问，请检查 TF 卡或重新选择文件夹';
  // Exercise the actual operations required for a chapter, including a nested
  // directory, hidden metadata, streamed CBZ writes and reopening by name.
  final marker = Random.secure().nextInt(1 << 30).toRadixString(16);
  final temp = Directory(
    p.join(
      dir.path,
      'venera-test-${DateTime.now().microsecondsSinceEpoch}-$marker',
    ),
  );
  if (await temp.exists()) throw '目录检测冲突，请重试';
  final bytes = utf8.encode('阅读测试-$marker');
  final meta = File(p.join(temp.path, '.venera-test.json'));
  final archive = File(p.join(temp.path, '测试.cbz'));
  await temp.create();
  try {
    await meta.writeAsBytes(bytes, flush: true);
    final target = await archive.create(exclusive: true);
    final handle = await target.open(mode: FileMode.write);
    try {
      await handle.writeFrom(bytes);
      await handle.flush();
    } finally {
      await handle.close();
    }
    for (final file in [meta, archive]) {
      final reopened = File(file.path);
      if (!await reopened.exists() ||
          utf8.decode(await reopened.readAsBytes()) != utf8.decode(bytes)) {
        throw '目录回读失败，请改用 TF 卡应用目录';
      }
    }
  } finally {
    for (final path in [meta.path, archive.path]) {
      final f = File(path);
      if (await f.exists()) await f.delete();
    }
    if (await temp.exists() && await temp.list(followLinks: false).isEmpty) {
      await temp.delete();
    }
  }
}

Stream<List<int>> _chunks(File f) async* {
  final source = await f.open();
  try {
    int left = await f.length();
    while (left > 0) {
      final data = await source.read(min(256 * 1024, left));
      if (data.isEmpty) throw '原文件未读完整，未切换目录';
      left -= data.length;
      yield data;
    }
  } finally {
    await source.close();
  }
}

/// Only copy directories registered to this installation. Never delete
/// originals or overwrite files in a directory selected by the user.
Future<void> copyLocalFolders(
  Directory from,
  Directory to,
  Set<String> folders,
) async {
  if (from.path == to.path) return;
  if (p.isWithin(from.path, to.path) || p.isWithin(to.path, from.path)) {
    throw '新旧目录不能互相包含';
  }
  Future<void> copyFile(File src, File dst) async {
    if (await FileSystemEntity.isLink(dst.path)) throw '目标路径不能是链接';
    if (await dst.exists()) {
      if (await src.length() != await dst.length() ||
          await sha256.bind(_chunks(src)).single !=
              await sha256.bind(_chunks(dst)).single) {
        throw '目标目录有同名文件，请选择其他目录。原目录已保留';
      }
      return;
    }
    final token =
        '${DateTime.now().microsecondsSinceEpoch}-'
        '${Random.secure().nextInt(1 << 30).toRadixString(16)}';
    final staged = File(p.join(dst.parent.path, '.venera-copy-$token'));
    final created = await staged.create(exclusive: true);
    try {
      final sink = await created.open(mode: FileMode.write);
      late Digest expected;
      try {
        Stream<List<int>> copy() async* {
          await for (final part in _chunks(src)) {
            await sink.writeFrom(part);
            yield part;
          }
        }

        expected = await sha256.bind(copy()).single;
        await sink.flush();
      } finally {
        await sink.close();
      }
      if (expected != await sha256.bind(_chunks(staged)).single) {
        throw '复制后校验失败，原目录已保留';
      }
      if (await dst.exists()) throw '目标目录有同名文件，请选择其他目录。原目录已保留';
      await staged.rename(dst.path);
    } catch (_) {
      if (await staged.exists()) await staged.delete();
      rethrow;
    }
  }

  Future<void> copyTree(Directory src, Directory dest) async {
    await for (final entry in src.list(followLinks: false)) {
      final name = p.basename(entry.path);
      if (!safeRelativeStoragePath(name)) throw '文件名无效，未切换目录';
      final path = p.join(dest.path, name);
      if (entry is File) {
        await copyFile(entry, File(path));
      } else if (entry is Directory) {
        if (await FileSystemEntity.isLink(path)) throw '目标目录不能是链接';
        final next = Directory(path);
        if (!await next.exists()) await next.create();
        await copyTree(entry, next);
      } else {
        throw '原目录包含链接，无法安全复制';
      }
    }
  }

  for (final folder in folders) {
    if (!safeRelativeStoragePath(folder)) throw '本地漫画目录无效';
    var src = from, dest = to;
    if (!await Directory(p.join(src.path, folder)).exists()) continue;
    for (final part in p.split(folder)) {
      src = Directory(p.join(src.path, part));
      dest = Directory(p.join(dest.path, part));
      if (await FileSystemEntity.isLink(src.path) ||
          await FileSystemEntity.isLink(dest.path)) {
        throw '漫画目录不能是链接';
      }
      if (!await dest.exists()) await dest.create();
    }
    await copyTree(src, dest);
  }
}
