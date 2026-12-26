import 'dart:convert';
import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:venera/foundation/app.dart';
import 'package:venera/foundation/comic_type.dart';
import 'package:venera/foundation/local.dart';
import 'package:venera/network/download.dart';
import 'package:venera/network/library_connection.dart';
import 'package:venera/network/library_offline.dart';
import 'comic_details_page/chapter_selection.dart';
import 'downloading_page.dart';
import 'storage_mappings.dart';
import 'package:venera/network/storage_browser.dart';

/// Plain storage works without a Komga server or a completed library scan.
class StorageLibrary extends StatefulWidget {
  final LibraryConnection server;
  const StorageLibrary({super.key, required this.server});
  @override
  State<StorageLibrary> createState() => _StorageLibraryState();
}

class _StorageLibraryState extends State<StorageLibrary> {
  late final browser = StorageBrowser(widget.server);
  late final scan = StorageScan(widget.server);
  late String folder;
  final search = TextEditingController();
  Map<String, String> get roots => browser.roots;
  List<StorageEntry> entries = const [];
  String? error;
  bool busy = false;
  bool filtering = false;
  bool missingOnly = false;
  int request = 0;

  @override
  void dispose() {
    search.dispose();
    super.dispose();
  }

  String get series => 'files:$folder';
  String get id => offlineSeriesId(widget.server.cacheScope, series);
  String get label => widget.server.bridge
      ? (roots[folder.split('/').first] ?? '')
      : widget.server.name;
  String get title =>
      folder.contains('/') || (folder.isNotEmpty && !widget.server.bridge)
      ? folder.split('/').last
      : label;
  String get display => [
    if (label.isNotEmpty) label,
    if (folder.isNotEmpty)
      ...folder.split('/').skip(widget.server.bridge ? 1 : 0),
  ].join(' / ');
  String pathOf(String name) => [if (folder.isNotEmpty) folder, name].join('/');
  void showQueue() =>
      context.to(() => const DownloadingPage(fromLibrary: true));
  Future<void> manage() async {
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => StorageMappings(widget.server, roots, folder, scan),
      ),
    );
    if (mounted) setState(() {});
  }

  @override
  void initState() {
    super.initState();
    browser.cached('');
    folder = browser.folder;
    _list(folder, initial: true);
  }

  void _back() {
    if (filtering) {
      setState(() {
        filtering = false;
        browser.filters.remove(folder);
        search.clear();
      });
    } else if (folder.isNotEmpty) {
      final parts = folder.split('/')..removeLast();
      _list(parts.join('/'));
    }
  }

  Future<void> _list(
    String path, {
    bool refresh = false,
    bool initial = false,
  }) async {
    final serial = ++request;
    final old = browser.cached(path);
    final load = refresh || !browser.fresh(path);
    setState(() {
      if (path != folder || initial) {
        search.text = browser.filters[path] ?? '';
        filtering = search.text.isNotEmpty;
        missingOnly = false;
      }
      browser.folder = folder = path;
      entries = old?.entries ?? const [];
      error = null;
      busy = load;
    });
    try {
      final listing = await browser.list(path, refresh: refresh);
      if (!mounted || serial != request) return;
      entries = listing.entries;
      scan.roots = roots;
      if ((initial || path.isEmpty && !refresh) && roots.isNotEmpty) {
        scan.discover();
      }
    } catch (e) {
      if (!mounted || serial != request) return;
      error = e is String ? e : '无法读取目录，请检查连接和读取权限';
    } finally {
      if (mounted && serial == request) setState(() => busy = false);
    }
  }

  void _enqueue(List<String> paths) {
    final manager = LocalManager();
    final saved =
        manager.find(id, ComicType.local)?.downloadedChapters.toSet() ??
        <String>{};
    paths = paths.where((p) => !saved.contains(offlineChapterId(p))).toList();
    if (paths.isEmpty) {
      context.showMessage(message: '已全部保存在本机');
      return;
    }
    if (manager.downloadingTasks.any(
      (task) => task is LibraryDownloadTask && task.id == id,
    )) {
      context.showMessage(message: '这个目录已有下载任务，请完成后再添加');
      showQueue();
      return;
    }
    manager.addTask(
      LibraryDownloadTask(
        widget.server.cacheScope,
        series,
        title,
        widget.server.bridge ? '服务器目录' : 'WebDAV',
        paths,
        storageFolder: folder,
      ),
    );
    context.showMessage(message: '已加入下载队列 · ${paths.length} 章');
  }

  Future<void> _select(List<String> names, Set<String> saved) async {
    final selectedFolder = folder;
    final locked = <int>{
      for (final (i, name) in names.indexed)
        if (saved.contains(offlineChapterId(pathOf(name)))) i,
    };
    final indices = await Navigator.of(context).push<List<int>>(
      MaterialPageRoute(
        builder: (c) => Scaffold(
          appBar: AppBar(title: const Text('下载原文件到手机')),
          body: ChapterSelection(
            titles: names,
            downloaded: locked,
            labels: {for (final i in locked) i: '手机已下载'},
            destination:
                scan.plan
                        .where((m) => m.includes(folder))
                        .firstOrNull
                        ?.automatic ==
                    false
                ? '自定义目录 / $display'
                : '手机本地 / $display',
            onConfirm: (selected) => Navigator.of(c).pop(selected),
          ),
        ),
      ),
    );
    if (!mounted ||
        folder != selectedFolder ||
        indices == null ||
        indices.isEmpty) {
      return;
    }
    _enqueue([for (final i in indices) pathOf(names[i])]);
  }

  void _open(String path, LocalComic? comic) {
    final key = offlineChapterId(path);
    if (comic?.downloadedChapters.contains(key) == true) {
      comic!.read(chapter: key);
      return;
    }
    if (widget.server.davOnly) {
      final hash = sha256.convert(
        utf8.encode(jsonEncode([widget.server.cacheScope, path])),
      );
      for (final old in LocalManager().search('WebDAV')) {
        if (old.directory.startsWith('dav-$hash-') &&
            old.coverFile.existsSync()) {
          old.read();
          return;
        }
      }
    }
    _enqueue([path]);
  }

  Widget _queue(DownloadTask first, int total) => ListenableBuilder(
    listenable: first,
    builder: (context, _) {
      final progress = first.progress.clamp(0.0, 1.0);
      final paused = first.isPaused || first.isError;
      return InkWell(
        onTap: showQueue,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 4, 10, 4),
          child: Row(
            children: [
              Icon(
                first.isError
                    ? Icons.error_outline
                    : first.isPaused
                    ? Icons.pause_circle_outline
                    : Icons.downloading,
                color: first.isError
                    ? Theme.of(context).colorScheme.error
                    : null,
                size: 20,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '下载队列 ($total) · ${first.title}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context).textTheme.labelMedium,
                    ),
                    if (paused)
                      Text(
                        first.message,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: Theme.of(context).textTheme.bodySmall,
                      )
                    else
                      Padding(
                        padding: const EdgeInsets.only(top: 4),
                        child: LinearProgressIndicator(value: progress),
                      ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              Text(
                first.isError
                    ? '查看错误'
                    : first.isPaused
                    ? '已暂停'
                    : '${(progress * 100).floor()}%',
              ),
              const Icon(Icons.chevron_right, size: 20),
            ],
          ),
        ),
      );
    },
  );

  Widget _scanProgress() => ListenableBuilder(
    listenable: scan,
    builder: (context, _) {
      if (!scan.busy) return const SizedBox.shrink();
      return ListTile(
        dense: true,
        leading: const Icon(Icons.folder_open_outlined, size: 20),
        title: Text(scan.status, maxLines: 1, overflow: TextOverflow.ellipsis),
        trailing: TextButton(onPressed: scan.stop, child: const Text('停止')),
        onTap: manage,
      );
    },
  );

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !filtering && folder.isEmpty,
    onPopInvokedWithResult: (didPop, result) {
      if (!didPop) _back();
    },
    child: ListenableBuilder(
      listenable: LocalManager(),
      builder: (context, _) {
        final manager = LocalManager();
        final comic = manager.find(id, ComicType.local);
        final saved = comic?.downloadedChapters.toSet() ?? <String>{};
        final query = search.text.trim().toLowerCase();
        final items = <StorageEntry>[];
        final files = <String>[];
        int count = 0, readyCount = 0;
        for (final e in entries) {
          if (query.isNotEmpty && !e.label.toLowerCase().contains(query)) {
            continue;
          }
          if (!e.directory) {
            count++;
            if (saved.contains(e.chapter)) {
              readyCount++;
              if (missingOnly) continue;
            }
            files.add(e.name);
          }
          items.add(e);
        }
        final folderCounts = <String, int>{};
        final tasks = manager.downloadingTasks;
        final queued = tasks
            .whereType<LibraryDownloadTask>()
            .where((task) => task.id == id)
            .firstOrNull;
        final inQueue = queued?.books.toSet() ?? const <String>{};
        final caption = folder.isEmpty
            ? (widget.server.bridge ? '服务器目录' : 'WebDAV 根目录')
            : display;
        final canManage = roots.isNotEmpty;
        final hasFiles = entries.any((e) => !e.directory);
        final stale = error != null && entries.isNotEmpty;
        return Column(
          children: [
            Row(
              children: [
                if (folder.isNotEmpty)
                  IconButton(
                    tooltip: '上一级',
                    onPressed: () {
                      final parts = folder.split('/')..removeLast();
                      _list(parts.join('/'));
                    },
                    icon: const Icon(Icons.arrow_upward),
                  )
                else
                  const SizedBox(width: 16),
                Expanded(
                  child: Tooltip(
                    message: caption,
                    child: Text(
                      caption,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context).textTheme.titleSmall,
                    ),
                  ),
                ),
                if (folder.isEmpty)
                  TextButton(
                    onPressed: canManage ? manage : null,
                    child: const Text('目录映射'),
                  )
                else
                  IconButton(
                    tooltip: '目录映射',
                    onPressed: canManage ? manage : null,
                    icon: const Icon(Icons.folder_copy_outlined),
                  ),
                IconButton(
                  tooltip: filtering ? '关闭筛选' : '筛选当前目录',
                  onPressed: filtering
                      ? _back
                      : () => setState(() => filtering = true),
                  icon: Icon(filtering ? Icons.close : Icons.search),
                ),
                IconButton(
                  tooltip: '刷新当前目录',
                  onPressed: busy ? null : () => _list(folder, refresh: true),
                  icon: const Icon(Icons.refresh),
                ),
              ],
            ),
            if (filtering)
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 0, 12, 6),
                child: TextField(
                  controller: search,
                  autofocus: search.text.isEmpty,
                  decoration: InputDecoration(
                    isDense: true,
                    border: const OutlineInputBorder(),
                    hintText: '筛选当前目录',
                    suffixIcon: search.text.isEmpty
                        ? null
                        : IconButton(
                            tooltip: '清空',
                            icon: const Icon(Icons.clear, size: 18),
                            onPressed: () => setState(() {
                              search.clear();
                              browser.filters.remove(folder);
                            }),
                          ),
                  ),
                  onChanged: (v) => setState(() => browser.filters[folder] = v),
                ),
              ),
            if (busy) const LinearProgressIndicator(minHeight: 2),
            if (stale)
              ListTile(
                dense: true,
                title: const Text('刷新失败，暂时显示上次的目录'),
                trailing: TextButton(
                  onPressed: () => _list(folder, refresh: true),
                  child: const Text('重试'),
                ),
              ),
            _scanProgress(),
            if (tasks.isNotEmpty) _queue(tasks.first, tasks.length),
            if (hasFiles)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 12),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        '本机 $readyCount/$count',
                        style: Theme.of(context).textTheme.labelMedium,
                      ),
                    ),
                    FilterChip(
                      label: const Text('只看未下载'),
                      selected: missingOnly,
                      showCheckmark: false,
                      visualDensity: VisualDensity.compact,
                      onSelected: (v) => setState(() => missingOnly = v),
                    ),
                    const SizedBox(width: 6),
                    if (queued != null)
                      TextButton(
                        onPressed: showQueue,
                        child: const Text('查看任务'),
                      )
                    else if (readyCount == count && count > 0)
                      const Padding(
                        padding: EdgeInsets.symmetric(horizontal: 8),
                        child: Text('已全部保存'),
                      )
                    else
                      TextButton(
                        onPressed: files.isEmpty || stale
                            ? null
                            : () => _select(files, saved),
                        child: const Text('多选下载'),
                      ),
                  ],
                ),
              ),
            Expanded(
              child: RefreshIndicator(
                onRefresh: () => _list(folder, refresh: true),
                child: items.isEmpty
                    ? CustomScrollView(
                        physics: const AlwaysScrollableScrollPhysics(),
                        slivers: [
                          SliverFillRemaining(
                            hasScrollBody: false,
                            child: Center(
                              child: Padding(
                                padding: const EdgeInsets.all(18),
                                child: Column(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Text(
                                      busy
                                          ? '读取中…'
                                          : error ??
                                                (query.isNotEmpty && count == 0
                                                    ? '没有匹配结果'
                                                    : missingOnly && count > 0
                                                    ? '当前章节都已保存在本机'
                                                    : '目录中没有文件夹或 CBZ'),
                                      textAlign: TextAlign.center,
                                    ),
                                    if (error != null)
                                      TextButton(
                                        onPressed: () =>
                                            _list(folder, refresh: true),
                                        child: const Text('重新加载'),
                                      ),
                                    if (missingOnly || query.isNotEmpty)
                                      TextButton(
                                        onPressed: () => setState(() {
                                          missingOnly = false;
                                          filtering = false;
                                          search.clear();
                                          browser.filters.remove(folder);
                                        }),
                                        child: const Text('显示全部'),
                                      ),
                                  ],
                                ),
                              ),
                            ),
                          ),
                        ],
                      )
                    : ListView.builder(
                        key: PageStorageKey((
                          widget.server,
                          folder,
                          query.isNotEmpty,
                          missingOnly,
                        )),
                        physics: const AlwaysScrollableScrollPhysics(),
                        keyboardDismissBehavior:
                            ScrollViewKeyboardDismissBehavior.onDrag,
                        itemCount: items.length,
                        itemBuilder: (context, i) {
                          final e = items[i];
                          final path = pathOf(e.name);
                          final ready =
                              !e.directory && saved.contains(e.chapter);
                          final pending = !ready && inQueue.contains(path);
                          final localCount = e.directory
                              ? folderCounts[path] ??= manager.offlineCount(
                                  offlineSeriesId(
                                    widget.server.cacheScope,
                                    'files:$path',
                                  ),
                                )
                              : 0;
                          return ListTile(
                            leading: Icon(
                              e.directory
                                  ? Icons.folder_outlined
                                  : Icons.menu_book_outlined,
                            ),
                            title: Text(
                              e.label,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                            ),
                            subtitle: e.directory
                                ? localCount == 0
                                      ? null
                                      : Text('本机已存 $localCount 章')
                                : Text(
                                    ready
                                        ? (comic?.isMapped == true
                                              ? '本地已关联 · 点击阅读'
                                              : '手机已下载 · 点击阅读')
                                        : pending
                                        ? '已在下载队列'
                                        : '下载原始 CBZ 到手机',
                                  ),
                            trailing: Icon(
                              e.directory
                                  ? Icons.chevron_right
                                  : ready
                                  ? Icons.check_circle_outline
                                  : pending
                                  ? Icons.downloading
                                  : Icons.download_outlined,
                              color: ready
                                  ? Theme.of(context).colorScheme.primary
                                  : null,
                            ),
                            onTap: e.directory
                                ? () => _list(path)
                                : pending
                                ? showQueue
                                : stale && !ready
                                ? null
                                : () => _open(path, comic),
                          );
                        },
                      ),
              ),
            ),
          ],
        );
      },
    ),
  );
}
