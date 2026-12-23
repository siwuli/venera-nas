import 'dart:async';

/// Only expose recognised failures. Source exceptions may contain credentials,
/// signed URLs, response bodies or stack traces.
String sourceFailure(Object? error) {
  final text = error?.toString() ?? '';
  if (text.contains('额度不足') || text.contains('额度已用尽')) {
    return '图源提示额度不足，请检查剩余额度和账号状态';
  }
  final cooldown = RegExp(r'(210|429)：请求受限，请在 (\d{1,8}) 秒后重试').firstMatch(text);
  if (cooldown != null) {
    return '图源限流（${cooldown[1]}），请在 ${cooldown[2]} 秒后重试';
  }
  if (RegExp(r'Login expired|登录失效|登录过期', caseSensitive: false).hasMatch(text)) {
    return '图源登录已失效，请重新登录';
  }
  if (text.contains('下架') || text.contains('已下價')) return '章节已下架或不存在';
  if (text.contains('阅读权限')) return '请检查图源登录和阅读权限';
  if (text.contains('图片列表为空')) return '图源返回了空的图片列表';
  if (text.contains('页码') || text.contains('图片地址无效')) {
    return '图片地址或页码异常，已停止以免保存错页';
  }
  if (text.contains('未返回有效 JSON') || text.contains('返回数据不完整')) {
    return '图源响应格式异常或内容不完整';
  }
  if (RegExp(r'timeout|timed out|超时', caseSensitive: false).hasMatch(text)) {
    return '请求图源超时，请稍后重试';
  }
  if (RegExp(
    r'连接失败|SocketException|connection error',
    caseSensitive: false,
  ).hasMatch(text)) {
    return '无法连接图源，请检查网络或图源地址';
  }
  final code = RegExp(
    r'(?:HTTP\s*|接口错误\s*|status code[: ]+)(\d{3})\b',
    caseSensitive: false,
  ).firstMatch(text)?[1];
  return switch (code) {
    '210' || '429' => '图源限流（$code），请稍后重试',
    '401' => '图源登录已失效（401），请重新登录',
    '403' => '图源拒绝访问（403），请检查阅读权限',
    '404' => '图源找不到章节（404）',
    null => '图源解析失败，请在应用日志中查看详情',
    _ => '图源请求失败（$code）',
  };
}

/// Stop waiting without starting a second, potentially billable page request.
/// The task retains the original future across a pause or timeout.
Future<T> waitForChapter<T>(
  Future<T> request, {
  required void Function(int seconds) onProgress,
  Duration timeout = const Duration(seconds: 30),
  Duration interval = const Duration(seconds: 1),
}) async {
  final clock = Stopwatch()..start();
  final timer = Timer.periodic(
    interval,
    (_) => onProgress(clock.elapsed.inSeconds),
  );
  try {
    return await request.timeout(timeout);
  } finally {
    timer.cancel();
  }
}
