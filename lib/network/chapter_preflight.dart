import 'dart:convert';
import 'package:crypto/crypto.dart';

import 'library_connection.dart';
import 'nas_paths.dart';

/// A source can charge for requesting the page list. Only a confirmed
/// missing destination is allowed to invoke the supplied page loader.
class ChapterPreflight {
  final LibraryConnection server;
  final Set<String> completed;
  final Set<String> active;
  Set<String>? _legacyNames;
  final String root, path, source, id, davDirectory;
  final List<({String ep, int number})> chapters;

  ChapterPreflight({
    required this.server,
    required this.root,
    required this.path,
    required this.source,
    required this.id,
    required this.davDirectory,
    required this.chapters,
    Set<String>? completed,
    Set<String>? active,
  }) : completed = completed ?? {},
       active = active ?? {};

  final _batch = <String, ({String key, String state})>{};
  final _age = Stopwatch();
  final _destinations = <String, String>{};

  String tag(String ep) => davTag(source, id, ep);
  static String davTag(String source, String id, String ep) => sha256
      .convert(utf8.encode(jsonEncode([source, id, ep])))
      .toString()
      .substring(0, 16);

  String filename(String ep, int number, String title) =>
      _destinations[ep] ?? '${chapterStem(source, number, title)}.cbz';

  // WebDAV has no transaction or shared writable index. Publish immutable
  // hidden reservations, and count only tags whose corresponding CBZ exists.
  static String _fileId(String name) => sha256
      .convert(utf8.encode(name.toLowerCase()))
      .toString()
      .substring(0, 16);
  static Map<String, String> _owners(Set<String> files) {
    final owners = <String, String>{};
    for (final f in files) {
      final match = davChapterRecord.firstMatch(f);
      if (match == null) continue;
      final prior = owners[match[2]];
      if (prior != null && prior != match[1]) throw 'WebDAV 章节索引冲突，已停止申请图片';
      owners[match[2]!] = match[1]!;
    }
    return owners;
  }

  Future<bool> _davPresent(
    String ep,
    int number,
    String title,
    void Function() check,
  ) async {
    final initial = filename(ep, number, title);
    if (source == 'jm') return server.davBookExists(davDirectory, initial);
    final hash = tag(ep);
    final old =
        '${number.toString().padLeft(5, "0")} ${libraryFolder(title)} [$hash].cbz';
    if (await server.davBookExists(davDirectory, old)) return true;
    check();
    final files = await server.davBookNames(davDirectory);
    check();
    final owners = _owners(files);
    final present = files
        .where((f) => f.toLowerCase().endsWith('.cbz'))
        .map((f) => f.toLowerCase())
        .toSet();
    if (present.any(
      (f) => f.endsWith(' [$hash].cbz') || owners[_fileId(f)] == hash,
    )) {
      return true;
    }
    final stem = chapterStem(source, number, title);
    for (var i = 1; i <= 999; i++) {
      final name = i == 1 ? initial : '$stem ($i).cbz';
      final id = _fileId(name);
      final owner = owners[id];
      if (present.contains(name.toLowerCase()) ||
          (owner != null && owner != hash)) {
        continue;
      }
      if (await server.davBookExists(davDirectory, name)) {
        if (owner == hash) return true;
        throw 'WebDAV 文件列表有变化，请刷新后重试';
      }
      check();
      if (owner == null) {
        final record = '.venera-$hash-$id.json';
        await server.putBook(
          davDirectory,
          record,
          Stream.value(
            utf8.encode(jsonEncode({'name': name, 'number': number})),
          ),
          contentType: 'application/json',
        );
        check();
        final updated = await server.davBookNames(davDirectory);
        if (_owners(updated)[id] != hash) throw 'WebDAV 无法保存查重记录，未申请图片';
        if (updated.contains(name)) return true;
      }
      _destinations[ep] = name;
      return false;
    }
    throw '同名章节过多';
  }

  // NAS 4/5 uses Python json.dumps(..., ensure_ascii=False), including
  // a space after commas. Titles and chapter numbers are not part of the key.
  String bridgeKey(String ep) => storageKey(root, path, source, id, ep);
  static String storageKey(
    String root,
    String path,
    String source,
    String id,
    String ep,
  ) {
    final parts = [root, path, source, id, ep].map(jsonEncode).join(', ');
    return sha256.convert(utf8.encode('[$parts]')).toString();
  }

  Future<Set<String>> _legacyFiles() async {
    if (!server.indexed) return {};
    final series = await server.locate(root, path);
    if (series == null) return {};
    final detail = await server.seriesDetail(series);
    return detail.books
        .map(
          (book) => book.name.replaceFirst(
            RegExp(r'\.cbz$', caseSensitive: false),
            '',
          ),
        )
        .toSet();
  }

  Future<void> _query(int index, {bool single = false}) async {
    final requested = chapters.skip(index).take(single ? 1 : 128).toList();
    final reply = await server.json('POST', '/status/chapters', {
      'source': source,
      'id': id,
      'root': root,
      'path': path,
      'chapters': [
        for (final c in requested) {'ep': c.ep, 'number': c.number},
      ],
    });
    const invalid = '无法可靠核对已有章节，已停止申请图片';
    if (reply is! Map || reply['chapters'] is! List) throw invalid;
    final rows = reply['chapters'] as List;
    if (rows.length != requested.length) throw invalid;
    final checked = <String, ({String key, String state})>{};
    for (final (i, row) in rows.indexed) {
      if (row is! Map || row['ep'] != requested[i].ep) throw invalid;
      final key = row['key'], state = row['state'];
      if (key is! String ||
          !RegExp(r'^[a-f0-9]{64}$').hasMatch(key) ||
          state is! String ||
          !const {'done', 'missing', 'ready', 'queued'}.contains(state)) {
        throw invalid;
      }
      checked[requested[i].ep] = (key: key, state: state);
    }
    if (!single) {
      _batch.clear();
      _age
        ..reset()
        ..start();
    }
    _batch.addAll(checked);
  }

  /// Read-only preview. Never call /finish, poll running jobs, or load pages.
  /// Execution repeats the check because the filesystem may change in the UI.
  Future<Map<String, String>> snapshot() async {
    final result = <String, String>{};
    if (server.bridge && server.chapterStatus) {
      for (var start = 0; start < chapters.length; start += 128) {
        await _query(start);
        for (final entry in _batch.entries) {
          if (entry.value.state != 'missing') {
            result[entry.key] = entry.value.state;
          }
        }
      }
      _batch.clear();
      return result;
    }
    if (server.bridge && !server.indexed) throw '当前接收服务不支持章节核对';
    final files = server.bridge
        ? await _legacyFiles()
        : await server.davBookNames(davDirectory);
    final names = files
        .where((e) => server.bridge || e.toLowerCase().endsWith('.cbz'))
        .map((e) => e.replaceFirst(RegExp(r'\.cbz$', caseSensitive: false), ''))
        .toSet();
    final suffixes = <String>{};
    if (!server.bridge) {
      final owners = _owners(files);
      for (final file in files.where((s) => s.toLowerCase().endsWith('.cbz'))) {
        final tag = owners[_fileId(file)];
        if (tag != null) suffixes.add(tag);
      }
    }
    for (final name in names) {
      final suffix = RegExp(r'\[([0-9a-f]{16})\]$').firstMatch(name);
      if (suffix != null) suffixes.add(suffix[1]!);
    }
    for (final chapter in chapters) {
      final hash = server.bridge
          ? bridgeKey(chapter.ep).substring(0, 16)
          : tag(chapter.ep);
      if (source == 'jm'
          ? names.contains(chapter.number.toString().padLeft(2, '0'))
          : suffixes.contains(hash)) {
        result[chapter.ep] = 'done';
      }
    }
    return result;
  }

  Future<T?> loadIfMissing<T extends Object>(
    int index,
    String title, {
    required void Function() check,
    required void Function(String key) waiting,
    void Function(Map status)? observing,
    int Function()? threads,
    required void Function(String key) skipped,
    required Future<T> Function() load,
  }) async {
    check();
    final chapter = chapters[index];
    final ep = chapter.ep;
    if (!server.bridge) {
      final present = await _davPresent(ep, chapter.number, title, check);
      check();
      if (present) {
        skipped(tag(ep));
        return null;
      }
    } else if (!server.chapterStatus) {
      final key = bridgeKey(ep);
      if (completed.contains(ep)) {
        skipped(key);
        return null;
      }
      _legacyNames ??= await _legacyFiles();
      check();
      final prefix = key.substring(0, 16);
      final suffix = '[$prefix]';
      bool present() => source == 'jm'
          ? _legacyNames!.contains(chapter.number.toString().padLeft(2, '0'))
          : _legacyNames!.any((s) => s.endsWith(suffix));
      if (present()) {
        skipped(key);
        return null;
      }
      if (active.contains(key)) {
        // A queue saved by an older APK may still have a running direct job.
        var wasQueued = false;
        while (true) {
          final status = await server.json('POST', '/status/$key', {});
          check();
          if (status['state'] == 'relay') break;
          if (status['state'] == 'gone') {
            if (!wasQueued && !server.indexed) break;
            _legacyNames = await _legacyFiles();
            check();
            if (!present()) throw '服务器任务已结束，等待书库扫描后再继续，避免重复申请图片';
            skipped(key);
            return null;
          }
          if (status['state'] != 'queued') throw '无法确认旧任务状态';
          wasQueued = true;
          waiting(key);
          observing?.call(status);
          await Future<void>.delayed(const Duration(milliseconds: 1100));
          check();
        }
      }
    } else {
      if (!_batch.containsKey(ep) || _age.elapsed.inSeconds >= 30) {
        await _query(index);
      }
      while (true) {
        check();
        final status = _batch.remove(ep)!;
        if (status.state == 'missing') break;
        if (status.state == 'done') {
          skipped(status.key);
          return null;
        }
        waiting(status.key);
        if (status.state == 'ready') {
          final result = await server.json('POST', '/finish/${status.key}', {});
          check();
          if (result['state'] != 'done') throw '已有页面暂时无法入库，请重新核对';
          skipped(status.key);
          return null;
        }
        // Watch a previous session's in-flight job through to its terminal
        // status before querying the archive. A failure must not buy tickets.
        if (observing != null && server.transferStatus) {
          while (true) {
            final row = await server.json(
              'POST',
              '/status/${status.key}',
              threads == null ? {} : server.threadOptions(threads()),
            );
            check();
            if (row is! Map) throw '无法读取服务器进度';
            if (row['state'] == 'gone') break;
            observing(row);
            if (row['state'] != 'queued') throw '服务器任务已停止，请检查后重试';
            await Future<void>.delayed(const Duration(seconds: 1));
            check();
          }
        } else {
          await Future<void>.delayed(const Duration(milliseconds: 1100));
        }
        check();
        await _query(index, single: true);
      }
    }
    check();
    return load();
  }
}
