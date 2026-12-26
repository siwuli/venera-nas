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

/// Plain storage works without a Komga server or a completed library scan.
class StorageLibrary extends StatefulWidget {
  final LibraryConnection server;
  const StorageLibrary({super.key, required this.server});
  @override
  State<StorageLibrary> createState() => _StorageLibraryState();
}

class _StorageLibraryState extends State<StorageLibrary> {
  String folder = '';
  String query = '';
  Map<String, String> roots = {};
  List<({String name, bool directory})> entries = [];
  String? error;
  bool busy = false;
  bool filtering = false;
  late final scan = StorageScan(widget.server);
  @override
  void dispose() {
    scan.dispose();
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
    _list('');
  }

  Future<void> _list(String path, {bool refresh = false}) async {
    if (busy) return;
    setState(() {
      busy = true;
      error = null;
      folder = path;
      query = '';
      filtering = false;
      entries = [];
    });
    try {
      final server = widget.server;
      if (path.isEmpty) roots = await server.libraries();
      if (server.bridge && !server.originalFile) {
        throw '当前接收服务不支持目录直传，请升级或点击右上角书本进入 Komga';
      }
      final rows = server.bridge && path.isEmpty
          ? [for (final root in roots.keys) (name: root, directory: true)]
          : await server.storageList(path);
      if (!mounted) return;
      scan.roots = roots;
      if (path.isEmpty || refresh) scan.discover(refresh: refresh);
      final digits = RegExp(r'\d+');
      String sortKey(String name) =>
          name.replaceAllMapped(digits, (m) => m[0]!.padLeft(14, '0'));
      entries =
          rows
              .where(
                (e) => e.directory || e.name.toLowerCase().endsWith('.cbz'),
              )
              .toList()
            ..sort(
              (a, b) => a.directory == b.directory
                  ? sortKey(a.name).compareTo(sortKey(b.name))
                  : a.directory
                  ? -1
                  : 1,
            );
    } catch (e) {
      error = e is String ? e : '无法读取目录，请检查连接和读取权限';
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  void _enqueue(List<String> paths) {
    final manager = LocalManager();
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
    showQueue();
  }

  Future<void> _select(List<String> names, Set<String> saved) async {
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
    if (!mounted || indices == null || indices.isEmpty) return;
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

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: LocalManager(),
    builder: (context, _) {
      final comic = LocalManager().find(id, ComicType.local);
      final saved = comic?.downloadedChapters.toSet() ?? <String>{};
      final items = entries
          .where((e) => e.name.toLowerCase().contains(query))
          .toList();
      final files = [
        for (final e in items)
          if (!e.directory) e.name,
      ];
      return Column(
        children: [
          Row(
            children: [
              IconButton(
                tooltip: '上一级',
                onPressed: busy || folder.isEmpty
                    ? null
                    : () {
                        final parts = folder.split('/')..removeLast();
                        _list(parts.join('/'));
                      },
                icon: const Icon(Icons.arrow_upward),
              ),
              Expanded(
                child: Text(
                  folder.isEmpty
                      ? (widget.server.bridge ? '服务器目录' : 'WebDAV 根目录')
                      : display,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              if (folder.isEmpty)
                TextButton(
                  onPressed: busy || error != null ? null : manage,
                  child: const Text('目录映射'),
                )
              else
                IconButton(
                  tooltip: '目录映射',
                  onPressed: busy || error != null ? null : manage,
                  icon: const Icon(Icons.folder_copy_outlined),
                ),
              if (files.isNotEmpty)
                TextButton(
                  onPressed: () => _select(files, saved),
                  child: const Text('多选下载'),
                ),
              IconButton(
                tooltip: '筛选当前目录',
                onPressed: busy
                    ? null
                    : () => setState(() {
                        filtering = !filtering;
                        query = '';
                      }),
                icon: Icon(filtering ? Icons.close : Icons.search),
              ),
              IconButton(
                tooltip: '刷新',
                onPressed: busy ? null : () => _list(folder, refresh: true),
                icon: const Icon(Icons.refresh),
              ),
            ],
          ),
          if (filtering)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: TextField(
                autofocus: true,
                decoration: const InputDecoration(hintText: '筛选当前目录'),
                onChanged: (v) =>
                    setState(() => query = v.trim().toLowerCase()),
              ),
            ),
          if (busy) const LinearProgressIndicator(),
          ListenableBuilder(
            listenable: scan,
            builder: (context, _) => scan.busy
                ? InkWell(
                    onTap: manage,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 16,
                        vertical: 6,
                      ),
                      child: Row(
                        children: [
                          const Icon(Icons.folder_open_outlined, size: 18),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              scan.status,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                        ],
                      ),
                    ),
                  )
                : const SizedBox.shrink(),
          ),
          if (LocalManager().downloadingTasks.isNotEmpty)
            ListTile(
              leading: const Icon(Icons.downloading),
              title: const Text('下载队列'),
              trailing: const Icon(Icons.chevron_right),
              onTap: showQueue,
            ),
          Expanded(
            child: items.isEmpty
                ? Center(
                    child: Text(busy ? '读取中…' : error ?? '没有匹配的目录或 CBZ 文件'),
                  )
                : ListView.builder(
                    key: PageStorageKey(folder),
                    itemCount: items.length,
                    itemBuilder: (context, i) {
                      final e = items[i];
                      final path = pathOf(e.name);
                      final ready =
                          !e.directory &&
                          saved.contains(offlineChapterId(path));
                      return ListTile(
                        leading: Icon(
                          e.directory
                              ? Icons.folder_outlined
                              : Icons.menu_book_outlined,
                        ),
                        title: Text(
                          folder.isEmpty && widget.server.bridge
                              ? roots[e.name] ?? e.name
                              : e.name,
                        ),
                        subtitle: e.directory
                            ? null
                            : Text(
                                ready
                                    ? (comic?.isMapped == true
                                          ? '本地已关联 · 点击阅读'
                                          : '手机已下载 · 点击阅读')
                                    : '下载原始 CBZ 到手机',
                              ),
                        trailing: Icon(
                          e.directory
                              ? Icons.chevron_right
                              : ready
                              ? Icons.check_circle_outline
                              : Icons.download_outlined,
                        ),
                        onTap: () =>
                            e.directory ? _list(path) : _open(path, comic),
                      );
                    },
                  ),
          ),
        ],
      );
    },
  );
}
