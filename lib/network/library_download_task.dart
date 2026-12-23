part of 'download.dart';

/// Downloads from Komga or Bridge, independent of any installed source.
class LibraryDownloadTask extends DownloadTask with _TransferSpeedMixin {
  final String scope, seriesId, author;
  final List<String> books;
  LibraryDownloadTask(
    this.scope,
    this.seriesId,
    this.title,
    this.author,
    this.books,
  );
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
  OfflineChapter? _pending;
  @override
  String? get localFolder => _pending?.base.path;

  @override
  void changeStorage(String oldRoot, String newRoot) {
    _pending = null;
  }

  @override
  Future<void> waitForStorageIdle() async {
    await _worker.catchError((_) {});
  }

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
  };
  static LibraryDownloadTask? restore(Map entry) {
    try {
      return LibraryDownloadTask(
        entry['scope'],
        entry['series'],
        entry['title'],
        entry['author'],
        List<String>.from(entry['books']),
      );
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
    pause();
    final manager = LocalManager();
    final first = manager.downloadingTasks.firstOrNull == this;
    manager.removeTask(this);
    _worker.then((_) async {
      if (!manager.isDownloading(id, comicType)) {
        await _pending?.stage.deleteIgnoreError(recursive: true);
      }
    });
    if (first) manager.downloadingTasks.firstOrNull?.resume();
  }

  @override
  void resume() {
    if (!isPaused) return;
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
      if (server == null || server.davOnly || scope != server.cacheScope) {
        throw '请切回原漫画库';
      }
      message = '正在检测本地目录';
      notifyListeners();
      await manager.checkWritable();
      check();
      if (!server.bridge) {
        await server.libraries();
        check();
        if (scope != server.cacheScope) throw '漫画库已更换，请重新选择';
      }
      final detail = await server.seriesDetail(seriesId);
      check();
      if (detail.series.id != seriesId) throw '漫画库返回的系列不匹配';
      final byId = {for (final b in detail.books) b.id: b};
      if (byId.length != detail.books.length) throw '服务器返回重复章节编号';
      final layout = await OfflineLayout.open(
        manager.path,
        detail.series,
        id,
        existing: manager.find(id, comicType)?.directory,
      );
      int threads() => downloadThreadCount(appdata.settings['downloadThreads']);
      for (final (index, bookId) in books.indexed) {
        check();
        final before = manager.find(id, comicType);
        final chapter = offlineChapterId(bookId);
        if (before?.downloadedChapters.contains(chapter) == true) continue;
        final book = byId[bookId];
        if (book == null) throw '章节已变更，请重新选择';
        final output = await layout.target(chapter, book.nameLabel);
        final cache = Directory(
          FilePath.join(App.cachePath, 'offline-staging', id),
        );
        final staged = OfflineChapter(layout.base, book, staging: cache);
        final writer =
            documentPath(layout.base.path) ||
                await staged.stage.exists() ||
                await staged.dest.exists()
            ? staged
            : OfflineChapter(layout.base, book);
        _pending = writer;
        final packed = await chapterPacked(output);
        if (!packed) {
          await writer.save(
            server,
            check: check,
            threads: threads,
            progress: (n, bytes) {
              if (run != _epoch) return;
              onData(bytes);
              progress = (index + n / book.pages) / books.length;
              message =
                  '漫画库 → 手机 · ${index + 1}/${books.length} 章 · $n/${book.pages} 页 · 最多 ${threads()} 线';
              notifyListeners();
            },
          );
        }
        check();
        final artwork = before != null && await before.coverFile.exists()
            ? before.cover
            : await writer.cover(server, seriesId);
        check();
        if (!packed) {
          message = '正在保存 ${output.name}';
          notifyListeners();
          await saveOfflineArchive(
            writer.dest,
            output,
            book.pages,
            info: book.number > 0
                ? (series: title, chapter: book.nameLabel, number: book.number)
                : null,
          );
          check();
        }
        final current = manager.find(id, comicType);
        final previous = current?.chapters?.allChapters ?? <String, String>{};
        final catalog = offlineChapters(detail.books, previous, {
          ...?current?.downloadedChapters,
          chapter,
        });
        final nextKeys = catalog.keys.toList();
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
        if (!packed || await writer.dest.exists()) {
          await writer.dest.deleteIgnoreError(recursive: true);
        }
        _pending = null;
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
          ? storageFailure(e)
          : '下载失败，请检查漫画库连接后继续';
      notifyListeners();
    }
  }
}
