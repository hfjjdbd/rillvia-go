import 'dart:io';

import 'package:path/path.dart' as p;

import 'filesystem.dart';
import 'manifest.dart';
import 'validation.dart';

enum ExtensionSourceType { local, zip, github, store }

final class ExtensionStoreSource {
  final Uri url;
  final String name;
  final DateTime lastRefreshedAt;

  ExtensionStoreSource.fromJson(
    Json json, {
    bool allowInsecureLoopbackForTest = false,
  }) : url = webUrl(
         json['url'],
         allowInsecureLoopbackForTest: allowInsecureLoopbackForTest,
       ),
       name = displayName(json['name']),
       lastRefreshedAt = DateTime.parse(
         text(json['lastRefreshedAt'], 'lastRefreshedAt'),
       );

  Json toJson() => {
    'url': url.toString(),
    'name': name,
    'lastRefreshedAt': lastRefreshedAt.toUtc().toIso8601String(),
  };
}

final class InstalledExtension {
  final ExtensionManifest manifest;
  final bool enabled, replacementPending;
  final List<ExtensionPermission> grantedPermissions;
  final Json settings;
  final ExtensionSourceType sourceType;
  final String sourceRef, packageSha256, originKey;
  final DateTime installedAt;

  InstalledExtension.fromJson(Json json)
    : manifest = ExtensionManifest.fromJson(object(json['manifest'])),
      enabled = typed<bool>(json['enabled'], 'enabled'),
      replacementPending = typed<bool>(
        json['replacementPending'] ?? false,
        'replacementPending',
      ),
      grantedPermissions = ExtensionPermission.parse(
        json['grantedPermissions'],
      ),
      settings = freeze(object(json['settings'])),
      sourceType = ExtensionSourceType.values.firstWhere(
        (e) => e.name == json['sourceType'],
        orElse: () => throw const FormatException('sourceType'),
      ),
      originKey = optional(json, 'originKey') ?? 'legacy:unbound',
      sourceRef = text(json['sourceRef'], 'sourceRef'),
      packageSha256 = digest(json['packageSha256']),
      installedAt = DateTime.parse(text(json['installedAt'], 'installedAt')) {
    check(manifest.permissions.toSet().containsAll(grantedPermissions), '越权');
    if (manifest.permissions.contains(ExtensionPermission.trafficReadLedger)) {
      validateQuotaValues(settings);
    }
    if (enabled) {
      check(!replacementPending, '安装中断，请重新安装扩展');
      check(
        grantedPermissions.toSet().containsAll(manifest.permissions),
        '未授权',
      );
      manifest.validateSettings(settings);
    }
  }

  Json toJson() => {
    'manifest': manifest.toJson(),
    'enabled': enabled,
    if (replacementPending) 'replacementPending': true,
    'grantedPermissions': [for (final p in grantedPermissions) p.value],
    'settings': settings,
    'sourceType': sourceType.name,
    'sourceRef': sourceRef,
    'originKey': originKey,
    'installedAt': installedAt.toUtc().toIso8601String(),
    'packageSha256': packageSha256,
  };
}

/// 由宿主的单写入 isolate 管理。每次事务重读，网络等待期间的授权变更不会丢失。
final class ExtensionRegistry {
  final Directory root;
  final bool allowInsecureLoopbackForTest;
  static const _limit = 16 * 1024 * 1024;

  ExtensionRegistry(
    Directory extensionsRoot, {
    this.allowInsecureLoopbackForTest = false,
  }) : root = extensionsRoot.absolute;

  factory ExtensionRegistry.forAppData(Directory appDataDir) =>
      ExtensionRegistry(Directory(p.join(appDataDir.path, 'extensions')));

  File get _file => File(p.join(root.path, 'registry.json'));
  Json _read() => readJson(_file, _limit, {
    'safeMode': false,
    'sources': [],
    'installed': [],
  });
  int _revision = 0;
  final runtimeListeners = <void Function()>{};
  int get revision => _revision;
  void _save(Json data, {bool affectsRuntime = true}) {
    atomicJson(_file, data, _limit);
    if (affectsRuntime) {
      _revision++;
      for (final listener in runtimeListeners.toList()) {
        listener();
      }
    }
  }

  bool get safeMode => typed<bool>(_read()['safeMode'], 'safeMode');
  void setSafeMode(bool value) => _save(_read()..['safeMode'] = value);

  List<ExtensionStoreSource> get sources => unique(
    array(_read()['sources'], 'sources').map(
      (item) => ExtensionStoreSource.fromJson(
        object(item),
        allowInsecureLoopbackForTest: allowInsecureLoopbackForTest,
      ),
    ),
    (s) => s.url.toString(),
  );

  void refreshSource(Uri url, String name) {
    final source = ExtensionStoreSource.fromJson({
      'url': url.toString(),
      'name': name,
      'lastRefreshedAt': DateTime.now().toUtc().toIso8601String(),
    }, allowInsecureLoopbackForTest: allowInsecureLoopbackForTest);
    _save(
      _read()
        ..['sources'] = [
          for (final s in sources)
            if (s.url != url) s.toJson(),
          source.toJson(),
        ],
      affectsRuntime: false,
    );
  }

  void removeSource(Uri url) => _save(
    _read()
      ..['sources'] = [
        for (final s in sources)
          if (s.url != url) s.toJson(),
      ],
    affectsRuntime: false,
  );

  List<String> _diagnostics = const [];
  List<String> get diagnostics {
    _loadInstalled();
    return _diagnostics;
  }

  List<InstalledExtension> get installed => _loadInstalled();

  String? _recordId(Object? raw) {
    try {
      return identifier(object(object(raw)['manifest'])['id']);
    } catch (_) {
      return null;
    }
  }

  List<InstalledExtension> _loadInstalled() {
    final raw = array(_read()['installed'], 'installed');
    final result = <InstalledExtension>[];
    final issues = <String>[];
    final counts = <String, int>{};
    for (final item in raw) {
      final id = _recordId(item);
      if (id != null) counts[id] = (counts[id] ?? 0) + 1;
    }
    for (final (index, item) in raw.indexed) {
      final id = _recordId(item);
      final label = id ?? '第 ${index + 1} 条';
      if (id != null && counts[id] != 1) {
        issues.add('$label · ID 重复，已隔离');
        continue;
      }
      try {
        result.add(InstalledExtension.fromJson(object(item)));
      } catch (_) {
        issues.add('$label · 安装记录或权限设置无效，已隔离，请重新安装');
      }
    }
    _diagnostics = List.unmodifiable(issues);
    return List.unmodifiable(result);
  }

  List<InstalledExtension> get activeExtensions => safeMode
      ? const []
      : installed.where((e) => e.enabled).toList(growable: false);

  InstalledExtension? find(String id) {
    identifier(id);
    return installed.where((e) => e.manifest.id == id).firstOrNull;
  }

  // 卸载并保留 KV 时只记住归属，不保留权限或启用状态。
  String? retainedOrigin(String id) => optional(
    object(_read()['retainedOrigins'] ?? <String, dynamic>{}),
    identifier(id),
  );

  void replace(
    String id,
    InstalledExtension? record, {
    String? retainedOrigin,
  }) {
    check(identifier(id) == (record?.manifest.id ?? id), 'id');
    final data = _read();
    final entries = array(data['installed'], 'installed');
    final first = entries.indexWhere((item) => _recordId(item) == id);
    final owners = object(data['retainedOrigins'] ?? <String, dynamic>{})
      ..remove(id);
    if (retainedOrigin != null) owners[id] = retainedOrigin;
    _save(
      data
        ..['retainedOrigins'] = owners
        ..['installed'] = [
          for (final (index, item) in entries.indexed)
            if (_recordId(item) != id)
              item
            else if (index == first && record != null)
              record.toJson(),
          if (record != null && first < 0) record.toJson(),
        ],
    );
  }

  void configure(
    String id, {
    bool? enabled,
    Json? settings,
    Iterable<ExtensionPermission>? grantedPermissions,
  }) {
    final old = find(id);
    if (old == null) throw StateError('扩展未安装');
    replace(
      id,
      InstalledExtension.fromJson({
        ...old.toJson(),
        'enabled': ?enabled,
        if (settings != null)
          'settings': old.manifest.resolveWithDefaults(settings),
        if (grantedPermissions != null)
          'grantedPermissions': [for (final p in grantedPermissions) p.value],
      }),
    );
  }
}
