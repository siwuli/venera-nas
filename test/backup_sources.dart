import 'dart:io';

import 'package:venera/foundation/backup_sources.dart';

Future<void> main() async {
  final root = await Directory.systemTemp.createTemp('sources-test-');
  try {
    final src = Directory('${root.path}/backup')..createSync();
    final dst = Directory('${root.path}/active')..createSync();
    final old = File('${dst.path}/source.js')..writeAsStringSync('old');
    File('${src.path}/source.js').writeAsStringSync('new');
    File('${src.path}/图源.data').writeAsStringSync('saved');
    final nested = Directory('${src.path}/unexpected')..createSync();
    try {
      await installSources(
        src,
        dst,
        reload: () async => throw StateError('early reload'),
      );
      throw StateError('invalid source accepted');
    } on FormatException {
      if (old.readAsStringSync() != 'old') {
        throw StateError('modified live sources');
      }
    }
    print('PASS incomplete source copies leave existing files untouched');
    nested.deleteSync();
    final events = <String>[];
    try {
      await installSources(
        src,
        dst,
        reload: () async {
          events.add(old.readAsStringSync());
          if (events.length == 1) throw const FormatException('reload');
        },
      );
      throw StateError('failed reload went unnoticed');
    } on FormatException {
      if (events.join(',') != 'new,old' || old.readAsStringSync() != 'old') {
        throw StateError('failed rollback');
      }
    }
    print('PASS failed reload restores and reloads the original directory');
    await installSources(src, dst, reload: () async {});
    if (old.readAsStringSync() != 'new' ||
        File('${dst.path}/图源.data').readAsStringSync() != 'saved' ||
        root.listSync().length != 2) {
      throw StateError('failed install or leaked files');
    }
    print('PASS successful source import cleans up staged files');
  } finally {
    root.deleteSync(recursive: true);
  }
}
