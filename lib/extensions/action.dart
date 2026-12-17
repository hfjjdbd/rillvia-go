part of 'runtime.dart';

typedef TargetProbe =
    Future<Json> Function(
      String id,
      List<Json> targets,
      int timeout,
      int concurrency,
    );
typedef ActionProgress = ({String phase, int completed, int total});

typedef EgressProbe =
    Future<Json> Function({
      required String requestId,
      required List<String> nodeNames,
      required int timeoutMs,
      required int concurrency,
    });

typedef ExtensionActionResult = ({
  String message,
  bool rebuildProfile,
  bool cancelled,
});

final class _ActionRun {
  final String action, label;
  String? requestId;
  ActionProgress progress = (phase: '准备', completed: 0, total: 0);
  bool cancelled = false;
  final released = Completer<void>();
  final bool restore;
  _ActionRun(this.action, this.label, this.restore);
}

int _sequence = 0;

// 只把协议内字段送回 JS，忽略内核将来可能附带的调试信息。
Json _stepResult(Json raw, Set<String> names, {bool external = false}) {
  final rows = <Json>[];
  for (final value in array(raw['results'], 'results')) {
    final row = object(value);
    final name = text(row['nodeName'], 'nodeName');
    check(names.remove(name), 'nodeName');
    final latency = typed<int>(row['latencyMs'], 'latencyMs');
    check(latency >= 0, 'latencyMs');
    final error = row['error'] ?? '';
    rows.add({
      if (external) 'nodeRef': name else 'nodeName': name,
      'ok': typed<bool>(row['ok'], 'ok'),
      'latencyMs': latency,
      for (final field in ['ip', 'country', 'countryCode', 'region', 'city'])
        field: typed<String>(row[field] ?? '', field),
      'error': const {'', 'timeout', 'not_found', 'failed'}.contains(error)
          ? error
          : 'failed',
    });
  }
  return {'results': rows, 'cancelled': false};
}

extension ExtensionActions on ExtensionRuntime {
  ActionProgress? progress(String id) => _running[id]?.progress;
  String? runningAction(String id) => _running[id]?.action;
  String? runningLabel(String id) => _running[id]?.label;
  bool cancelling(String id) => _running[id]?.cancelled ?? false;

  Future<void> cancelAction(String id) async {
    final run = _running[id];
    if (run == null || run.cancelled) return;
    run.cancelled = true;
    onReport?.call();
    final job = _jobs[id];
    if (job != null) {
      await job.cancel();
      return;
    }
    final request = run.requestId;
    if (request == null) return;
    try {
      await cancelProbe!(request);
    } catch (_) {
      // IPC 断开时仍丢弃迟到结果，Core 每个节点有独立截止时间。
    }
  }

  void cancelAll() {
    for (final id in _running.keys.toList()) {
      unawaited(cancelAction(id));
    }
  }

  Future<ExtensionActionResult> runAction(
    String id,
    String actionId, {
    bool restore = false,
    bool triggered = false,
    ({int networkEpoch, String reason})? networkEvent,
    Set<String>? thresholdSources,
  }) async {
    final e = registry.activeExtensions
        .where((e) => e.manifest.id == id)
        .firstOrNull;
    final action = e?.manifest.actions
        .where((a) => a.id == actionId)
        .firstOrNull;
    if (e == null || action == null) {
      throw StateError('扩展未启用或动作未声明');
    }
    if (restore) check(resumableAction(e.manifest)?.id == actionId, '断点动作已变更');
    check(!_running.containsKey(id), '动作正在运行');
    check(!_staged.containsKey(id), '应用进行中');
    if (networkEvent != null) {
      check(
        triggered &&
            e.grantedPermissions.contains(ExtensionPermission.networkChange) &&
            e.manifest.triggers.any(
              (t) => t['type'] == 'network_change' && t['actionId'] == actionId,
            ) &&
            const {
              'route_changed',
              'connectivity_changed',
            }.contains(networkEvent.reason),
        'network_change',
      );
    }
    final revision = registry.revision;
    final networkRevision = network.revision;
    final directRevision = directFallback.revision;
    final run = _running[id] = _ActionRun(actionId, action.label, restore);
    final timer = Stopwatch()..start();
    final logs = <ExtensionLog>[];
    String? error;
    String message = '';
    final snapshot = _applied;
    final publication = _publication;
    void update(String phase, int completed, int total) {
      run.progress = (phase: phase, completed: completed, total: total);
      onReport?.call();
    }

    bool valid() =>
        !_disposed &&
        (!e.grantedPermissions.contains(ExtensionPermission.directFallback) ||
            publication == _publication &&
                directRevision == directFallback.revision) &&
        (!e.grantedPermissions.contains(ExtensionPermission.smartEntryDns) &&
                networkEvent == null ||
            publication == _publication &&
                networkRevision == network.revision &&
                (networkEvent == null ||
                    networkEvent.networkEpoch == network.networkEpoch)) &&
        (!e.grantedPermissions.contains(
              ExtensionPermission.trafficReadLedger,
            ) ||
            publication == _publication) &&
        _sameBuild(snapshot, _applied, id) &&
        !run.cancelled &&
        revision == registry.revision &&
        !registry.safeMode;
    onReport?.call();
    try {
      final scope =
          e.grantedPermissions.contains(
                ExtensionPermission.trafficReadLedger,
              ) &&
              !e.grantedPermissions.contains(
                ExtensionPermission.coreProbeEgress,
              )
          ? snapshot?.scopes[id]
          : snapshot == null
          ? null
          : await _scope(
              e,
              snapshot.profileId,
              snapshot.definitions,
              inlineDigest: snapshot.inlineDigest,
            );
      final maxSteps = scope == null ? 8 : 129;
      var completed = 0;
      int? planned;
      Object? state;
      Json? stepResult;
      for (var step = 0; step < maxSteps && valid(); step++) {
        late Json data;
        final report = await _invoke(
          e,
          'onAction',
          (result) async {
            data = result;
            return const [];
          },
          revision: revision,
          publication: step == 0 ? publication : _publication,
          stillValid: valid,
          scope: scope,
          action: {
            if (networkEvent != null)
              'event': {
                'networkEpoch': networkEvent.networkEpoch,
                'reason': networkEvent.reason,
              },
            'actionId': actionId,
            if (thresholdSources != null)
              'thresholdSources': thresholdSources.toList(),
            'step': step,
            'state': state,
            'stepResult': stepResult,
          },
        );
        logs.addAll(report.logs);
        if (!valid()) break;
        if (report.error case final String issue) throw StateError(issue);
        if (restore && step == 0) {
          check(
            data['done'] == false &&
                data['call'] is Json &&
                data['call']['primitive'] == 'core.probeBatch',
            '续跑计划已变更',
          );
        }
        if (typed<bool>(data['done'], 'done')) {
          only(data, 'done message kvUpdates kvDeletes rebuildProfile');
          check(planned == null || completed == planned, '探测计划未完成');
          message = data.containsKey('message')
              ? boundedText(data['message'], 'message', 512)
              : '';
          final rebuild =
              data.containsKey('rebuildProfile') &&
              typed<bool>(data['rebuildProfile'], 'rebuildProfile');
          if (data.containsKey('kvUpdates') || data.containsKey('kvDeletes')) {
            check(
              e.grantedPermissions.contains(ExtensionPermission.storageKv),
              'storage:kv',
            );
            final updates = data.containsKey('kvUpdates')
                ? object(data['kvUpdates'])
                : <String, dynamic>{};
            final deletes = data.containsKey('kvDeletes')
                ? array(
                    data['kvDeletes'],
                    'kvDeletes',
                  ).map((v) => boundedText(v, 'key', 256)).toList()
                : <String>[];
            final removed = deletes.toSet();
            for (final key in updates.keys) {
              boundedText(key, 'key', 256);
              check(!removed.contains(key), 'KV 键冲突');
            }
            check(removed.length == deletes.length, '重复删除');
            final job = _jobs[id];
            if (job != null) {
              check(
                job.candidate != null && updates['reportRef'] == job.id,
                '报告不匹配',
              );
              await job.verifyCompletion();
              if (!valid()) break;
              reports(id).commit(job.candidate!, updates, deletes);
            } else {
              ExtensionKvStore(registry.root, id).apply(updates, deletes);
            }
          }
          if (completed > 0) update('已完成', completed, completed);
          if (!triggered &&
              actionId == 'reset_alerts' &&
              scope != null &&
              e.grantedPermissions.contains(
                ExtensionPermission.trafficReadLedger,
              )) {
            ledger.resetAlerts(e);
          }
          return (
            message: message,
            rebuildProfile: !triggered && rebuild,
            cancelled: false,
          );
        }
        check(!_jobs.containsKey(id), '批量完成后只允许提交或放弃本次报告');
        only(data, 'done state call');
        check(step + 1 < maxSteps, '动作超过 $maxSteps 步');
        state = data['state'];
        check(utf8.encode(jsonEncode(state)).length <= 256 * 1024, 'state');
        final call = object(data['call']);
        only(call, 'primitive args plannedTotal');
        if (call.containsKey('plannedTotal')) {
          final count = typed<int>(call['plannedTotal'], 'plannedTotal');
          check(
            count >= 0 &&
                count <= 32768 &&
                (planned == null || planned == count),
            'plannedTotal',
          );
          planned = count;
        }
        final args = object(call['args']);
        if (call['primitive'] == 'core.directFallback') {
          only(args, 'op');
          final op = text(args['op'] ?? 'status', 'op');
          check(
            step == 0 &&
                const {'status', 'clear_cache'}.contains(op) &&
                (op == 'status' || !triggered) &&
                e.grantedPermissions.contains(
                  ExtensionPermission.directFallback,
                ),
            'network:direct_fallback',
          );
          stepResult = await directFallback.status(
            e,
            clearCache: op == 'clear_cache',
          );
          continue;
        }
        if (call['primitive'] == 'core.smartEntryDns') {
          only(args, 'refresh');
          final refresh = typed<bool>(args['refresh'] ?? false, 'refresh');
          check(
            step == 0 &&
                (!refresh || !triggered) &&
                e.grantedPermissions.contains(
                  ExtensionPermission.smartEntryDns,
                ),
            'network:smart_entry_dns',
          );
          stepResult = {'sources': await network.health(e, refresh: refresh)};
          continue;
        }
        if (call['primitive'] == 'core.getTrafficStats') {
          only(args, 'sourceRef');
          if (scope == null) throw const FormatException('来源不可用');
          final ref = args['sourceRef'];
          if (ref != null) scope.source(text(ref, 'sourceRef'));
          final rows = await ledger.stats(e, scope);
          stepResult = {
            'sources': rows
                .where((r) => ref == null || ref == r['sourceRef'])
                .toList(),
          };
          continue;
        }
        if (call['primitive'] == 'core.selectProxy') {
          if (scope == null) throw const FormatException('来源不可用');
          stepResult = {'status': await ledger.select(e, scope, args, valid)};
          continue;
        }
        if (call['primitive'] == 'core.probeBatch') {
          if (scope == null || snapshot == null || batch == null || step != 0) {
            throw const FormatException('批量探测不可用');
          }
          stepResult = await _probeBatch(e, scope, snapshot, args, run, valid);
          completed = stepResult['total'] as int;
          continue;
        }
        if (call['primitive'] == 'core.listProviderNodes') {
          only(args, 'sourceRef cursor limit');
          if (scope == null) throw const FormatException('providers:read_meta');
          final ref = text(args['sourceRef'], 'sourceRef');
          final cursor = typed<int>(args['cursor'] ?? 0, 'cursor');
          stepResult = scope.list(
            ref,
            cursor,
            typed<int>(args['limit'] ?? 128, 'limit'),
          );
          update('枚举节点', completed, planned ?? 0);
          continue;
        }
        check(
          call['primitive'] == 'core.probeEgress' &&
              e.grantedPermissions.contains(
                ExtensionPermission.coreProbeEgress,
              ),
          'core:probe_egress',
        );
        final external = args.containsKey('nodeRefs');
        only(
          args,
          external
              ? 'sourceRef nodeRefs timeoutMs concurrency'
              : 'nodeNames timeoutMs concurrency',
        );
        final field = external ? 'nodeRefs' : 'nodeNames';
        final names = array(
          args[field],
          field,
        ).map((v) => boundedText(v, field, 256)).toSet();
        check(names.isNotEmpty && names.length <= 256, field);
        List<Json>? targets;
        if (external) {
          if (scope == null || targetProbe == null) {
            throw const FormatException('providers:read_meta');
          }
          targets = scope.resolve(text(args['sourceRef'], 'sourceRef'), names);
        } else {
          check(
            e.grantedPermissions.contains(ExtensionPermission.profileReadMeta),
            'profile:read_meta',
          );
          final allowed =
              (snapshot?.meta.toJson()['proxies'] as List? ?? const [])
                  .map((p) => p['name'])
                  .toSet();
          check(allowed.containsAll(names), '未授权的内联节点');
        }
        int option(String key, int fallback) =>
            args.containsKey(key) ? typed<int>(args[key], key) : fallback;
        check((external || probe != null) && cancelProbe != null, '探测服务');
        final total = planned ?? 0;
        check(planned == null || completed + names.length <= total, '探测数量超过计划');
        final timeout = option('timeoutMs', 5000).clamp(1000, 15000);
        final workers = option('concurrency', 2).clamp(1, 4);
        // 对来源分小批上报，批间复核取消和代际。旧内联请求保留一次 IPC。
        final results = <Json>[];
        for (var offset = 0; offset < names.length && valid();) {
          final batch = targets?.skip(offset).take(16).toList();
          final keys = batch == null
              ? names
              : {for (final t in batch) t['nodeRef'] as String};
          final count = keys.length;
          update('实测出口', completed, total);
          if (!valid()) break;
          final request = run.requestId =
              'ext-${DateTime.now().microsecondsSinceEpoch}-${++_sequence}';
          final raw = batch != null
              ? await targetProbe!(request, batch, timeout, workers)
              : await probe!(
                  requestId: request,
                  nodeNames: keys.toList(),
                  timeoutMs: timeout,
                  concurrency: workers,
                );
          run.requestId = null;
          if (!valid() || typed<bool>(raw['cancelled'], 'cancelled')) {
            run.cancelled = true;
            break;
          }
          final result = _stepResult(raw, keys, external: external);
          check(!external || keys.isEmpty, '来源探测结果不完整');
          results.addAll((result['results'] as List).cast<Json>());
          completed += count;
          offset += count;
        }
        if (!valid()) break;
        stepResult = {'results': results, 'cancelled': false};
        update('整理结果', completed, total);
      }
      run.cancelled = true;
      return (message: '已取消', rebuildProfile: false, cancelled: true);
    } catch (err) {
      if (run.cancelled) {
        return (message: '已取消', rebuildProfile: false, cancelled: true);
      }
      final reason = err.toString();
      error = reason.length > 512 ? reason.substring(0, 512) : reason;
      rethrow;
    } finally {
      final job = _jobs.remove(id);
      _running.remove(id);
      run.released.complete();
      job?.close();
      final status = run.cancelled
          ? '已取消'
          : error ?? (message.isEmpty ? '已完成' : message);
      logs.add(
        ExtensionLog(
          level: error == null ? 'info' : 'error',
          text: '$actionId · $status',
          truncated: false,
        ),
      );
      _publish([
        ExtensionRuntimeRecord(
          id,
          'onAction',
          timer.elapsedMilliseconds,
          logs,
          const [],
          error,
        ),
      ]);
    }
  }
}
