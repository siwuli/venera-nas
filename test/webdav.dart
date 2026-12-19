import 'dart:io';
import 'package:venera/network/library_connection.dart';

void check(bool ok, String name) {
  if (!ok) throw StateError(name);
  print('PASS $name');
}

Future<void> main() async {
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  final base = 'http://127.0.0.1:${server.port}';
  final lib = LibraryConnection({
    'mode': 'komga',
    'url': '$base/komga',
    'dav': '$base/dav',
    'user': 'u',
    'password': 'p',
    'token': 'demo',
    'plain': 'yes',
  });
  var put = 201, move = 412, deletes = 0, moves = 0, uploads = 0;
  bool exists = false, race = false;
  server.listen((request) async {
    final res = request.response;
    await request.drain<void>();
    switch (request.method) {
      case 'MKCOL':
        res.statusCode = 405;
      case 'HEAD':
        res.statusCode = exists ? 200 : 404;
      case 'PUT':
        uploads++;
        if (request.headers.value('If-None-Match') != '*')
          throw StateError('PUT must be exclusive');
        res.statusCode = put;
      case 'MOVE':
        moves++;
        if (request.headers.value('Overwrite') != 'F')
          throw StateError('MOVE must not replace a book');
        if (race) exists = true;
        res.statusCode = move;
      case 'DELETE':
        if (!request.uri.path.endsWith('.part'))
          throw StateError('not a temporary file');
        deletes++;
        res.statusCode = 204;
      default:
        res.statusCode = 400;
    }
    await res.close();
  });
  Future<bool> upload([String name = '01.cbz']) async {
    try {
      await lib.putBook('series', name, Stream.value([1, 2, 3]));
      return true;
    } on String {
      return false;
    }
  }

  try {
    check(
      !await upload('..') && uploads == 0,
      'invalid filename never starts uploading',
    );
    put = 412;
    check(
      !await upload() && deletes == 0 && moves == 0,
      'never delete another upload after a PUT conflict',
    );
    put = 201;
    check(
      !await upload() && deletes == 1 && moves == 1,
      'MOVE failure without a published file cleans up and fails',
    );
    race = true;
    check(
      await upload() && deletes == 2 && moves == 2,
      'concurrent publication is verified and the partial upload removed',
    );
    check(
      await upload() && uploads == 3,
      'a published chapter is not uploaded twice',
    );
    exists = false;
    race = false;
    move = 201;
    check(
      await upload() && deletes == 2 && moves == 3,
      'successful MOVE does not trigger DELETE',
    );
  } finally {
    lib.close();
    await server.close(force: true);
  }
}
