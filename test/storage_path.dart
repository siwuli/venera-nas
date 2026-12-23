import 'dart:io';

import 'package:venera/foundation/storage_path.dart';

void expect(bool value, String message) {
  if (!value) throw StateError(message);
}

Future<void> main() async {
  const primary = '/storage/emulated/0/Android/data/cn.siwuli.venera/files';
  const card = '/storage/ABCD-1234/Android/data/cn.siwuli.venera/files';
  final cards = secondaryStorage([
    primary,
    card,
    card,
    'relative/card',
  ], primary);
  expect(
    cards.length == 1 && cards.single == '$card/local',
    'secondary app directories were not mapped: $cards',
  );
  expect(
    secondaryStorage([primary], primary).isEmpty,
    'primary storage was offered as removable storage',
  );

  expect(
    documentMount('android://ABCD-1234:Cairn/Comics', '/storage/emulated/0') ==
        '/storage/ABCD-1234/Cairn/Comics',
    'removable document tree was not mapped to its volume',
  );
  expect(
    documentMount('android://primary:Books/Venera', '/storage/emulated/0') ==
        '/storage/emulated/0/Books/Venera',
    'primary document tree was not mapped',
  );
  for (final invalid in [
    'android://ABCD-1234:../secret',
    'android://ABCD-1234:a//b',
    'android://bad volume:a',
    'https://example.com/a',
  ]) {
    expect(
      documentMount(invalid, '/storage/emulated/0') == null,
      'invalid document path was accepted: $invalid',
    );
  }
  final sep = Platform.pathSeparator;
  final rootPath = '${sep}a${sep}comics';
  final taskPath = ['', 'a', 'comics', 'Book', 'Chapter 1.cbz'].join(sep);
  final relative = relativeStoragePath(rootPath, taskPath);
  expect(
    relative == ['Book', 'Chapter 1.cbz'].join(sep),
    'registered task folder was not made relative: $relative from $taskPath',
  );
  expect(
    relativeStoragePath(
          rootPath,
          ['', 'a', 'comics-other', 'Book'].join(sep),
        ) ==
        null,
    'sibling path escaped the old storage root',
  );
  expect(!safeRelativeStoragePath('../outside'), 'unsafe relative path passed');

  final root = await Directory.systemTemp.createTemp('venera-storage-test-');
  try {
    final source = Directory('${root.path}/source');
    final destination = Directory('${root.path}/destination');
    await source.create();
    await destination.create();
    await checkStorage(source);
    expect(
      await source.list().isEmpty,
      'write and read-back probe left temporary files behind',
    );

    final folder = Directory('${source.path}/漫画/第一卷');
    await folder.create(recursive: true);
    await File(
      '${folder.path}/01.cbz',
    ).writeAsBytes(List<int>.generate(300000, (i) => i % 251), flush: true);
    await File('${source.path}/unregistered.txt').writeAsString('keep');
    await copyLocalFolders(source, destination, {'漫画/第一卷'});
    final copied = File('${destination.path}/漫画/第一卷/01.cbz');
    expect(
      await copied.exists() &&
          await copied.length() == await File('${folder.path}/01.cbz').length(),
      'registered comic folder was not copied to new storage',
    );
    expect(
      await File('${destination.path}/unregistered.txt').exists() == false,
      'unregistered files were copied',
    );
    expect(
      await File('${source.path}/unregistered.txt').exists(),
      'source directory was changed',
    );

    // Retrying after an interrupted earlier copy accepts only identical files.
    await copyLocalFolders(source, destination, {'漫画/第一卷'});
    await copied.writeAsString('conflict', flush: true);
    var rejected = false;
    try {
      await copyLocalFolders(source, destination, {'漫画/第一卷'});
    } on String {
      rejected = true;
    }
    expect(rejected, 'conflicting destination file was overwritten');
    expect(
      storageFailure(
        FileSystemException(
          'write failed',
          '${destination.path}/x',
          const OSError('No space left on device', 28),
        ),
      ).contains('可用空间不足'),
      'full storage did not produce an actionable message',
    );
  } finally {
    await root.delete(recursive: true);
  }
  print('PASS TF storage mapping, write/read-back and safe migration');
}
