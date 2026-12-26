import 'package:flutter/material.dart';
import 'package:venera/foundation/comic_type.dart';
import 'package:venera/foundation/local.dart';
import 'package:venera/network/library_connection.dart';
import 'package:venera/network/download.dart';
import 'package:venera/network/nas.dart';
import 'package:venera/network/storage_mapping.dart';
import 'package:venera/utils/io.dart';

/// The folder browser and the settings screen observe the same scan.
class StorageScan extends ChangeNotifier {
  final LibraryConnection server;
  final manager = LocalManager();
  Map<String, String> roots = {};
  bool busy = false, _cancel = false;
  String status = '';
  static final _sessions = Expando<StorageScan>();
  factory StorageScan(LibraryConnection server) =>
      _sessions[server] ??= StorageScan._(server);
  StorageScan._(this.server);
  List<StorageMapping> get plan =>
      manager.mappings.plan(server, roots, manager.path);
  void stop() => _cancel = true;

  // A scan belongs to the connection. Changing tabs detaches the view,
  // without abandoning the current folder or starting a second worker.
  Future<void> discover() async {
    if (busy || server != Nas.current) return;
    final base = manager.path;
    final pending = plan
        .where((m) => manager.mappings.lastScan(m) == null)
        .toList();
    final available = <StorageMapping>[];
    for (final m in pending) {
      try {
        if (!m.automatic || await Directory(m.local).exists()) available.add(m);
      } catch (_) {
        // Keep a failed permission check visible in the mapping screen.
        available.add(m);
      }
      if (server != Nas.current || busy || manager.path != base) return;
    }
    available.removeWhere((m) => manager.mappings.lastScan(m) != null);
    if (available.isNotEmpty) await scan(available, automatic: true);
  }

  Future<bool> scan(
    List<StorageMapping> mappings, {
    bool force = false,
    bool automatic = false,
  }) async {
    if (busy || server != Nas.current) return false;
    busy = true;
    _cancel = false;
    final base = manager.path;
    status = '正在识别本地漫画…';
    notifyListeners();
    final watch = Stopwatch()..start();
    int unchanged = 0,
        count = 0,
        matched = 0,
        other = 0,
        removed = 0,
        found = 0;
    final issues = <String, int>{};
    String? sample;
    void add(String reason, int n) {
      if (n > 0) issues[reason] = (issues[reason] ?? 0) + n;
    }

    StorageMapping? current;
    try {
      for (final m in mappings) {
        current = m;
        final beforeIssues = issues.values.fold<int>(0, (a, b) => a + b);
        void check() {
          if (_cancel) throw '扫描已停止，保留已完成的关联';
          if (server != Nas.current ||
              server.cacheScope != m.scope ||
              base != manager.path) {
            throw '连接或下载目录已切换，请重新扫描';
          }
        }

        check();
        if (!await Directory(m.local).exists()) {
          if (!m.automatic) {
            add('目录不可用', 1);
            sample ??= m.local;
          }
          if (!m.automatic) manager.mappings.finishScan(m, success: false);
          // A missing automatic root might appear when a card is mounted.
          continue;
        }
        found++;
        final overrides = m.automatic
            ? manager.mappings.list(m.scope)
            : <StorageMapping>[];
        final old = manager.mappings.tracked(m);
        final scanner = MappingScanner(
          server,
          m,
          check: check,
          overrides: overrides,
          checkpoints: manager.mappings,
          reuseKnown: automatic,
          force: force,
          status: (s) {
            if (watch.elapsedMilliseconds > 250) {
              status = '已关联 $matched 章 · $s';
              notifyListeners();
              watch.reset();
            }
          },
        );
        await for (final folder in scanner.scan()) {
          check();
          final name = folder.folder.isEmpty
              ? server.name
              : roots[folder.folder] ?? folder.folder.split('/').last;
          final result = manager.indexFolder(m, folder, name);
          if (result != null) {
            add(result, 1);
            continue;
          }
          scanner.acknowledge(folder);
          count++;
          final n = folder.chapters.where((c) => c.matched).length;
          matched += n;
          other += folder.chapters.length - n;
        }
        check();
        if (scanner.errors == 0 && scanner.skipped == 0) {
          await m.directory(m.remote);
          for (final e in old.entries) {
            if (scanner.visited.contains(e.key) ||
                overrides.any((v) => v.includes(e.key)) ||
                manager.isDownloading(e.value, ComicType.local)) {
              continue;
            }
            final comic = manager.find(e.value, ComicType.local);
            if (comic == null || !comic.isMapped) continue;
            // An empty provider listing may mean permission was lost.
            if (!await Directory(comic.baseDir).exists()) continue;
            bool remaining = false;
            for (final path in manager.mappings.files(e.value).values) {
              if (await File(path).exists()) {
                remaining = true;
                break;
              }
            }
            check();
            if (remaining || manager.isDownloading(e.value, ComicType.local)) {
              continue;
            }
            manager.remove(e.value, ComicType.local);
            removed++;
          }
        }
        unchanged += scanner.unchanged;
        add('空文件', scanner.empty);
        add('超过 1 GiB', scanner.oversize);
        add('未写完', scanner.partial);
        add('重复章节', scanner.duplicates);
        add('其他书库', scanner.foreign);
        add('大小或编号冲突', scanner.conflicts);
        add('无法读取', scanner.unreadable);
        add('核对失败', scanner.errors);
        sample ??= scanner.firstFailure;
        check();
        manager.mappings.finishScan(
          m,
          success: issues.values.fold<int>(0, (a, b) => a + b) == beforeIssues,
        );
      }
      status = [
        if (found == 0)
          '未找到同名本地目录'
        else if (count == 0 && removed == 0 && unchanged > 0 && issues.isEmpty)
          '没有新增或移除的文件'
        else
          '已核对 $count 个目录',
        if (unchanged > 0) '沿用 $unchanged 个目录的记录',
        if (matched > 0) '已关联 $matched 章',
        if (other > 0) '仅本地 $other 章',
        if (removed > 0) '失效记录 $removed 条',
        for (final e in issues.entries) '${e.key} ${e.value} 项',
        if (sample != null) '请检查 $sample',
      ].join(' · ');
      return sample == null;
    } catch (e) {
      if (server == Nas.current && base == manager.path && current != null) {
        manager.mappings.finishScan(current, success: false);
        if (_cancel && automatic) {
          for (final m in mappings) {
            if (manager.mappings.lastScan(m) == null) {
              manager.mappings.finishScan(m, success: false);
            }
          }
        }
      }
      status = e is String ? e : '扫描中断，请检查目录授权和连接';
      return false;
    } finally {
      busy = false;
      notifyListeners();
    }
  }
}

class StorageMappings extends StatefulWidget {
  final LibraryConnection server;
  final Map<String, String> roots;
  final String folder;
  final StorageScan run;
  const StorageMappings(
    this.server,
    this.roots,
    this.folder,
    this.run, {
    super.key,
  });
  @override
  State<StorageMappings> createState() => _StorageMappingsState();
}

class _StorageMappingsState extends State<StorageMappings> {
  final manager = LocalManager();
  late final scope = widget.server.cacheScope;
  MappingStore get store => manager.mappings;
  StorageScan get run => widget.run;
  bool choosing = false;
  bool get busy => choosing || run.busy;
  set status(String value) => run.status = value;
  String get status => run.status;
  @override
  void initState() {
    super.initState();
    run.addListener(refresh);
  }

  void refresh() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    run.removeListener(refresh);
    super.dispose();
  }

  String label(String folder) {
    if (!widget.server.bridge) return folder.isEmpty ? 'WebDAV 根目录' : folder;
    final parts = folder.split('/');
    parts[0] = widget.roots[parts.first] ?? parts.first;
    return parts.join(' / ');
  }

  void check() {
    if (!mounted) throw '扫描已停止，保留已完成的关联';
    if (widget.server != Nas.current || widget.server.cacheScope != scope) {
      throw '连接已切换，请重新打开目录映射';
    }
  }

  bool inUse(String remote) {
    final m = StorageMapping(scope, remote, '');
    return manager.downloadingTasks.whereType<LibraryDownloadTask>().any(
      (t) =>
          t.scope == scope &&
          t.storageFolder != null &&
          m.includes(t.storageFolder!),
    );
  }

  Future<void> choose(String remote) async {
    setState(() => choosing = true);
    try {
      final dir = await DirectoryPicker().pickDirectory();
      if (dir == null) return;
      check();
      if (inUse(remote)) throw '该目录仍有下载任务，请完成后再修改映射';
      final m = StorageMapping(scope, remote, dir.path);
      await m.directory(remote);
      check();
      store.save(m);
      await run.scan([m]);
    } catch (e) {
      status = e is String ? e : '无法访问所选目录，请检查文件权限';
    } finally {
      if (mounted) setState(() => choosing = false);
    }
  }

  Future<void> unlink(StorageMapping m) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('恢复自动映射？'),
        content: const Text('保留原文件，恢复使用本地下载目录下的同名文件夹。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(c),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(c, true),
            child: const Text('恢复'),
          ),
        ],
      ),
    );
    if (ok == true && mounted) {
      setState(() {
        if (inUse(m.remote)) {
          status = '该目录仍有下载任务，请完成后再解除映射';
          return;
        }
        store.unlink(m);
        status = '已恢复自动映射，请扫描变动以更新书库';
      });
    }
  }

  String lastCheck(StorageMapping m) {
    final last = store.lastScan(m);
    if (last == null) return '尚未发现本地目录';
    if (last == 0) return '未全部完成，可继续扫描';
    final date = DateTime.fromMillisecondsSinceEpoch(last);
    return '上次完成 ${date.toString().substring(0, 16)}';
  }

  @override
  Widget build(BuildContext context) {
    final maps = run.plan;
    final choices = widget.folder.isEmpty && widget.server.bridge
        ? widget.roots.keys
        : [widget.folder];
    return Scaffold(
      appBar: AppBar(title: const Text('目录映射')),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            const Text(
              '首次自动识别同名目录。手动增删文件后，点「扫描变动」。同名替换、服务器改名或重新关联时，使用「完整核对」。扫描不会复制或解压漫画。',
            ),
            const SizedBox(height: 8),
            ListTile(title: const Text('本地下载目录'), subtitle: Text(manager.path)),
            for (final folder in choices)
              if (!maps.any(
                (m) => m.remote == folder || !m.automatic && m.includes(folder),
              ))
                ListTile(
                  leading: const Icon(Icons.create_new_folder_outlined),
                  title: Text('映射「${label(folder)}」'),
                  subtitle: const Text('选择 TF 卡或本机文件夹'),
                  onTap: busy ? null : () => choose(folder),
                ),

            const Divider(height: 24),
            if (busy) const LinearProgressIndicator(),
            if (status.isNotEmpty)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 12),
                child: Text(status),
              ),
            if (run.busy)
              TextButton(onPressed: run.stop, child: const Text('停止扫描'))
            else if (!choosing && maps.isNotEmpty)
              FilledButton.tonal(
                onPressed: () => run.scan(maps),
                child: const Text('扫描全部目录的变动'),
              ),
            for (final m in maps)
              Card(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    ListTile(
                      title: Text(
                        '${label(m.remote)} · ${m.automatic ? "自动" : "自定义"}',
                      ),
                      subtitle: Text('${m.local}\n${lastCheck(m)}'),
                    ),
                    Wrap(
                      children: [
                        TextButton(
                          onPressed: busy ? null : () => choose(m.remote),
                          child: Text(m.automatic ? '自定义目录' : '更换目录'),
                        ),
                        if (!m.automatic)
                          TextButton(
                            onPressed: busy ? null : () => unlink(m),
                            child: const Text('恢复自动'),
                          ),
                        FilledButton.tonal(
                          onPressed: busy ? null : () => run.scan([m]),
                          child: const Text('扫描变动'),
                        ),
                        TextButton(
                          onPressed: busy
                              ? null
                              : () => run.scan([m], force: true),
                          child: const Text('完整核对'),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
          ],
        ),
      ),
    );
  }
}
