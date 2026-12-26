import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:venera/network/library_connection.dart';
import 'package:venera/network/library_models.dart';
import 'package:venera/network/original_archive.dart';
import 'package:venera/network/offline_layout.dart';

void verify(bool ok, String label) {
  if (!ok) throw StateError(label);
  print('PASS $label');
}

Future<void> main() async {
  final temp = await Directory.systemTemp.createTemp('original-');
  final http = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  final base = 'http://127.0.0.1:${http.port}';
  final rng = Random(432);
  final image = List.generate(1250001, (_) => rng.nextInt(256));
  final zip = Archive()
    ..addFile(ArchiveFile('pages/10.jpg', 1, [10]))
    ..addFile(ArchiveFile('pages/02.jpg', image.length, image))
    ..addFile(ArchiveFile('ComicInfo.xml', 4, [1, 2, 3, 4]))
    ..addFile(ArchiveFile('extras/info.txt', 3, [1, 2, 3]));
  final data = ZipEncoder().encode(zip);
  final digest = sha256.convert(data);
  String mode = 'bridge', behavior = 'normal';
  int calls = 0;
  String? lastRange;
  var wrong = false;
  http.listen((req) async {
    final res = req.response;
    try {
      final body = await utf8.decoder.bind(req).join();
      final path = req.uri.path;
      if (path == '/libraries') {
        res.write(
          jsonEncode({
            'roots': {'Books': '长篇'},
            'serverId': 'fixture',
            'originalFile': 1,
          }),
        );
        return;
      }
      if (path == '/library/storage/list') {
        res.write(
          jsonEncode([
            {'name': '第01话.cbz', 'directory': false},
          ]),
        );
        return;
      }
      calls++;
      final correct = switch (mode) {
        'bridge' =>
          req.method == 'POST' &&
              path == '/library/storage/file' &&
              req.headers.value('authorization') == 'Bearer secret' &&
              jsonDecode(body)['path'] == 'Books/A/第01话.cbz',
        'komga' =>
          req.method == 'GET' &&
              path == '/api/v1/books/book/file' &&
              req.headers.value('X-API-Key') == 'secret',
        _ =>
          req.method == 'GET' &&
              req.uri.pathSegments.last == '第01话.cbz' &&
              req.headers.value('authorization')!.startsWith('Basic '),
      };
      if (!correct) wrong = true;
      if (behavior == 'forbid') {
        res.statusCode = 403;
        return;
      }
      lastRange = req.headers.value('range');
      int start = 0;
      if (lastRange != null && behavior != 'changed') {
        if (req.headers.value('if-range') != '"v1"') wrong = true;
        start = int.parse(lastRange!.substring(6, lastRange!.length - 1));
        res.statusCode = 206;
        final off = behavior == 'bad' ? start + 1 : start;
        res.headers.set(
          'Content-Range',
          'bytes $off-${data.length - 1}/${data.length}',
        );
      }
      res.headers.set('ETag', behavior == 'changed' ? '"v2"' : '"v1"');
      res.contentLength = data.length - start;
      res.add(data.sublist(start));
    } finally {
      try {
        await res.close();
      } on IOException {
        /* cancelled request */
      }
    }
  });
  try {
    for (final kind in ['bridge', 'komga', 'webdav']) {
      mode = kind;
      final server = LibraryConnection({
        'mode': mode,
        'url': base,
        'plain': 'yes',
        'token': 'secret',
        if (mode == 'webdav') ...{'dav': base, 'user': 'u', 'password': 'p'},
      });
      try {
        final book = mode == 'bridge'
            ? (await server.storageDetail(
                'Books/A',
                await server.libraries(),
              )).books.single
            : LibraryBook.fromJson({
                'id': mode == 'komga' ? 'book' : 'A/第01话.cbz',
                'cbz': true,
                'sizeBytes': data.length,
              });
        final archive = OriginalArchive(
          Directory(p.join(temp.path, mode)),
          book,
        );
        final card = File(p.join(temp.path, 'card-$mode.cbz'));
        final partial = File(p.join(temp.path, '.card-$mode.cbz.partial'));
        var checked = 0;
        var duringDownload = false;
        Future<void> run({bool pause = false, bool stream = false}) async {
          var stopped = false;
          await archive.fetch(
            server,
            document: stream ? card : null,
            beforePublish: stream
                ? () async {
                    await archive.inspect(false);
                  }
                : null,
            onVerify: (n, total) {
              checked = n;
            },
            check: () {
              if (stopped) throw 'paused';
            },
            progress: (saved, total, n) {
              if (total != data.length || saved > total) wrong = true;
              if (stream &&
                  n > 0 &&
                  saved < total &&
                  card.existsSync() &&
                  card.lengthSync() == saved &&
                  partial.existsSync()) {
                duringDownload = true;
              }
              if (pause && saved > 0) stopped = true;
            },
          );
        }

        final before = calls;
        await run();
        verify(
          calls == before + 1 &&
              !wrong &&
              await sha256.bind(archive.file.openRead()).single == digest,
          '$kind: one original request, authenticated, exact bytes',
        );
        await run();
        verify(
          lastRange == 'bytes=${data.length - 1}-' &&
              await sha256.bind(archive.file.openRead()).single == digest,
          '$kind: reuse full file after pause before publishing',
        );
        final cover = await archive.inspect(true);
        verify(
          cover?.bytes.length == image.length,
          '$kind: first page only for cover',
        );
        final out = File(p.join(temp.path, '$mode.cbz'));
        await archive.publish(out);
        verify(
          await sha256.bind(out.openRead()).single == digest,
          '$kind: unchanged archive and extras',
        );
        await File(
          p.join(temp.path, '.$mode.cbz.partial'),
        ).writeAsString('$mode.cbz');
        verify(
          await chapterPacked(out, original: true, pages: 2) &&
              (await offlineImages(out, temp.path)).length == 2,
          '$kind: recover and read nested originals',
        );
        try {
          await run(pause: true, stream: true);
          throw StateError('pause');
        } on String catch (e) {
          if (e != 'paused') rethrow;
        }
        final n = await archive.file.length();
        verify(
          n > 0 &&
              n < data.length &&
              duringDownload &&
              !card.existsSync() &&
              !partial.existsSync(),
          '$kind: writes during transfer, pause retains only cache',
        );
        behavior = 'bad';
        try {
          await run();
          throw StateError('bad range');
        } on String catch (e) {
          verify(
            e.contains('不匹配') && await archive.file.length() == n,
            '$kind: wrong range not appended',
          );
        }
        behavior = 'normal';
        await run(stream: true);
        verify(
          checked == data.length &&
              !partial.existsSync() &&
              await sha256.bind(card.openRead()).single == digest,
          '$kind: resumed document exactly matches source and was fully verified',
        );
        verify(
          lastRange == 'bytes=$n-' &&
              !wrong &&
              await sha256.bind(archive.file.openRead()).single == digest,
          '$kind: range resume exact match',
        );
        await archive.file.writeAsBytes([0, 0, 0]);
        behavior = 'changed';
        await run();
        verify(
          await sha256.bind(archive.file.openRead()).single == digest,
          '$kind: HTTP 200 replaces prefix',
        );
        behavior = 'forbid';
        try {
          await run();
          throw StateError('unexpected permission');
        } on String catch (e) {
          verify(e.contains('权限'), '$kind: permission denied stops');
        }
        behavior = 'normal';
      } finally {
        server.close();
      }
    }
  } finally {
    await http.close(force: true);
    await temp.delete(recursive: true);
  }
}
