import 'package:flutter/material.dart';

class ChapterSelection extends StatefulWidget {
  const ChapterSelection({
    super.key,
    required this.titles,
    required this.downloaded,
    required this.onConfirm,
    this.labels = const {},
    this.elsewhere = const {},
    this.destination,
    this.selectMissing = false,
  });
  final Map<int, String> labels;
  final Set<int> elsewhere;
  final String? destination;
  final bool selectMissing;
  final List<String> titles;
  final Set<int> downloaded;
  final ValueChanged<List<int>> onConfirm;

  @override
  State<ChapterSelection> createState() => _ChapterSelectionState();
}

class _ChapterSelectionState extends State<ChapterSelection> {
  late final selected = widget.selectMissing ? {...available} : <int>{};
  late final available = {
    for (var i = 0; i < widget.titles.length; i++)
      if (!widget.downloaded.contains(i) && !widget.elsewhere.contains(i)) i,
  };

  @override
  Widget build(BuildContext context) {
    final all = available.isNotEmpty && selected.containsAll(available);
    return Column(
      children: [
        if (widget.destination != null)
          ListTile(
            dense: true,
            title: Text(
              widget.destination!,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
            ),
            subtitle: Text(
              [
                '已保存或不可选 ${widget.downloaded.length} 章',
                '可补齐 ${available.length} 章',
                if (widget.elsewhere.isNotEmpty)
                  '其他位置已有 ${widget.elsewhere.length} 章，另存请手动勾选',
              ].join(' · '),
            ),
          ),
        Expanded(
          child: ListView.builder(
            padding: EdgeInsets.zero,
            itemCount: widget.titles.length,
            itemBuilder: (context, i) {
              final locked = widget.downloaded.contains(i);
              return CheckboxListTile(
                title: Text(widget.titles[i]),
                secondary: locked && !widget.labels.containsKey(i)
                    ? const Text('已下载')
                    : null,
                subtitle: widget.labels.containsKey(i)
                    ? Text(widget.labels[i]!)
                    : null,
                value: locked || selected.contains(i),
                onChanged: locked
                    ? null
                    : (v) => setState(() {
                        if (v == true) {
                          selected.add(i);
                        } else {
                          selected.remove(i);
                        }
                      }),
              );
            },
          ),
        ),
        const Divider(height: 1),
        SafeArea(
          top: false,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
            child: Row(
              children: [
                Expanded(
                  child: TextButton(
                    onPressed: available.isEmpty
                        ? null
                        : () => setState(() {
                            if (all) {
                              selected.clear();
                            } else {
                              selected.addAll(available);
                            }
                          }),
                    child: Text(all ? '取消全选' : '全选'),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  flex: 2,
                  child: FilledButton(
                    onPressed: selected.isEmpty
                        ? null
                        : () => widget.onConfirm(selected.toList()..sort()),
                    child: Text('下载选中（${selected.length}）'),
                  ),
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }
}
