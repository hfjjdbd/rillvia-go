part of 'extensions.dart';

class ReportWorkbench extends StatefulWidget {
  final ExtensionsController controller;
  final InstalledExtension extension;
  const ReportWorkbench(this.controller, this.extension, {super.key});
  @override
  State<ReportWorkbench> createState() => _ReportWorkbenchState();
}

class _ReportWorkbenchState extends State<ReportWorkbench> {
  ExtensionsController get c => widget.controller;
  String get id => widget.extension.manifest.id;
  late final store = c.runtime.reports(id);
  late final history = store.history();
  late Json report, intent, receipt;
  late List<Json> rows;
  List<Json>? previous;
  String term = '';
  bool busy = false, expanded = true;
  final query = TextEditingController(),
      delay = TextEditingController(),
      limit = TextEditingController();
  @override
  void initState() {
    super.initState();
    if (history.isEmpty) return;
    final latest = c.runtime.latest(id)?['reportRef'];
    load(latest is String && history.contains(latest) ? latest : history.first);
  }

  void load(String ref) {
    report = store.read(ref);
    receipt = store.applied;
    final active = receipt['current'];
    intent = {
      'maxLatencyMs': 2500,
      'fastestN': 0,
      ...filterIntent(widget.extension.settings, extension: widget.extension),
      if (active?['reportRef'] == ref)
        ...filterIntent(active['intent'], extension: widget.extension),
    };
    rows = (report['rows'] as List).cast<Json>();
    final i = history.indexOf(ref) + 1;
    previous = i < history.length
        ? (store.read(history[i])['rows'] as List).cast<Json>()
        : null;
    delay.text = intent['maxLatencyMs'].toString();
    limit.text = intent['fastestN'].toString();
    query.clear();
    term = '';
  }

  @override
  void dispose() {
    query.dispose();
    delay.dispose();
    limit.dispose();
    super.dispose();
  }

  void toggle(String key, String value, bool add) {
    final set = Set<String>.from(intent[key] ?? []);
    if (add) {
      set.add(value);
    } else {
      set.remove(value);
    }
    intent[key] = set.toList();
  }

  Widget choices(
    String title,
    String key,
    Iterable<String> values, [
    Map<String, int>? counts,
  ]) {
    final chosen = List<String>.from(intent[key] ?? []);
    final options = {...values, ...chosen}.toList();
    Widget option(String v) => _FilterChip(
      label: counts == null ? v : '$v · ${counts[v] ?? 0}',
      selected: chosen.contains(v),
      onSelected: (add) => setState(() {
        toggle(key, v, add);
        if (counts != null) {
          intent['exact'] = true;
          if (key == 'countries') intent['regions'] = [];
          if (key != 'cities') intent['cities'] = [];
        }
      }),
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: listHeaderGap,
      children: [
        Text(title, style: AppTextStyle.subheadline.of(context)),
        if (options.length > 32)
          SizedBox(
            height: 180,
            child: PrismListView(
              itemCount: options.length,
              itemBuilder: (_, i) => Align(
                alignment: Alignment.centerLeft,
                child: option(options[i]),
              ),
            ),
          )
        else
          Wrap(
            spacing: listHeaderGap,
            runSpacing: listHeaderGap,
            children: options.map(option).toList(),
          ),
      ],
    );
  }

  Widget number(
    String title,
    String key,
    TextEditingController input,
    int max,
  ) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Text(title),
      TextField(
        controller: input,
        keyboardType: TextInputType.number,
        onChanged: (s) =>
            setState(() => intent[key] = (int.tryParse(s) ?? 0).clamp(0, max)),
      ),
    ],
  );
  Widget controls(ReportFilter f) {
    final options = report['plan'];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: infoSectionContentGap,
      children: [
        Wrap(
          spacing: listHeaderGap,
          runSpacing: listHeaderGap,
          children: [
            for (final (i, ref) in history.indexed)
              _FilterChip(
                label: i == 0 ? '最新报告' : '历史 $i',
                selected: ref == report['reportRef'],
                onSelected: (_) => setState(() => load(ref)),
              ),
          ],
        ),
        Text(
          '实测于 ${DateTime.parse(report["created"]).toLocal()} · ${options["rounds"]} 轮',
        ),
        if (receipt['appliedAt'] != null)
          Text('内核已确认 · ${DateTime.parse(receipt["appliedAt"]).toLocal()}'),
        for (final pair in [
          ('国家 / 地区', 'countries', 'countryCode'),
          ('州 / 省', 'regions', 'region'),
          ('城市', 'cities', 'city'),
        ])
          choices(
            pair.$1,
            pair.$2,
            f.options(pair.$3).keys,
            f.options(pair.$3),
          ),
        choices(
          '协议',
          'protocols',
          rows.map((r) => r['protocol'] as String).toSet(),
        ),
        Row(
          spacing: infoSectionContentGap,
          children: [
            Expanded(child: number('最大 204 毫秒', 'maxLatencyMs', delay, 15000)),
            Expanded(child: number('最快 N · 0 不限', 'fastestN', limit, 4096)),
          ],
        ),
        Wrap(
          spacing: listHeaderGap,
          runSpacing: listHeaderGap,
          children: [
            for (final p in [
              ('requireStable', '仅稳定', false),
              ('excludeHosting', '排除机房', false),
              ('keepUnknown', '保留未知', true),
            ])
              _FilterChip(
                label: p.$2,
                selected: intent[p.$1] ?? p.$3,
                onSelected: (v) => setState(() => intent[p.$1] = v),
              ),
          ],
        ),
        if (options['quality'] == true)
          choices('IP 类型', 'types', qualityTypes.take(4)),
        if ((options['services'] as List).isNotEmpty)
          choices(
            '必选服务 · 须全部通过',
            'requiredServices',
            List<String>.from(options['services']),
          ),
        Text(
          '手动保留优先于数量限制，连通失败的节点无法保留。',
          style: AppTextStyle.footnote.of(context),
        ),
        const Divider(),
      ],
    );
  }

  Widget result(Json r, ReportFilter f) {
    final String key = r['nodeRef'];
    final q = r['quality'];
    final reason = f.reasons[key]!;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: listHeaderGap,
      children: [
        Text(
          '${r["label"]} · ${r["protocol"]} · $reason',
          style: AppTextStyle.headline.of(context),
        ),
        Text(
          r['ok'] == true
              ? '${r["countryCode"]} / ${r["region"]} / ${r["city"]} · 204 ${r["connect204Ms"]} ms · TLS ${r["tlsMs"]} ms · 地理 ${r["geoMs"]} ms'
              : '失败 · ${r["reasonCode"]}',
        ),
        Wrap(
          spacing: listHeaderGap,
          runSpacing: listHeaderGap,
          children: [
            Chip(
              label: r['ok'] != true
                  ? '失败'
                  : r['stable'] == true
                  ? '稳定'
                  : '不稳定',
            ),
            Chip(label: '${q["type"]} · 风险 ${q["risk"]} · ${q["confidence"]}%'),
            for (final s in r['services'])
              Chip(label: '${s["serviceId"]} · ${s["status"]}'),
          ],
        ),
        if (r['ok'] == true)
          Wrap(
            spacing: listHeaderGap,
            children: [
              for (final pair in [
                ('keep', '保留', 'drop'),
                ('drop', '排除', 'keep'),
              ])
                _FilterChip(
                  label: pair.$2,
                  selected: reason == '手动${pair.$2}',
                  onSelected: (v) => setState(() {
                    toggle(pair.$1, key, v);
                    toggle(pair.$3, key, false);
                  }),
                ),
            ],
          ),
        const Divider(),
      ],
    );
  }

  Future<void> submit(bool rollback) async {
    setState(() => busy = true);
    try {
      await c.applyReport(
        id,
        report: report,
        intent: Map.of(intent),
        rollback: rollback,
      );
      if (mounted) {
        receipt = store.applied;
        dialogs.showBanner(rollback ? '已还原' : '已应用');
      }
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: c,
    builder: (context, _) {
      if (c.paused || c.installer.registry.find(id)?.enabled != true) {
        return const _Panel(title: '工作台', child: Text('扩展已暂停'));
      }
      if (history.isEmpty) {
        return const _Panel(title: '工作台', child: Text('暂无已提交的报告'));
      }
      final f = ReportFilter(rows, intent);
      final diff = f.diff(receipt['current']?['groups'] ?? {});
      final visible = f.search(term);
      final stale = c.runtime.isStale(id, report);
      final conflict = c.runtime.groupConflict(widget.extension, report);
      final old = previous == null
          ? null
          : f.diff(ReportFilter(previous!, intent).groups);
      final disabled = busy || c.runtime.runningAction(id) != null;
      final labels = {for (final row in rows) row['nodeRef']: row['label']};
      String label(dynamic k) => k == null ? '无' : labels[k] ?? '旧节点';
      return _Panel(
        title: '出口筛选 · ${f.selected.length} / ${rows.length}',
        child: CustomScrollView(
          slivers: [
            SliverToBoxAdapter(
              child: Padding(
                padding: figureCardPadding,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  spacing: infoSectionContentGap,
                  children: [
                    TextButton(
                      onPressed: () => setState(() => expanded = !expanded),
                      child: Text(expanded ? '收起筛选条件' : '展开筛选与历史报告'),
                    ),
                    if (expanded) controls(f),
                    if (conflict)
                      Text(
                        '目标组与现有策略组重名，已禁止覆盖。请先在设置中修改组名。',
                        style: TextStyle(color: context.colorScheme.error),
                      ),
                    if (stale)
                      Text(
                        '来源已更新，建议复测',
                        style: TextStyle(color: context.colorScheme.error),
                      ),
                    if (old != null)
                      Text(
                        '上次合格 ${old["before"]} → 本次 ${old["after"]} · 新增 ${old["added"].length} · 淘汰 ${old["removed"].length}',
                      ),
                    Text(
                      '对比已应用 · 新增入选 ${diff["added"].length} · 被淘汰 ${diff["removed"].length}',
                      style: AppTextStyle.headline.of(context),
                    ),
                    for (final k in ['added', 'removed'])
                      if (diff[k].isNotEmpty)
                        Text(
                          '${k == "added" ? "＋" : "－"} ${(diff[k] as List).take(20).map(label).join("、")}${diff[k].length > 20 ? "…" : ""}',
                        ),
                    for (final change in diff['defaults'].values)
                      Text('默认成员 · ${label(change[0])} → ${label(change[1])}'),
                    if (diff['single'] > 0)
                      Text(
                        '${diff["single"]} 个组仅单节点，无故障转移',
                        style: TextStyle(color: context.colorScheme.tertiary),
                      ),
                    Wrap(
                      children: [
                        TextButton(
                          onPressed:
                              disabled ||
                                  stale ||
                                  conflict ||
                                  f.selected.isEmpty
                              ? null
                              : () => _guard(context, () => submit(false)),
                          child: const Text('应用本次筛选'),
                        ),
                        TextButton(
                          onPressed: disabled || !c.runtime.canRollback(receipt)
                              ? null
                              : () => _guard(context, () => submit(true)),
                          child: const Text('恢复上次已应用版本'),
                        ),
                        for (final ext in ['json', 'md'])
                          TextButton(
                            onPressed: () => _guard(context, () async {
                              await picker.saveFile(
                                'egress.$ext',
                                utf8.encode(
                                  ReportStore.export(
                                    report,
                                    markdown: ext == 'md',
                                  ),
                                ),
                              );
                            }),
                            child: Text(
                              '匿名导出 ${ext == "md" ? "Markdown" : "JSON"}',
                            ),
                          ),
                      ],
                    ),
                    TextField(
                      controller: query,
                      decoration: const InputDecoration(hintText: '搜索节点、协议或地区'),
                      onChanged: (s) => setState(() => term = s),
                    ),
                    Text('显示 ${visible.length} 条 · 搜索不影响手选'),
                  ],
                ),
              ),
            ),
            SliverPrismList(
              itemCount: visible.length,
              itemBuilder: (_, i) => Padding(
                padding: figureCardPadding,
                child: result(visible[i], f),
              ),
            ),
          ],
        ),
      );
    },
  );
}
