import 'dart:io';

import 'package:path/path.dart' as p;

/// Finish copying before moving the live source directory. The staging
/// directory must be on the destination filesystem, not in the app cache.
Future<void> installSources(
  Directory source,
  Directory target, {
  required Future<void> Function() reload,
}) async {
  final stage = await target.parent.createTemp('.venera-sources-');
  final previous = Directory(p.join(stage.path, 'previous'));
  final incoming = Directory(p.join(stage.path, 'incoming'));
  try {
    await incoming.create();
    await for (final file in source.list(followLinks: false)) {
      if (file is! File) throw const FormatException('图源备份中包含非文件条目');
      await file.copy(p.join(incoming.path, p.basename(file.path)));
    }
    if (target.existsSync()) target.renameSync(previous.path);
    try {
      incoming.renameSync(target.path);
      await reload();
    } catch (_) {
      final installed = !incoming.existsSync();
      if (installed && target.existsSync()) target.renameSync(incoming.path);
      if (previous.existsSync()) previous.renameSync(target.path);
      if (installed) await reload();
      rethrow;
    }
    if (previous.existsSync()) await previous.delete(recursive: true);
  } finally {
    // If rollback failed, leave the original files in place for recovery.
    if (!previous.existsSync()) await stage.delete(recursive: true);
  }
}
