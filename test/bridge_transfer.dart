import 'package:venera/network/bridge_transfer.dart';
import 'package:venera/network/library_connection.dart';

void check(bool ok, String label) {
  if (!ok) throw StateError(label);
  print('PASS $label');
}

void main() {
  final c = LibraryConnection({'url': 'https://bridge.invalid'});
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
