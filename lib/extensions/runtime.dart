import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:crypto/crypto.dart';
import 'package:fl_clash/core/method.dart' show CoreMethodException, CoreMethod;
import 'package:rust_api/rust_api.dart';

import 'card_model.dart';
import 'filesystem.dart';
import 'kv_store.dart';
import 'manifest.dart';
import 'package_reader.dart';
import 'profile_patch.dart';
import 'profile_sanitizer.dart';
import 'registry.dart';
import 'report_store.dart';
import 'scope.dart';
import 'validation.dart';

part 'action.dart';
part 'direct_fallback.dart';
part 'smart_entry.dart';
part 'ledger.dart';
part 'job.dart';

typedef ExtensionEvaluator =
    Future<ExtensionEvalResult> Function({
      required String hook,
      required String script,
      required String contextJson,
    });
// 摘要和脱敏配置一起发布，避免预览或未通过 Core 的配置污染卡片。
typedef ExtensionBuildSnapshot = ({
  ProfileMetaSnapshot meta,
  int profileId,
  String digest,
  Map<String, Map<String, List<String>>> managed,
  String inlineDigest,
  Map<String, ProviderDefinition> definitions,
  Map<String, Map<String, ExtensionBuildReceipt>> receipts,
  Map<String, String> repairs,
  Map<String, ProviderScope> scopes,
  int revision,
  Map<String, Json> summaries,
});

typedef ProfileResult = ({
  ExtensionBuildSnapshot? snapshot,
  Json config,
  List<String> warnings,
  List<ExtensionRuntimeRecord> reports,
});

final class ExtensionRuntimeRecord {
  final String id, hook;
  final int durationMs;
  final List<ExtensionLog> logs;
  final List<String> warnings;
  final String? error;
  ExtensionRuntimeRecord(
    this.id,
    this.hook,
    this.durationMs,
    this.logs,
    this.warnings,
    this.error,
  );
}

final class ExtensionRuntime {
  final ExtensionRegistry registry;
  final ExtensionEvaluator evaluator;
  // 构建和卡片的 JS 预算为 3 秒，另给 Rust 中断和 FRB 回传留出时间。
  final Duration hostTimeout, actionTimeout;
  final _records = <(String, String), ExtensionRuntimeRecord>{};
  final void Function()? onReport;
  final EgressProbe? probe;
  final void Function(String)? policyWarning;
  final LedgerRpc? ledgerRpc;
  final SelectionApplied? selectionApplied;
  final void Function(Json)? onPolicyAlarm;
  final PolicyEpochStore? policyEpochStore;
  late final ledger = LedgerGuard(this);
  late final network = SmartEntryGuard(this);
  late final directFallback = DirectFallbackGuard(this);
  final void Function()? onNetworkCards;
  final BatchRpc? batch;
  final _jobs = <String, ProbeJob>{};
  final _staged = <String, Json>{};
  final _stale = <String>{};
  final TargetProbe? targetProbe;
  final ProviderReader? providerReader;
  late final _secret = scopeSecret(registry.root);

  // 失败回执仅供原生详情查看。不能将未应用的摘要当作 lastBuild 传给脚本。
  final _failed = <String, Json>{};
  int? _failedRevision;
  Json? receipt(String id) => _failedRevision == registry.revision
      ? _failed[id]
      : _applied?.revision == registry.revision
      ? _applied?.summaries[id]
      : null;

  void rejectBuild(ExtensionBuildSnapshot? candidate) {
    setAppliedBuild(null);
    if (candidate == null) return;
    _failedRevision = candidate.revision;
    for (final e in candidate.summaries.entries) {
      _failed[e.key] = {
        ...e.value,
        'applied': false,
        'patchApplied': false,
        'error': '内核未确认应用',
      };
    }
    onReport?.call();
  }

  Future<bool> providerChanged(String name) async {
    final snapshot = _applied;
    final reader = providerReader;
    if (snapshot == null ||
        snapshot.revision != registry.revision ||
        reader == null ||
        !snapshot.definitions.containsKey(name)) {
      return false;
    }
    final sources = snapshot.scopes.values
        .expand((s) => s.sources.values)
        .where((s) => s.name == name);
    if (sources.isEmpty) return false;
    try {
      final page = await reader(name, 0, 1);
      final changed =
          identical(snapshot, _applied) &&
          sources.any(
            (s) =>
                s.ready != page['ready'] ||
                s.ready && s.coreGeneration != page['generation'],
          );
      if (changed) {
        network.invalidate();
        directFallback.invalidate();
        for (final entry in snapshot.scopes.entries) {
          if (entry.value.sources.values.any(
            (s) => s.name == name && s.coreGeneration != page['generation'],
          )) {
            _stale.add(entry.key);
            if (_jobs.containsKey(entry.key)) {
              unawaited(cancelAction(entry.key));
            }
          }
        }
        onReport?.call();
      }
      return changed;
    } catch (_) {
      return false;
    }
  }

  Future<ProviderScope?> _scope(
    InstalledExtension e,
    int profileId,
    Map<String, ProviderDefinition> definitions, {
    bool active = true,
    required String inlineDigest,
  }) async {
    if (!e.grantedPermissions.contains(ExtensionPermission.providersReadMeta) &&
        !e.grantedPermissions.contains(ExtensionPermission.smartEntryDns)) {
      return null;
    }
    return ProviderScope.load(
      secret: _secret,
      extensionId: e.manifest.id,
      originKey: e.originKey,
      profileId: profileId,
      definitions: definitions,
      inlineDigest: inlineDigest,
      reader: active ? providerReader : null,
    );
  }

  final Future<bool> Function(String)? cancelProbe;
  final _running = <String, _ActionRun>{};
  ExtensionBuildSnapshot? _applied;
  int _publication = 0;
  bool _disposed = false;
  void dispose() {
    registry.runtimeListeners.remove(network.invalidate);
    registry.runtimeListeners.remove(directFallback.invalidate);
    _disposed = true;
    setAppliedBuild(null);
    cancelAll();
  }

  bool _canExecute(InstalledExtension e, int revision, int publication) {
    if (_disposed ||
        revision != registry.revision ||
        publication != _publication ||
        registry.safeMode) {
      return false;
    }
    final current = registry.find(e.manifest.id);
    return current != null &&
        current.enabled &&
        current.originKey == e.originKey &&
        current.packageSha256 == e.packageSha256 &&
        current.installedAt == e.installedAt;
  }

  Future<bool> Function()? restoreVerified;
  ExtensionBuildSnapshot? get activeBuild => _applied;
  bool _sameBuild(
    ExtensionBuildSnapshot? a,
    ExtensionBuildSnapshot? b,
    String id,
  ) {
    if (a == null || b == null) return a == null && b == null;
    if (a.profileId != b.profileId ||
        a.digest != b.digest ||
        a.inlineDigest != b.inlineDigest) {
      return false;
    }
    final left = a.scopes[id], right = b.scopes[id];
    if (left == null || right == null) return left == null && right == null;
    return _current(_stamp(left, true), right);
  }

  // 仅在内核确认后保存匿名归属。重启、换卡和 pending 期间不能只凭同名继承手选。
  File _ownersFile(int profileId) =>
      File(p.join(registry.root.path, 'provider-owners', '$profileId.json'));

  Json _owners(int profileId) {
    try {
      return readJson(_ownersFile(profileId), 256 * 1024, {});
    } catch (_) {
      return {};
    }
  }

  void setAppliedBuild(ExtensionBuildSnapshot? value) {
    _publication++;
    for (final id in _running.keys.toList()) {
      if (value == null || !_sameBuild(_applied, value, id)) {
        unawaited(cancelAction(id));
      }
    }
    _failed.clear();
    _failedRevision = null;
    _applied = value;
    network.publish();
    directFallback.publish();
    if (value != null && !_disposed && ledgerRpc != null) {
      unawaited(ledger.syncDays(recheck: true));
    }
    if (value != null) _stale.clear();
    if (value == null ||
        value.revision != registry.revision ||
        value.scopes.isEmpty) {
      return;
    }
    final bindings = <String, dynamic>{
      for (final e in value.receipts.entries)
        for (final group in e.value.values)
          if (group.members.isNotEmpty)
            value.scopes[e.key]!.groupRef(group.groupName): group.sourceRef,
    };
    if (bindings.isEmpty) return;
    try {
      atomicJson(_ownersFile(value.profileId), bindings, 256 * 1024);
    } catch (_) {
      // 配置已经生效，持久化失败时仍使用当前回执，缺失归属时回到首项。
    }
  }

  bool get needsProfile =>
      hasProfileHooks ||
      registry.activeExtensions.any((e) => e.manifest.triggers.isNotEmpty) ||
      _active(ExtensionPermission.directFallback).isNotEmpty ||
      _active(ExtensionPermission.smartEntryDns).isNotEmpty ||
      _active(ExtensionPermission.providersReadMeta).isNotEmpty ||
      _active(ExtensionPermission.profileReadMeta).any(
        (e) =>
            e.manifest.actions.isNotEmpty ||
            e.grantedPermissions.contains(ExtensionPermission.uiDashboardCard),
      );
  ExtensionRuntime(
    this.registry, {
    this.evaluator = evaluateExtension,
    this.hostTimeout = const Duration(milliseconds: 3500),
    this.actionTimeout = const Duration(milliseconds: 10500),
    this.onReport,
    this.probe,
    this.targetProbe,
    this.batch,
    this.onPolicyAlarm,
    this.policyEpochStore,
    this.policyWarning,
    this.ledgerRpc,
    this.selectionApplied,
    this.providerReader,
    this.cancelProbe,
    this.onNetworkCards,
  }) {
    registry.runtimeListeners.add(network.invalidate);
    registry.runtimeListeners.add(directFallback.invalidate);
  }

  Iterable<ExtensionRuntimeRecord> records(String id) =>
      _records.values.where((e) => e.id == id);
  void forget(String id) => _records.removeWhere((key, _) => key.$1 == id);

  List<InstalledExtension> _active(ExtensionPermission permission) {
    try {
      return registry.activeExtensions
          .where((e) => e.grantedPermissions.contains(permission))
          .toList();
    } catch (_) {
      return const [];
    }
  }

  bool get hasProfileHooks =>
      _active(ExtensionPermission.profilePatch).isNotEmpty;

  Future<ExtensionRuntimeRecord> _invoke(
    InstalledExtension e,
    String hook,
    Future<List<String>> Function(Json) accept, {
    required int revision,
    required int publication,
    bool Function()? stillValid,
    Json? profile,
    ProviderScope? scope,
    Json? action,
  }) async {
    final m = e.manifest;
    final grants = e.grantedPermissions;
    final networkVersion = network.revision;
    final directVersion = directFallback.revision;
    final timer = Stopwatch()..start();
    ExtensionEvalResult? result;
    String? error;
    List<String> warnings = const [];
    try {
      final script = readBytes(
        File(p.join(registry.root.path, 'packages', m.id, m.entry)),
        maxPackageBytes,
      );
      final context = <String, dynamic>{
        'settings': m.resolveWithDefaults(e.settings),
        if (scope != null &&
            batch != null &&
            grants.contains(ExtensionPermission.coreProbeEgress) &&
            grants.contains(ExtensionPermission.storageKv))
          ..._reportContext(e, scope, hook),
        if (hook == 'onRenderCard' &&
            scope != null &&
            grants.contains(ExtensionPermission.trafficReadLedger))
          'trafficStats': await ledger.stats(e, scope),
        if (hook == 'onRenderCard' &&
            grants.contains(ExtensionPermission.smartEntryDns))
          'entryHealth': await network.health(e),
        if (hook == 'onRenderCard' &&
            grants.contains(ExtensionPermission.directFallback))
          'directFallback': await directFallback.status(e),
        ...?action,
        if (grants.contains(ExtensionPermission.profileReadMeta) ||
            scope != null &&
                grants.contains(ExtensionPermission.providersReadMeta))
          'profileMeta': {
            if (grants.contains(ExtensionPermission.profileReadMeta))
              ...(profile != null
                      ? ProfileMetaSnapshot.fromConfig(profile)
                      : _applied?.meta ??
                            ProfileMetaSnapshot.fromConfig(const {}))
                  .toJson(),
            if (scope != null &&
                grants.contains(ExtensionPermission.providersReadMeta)) ...{
              'profileRef': scope.profileRef,
              if (grants.contains(ExtensionPermission.profileReadMeta))
                'inlineGeneration': scope.inlineGeneration,
              'providerSources': [
                for (final source in scope.sources.values) source.meta,
              ],
            },
          },
        if (hook == 'onRenderCard' && _applied?.revision == registry.revision)
          'lastBuild': ?_applied?.summaries[m.id],
        if (grants.contains(ExtensionPermission.storageKv))
          'kv': ExtensionKvStore(registry.root, m.id).readAll(),
      };
      if (!_canExecute(e, revision, publication) ||
          grants.contains(ExtensionPermission.smartEntryDns) &&
              networkVersion != network.revision ||
          grants.contains(ExtensionPermission.directFallback) &&
              directVersion != directFallback.revision ||
          stillValid?.call() == false) {
        throw StateError('扩展运行状态已变更');
      }
      result =
          await evaluator(
            script: utf8.decode(script),
            hook: hook,
            contextJson: jsonEncode(context),
          ).timeout(
            action == null ? hostTimeout : actionTimeout,
            onTimeout: () => ExtensionEvalResult(
              ok: false,
              error: '$hook 宿主等待超时',
              durationMs: timer.elapsedMilliseconds,
              logs: const [],
            ),
          );
      if (!_canExecute(e, revision, publication) && hook != 'onAction') {
        throw StateError('扩展运行状态已变更');
      }
      if (!result.ok) throw StateError(result.error ?? '执行失败');
      warnings = await accept(object(jsonDecode(result.resultJson!)));
    } catch (err) {
      error = err.toString();
      if (error.length > 512) error = error.substring(0, 512);
    }
    final logs = result?.logs ?? const <ExtensionLog>[];
    return ExtensionRuntimeRecord(
      m.id,
      hook,
      result?.durationMs ?? timer.elapsedMilliseconds,
      error != null && logs.isEmpty
          ? [ExtensionLog(level: 'error', text: error, truncated: false)]
          : logs,
      warnings,
      error,
    );
  }

  void _publish(List<ExtensionRuntimeRecord> reports) {
    for (final r in reports) {
      _records[(r.id, r.hook)] = r;
    }
    if (reports.isNotEmpty) onReport?.call();
  }

  Future<ProfileResult> applyProfileExtensions(
    Json config, {
    Future<void> Function(Json)? validate,
    bool rememberProfile = true,
    int profileId = 0,
    Map<String, String> selectedMap = const {},
    bool requireActiveProfile = false,
  }) async {
    final revision = registry.revision;
    final publication = _publication;
    final reports = <ExtensionRuntimeRecord>[];
    final warnings = <String>[];
    final summaries = <String, Json>{};
    final policies = <String, Map>{};
    final definitions = providerDefinitions(config);
    final inlineDigest = inlineContentDigest(config);
    final receipts = <String, Map<String, ExtensionBuildReceipt>>{};
    final repairs = <String, String>{};
    final scopes = <String, ProviderScope>{};
    final protectedGroups = <String>{};
    final managed = <String, Map<String, List<String>>>{};
    final sameCard = _applied?.profileId == profileId;
    final active =
        !requireActiveProfile ||
        sameCard &&
            definitions.entries.every(
              (e) => _applied?.definitions[e.key] == e.value,
            );
    for (final e in {
      for (final item in [
        ..._active(ExtensionPermission.providersReadMeta),
        ..._active(ExtensionPermission.smartEntryDns),
      ])
        item.manifest.id: item,
    }.values) {
      scopes[e.manifest.id] = (await _scope(
        e,
        profileId,
        definitions,
        active: active,
        inlineDigest: inlineDigest,
      ))!;
    }
    final owners = scopes.isNotEmpty && selectedMap.isNotEmpty
        ? _owners(profileId)
        : const <String, dynamic>{};
    var current = config;
    for (final e in _active(ExtensionPermission.profilePatch)) {
      final id = e.manifest.id;
      final groups = current['proxy-groups'];
      final groupCount = groups is List ? groups.whereType<Map>().length : 0;
      bool patched = false;
      final report = await _invoke(
        e,
        'onProfileBuild',
        (data) async {
          if (registry.revision != revision) return const <String>[];
          final patch = ProfilePatch.fromJson(
            data,
            allowSelections: e.grantedPermissions.contains(
              ExtensionPermission.providersSelectGroup,
            ),
          );
          final next = patch.apply(
            current,
            scope: scopes[id],
            selectedMap: selectedMap,
            previous: sameCard ? _applied?.receipts[id] ?? const {} : const {},
            protectedGroups: protectedGroups,
            rejectOverwrite: e.grantedPermissions.contains(
              ExtensionPermission.coreProbeEgress,
            ),
            bindings: owners,
          );
          await validate?.call(next.config);
          repairs.addAll(next.repairs);
          receipts[id] = {for (final r in next.receipts) r.groupName: r};
          managed[id] = {
            for (final g in patch.upsertProxyGroups)
              g['name'] as String: List<String>.from(g['proxies']),
            for (final r in next.receipts)
              if (r.members.isNotEmpty) r.groupName: r.members,
          };
          if (e.grantedPermissions.contains(
            ExtensionPermission.coreProbeEgress,
          )) {
            protectedGroups.addAll(managed[id]!.keys);
          }
          protectedGroups.addAll(
            next.receipts
                .where((r) => r.members.isNotEmpty)
                .map((r) => r.groupName),
          );
          patched =
              next.receipts.any((r) => r.members.isNotEmpty) ||
              patch.prependRules.isNotEmpty ||
              patch.appendRules.isNotEmpty ||
              patch.upsertProxyGroups.isNotEmpty ||
              patch.patchDns.isNotEmpty;
          if (patch.patchDns['nameserver-policy'] case final Map policy) {
            policies[id] = policy;
          }
          current = next.config;
          return next.warnings;
        },
        revision: revision,
        publication: publication,
        profile: current,
        scope: scopes[id],
      );
      if (registry.revision != revision) {
        return (
          config: config,
          snapshot: null,
          warnings: const <String>[],
          reports: const <ExtensionRuntimeRecord>[],
        );
      }
      summaries[id] = {
        'applied': report.error == null,
        'patchApplied': patched,
        if (scopes.containsKey(id))
          'groups': [
            for (final r
                in receipts[id]?.values ?? const <ExtensionBuildReceipt>[])
              r.toJson(),
          ],
        'warnings': report.warnings,
        // 不将宿主异常、路径或 Core 校验细节传回脚本。
        'error': report.error == null ? null : '扩展执行或配置校验失败',
        if (e.grantedPermissions.contains(ExtensionPermission.profileReadMeta))
          'groupCountBefore': groupCount,
      };
      reports.add(report);
      warnings.addAll(report.warnings);
    }
    // 后续补丁可以覆盖同一个 DNS 键，只对扩展自己的条目返回比较结果。
    final dns = current['dns'];
    final policy = dns is Map ? dns['nameserver-policy'] : null;
    for (final entry in policies.entries) {
      summaries[entry.key]!['dnsPolicyApplied'] =
          policy is Map &&
          entry.value.entries.every(
            (item) => jsonEncode(policy[item.key]) == jsonEncode(item.value),
          );
    }
    final snapshot = (
      meta: ProfileMetaSnapshot.fromConfig(current),
      digest: sha256.convert(utf8.encode(jsonEncode(current))).toString(),
      managed: managed,
      profileId: profileId,
      definitions: definitions,
      scopes: scopes,
      inlineDigest: inlineDigest,
      receipts: receipts,
      repairs: repairs,
      revision: revision,
      summaries: summaries,
    );
    if (rememberProfile &&
        !_disposed &&
        revision == registry.revision &&
        publication == _publication) {
      setAppliedBuild(snapshot);
    }
    _publish(reports);
    return (
      config: current,
      warnings: warnings,
      reports: reports,
      snapshot: snapshot,
    );
  }

  Future<Map<String, ExtensionCardModel>> renderExtensionCards({
    bool triggeredOnly = false,
    bool Function()? stillValid,
  }) async {
    final revision = registry.revision;
    final publication = _publication;
    final cards = <String, ExtensionCardModel>{};
    final reports = <ExtensionRuntimeRecord>[];
    for (final e in _active(ExtensionPermission.uiDashboardCard)) {
      if (triggeredOnly && e.manifest.triggers.isEmpty) continue;
      reports.add(
        await _invoke(
          e,
          'onRenderCard',
          (data) async {
            cards[e.manifest.id] = ExtensionCardModel.fromJson(
              data,
              e.manifest,
            );
            return const [];
          },
          revision: revision,
          publication: publication,
          stillValid: stillValid,
          scope:
              e.grantedPermissions.contains(
                    ExtensionPermission.providersReadMeta,
                  ) &&
                  _applied?.revision == revision
              ? _applied?.scopes[e.manifest.id]
              : null,
        ),
      );
      if (_disposed ||
          publication != _publication ||
          registry.revision != revision) {
        return {};
      }
    }
    _publish(reports);
    return cards;
  }
}
