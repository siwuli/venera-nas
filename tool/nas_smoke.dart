import 'dart:convert';
import 'dart:io';
import 'package:venera/network/library_connection.dart';
import 'package:venera/network/cbz_stream.dart';

Future<void> main(List<String> args) async {
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  final base = 'http://127.0.0.1:${server.port}';
  var moved = false, scanned = false;
  server.listen((r) async {
    final p = r.uri.path;
    final res = r.response;
    if (p.startsWith('/komga/')) {
      assert(
        r.headers.value('X-API-Key') == 'demo' &&
            r.headers.value('Authorization') == null,
      );
      if (p.endsWith('/scan')) {
        assert(r.method == 'POST' && moved);
        scanned = true;
        res.statusCode = 202;
      } else {
        assert(p == '/komga/api/v1/libraries');
        res.add(utf8.encode('[{"id":"123","name":"示例库"}]'));
      }
    } else {
      assert(
        r.headers.value('X-API-Key') == null &&
            r.headers.value('Authorization') == 'Basic dTpw',
      );
      switch (r.method) {
        case 'PROPFIND':
          res.statusCode = 207;
        case 'MKCOL':
          res.statusCode = 201;
        case 'HEAD':
          res.statusCode = moved ? 200 : 404;
        case 'PUT':
          assert(r.headers.chunkedTransferEncoding && !moved);
          final sink = File(args.first).openWrite();
          await sink.addStream(r);
          await sink.close();
          res.statusCode = 201;
        case 'MOVE':
          assert(r.headers.value('Overwrite') == 'F');
          assert(
            Uri.decodeFull(
              r.headers.value('Destination')!,
            ).endsWith('/漫画/示例书/章节 1.cbz'),
          );
          moved = true;
          res.statusCode = 201;
        default:
          res.statusCode = 400;
      }
    }
    await res.close();
  });
  final lib = LibraryConnection({
    'mode': 'komga',
    'url': '$base/komga/',
    'dav': '$base/dav',
    'user': 'u',
    'password': 'p',
    'token': 'demo',
    'plain': 'yes',
  });
  try {
    final roots = await lib.libraries();
    assert(roots['123'] == '示例库');
    await lib.checkDav();
    for (int i = 0; i < 2; i++) {
      final bytes = await File('assets/app_icon.png').readAsBytes();
      await lib.putBook(
        '漫画/示例书',
        '章节 1.cbz',
        cbz(
          Stream.fromIterable([
            ('00001.png', bytes),
            ('ComicInfo.xml', utf8.encode('<ComicInfo/>')),
          ]),
        ),
      );
    }
    await lib.scan('123');
    if (!scanned || !moved) throw StateError('Scan or MOVE missing');
    print('Komga and WebDAV mock checks passed');
  } finally {
    lib.close();
    await server.close(force: true);
  }
}
