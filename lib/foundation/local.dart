import 'dart:convert';
import 'dart:isolate';

import 'package:flutter/widgets.dart' show ChangeNotifier;
import 'package:flutter_saf/flutter_saf.dart';
import 'package:path_provider/path_provider.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:venera/foundation/comic_source/comic_source.dart';
import 'package:venera/foundation/comic_type.dart';
import 'package:venera/foundation/favorites.dart';
import 'package:venera/foundation/log.dart';
import 'package:venera/network/download.dart';
import 'package:venera/network/offline_layout.dart';
import 'package:venera/network/library_offline.dart';
import 'package:venera/pages/reader/reader.dart';
import 'package:venera/utils/io.dart';

import 'app.dart';
import 'json_store.dart';
import 'history.dart';
import 'storage_path.dart';

class LocalComic with HistoryMixin implements Comic {
  @override
  final String id;

  @override
  final String title;

  @override
  final String subtitle;

  @override
  final List<String> tags;

  /// The name of the directory where the comic is stored
  final String directory;

  /// key: chapter id, value: chapter title
  ///
  /// chapter id is the name of the directory in `LocalManager.path/$directory`
  final ComicChapters? chapters;

  bool get hasChapters => chapters != null;

  /// relative path to the cover image
  @override
  final String cover;

  final ComicType comicType;

  final List<String> downloadedChapters;

  final DateTime createdAt;

  const LocalComic({
    required this.id,
    required this.title,
    required this.subtitle,
    required this.tags,
    required this.directory,
    required this.chapters,
    required this.cover,
    required this.comicType,
    required this.downloadedChapters,
    required this.createdAt,
  });

  LocalComic.fromRow(Row row)
    : id = row[0] as String,
      title = row[1] as String,
      subtitle = row[2] as String,
      tags = List.from(jsonDecode(row[3] as String)),
      directory = row[4] as String,
      chapters = ComicChapters.fromJsonOrNull(jsonDecode(row[5] as String)),
      cover = row[6] as String,
      comicType = ComicType(row[7] as int),
      downloadedChapters = List.from(jsonDecode(row[8] as String)),
      createdAt = DateTime.fromMillisecondsSinceEpoch(row[9] as int);

  File get coverFile => File(FilePath.join(baseDir, cover));

  bool get isLibraryCopy =>
      comicType == ComicType.local &&
      RegExp(r'^offline-[a-f0-9]{64}$').hasMatch(id);

  Future<File?> archiveFor(String base, String ep) async {
    if (isLibraryCopy) return OfflineLayout.lookup(base, id, ep);
    if (comicType == ComicType.local) return null;
    return OfflineLayout.lookup(
      base,
      offlineSeriesId('source-${comicType.value}', id),
      offlineChapterId(ep),
    );
  }

  String resolveDirectory(String root) =>
      !isLibraryCopy && (directory.contains('/') || directory.contains('\\'))
      ? directory
      : FilePath.join(root, directory);

  String get baseDir => resolveDirectory(LocalManager().path);

  @override
  String get description => "";

  @override
  String get sourceKey =>
      comicType == ComicType.local ? "local" : comicType.sourceKey;

  @override
  Map<String, dynamic> toJson() {
    return {
      "title": title,
      "cover": cover,
      "id": id,
      "subTitle": subtitle,
      "tags": tags,
      "description": description,
      "sourceKey": sourceKey,
      "chapters": chapters?.toJson(),
    };
  }

  @override
  int? get maxPage => null;

  void read() {
    var history = HistoryManager().find(id, comicType);
    int? firstDownloadedChapter;
    int? firstDownloadedChapterGroup;
    if (downloadedChapters.isNotEmpty && chapters != null) {
      final chapters = this.chapters!;
      if (chapters.isGrouped) {
        for (int i = 0; i < chapters.groupCount; i++) {
          var group = chapters.getGroupByIndex(i);
          var keys = group.keys.toList();
          for (int j = 0; j < keys.length; j++) {
            var chapterId = keys[j];
            if (downloadedChapters.contains(chapterId)) {
              firstDownloadedChapter = j + 1;
              firstDownloadedChapterGroup = i + 1;
              break;
            }
          }
        }
      } else {
        var keys = chapters.allChapters.keys;
        for (int i = 0; i < keys.length; i++) {
          if (downloadedChapters.contains(keys.elementAt(i))) {
            firstDownloadedChapter = i + 1;
            break;
          }
        }
      }
    }
    App.rootContext.to(
      () => Reader(
        type: comicType,
        cid: id,
        name: title,
        chapters: chapters,
        initialChapter: history?.ep ?? firstDownloadedChapter,
        initialPage: history?.page,
        initialChapterGroup: history?.group ?? firstDownloadedChapterGroup,
        history: history ?? History.fromModel(model: this, ep: 0, page: 0),
        author: subtitle,
        tags: tags,
      ),
    );
  }

  @override
  HistoryType get historyType => comicType;

  @override
  String? get subTitle => subtitle;

  @override
  String? get language => null;

  @override
  String? get favoriteId => null;

  @override
  double? get stars => null;
}

class LocalManager with ChangeNotifier {
  static LocalManager? _instance;

  LocalManager._();

  factory LocalManager() {
    return _instance ??= LocalManager._();
  }

  late Database _db;

  /// path to the directory where all the comics are stored
  late String path;

  Directory get directory => Directory(path);

  bool _switching = false;
  bool previousUnavailable = false;

  Future<void> _checkNoMedia() async {
    if (!App.isAndroid) return;
    try {
      final file = File(FilePath.join(path, '.nomedia'));
      if (!await file.exists()) await file.create();
    } catch (e) {
      Log.error('Storage', '无法隐藏相册缩略图：$e');
    }
  }

  Future<List<String>> cardPaths() async {
    final roots = await getExternalStorageDirectories() ?? [];
    return secondaryStorage(
      roots.map((e) => e.path).toList(),
      App.externalStoragePath,
    );
  }

  String? physicalPath(String value) {
    if (!App.isAndroid || !documentPath(value)) return value;
    final external = App.externalStoragePath;
    final primary = external?.split('/Android/data/').first;
    return documentMount(value, primary);
  }

  Future<void> checkWritable([Directory? selected]) async {
    if (_switching && selected == null) throw '正在切换存储目录，请稍后继续';
    final value = selected?.path ?? path;
    final target = selected == null || selected is! AndroidDirectory
        ? await _openDirectory(value)
        : selected;
    if (!await target.exists()) throw '目录不可访问，请检查 TF 卡或重新授权';
    if (target is AndroidDirectory) {
      // App-owned TF paths are ordinary files and use the full file/read-back
      // test below. Third-party SAF trees need their own directory operations.
      final probe = await target.createTemp('.venera-write-test-');
      try {
        if (!await probe.exists()) throw '目录写入后无法重新打开';
      } finally {
        await probe.delete();
      }
      return;
    }
    await checkStorage(target);
  }

  Future<Directory> _openDirectory(String value) async {
    if (!documentPath(value)) return Directory(value);
    final result = await AndroidDirectory.fromPath(value);
    if (result == null) {
      throw '系统未授予该目录权限，请重新选择或使用 TF 卡应用目录';
    }
    return result;
  }

  Future<String?> setNewPath(
    String newPath, {
    Directory? picked,
    bool create = false,
  }) async {
    if (_switching) return '正在切换存储目录';
    final tasks = downloadingTasks.where((t) => t is! NasTask).toList();
    if (tasks.any((t) => !t.isPaused)) return '请先暂停本地下载，再切换存储目录';
    _switching = true;
    previousUnavailable = false;
    final old = path;
    try {
      final dest = picked != null && picked.path == newPath
          ? picked
          : await _openDirectory(newPath);
      if (create && dest is! AndroidDirectory && !await dest.exists()) {
        await dest.create(recursive: true);
      }
      await checkWritable(dest);
      // Reopening by path proves this works for later downloads and restarts.
      final reopened = await _openDirectory(newPath);
      if (!await reopened.exists()) throw '目录写入后无法重新打开';

      final before = physicalPath(old) ?? old;
      final after = physicalPath(newPath) ?? newPath;
      final same = before == after;
      if (!same &&
          (after.startsWith('$before/') || before.startsWith('$after/'))) {
        throw '请勿选择原目录的父目录或子目录';
      }

      Directory? source;
      try {
        final opened = await _openDirectory(old);
        if (await opened.exists()) source = opened;
      } catch (e) {
        Log.error('Storage', '原目录暂不可用，旧文件未复制：$e');
      }
      final available = source != null;
      if (!same && source != null) {
        for (final task in tasks) {
          await task.waitForStorageIdle();
        }
        final folders = <String>{
          for (final row in _db.select('SELECT directory FROM comics'))
            if (safeRelativeStoragePath(row[0] as String)) row[0] as String,
          for (final task in tasks)
            if (relativeStoragePath(old, task.localFolder)
                case final String value)
              value,
        };
        await copyLocalFolders(source, reopened, folders);
      }

      if (tasks.any((t) => !t.isPaused)) throw '本地任务已开始，请暂停后重试';
      final save = File(FilePath.join(App.dataPath, 'local_path'));
      if (!same) await writeSnapshot(File('${save.path}.previous'), old);
      await writeSnapshot(save, newPath);
      path = newPath;
      previousUnavailable = !available && !same;
      for (final task in tasks) {
        task.changeStorage(old, newPath);
      }
      try {
        await saveCurrentDownloadingTasks();
      } catch (e, s) {
        // The selected path has already been committed. The queue will still
        // be repaired on its next save; report this without pretending the
        // directory switch itself failed.
        Log.error('Storage', '目录已切换，但保存下载队列失败：$e', s);
      }
      await _checkNoMedia();
      notifyListeners();
      return null;
    } catch (e, s) {
      Log.error('Storage', '切换存储目录失败：$e', s);
      return storageFailure(e);
    } finally {
      _switching = false;
    }
  }

  Future<String> findDefaultPath() async {
    if (App.isAndroid) {
      var external = await getExternalStorageDirectories();
      if (external != null && external.isNotEmpty) {
        return FilePath.join(external.first.path, 'local');
      } else {
        return FilePath.join(App.dataPath, 'local');
      }
    } else if (App.isIOS) {
      var oldPath = FilePath.join(App.dataPath, 'local');
      if (Directory(oldPath).existsSync() &&
          Directory(oldPath).listSync().isNotEmpty) {
        return oldPath;
      } else {
        var directory = await getApplicationDocumentsDirectory();
        return FilePath.join(directory.path, 'local');
      }
    } else {
      return FilePath.join(App.dataPath, 'local');
    }
  }

  Future<void> init() async {
    _db = sqlite3.open('${App.dataPath}/local.db');
    _db.execute('''
      CREATE TABLE IF NOT EXISTS comics (
        id TEXT NOT NULL,
        title TEXT NOT NULL,
        subtitle TEXT NOT NULL,
        tags TEXT NOT NULL,
        directory TEXT NOT NULL,
        chapters TEXT NOT NULL,
        cover TEXT NOT NULL,
        comic_type INTEGER NOT NULL,
        downloadedChapters TEXT NOT NULL,
        created_at INTEGER,
        PRIMARY KEY (id, comic_type)
      );
    ''');
    final saved = File(FilePath.join(App.dataPath, 'local_path'));
    final configured = await saved.exists() ? await saved.readAsString() : '';
    path = configured.isEmpty ? await findDefaultPath() : configured;
    try {
      if (!await directory.exists() && (configured.isEmpty || !App.isAndroid)) {
        await directory.create(recursive: true);
      }
      // A temporarily unmounted card must never change the selected path.
      if (await directory.exists() && !documentPath(path)) {
        await _checkNoMedia();
      }
    } catch (e, s) {
      Log.error('Storage', '本地目录暂不可用：$e', s);
    }
    clearOfflineCache(App.cachePath, expiredOnly: true).catchError((Object e) {
      Log.error('LocalManager', '清理离线阅读缓存失败：$e');
    });
    await ComicSourceManager().ensureInit();
    restoreDownloadingTasks();
  }

  String findValidId(ComicType type) {
    final res = _db.select(
      '''
      SELECT id FROM comics WHERE comic_type = ?
      ORDER BY CAST(id AS INTEGER) DESC
      LIMIT 1;
      ''',
      [type.value],
    );
    if (res.isEmpty) {
      return '1';
    }
    return ((int.tryParse(res.first[0].toString()) ?? 0) + 1).toString();
  }

  Future<void> add(LocalComic comic, [String? id]) async {
    var old = find(id ?? comic.id, comic.comicType);
    final downloaded = {
      ...comic.downloadedChapters,
      ...?old?.downloadedChapters,
    }.toList();
    _db.execute(
      'INSERT OR REPLACE INTO comics VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?);',
      [
        id ?? comic.id,
        comic.title,
        comic.subtitle,
        jsonEncode(comic.tags),
        comic.directory,
        jsonEncode(comic.chapters),
        comic.cover,
        comic.comicType.value,
        jsonEncode(downloaded),
        comic.createdAt.millisecondsSinceEpoch,
      ],
    );
    notifyListeners();
  }

  void remove(String id, ComicType comicType) async {
    _db.execute('DELETE FROM comics WHERE id = ? AND comic_type = ?;', [
      id,
      comicType.value,
    ]);
    notifyListeners();
  }

  void removeComic(LocalComic comic) {
    remove(comic.id, comic.comicType);
    notifyListeners();
  }

  List<LocalComic> getComics(LocalSortType sortType) {
    var res = _db.select('''
      SELECT * FROM comics
      ORDER BY
        ${sortType.value == 'name' ? 'title' : 'created_at'}
        ${sortType.value == 'time_asc' ? 'ASC' : 'DESC'}
      ;
    ''');
    return res.map((row) => LocalComic.fromRow(row)).toList();
  }

  LocalComic? find(String id, ComicType comicType) {
    final res = _db.select(
      'SELECT * FROM comics WHERE id = ? AND comic_type = ?;',
      [id, comicType.value],
    );
    if (res.isEmpty) {
      return null;
    }
    return LocalComic.fromRow(res.first);
  }

  @override
  void dispose() {
    super.dispose();
    _db.dispose();
  }

  List<LocalComic> getRecent() {
    final res = _db.select('''
      SELECT * FROM comics
      ORDER BY created_at DESC
      LIMIT 20;
    ''');
    return res.map((row) => LocalComic.fromRow(row)).toList();
  }

  int get count {
    final res = _db.select('''
      SELECT COUNT(*) FROM comics;
    ''');
    return res.first[0] as int;
  }

  LocalComic? findByName(String name) {
    final res = _db.select(
      '''
      SELECT * FROM comics
      WHERE title = ? OR directory = ?;
    ''',
      [name, name],
    );
    if (res.isEmpty) {
      return null;
    }
    return LocalComic.fromRow(res.first);
  }

  List<LocalComic> search(String keyword) {
    final res = _db.select(
      '''
      SELECT * FROM comics
      WHERE title LIKE ? OR tags LIKE ? OR subtitle LIKE ?
      ORDER BY created_at DESC;
    ''',
      ['%$keyword%', '%$keyword%', '%$keyword%'],
    );
    return res.map((row) => LocalComic.fromRow(row)).toList();
  }

  Future<List<String>> getImages(String id, ComicType type, Object ep) async {
    if (ep is! String && ep is! int) {
      throw "Invalid ep";
    }
    var comic = find(id, type) ?? (throw "Comic Not Found");
    var directory = Directory(comic.baseDir);
    var cid = !comic.hasChapters
        ? ''
        : ep is int
        ? comic.chapters!.ids.elementAt(ep - 1)
        : (ep as String);
    final archive = await comic.archiveFor(comic.baseDir, cid);
    if (archive != null) {
      final pages = await offlineImages(archive, App.cachePath);
      return pages.map((f) => 'file://${f.path}').toList();
    }
    if (comic.hasChapters) {
      cid = getChapterDirectoryName(cid);
      directory = Directory(FilePath.join(directory.path, cid));
    }
    var files = <File>[];
    await for (var entity in directory.list()) {
      if (entity is File) {
        // Do not exclude comic.cover, since it may be the first page of the chapter.
        // A file with name starting with 'cover.' is not a comic page.
        if (entity.name.startsWith('cover.')) {
          continue;
        }
        //Hidden file in some file system
        if (entity.name.startsWith('.')) {
          continue;
        }
        files.add(entity);
      }
    }
    files.sort((a, b) {
      var ai = int.tryParse(a.name.split('.').first);
      var bi = int.tryParse(b.name.split('.').first);
      if (ai != null && bi != null) {
        return ai.compareTo(bi);
      }
      return a.name.compareTo(b.name);
    });
    return files.map((e) => "file://${e.path}").toList();
  }

  bool isDownloaded(
    String id,
    ComicType type, [
    int? ep,
    ComicChapters? chapters,
  ]) {
    var comic = find(id, type);
    if (comic == null) return false;
    if (comic.chapters == null || ep == null) return true;
    if (chapters != null) {
      if (comic.chapters?.length != chapters.length) {
        // update
        add(
          LocalComic(
            id: comic.id,
            title: comic.title,
            subtitle: comic.subtitle,
            tags: comic.tags,
            directory: comic.directory,
            chapters: chapters,
            cover: comic.cover,
            comicType: comic.comicType,
            downloadedChapters: comic.downloadedChapters,
            createdAt: comic.createdAt,
          ),
        );
      }
    }
    return comic.downloadedChapters.contains(
      (chapters ?? comic.chapters)!.ids.elementAtOrNull(ep - 1),
    );
  }

  List<DownloadTask> downloadingTasks = [];

  bool isDownloading(String id, ComicType type) {
    return downloadingTasks.any(
      (element) => element.id == id && element.comicType == type,
    );
  }

  Future<Directory> findValidDirectory(
    String id,
    ComicType type,
    String name,
  ) async {
    var comic = find(id, type);
    if (comic != null) {
      return Directory(FilePath.join(path, comic.directory));
    }
    const comicDirectoryMaxLength = 80;
    if (name.length > comicDirectoryMaxLength) {
      name = name.substring(0, comicDirectoryMaxLength);
    }
    var dir = findValidDirectoryName(path, name);
    return Directory(FilePath.join(path, dir)).create().then((value) => value);
  }

  void completeTask(DownloadTask task) {
    if (task is! NasTask && task is! LibraryDownloadTask) {
      add(task.toLocalComic());
    }
    downloadingTasks.remove(task);
    notifyListeners();
    saveCurrentDownloadingTasks();
    downloadingTasks.firstOrNull?.resume();
  }

  void removeTask(DownloadTask task) {
    downloadingTasks.remove(task);
    notifyListeners();
    saveCurrentDownloadingTasks();
  }

  void moveToFirst(DownloadTask task) {
    if (downloadingTasks.first != task) {
      var shouldResume = !downloadingTasks.first.isPaused;
      downloadingTasks.first.pause();
      downloadingTasks.remove(task);
      downloadingTasks.insert(0, task);
      notifyListeners();
      saveCurrentDownloadingTasks();
      if (shouldResume) {
        downloadingTasks.first.resume();
      }
    }
  }

  Future<void> _saveQueue = Future.value();
  Future<void> saveCurrentDownloadingTasks() {
    var tasks = downloadingTasks.map((e) => e.toJson()).toList();
    return _saveQueue = _saveQueue.catchError((_) {}).then((_) async {
      final target = FilePath.join(App.dataPath, 'downloading_tasks.json');
      final tmp = File('$target.tmp');
      await tmp.writeAsString(jsonEncode(tasks), flush: true);
      await tmp.rename(target);
    });
  }

  void restoreDownloadingTasks() {
    var file = File(FilePath.join(App.dataPath, 'downloading_tasks.json'));
    if (file.existsSync()) {
      try {
        var tasks = jsonDecode(file.readAsStringSync());
        for (var e in tasks) {
          var task = DownloadTask.fromJson(e);
          if (task != null) {
            downloadingTasks.add(task);
          }
        }
      } catch (e) {
        file.delete();
        Log.error("LocalManager", "Failed to restore downloading tasks: $e");
      }
    }
  }

  void addTask(DownloadTask task) {
    downloadingTasks.add(task);
    notifyListeners();
    saveCurrentDownloadingTasks();
    downloadingTasks.first.resume();
  }

  void _removeLibraryFiles(LocalComic c) {
    OfflineLayout.removeSeries(
      c.baseDir,
      c.id,
      c.downloadedChapters,
      c.cover,
    ).catchError((Object e) {
      Log.error('LocalManager', '无法清理离线文件：$e');
    });
  }

  void deleteComic(LocalComic c, [bool removeFileOnDisk = true]) {
    if (removeFileOnDisk && c.isLibraryCopy) {
      _removeLibraryFiles(c);
    } else if (removeFileOnDisk) {
      var dir = Directory(FilePath.join(path, c.directory));
      dir.deleteIgnoreError(recursive: true);
    }
    // Deleting a local comic means that it's no longer available, thus both favorite and history should be deleted.
    if (c.comicType == ComicType.local) {
      if (HistoryManager().find(c.id, c.comicType) != null) {
        HistoryManager().remove(c.id, c.comicType);
      }
      var folders = LocalFavoritesManager().find(c.id, c.comicType);
      for (var f in folders) {
        LocalFavoritesManager().deleteComicWithId(f, c.id, c.comicType);
      }
    }
    remove(c.id, c.comicType);
    notifyListeners();
  }

  /// Offline books are a compact list, so insertion or removal before the
  /// current book must preserve reading position using its stable chapter ID.
  void remapOfflineHistory(
    String id,
    List<String> previous,
    List<String> next,
  ) {
    if (previous.isEmpty || next.isEmpty) return;
    final history = HistoryManager().find(id, ComicType.local);
    if (history == null) return;
    final positions = {for (final (i, key) in next.indexed) key: i + 1};
    int remap(int i) =>
        i > 0 && i <= previous.length ? positions[previous[i - 1]] ?? 0 : 0;
    final ep = remap(history.ep);
    if (ep == 0) history.page = 1;
    history.ep = ep.clamp(1, next.length);
    history.readEpisode = history.readEpisode
        .map((e) => remap(int.tryParse(e) ?? 0))
        .where((n) => n > 0)
        .map((n) => '$n')
        .toSet();
    HistoryManager().addHistory(history);
  }

  Future<void> deleteComicChapters(LocalComic c, List<String> chapters) async {
    if (chapters.isEmpty) {
      return;
    }
    var newDownloadedChapters = c.downloadedChapters
        .where((e) => !chapters.contains(e))
        .toList();
    if (c.comicType == ComicType.local &&
        c.id.startsWith('offline-') &&
        c.chapters != null) {
      if (newDownloadedChapters.isEmpty) {
        deleteComic(c);
        return;
      }
      final previous = c.chapters!.allChapters;
      final keep = newDownloadedChapters.toSet();
      final next = Map<String, String>.from(previous)
        ..removeWhere((key, value) => !keep.contains(key));
      _db.execute(
        'UPDATE comics SET downloadedChapters = ?, chapters = ? WHERE id = ? AND comic_type = ?;',
        [
          jsonEncode(next.keys.toList()),
          jsonEncode(ComicChapters(next)),
          c.id,
          c.comicType.value,
        ],
      );
      remapOfflineHistory(c.id, previous.keys.toList(), next.keys.toList());
    } else if (newDownloadedChapters.isNotEmpty) {
      _db.execute(
        'UPDATE comics SET downloadedChapters = ? WHERE id = ? AND comic_type = ?;',
        [jsonEncode(newDownloadedChapters), c.id, c.comicType.value],
      );
    } else {
      _db.execute('DELETE FROM comics WHERE id = ? AND comic_type = ?;', [
        c.id,
        c.comicType.value,
      ]);
    }
    var shouldRemovedDirs = <Directory>[];
    for (var chapter in chapters) {
      if (c.isLibraryCopy || c.comicType != ComicType.local) {
        if (!c.downloadedChapters.contains(chapter)) continue;
        try {
          final file = await c.archiveFor(c.baseDir, chapter);
          if (file != null) {
            await file.deleteIgnoreError();
            continue;
          }
        } catch (e) {
          Log.error('LocalManager', '无法清理离线章节：$e');
          continue;
        }
      }
      var dir = Directory(
        FilePath.join(c.baseDir, getChapterDirectoryName(chapter)),
      );
      if (dir.existsSync()) {
        shouldRemovedDirs.add(dir);
      }
    }
    if (shouldRemovedDirs.isNotEmpty) {
      _deleteDirectories(shouldRemovedDirs);
    }
    notifyListeners();
  }

  void batchDeleteComics(
    List<LocalComic> comics, [
    bool removeFileOnDisk = true,
    bool removeFavoriteAndHistory = true,
  ]) {
    if (comics.isEmpty) {
      return;
    }

    var shouldRemovedDirs = <Directory>[];
    _db.execute('BEGIN TRANSACTION;');
    try {
      for (var c in comics) {
        if (removeFileOnDisk && !c.isLibraryCopy) {
          var dir = Directory(FilePath.join(path, c.directory));
          if (dir.existsSync()) {
            shouldRemovedDirs.add(dir);
          }
        }
        _db.execute('DELETE FROM comics WHERE id = ? AND comic_type = ?;', [
          c.id,
          c.comicType.value,
        ]);
      }
    } catch (e, s) {
      Log.error("LocalManager", "Failed to batch delete comics: $e", s);
      _db.execute('ROLLBACK;');
      return;
    }
    _db.execute('COMMIT;');

    var comicIDs = comics.map((e) => ComicID(e.comicType, e.id)).toList();

    if (removeFavoriteAndHistory) {
      LocalFavoritesManager().batchDeleteComicsInAllFolders(comicIDs);
      HistoryManager().batchDeleteHistories(comicIDs);
    }

    notifyListeners();

    if (removeFileOnDisk) {
      for (final c in comics.where((c) => c.isLibraryCopy)) {
        _removeLibraryFiles(c);
      }
      _deleteDirectories(shouldRemovedDirs);
    }
  }

  /// Deletes the directories in a separate isolate to avoid blocking the UI thread.
  static void _deleteDirectories(List<Directory> directories) {
    Isolate.run(() async {
      await SAFTaskWorker().init();
      for (var dir in directories) {
        try {
          if (dir.existsSync()) {
            await dir.delete(recursive: true);
          }
        } catch (e) {
          continue;
        }
      }
    });
  }

  static String getChapterDirectoryName(String name) {
    var builder = StringBuffer();
    for (var i = 0; i < name.length; i++) {
      var char = name[i];
      if (char == '/' ||
          char == '\\' ||
          char == ':' ||
          char == '*' ||
          char == '?' ||
          char == '"' ||
          char == '<' ||
          char == '>' ||
          char == '|') {
        builder.write('_');
      } else {
        builder.write(char);
      }
    }
    return builder.toString();
  }
}

enum LocalSortType {
  name("name"),
  timeAsc("time_asc"),
  timeDesc("time_desc");

  final String value;

  const LocalSortType(this.value);

  static LocalSortType fromString(String value) {
    for (var type in values) {
      if (type.value == value) {
        return type;
      }
    }
    return name;
  }
}
