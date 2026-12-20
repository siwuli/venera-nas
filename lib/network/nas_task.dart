part of 'download.dart';

class NasTask extends DownloadTask with _TransferSpeedMixin {
  final ComicSource source;
  @override
  final String id;
  @override
  final String title;
  final NasPath dest;
  final List<String>? selected;
  ComicDetails? comic;
  NasTask(
    this.source,
    this.id,
    this.title,
    this.dest, {
    this.comic,
    this.selected,
  });
  @override
  ComicType get comicType => ComicType(source.key.hashCode);
  @override
  String? get cover => comic?.cover;
  @override
  double progress = 0;
  @override
  bool isError = false;
  @override
  bool isPaused = true;
  @override
  int get speed => currentSpeed;
  @override
  String message = '等待下载';
  int epoch = 0;
  final active = <String>{};
  Future<void>? stopping;
  bool cancelled = false;
  @override
  LocalComic toLocalComic() => throw UnsupportedError('Remote book');
  @override
  Map<String, dynamic> toJson() => {
    'type': 'NasTask',
    'source': source.key,
    'id': id,
    'title': title,
    'dest': dest.toJson(),
    'selected': selected,
    'active': active.toList(),
  };
  static NasTask? restore(Map j) {
    final source = ComicSource.find(j['source']);
    if (source == null) return null;
    return NasTask(
      source,
      j['id'],
      j['title'],
      NasPath.fromJson(j['dest']),
      selected: (j['selected'] as List?)?.cast<String>(),
    )..active.addAll((j['active'] as List).cast<String>());
  }

  void check(int run) {
    if (epoch != run) throw '任务已暂停';
  }

  void update(String text) {
    message = text;
    notifyListeners();
  }

  Future<void> stopJobs(String action) async {
    for (final key in active.toList()) {
      try {
        await Nas.call('/$action/$key');
      } catch (_) {
        App.rootNavigatorKey.currentContext?.showMessage(
          message: '服务器 未响应，已提交的章节可能继续下载',
        );
        break;
      }
    }
  }

  @override
  void pause() {
    epoch++;
    isPaused = true;
    stopRecorder();
    stopping = stopJobs('pause');
    update('已暂停');
  }

  @override
  void cancel() {
    cancelled = true;
    epoch++;
    isPaused = true;
    stopRecorder();
    stopJobs('cancel');
    final first = LocalManager().downloadingTasks.firstOrNull == this;
    LocalManager().removeTask(this);
    if (first) LocalManager().downloadingTasks.firstOrNull?.resume();
  }

  @override
  void resume() async {
    if (!isPaused || cancelled) return;
    final run = ++epoch;
    isPaused = false;
    isError = false;
    runRecorder();
    update('正在连接 服务器');
    try {
      await stopping;
      check(run);
      await download(run);
      check(run);
      stopRecorder();
      progress = 1;
      LocalManager().completeTask(this);
      Nas.record(title, dest, source.key, id);
      App.rootNavigatorKey.currentContext?.showMessage(
        message: '已保存到 服务器 · ${dest.display}',
      );
    } catch (e) {
      if (run != epoch) return;
      stopRecorder();
      isPaused = true;
      isError = true;
      update(e is String ? e : '下载失败，请检查图源后重试');
    }
  }

  Future<List<Map>?> direct(List<String> pages, String ep, int run) async {
    final items = <Map>[];
    for (final page in pages) {
      check(run);
      final cfg = await source.getImageLoadingConfig?.call(page, id, ep) ?? {};
      if (cfg['modifyImage'] != null ||
          cfg['onResponse'] != null ||
          cfg['onLoadFailed'] != null ||
          cfg['data'] != null ||
          (cfg['method'] ?? 'GET') != 'GET') {
        for (final v in cfg.values.whereType<JSInvokable>()) {
          v.free();
        }
        return null;
      }
      final uri = Uri.tryParse(cfg['url'] ?? page);
      if (uri == null ||
          !['https', 'http'].contains(uri.scheme) ||
          uri.host.isEmpty ||
          uri.userInfo.isNotEmpty) {
        return null;
      }
      final headers = <String, String>{'user-agent': webUA};
      for (final entry in (cfg['headers'] as Map? ?? {}).entries) {
        final name = entry.key.toString().toLowerCase();
        if (['cookie', 'authorization', 'proxy-authorization'].contains(name)) {
          return null;
        }
        if ([
          'user-agent',
          'referer',
          'origin',
          'accept',
          'accept-language',
        ].contains(name)) {
          headers[name] = entry.value.toString();
        }
      }
      items.add({'url': uri.toString(), 'headers': headers});
    }
    return items;
  }

  Future<void> relay(
    int run,
    Map state,
    List<String> pages,
    String ep,
    String label,
  ) async {
    final received = (state['received'] as List).toSet();
    final key = state['key'];
    int next = 0;
    Future<void> send() async {
      while (next < pages.length) {
        check(run);
        final i = next++;
        if (received.contains(i)) continue;
        for (var attempt = 0; ; attempt++) {
          check(run);
          try {
            final image = await ImageDownloader.forServer(
              pages[i],
              source.key,
              id,
              ep,
            ).firstWhere((p) => p.imageBytes != null);
            check(run);
            final data = image.imageBytes!;
            final result = await Nas.call('/page/$key/$i', data);
            check(run);
            if (result['state'] != 'saved') throw '临时任务已过期，请重新开始';
            onData(data.length);
            received.add(i);
            update('图源中转 · $label · ${received.length}/${pages.length} 页');
            break;
          } catch (e) {
            check(run);
            if (attempt >= 2) {
              next = pages.length;
              throw '第 ${i + 1} 页传输失败，请重试';
            }
            await Future.delayed(Duration(seconds: attempt + 1));
          }
        }
      }
    }

    update('图源中转 · $label · 请保持应用运行');
    await Future.wait([send(), send()]);
    check(run);
    if ((await Nas.call('/finish/$key'))['state'] != 'done') throw '入库未完成，请重试';
  }

  Future<void> download(int run) async {
    final server = Nas.current;
    if (server == null) throw '请先配置下载服务器';
    if (!(await server.libraries()).containsKey(dest.root)) {
      throw '目标库不可用，请重新选择';
    }
    check(run);
    comic ??= (await source.loadComicInfo!(id)).data;
    final info = comic!;
    final all = info.chapters?.allChapters ?? {'': info.title};
    final ids = all.keys.toList();
    final wanted = selected?.toSet() ?? ids.toSet();
    if (wanted.isEmpty || !ids.toSet().containsAll(wanted)) {
      throw '章节列表已更改，请重新选择';
    }
    final pending =
        <
          String,
          ({Map<String, dynamic> meta, List<String> pages, String label})
        >{};
    int done = 0;
    bool coverTried = false;
    bool coverSent = false;
    List<int>? coverData;
    const coverNames = {
      'image/jpeg': 'cover.jpg',
      'image/png': 'cover.png',
      'image/webp': 'cover.webp',
      'image/gif': 'cover.gif',
    };
    Future<List<int>?> loadCover() async {
      final url = comic?.cover;
      if (url == null || url.isEmpty) return null;
      try {
        await for (final p in ImageDownloader.loadThumbnail(
          url,
          source.key,
          id,
        )) {
          final data = p.imageBytes;
          if (data != null &&
              data.isNotEmpty &&
              data.length <= 4 * 1024 * 1024 &&
              coverNames.containsKey(detectFileType(data).mime)) {
            return data;
          }
        }
      } catch (_) {}
      return null;
    }

    void completed(String key) {
      active.remove(key);
      progress = ++done / wanted.length;
      notifyListeners();
    }

    for (final (index, ep) in ids.indexed) {
      if (!wanted.contains(ep)) continue;
      check(run);
      final label = '${done + pending.length + 1}/${wanted.length} 章';
      update('解析图源 · $label');
      final result = await source.loadComicPages!(
        id,
        info.chapters == null ? null : ep,
      );
      check(run);
      if (result.error || result.data.isEmpty) {
        throw '图源未返回图片 · $label，请检查登录或重试';
      }
      final pages = result.data;
      if (!coverTried) {
        coverTried = true;
        coverData = await loadCover();
        check(run);
      }
      final meta = <String, dynamic>{
        'source': source.key,
        'id': id,
        'title': info.title,
        'ep': ep,
        'number': index + 1,
        'chapter': all[ep],
        'root': dest.root,
        'path': dest.relative,
        'count': pages.length,
        'layout': sha256
            .convert(
              utf8.encode(pages.map((s) => s.split('?').first).join('\n')),
            )
            .toString(),
      };
      if (!server.bridge) {
        final tag = sha256
            .convert(utf8.encode(jsonEncode([source.key, id, ep])))
            .toString()
            .substring(0, 16);
        final file = source.key == 'jm'
            ? '${(index + 1).toString().padLeft(2, "0")}.cbz'
            : '${(index + 1).toString().padLeft(5, "0")} ${Nas.folder(all[ep]!)} [$tag].cbz';
        final dir = [
          dest.prefix,
          dest.relative,
        ].where((s) => s.isNotEmpty).join('/');
        Stream<(String, List<int>)> images() async* {
          for (final (i, page) in pages.indexed) {
            check(run);
            update('WebDAV · $label · ${i + 1}/${pages.length} 页');
            final p = await ImageDownloader.forServer(
              page,
              source.key,
              id,
              ep,
            ).firstWhere((p) => p.imageBytes != null);
            check(run);
            final data = p.imageBytes!;
            final type = detectFileType(data);
            if (!type.mime.startsWith('image/')) throw '第 ${i + 1} 页不是有效图片';
            if (data.length > 48 * 1024 * 1024) {
              throw '第 ${i + 1} 页超过 48 MiB 限制';
            }
            if (i == 0 && !coverSent && coverNames.containsKey(type.mime)) {
              coverData ??= data;
            }
            onData(data.length);
            yield ('${(i + 1).toString().padLeft(5, "0")}${type.ext}', data);
          }
          String xml(String v) => const HtmlEscape().convert(v);
          yield (
            'ComicInfo.xml',
            utf8.encode(
              '<ComicInfo><Title>${xml(all[ep]!)}</Title><Series>${xml(info.title)}</Series><Number>${index + 1}</Number><PageCount>${pages.length}</PageCount></ComicInfo>',
            ),
          );
        }

        await server.putBook(dir, file, cbz(images()));
        check(run);
        final artwork = coverData;
        if (!coverSent && artwork != null) {
          final mime = detectFileType(artwork).mime;
          final name = coverNames[mime];
          if (name != null) {
            try {
              await server.putBook(
                dir,
                name,
                Stream.value(artwork),
                contentType: mime,
              );
              coverSent = true;
              coverData = null;
            } catch (_) {
              // Artwork is optional; keep the completed chapter and retry later.
            }
            check(run);
          }
        }
        completed(tag);
        continue;
      }
      final items = await direct(pages, ep, run);
      check(run);
      final body = <String, dynamic>{...meta, 'items': items};
      final artwork = coverData;
      if (!coverSent && artwork != null) {
        body['cover'] = base64Encode(artwork);
      }
      final state = await Nas.call('/begin', body);
      final key = state['key'] as String;
      if (epoch != run) {
        await Nas.call('/${cancelled ? 'cancel' : 'pause'}/$key');
        return;
      }
      if (state['state'] != 'done') coverSent = true;
      if (state['state'] == 'done') {
        completed(key);
        continue;
      }
      active.add(key);
      await LocalManager().saveCurrentDownloadingTasks();
      check(run);
      if (state['state'] == 'queued') {
        pending[key] = (meta: meta, pages: pages, label: label);
      } else {
        await relay(run, state, pages, ep, label);
        completed(key);
      }
    }
    if (!server.bridge) {
      try {
        await server.scan(dest.root);
      } catch (_) {
        App.rootNavigatorKey.currentContext?.showMessage(
          message: 'WebDAV 已写入，请在 Komga 手动扫描',
        );
      }
    }
    while (pending.isNotEmpty) {
      check(run);
      final key = pending.keys.first;
      final job = pending[key]!;
      var state = await Nas.call('/status/$key');
      check(run);
      if (state['state'] == 'gone') state = await Nas.call('/begin', job.meta);
      check(run);
      if (state['state'] == 'queued') {
        final n = (state['received'] as List).length;
        progress = (done + n / job.pages.length) / wanted.length;
        update('服务器下载 · ${job.label} · $n/${job.pages.length} 页');
        await Future.delayed(const Duration(milliseconds: 1100));
        continue;
      }
      if (state['state'] != 'done') {
        await relay(run, state, job.pages, job.meta['ep'], job.label);
      }
      pending.remove(key);
      completed(key);
    }
  }
}
