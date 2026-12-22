import 'dart:async';
import 'package:flutter/material.dart';
import 'package:venera/network/nas.dart';
import 'package:venera/network/bridge_transfer.dart';
import 'package:venera/utils/io.dart';

class BridgeJobsPage extends StatefulWidget {
  const BridgeJobsPage({super.key});
  @override
  State<BridgeJobsPage> createState() => _BridgeJobsPageState();
}

class _BridgeJobsPageState extends State<BridgeJobsPage>
    with WidgetsBindingObserver {
  final server = Nas.current!;
  List<Map> rows = [];
  String? error;
  DateTime? updated;
  int total = 0;
  bool busy = false, foreground = true, checked = false;
  Timer? timer;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    refresh();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    foreground = state == AppLifecycleState.resumed;
    if (foreground) {
      refresh();
    } else {
      timer?.cancel();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    timer?.cancel();
    super.dispose();
  }

  Future<void> refresh() async {
    if (busy || !foreground || !mounted) return;
    timer?.cancel();
    setState(() => busy = true);
    var repeat = true;
    try {
      if (server != Nas.current) {
        repeat = false;
        throw '漫画库已切换，请重新打开';
      }
      if (!checked) {
        await server.libraries();
        if (!server.transferStatus) {
          repeat = false;
          throw '当前接收服务不支持任务列表，请升级 Bridge。仍可在下载队列查看当前章节进度。';
        }
        checked = true;
      }
      final result = await server.json('POST', '/status/tasks', {});
      rows = List<Map>.from(result['tasks']);
      total = result['total'] as int;
      updated = DateTime.now();
      error = null;
    } catch (e) {
      error = e is String ? e : '无法获取服务器任务，请检查网络';
    } finally {
      if (mounted) {
        setState(() => busy = false);
        if (repeat && foreground) {
          timer = Timer(Duration(seconds: error == null ? 2 : 8), refresh);
        }
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final time = updated?.toLocal().toString().substring(11, 19);
    return Scaffold(
      appBar: AppBar(
        title: const Text('服务器任务'),
        actions: [
          IconButton(
            onPressed: busy ? null : refresh,
            tooltip: '刷新',
            icon: const Icon(Icons.refresh),
          ),
        ],
      ),
      body: SafeArea(
        child: RefreshIndicator(
          onRefresh: refresh,
          child: ListView(
            physics: const AlwaysScrollableScrollPhysics(),
            padding: const EdgeInsets.all(16),
            children: [
              if (time == null && busy) const LinearProgressIndicator(),
              if (error != null)
                Text(error!, style: TextStyle(color: colors.error)),
              if (time != null)
                Text(
                  '${server.name} · ${error == null ? "更新于" : "上次更新"} $time',
                  style: Theme.of(context).textTheme.bodyMedium,
                ),
              if (time != null)
                Text(
                  '显示未完成任务和最近 20 个完成章节${total > rows.length ? "（仅显示前 100 项）" : ""}',
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              if (rows.isEmpty && time != null)
                const Padding(
                  padding: EdgeInsets.all(32),
                  child: Center(child: Text('服务器暂无任务')),
                ),
              for (final row in rows) _job(row, colors),
            ],
          ),
        ),
      ),
    );
  }

  Widget _job(Map row, ColorScheme colors) {
    final count = row['count'] as int;
    final saved = row['saved'] as int;
    final concurrency = pageConcurrency(row);
    final failed = row['phase'] == 'failed';
    final done = row['phase'] == 'done';
    final color = failed
        ? colors.error
        : done
        ? colors.secondary
        : colors.primary;
    final stamp = DateTime.fromMillisecondsSinceEpoch(
      (row['updated'] as int) * 1000,
    ).toLocal().toString().substring(5, 19);
    return Card(
      margin: const EdgeInsets.only(top: 12),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(row['title'], style: Theme.of(context).textTheme.titleMedium),
            Text(
              '第 ${row["number"]} 章 · ${row["chapter"]}',
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
            ),
            const SizedBox(height: 12),
            Wrap(
              spacing: 10,
              children: [
                Text(
                  bridgePhase(row),
                  style: TextStyle(color: color, fontWeight: FontWeight.bold),
                ),
                Text('$saved/$count 页 · ${bytesToReadableString(row["size"])}'),
              ],
            ),
            const SizedBox(height: 8),
            LinearProgressIndicator(
              value: count > 0 ? (saved / count).clamp(0.0, 1.0) : null,
              color: color,
            ),
            const SizedBox(height: 8),
            if (failed) Text(bridgeError(row), style: TextStyle(color: color)),
            if (concurrency.isNotEmpty) ...[
              Text(concurrency),
              if ((row['inFlight'] as List).isNotEmpty)
                Text('正在请求第 ${(row["inFlight"] as List).join("、")} 页'),
            ] else if (row['phase'] == 'downloading' && row['page'] != 0)
              Text('正在请求第 ${row["page"]} 页'),
            Text('最近进展 $stamp', style: Theme.of(context).textTheme.bodySmall),
          ],
        ),
      ),
    );
  }
}
