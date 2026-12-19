import 'dart:ffi';
import 'dart:io';

import 'package:sqlite3/open.dart';
import 'package:sqlite3/sqlite3.dart';

import 'package:venera/foundation/history_schema.dart';

void check(bool ok, String name) {
  if (!ok) throw StateError(name);
  print('PASS $name');
}

void main() {
  if (Platform.isWindows) {
    open.overrideFor(
      OperatingSystem.windows,
      () => DynamicLibrary.open('winsqlite3.dll'),
    );
  }
  for (final grouped in [false, true]) {
    final db = sqlite3.openInMemory();
    try {
      db.execute('''create table history (
        id text primary key, title text, subtitle text, cover text, time int,
        type int, ep int, page int, readEpisode text, max_page int
        ${grouped ? ', chapter_group int' : ''})''');
      db.execute(
        '''insert into history values
        ('7','title','author','cover',10,5,3,8,'1,2,3',12${grouped ? ', 2' : ''})''',
      );
      ensureHistorySchema(db);
      db.execute(
        "insert or replace into history (id,type,page) values ('7',-1,20)",
      );
      ensureHistorySchema(db);
      final rows = db.select('select * from history order by type');
      check(
        rows.length == 2 &&
            rows.first['page'] == 20 &&
            rows.last['page'] == 8 &&
            rows.last['readEpisode'] == '1,2,3' &&
            rows.last['chapter_group'] == (grouped ? 2 : null),
        'legacy history with groups=$grouped keeps both sources after reopening',
      );
      db.execute("delete from history where id = '7' and type = -1");
      check(
        db.select('select * from history').single['type'] == 5,
        'deleting NAS progress leaves source history intact',
      );
    } finally {
      db.dispose();
    }
  }
  final db = sqlite3.openInMemory();
  try {
    db.execute('create table history (id text primary key)');
    db.execute("insert into history values ('old')");
    try {
      ensureHistorySchema(db);
      throw StateError('malformed history accepted');
    } on SqliteException {
      check(
        db.select('select * from history').single['id'] == 'old' &&
            db.select('pragma table_info(history_next)').isEmpty,
        'failed migration rolls back without discarding old data',
      );
    }
    db.execute('drop table history');
    ensureHistorySchema(db);
    check(
      db
              .select('pragma table_info(history)')
              .where((row) => row['pk'] != 0)
              .length ==
          2,
      'new databases use a composite key',
    );
  } finally {
    db.dispose();
  }
}
