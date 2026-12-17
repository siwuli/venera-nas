part of 'reader.dart';

class ReaderWithLoading extends StatefulWidget {
  const ReaderWithLoading({
    super.key,
    required this.id,
    required this.sourceKey,
    this.initialEp,
    this.initialPage,
  });

  final String id;

  final String sourceKey;

  final int? initialEp;

  final int? initialPage;

  @override
  State<ReaderWithLoading> createState() => _ReaderWithLoadingState();
}

class _ReaderWithLoadingState
    extends LoadingState<ReaderWithLoading, ReaderProps> {
  @override
  Widget buildContent(BuildContext context, ReaderProps data) {
    final books = data.libraryBooks;
    final ep = widget.initialEp ?? data.history.ep;
    final page =
        widget.initialPage ?? (ep == data.history.ep ? data.history.page : 1);
    final resume = books == null ? null : resumeChapter(books, ep, page);
    return Reader(
      type: data.type,
      cid: data.cid,
      name: data.name,
      chapters: data.chapters,
      history: data.history,
      libraryBooks: books,
      initialChapter: resume?.position ?? ep,
      initialPage: resume?.page ?? page,
      initialChapterGroup: books == null ? data.history.group : null,
      author: data.author,
      tags: data.tags,
    );
  }

  @override
  Future<Res<ReaderProps>> loadData() async {
    if (widget.sourceKey == NasLibrary.sourceKey) {
      final server = Nas.current;
      try {
        ({LibrarySeries series, List<LibraryBook> books})? detail;
        if (server != null) {
          try {
            detail = await server.seriesDetail(widget.id);
            NasLibrary.cacheSeries(detail.series, detail.books);
          } catch (_) {
            detail = null;
          }
        }
        detail ??= NasLibrary.cachedSeries(widget.id);
        if (detail == null) {
          return Res.error(server == null ? '请先配置下载服务器' : '暂时无法连接漫画库');
        }
        final series = detail.series;
        final books = detail.books;
        if (books.isEmpty) return const Res.error('漫画库中没有可阅读的章节');
        final identity = NasLibrary.historyIdentityOf(series);
        final existing = HistoryManager().find(identity.id, identity.type);
        final history = existing ?? NasLibrary.historyFor(series);
        var ep = history.ep;
        var page = history.page;
        // Prefer newer progress coming from Komga (e.g. read in the web UI).
        DateTime? latest;
        for (var i = 0; i < books.length; i++) {
          final book = books[i];
          if (!book.hasProgress) continue;
          final readDate = DateTime.tryParse(book.readDate ?? '');
          if (readDate == null) continue;
          if (existing != null && !readDate.isAfter(existing.time)) continue;
          if (latest == null || readDate.isAfter(latest)) {
            latest = readDate;
            ep = historyChapter(books, i + 1);
            page = book.resumePage;
          }
        }
        final merged = history;
        if (ep != merged.ep || page != merged.page) {
          merged.ep = ep;
          merged.page = page;
        }
        return Res(
          ReaderProps(
            type: ComicType.nasLibrary,
            cid: series.id,
            name: series.name,
            chapters: NasLibrary.chaptersOf(books),
            libraryBooks: books,
            history: merged,
            author: series.authors,
            tags: const [],
          ),
        );
      } catch (e) {
        return Res.error(e.toString());
      }
    }
    var comicSource = ComicSource.find(widget.sourceKey);
    var history = HistoryManager().find(
      widget.id,
      ComicType.fromKey(widget.sourceKey),
    );
    if (comicSource == null) {
      var localComic = LocalManager().find(
        widget.id,
        ComicType.fromKey(widget.sourceKey),
      );
      if (localComic == null) {
        return Res.error("comic not found");
      }
      return Res(
        ReaderProps(
          type: ComicType.fromKey(widget.sourceKey),
          cid: widget.id,
          name: localComic.title,
          chapters: localComic.chapters,
          history:
              history ?? History.fromModel(model: localComic, ep: 0, page: 0),
          author: localComic.subtitle,
          tags: localComic.tags,
        ),
      );
    } else {
      var comic = await comicSource.loadComicInfo!(widget.id);
      if (comic.error) {
        return Res.fromErrorRes(comic);
      }
      return Res(
        ReaderProps(
          type: ComicType.fromKey(widget.sourceKey),
          cid: widget.id,
          name: comic.data.title,
          chapters: comic.data.chapters,
          history:
              history ?? History.fromModel(model: comic.data, ep: 0, page: 0),
          author: comic.data.findAuthor() ?? "",
          tags: comic.data.plainTags,
        ),
      );
    }
  }
}

class ReaderProps {
  final ComicType type;

  final String cid;

  final String name;

  final ComicChapters? chapters;

  final List<LibraryBook>? libraryBooks;
  final History history;

  final String author;

  final List<String> tags;

  const ReaderProps({
    required this.type,
    required this.cid,
    required this.name,
    required this.chapters,
    required this.history,
    this.libraryBooks,
    required this.author,
    required this.tags,
  });
}
