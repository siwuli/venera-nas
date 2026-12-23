part of 'nas.dart';

class ServerPage extends StatefulWidget {
  const ServerPage({super.key});
  @override
  State<ServerPage> createState() => _ServerPageState();
}

class _ServerPageState extends State<ServerPage> {
  late final fields = {
    for (final k in [
      'name',
      'url',
      'token',
      'pin',
      'dav',
      'user',
      'password',
      'email',
      'komgaPassword',
    ])
      k: TextEditingController(text: Nas.current?[k] ?? ''),
  };
  String mode = Nas.current?.bridge == true
      ? 'bridge'
      : Nas.current?['mode'] ?? 'komga';
  String policy = Nas.current?.policy ?? 'ask';
  bool get bridge => mode == 'bridge';
  bool get davOnly => mode == 'webdav';
  bool upload = Nas.current?.hasDav ?? false;
  bool apiKey = Nas.current?.bridge == false && Nas.current?['token'] != '';
  bool get needsDav => davOnly || mode == 'komga' && upload;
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
    'mode': mode,
    if (bridge) 'policy': policy,
    'plain': plain ? 'yes' : 'no',
    for (final k in [
      'name',
      if (!davOnly) 'url',
      if (bridge || mode == 'komga' && apiKey) 'token',
      if (mode == 'komga' && !apiKey) ...['email', 'komgaPassword'],
      if (bridge) 'pin',
      if (needsDav) ...['dav', 'user', 'password'],
    ])
      k: (k == 'password' || k == 'komgaPassword')
          ? fields[k]!.text
          : (k == 'url' && mode == 'komga'
                ? fields[k]!.text.trim().split('/#/').first
                : fields[k]!.text.trim()),
  });
  void reset() {
    setState(() {
      ok = false;
      message = null;
      roots = {};
    });
  }

  Future<void> disconnect() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('断开漫画库连接？'),
        content: const Text('将清除本机保存的连接凭据、默认远程目录和最近入库列表。保留手机和服务器上的漫画。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('断开连接'),
          ),
        ],
      ),
    );
    if (!mounted || confirmed != true) return;
    setState(() => busy = true);
    try {
      await Nas.disconnect();
      if (mounted) Navigator.pop(context, true);
    } catch (e) {
      if (mounted) {
        setState(() {
          busy = false;
          ok = false;
          message = e is String ? e : '无法清除本机连接';
        });
      }
    }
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
      if (server.hasDav) await server.checkDav();
      if (!mounted) return;
      if (save) {
        if (LocalManager().downloadingTasks.isNotEmpty) throw '队列有任务，暂时无法更换连接';
        await Nas.save(server);
        if (mounted) Navigator.pop(context, true);
      } else {
        setState(() {
          roots = libs;
          ok = true;
          message = bridge && !server.serverDirect
              ? '服务器已关闭直下'
              : bridge && !server.transferStatus
              ? '连接成功 · 旧版接收服务，建议升级以查看详细进度'
              : '连接成功 · ${libs.length} 个漫画库';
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
      appBar: AppBar(title: const Text('连接漫画库')),
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 620),
            child: ListView(
              padding: const EdgeInsets.fromLTRB(20, 8, 20, 32),
              children: [
                DropdownButtonFormField<String>(
                  initialValue: mode,
                  decoration: const InputDecoration(labelText: '连接方式'),
                  items: const [
                    DropdownMenuItem(value: 'komga', child: Text('Komga')),
                    DropdownMenuItem(value: 'webdav', child: Text('WebDAV')),
                    DropdownMenuItem(value: 'bridge', child: Text('接收服务（可选）')),
                  ],
                  onChanged: busy
                      ? null
                      : (v) {
                          if (v == null || v == mode) return;
                          if (bridge || v == 'bridge') {
                            fields['token']!.clear();
                            fields['url']!.clear();
                          }
                          mode = v;
                          plain = false;
                          reset();
                        },
                ),
                const SizedBox(height: 14),
                Text(
                  bridge
                      ? '已有 Venera 接收服务时使用。服务器可直接下载部分图源。'
                      : davOnly
                      ? '连接已有 WebDAV 文件夹，上传 CBZ，或将书库中的 CBZ 保存到手机阅读。'
                      : '使用已有 Komga 账号浏览、阅读和同步进度。图源下载默认保存在手机上。',
                  style: TextStyle(color: scheme.onSurfaceVariant),
                ),
                if (bridge) ...[
                  const SizedBox(height: 16),
                  DropdownButtonFormField<String>(
                    initialValue: policy,
                    isExpanded: true,
                    decoration: const InputDecoration(labelText: '正文下载方式'),
                    items: const [
                      DropdownMenuItem(value: 'ask', child: Text('手机中转前询问')),
                      DropdownMenuItem(value: 'server', child: Text('仅服务器下载')),
                      DropdownMenuItem(value: 'auto', child: Text('允许自动手机中转')),
                      DropdownMenuItem(value: 'relay', child: Text('仅手机中转')),
                    ],
                    onChanged: busy
                        ? null
                        : (v) => setState(() => policy = v ?? 'ask'),
                  ),
                  const SizedBox(height: 8),
                  Text(switch (policy) {
                    'auto' => 'Komiic 直接由手机中转。其他图源优先直下，必要时手机会下载并上传图片，可能消耗大量流量。',
                    'relay' => '所有图源均由手机获取图片并上传到接收服务，建议使用 Wi-Fi。',
                    'server' => 'Komiic 会在申请图片前暂停。其他图源无法直下也会暂停。手机仍会请求图源信息。',
                    _ => '需要手机传图时暂停，在下载队列确认后才会中转该章。',
                  }, style: Theme.of(context).textTheme.bodySmall),
                ],
                if (!davOnly)
                  input(
                    'url',
                    bridge ? '接收服务 URL' : 'Komga 地址',
                    Icons.link,
                    hint: 'https://example.org',
                  ),
                if (mode == 'komga') ...[
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: const Text('使用 API Key'),
                    value: apiKey,
                    onChanged: busy
                        ? null
                        : (v) {
                            apiKey = v;
                            reset();
                          },
                  ),
                  if (!apiKey) ...[
                    input('email', 'Komga 邮箱', Icons.person_outline),
                    input(
                      'komgaPassword',
                      'Komga 密码',
                      Icons.lock_outline,
                      secret: true,
                    ),
                  ],
                ],
                if (bridge || mode == 'komga' && apiKey)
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
                if (mode == 'komga')
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: const Text('通过 WebDAV 写入书库'),
                    subtitle: const Text('可选。仅在已有可写的漫画目录时开启。'),
                    value: upload,
                    onChanged: busy
                        ? null
                        : (v) {
                            upload = v;
                            reset();
                          },
                  ),
                if (needsDav) ...[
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
                input('name', '显示名称（可选）', Icons.label_outline),
                if (!davOnly && fields['url']!.text.startsWith('http:') ||
                    needsDav && fields['dav']!.text.startsWith('http:'))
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
                if (Nas.current != null)
                  TextButton(
                    onPressed: busy ? null : disconnect,
                    child: const Text('断开连接'),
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
