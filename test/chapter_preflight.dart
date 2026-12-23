import 'dart:io';
import 'package:venera/network/download_inventory.dart';
import 'package:venera/network/library_models.dart';
import 'package:venera/network/chapter_preflight.dart';
import 'package:venera/network/library_connection.dart';

void check(bool result, String message) {
  if (!result) throw StateError(message);
  print('PASS $message');
}

class MockServer extends LibraryConnection {
  MockServer() : super({}) {
    chapterStatus = true;
  }
  @override
  Future<String?> locate(String root, String path) async => 'series';
  @override
  Future<({LibrarySeries series, List<LibraryBook> books})> seriesDetail(
    String id,
  ) async => (
    series: LibrarySeries.fromJson({}),
    books: [
      LibraryBook.fromJson({'name': '00001 Title [b4575a44c1b8cd96].cbz'}),
    ],
  );
  final completed = <String>{};
  int batches = 0, finishes = 0;
  bool corrupt = false;
  final updates = <Map>[];
  String? running;
  String? ready;
  void Function()? duringQuery;

  @override
  Future<dynamic> json(String method, String path, [Object? body]) async {
    if (path == '/status/${"a" * 64}') return updates.removeAt(0);
    if (path.startsWith('/finish/')) {
      finishes++;
      return {'state': 'done'};
    }
    if (method != 'POST' || path != '/status/chapters') throw StateError(path);
    batches++;
    duringQuery?.call();
    if (corrupt) return {'chapters': []};
    final rows = (body as Map)['chapters'] as List;
    if (rows.length > 128) throw StateError('oversized');
    return {
      'chapters': rows.map((row) {
        final ep = row['ep'] as String;
        var state = completed.contains(ep) ? 'done' : 'missing';
        if (ep == running) {
          running = null;
          completed.add(ep);
          state = 'queued';
        } else if (ep == ready) {
          state = 'ready';
        }
        return {'ep': ep, 'state': state, 'key': 'a' * 64};
      }).toList(),
    };
  }
}

ChapterPreflight plan(LibraryConnection server, int count) => ChapterPreflight(
  server: server,
  root: 'Books',
  path: 'Series',
  davDirectory: 'Books/Series',
  source: 'demo',
  id: 'serial',
  chapters: List.generate(count, (i) => (ep: 'ep$i', number: i + 1)),
);

Future<void> main() async {
  final storage = MockServer();
  final episodes = List.generate(229, (i) => 'ep$i');
  final stale = List.generate(
    42,
    (i) => LibraryBook.fromJson({
      'id': 'b$i',
      'number': i + 1,
      'name': 'chapter ${i + 1}',
    }),
  );
  Future<DownloadInventory> inspect() => DownloadInventory.inspect(
    episodes: episodes,
    liveBooks: stale,
    destination: plan(storage, episodes.length),
  );
  storage.completed.addAll(episodes.take(42));
  var inventory = await inspect();
  check(
    inventory.saved.length == 42 &&
        inventory.readable.length == 42 &&
        storage.batches == 2,
    '229 chapters with 42 saved, two read-only batches',
  );
  storage.completed.removeAll(episodes.take(40));
  inventory = await inspect();
  check(
    inventory.saved.length == 2 &&
        inventory.readable.first.number == 41 &&
        inventory.readable.last.number == 42,
    'deleted chapters disappear without renumbering survivors',
  );
  storage.completed.clear();
  inventory = await inspect();
  check(
    inventory.saved.isEmpty && inventory.readable.isEmpty,
    'stale 42-book catalog cannot revive a deleted directory',
  );
  storage.completed.add('ep218');
  inventory = await inspect();
  check(
    inventory.saved.single == 218 && inventory.readable.isEmpty,
    'new archive ahead of Komga scan does not create a false reading link',
  );
  storage.corrupt = true;
  bool unknown = false;
  try {
    await inspect();
  } catch (_) {
    unknown = true;
  }
  check(
    unknown,
    'failed verification remains unknown instead of using a stale count',
  );
  final empty = await DownloadInventory.inspect(
    episodes: episodes,
    liveBooks: [],
  );
  check(
    empty.saved.isEmpty && empty.readable.isEmpty,
    'empty live catalog means no remote downloads',
  );
  final duplicate = await DownloadInventory.inspect(
    episodes: episodes,
    liveBooks: [stale.first, stale.first, stale.last],
  );
  check(
    duplicate.saved.single == 41,
    'ambiguous chapter numbers do not count as saved',
  );
  final preview = MockServer()
    ..completed.addAll(['ep0', 'ep128'])
    ..running = 'ep1'
    ..ready = 'ep2';
  final result = await plan(preview, 130).snapshot();
  check(
    preview.batches == 2 &&
        preview.finishes == 0 &&
        result.length == 4 &&
        result['ep0'] == 'done' &&
        result['ep1'] == 'queued' &&
        result['ep2'] == 'ready' &&
        result['ep128'] == 'done' &&
        !result.containsKey('ep4'),
    'selection preview batches, no finish or ticket side effects',
  );
  preview.corrupt = true;
  var rejected = false;
  try {
    await plan(preview, 1).snapshot();
  } catch (_) {
    rejected = true;
  }
  check(rejected, 'reject malformed preview');
  final server = MockServer();
  final calls = <String>[];
  var skipped = 0, paused = false;
  Future<void> run(ChapterPreflight job) async {
    for (var i = 0; i < job.chapters.length; i++) {
      await job.loadIfMissing(
        i,
        'Title',
        check: () {
          if (paused) throw 'paused';
        },
        waiting: (_) {},
        skipped: (_) {
          skipped++;
        },
        load: () async {
          calls.add(job.chapters[i].ep);
          return 1;
        },
      );
    }
  }

  server.completed.addAll(List.generate(36, (i) => 'ep$i'));
  await run(plan(server, 49));
  check(
    skipped == 36 &&
        calls.length == 13 &&
        calls.first == 'ep36' &&
        server.batches == 1,
    'resume 36/49: 13 page-list calls',
  );
  server.completed.addAll(calls);
  calls.clear();
  await run(plan(server, 49));
  check(calls.isEmpty, 'fresh task after restart: zero page-list calls');
  server.completed.remove('ep7');
  await run(plan(server, 49));
  check(
    calls.length == 1 && calls.single == 'ep7',
    'deleted archive goes back into missing list',
  );
  calls.clear();
  server.running = 'ep7';
  server.ready = 'ep9';
  server.completed.remove('ep9');
  await run(plan(server, 49));
  check(
    calls.isEmpty && server.finishes == 1,
    'server job or complete staging never requests tickets',
  );
  server.transferStatus = true;
  server.running = 'ep0';
  server.updates.addAll([
    {'state': 'queued', 'phase': 'downloading', 'saved': 3},
    {'state': 'relay', 'phase': 'failed', 'error': 'http_403'},
  ]);
  final observed = <String>[];
  var stopped = false;
  try {
    await plan(server, 1).loadIfMissing(
      0,
      'Title',
      check: () {},
      waiting: (_) {},
      skipped: (_) {},
      observing: (row) => observed.add(row['phase']),
      load: () async {
        calls.add('ep0');
        return 1;
      },
    );
  } on String {
    stopped = true;
  }
  check(
    stopped && observed.join(',') == 'downloading,failed' && calls.isEmpty,
    'restored task shows progress and failure without reapplying for tickets',
  );
  server.transferStatus = false;
  server.completed.addAll(List.generate(257, (i) => 'ep$i'));
  server.ready = null;
  server.batches = 0;
  await run(plan(server, 257));
  check(server.batches == 3 && calls.isEmpty, 'multiple batches');
  Future<void> blocked(String label) async {
    var failed = false;
    try {
      await run(plan(server, 1));
    } on String {
      failed = true;
    }
    check(failed && calls.isEmpty, label);
  }

  server.completed.clear();
  server.corrupt = true;
  await blocked('malformed response stops before source');
  server.corrupt = false;
  server.duringQuery = () {
    paused = true;
  };
  await blocked('pause during check stops before source');
  server.duringQuery = null;
  paused = false;
  server.chapterStatus = false;
  final old = plan(server, 1);
  old.completed.add('ep0');
  await run(old);
  check(calls.isEmpty, 'legacy checkpoint skips paid chapter');
  server.indexed = true;
  await run(plan(server, 1));
  check(calls.isEmpty, 'legacy Komga filename skips paid chapter');

  final http = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  final base = 'http://127.0.0.1:${http.port}';
  final dav = LibraryConnection({
    'mode': 'komga',
    'url': base,
    'dav': '$base/dav',
    'token': 'x',
    'user': 'u',
    'password': 'p',
    'plain': 'yes',
  });
  final one = plan(dav, 1);
  var code = 200;
  final records = <String>{};
  bool clean = false;
  http.listen((r) async {
    await r.drain<void>();
    if (clean) {
      final name = r.uri.pathSegments.last;
      switch (r.method) {
        case 'HEAD':
          r.response.statusCode = records.contains(name) ? 200 : 404;
        case 'PROPFIND':
          r.response.statusCode = 207;
          r.response.write(
            '<multistatus xmlns="DAV:"><response><href>/dav/Books/Series/</href></response>',
          );
          for (final f in records) {
            r.response.write(
              '<response><href>/dav/Books/Series/${Uri.encodeComponent(f)}</href></response>',
            );
          }
          r.response.write('</multistatus>');
        case 'MKCOL':
          r.response.statusCode = 405;
        case 'PUT':
          r.response.statusCode = 201;
        case 'MOVE':
          records.add(
            Uri.parse(r.headers.value('Destination')!).pathSegments.last,
          );
          r.response.statusCode = 201;
        default:
          r.response.statusCode = 500;
      }
    } else if (r.method == 'HEAD') {
      r.response.statusCode = code;
    } else if (r.method == 'PROPFIND') {
      r.response.statusCode = 207;
      r.response.write(
        '<multistatus xmlns="DAV:"><response><href>/dav/Books/Series/old%20%5B${one.tag("ep0")}%5D.cbz</href></response></multistatus>',
      );
    } else {
      r.response.statusCode = 500;
    }
    await r.response.close();
  });
  try {
    final previewDav = await plan(dav, 2).snapshot();
    check(
      previewDav.length == 1 && previewDav['ep0'] == 'done',
      'WebDAV preview binds renamed chapter by tag',
    );
    await run(one);
    check(calls.isEmpty, 'WebDAV HEAD hits before tickets');
    code = 404;
    await run(plan(dav, 1));
    check(calls.isEmpty, 'renamed WebDAV archive matched by tag');
    code = 503;
    var failed = false;
    try {
      await run(plan(dav, 1));
    } on String {
      failed = true;
    }
    check(failed && calls.isEmpty, 'WebDAV server error stops before source');
    clean = true;
    final transfer = plan(dav, 2);
    int loaded = 0;
    Future<void> receive(ChapterPreflight t, int i, String title) async {
      final result = await t.loadIfMissing(
        i,
        title,
        check: () {},
        waiting: (_) {},
        skipped: (_) {},
        load: () async => ++loaded,
      );
      if (result != null) {
        records.add(t.filename(t.chapters[i].ep, i + 1, title));
      }
    }

    await receive(transfer, 0, '第180话');
    await receive(transfer, 1, '第180话');
    await receive(plan(dav, 2), 0, 'new title');
    check(
      loaded == 2 &&
          records.contains('第180话.cbz') &&
          records.contains('第180话 (2).cbz') &&
          (await plan(dav, 2).snapshot()).length == 2,
      'WebDAV clean title, duplicate title and resume',
    );
    records.remove('第180话.cbz');
    check(
      (await plan(dav, 2).snapshot()).keys.single == 'ep1',
      'WebDAV missing CBZ is not a completed record',
    );
  } finally {
    dav.close();
    await http.close(force: true);
  }
}
