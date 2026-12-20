import 'dart:convert';
import 'dart:io';

/// Keep a damaged snapshot for recovery. Do not mistake an I/O error for
/// invalid JSON or silently overwrite a file we could not read.
Future<Map<String, dynamic>?> readSnapshot(
  File file, {
  void Function(Map<String, dynamic>)? validate,
}) async {
  if (!await file.exists()) return null;
  try {
    final data = jsonDecode(utf8.decode(await file.readAsBytes()));
    if (data is! Map<String, dynamic>) {
      throw const FormatException('Expected a JSON object');
    }
    validate?.call(data);
    return data;
  } on FormatException {
    await file.rename(
      '${file.path}.corrupt-${DateTime.now().microsecondsSinceEpoch}',
    );
    rethrow;
  }
}

void validateSettings(Map<String, dynamic> data) {
  final settings = data['settings'];
  final history = data['searchHistory'];
  if (settings is! Map<String, dynamic> ||
      (history != null &&
          (history is! List || history.any((e) => e is! String))) ||
      (settings['deviceId'] != null && settings['deviceId'] is! String) ||
      (settings['disableSyncFields'] != null &&
          settings['disableSyncFields'] is! String) ||
      (settings['dataVersion'] != null && settings['dataVersion'] is! int)) {
    throw const FormatException('设置或搜索记录格式错误');
  }
}

/// Flush a separate file on the same volume before replacing a good snapshot.
Future<void> writeSnapshot(File file, String data) async {
  final stage = await file.parent.createTemp('.venera-save-');
  try {
    final next = File('${stage.path}/snapshot');
    await next.writeAsString(data, flush: true);
    await next.rename(file.path);
  } finally {
    await stage.delete(recursive: true);
  }
}

/// Serialize a stable copy for the archive without advancing the local
/// version. Manual exports preserve all settings for device migration.
String exportSettings(Map<String, dynamic> data, {int? syncVersion}) {
  if (syncVersion == null) return jsonEncode(data);
  final settings = Map<String, dynamic>.from(data['settings']);
  final excluded = settings['disableSyncFields'] as String? ?? '';
  for (final field in excluded.split(',')) {
    settings.remove(field.trim());
  }
  // Never send the backup account credentials in an automatic backup.
  settings.remove('webdav');
  settings['dataVersion'] = syncVersion;
  return jsonEncode({...data, 'settings': settings});
}
