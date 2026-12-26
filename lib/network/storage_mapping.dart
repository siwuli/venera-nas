import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';
import 'library_connection.dart';
import 'chapter_preflight.dart';
import 'library_offline.dart';
import 'offline_layout.dart';

bool validPart(String s) =>
    s.isNotEmpty &&
    !s.startsWith('.') &&
    !s.contains(RegExp(r'[/\\:\x00-\x1f]'));

bool _below(String path, String prefix) =>
    prefix.isEmpty || path == prefix || path.startsWith('$prefix/');

String _join(String folder, String name) =>
    folder.isEmpty ? name : '$folder/$name';

class StorageMapping {
  final String scope, remote, local;
  final bool automatic;
  const StorageMapping(
    this.scope,
    this.remote,
    this.local, {
    this.automatic = false,
  });
  String get scanKey => jsonEncode([scope, remote, local, automatic]);
  bool includes(String folder) => _below(folder, remote);
  Future<Directory> directory(String folder, {bool create = false}) async {
    if (!includes(folder)) throw '超出映射目录';
    var dir = Directory(local);
    if (!await dir.exists() || await FileSystemEntity.isLink(dir.path)) {
      throw '无法读取映射目录，请检查 TF 卡和目录授权';
    }
    if (folder == remote) return dir;
    for (final part
        in folder
            .substring(remote.isEmpty ? 0 : remote.length + 1)
            .split('/')) {
      if (!validPart(part)) throw '子目录名称无效';
      dir = Directory(p.join(dir.path, part));
      if (await FileSystemEntity.isLink(dir.path)) throw '跳过符号链接';
      if (create && !await dir.exists()) await dir.create();
    }
    return dir;
  }
}

typedef SourceCopy = ({String series, String chapter, String folder});

/// Use the same identity as upload preflight. JM's Bridge folders do not
/// have chapter tags, but their series ID and numbered CBZ names are stable.
String? storageIdentity(
  bool bridge,
  String folder,
  String filename,
  String? tag,
) {
  tag ??= RegExp(r' \[([0-9a-f]{16})\]\.cbz$').firstMatch(filename)?[1];
  if (tag != null && RegExp(r'^[a-f0-9]{16}$').hasMatch(tag)) {
    return bridge ? tag : 'dav:$tag';
  }
  final id = RegExp(
    r'^JM([0-9]{1,12})(?:-|$)',
  ).firstMatch(folder.split('/').last)?[1];
  final number = RegExp(r'^([0-9]{2,8})\.cbz$').firstMatch(filename)?[1];
  if (id == null ||
      number == null ||
      int.parse(number).toString().padLeft(2, '0') != number) {
    return null;
  }
  return 'jm:$id:${int.parse(number)}';
}

/// Both mappings and chapter references live in the app database, never on
/// the selected medium. No authority to delete files is inferred from a scan.
class MappingStore {
  final Database db;
  MappingStore(this.db) {
    db.execute('''CREATE TABLE IF NOT EXISTS storage_maps(
      scope TEXT, remote TEXT, local TEXT, PRIMARY KEY(scope,remote))''');
    db.execute('''CREATE TABLE IF NOT EXISTS storage_refs(
      series TEXT, chapter TEXT, file TEXT, PRIMARY KEY(series,chapter))''');
    db.execute('''CREATE TABLE IF NOT EXISTS storage_series(
      series TEXT PRIMARY KEY, scope TEXT, folder TEXT, base TEXT)''');
    db.execute('''CREATE TABLE IF NOT EXISTS storage_tags(
      series TEXT, chapter TEXT, scope TEXT, folder TEXT, tag TEXT,
      PRIMARY KEY(series,chapter))''');
    db.execute(
      'CREATE INDEX IF NOT EXISTS storage_tags_scope ON storage_tags(scope)',
    );
    db.execute('''CREATE TABLE IF NOT EXISTS storage_discovery(
      mapping TEXT PRIMARY KEY, finished INTEGER)''');
    db.execute('''CREATE TABLE IF NOT EXISTS storage_folder_cache(
      series TEXT PRIMARY KEY, signature TEXT, mapping TEXT, sizes TEXT)''');
  }

  // Saved locally: a reconnect or process restart must not start a new crawl.
  // Zero records an explicit stop or a failed pass, retried only on demand.
  int? lastScan(StorageMapping m) =>
      db.select('SELECT finished FROM storage_discovery WHERE mapping=?', [
            m.scanKey,
          ]).firstOrNull?['finished']
          as int?;

  void finishScan(StorageMapping m, {required bool success}) => db.execute(
    'INSERT OR REPLACE INTO storage_discovery VALUES(?,?)',
    [m.scanKey, success ? DateTime.now().millisecondsSinceEpoch : 0],
  );

  bool checked(String series, String signature) => db.select(
    'SELECT 1 FROM storage_folder_cache WHERE series=? AND signature=?',
    [series, signature],
  ).isNotEmpty;

  // NAS 22 recorded mapped files before it recorded directory signatures.
  // Reuse only exact paths with confirmed remote chapter keys on upgrade.
  bool knownFiles(
    String id,
    String folder,
    Map<String, File> files,
    List<String> names,
  ) {
    if (db.select('SELECT 1 FROM storage_folder_cache WHERE series=?', [
      id,
    ]).isNotEmpty) {
      return false;
    }
    final refs = this.files(id);
    if (refs.length != names.length) return false;
    return names.every(
      (n) => refs[offlineChapterId(_join(folder, n))] == files[n]!.path,
    );
  }

  void rememberCheck(
    String series,
    String signature,
    StorageMapping mapping,
    Map<String, int> sizes,
  ) => db.execute(
    'INSERT OR REPLACE INTO storage_folder_cache VALUES(?,?,?,?)',
    [series, signature, mapping.scanKey, jsonEncode(sizes)],
  );

  Map<String, int> checkedSizes(String series, StorageMapping mapping) {
    final row = db.select(
      'SELECT sizes FROM storage_folder_cache WHERE series=? AND mapping=?',
      [series, mapping.scanKey],
    ).firstOrNull;
    return row == null
        ? const {}
        : Map<String, int>.from(jsonDecode(row[0] as String));
  }

  final _matches = <String, Map<String, SourceCopy>>{};
  void identify(
    String series,
    String chapter,
    String scope,
    String folder,
    String? tag,
  ) {
    _matches.clear();
    if (tag == null) {
      db.execute('DELETE FROM storage_tags WHERE series=? AND chapter=?', [
        series,
        chapter,
      ]);
    } else {
      db.execute('INSERT OR REPLACE INTO storage_tags VALUES(?,?,?,?,?)', [
        series,
        chapter,
        scope,
        folder,
        tag,
      ]);
    }
  }

  bool syncIdentities(String series, String scope, ScannedFolder scan) {
    final old = {
      for (final r in db.select(
        'SELECT chapter,tag FROM storage_tags WHERE series=?',
        [series],
      ))
        r['chapter']: r['tag'],
    };
    final tags = {
      for (final c in scan.chapters)
        if (c.identity != null) c.key: c.identity!,
    };
    if (old.length == tags.length &&
        tags.entries.every((e) => old[e.key] == e.value)) {
      return false;
    }
    db.execute('SAVEPOINT storage_identity');
    try {
      _matches.clear();
      db.execute('DELETE FROM storage_tags WHERE series=?', [series]);
      for (final e in tags.entries) {
        identify(series, e.key, scope, scan.folder, e.value);
      }
      db.execute('RELEASE storage_identity');
    } catch (_) {
      db.execute('ROLLBACK TO storage_identity');
      db.execute('RELEASE storage_identity');
      rethrow;
    }
    return true;
  }

  Map<String, SourceCopy> sourceCopies(
    String? scope,
    String source,
    String id,
    List<String> episodes,
  ) {
    final key = jsonEncode([scope, source, id, episodes]);
    final cached = _matches[key];
    if (cached != null) return cached;
    final byFolder = <String, Map<String, SourceCopy>>{};
    final simple = <String, SourceCopy>{};
    final rows = scope == null
        ? db.select('SELECT * FROM storage_tags')
        : db.select('SELECT * FROM storage_tags WHERE scope=?', [scope]);
    for (final row in rows) {
      final tag = row['tag'] as String;
      final folder = row['folder'] as String;
      final index = tag.contains(':') ? simple : (byFolder[folder] ??= {});
      index[tag] = (
        series: row['series'] as String,
        chapter: row['chapter'] as String,
        folder: folder,
      );
    }
    final result = <String, SourceCopy>{};
    if (simple.isNotEmpty) {
      for (final (i, ep) in episodes.indexed) {
        final copy = source == 'jm'
            ? simple['jm:$id:${i + 1}']
            : simple['dav:${ChapterPreflight.davTag(source, id, ep)}'];
        if (copy != null) result[ep] = copy;
      }
    }
    for (final entry in byFolder.entries) {
      final parts = entry.key.split('/');
      final root = parts.removeAt(0);
      final path = parts.join('/');
      for (final ep in episodes) {
        if (result.containsKey(ep)) continue;
        final tag = ChapterPreflight.storageKey(
          root,
          path,
          source,
          id,
          ep,
        ).substring(0, 16);
        final copy = entry.value[tag];
        if (copy != null) result[ep] = copy;
      }
    }
    if (_matches.length >= 8) _matches.remove(_matches.keys.first);
    return _matches[key] = Map.unmodifiable(result);
  }

  void track(String id, String scope, String folder, String base) => db.execute(
    'INSERT OR REPLACE INTO storage_series VALUES(?,?,?,?)',
    [id, scope, folder, base],
  );
  Map<String, String> tracked(StorageMapping m) => {
    for (final row in db.select('SELECT * FROM storage_series WHERE scope=?', [
      m.scope,
    ]))
      if (m.includes(row['folder']) &&
          (p.equals(m.local, row['base']) || p.isWithin(m.local, row['base'])))
        row['folder'] as String: row['series'] as String,
  };
  bool protects(String root) => db
      .select(
        'SELECT local FROM storage_maps UNION SELECT base FROM storage_series',
      )
      .any((r) => p.equals(root, r[0]) || p.isWithin(root, r[0]));
  List<StorageMapping> list(String scope) => [
    for (final row in db.select(
      'SELECT * FROM storage_maps WHERE scope=? ORDER BY remote',
      [scope],
    ))
      StorageMapping(scope, row['remote'], row['local']),
  ];
  StorageMapping? resolve(String scope, String folder) =>
      list(scope).where((m) => m.includes(folder)).firstOrNull;

  /// Virtual defaults follow the current download location. A manual
  /// subtree always takes precedence over its enclosing automatic root.
  List<StorageMapping> plan(
    LibraryConnection server,
    Map<String, String> roots,
    String base,
  ) {
    final scope = server.cacheScope;
    final manual = list(scope);
    final defaults = server.bridge ? roots : {'': server.name};
    final names = <String, String>{
      for (final e in defaults.entries) e.key: offlineFolderName(e.value),
    };
    return [
      ...manual,
      for (final e in names.entries)
        if (!manual.any(
              (m) =>
                  m.includes(e.key) ||
                  p.equals(m.local, p.join(base, e.value)) ||
                  p.isWithin(m.local, p.join(base, e.value)),
            ) &&
            names.values
                    .where((n) => n.toLowerCase() == e.value.toLowerCase())
                    .length ==
                1)
          StorageMapping(scope, e.key, p.join(base, e.value), automatic: true),
    ];
  }

  void save(StorageMapping m) {
    if (m.scope.isEmpty ||
        (m.remote.isNotEmpty && !m.remote.split('/').every(validPart)) ||
        (!m.local.startsWith('android://') && !p.isAbsolute(m.local))) {
      throw '映射路径无效';
    }
    for (final other in list(m.scope)) {
      if (other.remote == m.remote) continue;
      if (m.includes(other.remote) ||
          other.includes(m.remote) ||
          p.equals(m.local, other.local) ||
          p.isWithin(m.local, other.local) ||
          p.isWithin(other.local, m.local)) {
        throw '已有映射包含这个目录，请先修改原映射';
      }
    }
    db.execute('INSERT OR REPLACE INTO storage_maps VALUES(?,?,?)', [
      m.scope,
      m.remote,
      m.local,
    ]);
  }

  void unlink(StorageMapping m) => db.execute(
    'DELETE FROM storage_maps WHERE scope=? AND remote=?',
    [m.scope, m.remote],
  );
  Map<String, String> files(String id) => {
    for (final row in db.select(
      'SELECT chapter,file FROM storage_refs WHERE series=?',
      [id],
    ))
      row['chapter'] as String: row['file'] as String,
  };
  void assign(String id, String key, String path) => db.execute(
    'INSERT OR REPLACE INTO storage_refs VALUES(?,?,?)',
    [id, key, path],
  );
  void clear(String id, [String? key]) {
    db.execute('DELETE FROM storage_folder_cache WHERE series=?', [id]);
    _matches.clear();
    if (key == null) {
      db.execute('DELETE FROM storage_tags WHERE series=?', [id]);
      db.execute('DELETE FROM storage_refs WHERE series=?', [id]);
      db.execute('DELETE FROM storage_series WHERE series=?', [id]);
    } else {
      db.execute('DELETE FROM storage_tags WHERE series=? AND chapter=?', [
        id,
        key,
      ]);
      db.execute('DELETE FROM storage_refs WHERE series=? AND chapter=?', [
        id,
        key,
      ]);
    }
  }
}

typedef ScannedChapter = ({
  String key,
  String file,
  String title,
  int number,
  bool matched,
  String? identity,
});

// flutter_saf lists child documents with directory-query URIs. Reopen by
// path to get a document URI, including for sidecars and hash checks.
File scanFile(File entry) =>
    documentPath(entry.path) ? File(entry.path) : entry;

Future<int> scanSize(File file) async {
  if (!documentPath(file.path)) return file.length();
  final handle = await file.open(mode: FileMode.read);
  try {
    return await handle.length();
  } finally {
    await handle.close();
  }
}

class ScannedFolder {
  final String folder, base;
  final String? cover;
  final List<ScannedChapter> chapters;
  ScannedFolder(this.folder, this.base, this.cover, this.chapters);
}

Future<String> _hash(File file, void Function() check) async {
  final src = await file.open();
  Stream<List<int>> blocks() async* {
    while (true) {
      check();
      final block = await src.read(512 * 1024);
      if (block.isEmpty) break;
      yield block;
    }
  }

  try {
    return (await sha256.bind(blocks()).single).toString();
  } finally {
    await src.close();
  }
}

Future<Map<String, String>> _tags(File? file) async {
  if (file == null) return {};
  try {
    if (await file.length() > 8 * 1024 * 1024) return {};
    final json = jsonDecode(utf8.decode(await file.readAsBytes()));
    if (json['version'] != 1) return {};
    final tags = <String, String>{};
    for (final e in (json['chapters'] as Map).entries) {
      final name = e.value['name'];
      if (name is! String ||
          !validPart(name) ||
          tags.containsKey(name) ||
          !RegExp(r'^[a-f0-9]{16}$').hasMatch(e.key)) {
        return {};
      }
      tags[name] = e.key;
    }
    return tags;
  } catch (_) {
    return {};
  }
}

String naturalFileKey(String s) =>
    s.replaceAllMapped(RegExp(r'\d+'), (m) => m[0]!.padLeft(18, '0'));

/// Metadata-only discovery. A digest is requested only for ambiguous names
/// or a renamed candidate with matching size. Never fetch a remote archive.
class MappingScanner {
  final LibraryConnection server;
  final StorageMapping mapping;
  final void Function() check;
  final void Function(String) status;
  int partial = 0,
      empty = 0,
      oversize = 0,
      duplicates = 0,
      unreadable = 0,
      foreign = 0;
  int get skipped =>
      partial + empty + oversize + duplicates + unreadable + foreign;
  int conflicts = 0, hashes = 0, errors = 0;
  String? firstFailure;
  final List<StorageMapping> overrides;
  final MappingStore? checkpoints;
  int unchanged = 0;
  String? _signature;
  final _verifiedSizes = <String, int>{};
  // Save only after the consumer has successfully committed the folder.
  void acknowledge(ScannedFolder folder) {
    final signature = _signature;
    if (signature != null) {
      checkpoints?.rememberCheck(
        offlineSeriesId(mapping.scope, 'files:${folder.folder}'),
        signature,
        mapping,
        _verifiedSizes,
      );
    }
  }

  final bool force, reuseKnown;
  final visited = <String>{};
  final _children = <String, Set<String>>{};

  Future<List<Map>> _metadata(String folder) async {
    try {
      return await server.storageMetadata(folder);
    } catch (_) {
      check();
      // If a whole series was moved off the server, confirm its absence
      // from a readable ancestor. Never treat a network failure as deletion.
      if (!server.bridge) rethrow;
      final parts = folder.split('/');
      while (parts.length > 1) {
        final name = parts.removeLast();
        final parent = parts.join('/');
        try {
          final names = _children[parent] ??= (await server.storageList(
            parent,
          )).where((e) => e.directory).map((e) => e.name).toSet();
          if (!names.contains(name)) return [];
          break;
        } catch (_) {
          check();
        }
      }
      rethrow;
    }
  }

  MappingScanner(
    this.server,
    this.mapping, {
    required this.check,
    required this.status,
    this.overrides = const [],
    this.checkpoints,
    this.force = false,
    this.reuseKnown = false,
  });

  Stream<ScannedFolder> scan({String? onlyFolder}) async* {
    if (server.cacheScope != mapping.scope) throw '连接与映射不符';
    final pending = [onlyFolder ?? mapping.remote];
    while (pending.isNotEmpty) {
      check();
      final folder = pending.removeLast();
      status(folder);
      final files = <String, File>{};
      try {
        final dir = await mapping.directory(folder);
        await for (final entry in dir.list(followLinks: false)) {
          check();
          final name = p.basename(entry.path);
          if (entry is Directory &&
              onlyFolder == null &&
              validPart(name) &&
              folder.split('/').length < 31) {
            final child = _join(folder, name);
            if (!overrides.any(
              (m) => m.includes(child) || p.equals(m.local, entry.path),
            )) {
              pending.add(child);
            }
          } else if (entry is File) {
            files[name] = entry;
          }
        }
      } on FileSystemException {
        if (folder == mapping.remote) rethrow;
        unreadable++;
        firstFailure ??= folder;
        continue;
      }
      final local = files.keys
          .where(
            (name) => validPart(name) && name.toLowerCase().endsWith('.cbz'),
          )
          .toList();
      if (local.isEmpty) continue;
      visited.add(folder);
      check();
      try {
        _signature = null;
        _verifiedSizes.clear();
        Map<String, int> prior = const {};
        // A quick pass compares directory entries, never opens the archives
        // in an unchanged directory. Full verification bypasses this shortcut.
        final skippedBefore = skipped;
        final conflictsBefore = conflicts;
        final unreadableBefore = unreadable;
        if (checkpoints != null) {
          final names = files.keys.toList()..sort();
          final signature = sha256
              .convert(
                utf8.encode(
                  jsonEncode([
                    mapping.scanKey,
                    folder,
                    server.storageIndex,
                    names,
                  ]),
                ),
              )
              .toString();
          final id = offlineSeriesId(mapping.scope, 'files:$folder');
          if (!force && checkpoints!.checked(id, signature)) {
            unchanged++;
            continue;
          }
          if (!force &&
              reuseKnown &&
              !names.any((n) => n.endsWith('.partial')) &&
              checkpoints!.knownFiles(id, folder, files, local)) {
            checkpoints!.rememberCheck(id, signature, mapping, const {});
            unchanged++;
            continue;
          }
          if (!force) prior = checkpoints!.checkedSizes(id, mapping);
          _signature = signature;
        }
        final marker = files[OfflineLayout.marker];
        if (marker != null) {
          final file = scanFile(marker);
          if (await scanSize(file) > 8 * 1024 * 1024 ||
              jsonDecode(utf8.decode(await file.readAsBytes()))['series'] !=
                  offlineSeriesId(mapping.scope, 'files:$folder')) {
            foreign++;
            continue;
          }
        }
        final index = files['.venera-chapters.json'];
        final tags = await _tags(index == null ? null : scanFile(index));
        final rows = await _metadata(folder);
        final byName = <String, Map>{}, byTag = <String, Map>{};
        final sizes = <int, List<Map>>{};
        for (final row in rows) {
          final name = row['name'];
          if (name is! String ||
              !validPart(name) ||
              !name.toLowerCase().endsWith('.cbz') ||
              row['directory'] == true ||
              row['sizeBytes'] is! int) {
            continue;
          }
          byName[name] = row;
          if (row['tag'] is String) byTag[row['tag']] = row;
          (sizes[row['sizeBytes']] ??= []).add(row);
        }
        final chapters = <ScannedChapter>[];
        final used = <String>{};
        local.sort(
          (a, b) => (byName.containsKey(a) ? 0 : 1).compareTo(
            byName.containsKey(b) ? 0 : 1,
          ),
        );
        for (final name in local) {
          check();
          if (files.containsKey('.$name.partial')) {
            partial++;
            continue;
          }
          final File file;
          final int bytes;
          try {
            file = scanFile(files[name]!);
            final previous = prior[name];
            bytes = previous != null && byName[name]?['sizeBytes'] == previous
                ? previous
                : await scanSize(file);
          } catch (_) {
            unreadable++;
            firstFailure ??= _join(folder, name);
            continue;
          }
          if (bytes < 0) {
            unreadable++;
            firstFailure ??= _join(folder, name);
            continue;
          }
          if (bytes == 0 || bytes > 1024 * 1024 * 1024) {
            if (bytes == 0) {
              empty++;
            } else {
              oversize++;
            }
            continue;
          }
          final tag =
              tags[name] ??
              RegExp(r' \[([0-9a-f]{16})\]\.cbz$').firstMatch(name)?[1];
          final exact = byName[name];
          final indexed = byTag[tag];
          final sameTag =
              tag == null || exact?['tag'] == null || exact?['tag'] == tag;
          Map? match;
          if (exact != null &&
              exact['sizeBytes'] == bytes &&
              sameTag &&
              (indexed == null || indexed == exact)) {
            match = exact;
          } else if (server.storageIndex) {
            final candidates =
                (indexed != null ? [indexed] : sizes[bytes] ?? <Map>[])
                    .where(
                      (r) =>
                          r['sizeBytes'] == bytes && !used.contains(r['name']),
                    )
                    .toList();
            if (candidates.isNotEmpty && candidates.length <= 4) {
              hashes++;
              status('校验 · $name');
              final hash = await _hash(file, check);
              final matches = <Map>[];
              for (final row in candidates) {
                check();
                if (await server.storageHash(
                      _join(folder, row['name']),
                      bytes,
                    ) ==
                    hash) {
                  matches.add(row);
                }
              }
              if (matches.length == 1) match = matches.single;
            }
          }
          if (match != null && !used.add(match['name'])) {
            duplicates++;
            continue;
          }
          if (match == null && (indexed != null || exact != null)) conflicts++;
          final remoteName = match?['name'] as String? ?? name;
          if (match != null && remoteName == name) _verifiedSizes[name] = bytes;
          final full = _join(folder, remoteName);
          final key = offlineChapterId(
            match == null ? 'local-only:$full' : full,
          );
          chapters.add((
            key: key,
            file: file.path,
            title: remoteName.substring(0, remoteName.length - 4),
            number: match?['number'] as int? ?? 0,
            matched: match != null,
            identity: match == null
                ? null
                : storageIdentity(
                    server.bridge,
                    folder,
                    remoteName,
                    match['tag'] as String?,
                  ),
          ));
        }
        final indexedOrder = chapters.every((e) => e.number > 0);
        chapters.sort(
          (a, b) => indexedOrder
              ? a.number.compareTo(b.number)
              : naturalFileKey(a.title).compareTo(naturalFileKey(b.title)),
        );
        final cover = files.keys
            .where(
              (n) => RegExp(
                r'^(cover|poster)\.(jpe?g|png|webp|avif|gif)$',
                caseSensitive: false,
              ).hasMatch(n),
            )
            .firstOrNull;
        if (skippedBefore != skipped || conflictsBefore != conflicts) {
          _signature = null;
        }
        // Partial access is not evidence that earlier chapters were deleted.
        if (unreadableBefore != unreadable) continue;
        if (chapters.isNotEmpty) {
          yield ScannedFolder(
            folder,
            p.dirname(files[local.first]!.path),
            cover,
            chapters,
          );
        }
      } catch (e) {
        check();
        firstFailure ??= folder;
        errors++;
        if (errors >= 3) throw '多个目录无法核对，请检查连接、映射路径和读取权限';
      }
    }
  }
}
