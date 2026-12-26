import 'dart:async';
import 'source_failure.dart';
import 'library_connection.dart';

/// Decide before the source issues any potentially billable chapter tickets.
/// The Bridge can receive a chapter manifest without image URLs for relay.
String? preferredRelayReason(
  LibraryConnection server,
  String source, {
  bool previousRejection = false,
}) {
  if (!server.bridge) return null;
  if (server.policy == 'relay') return '已选择手机中转';
  if (!server.serverDirect) return '接收服务已关闭直下';
  if (const {'komiic', 'komiic_dual'}.contains(source.toLowerCase())) {
    return 'Komiic 图片票据使用手机中转';
  }
  if (previousRejection && server.policy != 'server') {
    return '本任务此前直下被拒，已改用手机中转';
  }
  return null;
}

bool rememberRelayAfterSuccess(Map state) =>
    state['phase'] == 'failed' &&
    const {'http_401', 'http_403'}.contains(state['error']);

enum RelayDecision { allow, confirm, stop }

RelayDecision relayDecision(String policy, {required bool approved}) =>
    switch (policy) {
      'server' => RelayDecision.stop,
      'auto' || 'relay' => RelayDecision.allow,
      _ => approved ? RelayDecision.allow : RelayDecision.confirm,
    };

/// Only ship the first GET. A source's failure callback remains on the device.
/// The result never includes cookies, account authorization or scripts.
({Map<String, dynamic>? item, String? reason}) directImage(
  LibraryConnection server,
  String page,
  Map cfg,
  String agent,
) {
  if (!server.serverDirect) return (item: null, reason: '接收服务已关闭直下');
  if (cfg['modifyImage'] != null || cfg['onResponse'] != null) {
    return (item: null, reason: '图片需要在手机上处理');
  }
  if (cfg['data'] != null || (cfg['method'] ?? 'GET') != 'GET') {
    return (item: null, reason: '图源请求方式不支持直下');
  }
  final uri = Uri.tryParse((cfg['url'] ?? page).toString());
  if (uri == null ||
      !['https', 'http'].contains(uri.scheme) ||
      uri.host.isEmpty ||
      uri.userInfo.isNotEmpty ||
      uri.port != (uri.scheme == 'https' ? 443 : 80)) {
    return (item: null, reason: '图片地址不支持直下');
  }
  final headers = <String, String>{'user-agent': agent};
  for (final e in (cfg['headers'] as Map? ?? {}).entries) {
    final name = e.key.toString().toLowerCase();
    final value = e.value.toString();
    if (name == 'x-image-ticket') {
      if (!server.imageTicket) {
        return (item: null, reason: '接收服务不支持图片票据，请升级 Bridge');
      }
      if (uri.scheme != 'https' || Uri.parse(server.url).scheme != 'https') {
        return (item: null, reason: '传输图片票据需要 HTTPS');
      }
      if (value.isEmpty || value.codeUnits.any((v) => v < 32 || v > 126)) {
        return (item: null, reason: '图片票据格式不受支持');
      }
    } else if (!const {
      'user-agent',
      'referer',
      'origin',
      'accept',
      'accept-language',
    }.contains(name)) {
      return (item: null, reason: '图源需要登录凭据或不支持的请求头');
    }
    if (value.length >= 4096 || value.contains('\r') || value.contains('\n')) {
      return (item: null, reason: '图片请求头格式不受支持');
    }
    headers[name] = value;
  }
  return (
    item: <String, dynamic>{
      'url': uri.removeFragment().toString(),
      'headers': headers,
    },
    reason: null,
  );
}

String bridgeError(Map row) {
  final page = row['page'];
  final location = page is int && page > 0 ? '第 $page 页 · ' : '';
  final error = row['error'];
  final message = switch (error) {
    'http_401' || 'http_403' => '图源拒绝访问，检查票据或网络限制',
    'http_429' => '图源限流，请稍后重试',
    'http_404' => '图源找不到图片',
    'timeout' => '连接图源超时',
    'dns' => '服务器无法解析图源域名',
    'tls' => '图源 TLS 连接失败',
    'size' => '图片超过 48 MiB',
    'image' => '图源未返回有效图片',
    'permission' => '服务器没有文件读写权限',
    'storage' => '服务器可用空间不足，请检查磁盘',
    'archive' => '服务器打包失败，请检查目录和空间',
    'invalid' => '图片地址或格式不支持直下',
    _ => '服务器获取图片失败',
  };
  final code = error is String && RegExp(r'^http_\d{3}$').hasMatch(error)
      ? 'HTTP ${error.substring(5)} · '
      : '';
  return location + code + message;
}

String bridgePhase(Map row) => switch (row['phase']) {
  'queued' => '服务器排队中',
  'downloading' => '服务器直下',
  'packing' => '正在打包',
  'done' => '已入库',
  'paused' => '已暂停',
  'failed' => '下载失败',
  'relay' => '手机中转待完成',
  _ => '服务器下载',
};

int downloadThreadCount(Object? raw) =>
    raw is num && raw.isFinite ? raw.toInt().clamp(1, 16) : 5;

String pageConcurrency(Map row) {
  final active = row['inFlight'];
  if (active is! List ||
      row['threads'] is! int ||
      row['phase'] != 'downloading') {
    return '';
  }
  return '并发 ${active.length}/${row["threads"]}';
}

/// Grow or shrink the relay window after each completion. Drain started
/// uploads before reporting a failure, without scheduling any new ones.
Future<void> relayPages(
  int count,
  int Function() limit,
  Future<void> Function(int) send,
) async {
  final pending = <Future<void>>{};
  int next = 0;
  Object? failure;
  while (next < count || pending.isNotEmpty) {
    while (failure == null &&
        next < count &&
        pending.length < limit().clamp(1, 16)) {
      final index = next++;
      late Future<void> task;
      task = Future.sync(() => send(index))
          .catchError((Object error) {
            failure ??= error;
          })
          .whenComplete(() => pending.remove(task));
      pending.add(task);
    }
    if (pending.isEmpty) break;
    await Future.any(pending);
  }
  if (failure != null) throw failure!;
}

String _uploadFailure(Object e) {
  final text = e.toString();
  if (e is TimeoutException || text.contains('超时')) return '请求超时，请重试';
  if (text.contains('临时任务已过期')) return '临时任务已过期，请重试';
  if (text.contains('TLS 证书')) return '请检查服务器证书';
  final code = RegExp(r'^(?:服务请求失败|认证失败或权限不足)（(\d{3})）').firstMatch(text)?[1];
  return switch (code) {
    '401' || '403' => '认证失败或权限不足（$code）',
    '413' => '图片过大（413），请检查上传限制',
    '429' => '服务器限流（429），请稍后重试',
    '502' || '504' => '网关异常（$code），请重试',
    null => text.contains('无法连接') ? '无法连接，请检查网络和服务器地址' : '未确认保存，请重试',
    _ => '服务请求失败（$code），请重试',
  };
}

/// Reuse the current page only until the server acknowledges it. Each worker
/// holds at most one image and never obtains a new chapter ticket on retry.
Future<T> relayPage<T extends Object>({
  required int page,
  required Future<T> Function() fetch,
  required Future<void> Function(T) upload,
  required void Function() check,
  Duration backoff = const Duration(seconds: 1),
}) async {
  T? data;
  for (var attempt = 0; ; attempt++) {
    check();
    try {
      data ??= await fetch();
      check();
      await upload(data);
      check();
      return data;
    } catch (e) {
      check();
      if (attempt >= 2) {
        if (data == null) throw '第 $page 页 · 图源取图失败 · ${sourceFailure(e)}';
        throw '第 $page 页 · 上传服务器失败 · ${_uploadFailure(e)}';
      }
      await Future.delayed(backoff * (attempt + 1));
    }
  }
}
