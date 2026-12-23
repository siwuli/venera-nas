/// A candidate belongs to the subscription that advertised its version.
class SourceUpdate {
  final String listUrl;
  final String version;
  final Uri script;
  const SourceUpdate(this.listUrl, this.version, this.script);

  static bool isWeb(Uri uri) =>
      (uri.scheme == 'https' || uri.scheme == 'http') &&
      uri.host.isNotEmpty &&
      uri.userInfo.isEmpty &&
      !uri.hasFragment;

  static Map<String, SourceUpdate> fromList(String listUrl, List entries) {
    final base = Uri.parse(listUrl);
    if (!isWeb(base)) throw const FormatException('Invalid subscription URL');
    final results = <String, SourceUpdate>{};
    final seen = <String>{};
    for (final row in entries.whereType<Map>()) {
      final key = row['key'];
      final version = row['version'];
      if (key is! String || key.isEmpty) continue;
      if (!seen.add(key)) {
        results.remove(key);
        continue;
      }
      if (version is! String || version.trim().isEmpty) continue;
      final explicit = row['url'];
      final name = row['fileName'];
      try {
        Uri script;
        if (explicit is String && explicit.isNotEmpty) {
          script = base.resolve(explicit);
        } else if (name is String && RegExp(r'^[\w.-]+\.js$').hasMatch(name)) {
          script = base.resolve(name);
        } else {
          continue;
        }
        if (!isWeb(script) ||
            (base.scheme == 'https' && script.scheme != 'https')) {
          continue;
        }
        results[key] = SourceUpdate(listUrl, version, script);
      } on FormatException {
        continue;
      }
    }
    return results;
  }

  /// Never display signed query strings or credentials in a confirmation.
  String describe(String name, String current) {
    final old = Uri.tryParse(current);
    final origin = old != null && isWeb(old) ? old.origin : '?';
    final change = old == script
        ? ''
        : '\n$origin → ${script.origin}${script.path}';
    return '$name  $version$change';
  }
}
