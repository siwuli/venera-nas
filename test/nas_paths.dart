import 'dart:convert';

import 'package:venera/network/nas_paths.dart';

void main() {
  final title = seriesFolder('jm', '123456789012', '📖' * 60);
  if (title != 'JM123456789012-${'📖' * 46}' ||
      utf8.encode(title).length > 200) {
    throw StateError('invalid UTF-8 folder truncation');
  }
  print('PASS long four-byte titles fit the directory byte limit');
  if (seriesFolder('jm', '5', '漫' * 100) != 'JM5-${'漫' * 60}' ||
      libraryFolder('...  a:/ b  ') != 'a b' ||
      libraryFolder('/...') != '未命名' ||
      seriesFolder('jm', '9', '') != 'JM9-未命名') {
    throw StateError('changed ordinary directory layout');
  }
  print('PASS ordinary names preserve the established layout');
}
