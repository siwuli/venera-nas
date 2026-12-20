import 'package:venera/network/library_connection.dart';

class CappedLibrary extends LibraryConnection {
  CappedLibrary() : super({'mode': 'komga'});
  bool repeat = false;
  int calls = 0;

  @override
  Future<dynamic> json(String method, String path, [Object? body]) async {
    final query = Uri.parse(path).queryParameters;
    if (query.containsKey('search')) return {'totalElements': 0, 'content': []};
    final page = int.parse(query['page']!);
    if (++calls > 12) throw StateError('pagination did not stop');
    final ids = repeat || page == 0
        ? [1]
        : page == 1
        ? [1, 2]
        : [3];
    return {
      'totalElements': 3,
      'content': [
        for (final id in ids) {'id': 's$id', 'name': 'JM$id-Title'},
      ],
    };
  }
}

Future<void> main() async {
  final server = CappedLibrary();
  final all = await server.allSeries('root').toList();
  if (all.map((e) => e.id).join(',') != 's1,s2,s3' || server.calls != 3) {
    throw StateError('incomplete index');
  }
  print('PASS capped and overlapping pages');
  final last = await server.listSeries('root', search: 'jm3');
  if (last.items.single.id != 's3' || last.total != 1) {
    throw StateError('search failed');
  }
  print('PASS folder-name search includes the last page');
  server.repeat = true;
  try {
    await server.allSeries('root').toList();
    throw StateError('repeated page accepted');
  } on String {
    if (server.calls != 8) throw StateError('unnecessary retries');
    print('PASS repeated pages fail before a partial index is returned');
  }
}
