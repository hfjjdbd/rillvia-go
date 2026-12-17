import 'dart:async';
import 'dart:io';
import 'package:fl_clash/extensions/card_model.dart';
import 'package:fl_clash/providers/providers.dart';
import 'package:fl_clash/common/common.dart' show dialogs;

import 'package:fl_clash/common/path.dart';
import 'package:fl_clash/common/preferences.dart';
import 'package:fl_clash/extensions/installer.dart';
import 'package:fl_clash/extensions/runtime.dart';
import 'package:fl_clash/extensions/scope.dart';
import 'package:fl_clash/extensions/store_index.dart';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

final pendingManualLocksProvider = Provider((_) => <(int, String, int)>{});

final extensionsProvider = FutureProvider<ExtensionsController>((ref) async {
  final paused = ref.watch(safeModeProvider);
  final pending = ref.read(pendingManualLocksProvider);
  final alarm = await preferences.quotaAlarm();
  final handler = ref.read(coreHandlerProvider);
  final controller = ExtensionsController(
    ExtensionInstaller.forAppData(Directory(await appPath.homeDirPath)),
    paused: paused,
    onPolicyAlarm: (record) => unawaited(
      preferences.saveQuotaAlarm(record).catchError((Object _) {
        dialogs.showBanner('配额策略与备用存储均不可写，本次会话已禁用自动切线');
      }),
    ),
    policyWarning: (message) => dialogs.showBanner(message),
    ledgerRpc: (method, args) => handler.ledgerRequest(method, args),
    selectionApplied: (id, group, member) {
      ref.read(profilesActionProvider.notifier).setSelection(id, group, member);
      ref.read(proxiesActionProvider.notifier).updateGroupsDebounce();
      ref.read(routeTrackerProvider.notifier).markPicked();
    },
    batch: (args) => ref.read(coreHandlerProvider).extensionBatch(args),
    applyCandidate: () => ref
        .read(setupActionProvider.notifier)
        .applyProfile(force: true, silence: true),
    providerReader: (name, cursor, limit) =>
        ref.read(coreHandlerProvider).listExtensionNodes(name, cursor, limit),
    targetProbe: (id, targets, timeout, workers) => ref
        .read(coreHandlerProvider)
        .probeExtensionEgress(
          requestId: id,
          nodeNames: [for (final t in targets) t['nodeRef'] as String],
          targets: targets,
          timeoutMs: timeout,
          concurrency: workers,
        ),
    probe:
        ({
          required requestId,
          required nodeNames,
          required timeoutMs,
          required concurrency,
        }) => ref
            .read(coreHandlerProvider)
            .probeExtensionEgress(
              requestId: requestId,
              nodeNames: nodeNames,
              timeoutMs: timeoutMs,
              concurrency: concurrency,
            ),
    cancelProbe: (id) =>
        ref.read(coreHandlerProvider).cancelExtensionEgressProbe(id),
  );
  controller.onConfigChanged = () => ref
      .read(setupActionProvider.notifier)
      .applyProfileDebounce(silence: true);
  if (!ref.mounted) {
    controller.dispose();
    throw StateError('扩展控制器已关闭');
  }
  ref.onDispose(controller.dispose);
  if (alarm.isNotEmpty) controller.runtime.ledger.restoreAlarm(alarm);
  // 首次加载及重建时，先处理所有手选，再允许后台任务启动。
  for (final key in pending.toList()) {
    if (key.$1 != ref.read(currentProfileIdProvider) ||
        key.$3 != ref.read(proxiesActionProvider.notifier).switchGeneration) {
      pending.remove(key);
      continue;
    }
    try {
      controller.runtime.ledger.manual(key.$1, key.$2);
      pending.remove(key);
    } catch (_) {
      /* 策略故障已锁死并告警，保留队列。 */
    }
  }
  if (!paused) {
    controller.startTriggers((message) => dialogs.showBanner(message));
  }
  unawaited(controller.refreshCards());
  return controller;
});

Future<ExtensionsController?> loadExtensions(Ref ref) async {
  try {
    return ref.read(extensionsProvider).value ??
        await ref.read(extensionsProvider.future);
  } catch (_) {
    return null;
  }
}

class ExtensionsController extends ChangeNotifier {
  final ExtensionInstaller installer;
  final indexes = <Uri, ExtensionStoreIndex>{};
  late final runtime = ExtensionRuntime(
    installer.registry,
    onReport: _notify,
    onNetworkCards: () {
      if (!_disposed) unawaited(refreshCards());
    },
    probe: probe,
    providerReader: providerReader,
    targetProbe: targetProbe,
    batch: batch,
    ledgerRpc: ledgerRpc,
    policyWarning: policyWarning,
    onPolicyAlarm: onPolicyAlarm,
    selectionApplied: selectionApplied,
    cancelProbe: cancelProbe,
  );
  final void Function(String)? policyWarning;
  final void Function(Map<String, dynamic>)? onPolicyAlarm;
  final LedgerRpc? ledgerRpc;
  final SelectionApplied? selectionApplied;
  Timer? _timer;
  void startTriggers(void Function(String) remind) {
    _timer ??= Timer.periodic(const Duration(seconds: 30), (_) async {
      if (_disposed || paused || !installer.registry.root.existsSync()) return;
      try {
        if (!installer.registry.activeExtensions.any(
          (e) => e.manifest.triggers.isNotEmpty,
        )) {
          return;
        }
        await runtime.ledger.syncDays();
        await runtime.ledger.checkTriggers(remind: remind);
        if (_disposed || _rendering != null) {
          return;
        }
        final version = _render;
        final next = await runtime.renderExtensionCards(
          triggeredOnly: true,
          stillValid: () => !_disposed && !paused && version == _render,
        );
        if (!_disposed && version == _render && !installer.registry.safeMode) {
          cards = {...cards, ...next};
          _notify();
        }
      } catch (_) {
        // Core 重连后下轮重试
      }
    });
  }

  final BatchRpc? batch;
  final Future<bool> Function()? applyCandidate;
  final EgressProbe? probe;
  final ProviderReader? providerReader;
  final TargetProbe? targetProbe;
  final Future<bool> Function(String)? cancelProbe;
  final bool paused;
  ExtensionsController(
    this.installer, {
    this.probe,
    this.batch,
    this.policyWarning,
    this.onPolicyAlarm,
    this.ledgerRpc,
    this.selectionApplied,
    this.applyCandidate,
    this.providerReader,
    this.targetProbe,
    this.cancelProbe,
    this.paused = false,
  });
  Map<String, ExtensionCardModel> cards = const {};
  bool _disposed = false;
  int _render = 0;
  Future<void>? _rendering;
  void _notify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _timer?.cancel();
    runtime.dispose();
    super.dispose();
  }

  void applied(ExtensionBuildSnapshot? snapshot) {
    if (_disposed || paused) return;
    runtime.setAppliedBuild(snapshot);
    unawaited(refreshCards());
  }

  // 配置应用和动作结束可能同时触发刷新。串行渲染，合并等待中的刷新。
  Future<void> refreshCards() {
    _render++;
    return _rendering ??= _renderCards().whenComplete(() => _rendering = null);
  }

  Future<void> _renderCards() async {
    while (!_disposed && !paused && installer.registry.root.existsSync()) {
      final current = _render;
      final next = await runtime.renderExtensionCards(
        stillValid: () => !_disposed && !paused && current == _render,
      );
      if (_disposed) return;
      if (current != _render) continue;
      cards = next;
      _notify();
      if (current == _render) return;
    }
  }

  Future<String> runAction(
    String id,
    String action, {
    bool restore = false,
  }) async {
    if (paused || _disposed) throw StateError('扩展已暂停');
    final result = await runtime.runAction(id, action, restore: restore);
    if (!result.cancelled && !_disposed) {
      if (result.rebuildProfile &&
          installer.registry.activeExtensions.any((e) => e.manifest.id == id)) {
        onConfigChanged?.call();
      }
      await refreshCards();
    }
    return result.message;
  }

  Future<void> applyReport(
    String id, {
    Map<String, dynamic>? report,
    Map<String, dynamic>? intent,
    bool rollback = false,
  }) async {
    if (paused || _disposed || applyCandidate == null) {
      throw StateError('无法应用配置');
    }
    await runtime.applyReport(
      id,
      applyCandidate!,
      report: report,
      intent: intent,
      rollback: rollback,
    );
    await refreshCards();
  }

  VoidCallback? onConfigChanged;
  int _checked = -1;
  bool _active = false;
  ExtensionRuntime? get profileRuntime {
    final registry = installer.registry;
    if (registry.revision != _checked) {
      _active = !paused && registry.root.existsSync() && runtime.needsProfile;
      _checked = registry.revision;
    }
    return _active ? runtime : null;
  }

  Future<void> refresh(Uri uri, {bool subscribe = false}) async {
    final index = await installer.fetchStoreIndex(uri, subscribe: subscribe);
    if (installer.registry.sources.any((s) => s.url == uri)) {
      indexes[uri] = index;
    }
    notifyListeners();
  }

  void remove(Uri uri) {
    installer.registry.removeSource(uri);
    indexes.remove(uri);
    notifyListeners();
  }

  void change(void Function(ExtensionInstaller) action) {
    final hadHooks = profileRuntime != null;
    final revision = installer.registry.revision;
    try {
      action(installer);
    } finally {
      if (installer.registry.revision != revision) {
        runtime.cancelAll();
        cards = const {};
        unawaited(refreshCards());
        if (hadHooks || profileRuntime != null) onConfigChanged?.call();
      }
      notifyListeners();
    }
  }
}
