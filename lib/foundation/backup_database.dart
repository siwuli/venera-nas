import 'dart:async';
import 'dart:io';

import 'package:sqlite3/sqlite3.dart';
import 'history_schema.dart';

/// Validate extracted copies before closing any of the live databases.
void checkBackupDatabase(File file, {String? table}) {
  if (!file.existsSync()) return;
  final db = sqlite3.open(file.path, mode: OpenMode.readWrite);
  try {
    final tables = db.select(
      "select name from sqlite_master where type='table'",
    );
    if (tables.isEmpty ||
        (table != null && !tables.any((row) => row['name'] == table))) {
      throw const FormatException('备份缺少所需数据表');
    }
    final checks = db.select('pragma quick_check');
    if (checks.length != 1 || checks.first[0] != 'ok') {
      throw const FormatException('备份数据库损坏');
    }
    if (table == 'history') {
      ensureHistorySchema(db);
      db.select(
        'select id,title,subtitle,cover,time,type,ep,page,readEpisode,max_page,chapter_group from history limit 0',
      );
    }
  } finally {
    db.dispose();
  }
}

/// Stage on the destination volume so renames also work across filesystems.
/// Keep the old database until its replacement opens successfully.
Future<void> installDatabase(
  File source,
  File target, {
  required void Function() close,
  required FutureOr<void> Function() open,
}) async {
  final stage = target.parent.createTempSync('.venera-import-');
  final previous = File('${stage.path}/previous');
  try {
    final incoming = source.copySync('${stage.path}/incoming');
    close();
    try {
      if (target.existsSync()) target.renameSync(previous.path);
      incoming.renameSync(target.path);
      await open();
    } catch (_) {
      if (!incoming.existsSync()) {
        // An initializer may have acquired a handle before failing.
        try {
          close();
        } catch (_) {}
        if (target.existsSync()) target.deleteSync();
      }
      if (previous.existsSync()) previous.renameSync(target.path);
      await open();
      rethrow;
    }
    if (previous.existsSync()) previous.deleteSync();
  } finally {
    // Never discard the recovery copy if the restore itself failed.
    if (!previous.existsSync()) stage.deleteSync(recursive: true);
  }
}
