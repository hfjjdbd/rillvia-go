part of 'runtime.dart';

typedef LedgerRpc = Future<Json> Function(CoreMethod method, Json args);
typedef SelectionApplied =
    void Function(int profile, String group, String member);

bool _ordinary(String name) => !const {
  '',
  'GLOBAL',
  'DIRECT',
  'REJECT',
  'REJECT-DROP',
  'PASS',
  'PASS-RULE',
  'COMPATIBLE',
  'DNS',
  'REMATCH',
}.contains(name.trim().toUpperCase());

Json publicLedger(Json raw, String ref) {
  final remote = raw['remote'];
  return {
    'sourceRef': ref,
    for (final k in [
      'upload',
      'download',
      'periodStart',
      'periodEnd',
      'resetDay',
    ])
      k: typed<int>(raw[k], k),
    'complete': raw['complete'] == true,
    if (raw['complete'] != true)
      'gapReason':
          const {
            'storage_error',
            'unclean_shutdown',
            'write_uncertain',
          }.contains(raw['gapReason'])
          ? raw['gapReason']
          : 'unavailable',
    if (remote is Json)
      'remote': {
        for (final k in ['upload', 'download', 'total', 'expire'])
          k: typed<int>(remote[k], k),
      },
  };
}

// 与主策略目录独立的宿主偏好记录。同步原子写保证手选返回时已持久化。
abstract interface class PolicyEpochStore {
  Json read();
  void write(Json checkpoint);
}

class HostPolicyPreferences implements PolicyEpochStore {
  final File file;
  HostPolicyPreferences(Directory root)
    : file = File(
        p.join(
          root.parent.path,
          'preferences',
          'quota-${sha256.convert(utf8.encode(p.basename(root.path)))}.json',
        ),
      );
  @override
  Json read() => readJson(file, 1024 * 1024, {});
  @override
  void write(Json checkpoint) => atomicJson(file, checkpoint, 1024 * 1024);
}

int effectiveResetDay({
  required int? overrideDay,
  required Iterable<int> defaults,
}) => overrideDay ?? defaults.firstOrNull ?? 1;

class LedgerGuard {
  final ExtensionRuntime host;
  LedgerGuard(this.host);
  final _busy = <String>{};
  final _actualDays = <String, int>{};
  final _volatileLocks = <String>{};
  bool _checking = false;
  DateTime Function() clock = DateTime.now;
  File get _file => File(p.join(host.registry.root.path, 'quota-policy.json'));
  File get _faultFile => File('${_file.path}.fault');
  static const faultMessage = '配额策略保存失败，已禁用全部自动切线。请在权限与安全中重试保存并重新授权。';
  bool _fault = false;
  bool get persistenceFault {
    _state;
    return _fault;
  }

  void Function(File, Json, int) writePolicy = atomicJson,
      writeMarker = atomicJson;
  void Function(File) deletePolicy = (f) => f.deleteSync();
  late final PolicyEpochStore _secondary =
      host.policyEpochStore ?? HostPolicyPreferences(host.registry.root);
  late final Json _state = _load();
  int _epoch = 0;
  static const _limit = 1024 * 1024;
  static final _lockName = RegExp(r'^lock-[0-9a-f]{64}$');
  Json _checkpoint(Json data, bool faulted) => {
    'minValidEpoch': _epoch,
    'faulted': faulted,
    'manualLocks': [
      for (final k in data.keys)
        if (_lockName.hasMatch(k) && data[k] == true) k,
    ],
  };
  void _merge(Json data, Json checkPoint) {
    final minimum = typed<int>(checkPoint['minValidEpoch'] ?? 0, 'epoch');
    if (minimum > _epoch) _epoch = minimum;
    for (final key in array(checkPoint['manualLocks'] ?? [], 'manualLocks')) {
      check(key is String && _lockName.hasMatch(key), 'manualLocks');
      data[key] = true;
    }
    if (checkPoint['faulted'] != false) _fault = true;
  }

  Json _load() {
    Json data = {};
    try {
      data = readJson(_file, _limit, {});
    } catch (_) {
      _fault = true;
    }
    try {
      final epoch = typed<int>(data['policyEpoch'] ?? 0, 'epoch');
      _epoch = epoch;
      final checkpoint = _secondary.read();
      if (checkpoint.isNotEmpty) _merge(data, checkpoint);
      if (epoch != (checkpoint['minValidEpoch'] ?? 0) ||
          epoch < 0 ||
          (epoch == 0 && data.keys.any((k) => k.startsWith('grant-')))) {
        _fault = true;
      }
    } catch (_) {
      _fault = true;
    }
    try {
      if (plain(_faultFile.path) != FileSystemEntityType.notFound) {
        _fault = true;
        final marker = readJson(_faultFile, _limit, {});
        _merge(data, marker);
        for (final k in marker.keys) {
          if (_lockName.hasMatch(k) && marker[k] == true) data[k] = true;
        }
      }
    } catch (_) {
      _fault = true;
    }
    if (_fault) {
      data.removeWhere((k, _) => k.startsWith('grant-'));
      scheduleMicrotask(() {
        if (!host._disposed) host.policyWarning?.call(faultMessage);
      });
    }
    return data;
  }

  void retryPersistence() {
    _save(recover: true);
    host.onPolicyAlarm?.call({});
  }

  void _save({bool recover = false}) {
    final data = _state;
    try {
      if (_fault && !recover) throw StateError(faultMessage);
      final previous = _secondary.read();
      if ((previous['minValidEpoch'] ?? 0) != _epoch && !recover) {
        _merge(data, previous);
        throw StateError(faultMessage);
      }
      _epoch++;
      data['policyEpoch'] = _epoch;
      // 先令旧授权失效。任一步中断都必须在下一次启动时显式恢复。
      _secondary.write(_checkpoint(data, true));
      writePolicy(_file, data, _limit);
      if (recover) {
        check(
          jsonEncode(readJson(_file, _limit, {})) == jsonEncode(data),
          '策略回读',
        );
        if (_faultFile.existsSync()) _faultFile.deleteSync();
      }
      final confirmed = _checkpoint(data, false);
      _secondary.write(confirmed);
      check(jsonEncode(_secondary.read()) == jsonEncode(confirmed), '宿主策略回读');
      _fault = false;
    } catch (_) {
      _fault = true;
      data.removeWhere((k, _) => k.startsWith('grant-'));
      final marker = _checkpoint(data, true);
      try {
        _secondary.write(marker);
      } catch (_) {
        host.onPolicyAlarm?.call(marker);
      }
      try {
        writeMarker(_faultFile, marker, _limit);
      } catch (_) {
        try {
          deletePolicy(_file);
        } catch (_) {
          /* 独立通道与本会话故障状态继续生效。 */
        }
      }
      host.network.invalidate();
      host.directFallback.invalidate();
      host.onReport?.call();
      host.policyWarning?.call(faultMessage);
      throw StateError(faultMessage);
    }
    host.onReport?.call();
  }

  void restoreAlarm(Json alarm) {
    final data = _state;
    if (alarm.isEmpty) return;
    host.network.invalidate();
    host.directFallback.invalidate();
    _merge(data, alarm);
    _fault = true;
    data.removeWhere((k, _) => k.startsWith('grant-'));
    host.policyWarning?.call(faultMessage);
  }

  String _key(List<Object> fields) =>
      sha256.convert(utf8.encode(jsonEncode(fields))).toString();
  String _group(int profile, String group) => _key([profile, group]);
  String _package(InstalledExtension e) => _key([
    e.manifest.id,
    e.originKey,
    e.packageSha256,
    e.installedAt.toUtc().toIso8601String(),
  ]);
  int? get profile => host._applied?.profileId;
  String _grant(InstalledExtension e, String group) =>
      'grant-${_package(e)}-${_group(profile!, group)}';
  List<String> get groups => [
    for (final g in host._applied?.meta.toJson()['proxyGroups'] ?? const [])
      if (g['type'] == 'select' && g['hidden'] != true && _ordinary(g['name']))
        g['name'] as String,
  ];
  bool granted(InstalledExtension e, String group) =>
      profile != null &&
      !persistenceFault &&
      _state[_grant(e, group)] == _key([e.settings['backupMember'] ?? '']) &&
      _state[_grant(e, group)] != null;
  void authorize(InstalledExtension e, String group, bool enabled) {
    check(
      groups.contains(group) &&
          e.grantedPermissions.contains(ExtensionPermission.proxySelectGroup),
      'group',
    );
    if (enabled) {
      final member = text(e.settings['backupMember'], 'backupMember');
      check(_ordinary(member), 'backupMember');
      _state[_grant(e, group)] = _key([member]);
    } else {
      _state.remove(_grant(e, group));
    }
    try {
      _save();
    } catch (_) {
      _state.remove(_grant(e, group));
      rethrow;
    }
  }

  bool locked(int profile, String group) {
    final key = _group(profile, group);
    return _volatileLocks.contains(key) || _state['lock-$key'] == true;
  }

  void manual(int profile, String group, {bool locked = true}) {
    final key = _group(profile, group);
    if (locked) {
      _volatileLocks.add(key);
      _state['lock-$key'] = true;
    } else {
      _state.remove('lock-$key');
    }
    try {
      _save();
    } catch (_) {
      _volatileLocks.add(key);
      _state['lock-$key'] = true;
      rethrow;
    }
    _volatileLocks.remove(key);
  }

  Iterable<ProviderSource> sources(InstalledExtension e) =>
      host._applied?.scopes[e.manifest.id]?.sources.values ?? const [];
  String _dayKey(ProviderSource s) => 'day-${_key([profile!, s.name])}';
  bool overridden(ProviderSource s) => _state.containsKey(_dayKey(s));
  int defaultDay(ProviderSource source) => effectiveResetDay(
    overrideDay: null,
    defaults: [
      for (final e in host._active(ExtensionPermission.trafficReadLedger))
        if (e.settings['resetDay'] is num &&
            sources(e).any((s) => s.name == source.name))
          (e.settings['resetDay'] as num).toInt(),
    ],
  );
  int resetDay(InstalledExtension e, ProviderSource s) => effectiveResetDay(
    overrideDay: _state[_dayKey(s)] as int?,
    defaults: [defaultDay(s)],
  );
  bool pending(InstalledExtension e, ProviderSource s) =>
      _actualDays[_dayKey(s)] != resetDay(e, s);
  Future<void> setDay(ProviderSource s, int? day) async {
    check(day == null || day >= 1 && day <= 28, 'resetDay');
    check(
      host._applied?.scopes.values.any(
            (scope) => identical(scope.sources[s.ref], s),
          ) ==
          true,
      '来源已变化',
    );
    final key = _dayKey(s);
    if (day == null) {
      _state.remove(key);
    } else {
      _state[key] = day;
    }
    _save();
    await syncDays();
  }

  Future<void> _syncTail = Future.value();
  Future<void> syncDays({bool recheck = false}) {
    final snapshot = host._applied;
    final publication = host._publication;
    return _syncTail = _syncTail
        .then((_) async {
          if (snapshot == null ||
              host.ledgerRpc == null ||
              host._disposed ||
              publication != host._publication) {
            return;
          }
          if (recheck) _actualDays.clear();
          final seen = <String>{};
          for (final e in host._active(ExtensionPermission.trafficReadLedger)) {
            for (final s in sources(e)) {
              if (!host._canExecute(e, snapshot.revision, publication)) return;
              final key = _dayKey(s);
              if (!seen.add(key) || !pending(e, s)) continue;
              final day = resetDay(e, s);
              try {
                if (day == 1 &&
                    !_actualDays.containsKey(key) &&
                    !overridden(s)) {
                  final actual = await host.ledgerRpc!(CoreMethod.ledgerStats, {
                    'providerName': s.name,
                    'profileId': snapshot.profileId,
                  });
                  if (!host._canExecute(e, snapshot.revision, publication)) {
                    return;
                  }
                  if (actual['resetDay'] == day &&
                      actual['gapReason'] != 'storage_error') {
                    _actualDays[key] = day;
                    continue;
                  }
                }
                final result = await host.ledgerRpc!(CoreMethod.ledgerDay, {
                  'providerName': s.name,
                  'profileId': snapshot.profileId,
                  'resetDay': day,
                });
                if (!host._canExecute(e, snapshot.revision, publication)) {
                  return;
                }
                check(
                  result['resetDay'] == day &&
                      result['gapReason'] != 'storage_error',
                  '重置日',
                );
                _actualDays[key] = day;
              } catch (_) {
                _actualDays.remove(key);
              }
            }
          }
          host.onReport?.call();
        })
        .catchError((Object _) {
          host.policyWarning?.call('账期同步未完成，请重试');
        });
  }

  String _stableSource(ProviderSource s) =>
      sha256.convert(utf8.encode('$profile:${s.name}')).toString();

  Future<List<Json>> stats(InstalledExtension e, ProviderScope scope) async {
    check(
      e.grantedPermissions.contains(ExtensionPermission.trafficReadLedger),
      'traffic:read_ledger',
    );
    final build = host._applied;
    if (build == null ||
        build.scopes[e.manifest.id]?.profileRef != scope.profileRef ||
        host.ledgerRpc == null) {
      return [];
    }
    final rows = <Json>[];
    for (final s in scope.sources.values) {
      final raw = await host.ledgerRpc!(CoreMethod.ledgerStats, {
        'providerName': s.name,
        'profileId': build.profileId,
      });
      if (!identical(build, host._applied) ||
          !host._canExecute(e, build.revision, host._publication)) {
        return [];
      }
      if (raw['gapReason'] != 'storage_error' &&
          raw['resetDay'] is int &&
          raw['resetDay'] > 0) {
        _actualDays[_dayKey(s)] = raw['resetDay'];
      }
      final row = publicLedger(raw, s.ref);
      if (row['resetDay'] != resetDay(e, s)) {
        row['complete'] = false;
        row['gapReason'] = 'reset_pending';
      }
      rows.add(row);
    }
    return rows;
  }

  Future<String> select(
    InstalledExtension e,
    ProviderScope scope,
    Json args,
    bool Function() valid,
  ) async {
    only(args, 'sourceRef groupName memberName');
    final s = scope.source(text(args['sourceRef'], 'sourceRef'));
    final group = text(args['groupName'], 'groupName'),
        member = text(args['memberName'], 'memberName');
    final build = host._applied!;
    final id = build.profileId;
    final key = _group(id, group);
    final cfg = e.settings;
    try {
      validateQuotaValues(cfg);
    } on FormatException {
      return 'not_authorized';
    }
    final minutes = ((cfg['cooldownMinutes'] as num?)?.toInt() ?? 15).clamp(
      5,
      1440,
    );
    String? denied() {
      if (persistenceFault) return 'persistence_fault';
      if (!valid() ||
          !host._canExecute(e, build.revision, host._publication) ||
          !identical(host._applied, build) ||
          build.revision != host.registry.revision ||
          !e.grantedPermissions.contains(
            ExtensionPermission.proxySelectGroup,
          ) ||
          !groups.contains(group) ||
          !granted(e, group) ||
          cfg['enableAutoSwitch'] != true ||
          cfg['targetGroup'] != group ||
          cfg['backupMember'] != member ||
          !_ordinary(member)) {
        return 'not_authorized';
      }
      if (locked(id, group)) return 'manual_locked';
      return null;
    }

    final reason = denied();
    if (reason != null) return reason;
    if (!_busy.add(key)) return 'cooldown';
    try {
      final raw = await host.ledgerRpc!(CoreMethod.ledgerStats, {
        'profileId': id,
        'providerName': s.name,
        'groupName': group,
        'memberName': member,
      });
      if (denied() case final String reason) return reason;
      if (raw['complete'] != true || raw['resetDay'] != resetDay(e, s)) {
        return 'ledger_incomplete';
      }
      final quota = cfg['monthlyQuotaGiB'] as num? ?? 0;
      final critical =
          (cfg['criticalPercent'] ?? cfg['switchPercent'] ?? 100) as num;
      if (quota <= 0 ||
          critical < 1 ||
          critical > 100 ||
          (raw['upload'] + raw['download']) * 100 <
              quota * 1073741824 * critical) {
        return 'below_threshold';
      }
      final now = clock().millisecondsSinceEpoch;
      if (now < (_state['until-$key'] as int? ?? 0)) return 'cooldown';
      if (raw['ticket'] == null) return 'denied';
      final untilKey = 'until-$key';
      // 先持久化，再发送。没有确切拒绝回执时保留冷却。
      _state[untilKey] = now + Duration(minutes: minutes).inMilliseconds;
      _save();
      final rejection = denied();
      if (rejection != null) {
        _state.remove(untilKey);
        _save();
        return rejection;
      }
      final reply = await host.ledgerRpc!(CoreMethod.extensionSelect, {
        'groupName': group,
        'memberName': member,
        'ticket': raw['ticket'],
        'expectedRouteVersion': raw['routeVersion'],
        'expectedSelected': raw['selected'],
      });
      final status = reply['status'];
      if (status == 'switched') {
        if (!locked(id, group)) host.selectionApplied?.call(id, group, member);
        return 'switched';
      }
      if (const {
        'unchanged',
        'manual_locked',
        'ledger_incomplete',
        'forbidden',
        'denied',
        'stale_route',
        'not_authorized',
        'below_threshold',
      }.contains(status)) {
        _state.remove(untilKey);
        _save();
        return status as String;
      }
      return 'failed';
    } catch (_) {
      return 'failed';
    } finally {
      _busy.remove(key);
    }
  }

  String _prefix(InstalledExtension e) =>
      'quota-${_key([e.originKey, e.manifest.id, profile!])}-';
  void resetAlerts(InstalledExtension e) {
    final prefix = _prefix(e);
    _state.removeWhere((k, v) => k.startsWith(prefix));
    _save();
  }

  Future<void> checkTriggers({void Function(String)? remind}) async {
    final snapshot = host._applied;
    if (_checking ||
        snapshot == null ||
        host.registry.safeMode ||
        snapshot.revision != host.registry.revision) {
      return;
    }
    _checking = true;
    try {
      final publication = host._publication;
      for (final e in host.registry.activeExtensions) {
        try {
          if (!host._canExecute(e, snapshot.revision, publication)) continue;
          final id = e.manifest.id;
          final scope = snapshot.scopes[id];
          if (e.manifest.triggers.isEmpty || host.runningAction(id) != null) {
            continue;
          }
          final due = <String, Json>{};
          final thresholds = <String, Set<String>>{};
          for (final trigger in e.manifest.triggers) {
            final action = trigger['actionId'] as String;
            final marks = due.putIfAbsent(action, () => {});
            switch (trigger['type']) {
              case 'quota_threshold':
                if (scope == null) continue;
                final cfg = e.settings;
                validateQuotaValues(cfg);
                final quota = cfg['monthlyQuotaGiB'] as num? ?? 0;
                if (quota <= 0) continue;
                for (final row in await stats(e, scope)) {
                  if (row['gapReason'] == 'reset_pending') continue;
                  final percent =
                      (row['upload'] + row['download']) *
                      100 /
                      (quota * 1073741824);
                  for (final level in ['warnPercent', 'criticalPercent']) {
                    final key =
                        '${_prefix(e)}${_stableSource(scope.source(row['sourceRef']))}-$level';
                    if (percent >=
                            (cfg[level] ??
                                (level == 'warnPercent'
                                    ? 80
                                    : cfg['switchPercent'] ?? 95)) &&
                        row['periodStart'] > (_state[key] ?? -1)) {
                      thresholds
                          .putIfAbsent(action, () => {})
                          .add(row['sourceRef']);
                      marks[key] = row['periodStart'];
                    }
                  }
                }
              case 'schedule_due':
                final now = clock().toLocal();
                final date = now.year * 10000 + now.month * 100 + now.day;
                final key = 'date-${_package(e)}-${snapshot.profileId}';
                if (date > (_state[key] ?? 0)) marks[key] = date;
              case 'provider_changed':
                if (scope == null) continue;
                final generation = _key([
                  for (final s in scope.sources.values) s.generation,
                ]);
                final key = 'generation-${_package(e)}-${snapshot.profileId}';
                if (!_state.containsKey(key)) {
                  _state[key] = generation;
                  _save();
                } else if (generation != _state[key]) {
                  marks[key] = generation;
                }
            }
          }
          for (final entry in due.entries) {
            if (entry.value.isEmpty || host.runningAction(id) != null) continue;
            if (!host._canExecute(e, snapshot.revision, publication) ||
                !identical(snapshot, host._applied) ||
                snapshot.revision != host.registry.revision) {
              return;
            }
            // 先记录越界，避免动作已切线但返回前重启导致重复执行。
            _state.addAll(entry.value);
            _save();
            try {
              final result = await host.runAction(
                id,
                entry.key,
                triggered: true,
                thresholdSources: thresholds[entry.key],
              );
              if (!result.cancelled && result.message.isNotEmpty) {
                remind?.call(result.message);
              }
            } catch (_) {
              // onAction 已记录错误，不让一个包阻塞其余扩展。
            }
          }
        } catch (_) {
          // 单个扩展的读表、阈值或持久化错误不能阻断本轮其余扩展。
          continue;
        }
      }
    } finally {
      _checking = false;
    }
  }
}
