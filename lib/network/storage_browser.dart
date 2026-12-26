import 'library_connection.dart';
import 'library_offline.dart';
import 'storage_mapping.dart' show naturalFileKey;

typedef StorageEntry = ({
  String name,
  bool directory,
  String label,
  String? chapter,
});

class FolderListing {
  final List<StorageEntry> entries;
  final DateTime time;
  FolderListing(this.entries, this.time);
}

/// Only UI listings are cached. Download checks always query the live server.
class StorageBrowser {
  final LibraryConnection server;
  static final _sessions = Expando<StorageBrowser>();
  factory StorageBrowser(LibraryConnection server) =>
      _sessions[server] ??= StorageBrowser._(server);
  StorageBrowser._(this.server) : _scope = server.cacheScope;
  String _scope;
  String folder = '';
  final filters = <String, String>{};
  Map<String, String> roots = {};
  final _recent = <String, FolderListing>{};
  final _loading = <String, Future<FolderListing>>{};
  int _generation = 0;

  void invalidate() {
    _generation++;
    _recent.clear();
    _loading.clear();
    if (_scope != server.cacheScope) {
      _scope = server.cacheScope;
      folder = '';
      roots = {};
      filters.clear();
    }
  }

  FolderListing? cached(String path) {
    if (server.cacheScope != _scope) invalidate();
    return _recent[path];
  }

  bool fresh(String path) {
    final value = cached(path);
    return value != null &&
        DateTime.now().difference(value.time) < const Duration(minutes: 2);
  }

  Future<FolderListing> list(String path, {bool refresh = false}) {
    if (!refresh && fresh(path)) return Future.value(_recent[path]!);
    final generation = _generation;
    return _loading[path] ??= _fetch(path, generation).whenComplete(() {
      if (generation == _generation) _loading.remove(path);
    });
  }

  Future<FolderListing> _fetch(String path, int generation) async {
    if (path.isEmpty || roots.isEmpty) {
      final labels = await server.libraries();
      if (generation != _generation) throw '目录已更新，请刷新';
      if (_scope != server.cacheScope) {
        invalidate();
        if (path.isNotEmpty) throw '连接已变化，请返回根目录';
        generation = _generation;
      }
      roots = labels;
      if (server.bridge && !server.originalFile) {
        throw '当前接收服务不支持目录直传，请升级或点击右上角书本进入 Komga';
      }
    }
    final atRoot = server.bridge && path.isEmpty;
    final rows = atRoot
        ? [for (final root in roots.keys) (name: root, directory: true)]
        : await server.storageList(path);
    if (generation != _generation || server.cacheScope != _scope) {
      throw '连接已变化，请刷新';
    }
    final keys = <String, String>{};
    final items = <StorageEntry>[];
    for (final row in rows) {
      final name = row.name;
      if (!row.directory && !name.toLowerCase().endsWith('.cbz')) continue;
      final label = atRoot ? roots[name] ?? name : name;
      keys[name] = naturalFileKey(label.toLowerCase());
      items.add((
        name: name,
        label: label,
        directory: row.directory,
        chapter: row.directory
            ? null
            : offlineChapterId(path.isEmpty ? name : '$path/$name'),
      ));
    }
    items.sort(
      (a, b) => a.directory != b.directory
          ? (a.directory ? -1 : 1)
          : keys[a.name]!.compareTo(keys[b.name]!),
    );
    _recent.remove(path);
    if (_recent.length >= 16) {
      final first = _recent.keys.firstWhere((e) => e.isNotEmpty);
      _recent.remove(first);
      filters.remove(first);
    }
    return _recent[path] = FolderListing(items, DateTime.now());
  }
}
