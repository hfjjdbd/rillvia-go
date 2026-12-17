part of 'extensions.dart';

class ExtensionInstallDialog extends StatelessWidget {
  final ExtensionInstallPreview preview;
  const ExtensionInstallDialog(this.preview, {super.key});
  @override
  Widget build(BuildContext context) {
    final m = preview.manifest;
    final alert = TextStyle(color: context.colorScheme.error);
    return AlertDialog(
      title: preview.originChanged
          ? '确认切换来源'
          : preview.isUpgrade
          ? '确认更新'
          : '确认安装',
      actions: _buttons(context, '确认授权并安装'),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: infoSectionContentGap,
        children: [
          Text(m.name, style: AppTextStyle.headline.of(context)),
          Text(m.id),
          Text([?preview.oldVersion, m.version].join(' → ')),
          Text('来源 · ${preview.sourceRef}'),
          if (preview.originChanged)
            Text('来源已变更，将清空旧 KV 和设置、历史报告、断点与应用回执，安装后默认禁用。', style: alert),
          if (preview.isUpgrade && preview.addedPermissions.isNotEmpty)
            Text('需要重新授权，确认后将清空旧 KV、历史报告、断点与应用回执。', style: alert),
          Text('SHA-256 · ${preview.packageSha256}'),
          if (m.triggers.isNotEmpty)
            Text(
              '自动执行 · ${m.triggers.map((t) => m.actions.firstWhere((a) => a.id == t["actionId"]).label).join("、")}',
            ),
          if (m.permissions.isEmpty) const Text('无需权限'),
          for (final p in m.permissions)
            Text(
              '${_permission(p)}（${p.value}）',
              style: preview.isUpgrade && preview.addedPermissions.contains(p)
                  ? alert
                  : null,
            ),
        ],
      ),
    );
  }
}

class _InstallPage extends StatefulWidget {
  final ExtensionsController controller;
  final bool sources;
  const _InstallPage(this.controller, {required this.sources});
  @override
  State<_InstallPage> createState() => _InstallPageState();
}

class _InstallPageState extends State<_InstallPage> {
  ExtensionsController get c => widget.controller;
  ExtensionInstaller get installer => c.installer;
  bool busy = false;
  final errors = <Uri, String>{};

  static final official = Uri.parse(
    'https://raw.githubusercontent.com/hfjjdbd/rillvia-go-extensions/main/index.json',
  );

  Future<void> _refresh(Uri url, {bool subscribe = false}) async {
    if (busy) return;
    setState(() => busy = true);
    try {
      await c.refresh(url, subscribe: subscribe);
      errors.remove(url);
    } catch (e) {
      errors[url] = e.toString();
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> _install(
    Future<ExtensionInstallPreview?> Function() load,
  ) async {
    if (busy) return;
    setState(() => busy = true);
    final installed = await _authorize(context, c, load);
    if (!mounted) return;
    setState(() => busy = false);
    if (installed) Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) => _Panel(
    title: widget.sources ? '商店源与安全模式' : '安装扩展',
    child: ListenableBuilder(
      listenable: c,
      builder: (context, _) {
        final sources = installer.registry.sources;
        return ListView(
          padding: figureCardPadding,
          children: [
            if (busy) const LinearProgressIndicator(),
            if (widget.sources) ...[
              generateSection(
                items: [
                  ListItem.toggle(
                    title: const Text('安全模式'),
                    subtitle: Text(c.paused ? '应用正以安全模式启动' : '暂停全部扩展，保留设置和授权'),
                    value: c.paused || installer.registry.safeMode,
                    onChanged: c.paused
                        ? null
                        : (v) => _guard(
                            context,
                            () async => c.change((i) => i.setSafeMode(v)),
                          ),
                  ),
                ],
              ),
              generateSection(
                title: 'JSON 商店源',
                items: [
                  if (!sources.any((s) => s.url == official))
                    ListItem(
                      title: const Text('添加官方示范源'),
                      subtitle: Text(official.toString()),
                      onTap: () => _refresh(official, subscribe: true),
                    ),
                  ListItem.input(
                    title: const Text('添加商店源'),
                    dialogTitle: 'HTTPS 索引地址',
                    value: '',
                    onChanged: (s) {
                      if (s != null) {
                        _guard(
                          context,
                          () => _refresh(Uri.parse(s.trim()), subscribe: true),
                        );
                      }
                    },
                  ),
                ],
              ),
              for (final s in sources)
                generateSection(
                  items: [
                    ListItem(
                      title: Text(s.name),
                      subtitle: Text(s.url.toString()),
                    ),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.end,
                      children: [
                        _button(
                          '刷新',
                          AppGlyphs.refresh,
                          busy ? null : () => _refresh(s.url),
                        ),
                        _button(
                          '删除',
                          AppGlyphs.delete,
                          busy
                              ? null
                              : () => _guard(context, () async {
                                  errors.remove(s.url);
                                  c.remove(s.url);
                                }),
                        ),
                      ],
                    ),
                  ],
                ),
            ] else ...[
              if (busy) const Text('正在检查安装包…'),
              generateSection(
                items: [
                  ListItem.input(
                    title: const Text('粘贴 GitHub 仓库或 Release ZIP 地址'),
                    dialogTitle: 'GitHub URL',
                    value: '',
                    onChanged: (s) {
                      if (s != null) {
                        _install(
                          () => installer.installFromGitHubUrl(
                            Uri.parse(s.trim()),
                            previewOnly: true,
                          ),
                        );
                      }
                    },
                  ),
                  ListItem(
                    title: const Text('导入本地目录'),
                    onTap: () => _install(() async {
                      final folder = await FilePicker.getDirectoryPath();
                      if (folder == null) return null;
                      return installer.installFromDirectory(
                        Directory(folder),
                        previewOnly: true,
                      );
                    }),
                  ),
                  ListItem(
                    title: const Text('导入 ZIP'),
                    onTap: () => _install(() async {
                      final file = await FilePicker.pickFile();
                      if (file == null) return null;
                      return installer.installFromZipFile(
                        File(file.path!),
                        previewOnly: true,
                      );
                    }),
                  ),
                ],
              ),
            ],
            for (final e in errors.entries)
              Text(
                '${e.key} · ${e.value}',
                style: TextStyle(color: context.colorScheme.error),
              ),
          ],
        );
      },
    ),
  );
}

Future<bool> _authorize(
  BuildContext context,
  ExtensionsController c,
  Future<ExtensionInstallPreview?> Function() load,
) async {
  var installed = false;
  await _guard(context, () async {
    final preview = await load();
    if (preview == null || !context.mounted) return;
    final confirmed = await showFloatingDialog<bool>(
      context: context,
      child: ExtensionInstallDialog(preview),
    );
    if (!context.mounted || confirmed != true) return;
    final m = preview.manifest;
    final previous = preview.originChanged
        ? null
        : c.installer.registry.find(m.id);
    final retained = <String, dynamic>{
      for (final f in m.settings)
        if (previous != null && previous.settings.containsKey(f.key))
          f.key: previous.settings[f.key]
        else if (f.defaultValue != null)
          f.key: f.defaultValue,
    };
    Map<String, dynamic>? settings;
    try {
      m.validateSettings(retained);
    } on FormatException {
      // 字段类型或取值范围可能随升级变化，旧值不能直接送入新控件。
      for (final f in m.settings) {
        if (!retained.containsKey(f.key)) continue;
        try {
          f.validate(retained[f.key]);
        } on FormatException {
          retained.remove(f.key);
          if (f.defaultValue != null) retained[f.key] = f.defaultValue;
        }
      }
      settings = await showModalSideSheet<Map<String, dynamic>>(
        context: context,
        builder: (_) => ExtensionSettingsPage(m, retained),
      );
      if (settings == null || !context.mounted) return;
    }
    c.change((i) {
      i.installPreview(
        preview,
        grantedPermissions: m.permissions,
        allowOriginChange: preview.originChanged,
        settings: settings,
      );
      c.runtime.forget(m.id);
    });

    installed = true;
  });
  return installed;
}

class _MarketInstall extends StatefulWidget {
  final _Item item;
  final ExtensionsController controller;
  final bool compact;
  const _MarketInstall(this.item, this.controller, {this.compact = false});
  @override
  State<_MarketInstall> createState() => _MarketInstallState();
}

class _MarketInstallState extends State<_MarketInstall> {
  bool busy = false;
  Future<void> install() async {
    final c = widget.controller;
    final offer = widget.item.offer!;
    setState(() => busy = true);
    await _authorize(
      context,
      c,
      () => c.installer.installFromStoreEntry(offer, previewOnly: true),
    );
    if (mounted) setState(() => busy = false);
  }

  @override
  Widget build(BuildContext context) {
    final label = busy ? '安装中…' : widget.item.installLabel;
    final installed = label == '已安装';
    final action = installed || busy ? null : install;
    return widget.compact
        ? _button(label, switch (label) {
            '已安装' => AppGlyphs.checkCircle,
            '切换来源' => AppGlyphs.swap,
            '安装中…' => AppGlyphs.clock,
            _ => AppGlyphs.cloudDownload,
          }, action)
        : FilledButton(onPressed: action, child: Text(label));
  }
}
