part of 'extensions.dart';

class _Panel extends StatelessWidget {
  final String title;
  final Widget child;
  final Widget? footer;
  const _Panel({required this.title, required this.child, this.footer});

  @override
  Widget build(BuildContext context) => SafeArea(
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: figureCardPadding,
          child: Row(
            children: [
              Expanded(
                child: Text(
                  title,
                  style: AppTextStyle.headline.of(context),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              _button('关闭', AppGlyphs.close, () => Navigator.of(context).pop()),
            ],
          ),
        ),
        Expanded(child: child),
        ?footer,
      ],
    ),
  );
}

class _Details extends StatefulWidget {
  final _Item item;
  final ExtensionsController controller;
  const _Details(this.item, this.controller);
  @override
  State<_Details> createState() => _DetailsState();
}

enum _Tab { readme, status, access }

class _DetailsState extends State<_Details> {
  _Tab tab = _Tab.readme;

  @override
  Widget build(BuildContext context) {
    final c = widget.controller;
    final original = widget.item;
    return ListenableBuilder(
      listenable: c,
      builder: (context, _) {
        final registry = c.installer.registry;
        final installed = registry.find(original.id);
        final market = original.offer != null;
        // 市场详情只展示报价，安装状态仅用于计算安装按钮。
        final e = market ? null : installed;
        if (e == null && !market) {
          return const _Panel(
            title: '扩展详情',
            child: Center(child: Text('已卸载')),
          );
        }
        final item = _Item(
          installed,
          offer: original.offer,
          source: original.source,
        );
        final paused = c.paused || registry.safeMode;
        final activeTab = e == null && tab == _Tab.status ? _Tab.readme : tab;
        return _Panel(
          title: '扩展详情',
          child: CustomScrollView(
            slivers: [
              SliverPadding(
                padding: figureCardPadding,
                sliver: SliverToBoxAdapter(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    spacing: appBarContentGap,
                    children: [
                      Row(
                        spacing: appBarContentGap,
                        children: [
                          _Icon(item, c.installer, size: 60),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  item.name,
                                  style: AppTextStyle.title2.of(
                                    context,
                                    emphasized: true,
                                  ),
                                ),
                                Text(
                                  item.credit,
                                  style: AppTextStyle.footnote
                                      .of(context)
                                      .copyWith(
                                        color: context
                                            .colorScheme
                                            .onSurfaceVariant,
                                      ),
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                      Text(
                        item.description,
                        style: AppTextStyle.subheadline.of(context),
                      ),
                      Wrap(
                        key: const ValueKey('extension-header'),
                        spacing: listHeaderGap,
                        runSpacing: listHeaderGap,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          if (market)
                            _MarketInstall(item, c)
                          else
                            FilledButton(
                              onPressed: e!.replacementPending
                                  ? null
                                  : () => _enable(context, c, e, !e.enabled),
                              child: Text(e.enabled ? '停用' : '启用'),
                            ),
                          if (item.homepage case final url?)
                            TextButton(
                              onPressed: () => _open(context, url),
                              child: const Text('主页'),
                            ),
                          if (item.repository case final url?)
                            TextButton(
                              onPressed: () => _open(context, url),
                              child: const Text('GitHub'),
                            ),
                        ],
                      ),
                      SegmentedControl<_Tab>(
                        size: TonalButtonSize.compact,
                        stretches: true,
                        segments: [
                          (_Tab.readme, 'README'),
                          if (e != null) (_Tab.status, '状态与日志'),
                          (_Tab.access, '权限与安全'),
                        ],
                        value: activeTab,
                        onChanged: (value) => setState(() => tab = value),
                      ),
                    ],
                  ),
                ),
              ),
              SliverPadding(
                padding: figureCardPadding,
                sliver: switch (activeTab) {
                  _Tab.readme => _Readme(
                    item,
                    c.installer,
                    key: ValueKey((item.offer?.readmeUrl, e?.packageSha256)),
                  ),
                  _Tab.status => SliverList.list(
                    children: _status(context, c, e!, paused),
                  ),
                  _Tab.access => SliverList.list(
                    children: _access(context, item),
                  ),
                },
              ),
            ],
          ),
        );
      },
    );
  }

  List<Widget> _directFallbackAccess(
    BuildContext context,
    ExtensionsController c,
    InstalledExtension e,
  ) {
    final guard = c.runtime.directFallback;
    final scheme = context.colorScheme;
    final targets = guard.targetGroupCandidates;
    final selectedTarget = guard.targetGroup(e);
    final fallbacks = guard.fallbackGroupCandidates(selectedTarget);
    final selectedFallback = guard.fallbackGroup(e);
    final override = guard.overrideMode(e) ?? 'ext';

    Widget groupPicker(
      String label,
      String? current,
      List<String> options,
      Future<void> Function(String?) onPick,
    ) => Row(
      spacing: listHeaderGap,
      children: [
        Expanded(child: Text(label)),
        PopupAnchor(
          targetBuilder: (open) => PressSurface(
            onPressed: guard.available(e) && options.isNotEmpty ? open : null,
            fill: scheme.surfaceContainerLowest,
            shape: AppShape.sm,
            side: BorderSide(color: scheme.outlineVariant),
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              spacing: 6,
              children: [
                Text(
                  current ?? (options.isEmpty ? '无可选组' : '未选择'),
                  style: AppTextStyle.footnote.of(context),
                ),
                GlyphIcon(
                  AppGlyphs.chevronDown,
                  size: 14,
                  color: scheme.onSurfaceVariant,
                ),
              ],
            ),
          ),
          popupBuilder: (_) => PopupMenu(
            items: [
              PopupMenuItem(
                label: '不指定',
                checked: current == null,
                onPressed: () => _guard(context, () async {
                  await onPick(null);
                  await c.refreshCards();
                }),
              ),
              for (final option in options)
                PopupMenuItem(
                  label: option,
                  checked: current == option,
                  onPressed: () => _guard(context, () async {
                    await onPick(option);
                    await c.refreshCards();
                  }),
                ),
            ],
          ),
        ),
      ],
    );

    return [
      Text('物理直连回退', style: AppTextStyle.headline.of(context)),
      const Text(
        '仅拦截目标选择组当前指向 DIRECT 的 TCP 流量。绝不接管原生 DIRECT、UDP 或局域网，不安全目标直接拒绝而不经备用组绕过。',
      ),
      if (c.runtime.ledger.persistenceFault) ...[
        const Text('策略未能保存，已撤销授权。恢复后需重新配置。'),
        TextButton(
          onPressed: () =>
              _guard(context, () async => c.runtime.ledger.retryPersistence()),
          child: const Text('重试保存策略'),
        ),
      ],
      Row(
        children: [
          const Expanded(child: Text('启用物理直连回退')),
          Switch(
            semanticLabel: '启用物理直连回退',
            value: guard.granted(e),
            onChanged: guard.available(e)
                ? (value) => _guard(context, () async {
                    await guard.authorize(e, 'master', value);
                    await c.refreshCards();
                  })
                : null,
          ),
        ],
      ),
      groupPicker(
        '目标选择组',
        selectedTarget,
        targets,
        (value) => guard.setTargetGroup(e, value),
      ),
      groupPicker(
        '备用策略组',
        selectedFallback,
        fallbacks,
        (value) => guard.setFallbackGroup(e, value),
      ),
      const Text('宿主模式覆写（优先于扩展设置与定时窗口）'),
      SegmentedControl<String>(
        size: TonalButtonSize.compact,
        stretches: true,
        segments: const [
          ('ext', '跟随扩展'),
          ('auto', '自动'),
          ('day', '日间'),
          ('night', '夜间'),
        ],
        value: override,
        onChanged: (value) {
          if (!guard.available(e)) return;
          _guard(context, () async {
            await guard.setOverrideMode(e, value == 'ext' ? null : value);
            await c.refreshCards();
          });
        },
      ),
      const Divider(),
    ];
  }

  List<Widget> _entryAccess(
    BuildContext context,
    ExtensionsController c,
    InstalledExtension e,
  ) {
    final guard = c.runtime.network;
    Widget toggle(String key, String label) => Row(
      children: [
        Expanded(child: Text(label)),
        Switch(
          semanticLabel: label,
          value: guard.granted(e, key),
          onChanged: guard.available(e)
              ? (value) => _guard(context, () async {
                  await guard.authorize(e, key, value);
                  await c.refreshCards();
                })
              : null,
        ),
      ],
    );
    return [
      Text('智能入口 DNS', style: AppTextStyle.headline.of(context)),
      const Text('仅用于当前配置的代理入口。先打开总开关，再逐项授权。专用上游失败时不会切换到公共解析。'),
      if (c.runtime.ledger.persistenceFault) ...[
        const Text('策略未能保存，已撤销授权。恢复后需重新勾选。'),
        TextButton(
          onPressed: () =>
              _guard(context, () async => c.runtime.ledger.retryPersistence()),
          child: const Text('重试保存策略'),
        ),
      ],
      toggle('master', '启用智能入口 DNS'),
      if (e.manifest.settings.any((f) => f.key == 'allowEcs')) ...[
        const Text('将向选定 DoH 上游附带所选地域网段前缀。还需在扩展设置中开启，仅适用于公开模板。'),
        toggle('ecs', '允许预置地域 ECS'),
      ],
      if (guard.sources(e).isEmpty) const Text('当前没有可授权的来源'),
      for (final (index, source) in guard.sources(e).indexed)
        toggle(
          source.ref,
          '来源 ${index + 1} · ${source.name}${source.ready ? "" : " · 等待加载"}',
        ),
      const Divider(),
    ];
  }

  List<Widget> _access(BuildContext context, _Item item) {
    final c = widget.controller;
    final ledger = c.runtime.ledger;
    final offer = item.offer;
    final e = offer == null ? item.local : null;
    final permissions = offer?.permissions ?? e!.grantedPermissions;
    return [
      Text(
        offer == null ? '已授权限' : '申请权限',
        style: AppTextStyle.headline.of(context),
      ),
      if (permissions.isEmpty) const Text('无需权限'),
      for (final p in permissions)
        Padding(
          padding: const EdgeInsets.symmetric(vertical: infoSectionContentGap),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            spacing: listHeaderGap,
            children: [
              Chip(label: p.value),
              Text(_permission(p)),
            ],
          ),
        ),
      const Divider(),
      if (e != null &&
          e.enabled &&
          !c.paused &&
          !c.installer.registry.safeMode &&
          e.grantedPermissions.contains(ExtensionPermission.smartEntryDns))
        ..._entryAccess(context, c, e),
      if (e != null &&
          e.enabled &&
          !c.paused &&
          !c.installer.registry.safeMode &&
          e.grantedPermissions.contains(ExtensionPermission.directFallback))
        ..._directFallbackAccess(context, c, e),
      if (e != null &&
          e.enabled &&
          !c.paused &&
          !c.installer.registry.safeMode &&
          e.grantedPermissions.contains(
            ExtensionPermission.trafficReadLedger,
          )) ...[
        if (ledger.persistenceFault) ...[
          Text(
            LedgerGuard.faultMessage,
            style: TextStyle(color: context.colorScheme.error),
          ),
          TextButton(
            onPressed: () =>
                _guard(context, () async => ledger.retryPersistence()),
            child: const Text('重试保存策略'),
          ),
        ],
        Text(
          '每月重置日 · 共享默认 ${ledger.sources(e).isEmpty ? (e.settings["resetDay"] ?? 1) : ledger.defaultDay(ledger.sources(e).first)} 日',
          style: AppTextStyle.headline.of(context),
        ),
        TextButton(
          onPressed: () => _guard(context, () async {
            await ledger.syncDays();
            await c.refreshCards();
          }),
          child: const Text('重试同步账期'),
        ),
        for (final (index, s) in ledger.sources(e).indexed)
          Row(
            children: [
              Expanded(
                child: Text(
                  '来源 ${index + 1} · ${ledger.overridden(s) ? "覆盖" : "默认"} ${ledger.resetDay(e, s)} 日${ledger.pending(e, s) ? " · 待同步" : ""}',
                ),
              ),
              if (ledger.overridden(s))
                TextButton(
                  onPressed: () => _guard(context, () async {
                    await ledger.setDay(s, null);
                    await c.refreshCards();
                  }),
                  child: const Text('跟随默认'),
                ),
              for (final d in [-1, 1])
                TextButton(
                  onPressed:
                      ledger.resetDay(e, s) + d < 1 ||
                          ledger.resetDay(e, s) + d > 28
                      ? null
                      : () => _guard(context, () async {
                          await ledger.setDay(s, ledger.resetDay(e, s) + d);
                          await c.refreshCards();
                        }),
                  child: Text(d < 0 ? '前一天' : '后一天'),
                ),
            ],
          ),
        if (e.grantedPermissions.contains(
          ExtensionPermission.proxySelectGroup,
        )) ...[
          Text('逐组自动切线', style: AppTextStyle.headline.of(context)),
          const Text('默认仅提醒。先在设置中指定目标组与备用成员并开启自动切线，再授权。仅影响新连接。'),
          if (ledger.groups.isEmpty) const Text('暂无可授权的普通选择组'),
          for (final group in ledger.groups) ...[
            Row(
              children: [
                Expanded(
                  child: Text(
                    '$group · ${ledger.locked(ledger.profile!, group) ? "手动锁定" : "未锁定"}',
                  ),
                ),
                Switch(
                  semanticLabel: '授权 $group',
                  value: ledger.granted(e, group),
                  onChanged:
                      (e.settings['backupMember'] ?? '')
                          .toString()
                          .trim()
                          .isEmpty
                      ? null
                      : (v) => _guard(
                          context,
                          () async => ledger.authorize(e, group, v),
                        ),
                ),
              ],
            ),
            if (ledger.locked(ledger.profile!, group))
              TextButton(
                onPressed: () => _guard(
                  context,
                  () async =>
                      ledger.manual(ledger.profile!, group, locked: false),
                ),
                child: Text('解除锁定 · $group'),
              ),
          ],
          Text('授权备用成员 · ${e.settings["backupMember"] ?? ""}'),
        ],
        const Divider(),
      ],
      for (final row in [
        ('扩展 ID', item.id),
        ('来源', offer?.indexUrl?.toString() ?? e?.sourceRef ?? '未绑定'),
        ('来源信任键 · originKey', offer?.originKey ?? e!.originKey),
        ('SHA-256', offer?.sha256 ?? e!.packageSha256),
      ]) ...[
        Text(
          row.$1,
          style: AppTextStyle.footnote
              .of(context)
              .copyWith(color: context.colorScheme.onSurfaceVariant),
        ),
        Text(row.$2, style: AppTextStyle.subheadline.of(context)),
        const SizedBox(height: appBarContentGap),
      ],
    ];
  }

  List<Widget> _status(
    BuildContext context,
    ExtensionsController c,
    InstalledExtension e,
    bool paused,
  ) {
    final m = e.manifest;
    final reports = c.runtime.records(m.id);
    final build = reports.where((r) => r.hook == 'onProfileBuild').firstOrNull;
    return [
      if (!paused &&
          e.enabled &&
          (m.actions.isNotEmpty || c.runtime.runningLabel(m.id) != null)) ...[
        ExtensionActionButtons(m, c),
        if (m.permissions.contains(ExtensionPermission.coreProbeEgress) &&
            c.runtime.reports(m.id).history().isNotEmpty)
          TextButton(
            onPressed: () => showModalSideSheet<void>(
              context: context,
              builder: (_) => ReportWorkbench(c, e),
            ),
            child: const Text('筛选工作台与历史报告'),
          ),
        const Divider(),
      ],
      Text(_health(e, c, paused), style: AppTextStyle.headline.of(context)),
      if (e.replacementPending) const Text('安装中断，请重新安装'),
      if (build != null) Text('最近构建 · ${build.durationMs} ms'),
      const Divider(),
      if (!paused &&
          e.enabled &&
          e.grantedPermissions.contains(ExtensionPermission.uiDashboardCard))
        if (c.cards[m.id] case final model?) ExtensionStatus(model, m, c),
      if (e.enabled && !paused)
        if (c.runtime.receipt(m.id) case final receipt?) ...[
          const Divider(),
          Text(
            receipt['applied'] != true
                ? '配置回执 · 未应用'
                : receipt['patchApplied'] == true
                ? '配置回执 · 已应用'
                : '配置回执 · 无变更',
            style: AppTextStyle.headline.of(context),
          ),
          if (receipt['error'] case final String error)
            Text(error, style: TextStyle(color: context.colorScheme.error)),
          for (final g in receipt['groups'] ?? const [])
            Text(
              "${g['groupName']} · ${g['selected']} 个 · +${g['added']} / −${g['removed']}${g['repaired'] == true ? ' · 已修复选择' : ''}",
            ),
        ],
      if (reports.isEmpty) const Text('暂无执行记录'),
      for (final r in reports) ...[
        const Divider(),
        Text(
          '${r.hook} · ${r.durationMs} ms',
          style: AppTextStyle.headline.of(context),
        ),
        if (r.error case final error?)
          Text(error, style: TextStyle(color: context.colorScheme.error)),
        for (final w in r.warnings)
          Text(
            '警告 · $w',
            style: TextStyle(color: context.colorScheme.tertiary),
          ),
        for (final log in r.logs)
          Text('[${log.level}] ${log.text}${log.truncated ? '…（已截断）' : ''}'),
      ],
    ];
  }
}

class _Icon extends StatelessWidget {
  final _Item item;
  final ExtensionInstaller installer;
  final double size;
  const _Icon(this.item, this.installer, {this.size = 44});

  @override
  Widget build(BuildContext context) {
    final scheme = context.colorScheme;
    final icon = item.offer == null ? item.local!.manifest.icon : null;
    final glyph = switch (icon) {
      'shield' => AppGlyphs.verified,
      'filter' => AppGlyphs.filter,
      'code' => AppGlyphs.code,
      'globe' => AppGlyphs.proxies,
      'puzzle' => AppGlyphs.puzzle,
      _ => null,
    };
    final fallback = Center(
      child: glyph == null
          ? Text(
              item.name.trim().characters.first.toUpperCase(),
              style: AppTextStyle.title3
                  .of(context, emphasized: true)
                  .copyWith(color: scheme.onPrimaryContainer),
            )
          : GlyphIcon(glyph, color: scheme.onPrimaryContainer),
    );
    final uri = item.offer?.iconUrl;
    final hasFile = item.offer == null && item.local!.manifest.iconPath != null;
    return Container(
      width: size,
      height: size,
      clipBehavior: Clip.antiAlias,
      decoration: ShapeDecoration(
        shape: AppShape.md,
        color: scheme.primaryContainer,
      ),
      child: uri == null && !hasFile
          ? fallback
          : _ImageAsset(
              item,
              installer,
              fallback,
              key: ValueKey((item.id, uri, item.local?.packageSha256)),
            ),
    );
  }
}

class _ImageAsset extends StatefulWidget {
  final _Item item;
  final ExtensionInstaller installer;
  final Widget fallback;
  const _ImageAsset(this.item, this.installer, this.fallback, {super.key});
  @override
  State<_ImageAsset> createState() => _ImageAssetState();
}

class _ImageAssetState extends State<_ImageAsset> {
  late final data = _load();
  Future<Uint8List> _load() async {
    final uri = widget.item.offer?.iconUrl;
    final bytes = Uint8List.fromList(
      uri == null
          ? widget.installer.readAsset(widget.item.local!.manifest, icon: true)
          : await widget.installer.fetchAsset(uri),
    );
    if (bytes.length >= 24 &&
        ByteData.sublistView(bytes).getUint32(0) == 0x89504e47) {
      final header = ByteData.sublistView(bytes);
      if (header.getUint32(16) > 2048 || header.getUint32(20) > 2048) {
        throw const FormatException('图标尺寸过大');
      }
    } else {
      // 只接受自包含的矢量图，禁止 SVG 再引入图片或外部资源。
      final svg = utf8.decode(bytes);
      if (!svg.contains('<svg') ||
          RegExp(
            r'<!DOCTYPE|<!ENTITY|href|<(?:[\w-]+:)?(?:image|use|script|foreignObject)\b',
            caseSensitive: false,
          ).hasMatch(svg)) {
        throw const FormatException('不支持的图标');
      }
    }
    return bytes;
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<Uint8List>(
    future: data,
    builder: (context, snapshot) {
      final bytes = snapshot.data;
      if (bytes == null) return widget.fallback;
      return bytes.first == 0x89
          ? Image.memory(
              bytes,
              fit: BoxFit.contain,
              errorBuilder: (_, _, _) => widget.fallback,
            )
          : SvgPicture.memory(
              bytes,
              errorBuilder: (_, _, _) => widget.fallback,
            );
    },
  );
}
