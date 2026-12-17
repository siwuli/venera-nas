import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:crypto/crypto.dart';

class LibraryConnection {
  final Map<String, String> data;
  LibraryConnection(this.data);
  String operator [](String k) => data[k] ?? '';
  bool get bridge => this['mode'] != 'komga';
  String get name => this['name'].isEmpty
      ? (bridge ? 'Venera Bridge' : 'Komga')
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
    for (final base in [url, if (!bridge) dav]) {
      final u = Uri.tryParse(base);
      if (u == null ||
          !['https', 'http'].contains(u.scheme) ||
          u.host.isEmpty ||
          u.userInfo.isNotEmpty ||
          u.hasFragment ||
          u.hasQuery)
        throw '请填写完整的服务 URL，不要包含用户名、密码或查询参数';
      if (u.scheme == 'http' && this['plain'] != 'yes')
        throw '建议使用 HTTPS，使用 HTTP 需要确认明文传输风险';
    }
    if (pin.isNotEmpty &&
        (!RegExp(r'^[0-9a-f]{64}$').hasMatch(pin) ||
            !bridge ||
            !url.startsWith('https://')))
      throw '证书指纹仅适用于 HTTPS 接收服务，请填 SHA-256';
    if (this['token'].isEmpty) throw bridge ? '请填写接收令牌' : '请填写 Komga API Key';
    if (!bridge && (this['user'].isEmpty || this['password'].isEmpty))
      throw '请填写 WebDAV 用户名和密码';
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
    final base = webdav ? dav : url;
    final req = await _client
        .openUrl(method, Uri.parse('$base$path'))
        .timeout(const Duration(seconds: 12));
    try {
      req.followRedirects = false;
      if (webdav) {
        req.headers.set(
          'Authorization',
          'Basic ' +
              base64Encode(utf8.encode('${this["user"]}:${this["password"]}')),
        );
      } else if (bridge) {
        req.headers.set('Authorization', 'Bearer ${this["token"]}');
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
      if (code == 401 || code == 403) throw '认证失败或权限不足（$code）';
      if (code < 200 || code >= 300) throw '服务请求失败（$code），请检查地址、目录和权限';
      return raw.isEmpty ? {} : jsonDecode(raw);
    } on String {
      rethrow;
    } on HandshakeException {
      throw 'TLS 证书校验失败，请检查证书和指纹';
    } on FormatException {
      throw '服务响应格式不符，请检查 URL 和连接方式';
    } catch (_) {
      throw '无法连接 $name，请检查地址和网络';
    }
  }

  Future<Map<String, String>> libraries() async {
    if (bridge)
      return Map<String, String>.from(
        (await json('POST', '/libraries'))['roots'],
      );
    final list = await json('GET', '/api/v1/libraries') as List;
    return {
      for (final entry in list)
        entry['id'].toString(): entry['name'].toString(),
    };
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

  // MKCOL, PUT to a temporary resource, then MOVE without overwriting.
  Future<void> putBook(
    String relative,
    String name,
    Stream<List<int>> book,
  ) async {
    String dir = '';
    for (final part in relative.split('/')) {
      if (part.isEmpty || part.startsWith('.') || part.contains('\\'))
        throw 'WebDAV 目录不合法';
      dir += '/${Uri.encodeComponent(part)}';
      final code = await _dav('MKCOL', '$dir/');
      if (![201, 405].contains(code)) throw 'WebDAV 建目录失败（$code）';
    }
    final dest = '$dir/${Uri.encodeComponent(name)}';
    final exists = await _dav('HEAD', dest);
    if (exists == 200) return;
    if (exists != 404) throw 'WebDAV 查询失败（$exists）';
    final tmp = '$dir/venera-${DateTime.now().microsecondsSinceEpoch}.part';
    try {
      final upload = await _dav(
        'PUT',
        tmp,
        headers: {'If-None-Match': '*', 'Content-Type': 'application/zip'},
        stream: book,
      );
      if (![201, 204].contains(upload)) throw 'WebDAV 流式上传失败（$upload）';
      final result = await _dav(
        'MOVE',
        tmp,
        headers: {
          'Destination': Uri.parse('$dav$dest').toString(),
          'Overwrite': 'F',
        },
      );
      if (![201, 204].contains(result)) throw 'WebDAV 完成文件失败（$result）';
    } catch (_) {
      try {
        await _dav('DELETE', tmp);
      } catch (_) {}
      rethrow;
    }
  }
}
