import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:venera/foundation/app.dart';
import 'package:venera/foundation/appdata.dart';
import 'package:venera/foundation/comic_source/comic_source.dart';

import 'package:venera/foundation/local.dart';
import 'library_connection.dart';
import 'nas_paths.dart';
import 'storage_browser.dart';
part 'nas_config.dart';

class Nas {
  static LibraryConnection? current;
  static bool get local =>
      current?.canUpload != true || appdata.implicitData['nasLocal'] == true;
  static String get downloadLabel => local
      ? '下载到手机'
      : current!.davOnly
      ? '保存到 WebDAV'
      : '下载到服务器';
  static String get name => current?.name ?? '下载服务器';
  static final changed = ValueNotifier<int>(0);
  static File get _file => File('${App.dataPath}/library-server.json');
  static Future<void> init() async {
    if (_file.existsSync()) {
      current = LibraryConnection(
        Map<String, String>.from(jsonDecode(await _file.readAsString())),
      );
      final loaded = current!;
      if (loaded.identity.isEmpty) {
        // Persist the first verified ID for upgrades even when the user never
        // opens Settings. A later URL change can happen off the old network.
        loaded.onIdentityResolved = () {
          if (current != loaded) return;
          try {
            final temp = File('${_file.path}.identity');
            temp.writeAsStringSync(jsonEncode(loaded.data), flush: true);
            temp.renameSync(_file.path);
            loaded.onIdentityResolved = null;
          } on FileSystemException {
            // Retry on the next successful connection.
          }
        };
      }
      return;
    }
    // Accept a signed endpoint from the early paired builds, never an unsigned URL.
    final legacy = File('${App.dataPath}/nas.token');
    final migration = File('${App.externalStoragePath}/bridge-migration.json');
    if (legacy.existsSync() && migration.existsSync()) {
      final body = jsonDecode(await migration.readAsString());
      final key = legacy.readAsStringSync().trim();
      if (Hmac(
            sha256,
            utf8.encode(key),
          ).convert(utf8.encode(body['payload'])).toString() !=
          body['mac']) {
        return;
      }
      final data = Map<String, String>.from(jsonDecode(body['payload']));
      data['token'] = key;
      final server = LibraryConnection(data);
      await server.libraries();
      await _file.writeAsString(jsonEncode(data), flush: true);
      current = server;
      await migration.delete();
      await legacy.delete();
    }
  }

  static Future<void> disconnect() async {
    if (LocalManager().downloadingTasks.isNotEmpty) throw '请先完成或取消下载任务';
    if (_file.existsSync()) _file.deleteSync();
    current?.close();
    current = null;
    appdata.implicitData.removeWhere((k, v) => k.startsWith('nas'));
    appdata.writeImplicitData();
    changed.value++;
  }

  static Future<void> save(LibraryConnection server) async {
    final previous = current;
    // An older installation may only have a URL. Resolve it once when possible.
    if (previous != null &&
        previous.identity.isEmpty &&
        previous.url != server.url) {
      try {
        await previous.libraries().timeout(const Duration(seconds: 5));
      } catch (_) {}
    }
    if (LocalManager().downloadingTasks.isNotEmpty) throw '队列有任务，暂时无法更换连接';
    final tmp = File('${_file.path}.tmp');
    await tmp.writeAsString(jsonEncode(server.data), flush: true);
    await tmp.rename(_file.path);
    if (previous == null || !server.sameStorage(previous)) {
      final data = appdata.implicitData;
      final archives = Map<String, dynamic>.from(data['nasServerPaths'] ?? {});
      if (previous != null) {
        archives[previous.cacheScope] = {
          for (final k in ['nasPathHistory', 'nasDestinations'])
            if (data[k] is Map) k: data[k],
        };
      }
      data.removeWhere((k, v) => k.startsWith('nas'));
      final restored = archives.remove(server.cacheScope);
      if (restored is Map) {
        for (final k in ['nasPathHistory', 'nasDestinations']) {
          if (restored[k] is Map) data[k] = restored[k];
        }
      }
      while (archives.length > 8) {
        archives.remove(archives.keys.first);
      }
      data['nasServerPaths'] = archives;
      appdata.writeImplicitData();
    }
    current?.close();
    current = server;
    changed.value++;
  }

  static Future<bool> configure() async =>
      await App.rootNavigatorKey.currentState!.push<bool>(
        MaterialPageRoute(builder: (_) => const ServerPage()),
      ) ??
      false;
  static Future<Map<String, dynamic>> call(
    String path, [
    Object body = const {},
  ]) async {
    if (current?.bridge != true) throw '请先配置接收服务';
    return Map<String, dynamic>.from(await current!.json('POST', path, body));
  }

  static NasPath? destinationFor(String source, String id) {
    final saved = appdata.implicitData['nasDestinations'];
    if (saved is! Map) return null;
    final entry = saved['$source:$id'];
    return entry is Map ? NasPath.fromJson(entry) : null;
  }

  static bool otherServerHas(String source, String id) {
    final archives = appdata.implicitData['nasServerPaths'];
    if (archives is! Map) return false;
    return archives.values.whereType<Map>().any(
      (entry) => entry.values.whereType<Map>().any(
        (map) => map.containsKey('$source:$id'),
      ),
    );
  }

  static List<NasPath> knownPaths(String source, String id) {
    final saved = appdata.implicitData['nasPathHistory'];
    final entries = saved is Map ? saved['$source:$id'] : null;
    return [
      if (destinationFor(source, id) case final previous?) previous,
      if (entries is List) ...entries.whereType<Map>().map(NasPath.fromJson),
    ];
  }

  static void rememberPath(NasPath path, String source, String id) {
    final history = Map<String, dynamic>.from(
      appdata.implicitData['nasPathHistory'] ?? {},
    );
    final paths = <String, NasPath>{path.locationKey: path};
    for (final previous in knownPaths(source, id)) {
      paths.putIfAbsent(previous.locationKey, () => previous);
    }
    history['$source:$id'] = paths.values
        .take(8)
        .map((e) => e.toJson())
        .toList();
    appdata.implicitData['nasPathHistory'] = history;
    appdata.writeImplicitData();
  }

  static Future<void> record(
    String title,
    NasPath path,
    String source,
    String id,
  ) async {
    if (current case final server?) StorageBrowser(server).invalidate();
    rememberPath(path, source, id);
    final paths = Map<String, dynamic>.from(
      appdata.implicitData['nasDestinations'] ?? {},
    );
    paths['$source:$id'] = path.toJson();
    appdata.implicitData['nasDestinations'] = paths;
    final entries = recent;
    entries.removeWhere(
      (e) => e['title'] == title && e['path'] == path.display,
    );
    entries.insert(0, {
      'title': title,
      'path': path.display,
      'time': DateTime.now()
          .toIso8601String()
          .substring(5, 16)
          .replaceFirst('T', ' '),
    });
    appdata.implicitData['nasRecent'] = entries.take(12).toList();
    appdata.writeImplicitData();
    changed.value++;
  }

  static List<Map> get recent =>
      List<Map>.from(appdata.implicitData['nasRecent'] ?? []);
  static String folder(String s) => libraryFolder(s);

  static String seriesTitle(ComicSource source, String id, String title) =>
      seriesFolder(source.key, id, title);

  static String get saved => [
    appdata.implicitData['nasLabel'],
    appdata.implicitData['nasSub'],
  ].whereType<String>().where((s) => s.isNotEmpty).join('/');
  static Future<void> chooseDefault(BuildContext context) async {
    final action = await showDialog<String>(
      context: context,
      builder: (ctx) => SimpleDialog(
        title: const Text('默认下载位置'),
        children: [
          ListTile(
            leading: const Icon(Icons.smartphone),
            title: const Text('手机本地'),
            subtitle: const Text('离线阅读，无需服务器'),
            trailing: local ? const Icon(Icons.check) : null,
            onTap: () => Navigator.pop(ctx, 'local'),
          ),
          if (current?.canUpload == true)
            ListTile(
              leading: const Icon(Icons.cloud_upload_outlined),
              title: Text(name),
              subtitle: Text(saved.isEmpty ? '选择下载目录' : saved),
              trailing: local ? null : const Icon(Icons.check),
              onTap: () => Navigator.pop(ctx, 'remote'),
            ),
          ListTile(
            leading: const Icon(Icons.settings_outlined),
            title: Text(current == null ? '连接漫画库' : '连接设置'),
            subtitle: const Text('Komga、WebDAV 或接收服务'),
            onTap: () => Navigator.pop(ctx, 'setup'),
          ),
        ],
      ),
    );
    if (action == null || !context.mounted) return;
    if (action == 'setup') {
      await configure();
      return;
    }
    if (action == 'remote' && await choose(context, settings: true) == null) {
      return;
    }
    appdata.implicitData['nasLocal'] = action == 'local';
    appdata.writeImplicitData();
    changed.value++;
  }

  static Future<NasPath?> choose(
    BuildContext context, {
    String? title,
    bool settings = false,
  }) async {
    Map<String, String> roots;
    try {
      if (current == null && !await configure()) return null;
      roots = await current!.libraries();
      if (roots.isEmpty) throw '服务器暂无可用漫画库';
    } catch (e) {
      if (context.mounted) context.showMessage(message: '$e');
      return null;
    }
    if (!context.mounted) return null;
    final result = await showDialog<NasPath>(
      context: context,
      builder: (_) => _Picker(roots, title, settings),
    );
    if (result != null) {
      appdata.implicitData.addAll({
        'nasRoot': result.root,
        'nasLabel': roots[result.root],
        'nasDav_${result.root}': result.prefix,
        'nasSub': result.sub,
      });
      appdata.writeImplicitData();
      changed.value++;
    }
    return result;
  }
}

class NasPath {
  final String root, sub, series, prefix, label;
  const NasPath(
    this.root,
    this.sub,
    this.series, [
    this.prefix = '',
    this.label = '',
  ]);
  String get relative => [sub, series].where((s) => s.isNotEmpty).join('/');
  String get davDirectory =>
      [prefix, relative].where((s) => s.isNotEmpty).join('/');
  String get locationKey =>
      currentIsBridge ? jsonEncode([root, relative]) : davDirectory;
  bool get currentIsBridge => Nas.current?.bridge == true;
  String get targetLabel =>
      currentIsBridge ? display : 'WebDAV / $davDirectory';
  String get display => [
    label.isEmpty ? root : label,
    relative,
  ].where((s) => s.isNotEmpty).join('/');
  NasPath forTitle(String name) =>
      NasPath(root, sub, series.isEmpty ? name : series, prefix, label);
  Map<String, dynamic> toJson() => {
    'root': root,
    'sub': sub,
    'series': series,
    'prefix': prefix,
    'label': label,
  };
  NasPath.fromJson(Map j)
    : root = j['root'],
      sub = j['sub'],
      series = j['series'],
      prefix = j['prefix'] ?? '',
      label = j['label'] ?? '';
}

class _Picker extends StatefulWidget {
  final Map<String, String> roots;
  final String? title;
  final bool settings;
  const _Picker(this.roots, this.title, this.settings);
  @override
  State<_Picker> createState() => _PickerState();
}

class _PickerState extends State<_Picker> {
  late String? root = widget.roots.containsKey(appdata.implicitData['nasRoot'])
      ? appdata.implicitData['nasRoot']
      : widget.roots.keys.length == 1
      ? widget.roots.keys.first
      : null;
  late String prefix = appdata.implicitData['nasDav_$root'] ?? '';
  late String sub = appdata.implicitData['nasSub'] ?? '';
  late String series = widget.title ?? '';
  @override
  Widget build(BuildContext context) {
    final dir = NasPath(
      root ?? '',
      sub.trim(),
      series.trim(),
      prefix.trim(),
      widget.roots[root] ?? '',
    );
    final davPath = [
      dir.prefix,
      dir.relative,
    ].where((s) => s.isNotEmpty).join('/');
    final display = Nas.current!.bridge ? dir.display : 'WebDAV / $davPath';
    final valid =
        root != null &&
        (dir.prefix.isEmpty ||
            dir.prefix
                .split('/')
                .every(
                  (s) =>
                      s.isNotEmpty && !s.startsWith('.') && !s.contains('\\'),
                )) &&
        (widget.title == null ||
            (dir.series.isNotEmpty && !dir.series.contains('/'))) &&
        dir.relative.split('/').length <= (widget.title == null ? 9 : 10) &&
        (dir.relative.isEmpty ||
            dir.relative
                .split('/')
                .every(
                  (s) =>
                      s.isNotEmpty &&
                      s.trim() == s &&
                      !s.startsWith('.') &&
                      utf8.encode(s).length <= 200 &&
                      !RegExp(r'[\\:*?"<>|\x00-\x1f]').hasMatch(s),
                ));
    return AlertDialog(
      title: Text(widget.settings ? '默认下载位置' : '下载到 ${Nas.name}'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (Nas.current?.davOnly != true)
              DropdownButtonFormField<String>(
                initialValue: root,
                isExpanded: true,
                decoration: const InputDecoration(labelText: 'Komga 漫画库'),
                hint: const Text('请选择漫画库'),
                items: [
                  for (final e in widget.roots.entries)
                    DropdownMenuItem(value: e.key, child: Text(e.value)),
                ],
                onChanged: (v) => setState(() {
                  root = v;
                  prefix = appdata.implicitData['nasDav_$root'] ?? '';
                }),
              ),
            if (Nas.current?.bridge == false && Nas.current?.davOnly != true)
              TextFormField(
                key: ValueKey(root),
                initialValue: prefix,
                decoration: const InputDecoration(
                  labelText: '库在 WebDAV 下的相对目录',
                  helperText: '根目录就是这个库时可留空',
                ),
                onChanged: (s) => setState(() => prefix = s),
              ),
            const SizedBox(height: 12),
            TextFormField(
              initialValue: sub,
              decoration: const InputDecoration(
                labelText: '子目录（可留空）',
                hintText: '例如 连载/科幻',
              ),
              onChanged: (v) => setState(() => sub = v),
            ),
            if (widget.title != null)
              TextFormField(
                initialValue: series,
                decoration: const InputDecoration(labelText: '系列文件夹'),
                onChanged: (v) => setState(() => series = v),
              ),
            const SizedBox(height: 16),
            if (root != null)
              Text(
                '$display${widget.title == null ? '/〈书名〉' : ''}/',
                style: Theme.of(context).textTheme.bodySmall,
              ),
            if (root != null &&
                (dir.prefix.isEmpty ||
                    dir.prefix
                        .split('/')
                        .every(
                          (s) =>
                              s.isNotEmpty &&
                              !s.startsWith('.') &&
                              !s.contains('\\'),
                        )) &&
                !valid)
              const Text('请检查目录名，不能使用绝对路径、隐藏目录或特殊字符。'),
            if (!widget.settings)
              const Padding(
                padding: EdgeInsets.only(top: 10),
                child: Text(
                  '每章生成一个 CBZ。需要图源处理时，请保持应用运行。',
                  style: TextStyle(fontSize: 13),
                ),
              ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: valid ? () => Navigator.pop(context, dir) : null,
          child: Text(widget.settings ? '保存' : '开始下载'),
        ),
      ],
    );
  }
}
