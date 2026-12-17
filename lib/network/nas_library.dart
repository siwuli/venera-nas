import 'package:venera/foundation/appdata.dart';
import 'package:venera/foundation/comic_source/comic_source.dart';
import 'package:venera/foundation/comic_type.dart';
import 'package:venera/foundation/history.dart';
import 'package:venera/network/library_models.dart';
import 'package:venera/network/nas.dart';

/// Helpers that let Venera's built-in reader and history work with books that
/// live in the configured NAS / Komga library.
class NasLibrary {
  static const String sourceKey = 'nas_library';

  static final _pagePattern = RegExp(r'^nas://book/([^/]+)/page/(\d+)$');
  static final _coverPattern = RegExp(r'^nas://series/(.+)$');

  static String coverUrl(String seriesId) =>
      'nas://series/${Uri.encodeComponent(seriesId)}';

  static String pageKey(String bookId, int page) =>
      'nas://book/${Uri.encodeComponent(bookId)}/page/$page';

  static ({String bookId, int page})? parsePageKey(String key) {
    final match = _pagePattern.firstMatch(key);
    if (match == null) return null;
    return (
      bookId: Uri.decodeComponent(match.group(1)!),
      page: int.parse(match.group(2)!),
    );
  }

  static String? parseSeriesId(String cover) {
    final match = _coverPattern.firstMatch(cover);
    return match == null ? null : Uri.decodeComponent(match.group(1)!);
  }

  static ComicChapters chaptersOf(List<LibraryBook> books) =>
      ComicChapters({for (final book in books) book.id: book.nameLabel});

  static History historyOf(
    LibrarySeries series, {
    int ep = 0,
    int page = 0,
    DateTime? time,
  }) {
    return History.fromMap({
      'type': ComicType.nasLibrary.value,
      'time': (time ?? DateTime.now()).millisecondsSinceEpoch,
      'title': series.name,
      'subtitle': series.authors,
      'cover': coverUrl(series.id),
      'ep': ep,
      'page': page,
      'id': series.id,
      'readEpisode': <String>[],
      'max_page': null,
    });
  }

  /// Reload title and cover of a history entry from the server.
  static Future<bool> refreshHistory(History history) async {
    final server = Nas.current;
    if (server == null) return false;
    try {
      final detail = await server.seriesDetail(history.id);
      final updated = History.fromMap({
        'type': history.type.value,
        'time': history.time.millisecondsSinceEpoch,
        'title': detail.series.name,
        'subtitle': detail.series.authors,
        'cover': coverUrl(detail.series.id),
        'ep': history.ep,
        'page': history.page,
        'id': history.id,
        'readEpisode': history.readEpisode.toList(),
        'max_page': history.maxPage,
      });
      updated.group = history.group;
      HistoryManager().addHistory(updated);
      return true;
    } catch (_) {
      return false;
    }
  }

  /// Remember series metadata so reading progress can be reopened from
  /// history even when the server is temporarily unreachable.
  static void cacheSeries(LibrarySeries series, List<LibraryBook> books) {
    try {
      final raw = appdata.implicitData['nasLibraryCache'];
      final cache = raw is Map
          ? Map<String, dynamic>.from(raw)
          : <String, dynamic>{};
      cache.remove(series.id);
      cache[series.id] = {
        'name': series.name,
        'authors': series.authors,
        'summary': series.summary,
        'books': [
          for (final b in books)
            {'id': b.id, 'name': b.name, 'number': b.number, 'pages': b.pages},
        ],
      };
      while (cache.length > 80) {
        cache.remove(cache.keys.first);
      }
      appdata.implicitData['nasLibraryCache'] = cache;
      appdata.writeImplicitData();
    } catch (_) {}
  }

  static ({LibrarySeries series, List<LibraryBook> books})? cachedSeries(
    String id,
  ) {
    try {
      final raw = appdata.implicitData['nasLibraryCache'];
      if (raw is! Map) return null;
      final entry = raw[id];
      if (entry is! Map) return null;
      final booksRaw = entry['books'];
      if (booksRaw is! List) return null;
      final books = <LibraryBook>[];
      for (final b in booksRaw) {
        if (b is! Map) continue;
        books.add(
          LibraryBook(
            id: '${b['id'] ?? ''}',
            name: '${b['name'] ?? ''}',
            number: b['number'] is num ? (b['number'] as num).toInt() : 0,
            pages: b['pages'] is num ? (b['pages'] as num).toInt() : 0,
            page: null,
            completed: false,
            readDate: null,
          ),
        );
      }
      if (books.isEmpty) return null;
      final series = LibrarySeries(
        id: id,
        name: '${entry['name'] ?? ''}',
        booksCount: books.length,
        readCount: 0,
        unreadCount: books.length,
        inProgressCount: 0,
        created: '',
        lastModified: '',
        authors: '${entry['authors'] ?? ''}',
        summary: '${entry['summary'] ?? ''}',
      );
      return (series: series, books: books);
    } catch (_) {
      return null;
    }
  }
}
