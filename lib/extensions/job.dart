part of 'runtime.dart';

typedef BatchRpc = Future<Json> Function(Json command);

enum ProbePhase {
  queued,
  scanning,
  verifying,
  paused,
  cancelling,
  cancelled,
  failed,
  completed,
}

const _templateVersion = 1;
Json _stamp(ProviderScope s, bool external) => {
  'profileRef': s.profileRef,
  'templateVersion': _templateVersion,
  'generations': external
      ? {for (final src in s.sources.values) src.ref: src.generation}
      : {'inline': s.inlineGeneration},
};
bool _current(Json report, ProviderScope s) {
  final expected = _stamp(
    s,
    !(report['generations'] as Map).containsKey('inline'),
  );
  final actual = object(report['generations']);
  return report['profileRef'] == expected['profileRef'] &&
      report['templateVersion'] == _templateVersion &&
      actual.length == expected['generations'].length &&
      actual.entries.every((e) => expected['generations'][e.key] == e.value);
}

Json _cleanResult(Json r, Json meta) {
  final q = object(r['quality']);
  final region = RegExp(r"^[\p{L}\p{M}\p{N} .,'’()-]{0,128}$", unicode: true);
  return {
    ...meta,
    'ok': r['ok'] == true,
    'stable': r['stable'] == true,
    for (final k in ['countryCode', 'region', 'city'])
      k: region.hasMatch(r[k]) ? r[k] : '',
    for (final k in ['connect204Ms', 'geoMs', 'tlsMs']) k: typed<int>(r[k], k),
    'reasonCode':
        const [
          'ok',
          'not_204',
          'geo_failed',
          'trace_mismatch',
          'unstable',
        ].contains(r['reasonCode'])
        ? r['reasonCode']
        : 'unknown',
    'quality': {
      'type': qualityTypes.contains(q['type']) ? q['type'] : 'unknown',
      'risk': const ['high', 'low'].contains(q['risk']) ? q['risk'] : 'unknown',
      'confidence': q['confidence'] is int ? q['confidence'] : 0,
      'sourceTime': q['sourceTime'] is int ? q['sourceTime'] : 0,
    },
    'services': [
      for (final s in array(r['services'], 'services'))
        if (serviceIds.contains(s['serviceId']))
          {
            'serviceId': s['serviceId'],
            'status':
                const ['ok', 'blocked', 'restricted'].contains(s['status'])
                ? s['status']
                : 'unknown',
            'reasonCode':
                RegExp(r'^[a-z-]{1,32}$').hasMatch(s['reasonCode'] ?? '')
                ? s['reasonCode']
                : 'unknown',
            if (RegExp(r'^[A-Z]{2}$').hasMatch(s['region'] ?? ''))
              'region': s['region'],
            if (s['inferred'] == true) 'inferred': true,
          },
    ],
  };
}

// 事件仅作增量。非连续序号、断线及暂停均由完整快照收敛。
class ProbeJob {
  final String id;
  final BatchRpc rpc;
  final ReportStore store;
  final Map<String, Json> metadata;
  final Json stamp;
  final void Function() notify;
  final _ActionRun _run;
  final results = <String, Json>{};
  Json? candidate;
  int seq = -1, passed = 0, unstable = 0, failed = 0;
  ProbePhase phase = ProbePhase.queued;
  bool pausing = false, closed = false, started = false;
  Timer? _throttle;
  Completer<void> _wake = Completer();
  ProbeJob._(
    this.id,
    this.rpc,
    this.store,
    this.metadata,
    this.stamp,
    this.notify,
    this._run,
  );
  void _signal() {
    if (!_wake.isCompleted) _wake.complete();
  }

  void frame(Json f, {bool snapshot = false}) {
    if (closed || _run.cancelled || f['jobRef'] != id || f['seq'] <= seq) {
      return;
    }
    if (!snapshot && f['seq'] != seq + 1) {
      _signal();
      return;
    }
    if (snapshot && f['state'] == 'failed') {
      phase = ProbePhase.failed;
      _signal();
      return;
    }
    if (snapshot) check(f['total'] == metadata.length, '任务规模不符');
    if (snapshot) results.clear();
    for (final value in f['rows'] ?? []) {
      final r = object(value);
      final String key = r['nodeRef'];
      results[key] = _cleanResult(r, metadata[key]!);
    }
    if (results.length != f['completed']) {
      check(!snapshot, '快照不完整');
      _signal();
      return;
    }
    seq = f['seq'];
    check(
      stamp['networkEpoch'] == null ||
          stamp['networkEpoch'] == f['networkEpoch'],
      '网络代际',
    );
    stamp['networkEpoch'] = f['networkEpoch'];
    passed = f['passed'];
    unstable = f['unstable'];
    failed = f['failed'];
    final prior = phase;
    phase = ProbePhase.values.byName(f['state']);
    if (phase == ProbePhase.paused) {
      pausing = false;
      atomicJson(store.checkpoint, {
        ...stamp,
        'jobRef': id,
        'seq': seq,
        'pending': [
          for (final k in metadata.keys)
            if (!results.containsKey(k)) k,
        ],
        'rows': results.values.toList(),
      }, ReportStore.limit);
    }
    final label = switch (phase) {
      ProbePhase.scanning => '扫描',
      ProbePhase.verifying => '复核',
      ProbePhase.paused => '已暂停',
      ProbePhase.completed => '整理结果',
      _ => '准备',
    };
    _run.progress = (
      phase: label,
      completed: results.length,
      total: metadata.length,
    );
    if (phase == ProbePhase.completed ||
        phase == ProbePhase.failed ||
        phase == ProbePhase.paused && prior != ProbePhase.paused) {
      _signal();
      notify();
    } else {
      _throttle ??= Timer(const Duration(milliseconds: 120), () {
        _throttle = null;
        if (!closed) notify();
      });
    }
  }

  Future<Json> command(String op, [Json? args]) async {
    try {
      final f = await rpc({'op': op, 'jobRef': id, ...?args});
      if (op != 'cancel' &&
          (f['state'] == 'expired' ||
              f['state'] == 'failed' ||
              f['state'] == 'cancelled')) {
        _expire();
        throw StateError('任务已过期或失效，请重新探测');
      }
      return f;
    } on CoreMethodException catch (err) {
      if (err.code == 'job_expired' || err.message == 'job expired') {
        _expire();
        throw StateError('任务已过期，请重新探测');
      }
      rethrow;
    }
  }

  void _expire() {
    phase = ProbePhase.failed;
    candidate = null;
    _signal();
    store.clearPause();
  }

  Future<void> pause() async {
    if (!started || pausing || closed) return;
    pausing = true;
    notify();
    try {
      frame(await command('pause'), snapshot: true);
    } catch (_) {
      pausing = false;
      notify();
      rethrow;
    }
  }

  Future<void> resume() async {
    check(phase == ProbePhase.paused, '暂停状态');
    final disk = readJson(store.checkpoint, ReportStore.limit, {});
    for (final k in stamp.keys) {
      check(jsonEncode(stamp[k]) == jsonEncode(disk[k]), '检查点 $k 已变化');
    }
    check(disk['seq'] == seq && disk['jobRef'] == id, '断点不匹配');
    final current = await command('snapshot');
    check(
      current['state'] == 'paused' &&
          current['completed'] == results.length &&
          current['networkEpoch'] == stamp['networkEpoch'],
      '内核或网络已变更，不能续跑',
    );
    final f = await command('resume');
    check(f['networkEpoch'] == stamp['networkEpoch'], '网络已变化，请重新测量');
    frame(f, snapshot: true);
    store.clearPause();
    _signal();
  }

  Future<void> cancel() async {
    phase = ProbePhase.cancelling;
    candidate = null;
    _signal();
    try {
      await command('cancel');
    } catch (_) {}
    phase = ProbePhase.cancelled;
  }

  Future<void> verifyCompletion() async {
    final snapshot = await command('snapshot');
    check(
      snapshot['state'] == 'completed' &&
          snapshot['networkEpoch'] == stamp['networkEpoch'] &&
          snapshot['completed'] == metadata.length,
      '来源或网络变化，报告已失效',
    );
  }

  void close() {
    closed = true;
    _throttle?.cancel();
    if (started &&
        phase != ProbePhase.cancelled &&
        phase != ProbePhase.cancelling) {
      unawaited(command('cancel').catchError((_) => <String, dynamic>{}));
    }
    if (started || _run.cancelled) store.clearPause();
  }

  Future<void> execute(
    Json args,
    bool Function() valid, {
    bool restore = false,
  }) async {
    if (restore) {
      final disk = readJson(store.checkpoint, ReportStore.limit, {});
      final original = await command('snapshot');
      final completed = {
        for (final row in array(original['rows'], '扫描快照')) row['nodeRef'],
      };
      final pending = metadata.keys
          .where((ref) => !completed.contains(ref))
          .toList();
      check(
        jsonEncode(pending) == jsonEncode(disk['pending']) &&
            original['seq'] == disk['seq'],
        '断点序号或队列已变化',
      );
      check(
        original['state'] == 'paused' &&
            original['networkEpoch'] == stamp['networkEpoch'],
        '任务失效或网络已变更，不能续跑',
      );
    }
    final f = await command(
      restore ? 'resume' : 'start',
      restore ? null : args,
    );
    started = true;
    if (!valid()) {
      await cancel();
      return;
    }
    if (restore) {
      check(stamp['networkEpoch'] == f['networkEpoch'], '网络已变化');
      store.clearPause();
    }
    frame(f, snapshot: true);
    notify();
    while (valid() && phase != ProbePhase.completed) {
      check(phase != ProbePhase.failed, '来源或网络已变更、任务超时或超额，请复测');
      await _wake.future.timeout(const Duration(seconds: 2), onTimeout: () {});
      _wake = Completer();
      if (!valid() || phase == ProbePhase.completed) return;
      if (phase == ProbePhase.failed) throw StateError('任务已失效，请重新探测');
      frame(await command('snapshot', {'since': seq}), snapshot: true);
    }
  }
}

extension BatchActions on ExtensionRuntime {
  ReportStore reports(String id) => ReportStore(registry.root, id);
  ProbeJob? job(String id) => _jobs[id];
  void acceptFrame(Json frame) {
    for (final j in _jobs.values.toList()) {
      try {
        j.frame(frame);
      } catch (_) {
        if (j.phase == ProbePhase.paused) {
          j.phase = ProbePhase.failed;
        }
        j._signal();
      }
    }
  }

  bool isStale(String id, Json report) {
    final s = _applied?.scopes[id];
    return s == null || _stale.contains(id) || !_current(report, s);
  }

  ExtensionActionDef? resumableAction(ExtensionManifest manifest) {
    final file = reports(manifest.id).checkpoint;
    if (!file.existsSync()) return null;
    try {
      final saved = readJson(file, ReportStore.limit, {});
      if (saved['package'] != registry.find(manifest.id)?.packageSha256) {
        return null;
      }
      final action = saved['actionId'];
      return manifest.actions.where((a) => a.id == action).firstOrNull;
    } catch (_) {
      return null;
    }
  }

  Future<void> resumeJob(String id) async {
    final job = _jobs[id]!;
    final snapshot = _applied;
    final e = registry.activeExtensions
        .where((e) => e.manifest.id == id)
        .firstOrNull;
    if (e == null ||
        snapshot == null ||
        e.packageSha256 != job.stamp['package'] ||
        resumableAction(e.manifest)?.id != job._run.action ||
        snapshot.digest != job.stamp['configuration'] ||
        jsonEncode(e.grantedPermissions.map((p) => p.value).toList()..sort()) !=
            jsonEncode(job.stamp['grantedPermissions'])) {
      throw StateError('扩展或授权已变更，不能续跑');
    }
    final s = await _scope(
      e,
      snapshot.profileId,
      snapshot.definitions,
      inlineDigest: snapshot.inlineDigest,
    );
    check(
      s != null && _current(job.stamp, s) && !_stale.contains(id),
      '来源已更新，请复测',
    );
    try {
      await job.resume();
    } catch (_) {
      if (job.phase == ProbePhase.failed) await job._run.released.future;
      rethrow;
    }
  }

  Future<Json> _probeBatch(
    InstalledExtension e,
    ProviderScope scope,
    ExtensionBuildSnapshot snapshot,
    Json args,
    _ActionRun run,
    bool Function() valid,
  ) async {
    only(args, 'external rounds quality services concurrency');
    final id = e.manifest.id;
    final external = typed<bool>(args['external'], 'external');
    final quality = typed<bool>(args['quality'], 'quality');
    final requested = array(args['services'], 'services').cast<String>();
    final services = requested.toSet();
    check(requested.length == services.length, '重复服务');
    args['concurrency'] = typed<int>(
      args['concurrency'] ?? 2,
      'concurrency',
    ).clamp(1, 4);
    final rounds = typed<int>(args['rounds'], 'rounds');
    check(
      rounds >= 1 && rounds <= 3 && services.every(serviceIds.contains),
      '探测模板',
    );
    check(
      e.grantedPermissions.toSet().containsAll({
        ExtensionPermission.coreProbeEgress,
        ExtensionPermission.storageKv,
        ExtensionPermission.providersReadMeta,
        if (!external) ExtensionPermission.profileReadMeta,
        if (quality) ExtensionPermission.coreProbeIpQuality,
        if (services.isNotEmpty) ExtensionPermission.coreProbeServices,
      }),
      '探测权限',
    );
    final meta = <String, Json>{};
    final targets = <Json>[];
    void add(Json target, String source, String type, int? index) {
      final String ref = target['nodeRef'];
      targets.add(target);
      meta[ref] = {
        'sourceRef': source,
        'nodeRef': ref,
        'protocol': type,
        'label': '节点 ${targets.length}',
        'inlineIndex': ?index,
      };
    }

    if (external) {
      check(scope.sources.length <= 16, '超过 16 个来源');
      for (final src in scope.sources.values.where((s) => s.ready)) {
        for (final t in scope.resolve(src.ref, src.nodes.keys)) {
          add(t, src.ref, src.nodes[t['nodeRef']]!['type'], null);
        }
      }
    } else {
      final words = e.settings['excludeKeywords'];
      final excluded =
          (words is List ? words.whereType<String>() : const <String>[])
              .map((k) => k.trim().toLowerCase())
              .where((k) => k.isNotEmpty);
      for (final (i, p)
          in (snapshot.meta.toJson()['proxies'] as List).indexed) {
        final String name = p['name'];
        if (name.isEmpty || excluded.any(name.toLowerCase().contains)) continue;
        add(
          {'nodeRef': scope.inlineRef(name), 'proxyName': name},
          'inline',
          p['type'],
          i,
        );
      }
    }
    check(
      meta.isNotEmpty && targets.length == meta.length && meta.length <= 4096,
      '可测节点数量或重名',
    );
    final store = reports(id);
    final stamp = {
      ..._stamp(scope, external),
      'package': e.packageSha256,
      'grantedPermissions': [for (final p in e.grantedPermissions) p.value]
        ..sort(),
      'actionId': run.action,
      'configuration': snapshot.digest,
      'planDigest': sha256
          .convert(
            utf8.encode(jsonEncode([run.action, args, meta.keys.toList()])),
          )
          .toString(),
      'plan': args,
    };
    final disk = run.restore
        ? readJson(store.checkpoint, ReportStore.limit, {})
        : <String, dynamic>{};
    if (run.restore) {
      for (final k in stamp.keys) {
        check(jsonEncode(disk[k]) == jsonEncode(stamp[k]), '断点 $k 失配，拒绝续跑');
      }
      stamp['networkEpoch'] = disk['networkEpoch'];
    }
    final ref = run.restore
        ? text(disk['jobRef'], 'jobRef')
        : 'r${DateTime.now().microsecondsSinceEpoch}';
    final job = _jobs[id] = ProbeJob._(
      ref,
      batch!,
      store,
      meta,
      stamp,
      () => onReport?.call(),
      run,
    );
    await job.execute(
      {...args, 'targets': targets},
      valid,
      restore: run.restore,
    );
    if (!valid()) return {'total': 0};
    check(job.results.length == meta.length, '批次不完整');
    final fresh = await _scope(
      e,
      snapshot.profileId,
      snapshot.definitions,
      inlineDigest: snapshot.inlineDigest,
    );
    check(fresh != null && _current(stamp, fresh), '来源已更新，请复测');
    final rows = [for (final k in meta.keys) job.results[k]!];
    job.candidate = {
      ...stamp,
      'reportRef': ref,
      'created': DateTime.now().toUtc().toIso8601String(),
      'rows': rows,
    };
    return {
      'reportRef': ref,
      'total': rows.length,
      'passed': job.passed,
      'unstable': job.unstable,
      'failed': job.failed,
    };
  }

  bool canRollback(Json receipt) {
    final prior = receipt['previous'];
    return prior is Json &&
        prior['reportRef'] is String &&
        prior['groups'] is Map &&
        (prior['groups'] as Map).isNotEmpty;
  }

  bool groupConflict(InstalledExtension e, Json report) {
    final name = groupSettings(e)['groupName'];
    final snapshot = _applied;
    if (snapshot == null ||
        name == null ||
        report['plan']?['external'] != false) {
      return false;
    }
    if (snapshot.managed[e.manifest.id]?.containsKey(name) == true) {
      return false;
    }
    return (snapshot.meta.toJson()['proxyGroups'] as List).any(
      (g) => g['name'] == name,
    );
  }

  bool get applying => _staged.isNotEmpty;
  Map<String, List<String>> managedMembers(ExtensionBuildSnapshot? snapshot) =>
      {
        if (snapshot != null)
          for (final groups in snapshot.managed.values) ...groups,
      };

  void verifyStaged(ExtensionBuildSnapshot? snapshot) {
    for (final entry in _staged.entries) {
      final id = entry.key, selection = entry.value;
      final receipt = snapshot?.summaries[id];
      final scope = snapshot?.scopes[id];
      check(
        snapshot != null &&
            scope != null &&
            _current(selection, scope) &&
            receipt?['applied'] == true &&
            receipt?['patchApplied'] == true,
        '候选未通过验证，保留原配置',
      );
      final groups = snapshot!.managed[id]!;
      final expected = <String, List<String>>{};
      final String base = selection['groupName'];
      final proxies = snapshot.meta.toJson()['proxies'] as List;
      for (final group in object(selection['groups']).entries) {
        final refs = List<String>.from(group.value);
        if (group.key == 'inline') {
          final names = {
            for (final p in proxies)
              scope!.inlineRef(p['name']): p['name'] as String,
          };
          expected[base] = [for (final ref in refs) text(names[ref], '内联成员')];
        } else {
          final name = scope!.sources.length == 1
              ? base
              : '$base · ${group.key.substring(4, 16)}';
          expected[name] = [
            for (final t in scope.resolve(group.key, refs))
              t['proxyName'] as String,
          ];
        }
      }
      check(
        expected.isNotEmpty &&
            expected.length == groups.length &&
            expected.entries.every(
              (g) => jsonEncode(groups[g.key]) == jsonEncode(g.value),
            ),
        '策略组或成员未按选集生效',
      );
    }
  }

  Json? latest(String id) {
    final ref = ExtensionKvStore(registry.root, id).get('reportRef');
    if (ref is! String) return null;
    final report = reports(id).read(ref);
    return report.isEmpty ? null : report;
  }

  Json _selection(Json report, ReportFilter filter, Json settings) => {
    for (final k in [
      'profileRef',
      'generations',
      'templateVersion',
      'reportRef',
      'plan',
    ])
      k: report[k],
    'intent': filter.intent,
    'groups': filter.groups,
    'inline': [
      for (final r in filter.selected)
        if (r['inlineIndex'] != null) r['inlineIndex'],
    ],
    ...settings,
  };
  Json _reportContext(InstalledExtension e, ProviderScope scope, String hook) {
    final id = e.manifest.id;
    final store = reports(id);
    final build = hook == 'onProfileBuild';
    if (hook == 'onAction') return {};
    Json? selection;
    final extra = <String, dynamic>{};
    if (build) {
      selection = _staged[id] ?? store.applied['current'];
    } else {
      final report = latest(id);
      if (report != null) {
        final active = store.applied['current'];
        final intent = active?['reportRef'] == report['reportRef']
            ? filterIntent(active['intent'], extension: e)
            : filterIntent(e.settings, extension: e);
        final filter = ReportFilter(
          (report['rows'] as List).cast<Json>(),
          intent,
        );
        selection = _selection(report, filter, groupSettings(e));
        extra['preview'] = [
          for (final r in filter.rows.take(100))
            [
              r['label'],
              r['countryCode'],
              r['connect204Ms'],
              filter.reasons[r['nodeRef']],
            ],
        ];
        extra['known'] = filter.selected
            .where((r) => r['quality']['type'] != 'unknown')
            .length;
        extra['unlocked'] = filter.selected
            .where(
              (r) =>
                  (r['services'] as List).isNotEmpty &&
                  (r['services'] as List).every((s) => s['status'] == 'ok'),
            )
            .length;
        extra['areas'] = filter.selected
            .map((r) => r['countryCode'])
            .toSet()
            .join(' / ');
      }
    }
    if (selection == null || selection.isEmpty) return {};
    if (!_current(selection, scope) || !build && _stale.contains(id)) {
      return {
        'report': {'stale': true},
      };
    }
    final grants = e.grantedPermissions;
    final plan = selection['plan'];
    if (plan['quality'] == true &&
            !grants.contains(ExtensionPermission.coreProbeIpQuality) ||
        (plan['services'] as List).isNotEmpty &&
            !grants.contains(ExtensionPermission.coreProbeServices) ||
        plan['external'] == false &&
            !grants.contains(ExtensionPermission.profileReadMeta)) {
      return {};
    }
    return {
      'report': {
        ...extra,
        for (final k in [
          'reportRef',
          'groups',
          'inline',
          'groupName',
          'groupType',
        ])
          k: selection[k],
      },
    };
  }

  Future<void> applyReport(
    String id,
    Future<bool> Function() apply, {
    Json? report,
    Json? intent,
    bool rollback = false,
  }) async {
    check(!applying && !_running.containsKey(id), '有任务正在运行');
    final e = registry.activeExtensions.firstWhere((e) => e.manifest.id == id);
    final store = reports(id);
    final receipt = store.applied;
    final previous = receipt['current'] is Json
        ? object(receipt['current'])
        : null;
    final Json next;
    if (rollback) {
      check(previous != null && canRollback(receipt), '没有上一份已应用筛选');
      next = object(receipt['previous']);
    } else {
      final saved = store.read(report!['reportRef']);
      check(saved.isNotEmpty, '报告已超出保留期限');
      final filter = ReportFilter(
        (saved['rows'] as List).cast<Json>(),
        filterIntent(intent, extension: e),
      );
      check(filter.selected.isNotEmpty, '选集为空');
      check(!groupConflict(e, saved), '同名策略组冲突，拒绝覆盖现有策略组');
      final settings = groupSettings(e);
      check(settings.length == 2, '缺少非保密策略组设置');
      next = _selection(saved, filter, settings);
    }
    check(next.isEmpty || !isStale(id, next), '来源已更新，建议复测');
    check(_applied != null, '尚未加载配置');
    final before = _applied!;
    final serial = _publication;
    final revision = registry.revision;
    _staged[id] = next;
    try {
      check(
        await apply() && revision == registry.revision && _publication > serial,
        '配置应用失败',
      );
      verifyStaged(_applied);
      store.record(next, previous, extension: e);
    } catch (_) {
      _staged.remove(id);
      if (revision == registry.revision &&
          (_publication != serial || restoreVerified != null)) {
        final recover = restoreVerified ?? apply;
        final last = _publication;
        final recovered = await recover();
        final restored = _applied;
        final ok =
            recovered &&
            _publication > last &&
            restored != null &&
            restored.profileId == before.profileId &&
            restored.digest == before.digest &&
            jsonEncode(restored.managed) == jsonEncode(before.managed) &&
            (before.summaries[id]?['patchApplied'] != true ||
                restored.summaries[id]?['applied'] == true &&
                    restored.summaries[id]?['patchApplied'] == true);
        if (!ok) {
          rejectBuild(before);
          throw StateError('自动还原未通过核验，请重新应用原配置');
        }
      }
      rethrow;
    } finally {
      restoreVerified = null;
      _staged.remove(id);
      onReport?.call();
    }
  }
}
