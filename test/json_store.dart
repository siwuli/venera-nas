import 'dart:convert';
import 'dart:io';

import 'package:venera/foundation/json_store.dart';

Future<void> main() async {
  final dir = await Directory.systemTemp.createTemp('snapshot-test-');
  try {
    final data = {
      'settings': {
        'deviceId': 'device',
        'disableSyncFields': 'theme, deviceId',
        'dataVersion': 9,
        'webdav': ['private'],
        'theme': 'light',
      },
      'searchHistory': ['local'],
    };
    final manual = exportSettings(data);
    final sync = jsonDecode(exportSettings(data, syncVersion: 10));
    if (sync['settings']['dataVersion'] != 10 ||
        [
          'theme',
          'deviceId',
          'webdav',
        ].any((key) => sync['settings'].containsKey(key)) ||
        sync['searchHistory'].first != 'local' ||
        manual != exportSettings(data) ||
        !manual.contains('private')) {
      throw StateError('backup changed local settings or exposed credentials');
    }
    print(
      'PASS sync export filters credentials without changing local settings',
    );
    final file = File('${dir.path}/appdata.json');
    final other = File('${dir.path}/implicitData.json');
    await writeSnapshot(other, '{"library":42}');
    if (await readSnapshot(file) != null ||
        (await readSnapshot(other))?['library'] != 42) {
      throw StateError('missing main settings affected independent cache');
    }
    print('PASS independent cache survives missing settings');
    await writeSnapshot(file, '{"settings":{}}');
    await readSnapshot(file, validate: validateSettings);
    await writeSnapshot(
      file,
      '{"settings":{"deviceId":"甲"},"searchHistory":["乙"]}',
    );
    final saved = await readSnapshot(file, validate: validateSettings);
    if (saved?['settings']['deviceId'] != '甲' || dir.listSync().length != 2) {
      throw StateError('failed replacement or leaked temporary files');
    }
    print('PASS replacement, legacy defaults and unicode settings');
    for (final broken in [
      '{',
      '[]',
      '{"settings":{},"searchHistory":[0]}',
      '{"settings":{"deviceId":false}}',
      '{"settings":{"dataVersion":"4"}}',
      '{"settings":{"disableSyncFields":[]}}',
    ]) {
      await writeSnapshot(file, broken);
      try {
        await readSnapshot(file, validate: validateSettings);
        throw StateError('accepted corrupt settings');
      } on FormatException {
        if (file.existsSync() ||
            !dir.listSync().whereType<File>().any(
              (f) =>
                  f.path.contains('.corrupt-') &&
                  f.readAsStringSync() == broken,
            )) {
          throw StateError('lost original');
        }
      }
    }
    print('PASS malformed snapshots and invalid fields are preserved');
    await file.writeAsBytes([0xff]);
    try {
      await readSnapshot(file);
      throw StateError('invalid encoding accepted');
    } on FormatException {
      if (file.existsSync()) throw StateError('invalid encoding not isolated');
    }
    print('PASS invalid UTF-8 is quarantined');
    final occupied = Directory(file.path)..createSync();
    try {
      await writeSnapshot(file, '{}');
      throw StateError('write unexpectedly succeeded');
    } on FileSystemException {
      if (!occupied.existsSync() ||
          dir.listSync().whereType<Directory>().length != 1) {
        throw StateError('failed write touched destination or leaked files');
      }
    }
    print('PASS failed replacement leaves destination intact');
  } finally {
    dir.deleteSync(recursive: true);
  }
}
