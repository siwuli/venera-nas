import 'package:sqlite3/sqlite3.dart';

const _fields = '''
  id text not null, title text, subtitle text, cover text, time int,
  type int not null, ep int, page int, readEpisode text, max_page int,
  chapter_group int, primary key (id, type)
''';

/// The same ID may belong to a local file, a source comic and a NAS series.
/// Migrate the old ID-only key atomically, including pre-group databases.
void ensureHistorySchema(Database db) {
  final columns = db.select('pragma table_info(history)');
  if (columns.isEmpty) {
    db.execute('create table history ($_fields)');
    return;
  }
  final primary = {
    for (final row in columns)
      if (row['pk'] != 0) row['name']: row['pk'],
  };
  final grouped = columns.any((row) => row['name'] == 'chapter_group');
  if (primary.length == 2 && primary['id'] == 1 && primary['type'] == 2) {
    if (!grouped) {
      db.execute('alter table history add column chapter_group int');
    }
    return;
  }

  db.execute('begin immediate');
  try {
    db.execute('create table history_next ($_fields)');
    db.execute('''
      insert into history_next
      select id, title, subtitle, cover, time, type, ep, page, readEpisode,
             max_page, ${grouped ? 'chapter_group' : 'NULL'}
      from history
    ''');
    db.execute('drop table history');
    db.execute('alter table history_next rename to history');
    db.execute('commit');
  } catch (_) {
    db.execute('rollback');
    rethrow;
  }
}
