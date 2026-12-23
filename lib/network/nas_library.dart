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
  static const String _indexKey = 'nasLibraryIndex';
  static const String _namesKey = 'nasLibraryNames';
  static const String _indexAtKey = 'nasLibraryIndexAt';

  static final _pagePattern = RegExp(r'^nas://book/([^/]+)/page/(\d+)$');
  static final _coverPattern = RegExp(r'^nas://series/(.+)$');
  static final _jmSeriesPattern = RegExp(r'^JM(\d+)-', caseSensitive: false);

  static bool _migrating = false;
  static bool _indexing = false;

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

  /// Map a library folder such as `JM123456-...` back to the online source
  /// identity so reading the library copy and the source share one history
  /// record instead of creating two.
  static ({String sourceKey, String id})? originOfName(String name) {
    final match = _jmSeriesPattern.firstMatch(name);
    if (match == null) return null;
    return (sourceKey: 'jm', id: match.group(1)!);
  }

  static String _originIndexKey(String sourceKey, String id) =>
      '$sourceKey:$id';

  static String _titleWithoutPrefix(String name, String id) {
    final prefix = 'JM$id-';
    if (!name.toUpperCase().startsWith(prefix)) return name;
    final rest = name.substring(prefix.length).trim();
    return rest.isEmpty ? name : rest;
  }

  /// Remember which Komga series corresponds to an online source comic.
  static void indexSeries(Iterable<LibrarySeries> series) {
    try {
      final raw = appdata.implicitData[_indexKey];
      final index = raw is Map
          ? Map<String, dynamic>.from(raw)
          : <String, dynamic>{};
      final namesRaw = appdata.implicitData[_namesKey];
      final names = namesRaw is Map
          ? Map<String, dynamic>.from(namesRaw)
          : <String, dynamic>{};
      var changed = false;
      for (final item in series) {
        final origin = originOfName(item.name);
        if (origin != null) {
          final key = _originIndexKey(origin.sourceKey, origin.id);
          if (index[key] != item.id && index[key] != '') {
            index[key] = index[key] == null ? item.id : '';
            changed = true;
          }
        }
        if (item.id.isNotEmpty &&
            item.name.isNotEmpty &&
            names[item.id] != item.name) {
          names[item.id] = item.name;
          changed = true;
        }
      }
      if (changed) {
        appdata.implicitData[_indexKey] = index;
        appdata.implicitData[_namesKey] = names;
        appdata.writeImplicitData();
      }
    } catch (_) {}
  }

  /// Komga series ID for an online source identity, or null when the comic is
  /// not in the configured library.
  static String? seriesIdForSource(String sourceKey, String id) {
    if (sourceKey == NasLibrary.sourceKey) return id;
    try {
      final raw = appdata.implicitData[_indexKey];
      if (raw is Map) {
        final value = raw[_originIndexKey(sourceKey, id)];
        if (value is String) return value.isEmpty ? null : value;
      }
    } catch (_) {}
    try {
      final raw = appdata.implicitData['nasLibraryCache'];
      if (raw is Map) {
        for (final entry in raw.entries) {
          final value = entry.value;
          if (value is! Map || value['detached'] == true) continue;
          final name = value['name'];
          if (name is! String) continue;
          final origin = originOfName(name);
          if (origin != null &&
              origin.sourceKey == sourceKey &&
              origin.id == id) {
            return entry.key.toString();
          }
        }
      }
    } catch (_) {}
    return null;
  }

  /// Komga series ID for a history entry, or null when the comic is not in
  /// the configured library.
  static String? seriesIdForHistory(History history) {
    if (history.type == ComicType.nasLibrary) return history.id;
    return seriesIdForSource(history.sourceKey, history.id);
  }

  static String? seriesNameForId(String seriesId) {
    try {
      final raw = appdata.implicitData[_namesKey];
      if (raw is Map) {
        final name = raw[seriesId];
        if (name is String && name.isNotEmpty) return name;
      }
    } catch (_) {}
    return cachedSeries(seriesId)?.series.name;
  }

  /// Forget a stale source association, without touching local files,
  /// download destinations, favourites or reading history.
  static void forgetMissingSeries(String source, String id, String? previous) {
    if (previous == null) return;
    final data = appdata.implicitData;
    final key = _originIndexKey(source, id);
    final index = Map<String, dynamic>.from(data[_indexKey] ?? {});
    if (index[key] != null && index[key] != previous) return;
    index.remove(key);
    data[_indexKey] = index;
    final cached = Map<String, dynamic>.from(data['nasLibraryCache'] ?? {});
    // Keep metadata available for the history reader, but don't let the
    // name-based fallback immediately recreate this deleted association.
    final entry = cached[previous];
    if (entry is Map) cached[previous] = {...entry, 'detached': true};
    data['nasLibraryCache'] = cached;
    appdata.writeImplicitData();
  }

  /// Look up a library series for an online source comic. JM folder names
  /// contain the album ID, so `JM123456-...` can be found from a `jm:123456`
  /// detail page even if the library page has never been opened.
  static Future<String?> findSeriesForSource({
    required String sourceKey,
    required String id,
    bool refresh = false,
    bool reportErrors = false,
    Map<String, String>? verifiedRoots,
  }) async {
    var failed = false;
    final cached = seriesIdForSource(sourceKey, id);
    if (!refresh && cached != null) return cached;
    final dest =
        Nas.destinationFor(sourceKey, id) ??
        Nas.knownPaths(sourceKey, id).firstOrNull;
    if (sourceKey != 'jm' && dest == null) return null;
    final server = Nas.current;
    if (server == null || server.davOnly) return null;
    final keyword = 'JM$id-';
    try {
      Map<String, String> roots;
      try {
        roots = verifiedRoots ?? await server.libraries();
      } catch (_) {
        final saved =
            appdata.implicitData['nasLibraryRoot'] ??
            appdata.implicitData['nasRoot'];
        if (reportErrors) rethrow;
        if (saved is! String || saved.isEmpty) return null;
        roots = {saved: ''};
      }
      if (dest != null && roots.containsKey(dest.root)) {
        try {
          String? found;
          if (server.indexed) {
            found = await server.locate(dest.root, dest.relative);
          } else {
            final names = await server.listSeries(
              dest.root,
              search: dest.series,
            );
            final matches = names.items.where((s) => s.name == dest.series);
            if (matches.length == 1) found = matches.first.id;
          }
          if (found != null && Nas.current == server) {
            final map = Map<String, dynamic>.from(
              appdata.implicitData[_indexKey] ?? {},
            );
            map[_originIndexKey(sourceKey, id)] = found;
            appdata.implicitData[_indexKey] = map;
            appdata.writeImplicitData();
            return found;
          }
        } catch (_) {
          failed = true;
        }
      }
      if (sourceKey != 'jm') {
        if (failed && reportErrors) throw '无法确认下载位置';
        return null;
      }
      // If the full scan found multiple destinations, only an explicitly
      // recorded download path above can resolve the ambiguity.
      final index = appdata.implicitData[_indexKey];
      if (!refresh &&
          index is Map &&
          index[_originIndexKey(sourceKey, id)] == '') {
        return null;
      }
      final saved =
          appdata.implicitData['nasLibraryRoot'] ??
          appdata.implicitData['nasRoot'];
      final ordered = <String>[];
      if (saved is String && roots.containsKey(saved)) ordered.add(saved);
      for (final root in roots.keys) {
        if (!ordered.contains(root)) ordered.add(root);
      }
      String? unique;
      for (final root in ordered) {
        try {
          final res = await server.listSeries(
            root,
            page: 0,
            size: 30,
            search: keyword,
          );
          final matches = res.items.where((item) {
            final origin = originOfName(item.name);
            return origin?.sourceKey == sourceKey && origin?.id == id;
          });
          if (matches.length > 1 || res.total > res.items.length) {
            if (reportErrors) throw '无法唯一识别漫画库系列';
            return null;
          }
          if (matches.isNotEmpty) {
            if (server != Nas.current) return null;
            if (unique != null && unique != matches.single.id) {
              if (reportErrors) throw '不同漫画库中有同编号系列';
              return null;
            }
            unique = matches.single.id;
          }
        } catch (_) {
          failed = true;
        }
      }
      if (!failed && unique != null && server == Nas.current) {
        final current = Map<String, dynamic>.from(
          appdata.implicitData[_indexKey] ?? {},
        );
        current[_originIndexKey(sourceKey, id)] = unique;
        appdata.implicitData[_indexKey] = current;
        appdata.writeImplicitData();
        return unique;
      }
    } catch (_) {
      failed = true;
    }
    if (failed && reportErrors) throw '漫画库暂时不可用';
    return null;
  }

  /// Scan the configured libraries occasionally and remember all JM series
  /// names. This lets history entries know a local library copy exists even
  /// when the original JM server is currently unreachable.
  static Future<void> maybeRefreshIndex({bool force = false}) async {
    if (_indexing) return;
    if (!force) {
      final at = appdata.implicitData[_indexAtKey];
      if (at is int &&
          DateTime.now().millisecondsSinceEpoch - at <
              const Duration(minutes: 10).inMilliseconds) {
        return;
      }
    }
    final server = Nas.current;
    // Direct Komga users should not paginate every library in the background
    // just to populate a source-specific lookup. Resolve titles on demand.
    if (server == null || !server.bridge) return;
    _indexing = true;
    try {
      final roots = await server.libraries();
      final matched = <String, String>{};
      final names = <String, String>{};
      void remember(String id, String series) {
        final key = 'jm:$id';
        final previous = matched[key];
        matched[key] = previous == null || previous == series ? series : '';
      }

      for (final root in roots.keys) {
        if (server.indexed) {
          final items = await server.jmIndex(root);
          for (final pair in items.entries) {
            remember(pair.key, pair.value);
          }
        } else {
          await for (final item in server.allSeries(root)) {
            if (server != Nas.current) return;
            names[item.id] = item.name;
            final origin = originOfName(item.name);
            if (origin != null) remember(origin.id, item.id);
          }
        }
      }
      if (server != Nas.current) return;
      final index = Map<String, dynamic>.from(
        appdata.implicitData[_indexKey] ?? {},
      );
      index.removeWhere((k, _) => k.startsWith('jm:'));
      appdata.implicitData[_indexKey] = index..addAll(matched);
      if (!server.indexed) appdata.implicitData[_namesKey] = names;
      appdata.implicitData[_indexAtKey] = DateTime.now().millisecondsSinceEpoch;
      appdata.writeImplicitData();
      migrateHistories();
    } catch (_) {
      // Keep the existing index when the library server is unavailable.
    } finally {
      _indexing = false;
    }
  }

  /// Load and cache series metadata, falling back to the last cached copy when
  /// the server is temporarily unreachable.
  static Future<({LibrarySeries series, List<LibraryBook> books})?>
  ensureSeries(String seriesId) async {
    final server = Nas.current;
    if (server != null) {
      try {
        final detail = await server.seriesDetail(seriesId);
        if (server != Nas.current) return null;
        cacheSeries(detail.series, detail.books);
        return detail;
      } catch (_) {}
    }
    return server == Nas.current ? cachedSeries(seriesId) : null;
  }

  /// Find the library book corresponding to a chapter of an online source
  /// comic. Downloads record `number = chapterIndex + 1` in ComicInfo.xml, so
  /// book numbers stay aligned even when only some chapters were downloaded.
  static LibraryBook? bookForChapter(List<LibraryBook> books, int chapter) =>
      chapterBook(books, chapter);

  /// Resolve the downloaded library book for a chapter while reading an
  /// online source comic. Returns null when no library copy exists for it, in
  /// which case the reader falls back to loading pages from the source.
  static Future<LibraryBook?> bookForSourceChapter({
    required String sourceKey,
    required String cid,
    required int chapter,
    ComicChapters? chapters,
  }) async {
    if (sourceKey == NasLibrary.sourceKey || sourceKey == 'local') return null;
    final seriesId = await findSeriesForSource(sourceKey: sourceKey, id: cid);
    if (seriesId == null) return null;
    final detail = await ensureSeries(seriesId);
    if (detail == null) return null;
    return bookForChapter(detail.books, chapter);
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

  /// Identity (id + type) of the history record shared by a library series
  /// and its online source. `JM123456-...` maps to the `jm` record 123456,
  /// so the same comic never produces two history entries.
  static ({String id, ComicType type}) historyIdentityOf(LibrarySeries series) {
    final origin = originOfName(series.name);
    if (origin != null) {
      return (id: origin.id, type: ComicType.fromKey(origin.sourceKey));
    }
    return (id: series.id, type: ComicType.nasLibrary);
  }

  /// History record used when reading a library series. Reuses the online
  /// source's existing record when there is one; otherwise creates a new
  /// record under the shared identity.
  static History historyFor(LibrarySeries series, {int ep = 0, int page = 0}) {
    final identity = historyIdentityOf(series);
    final existing = HistoryManager().find(identity.id, identity.type);
    if (existing != null) return existing;
    final origin = originOfName(series.name);
    if (origin != null) {
      return History.fromMap({
        'type': identity.type.value,
        'time': DateTime.now().millisecondsSinceEpoch,
        'title': _titleWithoutPrefix(series.name, origin.id),
        'subtitle': series.authors,
        'cover': coverUrl(series.id),
        'ep': ep,
        'page': page,
        'id': identity.id,
        'readEpisode': <String>[],
        'max_page': null,
      });
    }
    return historyOf(series, ep: ep, page: page);
  }

  /// Fold legacy `nas_library` history entries into the matching online
  /// source entry, so older installs do not keep a duplicate record.
  static void migrateHistories() {
    if (_migrating) return;
    _migrating = true;
    try {
      final manager = HistoryManager();
      for (final entry in manager.getAll()) {
        if (entry.type != ComicType.nasLibrary) continue;
        final cached = cachedSeries(entry.id);
        final name = cached?.series.name ?? seriesNameForId(entry.id);
        if (name == null) continue;
        final origin = originOfName(name);
        if (origin == null) continue;
        final type = ComicType.fromKey(origin.sourceKey);
        final existing = manager.find(origin.id, type);
        if (existing == null || existing.time.isBefore(entry.time)) {
          final merged = History.fromMap({
            'type': type.value,
            'time': entry.time.millisecondsSinceEpoch,
            'title': existing != null && existing.title.isNotEmpty
                ? existing.title
                : _titleWithoutPrefix(name, origin.id),
            'subtitle': existing != null && existing.subtitle.isNotEmpty
                ? existing.subtitle
                : (cached?.series.authors ?? ''),
            'cover': existing != null && existing.cover.isNotEmpty
                ? existing.cover
                : coverUrl(entry.id),
            'ep': entry.ep,
            'page': entry.page,
            'id': origin.id,
            'readEpisode': {
              ...?existing?.readEpisode,
              ...entry.readEpisode,
            }.toList(),
            'max_page': entry.maxPage,
          });
          merged.group = entry.group;
          manager.addHistory(merged);
        }
        manager.remove(entry.id, ComicType.nasLibrary);
      }
    } catch (_) {
    } finally {
      _migrating = false;
    }
  }

  /// Reload title and cover of a history entry from the server.
  static Future<bool> refreshHistory(History history) async {
    final server = Nas.current;
    if (server == null) return false;
    try {
      final detail = await server.seriesDetail(history.id);
      if (server != Nas.current) return false;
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
        'books': [for (final book in books) book.toCache()],
      };
      while (cache.length > 80) {
        cache.remove(cache.keys.first);
      }
      appdata.implicitData['nasLibraryCache'] = cache;
      appdata.writeImplicitData();
    } catch (_) {}
    indexSeries([series]);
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
        books.add(LibraryBook.fromCache(b));
      }
      if (books.isEmpty) return null;
      final series = LibrarySeries(
        id: id,
        name: '${entry['name'] ?? ''}',
        booksCount: books.length,
        readCount: books.where((book) => book.completed).length,
        unreadCount: books.where((book) => !book.hasProgress).length,
        inProgressCount: books
            .where((book) => book.hasProgress && !book.completed)
            .length,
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
