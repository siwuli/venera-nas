import 'dart:async';
import 'local_comics_page.dart';
import 'comic_details_page/chapter_selection.dart';
import 'package:venera/foundation/local.dart';
import 'package:venera/network/download.dart';
import 'package:venera/network/library_offline.dart';
import 'package:venera/network/offline_layout.dart';
import 'webdav_library.dart';

import 'package:flutter/material.dart';
import 'package:venera/foundation/app.dart';
import 'package:venera/foundation/appdata.dart';
import 'package:venera/foundation/comic_type.dart';
import 'package:venera/foundation/image_provider/library_image_provider.dart';
import 'package:venera/network/library_models.dart';
import 'package:venera/network/nas.dart';
import 'package:venera/network/nas_library.dart';
import 'package:venera/pages/reader/reader.dart';

class LibraryPage extends StatefulWidget {
  const LibraryPage({super.key, this.embedded = false});
  final bool embedded;

  @override
  State<LibraryPage> createState() => _LibraryPageState();
}

class _LibraryPageState extends State<LibraryPage> {
  bool? _localTab;
  bool _komga = false;

  @override
  Widget build(BuildContext context) => ValueListenableBuilder(
    valueListenable: Nas.changed,
    builder: (context, value, child) {
      final server = Nas.current;
      final local = server == null || (_localTab ?? false);
      return Scaffold(
        appBar: widget.embedded ? null : AppBar(title: const Text('漫画库')),
        body: SafeArea(
          top: widget.embedded,
          bottom: false,
          child: Column(
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 4, 12, 4),
                child: Row(
                  children: [
                    if (server == null) ...[
                      const Expanded(
                        child: Text(
                          '本机书库',
                          style: TextStyle(fontWeight: FontWeight.w600),
                        ),
                      ),
                      TextButton.icon(
                        onPressed: Nas.configure,
                        icon: const Icon(Icons.add_link),
                        label: const Text('连接漫画库'),
                      ),
                    ] else ...[
                      Expanded(
                        child: SegmentedButton<bool>(
                          showSelectedIcon: false,
                          segments: [
                            const ButtonSegment(
                              value: true,
                              label: Text('手机本地'),
                            ),
                            ButtonSegment(
                              value: false,
                              label: Text(
                                server.name,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                          ],
                          selected: {local},
                          onSelectionChanged: (s) =>
                              setState(() => _localTab = s.first),
                        ),
                      ),
                      if (server.bridge && !local)
                        IconButton(
                          tooltip: _komga ? '服务器目录' : 'Komga 阅读器',
                          icon: Icon(
                            _komga
                                ? Icons.folder_outlined
                                : Icons.menu_book_outlined,
                          ),
                          onPressed: () => setState(() => _komga = !_komga),
                        ),
                      IconButton(
                        tooltip: '连接设置',
                        onPressed: Nas.configure,
                        icon: const Icon(Icons.tune),
                      ),
                    ],
                  ],
                ),
              ),
              Expanded(
                child: local
                    ? const LocalComicsPage(embedded: true)
                    : server.davOnly || server.bridge && !_komga
                    ? StorageLibrary(key: ObjectKey(server), server: server)
                    : _RemoteLibrary(key: ObjectKey(server)),
              ),
            ],
          ),
        ),
      );
    },
  );
}

class _RemoteLibrary extends StatefulWidget {
  const _RemoteLibrary({super.key});
  @override
  State<_RemoteLibrary> createState() => _RemoteLibraryState();
}

class _RemoteLibraryState extends State<_RemoteLibrary> {
  static const _pageSize = 30;

  final _search = TextEditingController();
  final _scroll = ScrollController();
  Timer? _debounce;
  Map<String, String> _roots = {};
  String? _root;
  final _items = <LibrarySeries>[];
  int _total = 0;
  int _page = 0;
  int _generation = 0;
  bool _initializing = true;
  bool _loading = false;
  bool _loadingMore = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _scroll.addListener(_onScroll);
    _init();
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _search.dispose();
    _scroll.dispose();
    super.dispose();
  }

  void _onScroll() {
    if (!_scroll.hasClients) return;
    if (_scroll.position.extentAfter < 500) _loadMore();
  }

  Future<void> _init() async {
    final server = Nas.current;
    if (server == null) {
      setState(() {
        _initializing = false;
        _error = '请先连接漫画库';
      });
      return;
    }
    try {
      final roots = await server.libraries();
      if (!mounted || server != Nas.current) return;
      final saved =
          appdata.implicitData['nasLibraryRoot'] ??
          appdata.implicitData['nasRoot'];
      setState(() {
        _roots = roots;
        _root = roots.containsKey(saved) ? saved : roots.keys.firstOrNull;
        _initializing = false;
        _error = null;
      });
      if (_root != null) {
        await _reload();
      } else {
        setState(() => _error = '服务器没有可用的漫画库');
      }
    } catch (e) {
      if (!mounted || server != Nas.current) return;
      setState(() {
        _initializing = false;
        _error = e is String ? e : '无法连接漫画库，请检查服务器设置';
      });
    }
  }

  Future<void> _reload() async {
    _debounce?.cancel();
    final gen = ++_generation;
    final server = Nas.current;
    final root = _root;
    if (server == null || root == null) return;
    setState(() {
      _loading = true;
      _loadingMore = false;
      _error = null;
    });
    try {
      final res = await server.listSeries(
        root,
        page: 0,
        size: _pageSize,
        search: _search.text,
      );
      if (!mounted || gen != _generation) return;
      NasLibrary.indexSeries(res.items);
      setState(() {
        _items
          ..clear()
          ..addAll(res.items);
        _total = res.total;
        _page = 0;
        _loading = false;
      });
      _fillScreen(gen);
    } catch (e) {
      if (!mounted || gen != _generation) return;
      setState(() {
        _loading = false;
        _error = e is String ? e : '加载漫画库失败';
      });
    }
  }

  // A server may cap the first page below the number of visible cards.
  // In that case there is no scroll event to request the next page.
  void _fillScreen(int generation) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted &&
          generation == _generation &&
          _scroll.hasClients &&
          _scroll.position.maxScrollExtent == 0) {
        unawaited(_loadMore());
      }
    });
  }

  Future<void> _loadMore() async {
    if (_loading ||
        _loadingMore ||
        _debounce?.isActive == true ||
        _items.length >= _total) {
      return;
    }
    final gen = _generation;
    final server = Nas.current;
    final root = _root;
    if (server == null || root == null) return;
    setState(() => _loadingMore = true);
    try {
      final res = await server.listSeries(
        root,
        page: _page + 1,
        size: _pageSize,
        search: _search.text,
      );
      if (!mounted || gen != _generation) return;
      NasLibrary.indexSeries(res.items);
      final ids = _items.map((item) => item.id).toSet();
      final fresh = res.items.where((item) => ids.add(item.id)).toList();
      setState(() {
        _items.addAll(fresh);
        _total = fresh.isEmpty ? _items.length : res.total;
        _page++;
      });
      if (fresh.isNotEmpty) _fillScreen(gen);
    } catch (_) {
      // Keep the current list; scrolling again retries.
    } finally {
      if (mounted && gen == _generation) {
        setState(() => _loadingMore = false);
      }
    }
  }

  void _selectRoot(String root) {
    if (_root == root) return;
    setState(() => _root = root);
    appdata.implicitData['nasLibraryRoot'] = root;
    appdata.writeImplicitData();
    _reload();
  }

  void _onSearchChanged(String _) {
    if (!mounted) return;
    // Immediately invalidate work for the previous query, even during debounce.
    ++_generation;
    setState(() => _loadingMore = false);
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 400), _reload);
  }

  bool _updatingIndex = false;
  Future<void> _refreshIndex() async {
    if (_updatingIndex) return;
    setState(() => _updatingIndex = true);
    try {
      final n = await NasLibrary.refreshJmIndex(_roots.keys);
      if (mounted) context.showMessage(message: '已更新 $n 个 JM 编号');
    } catch (e) {
      if (mounted) context.showMessage(message: e is String ? e : '更新失败，保留原索引');
    } finally {
      if (mounted) setState(() => _updatingIndex = false);
    }
  }

  Future<void> _openSettings() async {
    await Nas.configure();
  }

  @override
  Widget build(BuildContext context) => _initializing
      ? const Center(child: CircularProgressIndicator())
      : _buildBody(context);

  Widget _buildBody(BuildContext context) {
    final colors = context.colorScheme;
    if (_error != null && _items.isEmpty && !_loading) {
      return _MessageView(
        icon: Icons.cloud_off_outlined,
        title: _error!,
        subtitle: '请检查漫画库地址、账户权限和网络连接',
        action: FilledButton(
          onPressed: _root == null ? _openSettings : _reload,
          child: Text(_root == null ? '打开连接设置' : '重试'),
        ),
      );
    }
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 8, 12, 4),
          child: Row(
            children: [
              Expanded(
                child: TextField(
                  controller: _search,
                  onChanged: _onSearchChanged,
                  textInputAction: TextInputAction.search,
                  decoration: InputDecoration(
                    isDense: true,
                    hintText: '搜索书名或编号',
                    prefixIcon: const Icon(Icons.search, size: 20),
                    suffixIcon: _search.text.isEmpty
                        ? null
                        : IconButton(
                            icon: const Icon(Icons.clear, size: 18),
                            onPressed: () {
                              _search.clear();
                              _onSearchChanged('');
                            },
                          ),
                    border: const OutlineInputBorder(),
                  ),
                ),
              ),
              IconButton(
                tooltip: '刷新',
                icon: const Icon(Icons.refresh),
                onPressed: _loading ? null : _reload,
              ),
              if (Nas.current?.bridge == true && Nas.current?.indexed == true)
                PopupMenuButton<int>(
                  tooltip: '更多',
                  enabled: !_updatingIndex,
                  onSelected: (_) => _refreshIndex(),
                  itemBuilder: (_) => const [
                    PopupMenuItem(value: 0, child: Text('更新全部书库的 JM 编号索引')),
                  ],
                ),
            ],
          ),
        ),
        if (_roots.length > 1)
          SizedBox(
            height: 46,
            child: ListView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(horizontal: 12),
              children: [
                for (final entry in _roots.entries)
                  Padding(
                    padding: const EdgeInsets.only(right: 8),
                    child: ChoiceChip(
                      label: Text(entry.value),
                      selected: _root == entry.key,
                      onSelected: (_) => _selectRoot(entry.key),
                    ),
                  ),
              ],
            ),
          ),
        Expanded(child: _buildContent(context, colors)),
      ],
    );
  }

  Widget _buildContent(BuildContext context, ColorScheme colors) {
    if (_loading && _items.isEmpty) {
      return const Center(child: CircularProgressIndicator());
    }
    final keyword = _search.text.trim();
    if (_items.isEmpty) {
      return _MessageView(
        icon: Icons.menu_book_outlined,
        title: keyword.isEmpty ? '这个漫画库还没有漫画' : '没有找到匹配的漫画',
        subtitle: keyword.isEmpty ? '添加书籍并在 Komga 中扫描后刷新' : null,
      );
    }
    final width = context.width;
    final cols = width >= 900
        ? 6
        : width >= 700
        ? 5
        : width >= 520
        ? 4
        : 3;
    return RefreshIndicator(
      onRefresh: _reload,
      child: CustomScrollView(
        controller: _scroll,
        physics: const AlwaysScrollableScrollPhysics(),
        slivers: [
          SliverPadding(
            padding: const EdgeInsets.fromLTRB(12, 8, 12, 12),
            sliver: SliverGrid(
              gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                crossAxisCount: cols,
                mainAxisSpacing: 14,
                crossAxisSpacing: 12,
                childAspectRatio: 0.54,
              ),
              delegate: SliverChildBuilderDelegate((context, i) {
                final series = _items[i];
                return _SeriesCard(
                  series: series,
                  onTap: () async {
                    await context.to(
                      () => LibrarySeriesPage(
                        seriesId: series.id,
                        title: series.name,
                      ),
                    );
                    if (!mounted ||
                        i >= _items.length ||
                        _items[i].id != series.id) {
                      return;
                    }
                    final updated = NasLibrary.cachedSeries(series.id);
                    if (updated != null &&
                        updated.books.length == series.booksCount) {
                      setState(() => _items[i] = updated.series);
                    }
                  },
                );
              }, childCount: _items.length),
            ),
          ),
          if (_loadingMore)
            const SliverToBoxAdapter(
              child: Padding(
                padding: EdgeInsets.all(16),
                child: Center(child: CircularProgressIndicator()),
              ),
            )
          else if (_items.length < _total)
            const SliverToBoxAdapter(
              child: Padding(
                padding: EdgeInsets.all(12),
                child: Center(
                  child: Text('继续下拉加载更多', style: TextStyle(fontSize: 12)),
                ),
              ),
            )
          else
            const SliverToBoxAdapter(child: SizedBox(height: 16)),
        ],
      ),
    );
  }
}

class _SeriesCard extends StatelessWidget {
  const _SeriesCard({required this.series, required this.onTap});

  final LibrarySeries series;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colors = context.colorScheme;
    return InkWell(
      borderRadius: BorderRadius.circular(10),
      onTap: onTap,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            child: ClipRRect(
              borderRadius: BorderRadius.circular(10),
              child: Container(
                width: double.infinity,
                color: colors.surfaceContainerHighest,
                child: Image(
                  image: ResizeImage(
                    LibraryImageProvider.seriesThumbnail(series.id),
                    width: 360,
                  ),
                  fit: BoxFit.cover,
                  errorBuilder: (_, _, _) => Center(
                    child: Icon(
                      Icons.broken_image_outlined,
                      color: colors.outline,
                    ),
                  ),
                ),
              ),
            ),
          ),
          const SizedBox(height: 6),
          Text(
            series.name,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(
              fontSize: 13,
              height: 1.25,
              fontWeight: FontWeight.w500,
            ),
          ),
          const SizedBox(height: 2),
          Text(
            series.progressLabel,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(fontSize: 11, color: colors.onSurfaceVariant),
          ),
        ],
      ),
    );
  }
}

class LibrarySeriesPage extends StatefulWidget {
  const LibrarySeriesPage({
    super.key,
    required this.seriesId,
    required this.title,
  });

  final String seriesId;
  final String title;

  @override
  State<LibrarySeriesPage> createState() => _LibrarySeriesPageState();
}

class _LibrarySeriesPageState extends State<LibrarySeriesPage> {
  late final _server = Nas.current;
  String? get _folder =>
      sharedStorageFolder(_server?.cacheScope ?? '', widget.seriesId, _books);
  String get _localId {
    final folder = _folder;
    return offlineSeriesId(
      _server?.cacheScope ?? '',
      folder == null ? widget.seriesId : 'files:$folder',
    );
  }

  LocalComic? get _offline => LocalManager().find(_localId, ComicType.local);

  void _changed() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    LocalManager().removeListener(_changed);
    super.dispose();
  }

  Future<void> _save() async {
    final series = _series;
    final server = _server;
    if (series == null || server == null || server != Nas.current) return;
    final manager = LocalManager();
    final snapshot = List<LibraryBook>.of(_books);
    final folder = _folder;
    final saved = _offline?.downloadedChapters.toSet() ?? <String>{};
    final locked = <int>{};
    final labels = <int, String>{};
    for (final (i, book) in snapshot.indexed) {
      if (saved.contains(
        offlineChapterId(folder == null ? book.id : book.storagePath!),
      )) {
        locked.add(i);
        labels[i] = '手机已下载';
      } else if (book.id.isEmpty || book.pages <= 0 || book.pages > 5000) {
        locked.add(i);
        labels[i] = '页数不可用，请刷新漫画库';
      } else {
        labels[i] = '${book.pages} 页';
      }
    }
    final selected = await Navigator.of(context).push<List<int>>(
      MaterialPageRoute(
        builder: (ctx) => Scaffold(
          appBar: AppBar(title: const Text('下载到手机')),
          body: ChapterSelection(
            titles: [for (final b in snapshot) b.nameLabel],
            downloaded: locked,
            labels: labels,
            destination:
                '手机本地 / ${_offline?.directory ?? offlineFolders(series).join(' / ')}',
            onConfirm: (indices) => Navigator.of(ctx).pop(indices),
          ),
        ),
      ),
    );
    if (!mounted ||
        selected == null ||
        selected.isEmpty ||
        server != Nas.current ||
        manager.isDownloading(_localId, ComicType.local)) {
      return;
    }
    manager.addTask(
      LibraryDownloadTask(
        server.cacheScope,
        folder == null ? widget.seriesId : 'files:$folder',
        series.name,
        series.authors,
        [
          for (final i in selected)
            folder == null ? snapshot[i].id : snapshot[i].storagePath!,
        ],
        storageFolder: folder,
      ),
    );
    context.showMessage(message: '已加入手机下载队列，完成后可在「本地」阅读');
  }

  int _generation = 0;
  LibrarySeries? _series;
  List<LibraryBook> _books = [];
  bool _loading = true;
  String? _error;

  @override
  void initState() {
    super.initState();
    LocalManager().addListener(_changed);
    _load();
  }

  Future<void> _load() async {
    final gen = ++_generation;
    final server = Nas.current;
    if (server == null) {
      setState(() {
        _loading = false;
        _error = '请先连接漫画库';
      });
      return;
    }
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      if (server != _server) throw '服务器已切换，请重新打开漫画';
      if (server.identity.isEmpty) await server.libraries();
      final res = await server.seriesDetail(widget.seriesId);
      if (!mounted || gen != _generation) return;
      if (server != Nas.current) throw '服务器已切换，请重新打开漫画';
      NasLibrary.cacheSeries(res.series, res.books);
      setState(() {
        _series = res.series;
        _books = res.books;
        _loading = false;
      });
    } catch (e) {
      if (!mounted || gen != _generation) return;
      final cached = server == Nas.current
          ? NasLibrary.cachedSeries(widget.seriesId)
          : null;
      setState(() {
        _loading = false;
        _series = cached?.series;
        _books = cached?.books ?? [];
        _error = e is String ? e : '加载失败，请检查连接';
      });
    }
  }

  Future<void> _open(LibraryBook book) async {
    final series = _series;
    if (series == null || _books.isEmpty) return;
    final index = _books.indexWhere((b) => b.id == book.id);
    final ep = (index < 0 ? 0 : index) + 1;
    final initialPage = book.hasProgress ? book.resumePage : 1;
    final entry = NasLibrary.historyFor(
      series,
      ep: historyChapter(_books, ep),
      page: initialPage,
    );
    await context.to(
      () => Reader(
        type: ComicType.nasLibrary,
        cid: series.id,
        name: series.name,
        chapters: NasLibrary.chaptersOf(_books),
        libraryBooks: List.unmodifiable(_books),
        history: entry,
        initialChapter: ep,
        initialPage: initialPage,
        author: series.authors,
        tags: const [],
      ),
    );
    if (mounted) await _load();
  }

  @override
  Widget build(BuildContext context) {
    final colors = context.colorScheme;
    final title = _series?.name.isNotEmpty == true
        ? _series!.name
        : widget.title;
    return Scaffold(
      appBar: AppBar(
        title: Text(title, maxLines: 1, overflow: TextOverflow.ellipsis),
        actions: [
          IconButton(
            tooltip: '刷新',
            onPressed: _loading ? null : _load,
            icon: const Icon(Icons.refresh),
          ),
        ],
      ),
      body: _series == null && _loading
          ? const Center(child: CircularProgressIndicator())
          : _series == null && _error != null
          ? _MessageView(
              icon: Icons.error_outline,
              title: _error!,
              action: OutlinedButton(onPressed: _load, child: const Text('重试')),
            )
          : RefreshIndicator(
              onRefresh: _load,
              child: ListView(
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 32),
                children: _buildContent(context, colors, title),
              ),
            ),
    );
  }

  List<Widget> _buildContent(
    BuildContext context,
    ColorScheme colors,
    String title,
  ) {
    final series = _series;
    final next = nextLibraryBook(_books);
    final offline = _offline;
    final folder = _folder;
    final saved = offline?.downloadedChapters.toSet() ?? <String>{};
    final busy = LocalManager().isDownloading(_localId, ComicType.local);
    final children = <Widget>[];
    if (_error != null && series != null) {
      children.add(
        ListTile(
          contentPadding: EdgeInsets.zero,
          leading: const Icon(Icons.cloud_off_outlined),
          title: const Text('未能核对漫画库，以下为缓存目录'),
          trailing: TextButton(onPressed: _load, child: const Text('重试')),
        ),
      );
    }
    if (series != null) {
      children.add(
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            ClipRRect(
              borderRadius: BorderRadius.circular(10),
              child: SizedBox(
                width: 104,
                height: 150,
                child: Image(
                  image: ResizeImage(
                    LibraryImageProvider.seriesThumbnail(series.id),
                    width: 360,
                  ),
                  fit: BoxFit.cover,
                  errorBuilder: (_, _, _) => Container(
                    color: colors.surfaceContainerHighest,
                    child: Icon(
                      Icons.broken_image_outlined,
                      color: colors.outline,
                    ),
                  ),
                ),
              ),
            ),
            const SizedBox(width: 14),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    style: ts.s16.bold,
                    maxLines: 3,
                    overflow: TextOverflow.ellipsis,
                  ),
                  const SizedBox(height: 6),
                  Text(
                    [
                      '共 ${series.booksCount} 话',
                      if (series.progressLabel.isNotEmpty) series.progressLabel,
                    ].join(' · '),
                    style: ts.s12.withColor(colors.onSurfaceVariant),
                  ),
                  if (series.authors.isNotEmpty) ...[
                    const SizedBox(height: 4),
                    Text(
                      series.authors,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: ts.s12.withColor(colors.onSurfaceVariant),
                    ),
                  ],
                  if (series.summary.isNotEmpty) ...[
                    const SizedBox(height: 6),
                    Text(
                      series.summary,
                      maxLines: 3,
                      overflow: TextOverflow.ellipsis,
                      style: ts.s12.withColor(colors.onSurfaceVariant),
                    ),
                  ],
                ],
              ),
            ),
          ],
        ),
      );
      children.add(const SizedBox(height: 14));
      if (next != null) {
        final actionLabel = next.hasProgress && !next.completed
            ? '继续阅读 · ${next.nameLabel}'
            : next.completed
            ? '重新阅读 · ${next.nameLabel}'
            : '开始阅读 · ${next.nameLabel}';
        children.add(
          FilledButton.icon(
            onPressed: () => _open(next),
            icon: const Icon(Icons.play_arrow_rounded),
            label: Text(
              actionLabel,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
        );
        children.add(const SizedBox(height: 8));
        children.add(
          OutlinedButton.icon(
            onPressed:
                busy || _loading || _error != null || _server != Nas.current
                ? null
                : _save,
            icon: const Icon(Icons.download_outlined),
            label: Text(busy ? '正在下载到手机' : '下载到手机 · 选择章节'),
          ),
        );
        if (offline != null) {
          children.add(
            TextButton.icon(
              onPressed: offline.read,
              icon: const Icon(Icons.offline_pin_outlined),
              label: Text('打开本地副本 · ${saved.length} 章'),
            ),
          );
        }
        children.add(const SizedBox(height: 18));
      }
    }
    children.add(
      Text('章节', style: ts.s14.bold.withColor(colors.onSurfaceVariant)),
    );
    children.add(const SizedBox(height: 4));
    if (_books.isEmpty) {
      children.add(
        const Padding(
          padding: EdgeInsets.symmetric(vertical: 30),
          child: Center(child: Text('没有可阅读的章节')),
        ),
      );
    } else {
      for (final book in _books) {
        children.add(
          _BookTile(
            book: book,
            offline: saved.contains(
              offlineChapterId(folder == null ? book.id : book.storagePath!),
            ),
            onTap: () => _open(book),
          ),
        );
      }
    }
    return children;
  }
}

class _BookTile extends StatelessWidget {
  const _BookTile({
    required this.book,
    required this.onTap,
    required this.offline,
  });
  final bool offline;

  final LibraryBook book;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colors = context.colorScheme;
    return ListTile(
      contentPadding: EdgeInsets.zero,
      leading: CircleAvatar(
        backgroundColor: book.completed
            ? colors.primaryContainer
            : colors.surfaceContainerHighest,
        foregroundColor: book.completed
            ? colors.onPrimaryContainer
            : colors.onSurfaceVariant,
        child: book.completed
            ? const Icon(Icons.check, size: 18)
            : Text(
                book.number > 0 ? book.number.toString() : '#',
                style: const TextStyle(fontSize: 13),
              ),
      ),
      title: Text(book.nameLabel, maxLines: 2, overflow: TextOverflow.ellipsis),
      subtitle: book.progressLabel.isEmpty
          ? null
          : Text(
              book.progressLabel,
              style: ts.s12.withColor(
                book.completed ? colors.primary : colors.onSurfaceVariant,
              ),
            ),
      trailing: offline
          ? Tooltip(
              message: '手机已下载',
              child: Icon(Icons.offline_pin_outlined, color: colors.primary),
            )
          : const Icon(Icons.chevron_right),
      onTap: onTap,
    );
  }
}

class _MessageView extends StatelessWidget {
  const _MessageView({
    required this.icon,
    required this.title,
    this.subtitle,
    this.action,
  });

  final IconData icon;
  final String title;
  final String? subtitle;
  final Widget? action;

  @override
  Widget build(BuildContext context) {
    final colors = context.colorScheme;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 44, color: colors.outline),
            const SizedBox(height: 12),
            Text(title, textAlign: TextAlign.center, style: ts.s16),
            if (subtitle != null) ...[
              const SizedBox(height: 6),
              Text(
                subtitle!,
                textAlign: TextAlign.center,
                style: ts.s12.withColor(colors.onSurfaceVariant),
              ),
            ],
            if (action != null) ...[const SizedBox(height: 16), action!],
          ],
        ),
      ),
    );
  }
}
