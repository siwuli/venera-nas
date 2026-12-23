import 'dart:convert';

/// Bridge accepts at most 200 UTF-8 bytes per directory component.
/// Reserve the identifier first so a long title never drops the source ID.
String libraryFolder(String title, {String prefix = '', int max = 48}) {
  final clean = title
      .replaceAll(RegExp(r'[\\/:*?"<>|\x00-\x1f]'), ' ')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim()
      .replaceFirst(RegExp(r'^[. ]+'), '');
  final name = StringBuffer(prefix);
  var remaining = 200 - utf8.encode(prefix).length;
  for (final rune in clean.runes.take(max)) {
    final character = String.fromCharCode(rune);
    remaining -= utf8.encode(character).length;
    if (remaining < 0) break;
    name.write(character);
  }
  return name.length == prefix.length
      ? '$prefix未命名'
      : name.toString().trimRight();
}

String seriesFolder(String source, String id, String title) {
  if (source == 'jm' && RegExp(r'^[0-9]{1,12}$').hasMatch(id)) {
    return libraryFolder(title, prefix: 'JM$id-', max: 60);
  }
  return libraryFolder(title);
}

/// Match Bridge's portable chapter stem, including reserved device names.
String chapterStem(String source, int number, String title) {
  if (source == 'jm') return number.toString().padLeft(2, '0');
  final raw = title
      .replaceFirst(RegExp(r'\.cbz$', caseSensitive: false), '')
      .replaceAll(RegExp(r'[/\\:\x00-\x1f*?"<>|]'), '_')
      .replaceAll(RegExp(r'^[. ]+|[. ]+$'), '');
  final stem = String.fromCharCodes(raw.runes.take(44));
  if (stem.isEmpty) return '章节';
  if (RegExp(
    r'^(con|prn|aux|nul|com[1-9]|lpt[1-9])(\.|$)',
    caseSensitive: false,
  ).hasMatch(stem)) {
    return '_$stem';
  }
  return stem;
}
