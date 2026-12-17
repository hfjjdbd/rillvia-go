part of 'runtime.dart';

// Monotonic across controller replacements in this isolate. Core rejects late
// apply requests even when an asynchronous shutdown overtakes them.
int _networkSerial = DateTime.now().microsecondsSinceEpoch;

class SmartEntryGuard {
  final ExtensionRuntime host;
  SmartEntryGuard(this.host);
  LedgerGuard get _store => host.ledger;
  int revision = 0;
  int networkEpoch = 0;
  Timer? _pollTimer, _debounce;
  bool _armed = false,
      _wasEnabled = false,
      _polling = false,
      _pendingSignal = false,
      _dispatching = false;
  String? _pendingReason;
  int _serial = 0;
  Future<void> settled = Future.value();

  String _key(InstalledExtension e, String control) =>
      'grant-dns-${_store._key([_store._package(e), _store.profile ?? 0, control])}';
  bool _current(InstalledExtension e) {
    final snapshot = host._applied;
    return snapshot != null &&
        snapshot.profileId != 0 &&
        e.grantedPermissions.contains(ExtensionPermission.smartEntryDns) &&
        host._canExecute(e, snapshot.revision, host._publication);
  }

  bool granted(InstalledExtension e, [String control = 'master']) =>
      _current(e) &&
      !_store.persistenceFault &&
      _store._state[_key(e, control)] == true;
  bool available(InstalledExtension e) =>
      _current(e) && !_store.persistenceFault;
  Iterable<ProviderSource> sources(InstalledExtension e) => _store.sources(e);

  Future<void> authorize(
    InstalledExtension e,
    String control,
    bool enabled,
  ) async {
    check(
      available(e) &&
          (control == 'master' ||
              control == 'ecs' &&
                  e.manifest.settings.any((f) => f.key == 'allowEcs') ||
              sources(e).any((s) => s.ref == control)),
      '授权已失效',
    );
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

  List<Json> _grants() {
    final result = <Json>[];
    for (final e in host._active(ExtensionPermission.smartEntryDns)) {
      if (!granted(e)) continue;
      final settings = e.manifest.resolveWithDefaults(e.settings);
      for (final source in sources(e)) {
        if (!source.ready || !granted(e, source.ref)) continue;
        result.add({
          'providerName': source.name,
          'generation': source.coreGeneration,
          'template': settings['template'] ?? 'public',
          'ecs': settings['allowEcs'] == true && granted(e, 'ecs'),
          'dot': settings['allowDot'] == true,
          'budgetMs': (settings['budgetMs'] as num?)?.toInt() ?? 6000,
        });
      }
    }
    return result;
  }

  Future<Json> _request(Json args) async {
    try {
      return await host.ledgerRpc!(CoreMethod.smartEntry, args);
    } catch (_) {
      return {};
    }
  }

  void invalidate() {
    revision++;
    _pollTimer?.cancel();
    _debounce?.cancel();
    _pendingReason = null;
    _pendingSignal = false;
    _wasEnabled = false;
    if (!_armed) return;
    _armed = false;
    _serial = ++_networkSerial;
    settled = _request({'op': 'stop', 'serial': _serial}).then((_) {});
  }

  bool get _listening => host
      ._active(ExtensionPermission.networkChange)
      .any(
        (e) => e.manifest.triggers.any((t) => t['type'] == 'network_change'),
      );

  void publish() {
    invalidate();
    final snapshot = host._applied;
    if (snapshot == null ||
        snapshot.revision != host.registry.revision ||
        host._disposed ||
        host.ledgerRpc == null) {
      return;
    }
    final grants = _grants();
    if (grants.isEmpty && !_listening) return;
    final version = revision;
    _armed = grants.isNotEmpty;
    _serial = ++_networkSerial;
    settled =
        _request({
          'op': _armed ? 'apply' : 'poll',
          'serial': _serial,
          'profileId': snapshot.profileId,
          'grants': grants,
        }).then((raw) {
          if (revision != version) return;
          _observe(raw, 'route_changed');
          if (_armed) {
            if (raw['enabled'] == true) {
              _wasEnabled = true;
            } else {
              host.policyWarning?.call('智能入口尚未就绪，请检查来源后重试');
            }
          }
        });
    _pollTimer = Timer.periodic(
      const Duration(seconds: 1),
      (_) => unawaited(poll()),
    );
  }

  Future<void> connectivityChanged() async {
    if (!(_pollTimer?.isActive ?? false)) return;
    _pendingSignal = true;
    await poll();
  }

  Future<void> poll() async {
    if (_polling || host._disposed || !(_pollTimer?.isActive ?? false)) return;
    final version = revision;
    _polling = true;
    try {
      await settled;
      if (version != revision) return;
      if (host.registry.safeMode ||
          host._applied?.revision != host.registry.revision) {
        invalidate();
        return;
      }
      final signal = _pendingSignal;
      _pendingSignal = false;
      final raw = await _request({
        'op': signal ? 'connectivity' : 'poll',
        'serial': _serial,
      });
      if (version == revision) {
        _observe(raw, signal ? 'connectivity_changed' : 'route_changed');
        if (_armed && _wasEnabled && raw['enabled'] == false) {
          // 休眠恢复或后台来源刷新导致会话失效时自动重挂一次，避免静默失活。
          _wasEnabled = false;
          publish();
        }
      }
    } catch (_) {
      invalidate();
    } finally {
      _polling = false;
    }
  }

  void _observe(Json raw, String reason) {
    final epoch = raw['networkEpoch'];
    if (epoch is! int || epoch <= networkEpoch) return;
    final initial = networkEpoch == 0;
    networkEpoch = epoch;
    if (initial) return;
    _pendingReason = reason;
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 350), () {
      _debounce = null;
      unawaited(_dispatch());
    });
  }

  Future<void> _dispatch() async {
    if (_dispatching || _pendingReason == null) return;
    final snapshot = host._applied;
    if (snapshot == null || host._disposed) return;
    final event = (networkEpoch: networkEpoch, reason: _pendingReason!);
    final publication = host._publication, version = revision;
    _pendingReason = null;
    _dispatching = true;
    try {
      for (final e in host._active(ExtensionPermission.networkChange)) {
        final id = e.manifest.id;
        final trigger = e.manifest.triggers
            .where((t) => t['type'] == 'network_change')
            .firstOrNull;
        if (trigger == null || host.runningAction(id) != null) continue;
        if (version != revision ||
            event.networkEpoch != networkEpoch ||
            !host._canExecute(e, snapshot.revision, publication)) {
          return;
        }
        try {
          // Triggered actions cannot rebuild the profile or force network work.
          await host.runAction(
            id,
            trigger['actionId'],
            triggered: true,
            networkEvent: event,
          );
        } catch (_) {
          /* The action record belongs only to this installation. */
        }
      }
      if (version == revision && !host._disposed) host.onNetworkCards?.call();
    } finally {
      _dispatching = false;
      if (_pendingReason != null && !(_debounce?.isActive ?? false)) {
        unawaited(_dispatch());
      }
    }
  }

  Future<List<Json>> health(
    InstalledExtension e, {
    bool refresh = false,
  }) async {
    final version = revision;
    if (!_current(e)) return [];
    await settled;
    if (version != revision || !_current(e)) return [];
    final enabled = _armed && granted(e);
    final allowed = sources(
      e,
    ).where((s) => enabled && granted(e, s.ref) && s.ready).toList();
    final raw = allowed.isEmpty
        ? <String, dynamic>{}
        : await _request({
            'op': refresh ? 'refresh' : 'read',
            'serial': _serial,
            'profileId': _store.profile,
            'providers': [for (final source in allowed) source.name],
          });
    if (version != revision || !_current(e)) return [];
    final rows = raw['sources'];
    final result = <Json>[];
    for (final source in sources(e)) {
      final row = allowed.contains(source) && rows is Map
          ? rows[source.name]
          : null;
      final data = row is Map ? row : const {};
      final failures = data['failures'];
      final updated = data['updated'];
      final stamp = updated is String ? DateTime.tryParse(updated) : null;
      result.add({
        'sourceRef': source.ref,
        'enabled': row is Map && raw['enabled'] == true,
        for (final key in ['ready', 'total', 'winners'])
          key: data[key] is int && data[key] >= 0 ? data[key] : 0,
        'failures': {
          if (failures is Map)
            for (final key in [
              'physical_unavailable',
              'upstream_failed',
              'policy_conflict',
              'probe_failed',
              'timeout',
            ])
              if (failures[key] is int && failures[key] > 0) key: failures[key],
        },
        'networkEpoch': networkEpoch,
        'updated': stamp?.toUtc().toIso8601String(),
      });
    }
    return result;
  }
}
