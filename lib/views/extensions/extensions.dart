import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/extensions/card_model.dart';
import 'package:fl_clash/extensions/installer.dart';
import 'package:fl_clash/extensions/manifest.dart';
import 'package:fl_clash/extensions/registry.dart';
import 'package:fl_clash/extensions/runtime.dart';
import 'package:fl_clash/extensions/report_store.dart';
import 'package:fl_clash/extensions/validation.dart' show Json;
import 'package:fl_clash/extensions/store_index.dart';
import 'package:fl_clash/extensions/validation.dart' show compareSemver, webUrl;
import 'package:fl_clash/providers/extensions.dart';
import 'package:fl_clash/providers/providers.dart';
import 'package:fl_clash/ui/icons/icons.dart';
import 'package:fl_clash/widgets/widgets.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:url_launcher/url_launcher.dart';

part 'install.dart';
part 'catalog.dart';
part 'details.dart';
part 'workbench.dart';
part 'readme.dart';
part 'settings.dart';

String _permission(ExtensionPermission p) => switch (p) {
  ExtensionPermission.directFallback =>
    '配置本体可选物理直连回退出站（默认关闭，需在权限与安全中指定目标组与备用组，仅处理授权组的 TCP 流量）',
  ExtensionPermission.networkChange => '接收切网原因与网络代次，不提供网络名称、设备或地址',
  ExtensionPermission.smartEntryDns =>
    '仅为宿主逐项授权的来源探测入口并读取健康摘要。启用地域 ECS 将向选定 DoH 上游附带所选地域网段前缀。',
  ExtensionPermission.trafficReadLedger => '读取来源月度汇总与远程流量摘要，不含连接详情',
  ExtensionPermission.proxySelectGroup => '仅在逐组授权后切换新连接，手动选择优先',
  ExtensionPermission.profileReadMeta => '读取脱敏配置摘要',
  ExtensionPermission.profilePatch => '修改规则、策略组和 DNS',
  ExtensionPermission.storageKv => '读写本扩展的本地存储',
  ExtensionPermission.providersReadMeta => '分页读取匿名来源和节点摘要',
  ExtensionPermission.providersSelectGroup => '按匿名节点选集生成来源策略组',
  ExtensionPermission.coreProbeServices => '批量检查所选公开服务（固定 13 项）',
  ExtensionPermission.coreProbeIpQuality => '向六个 HTTPS 来源查询实测出口的类型与风险',
  ExtensionPermission.coreProbeEgress => '经节点查询出口 IP 与地区',
  ExtensionPermission.uiDashboardCard => '展示仪表盘卡片',
};

Future<void> _guard(
  BuildContext context,
  Future<void> Function() action,
) async {
  try {
    await action();
  } catch (e) {
    if (context.mounted) {
      await showFloatingDialog<void>(
        context: context,
        child: AlertDialog(title: '操作失败', child: Text(e.toString())),
      );
    }
  }
}

List<Widget> _buttons(BuildContext context, String confirm) => [
  TextButton(
    onPressed: () => Navigator.of(context).pop(false),
    child: const Text('取消'),
  ),
  TextButton(
    onPressed: () => Navigator.of(context).pop(true),
    child: Text(confirm),
  ),
];

class ExtensionActionButtons extends StatelessWidget {
  final ExtensionManifest manifest;
  final ExtensionsController controller;
  final List<String>? ids;
  const ExtensionActionButtons(
    this.manifest,
    this.controller, {
    super.key,
    this.ids,
  });

  Future<void> _invoke(
    BuildContext context,
    ExtensionActionDef action, {
    bool restore = false,
  }) async {
    final revision = controller.installer.registry.revision;
    if (action.confirmText case final String prompt) {
      final confirmed = await showFloatingDialog<bool>(
        context: context,
        child: AlertDialog(
          title: action.label,
          actions: _buttons(context, '确认'),
          child: Text(prompt),
        ),
      );
      if (confirmed != true ||
          !context.mounted ||
          controller.installer.registry.revision != revision) {
        return;
      }
    }
    if (restore && controller.runtime.job(manifest.id) != null) {
      await controller.runtime.resumeJob(manifest.id);
      return;
    }
    final message = await controller.runAction(
      manifest.id,
      action.id,
      restore: restore,
    );
    if (context.mounted) dialogs.showBanner(message);
  }

  @override
  Widget build(BuildContext context) {
    final runtime = controller.runtime;
    final id = manifest.id;
    if (runtime.runningLabel(id) case final String label) {
      final progress = runtime.progress(id)!;
      final cancelling = runtime.cancelling(id);
      final job = runtime.job(id);
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          LinearProgressIndicator(
            value: progress.total > 0
                ? (progress.completed / progress.total).clamp(0, 1)
                : null,
          ),
          Text(
            progress.total > 0
                ? '${progress.phase} · ${progress.completed}/${progress.total}'
                : progress.phase,
            style: AppTextStyle.footnote.of(context),
          ),
          if (job != null)
            Text('合格 ${job.passed} · 不稳定 ${job.unstable} · 失败 ${job.failed}'),
          Wrap(
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Text(label),
              if (job != null &&
                  !cancelling &&
                  job.phase != ProbePhase.completed)
                TextButton(
                  onPressed: !job.started || job.pausing
                      ? null
                      : () => _guard(
                          context,
                          () => job.phase == ProbePhase.paused
                              ? _invoke(
                                  context,
                                  manifest.actions.firstWhere(
                                    (a) => a.id == runtime.runningAction(id),
                                  ),
                                  restore: true,
                                )
                              : job.pause(),
                        ),
                  child: Text(
                    job.phase == ProbePhase.paused
                        ? '继续'
                        : job.pausing
                        ? '收尾中…'
                        : '暂停',
                  ),
                ),
              TextButton(
                onPressed: cancelling ? null : () => runtime.cancelAction(id),
                child: Text(cancelling ? '取消中…' : '取消'),
              ),
            ],
          ),
        ],
      );
    }
    return Wrap(
      children: [
        if (runtime.resumableAction(manifest) case final action?)
          TextButton(
            onPressed: () =>
                _guard(context, () => _invoke(context, action, restore: true)),
            child: const Text('继续上次暂停的任务'),
          ),
        for (final a in manifest.actions)
          if (ids == null || ids!.contains(a.id))
            TextButton(
              onPressed: () => _guard(context, () => _invoke(context, a)),
              child: Text(a.label),
            ),
      ],
    );
  }
}

class ExtensionStatus extends StatelessWidget {
  final ExtensionCardModel model;
  final ExtensionManifest manifest;
  final ExtensionsController controller;
  final bool dashboard;
  const ExtensionStatus(
    this.model,
    this.manifest,
    this.controller, {
    super.key,
    this.dashboard = false,
  });

  @override
  Widget build(BuildContext context) {
    final scheme = context.colorScheme;
    final tone = switch (model.badgeTone) {
      'success' => scheme.primary,
      'warning' => scheme.tertiary,
      'error' => scheme.error,
      _ => scheme.onSurfaceVariant,
    };
    return Column(
      spacing: infoSectionContentGap,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Wrap(
          spacing: listHeaderGap,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            if (dashboard || manifest.name != model.title)
              Text(model.title, style: AppTextStyle.headline.of(context)),
            if (model.badgeText case final String badge)
              Text(
                badge,
                style: AppTextStyle.footnote.of(context).copyWith(color: tone),
              ),
          ],
        ),
        if (model.subtitle case final String subtitle)
          Text(subtitle, style: TextStyle(color: scheme.onSurfaceVariant)),
        for (final bar in model.bars) ...[
          Text(
            '${bar.label} · ${bar.usedText} / ${bar.limitText}',
            style: AppTextStyle.subheadline.of(context),
          ),
          LinearProgressIndicator(
            value: bar.ratio,
            color: switch (bar.tone) {
              'error' => scheme.error,
              'warning' => scheme.tertiary,
              'success' => scheme.primary,
              _ => scheme.onSurfaceVariant,
            },
          ),
        ],
        for (final metric in model.metrics)
          Row(
            spacing: listHeaderGap,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: Text(
                  metric.label,
                  style: TextStyle(color: scheme.onSurfaceVariant),
                ),
              ),
              Expanded(child: Text(metric.value, textAlign: TextAlign.end)),
            ],
          ),
        if (!dashboard && model.table != null) _ResultsTable(model.table!),
        if (dashboard && model.actions.isNotEmpty)
          ExtensionActionButtons(manifest, controller, ids: model.actions),
      ],
    );
  }
}

class _ResultsTable extends StatelessWidget {
  final ExtensionTable table;
  const _ResultsTable(this.table);
  @override
  Widget build(BuildContext context) {
    Widget row(List<String> cells, {bool header = false}) => Row(
      spacing: listHeaderGap,
      children: [
        for (final cell in cells)
          Expanded(
            child: Text(
              cell,
              overflow: TextOverflow.ellipsis,
              maxLines: 1,
              style: header ? AppTextStyle.headline.of(context) : null,
            ),
          ),
      ],
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        row(table.columns, header: true),
        const Divider(),
        ConstrainedBox(
          constraints: const BoxConstraints(maxHeight: 240),
          child: PrismListView(
            shrinkWrap: true,
            itemCount: table.rows.length,
            itemBuilder: (_, i) => Column(
              children: [if (i > 0) const Divider(), row(table.rows[i])],
            ),
          ),
        ),
      ],
    );
  }
}
