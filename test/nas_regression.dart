import 'package:venera/network/library_models.dart';
import 'package:venera/network/library_connection.dart';

void check(bool ok, String label) {
  if (!ok) throw StateError(label);
  print('PASS $label');
}

void main() {
  final titled = LibraryBook.fromJson({
    'name': '第12章 · 01',
    'archiveNumber': 12,
    'archiveName': '01',
    'number': 1,
  });
  check(
    titled.nameLabel == '01' &&
        titled.number == 12 &&
        LibraryBook.fromCache(titled.toCache()).number == 12 &&
        sourceChapterNumber({
              'name': '01',
              'number': 1,
              'metadata': {'title': '01', 'number': '12'},
            }) ==
            12,
    'archive identity beats a numeric chapter title',
  );
  final five = LibraryBook.fromJson({
    'name': '05',
    'id': 'b',
    'number': 1,
    'sourceNumber': '1',
    'media': {'pagesCount': 20},
  });
  final eight = LibraryBook.fromJson({
    'name': '08.cbz',
    'id': 'c',
    'number': 2,
    'media': {'pagesCount': 15},
  });
  final partial = [five, eight];
  check(
    bookPageCount(partial, 'c') == 15 &&
        bookPageCount(partial, 'absent') == 0 &&
        bookPageCount(null, 'b') == 0,
    'only the requested book supplies its page count',
  );
  check(
    chapterBook([five], 1) == null && chapterBook([five], 5) == five,
    '05.cbz is never chapter one',
  );
  check(
    chapterBook([five, five], 5) == null,
    'ambiguous numbers are not guessed',
  );
  check(
    sourceChapterNumber({
          'name': '00004 abc [0123456789abcdef]',
          'number': 1,
        }) ==
        4,
    'hashed CBZ filename',
  );
  check(
    sourceChapterNumber({
          'name': 'Vol',
          'number': 1,
          'metadata': {'number': '7'},
        }) ==
        7,
    'direct Komga metadata',
  );
  check(
    historyChapter(partial, 1) == 5 && historyChapter(partial, 2) == 8,
    'reader to source numbering',
  );
  check(
    resumeChapter(partial, 8, 12) == (position: 2, page: 12),
    'source to reader numbering',
  );
  check(
    resumeChapter(partial, 4, 17) == (position: 1, page: 1),
    'unavailable episode does not transfer page',
  );
  check(
    missingChapterIds(List.generate(8, (i) => 'e$i'), {4, 7}).join(',') ==
        'e0,e1,e2,e3,e5,e6',
    'only missing chapters',
  );
  check(
    resumeChapter(partial, 8, 100).page == 15 &&
        resumeChapter(partial, 5, 0).page == 1,
    'resume within the current page count after a book was replaced',
  );
  check(
    sourceChapterNumber({'name': 'special', 'number': 2.5}) == 0 &&
        sourceChapterNumber({'name': 'normal', 'sourceNumber': '3.0'}) == 3,
    'special chapters do not collide with integer episodes',
  );
  final progress = LibraryBook.fromJson({
    'id': 'active',
    'name': '05.cbz',
    'media': {'pagesCount': 18},
    'readProgress': {'page': 12, 'lastModified': '2026-10-01T10:00:00Z'},
  });
  final older = LibraryBook.fromJson({
    'id': 'earlier',
    'readProgress': {'page': 5, 'readDate': '2026-10-01T14:00:00+08:00'},
  });
  final later = LibraryBook.fromJson({
    'id': 'later',
    'readProgress': {
      'page': 3,
      'readDate': '',
      'lastModified': '2026-10-01T12:00:00Z',
    },
  });
  check(
    nextLibraryBook([older, progress, later]) == later,
    'empty read dates fall back to the last modification across time zones',
  );
  final completed = LibraryBook.fromJson({
    'readProgress': {'completed': true},
  });
  check(
    nextLibraryBook([completed, five]) == five &&
        nextLibraryBook([completed]) == completed &&
        nextLibraryBook([]) == null,
    'finished books are only reopened when all chapters are complete',
  );
  final cached = LibraryBook.fromCache(progress.toCache());
  check(
    cached.resumePage == 12 &&
        cached.readDate == '2026-10-01T10:00:00Z' &&
        cached.number == 5 &&
        !cached.completed,
    'offline cache retains source numbering and reading progress',
  );
  check(
    !LibraryBook.fromCache({
      'id': 'legacy',
      'number': 2,
      'pages': 30,
    }).hasProgress,
    'older caches without progress are still readable',
  );
  final a = LibraryConnection({
    'url': 'https://a.invalid',
    'serverId': 'bridge:one',
  });
  final b = LibraryConnection({
    'url': 'https://b.invalid',
    'serverId': 'bridge:one',
  });
  final c = LibraryConnection({
    'url': 'https://a.invalid',
    'serverId': 'bridge:two',
  });
  check(
    a.cacheScope == b.cacheScope && a.cacheScope != c.cacheScope,
    'image cache survives URL changes and separates different servers',
  );
  final endpoint = LibraryConnection({
    'url': 'https://a.invalid',
    'token': 'secret',
  });
  check(
    endpoint.cacheScope !=
            LibraryConnection({'url': 'https://other.invalid'}).cacheScope &&
        !endpoint.cacheScope.contains('secret') &&
        !endpoint.cacheScope.contains('a.invalid'),
    'unidentified endpoints stay separate without exposing connection details',
  );
  check(
    a.sameStorage(b) && !a.sameStorage(c),
    'identity survives URL changes and isolates other servers',
  );
  check(
    !a.sameStorage(LibraryConnection({'url': 'https://other.invalid'})),
    'unknown remote isolated',
  );
}
