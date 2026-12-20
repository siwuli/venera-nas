import 'dart:ffi';
import 'dart:io';

import 'package:sqlite3/open.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:venera/foundation/backup_database.dart';
import 'package:venera/foundation/history_schema.dart';

void check(bool ok, String label) {
  if (!ok) throw StateError(label);
  print('PASS $label');
}

Future<void> main() async {
  if (Platform.isWindows) {
    open.overrideFor(
      OperatingSystem.windows,
      () => DynamicLibrary.open('winsqlite3.dll'),
    );
  }
  final dir = Directory.systemTemp.createTempSync('restore-');
  final target = File('${dir.path}/history.db');
  final source = File('${dir.path}/import.db');
  Database? active;
  void openLive() => active = sqlite3.open(target.path);
  void closeLive() {
    active?.dispose();
    active = null;
  }

  String title() =>
      active!.select('select title from history').single[0] as String;
  try {
    openLive();
    ensureHistorySchema(active!);
    active!.execute(
      "insert into history (id,type,title) values ('a',1,'current')",
    );
    source.writeAsStringSync('invalid database');
    try {
      checkBackupDatabase(source, table: 'history');
      throw StateError('accepted invalid file');
    } on SqliteException {
      check(
        title() == 'current',
        'corrupt backup leaves the live database accessible',
      );
    }
    source.deleteSync();
    final db = sqlite3.open(source.path);
    db.execute('create table unrelated (id text)');
    db.dispose();
    try {
      checkBackupDatabase(source, table: 'history');
      throw StateError('accepted unrelated file');
    } on FormatException {
      check(title() == 'current', 'unrelated database is rejected');
    }
    source.deleteSync();
    final replacement = sqlite3.open(source.path);
    ensureHistorySchema(replacement);
    replacement.execute(
      "insert into history (id,type,title) values ('a',1,'restored')",
    );
    replacement.dispose();
    checkBackupDatabase(source, table: 'history');
    try {
      await installDatabase(
        source,
        target,
        close: closeLive,
        open: () async {
          openLive();
          if (title() == 'restored') {
            throw const FormatException('test reopen failure');
          }
        },
      );
      throw StateError('did not propagate failure');
    } on FormatException {
      check(
        title() == 'current',
        'failed reopen restores the previous database and handle',
      );
    }
    await installDatabase(source, target, close: closeLive, open: openLive);
    check(
      title() == 'restored' && dir.listSync().whereType<Directory>().isEmpty,
      'successful restore removes only the temporary files',
    );
  } finally {
    closeLive();
    dir.deleteSync(recursive: true);
  }
}
