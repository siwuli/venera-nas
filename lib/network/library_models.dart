int _toInt(dynamic v) => v is num ? v.toInt() : int.tryParse('$v') ?? 0;

class LibrarySeries {
  final String id;
  final String name;
  final int booksCount;
  final int readCount;
  final int unreadCount;
  final int inProgressCount;
  final String created;
  final String lastModified;
  final String authors;
  final String summary;
  final Map<String, String>? destination;
  final String? offlineLabel;

  const LibrarySeries({
    required this.id,
    required this.name,
    required this.booksCount,
    required this.readCount,
    required this.unreadCount,
    required this.inProgressCount,
    required this.created,
    required this.lastModified,
    required this.authors,
    required this.summary,
    this.destination,
    this.offlineLabel,
  });

  factory LibrarySeries.fromJson(Map<String, dynamic> j) {
    final meta = j['metadata'];
    final m = meta is Map ? meta : const {};
    final authors = m['authors'];
    return LibrarySeries(
      id: '${j['id'] ?? ''}',
      name: '${j['name'] ?? ''}'.trim(),
      booksCount: _toInt(j['booksCount']),
      readCount: _toInt(j['booksReadCount']),
      unreadCount: _toInt(j['booksUnreadCount']),
      inProgressCount: _toInt(j['booksInProgressCount']),
      created: '${j['created'] ?? ''}',
      lastModified: '${j['lastModified'] ?? ''}',
      authors: authors is List
          ? authors
                .map((e) => '$e'.trim())
                .where((e) => e.isNotEmpty)
                .join(' / ')
          : '${authors ?? ''}'.trim(),
      offlineLabel: j['offlineLabel'] as String?,
      destination: j['destination'] is Map
          ? Map<String, String>.from(j['destination'])
          : null,
      summary: '${m['summary'] ?? ''}'.trim(),
    );
  }

  String get progressLabel {
    if (booksCount <= 0) return '';
    if (readCount >= booksCount) return '已读完';
    if (readCount > 0) return '已读 $readCount / $booksCount';
    if (inProgressCount > 0) return '阅读中';
    return '未读';
  }
}

class LibraryBook {
  final String? storagePath;
  final String revision;
  final int sizeBytes;
  final bool? cbz;
  final String id;
  final String name;
  final int number;
  final int pages;
  final int? page;
  final bool completed;
  final String? readDate;

  const LibraryBook({
    this.storagePath,
    this.revision = '',
    this.sizeBytes = 0,
    this.cbz,
    required this.id,
    required this.name,
    required this.number,
    required this.pages,
    required this.page,
    required this.completed,
    required this.readDate,
  });

  factory LibraryBook.fromJson(Map<String, dynamic> j) {
    final media = j['media'];
    final rp = j['readProgress'];
    final m = media is Map ? media : const {};
    final p = rp is Map ? rp : const {};
    final readDate = [p['readDate'], p['lastModified']]
        .whereType<String>()
        .firstWhere(
          (value) => DateTime.tryParse(value) != null,
          orElse: () => '',
        );
    return LibraryBook(
      storagePath: j['storagePath'] as String?,
      revision: '${j['fileHash'] ?? ''}',
      sizeBytes: _toInt(j['sizeBytes']),
      cbz:
          j['cbz'] as bool? ??
          (j['url'] is String && (j['url'] as String).isNotEmpty
              ? (j['url'] as String).toLowerCase().endsWith('.cbz')
              : switch (m['mediaType']) {
                  'application/zip' || 'application/vnd.comicbook+zip' => true,
                  'application/pdf' ||
                  'application/epub+zip' ||
                  'application/x-rar-compressed' ||
                  'application/x-7z-compressed' => false,
                  _ => null,
                }),
      id: '${j['id'] ?? ''}',
      name: '${j['archiveName'] ?? j['name'] ?? ''}'.trim(),
      number: sourceChapterNumber(j),
      pages: _toInt(m['pagesCount']),
      page: p['page'] is num ? (p['page'] as num).toInt() : null,
      completed: p['completed'] == true,
      readDate: readDate.isEmpty ? null : readDate,
    );
  }

  Map<String, dynamic> toCache() => {
    'id': id,
    if (storagePath != null) 'storagePath': storagePath,
    'name': name,
    'number': number,
    'pages': pages,
    if (page != null) 'page': page,
    if (completed) 'completed': true,
    if (readDate != null) 'readDate': readDate,
  };

  factory LibraryBook.fromCache(Map entry) => LibraryBook.fromJson({
    'id': entry['id'],
    'storagePath': entry['storagePath'],
    'name': entry['name'],
    'archiveNumber': entry['number'],
    'media': {'pagesCount': entry['pages']},
    'readProgress': {
      'page': entry['page'],
      'completed': entry['completed'],
      'readDate': entry['readDate'],
    },
  });

  bool get hasProgress => completed || (page != null && page! >= 1);

  /// 1-based page to resume from. Completed books restart from the beginning.
  int get resumePage {
    if (completed) return 1;
    final n = page ?? 1;
    if (pages <= 0) return 1;
    return n.clamp(1, pages);
  }

  String get nameLabel {
    final trimmed = name.trim();
    if (trimmed.isNotEmpty) return trimmed;
    return number > 0 ? number.toString().padLeft(2, '0') : '未命名';
  }

  String get progressLabel {
    if (completed) return '已读完';
    if (page != null && page! >= 1 && pages > 0) {
      return '读到第 $resumePage / $pages 页';
    }
    if (pages > 0) return '$pages 页';
    return '';
  }
}

// Komga's top-level number can simply be a position in a partial series.
// Only the ordinal formats written by the downloaders take precedence.
int sourceChapterNumber(Map<String, dynamic> book) {
  final file = RegExp(
    r'^([0-9]{1,8})(?:\.cbz| .+ \[[a-f0-9]{16}\](?:\.cbz)?)?$',
    caseSensitive: false,
  ).firstMatch((book['name'] ?? '').toString());
  final meta = book['metadata'];
  final explicit =
      book['sourceNumber'] ?? (meta is Map ? meta['number'] : null);
  // A managed chapter can be titled "01" or "42.5" even when it is
  // episode 12. Prefer the verified Bridge index or imported ComicInfo.
  final imported =
      meta is Map && meta['title'] == book['name'] && meta['number'] != null;
  final raw =
      book['archiveNumber'] ??
      (imported ? meta['number'] : null) ??
      file?.group(1) ??
      explicit ??
      book['number'];
  // Decimal specials (e.g. 2.5) must not mark chapter 2 as downloaded.
  final number = num.tryParse('$raw');
  if (number == null || !number.isFinite || number <= 0 || number % 1 != 0) {
    return 0;
  }
  return number.toInt();
}

/// Use chronological order across time zones. A completed chapter should
/// not take precedence over an in-progress chapter.
LibraryBook? nextLibraryBook(List<LibraryBook> books) {
  LibraryBook? latest;
  DateTime? lastRead;
  for (final book in books) {
    if (book.completed || !book.hasProgress) continue;
    final time = DateTime.tryParse(book.readDate ?? '');
    if (latest == null ||
        (time != null && (lastRead == null || time.isAfter(lastRead)))) {
      latest = book;
      lastRead = time;
    }
  }
  return latest ??
      books.where((book) => !book.completed).firstOrNull ??
      books.firstOrNull;
}

/// Never substitute a different chapter's last recorded page count.
int bookPageCount(List<LibraryBook>? books, String id) {
  if (books == null || id.isEmpty) return 0;
  for (final book in books) {
    if (book.id == id && book.pages > 0) return book.pages;
  }
  return 0;
}

LibraryBook? chapterBook(List<LibraryBook> books, int number) {
  if (number <= 0) return null;
  LibraryBook? match;
  for (final book in books) {
    if (book.number != number) continue;
    if (match != null) return null;
    match = book;
  }
  return match;
}

// Reader indices are dense and one-based. Source history may have gaps.
int historyChapter(List<LibraryBook> books, int position) {
  if (position < 1) return 1;
  final book = books.elementAtOrNull(position - 1);
  return book != null && book.number > 0 ? book.number : position;
}

({int position, int page}) resumeChapter(
  List<LibraryBook> books,
  int episode,
  int page,
) {
  final found = chapterBook(books, episode);
  if (found == null) {
    return (position: 1, page: books.firstOrNull?.resumePage ?? 1);
  }
  final preferred = page > 0 ? page : found.resumePage;
  return (
    position: books.indexOf(found) + 1,
    page: found.pages > 0 ? preferred.clamp(1, found.pages) : 1,
  );
}

List<String> missingChapterIds(Iterable<String> ids, Set<int> present) => [
  for (final (i, id) in ids.indexed)
    if (!present.contains(i)) id,
];
