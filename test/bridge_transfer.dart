import 'dart:async';
import 'package:venera/network/bridge_transfer.dart';
import 'package:venera/network/library_connection.dart';

void check(bool ok, String label) {
  if (!ok) throw StateError(label);
  print('PASS $label');
}

Future<void> main() async {
  int gets = 0, puts = 0;
  final bytes = await relayPage(
    page: 9,
    fetch: () async => ++gets,
    upload: (data) async {
      if (++puts < 3) throw TimeoutException('private');
    },
    check: () {},
    backoff: Duration.zero,
  );
  check(gets == 1 && puts == 3 && bytes == 1, 'upload retry reuses one fetch');
  for (final source in [true, false]) {
    try {
      await relayPage<int>(
        page: 9,
        fetch: () async {
          if (source) throw TimeoutException('private');
          return 7;
        },
        upload: (_) async => throw '服务请求失败（504），private',
        check: () {},
        backoff: Duration.zero,
      );
      throw StateError('expected failure');
    } on String catch (e) {
      check(
        !e.contains('private') &&
            e.contains('第 9 页') &&
            (source
                ? e.contains('图源取图失败') && e.contains('超时')
                : e.contains('上传服务器失败') && e.contains('504')),
        'stage and sanitized cause',
      );
    }
  }
  bool paused = false;
  try {
    await relayPage(
      page: 1,
      fetch: () async {
        paused = true;
        return 1;
      },
      upload: (_) async {
        puts++;
      },
      check: () {
        if (paused) throw 'paused';
      },
    );
    throw StateError('expected cancellation');
  } on String catch (e) {
    check(e == 'paused' && puts == 3, 'pause before upload');
  }
  final c = LibraryConnection({'url': 'https://bridge.invalid'});
  for (final key in ['Komiic', 'komiic', 'KOMIIC', 'komiic_dual']) {
    check(preferredRelayReason(c, key) != null, '$key skips server probe');
  }
  check(
    preferredRelayReason(c, 'other') == null,
    'ordinary source can go direct',
  );
  check(
    relayDecision(c.policy, approved: false) == RelayDecision.confirm &&
        relayDecision(c.policy, approved: true) == RelayDecision.allow,
    'ask before tickets and honour consent',
  );
  c.data['policy'] = 'server';
  check(
    preferredRelayReason(c, 'Komiic') != null &&
        relayDecision(c.policy, approved: true) == RelayDecision.stop &&
        preferredRelayReason(c, 'other', previousRejection: true) == null,
    'server-only never uses old relay consent',
  );
  c.data['policy'] = 'relay';
  check(
    preferredRelayReason(c, 'other') != null &&
        relayDecision(c.policy, approved: false) == RelayDecision.allow,
    'relay only bypasses probes for all sources',
  );
  c.data['policy'] = 'auto';
  check(
    preferredRelayReason(c, 'Komiic') != null &&
        relayDecision(c.policy, approved: false) == RelayDecision.allow,
    'automatic Komiic relay',
  );
  check(
    preferredRelayReason(c, 'other', previousRejection: true) != null &&
        rememberRelayAfterSuccess({'phase': 'failed', 'error': 'http_403'}) &&
        rememberRelayAfterSuccess({'phase': 'failed', 'error': 'http_401'}) &&
        !rememberRelayAfterSuccess({'phase': 'failed', 'error': 'timeout'}) &&
        !rememberRelayAfterSuccess({'phase': 'failed', 'error': 'http_429'}) &&
        !rememberRelayAfterSuccess({'phase': 'failed', 'error': 'storage'}),
    'only remember a rejected direct attempt',
  );
  c.data['mode'] = 'webdav';
  check(preferredRelayReason(c, 'Komiic') == null, 'WebDAV unchanged');
  c.data.remove('mode');
  c.data.remove('policy');
  check(c.threadOptions(5).isEmpty, 'legacy servers receive no new fields');
  c.maxDownloadThreads = 8;
  check(
    c.threadOptions(13)['threads'] == 8 && c.threadOptions(3)['threads'] == 3,
    'respect server cap and app slider',
  );
  check(
    downloadThreadCount(3.0) == 3 &&
        downloadThreadCount(19) == 16 &&
        downloadThreadCount(null) == 5,
    'slider bounds',
  );
  check(
    pageConcurrency({
          'phase': 'downloading',
          'threads': 4,
          'inFlight': [2, 3],
        }) ==
        '并发 2/4',
    'concurrency label',
  );
  final sent = <int>{};
  int peak = 0, active = 0, limit = 2;
  await relayPages(15, () => limit, (i) async {
    if (!sent.add(i)) throw StateError('duplicate page');
    active++;
    if (active > peak) peak = active;
    await Future<void>.delayed(const Duration(milliseconds: 3));
    if (i == 0) limit = 4;
    active--;
  });
  check(active == 0 && peak == 4 && sent.length == 15, 'bounded dynamic relay');
  sent.clear();
  var stopped = false;
  try {
    await relayPages(12, () => 2, (i) async {
      sent.add(i);
      if (i == 0) throw 'error';
      await Future<void>.delayed(const Duration(milliseconds: 4));
    });
  } on String {
    stopped = true;
  }
  check(stopped && sent.length == 2, 'relay drains pending pages on failure');
  const img = 'https://images.invalid/page?sig=demo';
  final cfg = {
    'url': img,
    'onLoadFailed': () {},
    'headers': {'X-Image-Ticket': 'ticket', 'Referer': 'https://example.org'},
  };
  check(c.policy == 'ask', 'default prevents silent relay');
  check(
    directImage(c, 'opaque', cfg, 'test').item == null,
    'old bridge cannot receive tickets',
  );
  c.imageTicket = true;
  final item = directImage(c, 'opaque', cfg, 'test').item!;
  check(
    item['url'] == img &&
        item['headers']['x-image-ticket'] == 'ticket' &&
        !item.containsKey('onLoadFailed'),
    'ticket GET with local failure callback',
  );
  for (final key in [
    'Cookie',
    'Authorization',
    'X-Api-Key',
    'Proxy-Authorization',
  ]) {
    check(
      directImage(c, img, {
            'headers': {key: 'private'},
          }, 'test').item ==
          null,
      key,
    );
  }
  for (final key in ['modifyImage', 'onResponse', 'data']) {
    check(directImage(c, img, {key: true}, 'test').item == null, key);
  }
  check(
    directImage(c, img, {
          ...cfg,
          'url': 'http://images.invalid/img',
        }, 'test').item ==
        null,
    'requires HTTPS image',
  );
  c.data['url'] = 'http://bridge.invalid';
  check(directImage(c, img, cfg, 'test').item == null, 'requires HTTPS bridge');
  c.serverDirect = false;
  check(directImage(c, img, {}, 'test').item == null, 'disabled bridge');
  final msg = bridgeError({'page': 5, 'error': 'http_403'});
  check(msg.contains('第 5 页') && msg.contains('HTTP 403'), 'page and failure');
}
