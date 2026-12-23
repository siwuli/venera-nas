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
  Set<String>? _davNames;

  String tag(String ep) => sha256
      .convert(utf8.encode(jsonEncode([source, id, ep])))
      .toString()
      .substring(0, 16);

  String filename(String ep, int number, String title) => source == 'jm'
      ? '${number.toString().padLeft(2, "0")}.cbz'
      : '${number.toString().padLeft(5, "0")} ${libraryFolder(title)} [${tag(ep)}].cbz';

  // NAS 4/5 uses Python json.dumps(..., ensure_ascii=False), including
  // a space after commas. Titles and chapter numbers are not part of the key.
  String bridgeKey(String ep) {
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
      final file = filename(ep, chapter.number, title);
      final exact = await server.davBookExists(davDirectory, file);
      check();
      if (!exact && source != 'jm') {
        // A chapter may have been renamed or renumbered since the last run.
        _davNames ??= await server.davBookNames(davDirectory);
        check();
      }
      final hash = tag(ep);
      if (exact ||
          (_davNames?.any((s) => s.endsWith(' [$hash].cbz')) ?? false)) {
        skipped(hash);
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
