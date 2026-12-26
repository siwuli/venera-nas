import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';
import 'package:crypto/crypto.dart';
import 'package:xml/xml.dart';
import 'library_bytes.dart';
import 'library_models.dart';

final davChapterRecord = RegExp(
  r'^\.venera-([0-9a-f]{16})-([0-9a-f]{16})\.json$',
);

class LibraryConnection {
  final Map<String, String> data;
  bool indexed = false;
  bool chapterStatus = false;
  bool transferStatus = false;
  bool originalFile = false;
  bool storageIndex = false;
  bool serverDirect = true;
  int? maxDownloadThreads;
  Map<String, int> threadOptions(int requested) {
    final max = maxDownloadThreads;
    return max == null ? {} : {'threads': requested.clamp(1, max)};
  }

  bool imageTicket = false;
  String get policy => switch (this['policy']) {
    'server' => 'server',
    'auto' => 'auto',
    'relay' => 'relay',
    _ => 'ask',
  };
  void Function()? onIdentityResolved;
  String get identity => this['serverId'];

  // Scope image keys to the verified storage, never to credentials. Until
  // identification succeeds, endpoints must stay isolated from each other.
  String get cacheScope => identity.isNotEmpty
      ? identity
      : 'endpoint:${sha256.convert(utf8.encode(jsonEncode([bridge, url, dav])))}';

  bool sameStorage(LibraryConnection other) {
    if (bridge != other.bridge || davOnly != other.davOnly) return false;
    if (identity.isNotEmpty && other.identity.isNotEmpty) {
      return identity == other.identity;
    }
    return url == other.url && dav == other.dav;
  }

  LibraryConnection(this.data);
  String operator [](String k) => data[k] ?? '';
  bool get hasDav => !bridge && dav.isNotEmpty;
  bool get canUpload => bridge || hasDav;
  bool get davOnly => this['mode'] == 'webdav';
  bool get bridge => !davOnly && this['mode'] != 'komga';
  String get name => this['name'].isEmpty
      ? (bridge
            ? 'Venera Bridge'
            : davOnly
            ? 'WebDAV'
            : 'Komga')
      : this['name'];
  String get pin => this['pin'].replaceAll(':', '').trim().toLowerCase();
  String get url => this['url'].trim().replaceFirst(RegExp(r'/+$'), '');
  String get dav => this['dav'].trim().replaceFirst(RegExp(r'/+$'), '');
  late final HttpClient _client =
      HttpClient(
          context: pin.isEmpty
              ? null
              : SecurityContext(withTrustedRoots: false),
        )
        ..findProxy = ((_) => 'DIRECT')
        ..connectionTimeout = const Duration(seconds: 8)
        ..badCertificateCallback = ((c, h, p) =>
            pin.isNotEmpty && sha256.convert(c.der).toString() == pin);
  void close() => _client.close(force: true);
  void validate() {
    for (final base in [if (!davOnly) url, if (davOnly || hasDav) dav]) {
      final u = Uri.tryParse(base);
      if (u == null ||
          !['https', 'http'].contains(u.scheme) ||
          u.host.isEmpty ||
          u.userInfo.isNotEmpty ||
          u.hasFragment ||
          u.hasQuery) {
        throw '请填写完整的服务 URL，不要包含用户名、密码或查询参数';
      }
      if (u.scheme == 'http' && this['plain'] != 'yes') {
        throw '建议使用 HTTPS，使用 HTTP 需要确认明文传输风险';
      }
    }
    if (pin.isNotEmpty &&
        (!RegExp(r'^[0-9a-f]{64}$').hasMatch(pin) ||
            !bridge ||
            !url.startsWith('https://'))) {
      throw '证书指纹仅适用于 HTTPS 接收服务，请填 SHA-256';
    }
    if (bridge && this['token'].isEmpty) throw '请填写接收令牌';
    if (!bridge &&
        !davOnly &&
        this['token'].isEmpty &&
        (this['email'].isEmpty || this['komgaPassword'].isEmpty)) {
      throw '请填写 Komga 邮箱和密码或 API Key';
    }
    if ((davOnly || hasDav) &&
        (this['user'].isEmpty || this['password'].isEmpty)) {
      throw '请填写 WebDAV 用户名和密码';
    }
  }

  Future<HttpClientResponse> request(
    String method,
    String path, {
    bool webdav = false,
    Map<String, String> headers = const {},
    List<int>? bytes,
    Stream<List<int>>? stream,
  }) async {
    validate();
    if (webdav && !hasDav || !webdav && davOnly) throw '此连接不支持该操作';
    final base = webdav ? dav : url;
    final req = await _client
        .openUrl(method, Uri.parse('$base$path'))
        .timeout(const Duration(seconds: 12));
    try {
      req.followRedirects = false;
      if (webdav) {
        final credentials = utf8.encode('${this['user']}:${this['password']}');
        req.headers.set('Authorization', 'Basic ${base64Encode(credentials)}');
      } else if (bridge) {
        req.headers.set('Authorization', 'Bearer ${this["token"]}');
      } else if (this['token'].isEmpty) {
        final auth = utf8.encode(
          [this['email'], this['komgaPassword']].join(':'),
        );
        req.headers.set('Authorization', 'Basic ${base64Encode(auth)}');
      } else {
        req.headers.set('X-API-Key', this['token']);
      }
      headers.forEach((k, v) => req.headers.set(k, v));
      if (stream != null) {
        req.headers.chunkedTransferEncoding = true;
        await req
            .addStream(stream.timeout(const Duration(minutes: 2)))
            .timeout(const Duration(minutes: 45));
      } else {
        req.contentLength = bytes?.length ?? 0;
        if (bytes != null) req.add(bytes);
      }
      return await req.close().timeout(const Duration(seconds: 90));
    } catch (_) {
      req.abort();
      rethrow;
    }
  }

  Future<dynamic> json(String method, String path, [Object? body]) async {
    try {
      final bytes = body is Uint8List
          ? body
          : body == null
          ? null
          : utf8.encode(jsonEncode(body));
      final response = await request(
        method,
        path,
        bytes: bytes,
        headers: body == null
            ? {}
            : {
                'Content-Type': body is Uint8List
                    ? 'application/octet-stream'
                    : 'application/json',
              },
      );
      final raw = await response
          .transform(utf8.decoder)
          .join()
          .timeout(const Duration(seconds: 20));
      final code = response.statusCode;
      // NAS 4/5: locating a directory that does not exist yet returns 400.
      if (code == 400 && path == '/library/locate') return {'id': null};
      if (code == 401 || code == 403) throw '认证失败或权限不足（$code）';
      if (code < 200 || code >= 300) throw '服务请求失败（$code），请检查地址、目录和权限';
      return raw.isEmpty ? {} : jsonDecode(raw);
    } on String {
      rethrow;
    } on TimeoutException {
      throw '服务器请求超时，请重试';
    } on HandshakeException {
      throw 'TLS 证书校验失败，请检查证书和指纹';
    } on FormatException {
      throw '服务响应格式不符，请检查 URL 和连接方式';
    } catch (_) {
      throw '无法连接 $name，请检查地址和网络';
    }
  }

  final Map<String, String> _libraryLabels = {};
  Future<Map<String, String>> libraries() async {
    if (davOnly) {
      validate();
      final scope = sha256.convert(
        utf8.encode(jsonEncode([dav, this['user']])),
      );
      data['serverId'] = 'webdav:$scope';
      onIdentityResolved?.call();
      return {'webdav': name};
    }
    if (bridge) {
      final reply = await json('POST', '/libraries');
      final id = reply['serverId'];
      if (id is String && id.isNotEmpty) data['serverId'] = 'bridge:$id';
      indexed = reply['jmIndex'] == true;
      chapterStatus = reply['chapterStatus'] == 1;
      transferStatus = reply['transferStatus'] == 1;
      originalFile = reply['originalFile'] == 1;
      storageIndex = reply['storageIndex'] == 1;
      serverDirect = reply['direct'] != false;
      final limit = reply['maxDownloadThreads'];
      maxDownloadThreads = limit is int && limit >= 1 && limit <= 16
          ? limit
          : null;
      imageTicket =
          reply['ticketHeaders'] is List &&
          (reply['ticketHeaders'] as List).contains('x-image-ticket');
      if (identity.isNotEmpty) onIdentityResolved?.call();
      return Map<String, String>.from(reply['roots']);
    }
    final list = await json('GET', '/api/v1/libraries') as List;
    final roots = {
      for (final entry in list)
        entry['id'].toString(): entry['name'].toString(),
    };
    _libraryLabels
      ..clear()
      ..addAll(roots);
    // Direct Komga does not advertise an instance ID.
    final keys = roots.keys.toList()..sort();
    data['serverId'] =
        'komga:${sha256.convert(utf8.encode(jsonEncode([keys, dav])))}';
    onIdentityResolved?.call();
    return roots;
  }

  Future<Map<String, String>> jmIndex(String root) async =>
      Map<String, String>.from(
        await json('POST', '/library/jm-index', {'root': root}),
      );

  Future<String?> locate(String root, String path) async {
    if (!indexed) return null;
    return (await json('POST', '/library/locate', {
          'root': root,
          'path': path,
        }))['id']
        as String?;
  }

  Future<void> checkDav() async {
    final res = await request(
      'PROPFIND',
      '/',
      webdav: true,
      headers: {'Depth': '0'},
    );
    await res.drain<void>().timeout(const Duration(seconds: 12));
    if (res.statusCode != 207) throw 'WebDAV 根目录不可用（${res.statusCode}）';
  }

  Future<void> scan(String root) async {
    await json('POST', '/api/v1/libraries/${Uri.encodeComponent(root)}/scan');
  }

  // ---------- Browsing / reading the Komga library ----------

  String _withQuery(String path, Map<String, String> query) =>
      query.isEmpty ? path : '$path?${Uri(queryParameters: query).query}';

  Future<({List<LibrarySeries> items, int total})> _fetchSeries(
    String root, {
    required int page,
    required int size,
    required String search,
  }) async {
    dynamic res;
    if (bridge) {
      res = await json('POST', '/library/series', {
        'root': root,
        'page': page,
        'size': size,
        if (search.isNotEmpty) 'search': search,
      });
    } else {
      res = await json(
        'GET',
        _withQuery('/api/v1/series', {
          'library_id': root,
          'page': '$page',
          'size': '$size',
          'sort': 'created,desc',
          if (search.isNotEmpty) 'search': search,
        }),
      );
    }
    final map = Map<String, dynamic>.from(res as Map);
    final items = (map['content'] as List? ?? [])
        .whereType<Map>()
        .map((e) => LibrarySeries.fromJson(Map<String, dynamic>.from(e)))
        .toList();
    final total = map['totalElements'] is num
        ? (map['totalElements'] as num).toInt()
        : items.length;
    return (items: items, total: total);
  }

  /// Servers may enforce a smaller page size. Do not publish a partial
  /// index if a server ignores the page parameter or stops making progress.
  Stream<LibrarySeries> allSeries(String root) async* {
    final seen = <String>{};
    for (var page = 0; ; page++) {
      final res = await _fetchSeries(root, page: page, size: 60, search: '');
      final before = seen.length;
      for (final item in res.items) {
        if (item.id.isEmpty) throw '漫画库返回的系列缺少 ID';
        if (seen.add(item.id)) yield item;
      }
      if (seen.length >= res.total) return;
      if (seen.length == before) throw '漫画库分页不完整，请稍后重试';
    }
  }

  /// Komga's text search only covers metadata, not folder names. When a search
  /// returns nothing, fall back to matching the displayed series names (for
  /// example "JM123456").
  Future<({List<LibrarySeries> items, int total})?> _searchNames(
    String root,
    String keyword,
    int page,
    int size,
  ) async {
    final needle = keyword.toLowerCase();
    final matched = <LibrarySeries>[];
    await for (final item in allSeries(root)) {
      if (item.name.toLowerCase().contains(needle)) matched.add(item);
    }
    if (matched.isEmpty) return null;
    final start = page * size;
    if (start >= matched.length) {
      return (items: <LibrarySeries>[], total: matched.length);
    }
    final end = (start + size).clamp(0, matched.length);
    return (items: matched.sublist(start, end), total: matched.length);
  }

  Future<({List<LibrarySeries> items, int total})> listSeries(
    String root, {
    int page = 0,
    int size = 30,
    String search = '',
  }) async {
    final keyword = search.trim();
    final result = await _fetchSeries(
      root,
      page: page,
      size: size,
      search: keyword,
    );
    if (keyword.isEmpty ||
        result.total > 0 ||
        (indexed &&
            RegExp(
              r'^JM[0-9]{1,12}-?$',
              caseSensitive: false,
            ).hasMatch(keyword))) {
      return result;
    }
    try {
      final fallback = await _searchNames(root, keyword, page, size);
      if (fallback != null) return fallback;
    } catch (_) {
      // Fall back to the server result when scanning names fails.
    }
    return result;
  }

  Future<({LibrarySeries series, List<LibraryBook> books})> seriesDetail(
    String id,
  ) async {
    final encoded = Uri.encodeComponent(id);
    Map<String, dynamic> series;
    List<dynamic> rawBooks;
    if (bridge) {
      final res = Map<String, dynamic>.from(
        await json('POST', '/library/series/$encoded') as Map,
      );
      series = Map<String, dynamic>.from(res['series'] as Map);
      rawBooks = res['books'] as List? ?? [];
    } else {
      series = Map<String, dynamic>.from(
        await json('GET', '/api/v1/series/$encoded') as Map,
      );
      final res = Map<String, dynamic>.from(
        await json(
              'GET',
              _withQuery('/api/v1/series/$encoded/books', {
                'unpaged': 'true',
                'sort': 'number,asc',
              }),
            )
            as Map,
      );
      rawBooks = res['content'] as List? ?? [];
    }
    series['offlineLabel'] = _libraryLabels[series['libraryId']];
    if (series['id'] != id) throw '漫画库返回的系列编号不匹配';
    if (series['deleted'] == true) rawBooks = [];
    final books =
        rawBooks
            .whereType<Map>()
            .where((row) => row['deleted'] != true)
            .map((e) => LibraryBook.fromJson(Map<String, dynamic>.from(e)))
            .toList()
          ..sort((a, b) {
            final n = a.number.compareTo(b.number);
            return n != 0 ? n : a.name.compareTo(b.name);
          });
    return (series: LibrarySeries.fromJson(series), books: books);
  }

  Future<Uint8List> _imageBytes(
    String path, {
    required bool post,
    List<int>? body,
  }) async {
    final response = await request(
      post ? 'POST' : 'GET',
      path,
      bytes: post ? (body ?? Uint8List(0)) : null,
    );
    final code = response.statusCode;
    const limit = 48 * 1024 * 1024;
    if (code < 200 || code >= 300 || response.contentLength > limit) {
      await response.listen(null).cancel();
      if (code == 401 || code == 403) throw '认证失败或权限不足（$code）';
      if (code < 200 || code >= 300) throw '图片加载失败（$code）';
      throw '图片超过 48 MiB 限制';
    }
    final data = await readLibraryBytes(response, limit);
    if (data.isEmpty) throw '图片为空';
    return data;
  }

  Future<Uint8List> seriesThumbnail(String id) {
    final encoded = Uri.encodeComponent(id);
    return bridge
        ? _imageBytes('/library/series/$encoded/thumbnail', post: true)
        : _imageBytes('/api/v1/series/$encoded/thumbnail', post: false);
  }

  Future<Uint8List> storageCover(String folder) => _imageBytes(
    '/library/storage/cover',
    post: true,
    body: utf8.encode(jsonEncode({'path': folder})),
  );

  Future<Uint8List> bookThumbnail(String id) {
    final encoded = Uri.encodeComponent(id);
    return bridge
        ? _imageBytes('/library/books/$encoded/thumbnail', post: true)
        : _imageBytes('/api/v1/books/$encoded/thumbnail', post: false);
  }

  Future<Uint8List> bookPage(String bookId, int page) {
    final encoded = Uri.encodeComponent(bookId);
    return bridge
        ? _imageBytes('/library/books/$encoded/pages/$page', post: true)
        : _imageBytes('/api/v1/books/$encoded/pages/$page', post: false);
  }

  Future<void> updateProgress(
    String bookId, {
    int? page,
    bool? completed,
  }) async {
    final body = <String, dynamic>{
      if (page != null) 'page': page,
      if (completed != null) 'completed': completed,
    };
    if (body.isEmpty) return;
    final encoded = Uri.encodeComponent(bookId);
    if (bridge) {
      await json('POST', '/library/progress/$encoded', body);
    } else {
      await json('PATCH', '/api/v1/books/$encoded/read-progress', body);
    }
  }

  Future<int> _dav(
    String method,
    String path, {
    Map<String, String> headers = const {},
    Stream<List<int>>? stream,
  }) async {
    final res = await request(
      method,
      path,
      webdav: true,
      headers: headers,
      stream: stream,
    );
    await res.drain<void>().timeout(const Duration(seconds: 30));
    return res.statusCode;
  }

  // A depth-one listing preserves artwork with a different extension or
  // letter case (for example Poster.JPEG) without probing guessed filenames.
  Future<bool> _hasArtwork(String dir) async {
    final artwork = RegExp(r'^(cover|poster)\.[^.]+$', caseSensitive: false);
    return (await _davNames(dir)).any(artwork.hasMatch);
  }

  String _davDirectory(String relative) {
    final parts = relative.split('/');
    if (parts.any((s) => s.isEmpty || s.startsWith('.') || s.contains('\\'))) {
      throw 'WebDAV 目录不合法';
    }
    final encoded = parts.map(Uri.encodeComponent).join('/');
    return '/$encoded';
  }

  Future<bool> davBookExists(String relative, String file) async {
    final dir = _davDirectory(relative);
    final name = Uri.encodeComponent(file);
    final target = '$dir/$name';
    final code = await _dav('HEAD', target);
    if (code == 200) return true;
    if (code == 404) return false;
    throw 'WebDAV 查询失败（$code），已停止申请图片';
  }

  Future<Set<String>> davBookNames(String relative) =>
      _davNames(_davDirectory(relative), allowMissing: true);

  Future<Set<String>> _davNames(String dir, {bool allowMissing = false}) async {
    final entries = await _davList(
      dir,
      allowMissing: allowMissing,
      records: true,
    );
    return entries.where((e) => !e.directory).map((e) => e.name).toSet();
  }

  Future<List<({String name, bool directory})>> davList(String relative) =>
      _davList(relative.isEmpty ? '' : _davDirectory(relative));

  Future<List<({String name, bool directory})>> _davList(
    String dir, {
    Map<String, int>? sizes,
    bool allowMissing = false,
    bool records = false,
  }) async {
    final res = await request(
      'PROPFIND',
      '$dir/',
      webdav: true,
      headers: {'Depth': '1', 'Content-Type': 'application/xml; charset=utf-8'},
      bytes: utf8.encode(
        '<propfind xmlns="DAV:"><prop><resourcetype/><getcontentlength/></prop></propfind>',
      ),
    );
    final bytes = await readLibraryBytes(res, 4 * 1024 * 1024);
    if (allowMissing && res.statusCode == 404) return [];
    if (res.statusCode != 207) throw '无法确认已有文件';
    final xml = XmlDocument.parse(utf8.decode(bytes));
    if (xml.rootElement.name.local != 'multistatus') throw '无法确认已有文件';
    final entries = <({String name, bool directory})>{};
    final base = Uri.parse('$dav$dir/');
    final parent = base.pathSegments.where((s) => s.isNotEmpty).toList();
    var listed = false;
    for (final entry in xml.rootElement.childElements) {
      if (entry.name.local != 'response') continue;
      final href = entry.childElements
          .where((e) => e.name.local == 'href')
          .firstOrNull;
      if (href == null) throw '无法确认已有文件';
      final uri = base.resolve(href.innerText.trim());
      final parts = uri.pathSegments.where((s) => s.isNotEmpty).toList();
      if (parts.length < parent.length ||
          !parent.asMap().entries.every((p) => parts[p.key] == p.value)) {
        continue;
      }
      listed = true;
      if (parts.length != parent.length + 1) continue;
      final name = parts.last;
      if ((name.startsWith('.') &&
              !(records && davChapterRecord.hasMatch(name))) ||
          name.contains('/') ||
          name.contains('\\')) {
        continue;
      }
      final directory =
          uri.path.endsWith('/') ||
          entry.descendants.whereType<XmlElement>().any(
            (e) => e.name.local == 'collection',
          );
      entries.add((name: name, directory: directory));
      if (!directory && sizes != null) {
        final length = entry.descendants
            .whereType<XmlElement>()
            .where((e) => e.name.local == 'getcontentlength')
            .firstOrNull;
        final size = int.tryParse(length?.innerText.trim() ?? '');
        if (size != null) sizes[name] = size;
      }
    }
    if (!listed) throw '无法确认已有文件';
    return entries.toList()..sort(
      (a, b) => a.directory == b.directory
          ? a.name.compareTo(b.name)
          : a.directory
          ? -1
          : 1,
    );
  }

  Future<void> downloadDavBook(String relative, File output) async {
    if (!relative.toLowerCase().endsWith('.cbz')) throw '只支持 CBZ 文件';
    final res = await request('GET', _davDirectory(relative), webdav: true);
    const limit = 1024 * 1024 * 1024;
    if (res.statusCode != 200 || res.contentLength > limit) {
      await res.listen(null).cancel();
      throw '无法读取 CBZ 或文件超过 1 GiB';
    }
    int size = 0;
    await res
        .timeout(const Duration(seconds: 45))
        .map((b) {
          size += b.length;
          if (size > limit) throw 'CBZ 超过 1 GiB';
          return b;
        })
        .pipe(output.openWrite());
  }

  Future<List<({String name, bool directory})>> storageList(String path) async {
    if (davOnly) return davList(path);
    if (!bridge || !originalFile) throw '接收服务需要升级才能浏览原文件';
    final rows =
        await json('POST', '/library/storage/list', {'path': path}) as List;
    return [
      for (final row in rows)
        (name: row['name'] as String, directory: row['directory'] == true),
    ];
  }

  Future<List<Map>> storageMetadata(String folder) async {
    if (davOnly) {
      final sizes = <String, int>{};
      final entries = await _davList(
        folder.isEmpty ? '' : _davDirectory(folder),
        sizes: sizes,
        records: true,
        allowMissing: folder.isNotEmpty,
      );
      final owners = <String, Set<String>>{};
      for (final e in entries) {
        final m = davChapterRecord.firstMatch(e.name);
        if (!e.directory && m != null) (owners[m[2]!] ??= {}).add(m[1]!);
      }
      Map row(String name) {
        final key = sha256
            .convert(utf8.encode(name.toLowerCase()))
            .toString()
            .substring(0, 16);
        final tags = owners[key];
        return {
          'name': name,
          'sizeBytes': sizes[name],
          if (tags != null && tags.length == 1) 'tag': tags.single,
        };
      }

      return [
        for (final e in entries)
          if (!e.directory && !e.name.startsWith('.')) row(e.name),
      ];
    }
    if (!bridge) throw '需要可浏览目录的连接';
    final rows =
        await json('POST', '/library/storage/list', {
              'path': folder,
              'index': true,
            })
            as List;
    return rows.whereType<Map>().toList();
  }

  Future<String?> storageHash(String path, int size) async {
    if (!bridge || !storageIndex) return null;
    final res =
        await json('POST', '/library/storage/hash', {'path': path}) as Map;
    return res['sizeBytes'] == size ? res['sha256'] as String? : null;
  }

  Future<({LibrarySeries series, List<LibraryBook> books})> storageDetail(
    String folder,
    Map<String, String> roots, {
    Map<String, String>? tags,
  }) async {
    final parts = folder.isEmpty ? <String>[] : folder.split('/');
    final label = bridge ? roots[parts.removeAt(0)] : name;
    if (label == null) throw '存储目录已变化，请重新选择';
    final rows = tags != null && (storageIndex || davOnly)
        ? await storageMetadata(folder)
        : null;
    final files = rows == null
        ? await storageList(folder)
        : [
            for (final row in rows)
              (
                name: row['name'] as String,
                directory: row['directory'] == true,
              ),
          ];
    if (rows != null) {
      for (final row in rows) {
        if (row['tag'] is String) {
          tags![row['name'] as String] = row['tag'] as String;
        }
      }
    }
    final books = <LibraryBook>[];
    for (final entry in files) {
      if (entry.directory || !entry.name.toLowerCase().endsWith('.cbz')) {
        continue;
      }
      final path = [if (folder.isNotEmpty) folder, entry.name].join('/');
      books.add(
        LibraryBook.fromJson({
          'name': entry.name.substring(0, entry.name.length - 4),
          'id': path,
          'storagePath': path,
          'cbz': true,
        }),
      );
    }
    String sortKey(String name) =>
        name.replaceAllMapped(RegExp(r'\d+'), (m) => m[0]!.padLeft(14, '0'));
    books.sort((a, b) => sortKey(a.name).compareTo(sortKey(b.name)));
    return (
      series: LibrarySeries.fromJson({
        'id': 'files:$folder',
        'name': parts.lastOrNull ?? label,
        'destination': {
          'label': label,
          'path': parts.isEmpty ? '根目录' : parts.join('/'),
        },
      }),
      books: books,
    );
  }

  Future<HttpClientResponse> originalResponse(
    LibraryBook book,
    Map<String, String> headers,
  ) {
    if (davOnly) {
      if (!book.id.toLowerCase().endsWith('.cbz')) throw '只支持 CBZ 文件';
      return request(
        'GET',
        _davDirectory(book.id),
        webdav: true,
        headers: headers,
      );
    }
    if (bridge) {
      final file = book.storagePath;
      if (file == null || !originalFile) throw '没有原文件地址，请从服务器目录下载';
      return request(
        'POST',
        '/library/storage/file',
        bytes: utf8.encode(jsonEncode({'path': file})),
        headers: {...headers, 'Content-Type': 'application/json'},
      );
    }
    return request(
      'GET',
      '/api/v1/books/${Uri.encodeComponent(book.id)}/file',
      headers: headers,
    );
  }

  // MKCOL, PUT to a temporary resource, then MOVE without overwriting.
  Future<void> putBook(
    String relative,
    String name,
    Stream<List<int>> book, {
    String contentType = 'application/zip',
  }) async {
    if (name.isEmpty ||
        (name.startsWith('.') &&
            !(contentType == 'application/json' &&
                davChapterRecord.hasMatch(name))) ||
        name.contains('/') ||
        name.contains(r'\')) {
      throw 'WebDAV 文件名不合法';
    }
    String dir = '';
    for (final part in relative.split('/')) {
      if (part.isEmpty || part.startsWith('.') || part.contains('\\')) {
        throw 'WebDAV 目录不合法';
      }
      dir += '/${Uri.encodeComponent(part)}';
      final code = await _dav('MKCOL', '$dir/');
      if (![201, 405].contains(code)) throw 'WebDAV 建目录失败（$code）';
    }
    if (contentType.startsWith('image/') && await _hasArtwork(dir)) return;
    final dest = '$dir/${Uri.encodeComponent(name)}';
    final exists = await _dav('HEAD', dest);
    if (exists == 200) return;
    if (exists != 404) throw 'WebDAV 查询失败（$exists）';
    final nonce = Random.secure().nextInt(0x100000000);
    final tmp =
        '$dir/venera-${DateTime.now().microsecondsSinceEpoch}-$nonce.part';
    var cleanup = true;
    try {
      final upload = await _dav(
        'PUT',
        tmp,
        headers: {'If-None-Match': '*', 'Content-Type': contentType},
        stream: book,
      );
      if (![200, 201, 204].contains(upload)) {
        // A failed precondition means this resource belongs to another writer.
        if (upload == 412) cleanup = false;
        throw 'WebDAV 流式上传失败（$upload）';
      }
      final result = await _dav(
        'MOVE',
        tmp,
        headers: {
          'Destination': Uri.parse('$dav$dest').toString(),
          'Overwrite': 'F',
        },
      );
      if (result == 412 && await _dav('HEAD', dest) == 200) {
        // A concurrent writer already published the same file.
        return;
      }
      if (![201, 204].contains(result)) throw 'WebDAV 完成文件失败（$result）';
      cleanup = false;
    } finally {
      if (cleanup) {
        try {
          await _dav('DELETE', tmp);
        } catch (_) {}
      }
    }
  }
}
