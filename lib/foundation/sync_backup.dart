typedef SyncBackup = ({String name, int day, int version});

/// Only automatic backups participate in version selection and rotation.
/// Manual exports, directories and arbitrary server-provided paths stay out.
List<SyncBackup> syncBackups(Iterable<String?> names) {
  final pattern = RegExp(r'^([0-9]+)-([0-9]+)\.venera$');
  final result = <SyncBackup>[];
  for (final name in names.whereType<String>().toSet()) {
    final match = pattern.firstMatch(name);
    if (match == null) continue;
    final day = int.tryParse(match[1]!);
    final version = int.tryParse(match[2]!);
    if (day != null && version != null) {
      result.add((name: name, day: day, version: version));
    }
  }
  result.sort((a, b) {
    final byVersion = b.version.compareTo(a.version);
    return byVersion != 0 ? byVersion : b.day.compareTo(a.day);
  });
  return result;
}

/// Do not touch the last good copy until both upload and local save succeed.
Future<void> publishBackup({
  required List<SyncBackup> existing,
  required int day,
  required int current,
  required bool manual,
  required Future<void> Function(String, int) upload,
  required Future<void> Function(String) remove,
}) async {
  final latest = existing.firstOrNull?.version ?? 0;
  if (latest > current && !manual) {
    throw StateError('WebDAV 有更新的备份，请先下载或手动选择上传');
  }
  final next = (latest > current ? latest : current) + 1;
  if (next < 1) throw StateError('备份版本号超出范围');
  final name = '$day-$next.venera';
  await upload(name, next);
  var kept = 1;
  for (final previous in existing) {
    // A manual override keeps the remote version that was not yet downloaded.
    if ((previous.day == day && previous.version <= current) || kept >= 10) {
      await remove(previous.name);
    } else {
      kept++;
    }
  }
}
