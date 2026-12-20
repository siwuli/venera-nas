import 'package:venera/foundation/sync_backup.dart';

Future<void> main() async {
  final before = syncBackups([
    null,
    '10-9.venera',
    '10-10.venera',
    '10-9.venera',
    '../11-11.venera',
    'data.venera',
    '10-20.venera.bak',
    '1-99999999999999999999999.venera',
  ]);
  if (before.length != 2 || before.first.version != 10) {
    throw StateError('invalid backup ranking or unsafe filename accepted');
  }
  print(
    'PASS numeric backup ordering, unique names and manual export isolation',
  );
  final events = <String>[];
  Future<void> run({
    int current = 10,
    bool manual = false,
    bool fail = false,
    List<SyncBackup>? existing,
  }) => publishBackup(
    existing: existing ?? before,
    day: 10,
    current: current,
    manual: manual,
    upload: (name, v) async {
      events.add('write $name');
      if (fail) throw const FormatException('simulated upload failure');
    },
    remove: (name) async {
      events.add('remove $name');
    },
  );
  try {
    await run(fail: true);
    throw StateError('failed upload ignored');
  } on FormatException {
    if (events.join() != 'write 10-11.venera') {
      throw StateError('previous backup removed early');
    }
  }
  print('PASS failed upload leaves all previous versions intact');
  events.clear();
  try {
    await run(current: 9);
    throw const FormatException('overwrote a newer remote copy');
  } on StateError {
    if (events.isNotEmpty) throw StateError('changed server despite conflict');
  }
  await run(current: 9, manual: true);
  if (events.join(',') != 'write 10-11.venera,remove 10-9.venera') {
    throw StateError('newer remote backup not retained');
  }
  print(
    'PASS automatic upload defers to newer remote copies and manual override preserves them',
  );
  events.clear();
  try {
    await run(current: 0x7fffffffffffffff);
    throw const FormatException('version overflow accepted');
  } on StateError {
    if (events.isNotEmpty) throw StateError('wrote an invalid backup version');
  }
  print('PASS maximum version does not wrap or remove existing data');
  final many = syncBackups([for (var i = 1; i <= 10; i++) '$i-$i.venera']);
  await run(existing: many);
  if (events.join(',') != 'write 10-11.venera,remove 10-10.venera') {
    throw StateError('retention deleted an extra backup');
  }
  events.clear();
  final older = syncBackups([for (var i = 0; i < 10; i++) '$i-$i.venera']);
  await run(existing: older);
  if (events.join(',') != 'write 10-11.venera,remove 0-0.venera') {
    throw StateError('oldest backup not removed');
  }
  print('PASS rotation retains ten copies without duplicate deletion');
}
