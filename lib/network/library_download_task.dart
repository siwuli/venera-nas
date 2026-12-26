part of 'download.dart';

/// Different entry points into one Bridge folder share one offline identity.
/// Keep existing Komga-keyed series and queued tasks on their original IDs.
String? sharedStorageFolder(
  String scope,
  String series,
  List<LibraryBook> books,
) {
  if (books.isEmpty) return null;
  final folders = <String>{};
  for (final book in books) {
    final path = book.storagePath;
    if (path == null || !path.contains('/')) return null;
    folders.add(path.substring(0, path.lastIndexOf('/')));
  }
  if (folders.length != 1) return null;
  final old = offlineSeriesId(scope, series);
  final manager = LocalManager();
  if (manager.isDownloading(old, ComicType.local) ||
      manager.find(old, ComicType.local) != null) {
    return null;
  }
  return folders.single;
}

/// Downloads from Komga or storage, independent of any installed source.
class LibraryDownloadTask extends DownloadTask with _TransferSpeedMixin {
  final String scope, seriesId, author;
  final List<String> books;
  final String? storageFolder;
  LibraryDownloadTask(
    this.scope,
    this.seriesId,
    this.title,
    this.author,
    this.books, {
    this.storageFolder,
  });
  @override
  final String title;
  @override
  String get id => offlineSeriesId(scope, seriesId);
  @override
  ComicType get comicType => ComicType.local;
  @override
  String? get cover => null;
  @override
  String message = '漫画库 → 手机';
  @override
  bool isError = false;
  @override
  bool isPaused = true;
  @override
  double progress = 0;
  @override
  int get speed => currentSpeed;
  int _epoch = 0;
  Future<void> _worker = Future.value();
  String? _folder;
  String? _artwork;
  Future<void>? _cancellation;
  String get _cache => FilePath.join(App.cachePath, 'offline-staging', id);
  @override
  LocalComic toLocalComic() => LocalManager().find(id, comicType)!;
  @override
  Map<String, dynamic> toJson() => {
    'type': 'LibraryDownloadTask',
    'scope': scope,
    'series': seriesId,
    'title': title,
    'author': author,
    'books': books,
    if (storageFolder != null) 'storageFolder': storageFolder,
    'folder': _folder,
    'artwork': _artwork,
  };
  static LibraryDownloadTask? restore(Map entry) {
    try {
      return LibraryDownloadTask(
          entry['scope'],
          entry['series'],
          entry['title'],
          entry['author'],
          List<String>.from(entry['books']),
          storageFolder: entry['storageFolder'] as String?,
        )
        .._folder = entry['folder'] as String?
        .._artwork = entry['artwork'] as String?;
    } catch (_) {
      return null;
    }
  }

  @override
  void pause() {
    _epoch++;
    stopRecorder();
    isPaused = true;
    message = '已暂停 · 已保存的页面会保留';
    notifyListeners();
  }

  @override
  void cancel() {
    cancelAndWait().catchError((Object error) {
      isError = true;
      message = '清理失败，请重试 · $error';
      notifyListeners();
    });
  }

  Future<void> cancelAndWait() =>
      _cancellation ??= _discard().catchError((Object error) {
        _cancellation = null;
        throw error;
      });

  Future<void> _discard() async {
    final wasRunning = !isPaused;
    pause();
    final manager = LocalManager();
    await _worker;
    final existing = manager.find(id, comicType);
    final folder = existing?.directory ?? _folder;
    final keys = books.map(offlineChapterId).toSet();
    await OfflineLayout.removeStaging(_cache, keys);
    if (folder != null &&
        !folder.startsWith('/') &&
        !folder.contains(r'\') &&
        !folder.contains(':') &&
        folder
            .split('/')
            .every((part) => part.isNotEmpty && part != '.' && part != '..')) {
      final base = FilePath.join(manager.path, folder);
      if (existing == null) {
        await OfflineLayout.removeSeries(
          base,
          id,
          keys.toList(),
          _artwork ?? '',
          onlySelected: true,
        );
      } else {
        await OfflineLayout.discardUnpublished(
          base,
          id,
          keys,
          existing.downloadedChapters.toSet(),
        );
      }
    }
    final first = identical(manager.downloadingTasks.firstOrNull, this);
    manager.removeTask(this);
    if (first && wasRunning) manager.downloadingTasks.firstOrNull?.resume();
  }

  @override
  void resume() {
    if (!isPaused || _cancellation != null) return;
    final run = ++_epoch;
    isPaused = false;
    isError = false;
    message = '正在核对手机已下载章节';
    runRecorder();
    notifyListeners();
    _worker = _worker.then((_) => _download(run));
  }

  Future<void> _download(int run) async {
    final manager = LocalManager();
    final server = Nas.current;
    void check() {
      if (run != _epoch || server != Nas.current) throw '任务已暂停或连接已变化';
    }

    try {
      check();
      if (server == null ||
          scope != server.cacheScope ||
          (server.davOnly && storageFolder == null)) {
        throw '请切回原漫画库';
      }
      final roots = await server.libraries();
      check();
      if (scope != server.cacheScope) throw '漫画库已更换，请重新选择';
      final tags = <String, String>{};
      final detail = storageFolder != null
          ? await server.storageDetail(storageFolder!, roots, tags: tags)
          : await server.seriesDetail(seriesId);
      check();
      if (detail.series.id != seriesId) throw '漫画库返回的系列不匹配';
      final byId = {for (final b in detail.books) b.id: b};
      if (byId.length != detail.books.length) throw '服务器返回重复章节编号';
      var old = manager.find(id, comicType);
      final mapping = storageFolder == null
          ? null
          : manager.mappings
                .plan(server, roots, manager.path)
                .where((m) => m.includes(storageFolder!))
                .firstOrNull;
      // A tap can arrive before background discovery reaches this series.
      // Check this one directory before creating a duplicate "(2)" folder.
      if (mapping != null &&
          old == null &&
          await Directory(mapping.local).exists()) {
        final folder = storageFolder!;
        final dir = await mapping.directory(folder);
        if (await dir.exists()) {
          final scanner = MappingScanner(
            server,
            mapping,
            check: check,
            status: (_) {},
          );
          await for (final found in scanner.scan(onlyFolder: folder)) {
            check();
            manager.indexFolder(mapping, found, title, task: this);
          }
          check();
          if (scanner.errors > 0 || scanner.unreadable > 0) {
            throw '无法核对本地文件，请先检查目录权限';
          }
          if (scanner.foreign > 0) throw '该目录属于其他漫画库，请检查目录映射';
          old = manager.find(id, comicType);
        }
      }
      final mapped =
          mapping != null && (old == null ? !mapping.automatic : old.isMapped);
      if (!mapped && old?.isMapped == true) throw '请先恢复目录映射，再补下载';
      final layout = mapped
          ? OfflineLayout.mapped(
              await mapping.directory(storageFolder!, create: true),
              id,
            )
          : await OfflineLayout.open(
              manager.path,
              detail.series,
              id,
              existing: old?.directory,
            );
      if (old?.isMapped == true && layout.relative != old!.directory) {
        throw '映射已更改，请先重新扫描';
      }
      final external = mapped || documentPath(layout.base.path);
      _folder = layout.relative;
      await manager.saveCurrentDownloadingTasks();
      int threads() => downloadThreadCount(appdata.settings['downloadThreads']);
      for (final (index, bookId) in books.indexed) {
        check();
        final before = manager.find(id, comicType);
        final chapter = offlineChapterId(bookId);
        if (before?.downloadedChapters.contains(chapter) == true) continue;
        final book = byId[bookId];
        if (book == null) throw '章节已变更，请重新选择';
        final output = await layout.target(
          chapter,
          book.nameLabel,
          originalName: book.storagePath?.split('/').last,
        );
        final writer = OfflineChapter(
          layout.base,
          book,
          staging: external ? Directory(_cache) : null,
        );
        final direct =
            book.cbz != false && (!server.bridge || server.originalFile);
        final archive = OriginalArchive(
          Directory(
            FilePath.join(
              external ? _cache : layout.base.path,
              '.partial-$chapter-0',
            ),
          ),
          book,
        );
        final packed = await chapterPacked(
          output,
          pages: book.pages,
          cacheRoot: App.cachePath,
          original: direct,
        );
        final needCover = before == null || !await before.coverFile.exists();
        final streaming = direct && external;
        String? newCover;
        if (!packed && direct) {
          message = '正在连接 · ${output.name}';
          notifyListeners();
          final clock = Stopwatch()..start();
          var last = -500;
          await archive.fetch(
            server,
            check: check,
            document: streaming ? output : null,
            beforePublish: () async {
              message = '检查章节 · ${output.name}';
              notifyListeners();
              final image = await archive.inspect(needCover);
              check();
              if (needCover) {
                newCover = await writer.cover(
                  server,
                  seriesId,
                  original: image,
                  storage: storageFolder != null,
                );
                _artwork = newCover;
              }
            },
            onVerify: (done, total) {
              if (run != _epoch || total <= 0) return;
              if (done != 0 &&
                  done != total &&
                  clock.elapsedMilliseconds - last < 200) {
                return;
              }
              last = clock.elapsedMilliseconds;
              progress = (index + 0.9 + 0.1 * done / total) / books.length;
              message =
                  '校验文件 · ${index + 1}/${books.length} 章 · ${(done * 100 / total).floor()}%';
              notifyListeners();
            },
            progress: (saved, total, delta) {
              if (run != _epoch) return;
              onData(delta);
              if (saved != total && clock.elapsedMilliseconds - last < 200) {
                return;
              }
              last = clock.elapsedMilliseconds;
              progress =
                  (index +
                      (total > 0 ? saved / total : 0) * (streaming ? 0.9 : 1)) /
                  books.length;
              final size = total > 0
                  ? '${bytesToReadableString(saved)}/${bytesToReadableString(total)} · ${(saved * 100 / total).floor()}%'
                  : bytesToReadableString(saved);
              final phase = streaming
                  ? (delta == 0 && saved > 0 ? '写入已下载部分' : '下载并写入')
                  : '原文件直传';
              message = '$phase · ${index + 1}/${books.length} 章 · $size';
              notifyListeners();
            },
          );
          check();
        } else if (!packed) {
          await writer.save(
            server,
            check: check,
            threads: threads,
            progress: (n, bytes) {
              if (run != _epoch) return;
              onData(bytes);
              progress = (index + n / book.pages) / books.length;
              message =
                  '${book.cbz == false ? "格式转换" : "旧版接收服务"} · ${index + 1}/${books.length} 章 · $n/${book.pages} 页';
              notifyListeners();
            },
          );
        }
        check();
        final artwork = !needCover
            ? before.cover
            : newCover ??
                  await writer.cover(
                    server,
                    seriesId,
                    storage: storageFolder != null,
                  );
        _artwork = artwork;
        if (before == null) await manager.saveCurrentDownloadingTasks();
        check();
        if (!packed && !streaming) {
          message = '正在保存 ${output.name}';
          notifyListeners();
          if (direct) {
            await archive.publish(output);
          } else {
            await saveOfflineArchive(
              writer.dest,
              output,
              book.pages,
              info: book.number > 0
                  ? (
                      series: title,
                      chapter: book.nameLabel,
                      number: book.number,
                    )
                  : null,
            );
          }
          check();
        }
        final current = manager.find(id, comicType);
        final previous = current?.chapters?.allChapters ?? <String, String>{};
        final catalog = offlineChapters(detail.books, previous, {
          ...?current?.downloadedChapters,
          chapter,
        });
        final nextKeys = catalog.keys.toList();
        if (mapped) {
          manager.mappings.track(id, scope, storageFolder!, layout.relative);
          manager.mappings.assign(id, chapter, output.path);
        }
        if (storageFolder != null) {
          final filename = bookId.split('/').last;
          manager.mappings.identify(
            id,
            chapter,
            scope,
            storageFolder!,
            storageIdentity(
              server.bridge,
              storageFolder!,
              filename,
              tags[filename],
            ),
          );
        }
        await manager.add(
          LocalComic(
            id: id,
            title: title,
            subtitle: author,
            tags: const ['漫画库离线'],
            directory: layout.relative,
            chapters: ComicChapters(catalog),
            cover: artwork,
            comicType: comicType,
            downloadedChapters: nextKeys,
            createdAt: current?.createdAt ?? DateTime.now(),
          ),
        );
        manager.remapOfflineHistory(id, previous.keys.toList(), nextKeys);
        if (await archive.stage.exists()) {
          await archive.stage.deleteIgnoreError(recursive: true);
        }
        if (direct && await writer.stage.exists()) {
          await writer.stage.deleteIgnoreError(recursive: true);
        }
        if (!packed || await writer.dest.exists()) {
          await writer.dest.deleteIgnoreError(recursive: true);
        }
      }
      check();
      stopRecorder();
      progress = 1;
      manager.completeTask(this);
      App.rootNavigatorKey.currentContext?.showMessage(
        message: '已保存到本地 · $title',
      );
    } catch (e) {
      if (run != _epoch) return;
      stopRecorder();
      isPaused = isError = true;
      message = e is String
          ? e
          : e is FileSystemException
          ? '本地读写失败 · ${e.osError?.message ?? e.message}'
          : '下载失败，请检查漫画库连接后继续';
      notifyListeners();
    }
  }
}
