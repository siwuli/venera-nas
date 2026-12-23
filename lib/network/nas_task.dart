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
  final completedEpisodes = <String>{};
  String? storageScope;
  Future<void>? stopping;
  bool cancelled = false;
  String? _loadedEp, _approvedEp;
  Future<Res<List<String>>>? _pages;
  String? relayReason;
  bool _previousRejection = false;
  bool serverRunning = false;
  bool get canRefresh => isError && relayReason == null && _pages != null;

  void approveRelay() {
    if (!isPaused || relayReason == null || Nas.current?.policy != 'ask') {
      return;
    }
    _approvedEp = _loadedEp;
    resume();
  }

  void refreshChapter() {
    if (!canRefresh) return;
    _pages = null;
    _approvedEp = null;
    resume();
  }

  // Reuse the same tickets for manual fallback, retries and quick pauses.
  // Never put temporary page credentials in the persisted queue.
  void selectChapter(String ep) {
    if (_loadedEp != ep) {
      _loadedEp = ep;
      _approvedEp = null;
      _pages = null;
    }
  }

  Future<Res<List<String>>> loadPages(String ep) async {
    final request = _pages ??= source.loadComicPages!(
      id,
      comic!.chapters == null ? null : ep,
    );
    try {
      final result = await request;
      if ((result.error || result.data.isEmpty) && identical(request, _pages)) {
        _pages = null;
      }
      return result;
    } catch (e) {
      if (identical(request, _pages)) _pages = null;
      return Res.error(e.toString());
    }
  }

  void requireRelay(String reason, String label) {
    switch (relayDecision(
      Nas.current!.policy,
      approved: _approvedEp == _loadedEp && _loadedEp != null,
    )) {
      case RelayDecision.allow:
        return;
      case RelayDecision.stop:
        throw '$label · $reason。仅服务器模式已暂停';
      case RelayDecision.confirm:
        relayReason = reason;
        throw '$label · $reason。已暂停，等待确认';
    }
  }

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
    'completed': completedEpisodes.toList(),
    'storage': storageScope,
    if (_previousRejection) 'relayAfterRejection': true,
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
      )
      ..active.addAll((j['active'] as List? ?? []).whereType<String>())
      ..completedEpisodes.addAll(
        (j['completed'] as List? ?? []).whereType<String>(),
      )
      .._previousRejection = j['relayAfterRejection'] == true
      ..storageScope = j['storage'] as String?;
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
          message: '服务器未响应，已提交的章节可能继续下载',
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
    relayReason = null;
    serverRunning = false;
    runRecorder();
    update('正在连接漫画库');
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
        message: '已保存到漫画库 · ${dest.display}',
      );
    } catch (e) {
      if (run != epoch) return;
      stopRecorder();
      isPaused = true;
      isError = true;
      serverRunning = false;
      update(e is String ? e : '下载失败，请检查图源后重试');
    }
  }

  Future<({List<Map>? items, String? reason})> direct(
    List<String> pages,
    String ep,
    int run,
  ) async {
    final server = Nas.current!;
    final items = <Map>[];
    for (final page in pages) {
      check(run);
      final cfg = await source.getImageLoadingConfig?.call(page, id, ep) ?? {};
      try {
        check(run);
        final result = directImage(server, page, cfg, webUA);
        if (result.item == null) return (items: null, reason: result.reason);
        items.add(result.item!);
      } finally {
        for (final v in cfg.values.whereType<JSInvokable>().toSet()) {
          v.free();
        }
      }
    }
    return (items: items, reason: null);
  }

  int get _threads => downloadThreadCount(appdata.settings['downloadThreads']);

  Future<void> relay(
    int run,
    Map state,
    List<String> pages,
    String ep,
    String label,
    void Function(int) receivedPages,
  ) async {
    serverRunning = false;
    final received = (state['received'] as List).toSet();
    final key = state['key'];
    Future<void> send(int i) async {
      check(run);
      if (received.contains(i)) return;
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
          receivedPages(received.length);
          update('手机中转 · $label · ${received.length}/${pages.length} 页');
          break;
        } catch (e) {
          check(run);
          if (attempt >= 2) {
            throw '第 ${i + 1} 页传输失败，请重试';
          }
          await Future.delayed(Duration(seconds: attempt + 1));
        }
      }
    }

    update('手机中转 · $label · 请保持应用运行');
    await relayPages(pages.length, () => _threads, send);
    check(run);
    if ((await Nas.call('/finish/$key'))['state'] != 'done') throw '入库未完成，请重试';
  }

  Future<void> download(int run) async {
    final server = Nas.current;
    if (server == null || !server.canUpload) throw '请先连接可写入的漫画库';
    if (!(await server.libraries()).containsKey(dest.root)) {
      throw '目标库不可用，请重新选择';
    }
    check(run);
    if (storageScope != null && storageScope != server.cacheScope) {
      throw '下载目标已更换，请切回原服务器或重新创建任务';
    }
    storageScope = server.cacheScope;
    if (comic == null) {
      update('获取图源章节列表');
      final details = await source.loadComicInfo!(id);
      check(run);
      if (details.error) throw '章节列表 · ${sourceFailure(details.errorMessage)}';
      comic = details.data;
    }
    final info = comic!;
    final all = info.chapters?.allChapters ?? {'': info.title};
    final ids = all.keys.toList();
    final wanted = selected?.toSet() ?? ids.toSet();
    if (wanted.isEmpty || !ids.toSet().containsAll(wanted)) {
      throw '章节列表已更改，请重新选择';
    }
    if (server.bridge && !server.serverDirect && server.policy == 'server') {
      throw '接收服务已关闭直下，未申请图片';
    }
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

    void completed(String key, String ep) {
      if (_loadedEp == ep) {
        _pages = null;
        _loadedEp = null;
        _approvedEp = null;
      }
      serverRunning = false;
      completedEpisodes.add(ep);
      active.remove(key);
      progress = ++done / wanted.length;
      notifyListeners();
    }

    Future<void> checkpoint(String key, String ep) async {
      completed(key, ep);
      await LocalManager().saveCurrentDownloadingTasks();
      check(run);
    }

    final dir = [
      dest.prefix,
      dest.relative,
    ].where((s) => s.isNotEmpty).join('/');
    final preflight = ChapterPreflight(
      server: server,
      completed: completedEpisodes,
      active: active,
      root: dest.root,
      path: dest.relative,
      source: source.key,
      id: id,
      davDirectory: dir,
      chapters: [
        for (final (index, ep) in ids.indexed)
          if (wanted.contains(ep)) (ep: ep, number: index + 1),
      ],
    );
    update('核对服务器已有章节');
    for (final (position, chapter) in preflight.chapters.indexed) {
      final ep = chapter.ep;
      final index = chapter.number - 1;
      final label = '第 ${chapter.number} 章（${position + 1}/${wanted.length}）';
      void showServer(Map state, int total) {
        final saved =
            state['saved'] ?? (state['received'] as List?)?.length ?? 0;
        if (saved is! int || total <= 0 || saved < 0 || saved > total) {
          throw '服务器进度数据异常';
        }
        serverRunning = true;
        progress = (done + saved / total) / wanted.length;
        final concurrency = pageConcurrency(state);
        update(
          [
            '${bridgePhase(state)} · $label',
            '$saved/$total 页',
            if (concurrency.isNotEmpty) concurrency,
          ].join(' · '),
        );
      }

      final preference = preferredRelayReason(
        server,
        source.key,
        previousRejection: _previousRejection,
      );
      final result = await preflight.loadIfMissing(
        position,
        all[ep]!,
        check: () => check(run),
        waiting: (key) {
          if (active.add(key)) LocalManager().saveCurrentDownloadingTasks();
          serverRunning = true;
          update('等待已有服务器任务 · $label');
        },
        threads: () => _threads,
        observing: (row) {
          if (row['phase'] == 'failed') throw '$label · ${bridgeError(row)}';
          if (row['count'] is int) showServer(row, row['count']);
        },
        skipped: (key) {
          message = '已入库 · $label';
          completed(key, ep);
        },
        load: () async {
          check(run);
          selectChapter(ep);
          if (preference != null) requireRelay(preference, label);
          update('获取图片列表 · $label');
          try {
            return await waitForChapter(
              loadPages(ep),
              onProgress: (seconds) {
                if (epoch == run) update('获取图片列表 · $label · 已等待 $seconds 秒');
              },
            );
          } on TimeoutException {
            throw '$label · 等待图源超过 30 秒，已暂停。继续时复用原请求';
          }
        },
      );
      check(run);
      if (result == null) continue;
      if (result.error) throw '$label · ${sourceFailure(result.errorMessage)}';
      if (result.data.isEmpty) throw '$label · 图源返回了空的图片列表';
      final pages = result.data;
      if (!coverTried) {
        coverTried = true;
        update('获取封面 · $label');
        coverData = await loadCover().timeout(
          const Duration(seconds: 8),
          onTimeout: () => null,
        );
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
        final tag = preflight.tag(ep);
        final file = preflight.filename(ep, chapter.number, all[ep]!);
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
        await checkpoint(tag, ep);
        continue;
      }
      update('准备图片请求 · $label');
      final attempt = preference != null || _approvedEp == ep
          ? (items: null, reason: null)
          : await direct(pages, ep, run);
      check(run);
      if (attempt.reason != null) requireRelay(attempt.reason!, label);
      final body = <String, dynamic>{
        ...meta,
        if (attempt.items != null) 'items': attempt.items,
        ...server.threadOptions(_threads),
      };
      final artwork = coverData;
      if (!coverSent && artwork != null) body['cover'] = base64Encode(artwork);
      update(attempt.items == null ? '准备手机中转 · $label' : '提交服务器 · $label');
      var state = await Nas.call('/begin', body);
      final key = state['key'];
      if (key is! String || !RegExp(r'^[a-f0-9]{64}$').hasMatch(key)) {
        throw '服务器未返回有效的任务编号';
      }
      if (epoch != run) {
        await Nas.call('/${cancelled ? 'cancel' : 'pause'}/$key');
        return;
      }
      if (state['state'] != 'done') {
        coverSent = true;
        active.add(key);
        await LocalManager().saveCurrentDownloadingTasks();
        check(run);
      }
      // Follow this chapter immediately. Never request tickets for later
      // chapters while this one is waiting on the server or the reader.
      while (state['state'] == 'queued') {
        showServer(state, pages.length);
        await Future<void>.delayed(const Duration(seconds: 1));
        check(run);
        state = await Nas.call('/status/$key', server.threadOptions(_threads));
        check(run);
        if (state['state'] == 'gone') {
          // A finished Bridge job loses its staging directory. Confirm the
          // archive exists without sending any page URLs again.
          state = await Nas.call('/begin', meta);
          check(run);
          if (state['state'] == 'relay') throw '$label · 服务器任务已丢失，请重试';
        }
      }
      if (state['state'] == 'relay') {
        final reason = state['phase'] == 'failed'
            ? bridgeError(state)
            : preference ?? attempt.reason ?? '接收服务未能直下';
        final received = (state['received'] as List).length;
        progress = (done + received / pages.length) / wanted.length;
        if (state['phase'] == 'failed' &&
            const {
              'permission',
              'storage',
              'archive',
            }.contains(state['error'])) {
          throw '$label · $reason';
        }
        requireRelay('$received/${pages.length} 页 · $reason', label);
        await relay(
          run,
          state,
          pages,
          ep,
          label,
          (n) => progress = (done + n / pages.length) / wanted.length,
        );
        if (attempt.items != null && rememberRelayAfterSuccess(state)) {
          _previousRejection = true;
        }
      } else if (state['state'] != 'done') {
        throw '$label · 服务器状态异常，请查看服务器任务';
      }
      await checkpoint(key, ep);
    }
    if (!server.bridge && !server.davOnly) {
      try {
        await server.scan(dest.root);
      } catch (_) {
        App.rootNavigatorKey.currentContext?.showMessage(
          message: 'WebDAV 已写入，请在 Komga 手动扫描',
        );
      }
    }
  }
}
