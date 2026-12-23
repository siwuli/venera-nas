import 'dart:async';
import 'package:venera/foundation/source_update.dart';
import 'package:venera/foundation/source_sync.dart';
import 'package:venera/network/source_failure.dart';

void check(bool passed) {
  if (!passed) throw StateError('Source update regression');
}

Future<void> main() async {
  const base = 'https://example.org/list/index.json?key=private';
  const valid = {'key': 'demo', 'fileName': 'demo.js', 'version': '1.8.2'};
  final update = SourceUpdate.fromList(base, [null, valid]).values.single;
  check(update.script.toString() == 'https://example.org/list/demo.js');
  check(update.version == '1.8.2');
  final description = update.describe(
    'Demo',
    'https://old.example/script.js?secret=123',
  );
  check(
    !description.contains('secret') &&
        !description.contains('private') &&
        description.contains('old.example') &&
        description.contains('example.org'),
  );
  check(SourceUpdate.fromList(base, [valid, valid, valid]).isEmpty);
  for (final bad in [
    '../bad.js',
    '//bad.example/evil.js',
    'x%2fy.js',
    'bad.json',
  ]) {
    check(
      SourceUpdate.fromList(base, [
        {...valid, 'fileName': bad},
      ]).isEmpty,
    );
  }
  for (final bad in [
    'file:///x.js',
    'https://a:b@example.org/x.js',
    'http://bad.example/a.js',
  ]) {
    check(
      SourceUpdate.fromList(base, [
        {...valid, 'url': bad},
      ]).isEmpty,
    );
  }
  final explicit = SourceUpdate.fromList(base, [
    {...valid, 'url': 'https://other.example/file.js'},
  ]);
  check(explicit['demo']!.script.host == 'other.example');
  final schedule = SourceSyncSchedule();
  Duration sec(int n) => Duration(seconds: n);
  check(schedule.changed(sec(0)) == sec(10));
  check(schedule.changed(sec(9)) == sec(10));
  check(schedule.changed(sec(55)) == sec(5));
  check(schedule.changed(sec(60)) == Duration.zero);
  schedule.backupStarted(sec(60));
  check(schedule.changed(sec(61)) == sec(299));
  check(schedule.changed(sec(351)) == sec(9));
  check(schedule.changed(sec(360)) == Duration.zero);
  schedule.backupStarted(sec(360));
  check(schedule.changed(sec(720)) == sec(10));

  const secret = 'https://example.org/a?token=secret';
  for (final entry in {
    '210：请求受限，请在 119 秒后重试': '119 秒',
    'HTTP 429': '限流',
    'HTTP 403': '拒绝',
    '账号不可用或额度不足': '额度不足',
    'Login expired': '登录',
    '章节内容：页码缺失、重复或越界': '页码',
    '章节内容：图片列表为空': '空的图片列表',
    '章节内容：请求超时': '超时',
    'invalid source': '应用日志',
  }.entries) {
    final result = sourceFailure('${entry.key} $secret');
    check(result.contains(entry.value) && !result.contains('secret'));
  }
  final pending = Completer<int>();
  int ticks = 0;
  try {
    await waitForChapter(
      pending.future,
      onProgress: (_) => ticks++,
      timeout: const Duration(milliseconds: 70),
      interval: const Duration(milliseconds: 5),
    );
    throw StateError('No timeout');
  } on TimeoutException {
    check(ticks > 0);
  }
  final stopped = ticks;
  pending.complete(42);
  check(await waitForChapter(pending.future, onProgress: (_) => ticks++) == 42);
  await Future<void>.delayed(const Duration(milliseconds: 30));
  check(ticks == stopped);
  print(
    'Source routing, backup scheduling, error reporting and timeout reuse passed',
  );
}
