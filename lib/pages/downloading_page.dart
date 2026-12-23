import 'package:venera/network/nas.dart';
import 'bridge_jobs_page.dart';
import 'package:flutter/material.dart';
import 'package:venera/components/components.dart';
import 'package:venera/foundation/app.dart';
import 'package:venera/foundation/image_provider/cached_image.dart';
import 'package:venera/foundation/local.dart';
import 'package:venera/network/download.dart';
import 'package:venera/pages/library_page.dart';
import 'package:venera/utils/io.dart';
import 'package:venera/utils/translations.dart';

class DownloadingPage extends StatefulWidget {
  const DownloadingPage({super.key, this.fromLibrary = false});
  final bool fromLibrary;

  @override
  State<DownloadingPage> createState() => _DownloadingPageState();
}

class _DownloadingPageState extends State<DownloadingPage> {
  DownloadTask? firstTask;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    firstTask?.removeListener(update);
    firstTask = LocalManager().downloadingTasks.firstOrNull;
    firstTask?.addListener(update);
  }

  @override
  void initState() {
    LocalManager().addListener(update);
    Nas.changed.addListener(update);
    super.initState();
  }

  @override
  void dispose() {
    LocalManager().removeListener(update);
    Nas.changed.removeListener(update);
    firstTask?.removeListener(update);
    super.dispose();
  }

  void update() {
    var currentFirstTask = LocalManager().downloadingTasks.firstOrNull;
    if (currentFirstTask != firstTask) {
      firstTask?.removeListener(update);
      firstTask = currentFirstTask;
      firstTask?.addListener(update);
    }
    if (mounted) {
      setState(() {});
    }
  }

  @override
  Widget build(BuildContext context) {
    return PopUpWidgetScaffold(
      title: "下载队列",
      tailing: [
        if (Nas.current?.bridge == true)
          TextButton.icon(
            onPressed: () => Navigator.of(
              context,
            ).push(MaterialPageRoute(builder: (_) => const BridgeJobsPage())),
            icon: const Icon(Icons.dns_outlined, size: 18),
            label: const Text('服务器任务'),
          ),
      ],
      body: LocalManager().downloadingTasks.isEmpty
          ? ListenableBuilder(
              listenable: Nas.changed,
              builder: (context, _) => ListView(
                padding: const EdgeInsets.all(16),
                children: [
                  const SizedBox(height: 16),
                  Icon(
                    Icons.task_alt,
                    size: 38,
                    color: Theme.of(context).colorScheme.primary,
                  ),
                  const SizedBox(height: 12),
                  const Center(child: Text('本机队列为空')),
                  const SizedBox(height: 24),
                  if (Nas.recent.isNotEmpty) ...[
                    const Text('最近入库'),
                    for (final e in Nas.recent)
                      ListTile(
                        leading: const Icon(Icons.folder_outlined),
                        title: Text(
                          e['title'],
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                        subtitle: Text("${e['time']}  ·  ${e['path']}"),
                      ),
                  ],
                  if (Nas.current != null && !widget.fromLibrary) ...[
                    FilledButton.icon(
                      onPressed: () {
                        Navigator.of(context).pop();
                        App.rootContext.to(() => const LibraryPage());
                      },
                      icon: const Icon(Icons.auto_stories_outlined),
                      label: const Text('打开漫画库'),
                    ),
                    const SizedBox(height: 8),
                  ],
                  OutlinedButton.icon(
                    onPressed: Nas.configure,
                    icon: const Icon(Icons.tune),
                    label: const Text("服务器设置"),
                  ),
                ],
              ),
            )
          : ListView.builder(
              itemCount: LocalManager().downloadingTasks.length + 1,
              itemBuilder: (BuildContext context, int i) {
                if (i == 0) {
                  return buildTop();
                }
                i--;

                return _DownloadTaskTile(
                  key: ValueKey(LocalManager().downloadingTasks[i]),
                  task: LocalManager().downloadingTasks[i],
                );
              },
            ),
    );
  }

  Widget buildTop() {
    int speed = 0;
    if (LocalManager().downloadingTasks.isNotEmpty) {
      speed = LocalManager().downloadingTasks.first.speed;
    }
    var first = LocalManager().downloadingTasks.firstOrNull;
    return Container(
      height: 48,
      decoration: BoxDecoration(
        border: Border(
          bottom: BorderSide(
            color: context.colorScheme.outlineVariant,
            width: 0.6,
          ),
        ),
      ),
      child: Row(
        children: [
          if (first?.isPaused == true && first?.isError != true)
            Text("Paused".tl, style: ts.s18.bold)
          else if (first is NasTask && first.relayReason != null)
            Text('等待确认', style: ts.s18.bold)
          else if (first?.isError == true)
            Text("Error".tl, style: ts.s18.bold)
          else if (first is NasTask && first.serverRunning)
            Text('服务器下载中', style: ts.s18.bold)
          else
            Text(
              speed == 0 ? "正在处理" : "${bytesToReadableString(speed)}/s",
              style: ts.s18.bold,
            ),
          const Spacer(),
          if (first?.isPaused == true || first?.isError == true)
            OutlinedButton(
              child: Row(
                children: [
                  const Icon(Icons.play_arrow, size: 18),
                  const SizedBox(width: 4),
                  Text(first?.isError == true ? "重试" : "Start".tl),
                ],
              ),
              onPressed: () {
                first!.resume();
              },
            )
          else if (first != null)
            OutlinedButton(
              child: Row(
                children: [
                  const Icon(Icons.pause, size: 18),
                  const SizedBox(width: 4),
                  Text("Pause".tl),
                ],
              ),
              onPressed: () {
                first.pause();
              },
            ),
        ],
      ).paddingHorizontal(16),
    );
  }
}

class _DownloadTaskTile extends StatefulWidget {
  const _DownloadTaskTile({required this.task, super.key});

  final DownloadTask task;

  @override
  State<_DownloadTaskTile> createState() => _DownloadTaskTileState();
}

class _DownloadTaskTileState extends State<_DownloadTaskTile> {
  late DownloadTask task;

  @override
  void initState() {
    task = widget.task;
    task.addListener(update);
    super.initState();
  }

  @override
  void dispose() {
    task.removeListener(update);
    super.dispose();
  }

  @override
  void didUpdateWidget(covariant _DownloadTaskTile oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.task != widget.task) {
      task.removeListener(update);
      task = widget.task;
      task.addListener(update);
    }
  }

  void update() {
    setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final nas = task is NasTask ? task as NasTask : null;
    final first = LocalManager().downloadingTasks.firstOrNull == task;
    return Container(
      constraints: const BoxConstraints(minHeight: 136),
      padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 12),
      child: Row(
        children: [
          Container(
            width: 82,
            height: 120,
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(8),
              color: context.colorScheme.primaryContainer,
            ),
            clipBehavior: Clip.antiAlias,
            child: widget.task.cover == null
                ? widget.task is LibraryDownloadTask
                      ? const Icon(
                          Icons.download_for_offline_outlined,
                          size: 32,
                        )
                      : null
                : Image(
                    image: CachedImageProvider(widget.task.cover!),
                    filterQuality: FilterQuality.medium,
                    fit: BoxFit.cover,
                  ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        widget.task is NasTask
                            ? "${widget.task.title}\n${(widget.task as NasTask).dest.display}"
                            : widget.task.title,
                        style: Theme.of(context).textTheme.bodyMedium,
                        maxLines: 2,
                      ),
                    ),
                    MenuButton(
                      entries: [
                        MenuEntry(
                          icon: Icons.close,
                          text: "Cancel".tl,
                          onClick: () {
                            widget.task.cancel();
                          },
                        ),
                        MenuEntry(
                          icon: Icons.vertical_align_top,
                          text: "Move To First".tl,
                          onClick: () {
                            LocalManager().moveToFirst(widget.task);
                          },
                        ),
                      ],
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                if (!task.isPaused || task.isError || nas != null && first)
                  Text(
                    task.message,
                    style: ts.s12.copyWith(
                      color: task.isError ? context.colorScheme.error : null,
                    ),
                  ),
                if (nas != null && first && nas.isError)
                  Wrap(
                    children: [
                      if (nas.relayReason != null)
                        TextButton.icon(
                          onPressed: () async {
                            final allow = await showDialog<bool>(
                              context: context,
                              builder: (ctx) => AlertDialog(
                                title: const Text('允许本章使用手机流量？'),
                                content: const Text(
                                  '手机会下载缺少的图片，再上传到接收服务。建议使用 Wi-Fi。本次选择只对这一章生效。',
                                ),
                                actions: [
                                  TextButton(
                                    onPressed: () => Navigator.pop(ctx, false),
                                    child: const Text('保持暂停'),
                                  ),
                                  FilledButton(
                                    onPressed: () => Navigator.pop(ctx, true),
                                    child: const Text('允许本章中转'),
                                  ),
                                ],
                              ),
                            );
                            if (allow == true &&
                                mounted &&
                                LocalManager().downloadingTasks.firstOrNull ==
                                    nas) {
                              nas.approveRelay();
                            }
                          },
                          icon: const Icon(Icons.phone_android, size: 16),
                          label: const Text('手机中转本章'),
                        ),
                      if (nas.canRefresh)
                        TextButton(
                          onPressed: () async {
                            final confirmed = await showDialog<bool>(
                              context: context,
                              builder: (ctx) => AlertDialog(
                                title: const Text('重新申请图片？'),
                                content: const Text(
                                  '只有图片地址过期时才需要此操作。图源可能再次扣除整章额度。',
                                ),
                                actions: [
                                  TextButton(
                                    onPressed: () => Navigator.pop(ctx, false),
                                    child: const Text('取消'),
                                  ),
                                  TextButton(
                                    onPressed: () => Navigator.pop(ctx, true),
                                    child: const Text('重新申请'),
                                  ),
                                ],
                              ),
                            );
                            if (confirmed == true &&
                                mounted &&
                                LocalManager().downloadingTasks.firstOrNull ==
                                    nas) {
                              nas.refreshChapter();
                            }
                          },
                          child: const Text('重新申请图片'),
                        ),
                    ],
                  ),
                const SizedBox(height: 4),
                LinearProgressIndicator(value: widget.task.progress),
                const SizedBox(height: 8),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
