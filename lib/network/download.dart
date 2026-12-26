import 'cbz_stream.dart';
import 'chapter_preflight.dart';
import 'source_failure.dart';
import 'bridge_transfer.dart';
import 'library_offline.dart';
import 'library_models.dart';
import 'original_archive.dart';
import 'offline_layout.dart';
import 'storage_mapping.dart';
import 'nas_paths.dart';
import 'dart:convert';
import 'package:crypto/crypto.dart';
import 'package:flutter_qjs/flutter_qjs.dart' show JSInvokable;
import 'package:venera/foundation/consts.dart';
import 'nas.dart';
import 'dart:async';
import 'dart:isolate';

import 'package:flutter/widgets.dart' show ChangeNotifier;
import 'package:flutter_saf/flutter_saf.dart';
import 'package:venera/foundation/app.dart';
import 'package:venera/foundation/appdata.dart';
import 'package:venera/foundation/comic_source/comic_source.dart';
import 'package:venera/foundation/comic_type.dart';
import 'package:venera/foundation/local.dart';
import 'package:venera/foundation/log.dart';
import 'package:venera/foundation/res.dart';
import 'package:venera/network/images.dart';
import 'package:venera/utils/ext.dart';
import 'package:venera/utils/file_type.dart';
import 'package:venera/utils/io.dart';
import 'package:zip_flutter/zip_flutter.dart';

import 'file_downloader.dart';

part 'nas_task.dart';
part 'library_download_task.dart';

abstract class DownloadTask with ChangeNotifier {
  /// 0-1
  double get progress;

  bool get isError;

  bool get isPaused;

  /// bytes per second
  int get speed;

  void cancel();

  void pause();

  void resume();

  String get title;

  String? get cover;

  String get message;

  /// root path for the comic. If null, the task is not scheduled.
  String? path;

  /// convert current state to json, which can be used to restore the task
  Map<String, dynamic> toJson();

  LocalComic toLocalComic();

  String get id;

  ComicType get comicType;

  static DownloadTask? fromJson(Map<String, dynamic> json) {
    switch (json["type"]) {
      case "LibraryDownloadTask":
        return LibraryDownloadTask.restore(json);
      case "NasTask":
        return NasTask.restore(json);
      case "ImagesDownloadTask":
        return ImagesDownloadTask.fromJson(json);
      default:
        return null;
    }
  }

  @override
  bool operator ==(Object other) {
    return other is DownloadTask &&
        other.id == id &&
        other.comicType == comicType;
  }

  @override
  int get hashCode => Object.hash(id, comicType);
}

class ImagesDownloadTask extends DownloadTask with _TransferSpeedMixin {
  final ComicSource source;

  final String comicId;

  /// comic details. If null, the comic details will be fetched from the source.
  ComicDetails? comic;

  /// chapters to download. If null, all chapters will be downloaded.
  final List<String>? chapters;

  @override
  String get id => comicId;

  @override
  ComicType get comicType => ComicType(source.key.hashCode);

  String? comicTitle;

  // Persist the layout choice so pre-upgrade queues keep their existing
  // zero-based image files and saved page offsets.
  bool _archives = true;
  String get _owner => offlineSeriesId('source-${comicType.value}', comicId);
  Directory _stage(String ep) => Directory(
    FilePath.join(App.dataPath, 'source-staging', _owner, offlineChapterId(ep)),
  );

  ImagesDownloadTask({
    required this.source,
    required this.comicId,
    this.comic,
    this.chapters,
    this.comicTitle,
  });

  Future<void>? _cancellation;
  Future<void> _worker = Future.value();
  final _writes = <Future<void>>{};

  Future<void> _writePage(File file, List<int> bytes) async {
    final write = file.writeAsBytes(bytes).then<void>((_) {});
    _writes.add(write);
    try {
      await write;
    } finally {
      _writes.remove(write);
    }
  }

  @override
  void cancel() {
    cancelAndWait().catchError((Object error) {
      _setError('清理失败，请重试 · $error');
    });
  }

  Future<void> cancelAndWait() =>
      _cancellation ??= _discard().catchError((Object error) {
        _cancellation = null;
        throw error;
      });

  Future<void> _discard() async {
    final wasRunning = !isPaused;
    pause();
    final manager = LocalManager();
    await _worker.catchError((Object _) {});
    for (final task in tasks.values) {
      if (!task.isComplete) task.cancel();
    }
    await Future.wait(_writes.toList()).catchError((Object _) => <void>[]);
    final local = manager.find(id, comicType);
    if (_archives) {
      final episodes = _images?.keys.toSet() ?? <String>{};
      final keys = episodes.map(offlineChapterId).toSet();
      for (final ep in episodes) {
        await _stage(ep).deleteIgnoreError(recursive: true);
      }
      if (path != null) {
        if (local == null) {
          final coverName = (_cover ?? '').split('/').last;
          await OfflineLayout.removeSeries(
            path!,
            _owner,
            keys.toList(),
            coverName,
            onlySelected: true,
          );
        } else {
          await OfflineLayout.discardUnpublished(
            path!,
            _owner,
            keys,
            local.downloadedChapters.map(offlineChapterId).toSet(),
          );
        }
      }
    } else if (path != null) {
      if (local == null) {
        await Directory(path!).deleteIgnoreError(recursive: true);
      } else {
        for (final chapter in chapters ?? <String>[]) {
          if (local.downloadedChapters.contains(chapter)) continue;
          final dir = Directory(
            FilePath.join(path!, LocalManager.getChapterDirectoryName(chapter)),
          );
          if (await dir.exists()) await dir.delete(recursive: true);
        }
      }
    }
    final first = identical(manager.downloadingTasks.firstOrNull, this);
    manager.removeTask(this);
    if (first && wasRunning) manager.downloadingTasks.firstOrNull?.resume();
  }

  @override
  String? get cover => _cover ?? comic?.cover;

  @override
  String get message => _message;

  @override
  void pause() {
    if (isPaused) {
      return;
    }
    _isRunning = false;
    _message = "Paused";
    _currentSpeed = 0;
    var shouldMove = <int>[];
    for (var entry in tasks.entries) {
      if (!entry.value.isComplete) {
        entry.value.cancel();
        shouldMove.add(entry.key);
      }
    }
    for (var i in shouldMove) {
      tasks.remove(i);
    }
    stopRecorder();
    notifyListeners();
  }

  @override
  double get progress => _totalCount == 0 ? 0 : _downloadedCount / _totalCount;

  bool _isRunning = false;

  bool _isError = false;

  String _message = "Fetching comic info...";

  String? _cover;

  /// All images to download, key is chapter name
  Map<String, List<String>>? _images;

  /// Downloaded image count
  int _downloadedCount = 0;

  /// Total image count
  int _totalCount = 0;

  /// Current downloading image index
  int _index = 0;

  /// Current downloading chapter, index of [_images]
  int _chapter = 0;

  var tasks = <int, _ImageDownloadWrapper>{};

  int get _maxConcurrentTasks =>
      downloadThreadCount(appdata.settings["downloadThreads"]);

  void _scheduleTasks() {
    if (!_isRunning || _images == null || _chapter >= _images!.length) return;
    var images = _images![_images!.keys.elementAt(_chapter)]!;
    var downloading = 0;
    for (var i = _index; i < images.length; i++) {
      if (downloading >= _maxConcurrentTasks) {
        return;
      }
      if (tasks[i] != null) {
        if (!tasks[i]!.isComplete) {
          downloading++;
        }
        if (tasks[i]!.error == null) {
          continue;
        }
      }
      Directory saveTo;
      if (_archives) {
        saveTo = _stage(_images!.keys.elementAt(_chapter));
      } else if (comic!.chapters != null) {
        saveTo = Directory(
          FilePath.join(
            path!,
            LocalManager.getChapterDirectoryName(
              _images!.keys.elementAt(_chapter),
            ),
          ),
        );
        if (!saveTo.existsSync()) {
          saveTo.createSync(recursive: true);
        }
      } else {
        saveTo = Directory(path!);
      }
      var task = _ImageDownloadWrapper(
        this,
        _images!.keys.elementAt(_chapter),
        images[i],
        saveTo,
        i,
      );
      tasks[i] = task;
      task.wait().then((task) {
        if (task.isComplete) {
          _scheduleTasks();
        }
      });
      downloading++;
    }
  }

  // A quick pause/resume may overlap a paid request for a page list.
  // Keep one download loop alive until that request settles.
  bool _inFlight = false;

  @override
  void resume() async {
    if (_isRunning || _cancellation != null) return;
    _isError = false;
    _message = "Resuming...";
    _isRunning = true;
    notifyListeners();
    runRecorder();
    if (_inFlight) return;
    _inFlight = true;
    try {
      _worker = _download();
      await _worker;
    } catch (e) {
      if (_isRunning) _setError(e.toString());
    } finally {
      _inFlight = false;
    }
  }

  Future<void> _download() async {
    if (comic == null) {
      _message = "Fetching comic info...";
      notifyListeners();
      var res = await _runWithRetry(() async {
        var r = await source.loadComicInfo!(comicId);
        if (r.error) {
          throw r.errorMessage!;
        } else {
          return r.data;
        }
      });
      if (!_isRunning) {
        return;
      }
      if (res.error) {
        _setError("Error: ${res.errorMessage}");
        return;
      } else {
        comic = res.data;
      }
    }

    if (path == null) {
      try {
        var dir = await LocalManager().findValidDirectory(
          comicId,
          comicType,
          _archives
              ? seriesFolder(source.key, comicId, comic!.title)
              : comic!.title,
        );
        if (!(await dir.exists())) {
          await dir.create();
        }
        path = dir.path;
      } catch (e, s) {
        Log.error("Download", e.toString(), s);
        _setError("Error: $e");
        return;
      }
    }

    await LocalManager().saveCurrentDownloadingTasks();

    if (_cover == null) {
      _message = "Downloading cover...";
      notifyListeners();
      var res = await _runWithRetry(() async {
        Uint8List? data;
        await for (var progress in ImageDownloader.loadThumbnail(
          comic!.cover,
          source.key,
        )) {
          if (progress.imageBytes != null) {
            data = progress.imageBytes;
          }
        }
        if (data == null) {
          throw "Failed to download cover";
        }
        var fileType = detectFileType(data);
        var file = File(FilePath.join(path!, "cover${fileType.ext}"));
        file.writeAsBytesSync(data);
        return "file://${file.path}";
      });
      if (res.error) {
        Log.error("Download", res.errorMessage!);
        _setError("Error: ${res.errorMessage}");
        return;
      } else {
        _cover = res.data;
        notifyListeners();
      }
      await LocalManager().saveCurrentDownloadingTasks();
    }

    final already = LocalManager().find(comicId, comicType);
    final present = already?.downloadedChapters.toSet() ?? <String>{};
    final all = comic!.chapters?.allChapters.keys ?? const [''];
    final plan = chapters?.toSet();
    final wanted = all
        .where(
          (ep) => (plan == null || plan.contains(ep)) && !present.contains(ep),
        )
        .toList();
    if (wanted.isEmpty || (comic!.chapters == null && already != null)) {
      stopRecorder();
      LocalManager().removeTask(this);
      LocalManager().downloadingTasks.firstOrNull?.resume();
      return;
    }
    _images ??= {};
    final layout = _archives
        ? await OfflineLayout.source(Directory(path!), _owner)
        : null;
    final titles = comic!.chapters?.allChapters;
    final ordinals = {for (final e in all.indexed) e.$2: e.$1 + 1};
    // Fetch a single chapter only when its download is about to start.
    // Never automatically retry requests that can consume chapter quota.
    while (_chapter < wanted.length) {
      if (!_isRunning) return;
      final ep = wanted[_chapter];
      final ordinal = ordinals[ep]!;
      final chapterTitle = titles?[ep] ?? comic!.title;
      final output = await layout?.target(
        offlineChapterId(ep),
        chapterStem(source.key, ordinal, chapterTitle),
        prepared: true,
      );
      if (output != null) {
        if (await chapterPacked(
          output,
          pages: _images![ep]?.length,
          cacheRoot: App.cachePath,
        )) {
          _images!.putIfAbsent(ep, () => []);
          _index = 0;
          _chapter++;
          await _stage(ep).deleteIgnoreError(recursive: true);
          await LocalManager().saveCurrentDownloadingTasks();
          continue;
        }
        final stage = _stage(ep);
        if (!await stage.exists()) {
          await stage.create(recursive: true);
          _index = 0;
        }
      }
      if (!_isRunning) return;
      if (!_images!.containsKey(ep)) {
        _message = '正在获取章节 · ${_chapter + 1}/${wanted.length}';
        notifyListeners();
        try {
          final result = await source.loadComicPages!(
            comicId,
            comic!.chapters == null ? null : ep,
          );
          if (result.error || result.data.isEmpty) {
            throw result.errorMessage ?? '章节没有图片';
          }
          _images![ep] = result.data;
          _totalCount += result.data.length;
          await LocalManager().saveCurrentDownloadingTasks();
          if (!_isRunning) return;
        } catch (e) {
          if (_isRunning) _setError(e.toString());
          return;
        }
      }
      final images = _images![ep]!;
      tasks.clear();
      while (_index < images.length) {
        if (!_isRunning) return;
        _scheduleTasks();
        var task = tasks[_index]!;
        await task.wait();
        if (isPaused) return;
        if (task.isCancelled) continue;
        if (task.error != null) {
          Log.error("Download", task.error.toString());
          _setError("Error: ${task.error}");
          return;
        }
        _index++;
        _downloadedCount++;
        _message = "$_downloadedCount/$_totalCount";
        await LocalManager().saveCurrentDownloadingTasks();
      }
      if (output != null) {
        if (!_isRunning) return;
        _message = '正在保存 ${output.name}';
        notifyListeners();
        await saveOfflineArchive(
          _stage(ep),
          output,
          images.length,
          info: (series: comic!.title, chapter: chapterTitle, number: ordinal),
        );
        await _stage(ep).deleteIgnoreError(recursive: true);
      }
      _index = 0;
      _chapter++;
      await LocalManager().saveCurrentDownloadingTasks();
    }

    if (!_isRunning) return;
    LocalManager().completeTask(this);
    stopRecorder();
  }

  @override
  void onNextSecond(Timer t) {
    notifyListeners();
    super.onNextSecond(t);
  }

  void _setError(String message) {
    _isRunning = false;
    _isError = true;
    _message = message;
    notifyListeners();
    stopRecorder();
  }

  @override
  int get speed => currentSpeed;

  @override
  String get title => comic?.title ?? comicTitle ?? "Loading...";

  @override
  Map<String, dynamic> toJson() {
    return {
      "type": "ImagesDownloadTask",
      "archives": _archives,
      "source": source.key,
      "comicId": comicId,
      "comic": comic?.toJson(),
      "chapters": chapters,
      "path": path,
      "cover": _cover,
      "images": _images,
      "downloadedCount": _downloadedCount,
      "totalCount": _totalCount,
      "index": _index,
      "chapter": _chapter,
    };
  }

  static ImagesDownloadTask? fromJson(Map<String, dynamic> json) {
    if (json["type"] != "ImagesDownloadTask") {
      return null;
    }

    Map<String, List<String>>? images;
    if (json["images"] != null) {
      images = {};
      for (var entry in json["images"].entries) {
        images[entry.key] = List<String>.from(entry.value);
      }
    }

    final source = ComicSource.find(json["source"]);
    if (source == null) return null;
    return ImagesDownloadTask(
        source: source,
        comicId: json["comicId"],
        comic: json["comic"] == null
            ? null
            : ComicDetails.fromJson(json["comic"]),
        chapters: ListOrNull.from(json["chapters"]),
      )
      .._archives = json["archives"] == true
      ..path = json["path"]
      .._cover = json["cover"]
      .._images = images
      .._downloadedCount = json["downloadedCount"]
      .._totalCount = json["totalCount"]
      .._index = json["index"]
      .._chapter = json["chapter"];
  }

  @override
  bool get isError => _isError;

  @override
  bool get isPaused => !_isRunning;

  @override
  LocalComic toLocalComic() {
    return LocalComic(
      id: comic!.id,
      title: title,
      subtitle: comic!.subTitle ?? '',
      tags: comic!.tags.entries.expand((e) {
        return e.value.map((v) => "${e.key}:$v");
      }).toList(),
      directory: Directory(path!).name,
      chapters: comic!.chapters,
      cover: File(_cover!.split("file://").last).name,
      comicType: ComicType(source.key.hashCode),
      downloadedChapters: _images!.keys.where((ep) => ep.isNotEmpty).toList(),
      createdAt: DateTime.now(),
    );
  }

  @override
  bool operator ==(Object other) {
    if (other is ImagesDownloadTask) {
      return other.comicId == comicId && other.source.key == source.key;
    }
    return false;
  }

  @override
  int get hashCode => Object.hash(comicId, source.key);
}

Future<Res<T>> _runWithRetry<T>(
  Future<T> Function() task, {
  int retry = 3,
}) async {
  for (var i = 0; i < retry; i++) {
    try {
      return Res(await task());
    } catch (e) {
      if (i == retry - 1) {
        return Res.error(e.toString());
      }
      await Future.delayed(Duration(seconds: i + 1));
    }
  }
  throw UnimplementedError();
}

class _ImageDownloadWrapper {
  final ImagesDownloadTask task;

  final String chapter;

  final int index;

  final String image;

  final Directory saveTo;

  _ImageDownloadWrapper(
    this.task,
    this.chapter,
    this.image,
    this.saveTo,
    this.index,
  ) {
    start();
  }

  bool isComplete = false;

  String? error;

  bool isCancelled = false;

  void cancel() {
    isCancelled = true;
    for (final c in completers) {
      if (!c.isCompleted) c.complete(this);
    }
    completers.clear();
  }

  var completers = <Completer<_ImageDownloadWrapper>>[];

  var retry = 3;

  void start() async {
    int lastBytes = 0;
    try {
      await for (var p in ImageDownloader.loadComicImageUnwrapped(
        image,
        task.source.key,
        task.comicId,
        chapter,
      )) {
        if (isCancelled) {
          return;
        }
        task.onData(p.currentBytes - lastBytes);
        lastBytes = p.currentBytes;
        if (p.imageBytes != null) {
          var fileType = detectFileType(p.imageBytes!);
          if (task._archives &&
              (!fileType.mime.startsWith('image/') ||
                  p.imageBytes!.length > 48 * 1024 * 1024)) {
            throw '章节图片无效或超过 48 MiB';
          }
          final page = task._archives ? index + 1 : index;
          var file = saveTo.joinFile("$page${fileType.ext}");
          await task._writePage(file, p.imageBytes!);
          if (isCancelled) return;
          isComplete = true;
          for (var c in completers) {
            c.complete(this);
          }
          completers.clear();
        }
      }
    } catch (e, s) {
      if (isCancelled) {
        return;
      }
      Log.error("Download", e.toString(), s);
      retry--;
      if (retry > 0) {
        start();
        return;
      }
      error = e.toString();
      for (var c in completers) {
        if (!c.isCompleted) {
          c.complete(this);
        }
      }
    }
  }

  Future<_ImageDownloadWrapper> wait() {
    if (isComplete || isCancelled || error != null) {
      return Future.value(this);
    }
    var c = Completer<_ImageDownloadWrapper>();
    completers.add(c);
    return c.future;
  }
}

abstract mixin class _TransferSpeedMixin {
  int _bytesSinceLastSecond = 0;

  int _currentSpeed = 0;

  int get currentSpeed => _currentSpeed;

  Timer? timer;

  void onData(int length) {
    if (timer == null) return;
    if (length < 0) {
      return;
    }
    _bytesSinceLastSecond += length;
  }

  void onNextSecond(Timer t) {
    _currentSpeed = _bytesSinceLastSecond;
    _bytesSinceLastSecond = 0;
  }

  void runRecorder() {
    if (timer != null) {
      timer!.cancel();
    }
    _bytesSinceLastSecond = 0;
    timer = Timer.periodic(const Duration(seconds: 1), onNextSecond);
  }

  void stopRecorder() {
    timer?.cancel();
    timer = null;
    _currentSpeed = 0;
    _bytesSinceLastSecond = 0;
  }
}

class ArchiveDownloadTask extends DownloadTask {
  final String archiveUrl;

  final ComicDetails comic;

  late ComicSource source;

  /// Download comic by archive url
  ///
  /// Currently only support zip file and comics without chapters
  ArchiveDownloadTask(this.archiveUrl, this.comic) {
    source = ComicSource.find(comic.sourceKey)!;
  }

  FileDownloader? _downloader;

  String _message = "Fetching comic info...";

  bool _isRunning = false;

  bool _isError = false;

  void _setError(String message) {
    _isRunning = false;
    _isError = true;
    _message = message;
    notifyListeners();
    Log.error("Download", message);
  }

  @override
  void cancel() async {
    _isRunning = false;
    await _downloader?.stop();
    if (path != null) {
      Directory(path!).deleteIgnoreError(recursive: true);
    }
    path = null;
    LocalManager().removeTask(this);
  }

  @override
  ComicType get comicType => ComicType(source.key.hashCode);

  @override
  String? get cover => comic.cover;

  @override
  String get id => comic.id;

  @override
  bool get isError => _isError;

  @override
  bool get isPaused => !_isRunning;

  @override
  String get message => _message;

  int _currentBytes = 0;

  int _expectedBytes = 0;

  int _speed = 0;

  @override
  void pause() {
    _isRunning = false;
    _message = "Paused";
    _downloader?.stop();
    notifyListeners();
  }

  @override
  double get progress =>
      _expectedBytes == 0 ? 0 : _currentBytes / _expectedBytes;

  @override
  void resume() async {
    if (_isRunning) {
      return;
    }
    _isError = false;
    _isRunning = true;
    notifyListeners();
    _message = "Downloading...";

    if (path == null) {
      var dir = await LocalManager().findValidDirectory(
        comic.id,
        comicType,
        comic.title,
      );
      if (!(await dir.exists())) {
        try {
          await dir.create();
        } catch (e) {
          _setError("Error: $e");
          return;
        }
      }
      path = dir.path;
    }

    var archiveFile = File(
      FilePath.join(App.dataPath, "archive_downloading.zip"),
    );

    Log.info("Download", "Downloading $archiveUrl");

    _downloader = FileDownloader(archiveUrl, archiveFile.path);

    bool isDownloaded = false;

    try {
      await for (var status in _downloader!.start()) {
        _currentBytes = status.downloadedBytes;
        _expectedBytes = status.totalBytes;
        _message =
            "${bytesToReadableString(_currentBytes)}/${bytesToReadableString(_expectedBytes)}";
        _speed = status.bytesPerSecond;
        isDownloaded = status.isFinished;
        notifyListeners();
      }
    } catch (e) {
      _setError("Error: $e");
      return;
    }

    if (!_isRunning) {
      return;
    }

    if (!isDownloaded) {
      _setError("Error: Download failed");
      return;
    }

    try {
      await _extractArchive(archiveFile.path, path!);
    } catch (e) {
      _setError("Failed to extract archive: $e");
      return;
    }

    await archiveFile.deleteIgnoreError();

    LocalManager().completeTask(this);
  }

  static Future<void> _extractArchive(String archive, String outDir) async {
    var out = Directory(outDir);
    if (out is AndroidDirectory) {
      // Saf directory can't be accessed by native code.
      var cacheDir = FilePath.join(App.cachePath, "archive_downloading");
      Directory(cacheDir).forceCreateSync();
      await Isolate.run(() {
        ZipFile.openAndExtract(archive, cacheDir);
      });
      await copyDirectoryIsolate(Directory(cacheDir), Directory(outDir));
      await Directory(cacheDir).deleteIgnoreError(recursive: true);
    } else {
      await Isolate.run(() {
        ZipFile.openAndExtract(archive, outDir);
      });
    }
  }

  @override
  int get speed => _speed;

  @override
  String get title => comic.title;

  @override
  Map<String, dynamic> toJson() {
    return {
      "type": "ArchiveDownloadTask",
      "archiveUrl": archiveUrl,
      "comic": comic.toJson(),
      "path": path,
    };
  }

  static ArchiveDownloadTask? fromJson(Map<String, dynamic> json) {
    if (json["type"] != "ArchiveDownloadTask") {
      return null;
    }
    return ArchiveDownloadTask(
      json["archiveUrl"],
      ComicDetails.fromJson(json["comic"]),
    )..path = json["path"];
  }

  String _findCover() {
    var files = Directory(path!).listSync();
    for (var f in files) {
      if (f.name.startsWith('cover')) {
        return f.name;
      }
    }
    files.sort((a, b) {
      return a.name.compareTo(b.name);
    });
    return files.first.name;
  }

  @override
  LocalComic toLocalComic() {
    return LocalComic(
      id: comic.id,
      title: title,
      subtitle: comic.subTitle ?? '',
      tags: comic.tags.entries.expand((e) {
        return e.value.map((v) => "${e.key}:$v");
      }).toList(),
      directory: Directory(path!).name,
      chapters: null,
      cover: _findCover(),
      comicType: ComicType(source.key.hashCode),
      downloadedChapters: [],
      createdAt: DateTime.now(),
    );
  }
}
