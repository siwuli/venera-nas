import 'dart:io';
import 'dart:convert';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;
import 'package:venera/foundation/app.dart';
import 'package:venera/foundation/comic_type.dart';
import 'package:venera/foundation/local.dart';
import 'package:venera/network/library_connection.dart';
import 'package:venera/network/dav_cbz.dart';

class WebDavLibrary extends StatefulWidget {
  final LibraryConnection server;
  const WebDavLibrary({super.key, required this.server});
  @override
  State<WebDavLibrary> createState() => _WebDavLibraryState();
}

class _WebDavLibraryState extends State<WebDavLibrary> {
  String folder = '';
  List<({String name, bool directory})> entries = [];
  String? error;
  bool busy = false;
  @override
  void initState() {
    super.initState();
    _list('');
  }

  Future<void> _list(String path) async {
    if (busy) return;
    setState(() {
      busy = true;
      error = null;
      folder = path;
      entries = [];
    });
    try {
      final rows = await widget.server.davList(path);
      entries = rows
          .where((e) => e.directory || e.name.toLowerCase().endsWith('.cbz'))
          .toList();
    } catch (_) {
      error = '无法读取目录，请检查连接和读取权限';
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> _open(String path) async {
    if (busy) return;
    final manager = LocalManager();
    final key = sha256.convert(
      utf8.encode(jsonEncode([widget.server.cacheScope, path])),
    );
    final prefix = 'dav-$key-';
    for (final comic in manager.search('WebDAV')) {
      if (comic.comicType == ComicType.local &&
          comic.directory.startsWith(prefix) &&
          File(p.join(comic.baseDir, comic.cover)).existsSync()) {
        comic.read();
        return;
      }
    }
    setState(() => busy = true);
    Directory? cache, dest;
    try {
      cache = await Directory(App.cachePath).createTemp('dav-');
      final file = File(p.join(cache.path, 'book.cbz'));
      await widget.server.downloadDavBook(path, file);
      dest = await Directory(manager.path).createTemp(prefix);
      final cover = await compute(extractDavPages, (file.path, dest.path));
      final comic = LocalComic(
        id: manager.findValidId(ComicType.local),
        title: [
          if (folder.isNotEmpty) p.posix.basename(folder),
          p.posix.basenameWithoutExtension(path),
        ].join(' · '),
        subtitle: 'WebDAV',
        tags: [],
        comicType: ComicType.local,
        directory: p.basename(dest.path),
        chapters: null,
        downloadedChapters: [],
        cover: cover,
        createdAt: DateTime.now(),
      );
      await manager.add(comic);
      dest = null;
      if (mounted) comic.read();
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(e is String ? e : '保存失败，请检查 CBZ 文件和手机可用空间')),
        );
      }
    } finally {
      for (final dir in [cache, dest].nonNulls) {
        try {
          await dir.delete(recursive: true);
        } on FileSystemException {
          /* Best effort. */
        }
      }
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => Column(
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
              folder.isEmpty ? 'WebDAV 根目录' : folder,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
            ),
          ),
          IconButton(
            tooltip: '刷新',
            onPressed: busy ? null : () => _list(folder),
            icon: const Icon(Icons.refresh),
          ),
        ],
      ),
      if (busy) const LinearProgressIndicator(),
      Expanded(
        child: entries.isEmpty
            ? Center(child: Text(busy ? '读取中…' : error ?? '没有子目录或 CBZ 文件'))
            : ListView.builder(
                itemCount: entries.length,
                itemBuilder: (context, i) {
                  final e = entries[i];
                  final path = [
                    if (folder.isNotEmpty) folder,
                    e.name,
                  ].join('/');
                  return ListTile(
                    enabled: !busy,
                    leading: Icon(
                      e.directory ? Icons.folder_outlined : Icons.menu_book,
                    ),
                    title: Text(e.name),
                    subtitle: e.directory ? null : const Text('首次打开会保存到手机'),
                    onTap: () => e.directory ? _list(path) : _open(path),
                  );
                },
              ),
      ),
    ],
  );
}
