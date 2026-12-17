part of 'runtime.dart';

const _directReservedGroups = {
  'DIRECT',
  'REJECT',
  'REJECT-DROP',
  'GLOBAL',
  'COMPATIBLE',
  'PASS',
  'PASS-RULE',
  'DNS',
  'REMATCH',
};

bool _directOrdinaryGroup(String name) =>
    name.trim().isNotEmpty &&
    !_directReservedGroups.contains(name.trim().toUpperCase());

class DirectFallbackGuard {
  final ExtensionRuntime host;
  DirectFallbackGuard(this.host);
  LedgerGuard get _store => host.ledger;
  int revision = 0;
  bool _armed = false;
  String? _ownerId;
  int _serial = 0;
  Future<void> settled = Future.value();

  String _key(InstalledExtension e, String control) =>
      'grant-df-${_store._key([_store._package(e), _store.profile ?? 0, control])}';

  bool _current(InstalledExtension e) {
    final snapshot = host._applied;
    return snapshot != null &&
        snapshot.profileId != 0 &&
        e.grantedPermissions.contains(ExtensionPermission.directFallback) &&
        host._canExecute(e, snapshot.revision, host._publication);
  }

  bool available(InstalledExtension e) =>
      _current(e) && !_store.persistenceFault;

  bool granted(InstalledExtension e, [String control = 'master']) =>
      available(e) && _store._state[_key(e, control)] == true;

  String? targetGroup(InstalledExtension e) {
    if (!available(e)) return null;
    final v = _store._state[_key(e, 'target')];
    return v is String && targetGroupCandidates.contains(v) ? v : null;
  }

  String? fallbackGroup(InstalledExtension e) {
    if (!available(e)) return null;
    final target = targetGroup(e);
    final v = _store._state[_key(e, 'fallback')];
    return v is String && fallbackGroupCandidates(target).contains(v)
        ? v
        : null;
  }

  String? overrideMode(InstalledExtension e) {
    if (!available(e)) return null;
    final v = _store._state[_key(e, 'override')];
    return v is String && const {'auto', 'day', 'night'}.contains(v) ? v : null;
  }

  List<Map<String, dynamic>> get _groups {
    final raw = host._applied?.meta.toJson()['proxyGroups'];
    if (raw is! List) return const [];
    return [
      for (final item in raw)
        if (item is Map<String, dynamic>) item,
    ];
  }

  /// 仅开放可见的普通选择组作为物理直连回退目标，绝不接管 DIRECT / GLOBAL / REJECT。
  List<String> get targetGroupCandidates => [
    for (final g in _groups)
      if (g['hidden'] != true &&
          g['type'] == 'select' &&
          g['name'] is String &&
          _directOrdinaryGroup(g['name'] as String))
        g['name'] as String,
  ];

  /// 备用组允许普通可见或隐藏策略组（如故障转移组），但不允许保留名或与目标组相同。
  List<String> fallbackGroupCandidates([String? excludeTarget]) => [
    for (final g in _groups)
      if (g['name'] is String &&
          _directOrdinaryGroup(g['name'] as String) &&
          g['name'] != excludeTarget)
        g['name'] as String,
  ];

  Future<void> authorize(
    InstalledExtension e,
    String control,
    bool enabled,
  ) async {
    check(available(e) && control == 'master', '授权已失效');
    final key = _key(e, control);
    if (enabled) {
      _store._state[key] = true;
    } else {
      _store._state.remove(key);
    }
    _store._save();
    publish();
    await settled;
  }

  Future<void> setTargetGroup(InstalledExtension e, String? group) async {
    check(
      available(e) && (group == null || targetGroupCandidates.contains(group)),
      '目标组不可用',
    );
    final key = _key(e, 'target');
    if (group == null) {
      _store._state.remove(key);
    } else {
      _store._state[key] = group;
      if (_store._state[_key(e, 'fallback')] == group) {
        _store._state.remove(_key(e, 'fallback'));
      }
    }
    _store._save();
    publish();
    await settled;
  }

  Future<void> setFallbackGroup(InstalledExtension e, String? group) async {
    final target = targetGroup(e);
    check(
      available(e) &&
          (group == null || fallbackGroupCandidates(target).contains(group)),
      '备用组不可用',
    );
    final key = _key(e, 'fallback');
    if (group == null) {
      _store._state.remove(key);
    } else {
      _store._state[key] = group;
    }
    _store._save();
    publish();
    await settled;
  }

  Future<void> setOverrideMode(InstalledExtension e, String? mode) async {
    check(
      available(e) &&
          (mode == null || const {'auto', 'day', 'night'}.contains(mode)),
      '模式无效',
    );
    final key = _key(e, 'override');
    if (mode == null) {
      _store._state.remove(key);
    } else {
      _store._state[key] = mode;
    }
    _store._save();
    publish();
    await settled;
  }

  Json _buildSchedule(Json settings) {
    final rawDays = settings['restrictWeekdays'];
    final days = <int>[];
    if (rawDays is List) {
      for (final item in rawDays) {
        final code = item is String ? directWeekdayCodes[item] : null;
        if (code != null && !days.contains(code)) days.add(code);
      }
    }
    days.sort();
    final startRaw = settings['restrictStart'];
    final endRaw = settings['restrictEnd'];
    final startSec = startRaw is String ? parseClockSeconds(startRaw) ?? 0 : 0;
    final endSec = endRaw is String ? parseClockSeconds(endRaw) ?? 0 : 0;
    return {'weekdays': days, 'startSec': startSec, 'endSec': endSec};
  }

  (String, Json)? _activePolicy(int profileId) {
    for (final e in host._active(ExtensionPermission.directFallback)) {
      if (!granted(e)) continue;
      final target = targetGroup(e);
      final fallback = fallbackGroup(e);
      if (target == null || fallback == null) continue;
      final settings = e.manifest.resolveWithDefaults(e.settings);
      final configuredMode =
          overrideMode(e) ??
          (settings['directMode'] is String
              ? settings['directMode'] as String
              : 'auto');
      final timeout =
          ((settings['selectionTimeoutMs'] as num?)?.toInt() ?? 1800).clamp(
            500,
            5000,
          );
      return (
        e.manifest.id,
        {
          'op': 'apply',
          'profileId': profileId,
          'targetGroup': target,
          'fallbackGroup': fallback,
          'mode': const {'auto', 'day', 'night'}.contains(configuredMode)
              ? configuredMode
              : 'auto',
          'schedule': _buildSchedule(settings),
          'selectionTimeoutMs': timeout,
        },
      );
    }
    return null;
  }

  Future<Json> _request(Json args) async {
    try {
      return await host.ledgerRpc!(CoreMethod.directFallback, args);
    } catch (_) {
      return {};
    }
  }

  void invalidate() {
    revision++;
    _ownerId = null;
    if (!_armed) return;
    _armed = false;
    _serial = ++_networkSerial;
    settled = _request({'op': 'stop', 'serial': _serial}).then((_) {});
  }

  void publish() {
    invalidate();
    final snapshot = host._applied;
    if (snapshot == null ||
        snapshot.revision != host.registry.revision ||
        host._disposed ||
        host.ledgerRpc == null ||
        _store.persistenceFault) {
      return;
    }
    final active = _activePolicy(snapshot.profileId);
    if (active == null) return;
    final (ownerId, policy) = active;
    final version = revision;
    _armed = true;
    _ownerId = ownerId;
    _serial = ++_networkSerial;
    settled = _request({...policy, 'serial': _serial}).then((raw) {
      if (revision != version) return;
      if (_armed && raw['enabled'] != true) {
        host.policyWarning?.call('物理直连回退未启用：请确认目标组、备用组不存在循环依赖');
      }
    });
  }

  Future<Json> status(InstalledExtension e, {bool clearCache = false}) async {
    final version = revision;
    final empty = <String, dynamic>{
      'enabled': false,
      'configuredMode': overrideMode(e) ?? 'auto',
      'effectiveMode': 'day',
      'hostOverride': overrideMode(e),
      'networkEpoch': host.network.networkEpoch,
      'ipv6Connections': 0,
      'ipv4Connections': 0,
      'fallbackConnections': 0,
      'rejectedUnsafe': 0,
      'cacheHits': 0,
      'probeFailures': 0,
      'cacheSize': 0,
      'updated': null,
    };
    if (!_current(e)) return empty;
    await settled;
    if (version != revision || !_current(e)) return empty;
    final active =
        _armed &&
        _ownerId == e.manifest.id &&
        granted(e) &&
        targetGroup(e) != null &&
        fallbackGroup(e) != null;
    if (!active || host.ledgerRpc == null) return empty;
    final raw = await _request({
      'op': clearCache ? 'clear_cache' : 'status',
      'profileId': _store.profile,
      'serial': _serial,
    });
    if (version != revision || !_current(e)) return empty;
    int metric(String key) =>
        raw[key] is int && (raw[key] as int) >= 0 ? raw[key] as int : 0;
    final updated = raw['updated'];
    final stamp = updated is String ? DateTime.tryParse(updated) : null;
    final cfgMode = raw['configuredMode'];
    final effMode = raw['effectiveMode'];
    return {
      'enabled': raw['enabled'] == true,
      'configuredMode': const {'auto', 'day', 'night'}.contains(cfgMode)
          ? cfgMode
          : 'auto',
      'effectiveMode': const {'day', 'night'}.contains(effMode)
          ? effMode
          : 'day',
      'hostOverride': overrideMode(e),
      'networkEpoch': raw['networkEpoch'] is int
          ? raw['networkEpoch'] as int
          : host.network.networkEpoch,
      'ipv6Connections': metric('ipv6Connections'),
      'ipv4Connections': metric('ipv4Connections'),
      'fallbackConnections': metric('fallbackConnections'),
      'rejectedUnsafe': metric('rejectedUnsafe'),
      'cacheHits': metric('cacheHits'),
      'probeFailures': metric('probeFailures'),
      'cacheSize': metric('cacheSize'),
      'updated': stamp?.toUtc().toIso8601String(),
    };
  }
}
