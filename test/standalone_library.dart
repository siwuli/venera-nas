import 'dart:convert';
import 'dart:io';
import 'package:archive/archive.dart';
import 'package:venera/network/library_connection.dart';
import 'package:venera/network/dav_cbz.dart';

void verify(bool test, String label) {
  if (!test) throw StateError(label);
  print('PASS $label');
}

Future<void> main() async {
  final temp = await Directory.systemTemp.createTemp('venera-direct-');
  final http = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  final base = 'http://127.0.0.1:${http.port}';
  final zip = Archive()
    ..addFile(ArchiveFile('nested/10.jpg', 1, [10]))
    ..addFile(ArchiveFile('../2.jpg', 1, [2]))
    ..addFile(ArchiveFile('ComicInfo.xml', 1, [0]));
  final data = ZipEncoder().encode(zip);
  final calls = <String>[];
  int progress = 0;
  bool useKey = false;
  http.listen((r) async {
    final path = r.uri.path;
    calls.add(path);
    final auth = r.headers.value('Authorization');
    final key = r.headers.value('X-API-Key');
    final body = await utf8.decoder.bind(r).join();
    final dav = path.startsWith('/dav/');
    final expected = dav ? 'dav:secret' : 'reader@example.org:pass';
    if (!dav && useKey
        ? (key != 'demo' || auth != null)
        : (auth != 'Basic ${base64Encode(utf8.encode(expected))}' ||
              key != null)) {
      r.response.statusCode = 401;
    } else if (dav && r.method == 'PROPFIND') {
      r.response.statusCode = 207;
      r.response.write('''<d:multistatus xmlns:d="DAV:">
        <d:response><d:href>/dav/</d:href></d:response>
        <d:response><d:href>/dav/%E6%BC%AB%E7%94%BB/</d:href></d:response>
        <d:response><d:href>/dav/ABC%20book.cbz</d:href></d:response>
        <d:response><d:href>/dav/%2e%2e%2fprivate.cbz</d:href></d:response>
        <d:response><d:href>/other/xyz.cbz</d:href></d:response>
        </d:multistatus>''');
    } else if (dav && path == '/dav/ABC%20book.cbz') {
      r.response.add(data);
    } else if (path == '/komga/api/v1/libraries') {
      r.response.write('[{"id":"1","name":"Books"}]');
    } else if (path == '/komga/api/v1/series' &&
        r.uri.queryParameters['library_id'] == '1') {
      r.response.write(
        '{"content":[{"id":"s","name":"Series"}],"totalElements":1}',
      );
    } else if (path == '/komga/api/v1/series/s') {
      r.response.write('{"id":"s","name":"Series"}');
    } else if (path == '/komga/api/v1/series/s/books') {
      r.response.write(
        '{"content":[{"id":"b","name":"01.cbz","media":{"pagesCount":20}},'
        '{"id":"deleted","name":"02.cbz","deleted":true,"media":{"pagesCount":5}}]}',
      );
    } else if (path == '/komga/api/v1/books/b/pages/2') {
      r.response.add([1, 2, 3]);
    } else if (path == '/komga/api/v1/books/b/read-progress' &&
        r.method == 'PATCH') {
      progress = jsonDecode(body)['page'] as int;
      r.response.statusCode = 204;
    } else {
      r.response.statusCode = 404;
    }
    await r.response.close();
  });
  try {
    for (final api in [false, true]) {
      useKey = api;
      final c = LibraryConnection({
        'mode': 'komga',
        'url': '$base/komga/',
        'plain': 'yes',
        if (api)
          'token': 'demo'
        else ...{
          'email': 'reader@example.org',
          'komgaPassword': 'pass',
        },
      });
      try {
        verify(!c.hasDav && !c.canUpload && !c.bridge, 'Komga only');
        final root = (await c.libraries()).keys.single;
        final series = (await c.listSeries(root)).items.single;
        final book = (await c.seriesDetail(series.id)).books.single;
        verify(
          book.pages == 20 && (await c.bookPage(book.id, 2)).last == 3,
          'Komga pages',
        );
        progress = 0;
        await c.updateProgress(book.id, page: 2);
        verify(
          progress == 2 && calls.every((s) => s.startsWith('/komga/api/')),
          api ? 'API key progress' : 'email progress',
        );
      } finally {
        c.close();
      }
    }
    final c = LibraryConnection({
      'mode': 'webdav',
      'dav': '$base/dav/',
      'plain': 'yes',
      'user': 'dav',
      'password': 'secret',
    });
    try {
      await c.libraries();
      await c.checkDav();
      final rows = await c.davList('');
      verify(
        c.canUpload &&
            !c.bridge &&
            rows.length == 2 &&
            rows.first.name == '漫画' &&
            rows.first.directory &&
            rows.last.name == 'ABC book.cbz',
        'WebDAV only listing',
      );
      final file = File.fromUri(temp.uri.resolve('input.cbz'));
      await c.downloadDavBook(rows.last.name, file);
      final dest = await temp.createTemp('book-');
      final cover = extractDavPages((file.path, dest.path));
      verify(
        cover == '00000.jpg' &&
            File.fromUri(dest.uri.resolve(cover)).readAsBytesSync().first ==
                2 &&
            dest.listSync().length == 2 &&
            !File.fromUri(temp.uri.resolve('2.jpg')).existsSync(),
        'CBZ numbered pages, natural order, no member paths',
      );
    } finally {
      c.close();
    }
  } finally {
    await http.close(force: true);
    await temp.delete(recursive: true);
  }
}
