part of 'nas.dart';

class ServerPage extends StatefulWidget {
  const ServerPage({super.key});
  @override
  State<ServerPage> createState() => _ServerPageState();
}

class _ServerPageState extends State<ServerPage> {
  late final fields = {
    for (final k in ['name', 'url', 'token', 'pin', 'dav', 'user', 'password'])
      k: TextEditingController(text: Nas.current?[k] ?? ''),
  };
  bool bridge = Nas.current?.bridge ?? true;
  bool plain = Nas.current?['plain'] == 'yes';
  bool busy = false;
  bool ok = false;
  String? message;
  Map<String, String> roots = {};
  @override
  void dispose() {
    for (final c in fields.values) {
      c.dispose();
    }
    super.dispose();
  }

  LibraryConnection candidate() => LibraryConnection({
    'mode': bridge ? 'bridge' : 'komga',
    'plain': plain ? 'yes' : 'no',
    for (final k in [
      'name',
      'url',
      'token',
      if (bridge) 'pin',
      if (!bridge) ...['dav', 'user', 'password'],
    ])
      k: k == 'password' ? fields[k]!.text : fields[k]!.text.trim(),
  });
  void reset() {
    setState(() {
      ok = false;
      message = null;
      roots = {};
    });
  }

  Future<void> test(bool save) async {
    FocusScope.of(context).unfocus();
    if (save && LocalManager().downloadingTasks.isNotEmpty) {
      setState(() {
        ok = false;
        message = '请等队列完成或取消任务后再更换连接';
      });
      return;
    }
    final server = candidate();
    setState(() {
      busy = true;
      message = null;
      ok = false;
    });
    try {
      final libs = await server.libraries();
      if (libs.isEmpty) throw '没有可访问的漫画库';
      if (!bridge) await server.checkDav();
      if (!mounted) return;
      if (save) {
        if (LocalManager().downloadingTasks.isNotEmpty) throw '队列有任务，暂时无法更换连接';
        await Nas.save(server);
        if (mounted) Navigator.pop(context, true);
      } else {
        setState(() {
          roots = libs;
          ok = true;
          message = '连接成功 · ${libs.length} 个漫画库';
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          message = e is String ? e : '连接失败，请检查 URL、认证与网络';
        });
      }
    } finally {
      if (server != Nas.current) server.close();
      if (mounted) setState(() => busy = false);
    }
  }

  Widget input(
    String key,
    String title,
    IconData icon, {
    String? hint,
    bool secret = false,
  }) {
    return Padding(
      padding: const EdgeInsets.only(top: 16),
      child: TextField(
        controller: fields[key],
        enabled: !busy,
        obscureText: secret,
        enableSuggestions: false,
        autocorrect: false,
        onChanged: (_) => reset(),
        decoration: InputDecoration(
          labelText: title,
          hintText: hint,
          prefixIcon: Icon(icon, size: 20),
          border: const OutlineInputBorder(),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(title: const Text('下载服务器')),
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 620),
            child: ListView(
              padding: const EdgeInsets.fromLTRB(20, 8, 20, 32),
              children: [
                SegmentedButton<bool>(
                  segments: const [
                    ButtonSegment(
                      value: true,
                      label: Text('接收服务'),
                      icon: Icon(Icons.dns_outlined),
                    ),
                    ButtonSegment(
                      value: false,
                      label: Text('Komga'),
                      icon: Icon(Icons.menu_book_outlined),
                    ),
                  ],
                  selected: {bridge},
                  onSelectionChanged: busy
                      ? null
                      : (s) {
                          if (s.first == bridge) return;
                          bridge = s.first;
                          for (final c in fields.values) {
                            c.clear();
                          }
                          plain = false;
                          reset();
                        },
                ),
                const SizedBox(height: 14),
                Text(
                  bridge
                      ? '服务器直接下载可用的图片。需要图源处理时，手机按页中转。'
                      : '用 Komga API 选择漫画库，通过 WebDAV 流式写入 CBZ。请将 WebDAV 指向漫画库目录或其父目录。',
                  style: TextStyle(
                    color: scheme.onSurfaceVariant,
                    height: 1.55,
                  ),
                ),
                input('name', '显示名称', Icons.label_outline, hint: '例如 家里的 NAS'),
                input(
                  'url',
                  bridge ? '接收服务 URL' : 'Komga URL',
                  Icons.link,
                  hint: 'https://example.org',
                ),
                input(
                  'token',
                  bridge ? '接收令牌' : 'Komga API Key',
                  Icons.key,
                  secret: true,
                ),
                if (bridge)
                  input(
                    'pin',
                    '自签名证书 SHA-256（可选）',
                    Icons.verified_user_outlined,
                  ),
                if (!bridge) ...[
                  input(
                    'dav',
                    'WebDAV 根目录 URL',
                    Icons.folder_outlined,
                    hint: 'https://example.org/dav',
                  ),
                  input('user', 'WebDAV 用户名', Icons.person_outline),
                  input(
                    'password',
                    'WebDAV 密码',
                    Icons.lock_outline,
                    secret: true,
                  ),
                ],
                if (fields['url']!.text.startsWith('http:') ||
                    (!bridge && fields['dav']!.text.startsWith('http:')))
                  CheckboxListTile(
                    contentPadding: EdgeInsets.zero,
                    title: const Text('允许明文 HTTP'),
                    subtitle: const Text('仅限可信网络。凭据与漫画内容将以明文发送。'),
                    value: plain,
                    onChanged: busy
                        ? null
                        : (v) {
                            plain = v ?? false;
                            reset();
                          },
                  ),
                if (message != null)
                  Container(
                    margin: const EdgeInsets.only(top: 16),
                    padding: const EdgeInsets.all(16),
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(16),
                      color: ok
                          ? scheme.secondaryContainer
                          : scheme.errorContainer,
                    ),
                    child: Text(
                      [message!, if (ok) roots.values.join('  ·  ')].join('\n'),
                      style: TextStyle(
                        color: ok
                            ? scheme.onSecondaryContainer
                            : scheme.onErrorContainer,
                      ),
                    ),
                  ),
                const SizedBox(height: 20),
                if (busy) const LinearProgressIndicator(),
                Row(
                  children: [
                    Expanded(
                      child: OutlinedButton(
                        onPressed: busy ? null : () => test(false),
                        child: const Text('测试连接'),
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: FilledButton(
                        onPressed: busy ? null : () => test(true),
                        child: const Text('验证并保存'),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                Text(
                  '连接凭据仅保存在应用私有目录，不随 Venera 备份同步。',
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
