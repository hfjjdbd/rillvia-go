part of 'extensions.dart';

final _addLink = Glyph([
  ...AppGlyphs.link.shapes,
  const GlyphPolyline([GlyphVertex(15, 18), GlyphVertex(21, 18)]),
  const GlyphPolyline([GlyphVertex(18, 15), GlyphVertex(18, 21)]),
]);

const _book = Glyph([
  GlyphPolyline([
    GlyphVertex(12, 6),
    GlyphVertex(6, 4, 1),
    GlyphVertex(2, 4, 1),
    GlyphVertex(2, 18, 1),
    GlyphVertex(6, 18, 1),
    GlyphVertex(12, 20),
    GlyphVertex(18, 18, 1),
    GlyphVertex(22, 18, 1),
    GlyphVertex(22, 4, 1),
    GlyphVertex(18, 4, 1),
  ], closed: true),
  GlyphPolyline([GlyphVertex(12, 6), GlyphVertex(12, 20)]),
]);

Widget _button(String label, Glyph glyph, VoidCallback? action) => HoverTooltip(
  message: label,
  child: Semantics(
    label: label,
    child: SizedBox.square(
      dimension: 34,
      child: IconButton(
        key: ValueKey(label),
        icon: GlyphIcon(glyph),
        iconSize: 19,
        padding: const EdgeInsets.all(listHeaderGap),
        onPressed: action,
      ),
    ),
  ),
);

Future<void> _open(BuildContext context, Uri url) => _guard(context, () async {
  if (!await launchUrl(url, mode: LaunchMode.externalApplication)) {
    throw StateError('无法打开链接');
  }
});

class _Item {
  final InstalledExtension? local;
  final ExtensionStoreEntry? offer;
  final String? source;
  const _Item(this.local, {this.offer, this.source});
  String get id => offer?.id ?? local!.manifest.id;
  String get name => offer?.name ?? local!.manifest.name;
  String get description => offer?.description ?? local!.manifest.description;
  String get credit => [
    ?offer == null ? local?.manifest.author : offer!.author,
    'v${offer?.version ?? local!.manifest.version}',
  ].join(' · ');
  Uri? get homepage =>
      offer == null ? local!.manifest.homepage : offer!.homepage;
  Uri? get repository =>
      offer == null ? local?.manifest.repository : offer!.repository;
  bool matches(String query) => [
    name,
    description,
    (offer == null ? local?.manifest.author : offer!.author) ?? '',
  ].any((s) => s.toLowerCase().contains(query));

  String get installLabel {
    final installed = local;
    if (installed == null) return '安装';
    final entry = offer!;
    if (installed.originKey != entry.originKey) return '切换来源';
    // 保留中断恢复入口，避免同版本重装被禁用。
    if (installed.replacementPending) return '重新安装';
    return compareSemver(entry.version, installed.manifest.version) > 0
        ? '更新'
        : '已安装';
  }
}

class ExtensionsView extends ConsumerWidget {
  const ExtensionsView({super.key});
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final spacing = cardSpacingOf(context, ref.watch(viewModeProvider));
    return Scaffold(
      title: context.appLocalizations.extensions,
      body: ref
          .watch(extensionsProvider)
          .when(
            loading: () => const SizedBox.shrink(),
            error: (e, _) => Center(child: Text(e.toString())),
            data: (c) => _Catalog(c, spacing, key: ObjectKey(c)),
          ),
    );
  }
}

class _Catalog extends StatefulWidget {
  const _Catalog(this.controller, this.gap, {super.key});
  final ExtensionsController controller;
  final double gap;
  @override
  State<_Catalog> createState() => _CatalogState();
}

class _CatalogState extends State<_Catalog> {
  ExtensionsController get c => widget.controller;
  bool market = false, refreshing = false;
  final search = TextEditingController();
  final errors = <Uri, String>{};

  @override
  void dispose() {
    search.dispose();
    super.dispose();
  }

  Future<void> _refresh({bool missingOnly = false}) async {
    if (refreshing) return;
    setState(() => refreshing = true);
    try {
      for (final s in c.installer.registry.sources) {
        if (!mounted) return;
        if (missingOnly && c.indexes.containsKey(s.url)) continue;
        try {
          await c.refresh(s.url);
          errors.remove(s.url);
        } catch (e) {
          errors[s.url] = '${s.name} · $e';
        }
      }
    } finally {
      if (mounted) setState(() => refreshing = false);
    }
  }

  Widget _toolbar(BuildContext context) {
    final tabs = SegmentedControl<bool>(
      segments: const [(false, '已安装'), (true, '市场')],
      value: market,
      size: TonalButtonSize.compact,
      onChanged: (v) {
        setState(() => market = v);
        if (v) _refresh(missingOnly: true);
      },
    );
    final field = SearchField(
      fill: context.colorScheme.surfaceContainerHigh,
      controller: search,
      hintText: '搜索扩展...',
      onChanged: (_) => setState(() {}),
    );
    final actions = [
      _button(
        '扩展开发指南',
        _book,
        () => showModalSideSheet<void>(
          context: context,
          builder: (_) => const _Guide(),
        ),
      ),
      _button('通过 URL / 本地安装扩展', _addLink, () => _manage(false)),
      _button('商店源与安全模式', AppGlyphs.verified, () => _manage(true)),
    ];
    return LayoutBuilder(
      builder: (context, box) {
        final compact = box.maxWidth < 500;
        final controls = Row(
          spacing: listHeaderGap,
          children: [
            if (!compact)
              SizedBox(
                width: (box.maxWidth - 340).clamp(150, 320),
                child: field,
              ),
            if (compact)
              Flexible(
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  alignment: Alignment.centerLeft,
                  child: tabs,
                ),
              )
            else
              tabs,
            if (market)
              _button('刷新市场', AppGlyphs.refresh, refreshing ? null : _refresh),
            if (!compact) const Spacer(),
            ...actions,
          ],
        );
        return compact
            ? Column(
                spacing: infoSectionContentGap,
                children: [field, controls],
              )
            : controls;
      },
    );
  }

  void _manage(bool sources) => showModalSideSheet<void>(
    context: context,
    builder: (_) => _InstallPage(c, sources: sources),
  );

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: c,
    builder: (context, _) {
      final registry = c.installer.registry;
      final Map<String, InstalledExtension> entries;
      final List<ExtensionStoreSource> sources;
      final bool paused;
      final List<String> diagnostics;
      try {
        entries = {for (final e in registry.installed) e.manifest.id: e};
        diagnostics = registry.diagnostics;
        sources = registry.sources;
        paused = c.paused || registry.safeMode;
      } catch (e) {
        return Center(child: Text('无法读取扩展注册表 · $e'));
      }
      final query = search.text.trim().toLowerCase();
      final items =
          (market
                  ? [
                      for (final source in sources)
                        for (final e
                            in c.indexes[source.url]?.extensions ??
                                const <ExtensionStoreEntry>[])
                          _Item(entries[e.id], offer: e, source: source.name),
                    ]
                  : [for (final e in entries.values) _Item(e)])
              .where((e) => e.matches(query))
              .toList();
      final gap = widget.gap;
      return Padding(
        padding: context.listInsets.page(
          top: context.contentTopPadding,
          bottom: context.bottomInset,
        ),
        child: Column(
          spacing: gap,
          children: [
            _toolbar(context),
            if (!market && diagnostics.isNotEmpty)
              Text(
                '已隔离 ${diagnostics.length} 条 · ${diagnostics.first}',
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(color: context.colorScheme.error),
              ),
            if (paused)
              Row(
                children: [
                  Expanded(
                    child: Text(
                      c.paused ? '应用安全模式 · 已暂停全部扩展' : '安全模式 · 已暂停全部扩展',
                      style: AppTextStyle.footnote
                          .of(context)
                          .copyWith(color: context.colorScheme.error),
                    ),
                  ),
                  if (!c.paused)
                    TextButton(
                      onPressed: () => _guard(
                        context,
                        () async => c.change((i) => i.setSafeMode(false)),
                      ),
                      child: const Text('恢复'),
                    ),
                ],
              ),
            if (market && refreshing) const LinearProgressIndicator(),
            if (market && sources.any((s) => errors.containsKey(s.url)))
              Text(
                sources.map((s) => errors[s.url]).nonNulls.join('\n'),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(color: context.colorScheme.error),
              ),
            Expanded(
              child: items.isEmpty
                  ? ListView(
                      padding: EdgeInsets.zero,
                      children: [
                        NullStatus(
                          illustration: NullStatusIllustration.scripts,
                          label: query.isNotEmpty
                              ? '没有匹配的扩展'
                              : market
                              ? '市场暂无扩展'
                              : '暂无扩展',
                          description: query.isNotEmpty
                              ? '试试其他名称、简介或作者'
                              : market
                              ? '添加商店源或刷新市场'
                              : '从市场、GitHub 或本地添加扩展',
                        ),
                        if (market && sources.isEmpty)
                          Center(
                            child: TextButton(
                              onPressed: () => _manage(true),
                              child: const Text('添加商店源'),
                            ),
                          ),
                      ],
                    )
                  : LayoutBuilder(
                      builder: (context, box) {
                        final columns = ((box.maxWidth + gap) / (300 + gap))
                            .floor()
                            .clamp(1, 4);
                        final scale =
                            MediaQuery.textScalerOf(context).scale(16) / 16;
                        return GridView.builder(
                          padding: EdgeInsets.zero,
                          key: ValueKey((market, query)),
                          gridDelegate:
                              SliverGridDelegateWithFixedCrossAxisCount(
                                crossAxisCount: columns,
                                mainAxisExtent:
                                    184 + 106 * (scale - 1).clamp(0, 3),
                                mainAxisSpacing: gap,
                                crossAxisSpacing: gap,
                              ),
                          itemCount: items.length,
                          itemBuilder: (context, i) => _Tile(
                            items[i],
                            c,
                            paused,
                            key: ValueKey((
                              items[i].offer?.indexUrl,
                              items[i].id,
                            )),
                          ),
                        );
                      },
                    ),
            ),
          ],
        ),
      );
    },
  );
}

void _enable(
  BuildContext context,
  ExtensionsController c,
  InstalledExtension e,
  bool value,
) => _guard(
  context,
  () async =>
      c.change((i) => i.registry.configure(e.manifest.id, enabled: value)),
);

void _settings(
  BuildContext context,
  ExtensionsController c,
  InstalledExtension entry,
) => _guard(context, () async {
  final m = entry.manifest;
  final values = await showModalSideSheet<Map<String, dynamic>>(
    context: context,
    builder: (_) => ExtensionSettingsPage(m, entry.settings),
  );
  if (values == null) return;
  c.change((i) {
    if (i.registry.find(m.id)?.packageSha256 != entry.packageSha256) {
      throw StateError('扩展已变化，请重新打开设置');
    }
    i.registry.configure(m.id, settings: values);
  });
  if (entry.grantedPermissions.contains(
    ExtensionPermission.trafficReadLedger,
  )) {
    await c.runtime.ledger.syncDays();
  }
});

void _uninstall(
  BuildContext context,
  ExtensionsController c,
  InstalledExtension entry,
) => _guard(context, () async {
  final m = entry.manifest;
  if (await showFloatingDialog<bool>(
        context: context,
        child: AlertDialog(
          title: '卸载扩展',
          destructive: true,
          actions: _buttons(context, '卸载'),
          child: Text('卸载「${m.name}」并清除本地存储？'),
        ),
      ) ==
      true) {
    c.change((i) {
      if (i.registry.find(m.id)?.packageSha256 != entry.packageSha256) {
        throw StateError('扩展已变化');
      }
      i.uninstall(m.id, purgeKv: true);
      c.runtime.forget(m.id);
    });
  }
});

String _health(InstalledExtension e, ExtensionsController c, bool paused) {
  if (e.replacementPending) return '● 异常';
  if (paused) return '已暂停';
  if (!e.enabled) return '已停用';
  final records = c.runtime.records(e.manifest.id);
  if (records.any((r) => r.error != null)) return '● 异常';
  final warnings = records.expand((r) => r.warnings).length;
  return warnings > 0 ? '⚠ $warnings 条提示' : '● 正常';
}

class _Tile extends StatelessWidget {
  final _Item item;
  final ExtensionsController c;
  final bool paused;
  const _Tile(this.item, this.c, this.paused, {super.key});
  @override
  Widget build(BuildContext context) {
    final e = item.local;
    final installed = item.offer == null;
    final scheme = context.colorScheme;
    final status = item.source ?? _health(e!, c, paused);
    final tone = !installed
        ? scheme.onSurfaceVariant
        : switch (status) {
            '● 正常' => scheme.primary,
            '● 异常' => scheme.error,
            _ =>
              status.startsWith('⚠')
                  ? scheme.tertiary
                  : scheme.onSurfaceVariant,
          };
    return Card(
      padding: const EdgeInsets.symmetric(
        horizontal: infoSectionSpacing,
        vertical: infoSectionSpacing + listHeaderGap,
      ),
      onPressed: () => showModalSideSheet<void>(
        context: context,
        builder: (_) => _Details(item, c),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Row(
            spacing: infoSectionContentGap,
            children: [
              _Icon(item, c.installer),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      item.name,
                      style: AppTextStyle.headline.of(context),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    Text(
                      item.credit,
                      style: AppTextStyle.footnote
                          .of(context)
                          .copyWith(color: scheme.onSurfaceVariant),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ],
                ),
              ),
              if (installed)
                Switch(
                  value: e!.enabled,
                  onChanged: e.replacementPending
                      ? null
                      : (v) => _enable(context, c, e, v),
                ),
            ],
          ),
          SizedBox(
            height: MediaQuery.textScalerOf(context).scale(44),
            child: Text(
              item.description,
              style: AppTextStyle.subheadline.of(context),
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
            ),
          ),
          Row(
            children: [
              Expanded(
                child: Text(
                  status,
                  style: AppTextStyle.footnote
                      .of(context)
                      .copyWith(color: tone),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              if (installed && item.homepage != null)
                _button(
                  '主页',
                  AppGlyphs.proxies,
                  () => _open(context, item.homepage!),
                ),
              if (item.repository case final url?)
                _button(
                  'GitHub / 源码',
                  AppGlyphs.code,
                  () => _open(context, url),
                ),
              if (installed) ...[
                if (e!.manifest.settings.isNotEmpty)
                  _button(
                    '设置',
                    AppGlyphs.settings,
                    () => _settings(context, c, e),
                  ),
                _button(
                  '卸载',
                  AppGlyphs.delete,
                  () => _uninstall(context, c, e),
                ),
              ] else
                _MarketInstall(item, c, compact: true),
            ],
          ),
        ],
      ),
    );
  }
}
