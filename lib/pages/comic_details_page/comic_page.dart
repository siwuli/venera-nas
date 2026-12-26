import 'package:venera/network/nas.dart';
import 'package:venera/network/storage_mapping.dart';
import 'chapter_selection.dart';
import 'package:venera/network/chapter_preflight.dart';
import 'package:venera/network/download_inventory.dart';
import 'package:venera/network/library_offline.dart';
import 'package:venera/pages/library_page.dart';
import 'package:venera/network/nas_library.dart';
import 'package:venera/network/library_models.dart';
import 'dart:async';
import 'dart:ui';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:photo_view/photo_view.dart';
import 'package:shimmer_animation/shimmer_animation.dart';
import 'package:sliver_tools/sliver_tools.dart';
import 'package:url_launcher/url_launcher_string.dart';
import 'package:venera/components/components.dart';
import 'package:venera/components/rich_comment_content.dart';
import 'package:venera/foundation/app.dart';
import 'package:venera/foundation/appdata.dart';
import 'package:venera/foundation/comic_source/comic_source.dart';
import 'package:venera/foundation/comic_type.dart';
import 'package:venera/foundation/consts.dart';
import 'package:venera/foundation/favorites.dart';
import 'package:venera/foundation/history.dart';
import 'package:venera/foundation/image_provider/cached_image.dart';
import 'package:venera/foundation/local.dart';
import 'package:venera/foundation/res.dart';
import 'package:venera/network/download.dart';
import 'package:venera/network/cache.dart';
import 'package:venera/pages/favorites/favorites_page.dart';
import 'package:venera/pages/reader/reader.dart';
import 'package:venera/utils/file_type.dart';
import 'package:venera/utils/io.dart';
import 'package:venera/utils/tags_translation.dart';
import 'package:venera/utils/translations.dart';
import 'dart:math' as math;

part 'comments_page.dart';

part 'chapters.dart';

part 'thumbnails.dart';

part 'favorite.dart';

part 'comments_preview.dart';

part 'actions.dart';

part 'cover_viewer.dart';

class ComicPage extends StatefulWidget {
  const ComicPage({
    super.key,
    required this.id,
    required this.sourceKey,
    this.cover,
    this.title,
    this.heroID,
  });

  final String id;

  final String sourceKey;

  final String? cover;

  final String? title;

  final int? heroID;

  @override
  State<ComicPage> createState() => _ComicPageState();
}

class _ComicPageState extends LoadingState<ComicPage, ComicDetails>
    with WidgetsBindingObserver, _ComicPageActions {
  @override
  History? history;

  bool showAppbarTitle = false;

  var scrollController = ScrollController();

  bool isDownloaded = false;

  bool showFAB = false;

  String? _librarySeriesId;

  List<LibraryBook>? _libraryBooks;
  NasPath? _originalPath;
  @override
  NasPath? get originalDestination => _originalPath;
  @override
  String? get knownSeriesId => _librarySeriesId;
  @override
  List<LibraryBook>? get knownLibraryBooks => _libraryBooks;
  bool _checkingLibrary = true;
  int _lookup = 0;
  Set<int> _serverChapters = const {};
  Timer? _scanRefresh;
  bool _lookupFailed = false;
  bool _filling = false;

  NasPath? _verifiedPath(LibrarySeries series) {
    final dest = series.destination;
    if (dest != null) {
      final parts = dest['path']?.split('/');
      if (parts == null ||
          parts.isEmpty ||
          parts.last != series.name ||
          parts.any(
            (s) => s.isEmpty || s.startsWith('.') || s.contains('\\'),
          ) ||
          dest['root'] == null) {
        return null;
      }
      return NasPath(
        dest['root']!,
        parts.take(parts.length - 1).join('/'),
        parts.last,
        '',
        dest['label'] ?? '',
      );
    }
    final saved = Nas.destinationFor(widget.sourceKey, widget.id);
    return saved?.series == series.name ? saved : null;
  }

  Future<void> _fillMissing() async {
    if (_filling || _checkingLibrary) return;
    setState(() => _filling = true);
    try {
      if (!await _resolveLibraryCopy() || !mounted) return;
      if (_missingChapterCount == 0) return;
      if (_downloadedChapterIndexes.isEmpty) {
        context.showMessage(message: '原有章节已移除，请重新选择要下载的章节');
        return;
      }
      download(fill: true, destination: Nas.local ? null : _originalPath);
    } finally {
      if (mounted) setState(() => _filling = false);
    }
  }

  void _clearDownloadStatus({bool failed = false}) {
    _serverChapters = const {};
    _librarySeriesId = null;
    _libraryBooks = null;
    _originalPath = null;
    _lookupFailed = failed;
    _checkingLibrary = false;
  }

  @override
  Future<bool> _resolveLibraryCopy() async {
    if (!mounted || data == null) return false;
    final serial = ++_lookup;
    final server = Nas.current;
    final source = widget.sourceKey;
    final id = widget.id;
    final previous =
        _librarySeriesId ?? NasLibrary.seriesIdForSource(source, id);
    var remembered = Nas.knownPaths(source, id).firstOrNull;
    if (remembered == null && server != null) {
      final folder = sourceCopies.values.firstOrNull?.folder;
      if (folder != null && folder.isNotEmpty) {
        final parts = folder.split('/');
        final root = server.bridge ? parts.removeAt(0) : 'webdav';
        if (parts.isNotEmpty) {
          final series = parts.removeLast();
          remembered = NasPath(root, parts.join('/'), series);
        }
      }
    }
    final episodes = comic.chapters?.ids.toList() ?? [''];
    bool current() => mounted && serial == _lookup && server == Nas.current;
    if (server == null ||
        (remembered == null && (source != 'jm' || server.davOnly))) {
      setState(() => _clearDownloadStatus());
      return true;
    }
    setState(() {
      _checkingLibrary = true;
      _lookupFailed = false;
    });
    try {
      final roots = await server.libraries();
      if (!current()) return false;
      if (remembered != null &&
          server.bridge &&
          !roots.containsKey(remembered.root)) {
        throw '目标库不可用';
      }

      // Re-resolve the path every time. A series ID from an earlier Komga scan
      // may have disappeared or been replaced. Never fall back to reading cache.
      ({LibrarySeries series, List<LibraryBook> books})? detail;
      var catalogFailed = false;
      if (!server.davOnly) {
        try {
          final seriesId = await NasLibrary.findSeriesForSource(
            sourceKey: source,
            id: id,
            refresh: true,
            reportErrors: true,
            verifiedRoots: roots,
          );
          if (!current()) return false;
          if (seriesId != null) detail = await server.seriesDetail(seriesId);
        } catch (_) {
          catalogFailed = true;
        }
      }
      if (!current()) return false;
      final linked = detail == null ? null : _verifiedPath(detail.series);
      final path = linked ?? remembered;
      // Verify app-managed directories against the same batched filesystem
      // checks as the selector. Manually imported books may use arbitrary names.
      final canInspect =
          path != null &&
          (server.bridge ? server.chapterStatus : server.hasDav) &&
          (remembered != null ||
              (source == 'jm' &&
                  detail != null &&
                  detail.books.isNotEmpty &&
                  detail.books.every(
                    (b) =>
                        b.name.replaceFirst(
                          RegExp(r'\.cbz$', caseSensitive: false),
                          '',
                        ) ==
                        b.number.toString().padLeft(2, '0'),
                  )));
      if (catalogFailed && !canInspect) throw '漫画库暂时不可用';
      final inventory = await DownloadInventory.inspect(
        episodes: episodes,
        liveBooks: detail?.books ?? const [],
        destination: canInspect
            ? ChapterPreflight(
                server: server,
                source: source,
                id: id,
                root: path.root,
                path: path.relative,
                davDirectory: path.davDirectory,
                chapters: [
                  for (final (i, ep) in episodes.indexed)
                    (ep: ep, number: i + 1),
                ],
              )
            : null,
      );
      if (!current()) return false;
      if (detail != null && inventory.readable.isNotEmpty) {
        NasLibrary.cacheSeries(detail.series, inventory.readable);
      } else if (!catalogFailed &&
          (inventory.saved.isEmpty || detail == null)) {
        NasLibrary.forgetMissingSeries(source, id, previous);
      }
      setState(() {
        _serverChapters = inventory.saved;
        _librarySeriesId = inventory.readable.isEmpty
            ? null
            : detail?.series.id;
        _libraryBooks = inventory.readable.isEmpty ? null : inventory.readable;
        _originalPath = path;
        _checkingLibrary = false;
        _lookupFailed = false;
      });
      return true;
    } catch (_) {
      if (current()) setState(() => _clearDownloadStatus(failed: true));
      return false;
    }
  }

  Set<int> get _phoneChapters {
    final linked = sourceCopies;
    final saved = LocalManager().find(comic.id, comic.comicType);
    final have = saved?.downloadedChapters.toSet() ?? <String>{};
    final ids = comic.chapters?.ids.toList() ?? [''];
    final result = <int>{
      for (final (i, ep) in ids.indexed)
        if (linked.containsKey(ep) ||
            (saved != null && (comic.chapters == null || have.contains(ep))))
          i,
    };
    final offline = offlineSaved;
    if (offline.isNotEmpty) {
      for (final e in mappedBooks.entries) {
        if (offline.contains(offlineChapterId(e.value.id))) result.add(e.key);
      }
    }
    return result;
  }

  Set<int> get _downloadedChapterIndexes =>
      Nas.local ? _phoneChapters : _serverChapters;

  int get _missingChapterCount {
    final count = comic.chapters?.length ?? 1;
    return count - _downloadedChapterIndexes.length;
  }

  Widget _libraryStatus(bool complete, bool partial, int missing) {
    final colors = context.colorScheme;
    final total = comic.chapters?.length ?? 1;
    final busy = LocalManager().isDownloading(comic.id, comic.comicType);
    final unknown = !Nas.local && _lookupFailed;
    final onPhone = Nas.local ? 0 : _phoneChapters.length;
    final color = complete
        ? colors.primary
        : partial
        ? colors.tertiary
        : colors.onSurfaceVariant;
    final text = busy
        ? '下载中'
        : _checkingLibrary || _filling
        ? '正在检查漫画库'
        : unknown
        ? '暂时无法核对章节'
        : complete
        ? Nas.local
              ? '已下载到手机'
              : '已入库'
        : partial
        ? Nas.local
              ? '手机部分已下载'
              : '服务器部分已入库'
        : Nas.current?.davOnly == true && !Nas.local && _originalPath == null
        ? 'WebDAV · 下载前核对章节'
        : Nas.local
        ? '未下载'
        : '服务器未入库';
    return Container(
      margin: const EdgeInsets.fromLTRB(16, 8, 16, 4),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(14),
      ),
      child: Row(
        children: [
          Icon(
            complete
                ? Icons.cloud_done_outlined
                : partial
                ? Icons.library_add_outlined
                : Icons.cloud_outlined,
            size: 19,
            color: color,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  text,
                  style: TextStyle(color: color, fontWeight: FontWeight.w600),
                ),
                if (onPhone > 0)
                  Text(
                    '手机已下载 $onPhone / $total 章',
                    style: Theme.of(context).textTheme.labelMedium,
                  ),
              ],
            ),
          ),
          if (!busy && !_checkingLibrary && (complete || partial))
            Text(
              '${total - missing} / $total 章',
              style: Theme.of(context).textTheme.labelMedium,
            ),
          if (Nas.current != null)
            IconButton(
              tooltip: '重新检查漫画库',
              visualDensity: VisualDensity.compact,
              onPressed: _checkingLibrary ? null : _resolveLibraryCopy,
              icon: const Icon(Icons.refresh, size: 18),
            ),
        ],
      ),
    );
  }

  @override
  Set<int> get downloadedChapterIndexes => _downloadedChapterIndexes;

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed &&
        mounted &&
        ModalRoute.of(context)?.isCurrent == true) {
      unawaited(_resolveLibraryCopy());
    }
  }

  void _onNasChanged() {
    _scanRefresh?.cancel();
    unawaited(_resolveLibraryCopy());
    _scanRefresh = Timer(const Duration(seconds: 7), () {
      if (mounted && !_checkingLibrary) unawaited(_resolveLibraryCopy());
    });
  }

  Future<void> _openDownloadLibrary() async {
    if (!await _resolveLibraryCopy() || !mounted) return;
    final seriesId = _librarySeriesId;
    if (seriesId == null) {
      context.showMessage(message: '漫画库中已没有可下载的章节');
      return;
    }
    await context.to(
      () => LibrarySeriesPage(seriesId: seriesId, title: comic.title),
    );
    if (mounted) unawaited(_resolveLibraryCopy());
  }

  Future<void> _openLibraryCopy() async {
    final seriesId =
        _librarySeriesId ??
        NasLibrary.seriesIdForSource(widget.sourceKey, widget.id);
    if (seriesId == null) return;
    final detail = await NasLibrary.ensureSeries(seriesId);
    if (!mounted) return;
    if (detail == null) {
      App.rootContext.showMessage(message: '暂时无法读取漫画库');
      return;
    }
    final series = detail.series;
    final books = detail.books;
    if (books.isEmpty) {
      App.rootContext.showMessage(message: '漫画库中没有可阅读的章节');
      return;
    }
    final identity = NasLibrary.historyIdentityOf(series);
    final entry =
        HistoryManager().find(identity.id, identity.type) ??
        NasLibrary.historyFor(series);
    final resume = resumeChapter(books, entry.ep, entry.page);
    await context.to(
      () => Reader(
        type: ComicType.nasLibrary,
        cid: series.id,
        name: entry.title.isNotEmpty ? entry.title : series.name,
        chapters: NasLibrary.chaptersOf(books),
        history: entry,
        libraryBooks: books,
        initialChapter: resume.position,
        initialPage: resume.page,
        author: series.authors,
        tags: const [],
      ),
    );
    if (!mounted) return;
    unawaited(_resolveLibraryCopy());
    history = HistoryManager().find(identity.id, identity.type) ?? entry;
    update();
  }

  @override
  void onReadEnd() {
    if (!mounted) return;
    unawaited(_resolveLibraryCopy());
    history ??= HistoryManager().find(
      widget.id,
      ComicType(widget.sourceKey.hashCode),
    );
    update();
  }

  @override
  Widget buildLoading() {
    return _ComicPageLoadingPlaceHolder(
      cover: widget.cover,
      title: widget.title,
      sourceKey: widget.sourceKey,
      cid: widget.id,
      heroID: widget.heroID,
    );
  }

  @override
  Widget buildError() {
    final localDownloaded = LocalManager().isDownloaded(
      widget.id,
      ComicType.fromKey(widget.sourceKey),
    );
    final libraryId =
        _librarySeriesId ??
        NasLibrary.seriesIdForSource(widget.sourceKey, widget.id);
    Widget? action;
    if (libraryId != null) {
      action = FilledButton.tonal(
        onPressed: _openLibraryCopy,
        child: Text(_libraryBooks == null ? '打开漫画库' : '已入库 · 阅读'),
      );
    } else if (localDownloaded) {
      action = FilledButton.tonal(
        child: Text("Read".tl),
        onPressed: () {
          final localComic = LocalManager().find(
            widget.id,
            ComicType.fromKey(widget.sourceKey),
          );
          if (localComic == null) {
            context.showMessage(message: "Local comic not found".tl);
            return;
          }
          localComic.read();
        },
      );
    }
    return NetworkError(message: error!, retry: retry, action: action);
  }

  @override
  void initState() {
    scrollController.addListener(onScroll);
    super.initState();
    _librarySeriesId = NasLibrary.seriesIdForSource(
      widget.sourceKey,
      widget.id,
    );
    WidgetsBinding.instance.addObserver(this);
    Nas.changed.addListener(_onNasChanged);
    LocalManager().addListener(update);
  }

  @override
  void dispose() {
    _scanRefresh?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    Nas.changed.removeListener(_onNasChanged);
    LocalManager().removeListener(update);
    scrollController.removeListener(onScroll);
    super.dispose();
  }

  @override
  void update() {
    setState(() {});
  }

  @override
  ComicDetails get comic => data!;

  void onScroll() {
    var offset =
        scrollController.position.pixels -
        scrollController.position.minScrollExtent;
    var showFAB = offset > 0;
    if (showFAB != this.showFAB) {
      setState(() {
        this.showFAB = showFAB;
      });
    }
    if (offset > 100) {
      if (!showAppbarTitle) {
        setState(() {
          showAppbarTitle = true;
        });
      }
    } else {
      if (showAppbarTitle) {
        setState(() {
          showAppbarTitle = false;
        });
      }
    }
  }

  var isFirst = true;

  @override
  Widget buildContent(BuildContext context, ComicDetails data) {
    return Scaffold(
      floatingActionButton: showFAB
          ? FloatingActionButton(
              onPressed: () {
                scrollController.animateTo(
                  0,
                  duration: const Duration(milliseconds: 200),
                  curve: Curves.ease,
                );
              },
              child: const Icon(Icons.arrow_upward),
            )
          : null,
      body: SmoothCustomScrollView(
        controller: scrollController,
        slivers: [
          ...buildTitle(),
          buildActions(),
          buildDescription(),
          buildInfo(),
          buildChapters(),
          buildComments(),
          buildThumbnails(),
          buildRecommend(),
          SliverPadding(
            padding: EdgeInsets.only(
              bottom: context.padding.bottom + 80,
            ), // Add additional padding for FAB
          ),
        ],
      ),
    );
  }

  @override
  Future<Res<ComicDetails>> loadData() async {
    if (widget.sourceKey == NasLibrary.sourceKey) {
      if (isFirst) {
        isFirst = false;
        Future.microtask(() {
          App.rootContext.to(
            () => ReaderWithLoading(
              id: widget.id,
              sourceKey: NasLibrary.sourceKey,
            ),
          );
          App.mainNavigatorKey!.currentContext!.pop();
        });
      }
      await Future.delayed(const Duration(milliseconds: 200));
      return const Res.error('Nas library');
    }
    if (widget.sourceKey == 'local') {
      var localComic = LocalManager().find(widget.id, ComicType.local);
      if (localComic == null) {
        return const Res.error('Local comic not found');
      }
      var history = HistoryManager().find(widget.id, ComicType.local);
      if (isFirst) {
        Future.microtask(() {
          App.rootContext.to(() {
            return Reader(
              type: ComicType.local,
              cid: widget.id,
              name: localComic.title,
              chapters: localComic.chapters,
              initialPage: history?.page,
              initialChapter: history?.ep,
              initialChapterGroup: history?.group,
              history:
                  history ??
                  History.fromModel(model: localComic, ep: 0, page: 0),
              author: localComic.subTitle ?? '',
              tags: localComic.tags,
            );
          });
          App.mainNavigatorKey!.currentContext!.pop();
        });
        isFirst = false;
      }
      await Future.delayed(const Duration(milliseconds: 200));
      return const Res.error('Local comic');
    }
    var comicSource = ComicSource.find(widget.sourceKey);
    if (comicSource == null) {
      return const Res.error('Comic source not found');
    }
    isAddToLocalFav = LocalFavoritesManager().isExist(
      widget.id,
      ComicType(widget.sourceKey.hashCode),
    );
    history = HistoryManager().find(
      widget.id,
      ComicType(widget.sourceKey.hashCode),
    );
    return comicSource.loadComicInfo!(widget.id);
  }

  @override
  Future<void> onDataLoaded() async {
    unawaited(_resolveLibraryCopy());
    isLiked = comic.isLiked ?? false;
    isFavorite = comic.isFavorite ?? false;
    // For sources with multi-folder favorites, prefer querying folders to get accurate favorite status
    // Some sources may not set isFavorite reliably when multi-folder is enabled
    if (comicSource.favoriteData?.loadFolders != null && comicSource.isLogged) {
      var res = await comicSource.favoriteData!.loadFolders!(comic.id);
      if (!res.error) {
        if (res.subData is List) {
          var list = List<String>.from(res.subData);
          isFavorite = list.isNotEmpty;
          update();
        }
      }
    }
    if (comic.chapters == null) {
      isDownloaded = LocalManager().isDownloaded(comic.id, comic.comicType, 0);
    }
  }

  Iterable<Widget> buildTitle() sync* {
    yield SliverAppbar(
      title: AnimatedOpacity(
        opacity: showAppbarTitle ? 1.0 : 0.0,
        duration: const Duration(milliseconds: 200),
        child: Text(comic.title),
      ),
      actions: [
        IconButton(
          onPressed: showMoreActions,
          icon: const Icon(Icons.more_horiz),
        ),
      ],
    );

    yield const SliverPadding(padding: EdgeInsets.only(top: 8));

    yield SliverLazyToBoxAdapter(
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const SizedBox(width: 16),
          GestureDetector(
            onTap: () => _viewCover(context),
            onLongPress: () => _saveCover(context),
            child: Hero(
              tag: "cover${widget.heroID}",
              child: Container(
                decoration: BoxDecoration(
                  color: context.colorScheme.primaryContainer,
                  borderRadius: BorderRadius.circular(8),
                  boxShadow: [
                    BoxShadow(
                      color: context.colorScheme.outlineVariant,
                      blurRadius: 1,
                      offset: const Offset(0, 1),
                    ),
                  ],
                ),
                height: 144,
                width: 144 * 0.72,
                clipBehavior: Clip.antiAlias,
                child: AnimatedImage(
                  image: CachedImageProvider(
                    widget.cover ?? comic.cover,
                    sourceKey: comic.sourceKey,
                    cid: comic.id,
                  ),
                  width: double.infinity,
                  height: double.infinity,
                ),
              ),
            ),
          ),
          const SizedBox(width: 16),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                SelectableText(comic.title, style: ts.s18),
                if (comic.subTitle != null)
                  SelectableText(
                    comic.subTitle!,
                    style: ts.s14,
                  ).paddingVertical(4),
                Text(
                  (ComicSource.find(comic.sourceKey)?.name) ?? '',
                  style: ts.s12,
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget buildActions() {
    bool isMobile = context.width < changePoint;
    bool hasHistory = history != null && (history!.ep > 1 || history!.page > 1);
    final missingChapters = _missingChapterCount;
    final known = !_checkingLibrary && _downloadedChapterIndexes.isNotEmpty;
    final complete = known && missingChapters == 0;
    final partial = known && missingChapters > 0;
    final hideDownload = complete && Nas.local;
    final downloadLabel = _filling
        ? '正在核对'
        : partial
        ? '选择补齐 $missingChapters 章'
        : complete
        ? '查看下载位置'
        : Nas.downloadLabel;
    return SliverLazyToBoxAdapter(
      child: Column(
        children: [
          _libraryStatus(complete, partial, missingChapters),
          if (!_checkingLibrary &&
              _librarySeriesId != null &&
              _libraryBooks?.isNotEmpty == true)
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton.icon(
                onPressed: _openDownloadLibrary,
                icon: const Icon(Icons.download_for_offline_outlined),
                label: const Text('从漫画库下载到手机'),
              ),
            ),
          ListView(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(horizontal: 8),
            children: [
              if (hasHistory && !isMobile)
                _ActionButton(
                  icon: const Icon(Icons.menu_book),
                  text: 'Continue'.tl,
                  onPressed: continueRead,
                  iconColor: context.useTextColor(Colors.yellow),
                ),
              if (!isMobile || hasHistory)
                _ActionButton(
                  icon: const Icon(Icons.play_circle_outline),
                  text: 'Start'.tl,
                  onPressed: read,
                  iconColor: context.useTextColor(Colors.orange),
                ),
              if (!isMobile && !hideDownload)
                _ActionButton(
                  icon: const Icon(Icons.download),
                  text: downloadLabel,
                  onPressed: partial ? _fillMissing : download,
                  iconColor: context.useTextColor(Colors.cyan),
                ),
              if (data!.isLiked != null)
                _ActionButton(
                  icon: const Icon(Icons.favorite_border),
                  activeIcon: const Icon(Icons.favorite),
                  isActive: isLiked,
                  text:
                      ((data!.likesCount != null)
                              ? (data!.likesCount! + (isLiked ? 1 : 0))
                              : (isLiked ? 'Liked'.tl : 'Like'.tl))
                          .toString(),
                  isLoading: isLiking,
                  onPressed: likeOrUnlike,
                  iconColor: context.useTextColor(Colors.red),
                ),
              _ActionButton(
                icon: const Icon(Icons.bookmark_outline_outlined),
                activeIcon: const Icon(Icons.bookmark),
                isActive: isFavorite || isAddToLocalFav,
                text: 'Favorite'.tl,
                onPressed: openFavPanel,
                onLongPressed: quickFavorite,
                iconColor: context.useTextColor(Colors.purple),
              ),
              if (comicSource.commentsLoader != null)
                _ActionButton(
                  icon: const Icon(Icons.comment),
                  text: (comic.commentCount ?? 'Comments'.tl).toString(),
                  onPressed: showComments,
                  iconColor: context.useTextColor(Colors.green),
                ),
              _ActionButton(
                icon: const Icon(Icons.share),
                text: 'Share'.tl,
                onPressed: share,
                iconColor: context.useTextColor(Colors.blue),
              ),
            ],
          ).fixHeight(48),
          if (partial)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      Nas.local
                          ? '手机本地'
                          : _originalPath?.display ?? '补齐时请选择原目录',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context).textTheme.bodySmall,
                    ),
                  ),
                  TextButton(
                    onPressed: download,
                    child: Text(Nas.local ? '选章节' : '选章节和目录'),
                  ),
                ],
              ),
            ),
          if (isMobile)
            Row(
              children: [
                if (!hideDownload) ...[
                  Expanded(
                    child: FilledButton.tonal(
                      onPressed: partial ? _fillMissing : download,
                      child: Text(downloadLabel),
                    ),
                  ),
                  const SizedBox(width: 16),
                ],
                Expanded(
                  child: hasHistory
                      ? FilledButton(
                          onPressed: continueRead,
                          child: Text("Continue".tl),
                        )
                      : FilledButton(onPressed: read, child: Text("Read".tl)),
                ),
              ],
            ).paddingHorizontal(16).paddingVertical(8),
          if (history != null)
            Container(
              margin: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
              decoration: BoxDecoration(
                color: context.colorScheme.surfaceContainerLow,
                borderRadius: BorderRadius.circular(24),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(Icons.history, color: context.useTextColor(Colors.teal)),
                  const SizedBox(width: 8),
                  Builder(
                    builder: (context) {
                      bool haveChapter = comic.chapters != null;
                      var page = history!.page;
                      var ep = history!.ep;
                      var group = history!.group;
                      String text;
                      if (haveChapter) {
                        var epName = "E$ep";
                        String? groupName;
                        try {
                          if (group == null) {
                            epName = comic.chapters!.titles.elementAt(
                              math.min(ep - 1, comic.chapters!.length - 1),
                            );
                          } else {
                            groupName = comic.chapters!.groups.elementAt(
                              group - 1,
                            );
                            epName = comic.chapters!
                                .getGroupByIndex(group - 1)
                                .values
                                .elementAt(ep - 1);
                          }
                        } catch (e) {
                          // ignore
                        }
                        text = groupName == null
                            ? "${"Last Reading".tl}: $epName P$page"
                            : "${"Last Reading".tl}: $groupName $epName P$page";
                      } else {
                        text = "${"Last Reading".tl}: P$page";
                      }
                      return Text(text);
                    },
                  ),
                  const SizedBox(width: 4),
                ],
              ),
            ).toAlign(Alignment.centerLeft),
          const Divider(),
        ],
      ).paddingTop(16),
    );
  }

  Widget buildDescription() {
    if (comic.description == null || comic.description!.trim().isEmpty) {
      return const SliverPadding(padding: EdgeInsets.zero);
    }
    return SliverLazyToBoxAdapter(
      child: Column(
        children: [
          ListTile(title: Text("Description".tl)),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: SelectableText(comic.description!).fixWidth(double.infinity),
          ),
          const SizedBox(height: 16),
          const Divider(),
        ],
      ),
    );
  }

  Widget buildInfo() {
    if (comic.tags.isEmpty &&
        comic.uploader == null &&
        comic.uploadTime == null &&
        comic.uploadTime == null &&
        comic.maxPage == null) {
      return const SliverPadding(padding: EdgeInsets.zero);
    }

    int i = 0;

    Widget buildTag({
      required String text,
      VoidCallback? onTap,
      bool isTitle = false,
    }) {
      Color color;
      if (isTitle) {
        const colors = [
          Colors.blue,
          Colors.cyan,
          Colors.red,
          Colors.pink,
          Colors.purple,
          Colors.indigo,
          Colors.teal,
          Colors.green,
          Colors.lime,
          Colors.yellow,
        ];
        color = context.useBackgroundColor(colors[(i++) % (colors.length)]);
      } else {
        color = context.colorScheme.surfaceContainerLow;
      }

      final borderRadius = BorderRadius.circular(12);

      const padding = EdgeInsets.symmetric(horizontal: 16, vertical: 6);

      if (onTap != null) {
        return Material(
          color: color,
          borderRadius: borderRadius,
          child: InkWell(
            borderRadius: borderRadius,
            onTap: onTap,
            onLongPress: () {
              Clipboard.setData(ClipboardData(text: text));
              context.showMessage(message: "Copied".tl);
            },
            onSecondaryTapDown: (details) {
              showMenuX(context, details.globalPosition, [
                MenuEntry(
                  icon: Icons.remove_red_eye,
                  text: "View".tl,
                  onClick: onTap,
                ),
                MenuEntry(
                  icon: Icons.copy,
                  text: "Copy".tl,
                  onClick: () {
                    Clipboard.setData(ClipboardData(text: text));
                    context.showMessage(message: "Copied".tl);
                  },
                ),
              ]);
            },
            child: Text(text).padding(padding),
          ),
        );
      } else {
        return Container(
          decoration: BoxDecoration(color: color, borderRadius: borderRadius),
          child: Text(text).padding(padding),
        );
      }
    }

    String formatTime(String time) {
      if (int.tryParse(time) != null) {
        var t = int.tryParse(time);
        if (t! > 1000000000000) {
          return DateTime.fromMillisecondsSinceEpoch(
            t,
          ).toString().substring(0, 19);
        } else {
          return DateTime.fromMillisecondsSinceEpoch(
            t * 1000,
          ).toString().substring(0, 19);
        }
      }
      if (time.contains('T') || time.contains('Z')) {
        var t = DateTime.parse(time);
        return t.toString().substring(0, 19);
      }
      return time;
    }

    Widget buildWrap({required List<Widget> children}) {
      return Wrap(
        runSpacing: 8,
        spacing: 8,
        children: children,
      ).paddingHorizontal(16).paddingBottom(8);
    }

    bool enableTranslation =
        App.locale.languageCode == 'zh' && comicSource.enableTagsTranslate;

    return SliverLazyToBoxAdapter(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          ListTile(title: Text("Information".tl)),
          if (comic.stars != null)
            Row(
              children: [
                StarRating(value: comic.stars!, size: 24, onTap: starRating),
                const SizedBox(width: 8),
                Text(comic.stars!.toStringAsFixed(2)),
              ],
            ).paddingLeft(16).paddingVertical(8),
          for (var e in comic.tags.entries)
            buildWrap(
              children: [
                if (e.value.isNotEmpty)
                  buildTag(text: e.key.ts(comicSource.key), isTitle: true),
                for (var tag in e.value)
                  buildTag(
                    text: enableTranslation
                        ? TagsTranslation.translationTagWithNamespace(
                            tag,
                            e.key.toLowerCase(),
                          )
                        : tag,
                    onTap: () => onTapTag(tag, e.key),
                  ),
              ],
            ),
          if (comic.uploader != null)
            buildWrap(
              children: [
                buildTag(text: 'Uploader'.tl, isTitle: true),
                buildTag(text: comic.uploader!),
              ],
            ),
          if (comic.uploadTime != null)
            buildWrap(
              children: [
                buildTag(text: 'Upload Time'.tl, isTitle: true),
                buildTag(text: formatTime(comic.uploadTime!)),
              ],
            ),
          if (comic.updateTime != null)
            buildWrap(
              children: [
                buildTag(text: 'Update Time'.tl, isTitle: true),
                buildTag(text: formatTime(comic.updateTime!)),
              ],
            ),
          if (comic.maxPage != null)
            buildWrap(
              children: [
                buildTag(text: 'Pages'.tl, isTitle: true),
                buildTag(text: comic.maxPage.toString()),
              ],
            ),
          const SizedBox(height: 12),
          const Divider(),
        ],
      ),
    );
  }

  Widget buildChapters() {
    if (comic.chapters == null) {
      return const SliverPadding(padding: EdgeInsets.zero);
    }
    return _ComicChapters(
      history: history,
      groupedMode: comic.chapters!.isGrouped,
    );
  }

  Widget buildThumbnails() {
    if (comic.thumbnails == null && comicSource.loadComicThumbnail == null) {
      return const SliverPadding(padding: EdgeInsets.zero);
    }
    return const _ComicThumbnails();
  }

  Widget buildRecommend() {
    if (comic.recommend == null || comic.recommend!.isEmpty) {
      return const SliverPadding(padding: EdgeInsets.zero);
    }
    return SliverMainAxisGroup(
      slivers: [
        SliverToBoxAdapter(child: ListTile(title: Text("Related".tl))),
        SliverGridComics(comics: comic.recommend!),
      ],
    );
  }

  Widget buildComments() {
    if (comic.comments == null || comic.comments!.isEmpty) {
      return const SliverPadding(padding: EdgeInsets.zero);
    }
    return _CommentsPart(comments: comic.comments!, showMore: showComments);
  }

  void _viewCover(BuildContext context) {
    final imageProvider = CachedImageProvider(
      widget.cover ?? comic.cover,
      sourceKey: comic.sourceKey,
      cid: comic.id,
    );

    context.to(
      () => _CoverViewer(
        imageProvider: imageProvider,
        title: comic.title,
        heroTag: "cover${widget.heroID}",
      ),
    );
  }

  void _saveCover(BuildContext context) async {
    try {
      final imageProvider = CachedImageProvider(
        widget.cover ?? comic.cover,
        sourceKey: comic.sourceKey,
        cid: comic.id,
      );

      final imageStream = imageProvider.resolve(const ImageConfiguration());
      final completer = Completer<Uint8List>();

      imageStream.addListener(
        ImageStreamListener((ImageInfo info, bool _) async {
          final byteData = await info.image.toByteData(
            format: ImageByteFormat.png,
          );
          if (byteData != null) {
            completer.complete(byteData.buffer.asUint8List());
          }
        }),
      );

      final data = await completer.future;
      final fileType = detectFileType(data);
      await saveFile(filename: "cover${fileType.ext}", data: data);
    } catch (e) {
      if (context.mounted) {
        context.showMessage(message: "Error".tl);
      }
    }
  }
}

class _ActionButton extends StatelessWidget {
  const _ActionButton({
    required this.icon,
    required this.text,
    required this.onPressed,
    this.onLongPressed,
    this.activeIcon,
    this.isActive,
    this.isLoading,
    this.iconColor,
  });

  final Widget icon;

  final Widget? activeIcon;

  final bool? isActive;

  final String text;

  final void Function() onPressed;

  final bool? isLoading;

  final Color? iconColor;

  final void Function()? onLongPressed;

  @override
  Widget build(BuildContext context) {
    return Container(
      margin: const EdgeInsets.symmetric(horizontal: 4, vertical: 6),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(18),
        border: Border.all(
          color: context.colorScheme.outlineVariant,
          width: 0.6,
        ),
      ),
      child: InkWell(
        onTap: () {
          if (!(isLoading ?? false)) {
            onPressed();
          }
        },
        onLongPress: onLongPressed,
        borderRadius: BorderRadius.circular(18),
        child: IconTheme.merge(
          data: IconThemeData(size: 20, color: iconColor),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (isLoading ?? false)
                const SizedBox(
                  width: 20,
                  height: 20,
                  child: CircularProgressIndicator(strokeWidth: 1.8),
                )
              else
                (isActive ?? false) ? (activeIcon ?? icon) : icon,
              const SizedBox(width: 8),
              Text(text),
            ],
          ).paddingHorizontal(16),
        ),
      ),
    );
  }
}

class _SelectDownloadChapter extends StatelessWidget {
  const _SelectDownloadChapter(
    this.eps,
    this.finishSelect,
    this.downloadedEps, {
    required this.labels,
    required this.elsewhere,
    required this.destination,
    required this.selectMissing,
  });
  final Map<int, String> labels;
  final Set<int> elsewhere;
  final String destination;
  final bool selectMissing;

  final List<String> eps;
  final void Function(List<int>) finishSelect;
  final Set<int> downloadedEps;

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: Appbar(
      title: Text(Nas.downloadLabel),
      backgroundColor: context.colorScheme.surfaceContainerLow,
    ),
    body: ChapterSelection(
      titles: eps,
      downloaded: downloadedEps,
      labels: labels,
      elsewhere: elsewhere,
      destination: destination,
      selectMissing: selectMissing,
      onConfirm: (chapters) {
        finishSelect(chapters);
        context.pop();
      },
    ),
  );
}

class _ComicPageLoadingPlaceHolder extends StatelessWidget {
  const _ComicPageLoadingPlaceHolder({
    this.cover,
    this.title,
    required this.sourceKey,
    required this.cid,
    this.heroID,
  });

  final String? cover;

  final String? title;

  final String sourceKey;

  final String cid;

  final int? heroID;

  @override
  Widget build(BuildContext context) {
    Widget buildContainer(
      double? width,
      double? height, {
      Color? color,
      double? radius,
    }) {
      return Container(
        height: height,
        width: width,
        decoration: BoxDecoration(
          color: color ?? context.colorScheme.surfaceContainerLow,
          borderRadius: BorderRadius.circular(radius ?? 4),
        ),
      );
    }

    return Shimmer(
      color: context.isDarkMode ? Colors.grey.shade700 : Colors.white,
      child: Column(
        children: [
          Appbar(title: Text(""), backgroundColor: context.colorScheme.surface),
          const SizedBox(height: 8),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const SizedBox(width: 16),
              buildImage(context),
              const SizedBox(width: 16),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (title != null)
                      Text(title ?? "", style: ts.s18)
                    else
                      buildContainer(200, 25),
                    const SizedBox(height: 8),
                    buildContainer(80, 20),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          if (context.width < changePoint)
            Row(
              children: [
                Expanded(child: buildContainer(null, 36, radius: 18)),
                const SizedBox(width: 16),
                Expanded(child: buildContainer(null, 36, radius: 18)),
              ],
            ).paddingHorizontal(16),
          const Divider(),
          const SizedBox(height: 8),
          Center(
            child: CircularProgressIndicator(
              strokeWidth: 2.4,
            ).fixHeight(24).fixWidth(24),
          ),
        ],
      ),
    );
  }

  Widget buildImage(BuildContext context) {
    Widget child;
    if (cover != null) {
      child = AnimatedImage(
        image: CachedImageProvider(cover!, sourceKey: sourceKey, cid: cid),
        width: double.infinity,
        height: double.infinity,
        fit: BoxFit.cover,
      );
    } else {
      child = const SizedBox();
    }

    return Hero(
      tag: "cover$heroID",
      child: Container(
        decoration: BoxDecoration(
          color: context.colorScheme.primaryContainer,
          borderRadius: BorderRadius.circular(8),
          boxShadow: [
            BoxShadow(
              color: context.colorScheme.outlineVariant,
              blurRadius: 1,
              offset: const Offset(0, 1),
            ),
          ],
        ),
        height: 144,
        width: 144 * 0.72,
        clipBehavior: Clip.antiAlias,
        child: child,
      ),
    );
  }
}
