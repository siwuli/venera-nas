part of 'comic_page.dart';

abstract mixin class _ComicPageActions {
  void update();

  ComicDetails get comic;

  Set<int> get downloadedChapterIndexes;

  ComicSource get comicSource => ComicSource.find(comic.sourceKey)!;

  History? get history;

  bool isLiking = false;

  bool isLiked = false;

  void likeOrUnlike() async {
    if (isLiking) return;
    isLiking = true;
    update();
    var res = await comicSource.likeOrUnlikeComic!(comic.id, isLiked);
    if (res.error) {
      App.rootContext.showMessage(message: res.errorMessage!);
    } else {
      isLiked = !isLiked;
    }
    isLiking = false;
    update();
  }

  /// whether the comic is added to local favorite
  bool isAddToLocalFav = false;

  /// whether the comic is favorite on the server
  bool isFavorite = false;

  FavoriteItem _toFavoriteItem() {
    var tags = <String>[];
    for (var e in comic.tags.entries) {
      tags.addAll(e.value.map((tag) => '${e.key}:$tag'));
    }
    return FavoriteItem(
      id: comic.id,
      name: comic.title,
      coverPath: comic.cover,
      author: comic.subTitle ?? comic.uploader ?? '',
      type: comic.comicType,
      tags: tags,
    );
  }

  void openFavPanel() {
    showSideBar(
      App.rootContext,
      _FavoritePanel(
        cid: comic.id,
        type: comic.comicType,
        isFavorite: isFavorite,
        onFavorite: (local, network) {
          if (network != null) {
            isFavorite = network;
          }
          if (local != null) {
            isAddToLocalFav = local;
          }
          update();
        },
        favoriteItem: _toFavoriteItem(),
        updateTime: comic.findUpdateTime(),
      ),
    );
  }

  void quickFavorite() {
    var folder = appdata.settings['quickFavorite'];
    if (folder is! String) {
      return;
    }
    LocalFavoritesManager().addComic(
      folder,
      _toFavoriteItem(),
      null,
      comic.findUpdateTime(),
    );
    isAddToLocalFav = true;
    update();
    App.rootContext.showMessage(message: "Added".tl);
  }

  void share() {
    var text = comic.title;
    if (comic.url != null) {
      text += '\n${comic.url}';
    }
    Share.shareText(text);
  }

  /// read the comic
  ///
  /// [ep] the episode number, start from 1
  ///
  /// [page] the page number, start from 1
  ///
  /// [group] the chapter group number, start from 1
  void read([int? ep, int? page, int? group]) {
    App.rootContext
        .to(
          () => Reader(
            type: comic.comicType,
            cid: comic.id,
            name: comic.title,
            chapters: comic.chapters,
            initialChapter: ep,
            initialPage: page,
            initialChapterGroup: group,
            history: history ?? History.fromModel(model: comic, ep: 0, page: 0),
            author: comic.findAuthor() ?? '',
            tags: comic.plainTags,
          ),
        )
        .then((_) {
          onReadEnd();
        });
  }

  void continueRead() {
    var ep = history?.ep ?? 1;
    var page = history?.page ?? 1;
    var group = history?.group ?? 1;
    read(ep, page, group);
  }

  void onReadEnd();

  Future<bool> _resolveLibraryCopy();
  NasPath? get originalDestination;
  List<LibraryBook>? get knownLibraryBooks;
  String? get knownSeriesId;

  Map<String, SourceCopy> get sourceCopies =>
      LocalManager().mappings.sourceCopies(
        Nas.current?.cacheScope,
        comic.sourceKey,
        comic.id,
        comic.chapters?.ids.toList() ?? [''],
      );

  Set<String> get offlineSaved {
    final server = Nas.current;
    final series = knownSeriesId;
    if (server == null || series == null) return {};
    final books = knownLibraryBooks ?? const <LibraryBook>[];
    final folder = sharedStorageFolder(server.cacheScope, series, books);
    final saved =
        LocalManager()
            .find(
              offlineSeriesId(
                server.cacheScope,
                folder == null ? series : 'files:$folder',
              ),
              ComicType.local,
            )
            ?.downloadedChapters
            .toSet() ??
        <String>{};
    if (folder == null) return saved;
    return {
      for (final book in books)
        if (saved.contains(offlineChapterId(book.storagePath!)))
          offlineChapterId(book.id),
    };
  }

  Map<int, LibraryBook> get mappedBooks {
    final result = <int, LibraryBook>{};
    final ambiguous = <int>{};
    for (final book in knownLibraryBooks ?? const <LibraryBook>[]) {
      final i = book.number - 1;
      if (i < 0 || i >= (comic.chapters?.length ?? 1)) continue;
      if (result.containsKey(i)) ambiguous.add(i);
      result[i] = book;
    }
    result.removeWhere((i, book) => ambiguous.contains(i));
    return result;
  }

  bool _choosingDownload = false;

  void download({bool fill = false, NasPath? destination}) async {
    if (_choosingDownload) return;
    final manager = LocalManager();
    if (manager.isDownloading(comic.id, comic.comicType)) {
      App.rootContext.showMessage(message: "The comic is downloading".tl);
      return;
    }
    _choosingDownload = true;
    try {
      final local = Nas.local;
      final server = Nas.current;
      final key = comic.sourceKey;
      final id = comic.id;
      // A source download to the phone may instead use a mapped Komga book.
      // Verify it before building the selector, even if the page stayed open.
      if (local && !fill && server != null && !server.davOnly) {
        await _resolveLibraryCopy();
        if (server != Nas.current || local != Nas.local) return;
      }
      final original = originalDestination;
      final previous = Nas.knownPaths(key, id);
      final switched =
          !local && previous.isEmpty && Nas.otherServerHas(key, id);
      final target = local
          ? null
          : destination ??
                await Nas.choose(
                  App.rootContext,
                  title: Nas.seriesTitle(comicSource, id, comic.title),
                );
      if (!local && (target == null || server == null)) return;
      if (server != Nas.current || local != Nas.local) return;

      final ids = comic.chapters?.ids.toList() ?? [''];
      final titles = comic.chapters?.titles.toList() ?? [comic.title];
      final saved = manager.find(id, comic.comicType);
      final phone = saved?.downloadedChapters.toSet() ?? <String>{};
      final linked = sourceCopies;
      final locked = <int>{};
      final elsewhere = <int>{};
      final labels = <int, String>{};
      final paths = <String, NasPath>{};
      for (final path in [original, ...previous].nonNulls) {
        paths[path.locationKey] = path;
      }
      bool incomplete = false;
      final here = <String, String>{};
      final others = <String, String>{};
      if (!local && target != null && server != null) {
        final loading = showLoadingDialog(
          App.rootContext,
          message: '核对下载目录',
          barrierDismissible: false,
        );
        try {
          final roots = await server.libraries();
          if (!roots.containsKey(target.root)) throw '目标库不可用';
          Future<Map<String, String>> inspect(NasPath p) => ChapterPreflight(
            server: server,
            root: p.root,
            path: p.relative,
            davDirectory: p.davDirectory,
            source: key,
            id: id,
            chapters: [
              for (final (i, ep) in ids.indexed) (ep: ep, number: i + 1),
            ],
          ).snapshot();
          if (server.bridge && !server.chapterStatus && !server.indexed) {
            incomplete = true;
          } else {
            here.addAll(await inspect(target));
            paths.remove(target.locationKey);
            for (final p in paths.values) {
              if (!roots.containsKey(p.root)) {
                incomplete = true;
                continue;
              }
              try {
                final states = await inspect(p);
                for (final ep in states.keys) {
                  others.putIfAbsent(ep, () => p.targetLabel);
                }
              } catch (_) {
                incomplete = true;
              }
            }
          }
        } finally {
          loading.close();
        }
      }
      final mapped = mappedBooks;
      final series = knownSeriesId;
      final offline = offlineSaved;
      final folder = server == null || series == null
          ? null
          : sharedStorageFolder(
              server.cacheScope,
              series,
              knownLibraryBooks ?? const <LibraryBook>[],
            );
      final fromLibrary = <int, String>{};
      for (final (i, ep) in ids.indexed) {
        final book = mapped[i];
        final onPhone =
            linked.containsKey(ep) ||
            (saved != null && (comic.chapters == null || phone.contains(ep))) ||
            (book != null && offline.contains(offlineChapterId(book.id)));
        final state = here[ep];
        final inLibrary = book != null && original == null && previous.isEmpty;
        if (local && onPhone || state == 'done' || state == 'queued') {
          locked.add(i);
          labels[i] = local
              ? '手机已下载'
              : state == 'queued'
              ? '服务器下载中'
              : '本目录已入库';
        } else if (local &&
            book != null &&
            series != null &&
            server != null &&
            book.id.isNotEmpty &&
            book.pages > 0 &&
            book.pages <= 5000) {
          fromLibrary[i] = folder == null ? book.id : book.storagePath!;
          labels[i] = '从漫画库下载 · 不请求图源';
        } else if (state == 'ready') {
          labels[i] = '已收齐，选中后完成入库';
        } else if (others.containsKey(ep) || inLibrary || (!local && onPhone)) {
          elsewhere.add(i);
          labels[i] = others.containsKey(ep)
              ? '其他目录已有 · ${others[ep]}'
              : inLibrary
              ? '漫画库已有副本'
              : '手机已下载';
        }
      }
      if (server != Nas.current || local != Nas.local) return;
      List<int>? selected;
      if (comic.chapters == null && locked.isNotEmpty) {
        App.rootContext.showMessage(message: labels[0]!);
        return;
      }
      if (comic.chapters != null) {
        await showSideBar(
          App.rootContext,
          _SelectDownloadChapter(
            titles,
            (v) => selected = v,
            locked,
            labels: labels,
            elsewhere: elsewhere,
            destination: local ? '手机本地' : target!.targetLabel,
            selectMissing: fill,
          ),
        );
      } else {
        selected = [0];
      }
      final choice = selected;
      if (choice == null || choice.isEmpty) return;
      final repeats = choice.where(elsewhere.contains).length;
      if (repeats > 0 || incomplete || switched) {
        final proceed = await showDialog<bool>(
          context: App.rootContext,
          builder: (ctx) => AlertDialog(
            title: const Text('确认另存到新位置？'),
            content: Text(
              [
                if (repeats > 0) '已选章节中有 $repeats 章在其他位置已有副本。',
                if (incomplete) '部分位置无法核对，可能已有副本。',
                if (switched) '此漫画在另一台服务器有下载记录，当前漫画库独立核对。',
                '继续会向图源重新获取图片，可能再次消耗额度。原有文件会保留。',
              ].join('\n'),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: const Text('取消'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(ctx, true),
                child: const Text('继续下载'),
              ),
            ],
          ),
        );
        if (proceed != true) return;
      }
      if (server != Nas.current ||
          local != Nas.local ||
          manager.isDownloading(id, comic.comicType)) {
        return;
      }
      final copies = choice
          .where(fromLibrary.containsKey)
          .map((i) => fromLibrary[i]!)
          .toList();
      final online = choice.where((i) => !fromLibrary.containsKey(i)).toList();
      final chosen = comic.chapters == null
          ? null
          : online.map((i) => ids[i]).toList();
      if (local) {
        if (copies.isNotEmpty) {
          final targetSeries = folder == null ? series! : 'files:$folder';
          final offlineId = offlineSeriesId(server!.cacheScope, targetSeries);
          if (manager.isDownloading(offlineId, ComicType.local)) {
            App.rootContext.showMessage(message: '这本漫画正在从漫画库下载');
            return;
          }
          manager.addTask(
            LibraryDownloadTask(
              server.cacheScope,
              targetSeries,
              comic.title,
              comic.findAuthor() ?? '',
              copies,
              storageFolder: folder,
            ),
          );
          if (online.isEmpty) {
            App.rootContext.showMessage(message: '已加入漫画库离线下载队列');
            return;
          }
        }
        manager.addTask(
          ImagesDownloadTask(
            source: comicSource,
            comicId: id,
            comic: comic,
            chapters: chosen,
          ),
        );
      } else {
        manager.addTask(
          NasTask(
            comicSource,
            id,
            comic.title,
            target!,
            comic: comic,
            selected: chosen,
          )..storageScope = server!.cacheScope,
        );
      }
      App.rootContext.showMessage(message: local ? '已加入手机下载队列' : '已加入服务器下载队列');
      update();
    } catch (e) {
      App.rootContext.showMessage(message: e is String ? e : '无法核对章节，请检查连接后重试');
    } finally {
      _choosingDownload = false;
    }
  }

  void onTapTag(String tag, String namespace) {
    var target = comicSource.handleClickTagEvent?.call(namespace, tag);
    var context = App.mainNavigatorKey!.currentContext!;
    target?.jump(context);
  }

  void showMoreActions() {
    var context = App.rootContext;
    showMenuX(context, Offset(context.width - 16, context.padding.top), [
      MenuEntry(
        icon: Icons.copy,
        text: "Copy Title".tl,
        onClick: () {
          Clipboard.setData(ClipboardData(text: comic.title));
          context.showMessage(message: "Copied".tl);
        },
      ),
      MenuEntry(
        icon: Icons.copy_rounded,
        text: "Copy ID".tl,
        onClick: () {
          Clipboard.setData(ClipboardData(text: comic.id));
          context.showMessage(message: "Copied".tl);
        },
      ),
      if (comic.url != null)
        MenuEntry(
          icon: Icons.link,
          text: "Copy URL".tl,
          onClick: () {
            Clipboard.setData(ClipboardData(text: comic.url!));
            context.showMessage(message: "Copied".tl);
          },
        ),
      if (comic.url != null)
        MenuEntry(
          icon: Icons.open_in_browser,
          text: "Open in Browser".tl,
          onClick: () {
            launchUrlString(comic.url!);
          },
        ),
    ]);
  }

  void showComments() {
    showSideBar(
      App.rootContext,
      CommentsPage(data: comic, source: comicSource),
    );
  }

  void starRating() {
    if (!comicSource.isLogged) {
      return;
    }
    var rating = 0.0;
    var isLoading = false;
    showDialog(
      context: App.rootContext,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, setState) => SimpleDialog(
          title: const Text("Rating"),
          alignment: Alignment.center,
          children: [
            SizedBox(
              height: 100,
              child: Center(
                child: SizedBox(
                  width: 210,
                  child: Column(
                    children: [
                      const SizedBox(height: 10),
                      RatingWidget(
                        padding: 2,
                        onRatingUpdate: (value) => rating = value,
                        value: 1,
                        selectable: true,
                        size: 40,
                      ),
                      const Spacer(),
                      Button.filled(
                        isLoading: isLoading,
                        onPressed: () {
                          setState(() {
                            isLoading = true;
                          });
                          comicSource.starRatingFunc!(comic.id, rating.round())
                              .then((value) {
                                if (value.success) {
                                  App.rootContext.showMessage(
                                    message: "Success".tl,
                                  );
                                  Navigator.of(dialogContext).pop();
                                } else {
                                  App.rootContext.showMessage(
                                    message: value.errorMessage!,
                                  );
                                  setState(() {
                                    isLoading = false;
                                  });
                                }
                              });
                        },
                        child: Text("Submit".tl),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
