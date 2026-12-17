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
  final String id;
  final String name;
  final int number;
  final int pages;
  final int? page;
  final bool completed;
  final String? readDate;

  const LibraryBook({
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
    return LibraryBook(
      id: '${j['id'] ?? ''}',
      name: '${j['name'] ?? ''}'.trim(),
      number: _toInt(j['number']),
      pages: _toInt(m['pagesCount']),
      page: p['page'] is num ? (p['page'] as num).toInt() : null,
      completed: p['completed'] == true,
      readDate: p['readDate']?.toString(),
    );
  }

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
      return '读到第 $page / $pages 页';
    }
    if (pages > 0) return '$pages 页';
    return '';
  }
}
