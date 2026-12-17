import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import 'filesystem.dart';
import 'http_client.dart';
import 'kv_store.dart';
import 'manifest.dart';
import 'package_reader.dart';
import 'registry.dart';
import 'report_store.dart';
import 'store_index.dart';
import 'validation.dart';

export 'http_client.dart' show ExtensionHttpClient, DartExtensionHttpClient;

final class ExtensionInstallPreview {
  final ExtensionManifest manifest;
  final String? oldVersion;
  final Set<ExtensionPermission> addedPermissions;
  final _Package _package;

  final String? previousOriginKey;
  final String? _previousHash;
  String get sourceRef => _package.ref;
  String get originKey => _package.originKey;
  bool get originChanged =>
      previousOriginKey != null &&
      (!_package.canInherit || previousOriginKey != originKey);
  bool get requiresReconsent =>
      originChanged || (isUpgrade && addedPermissions.isNotEmpty);
  bool get isUpgrade => oldVersion != null;
  String get packageSha256 => _package.contents.hash;

  ExtensionInstallPreview._(
    this._package,
    InstalledExtension? old,
    this.previousOriginKey,
  ) : manifest = _package.contents.manifest,
      oldVersion = old?.manifest.version,
      _previousHash = old?.packageSha256,
      addedPermissions = Set.unmodifiable(
        _package.contents.manifest.permissions.toSet().difference(
          _package.canInherit && previousOriginKey == _package.originKey
              ? old?.grantedPermissions.toSet().difference(_sensitive) ?? {}
              : {},
        ),
      );
}

class _Package {
  final PackageContents contents;
  final ExtensionSourceType type;
  final String ref;
  final String originKey;
  _Package(this.contents, this.type, this.ref, {String? origin})
    : originKey = origin ?? '${type.name}:unbound:${contents.hash}';

  bool get canInherit =>
      type == ExtensionSourceType.github ||
      (type == ExtensionSourceType.store && originKey != 'store:unbound');
}

final class ExtensionInstaller {
  final ExtensionRegistry registry;
  final ExtensionHttpClient _http;
  final bool allowInsecureLoopbackForTest;
  Directory get root => registry.root;

  ExtensionInstaller(
    Directory extensionsRoot, {
    ExtensionHttpClient? httpClient,
    this.allowInsecureLoopbackForTest = false,
  }) : registry = ExtensionRegistry(
         extensionsRoot,
         allowInsecureLoopbackForTest: allowInsecureLoopbackForTest,
       ),
       _http =
           httpClient ??
           DartExtensionHttpClient(
             allowInsecureLoopbackForTest: allowInsecureLoopbackForTest,
           );

  factory ExtensionInstaller.forAppData(
    Directory appDataDir, {
    ExtensionHttpClient? httpClient,
  }) => ExtensionInstaller(
    Directory(p.join(appDataDir.path, 'extensions')),
    httpClient: httpClient,
  );

  List<InstalledExtension> get activeExtensions => registry.activeExtensions;
  void setSafeMode(bool value) => registry.setSafeMode(value);

  Future<List<int>> _fetch(Uri uri, int limit) async {
    webUrl(
      uri.toString(),
      allowInsecureLoopbackForTest: allowInsecureLoopbackForTest,
    );
    final body = await _http.get(uri, maxBytes: limit);
    check(body.length <= limit, '响应大小');
    return body;
  }

  Future<List<int>> fetchAsset(Uri uri) async =>
      _fetch(webUrl(uri.toString()), maxExtensionAssetBytes);

  List<int> readAsset(ExtensionManifest manifest, {bool icon = false}) {
    final path = icon ? manifest.iconPath : manifest.readme;
    if (path == null) throw const FormatException('未声明资源');
    final file = File(
      p.joinAll([root.path, 'packages', manifest.id, ...path.split('/')]),
    );
    return readBytes(file, maxExtensionAssetBytes);
  }

  Future<Json> _json(Uri uri) async =>
      decodeObject(await _fetch(uri, 2 * 1024 * 1024));

  Future<ExtensionStoreIndex> fetchStoreIndex(
    Uri uri, {
    bool subscribe = false,
  }) async {
    final index = ExtensionStoreIndex.fromJson(
      await _json(uri),
      indexUrl: uri,
      allowInsecureLoopbackForTest: allowInsecureLoopbackForTest,
    );
    if (subscribe || registry.sources.any((s) => s.url == uri)) {
      registry.refreshSource(uri, index.name);
    }
    return index;
  }

  Future<ExtensionInstallPreview> installFromDirectory(
    Directory source, {
    bool previewOnly = false,
    bool allowOriginChange = false,
    Iterable<ExtensionPermission>? grantedPermissions,
  }) async => _install(
    _Package(
      PackageContents.local(source),
      ExtensionSourceType.local,
      source.absolute.path,
    ),
    previewOnly,
    allowOriginChange,
    grantedPermissions,
  );

  Future<ExtensionInstallPreview> installFromZipBytes(
    List<int> bytes, {
    String? expectedSha256,
    bool previewOnly = false,
    bool allowOriginChange = false,
    Iterable<ExtensionPermission>? grantedPermissions,
  }) async => _install(
    _Package(
      PackageContents.zip(bytes, expectedSha256: expectedSha256),
      ExtensionSourceType.zip,
      'memory',
    ),
    previewOnly,
    allowOriginChange,
    grantedPermissions,
  );

  Future<ExtensionInstallPreview> installFromZipFile(
    File file, {
    String? expectedSha256,
    bool previewOnly = false,
    bool allowOriginChange = false,
    Iterable<ExtensionPermission>? grantedPermissions,
  }) async => _install(
    _Package(
      PackageContents.zip(
        readBytes(file, maxPackageBytes),
        expectedSha256: expectedSha256,
      ),
      ExtensionSourceType.zip,
      file.absolute.path,
    ),
    previewOnly,
    allowOriginChange,
    grantedPermissions,
  );

  Future<ExtensionInstallPreview> installFromStoreEntry(
    ExtensionStoreEntry entry, {
    bool previewOnly = false,
    bool allowOriginChange = false,
    Iterable<ExtensionPermission>? grantedPermissions,
  }) async {
    final contents = PackageContents.zip(
      await _fetch(entry.downloadUrl, maxPackageBytes),
      expectedSha256: entry.sha256,
    );
    entry.verify(contents.manifest);
    return _install(
      _Package(
        contents,
        ExtensionSourceType.store,
        entry.downloadUrl.toString(),
        origin: entry.originKey,
      ),
      previewOnly,
      allowOriginChange,
      grantedPermissions,
    );
  }

  Future<ExtensionInstallPreview> installFromGitHubUrl(
    Uri uri, {
    String? expectedSha256,
    bool previewOnly = false,
    bool allowOriginChange = false,
    Iterable<ExtensionPermission>? grantedPermissions,
  }) async {
    final asset = await githubAsset(uri, _json);
    final contents = PackageContents.zip(
      await _fetch(asset, maxPackageBytes),
      expectedSha256: expectedSha256,
    );
    final repo = asset.pathSegments.take(2).join('/').toLowerCase();
    final manifest = contents.manifest;
    final identity = manifest.author == null && manifest.repository == null
        ? ''
        : ':${jsonEncode([manifest.author, manifest.repository?.toString()])}';
    return _install(
      _Package(
        contents,
        ExtensionSourceType.github,
        uri.toString(),
        origin: 'github:$repo$identity',
      ),
      previewOnly,
      allowOriginChange,
      grantedPermissions,
    );
  }

  String? _origin(String id, InstalledExtension? old) {
    if (old != null) return old.originKey;
    if (ExtensionKvStore(root, id).existingFile() == null &&
        !ReportStore(root, id).dir.existsSync()) {
      return null;
    }
    return registry.retainedOrigin(id) ?? 'legacy:unbound';
  }

  ExtensionInstallPreview _install(
    _Package package,
    bool previewOnly,
    bool allowOriginChange,
    Iterable<ExtensionPermission>? grants,
  ) {
    final id = package.contents.manifest.id;
    final old = registry.find(id);
    final preview = ExtensionInstallPreview._(package, old, _origin(id, old));
    if (!previewOnly) {
      installPreview(
        preview,
        grantedPermissions: grants,
        allowOriginChange: allowOriginChange,
      );
    }
    return preview;
  }

  /// 提交预览中的同一份字节，重新检查权限和来源，避免同版本换源绕过确认。
  InstalledExtension installPreview(
    ExtensionInstallPreview preview, {
    Iterable<ExtensionPermission>? grantedPermissions,
    bool allowOriginChange = false,
    Json? settings,
  }) {
    final package = preview._package;
    final manifest = preview.manifest;
    final id = manifest.id;
    final old = registry.find(id);
    if (old?.manifest.version != preview.oldVersion ||
        old?.packageSha256 != preview._previousHash ||
        _origin(id, old) != preview.previousOriginKey) {
      throw StateError('预览已过期，请重新检查安装包');
    }
    final changed = preview.originChanged;
    if (changed && (!allowOriginChange || grantedPermissions == null)) {
      throw StateError('换源需要显式确认并重新授权');
    }
    final trusted = changed ? null : old;
    final requested = manifest.permissions.toSet();
    final grants =
        trusted?.grantedPermissions
            .toSet()
            .difference(_sensitive)
            .intersection(requested) ??
        <ExtensionPermission>{};
    if (grantedPermissions != null) grants.addAll(grantedPermissions);
    check(requested.containsAll(grants), '未声明的授权');
    final authorized = grants.containsAll(requested);
    if (!authorized && (old != null || changed)) {
      throw StateError('升级需要显式确认新增权限');
    }
    final retained =
        settings ??
        {
          for (final field in manifest.settings)
            if (trusted != null && trusted.settings.containsKey(field.key))
              field.key: trusted.settings[field.key],
        };
    final record = InstalledExtension.fromJson({
      'manifest': manifest.toJson(),
      'enabled': !changed && authorized && (trusted?.enabled ?? true),
      'originKey': package.originKey,
      'grantedPermissions': [for (final permission in grants) permission.value],
      'settings': manifest.resolveWithDefaults(retained),
      'sourceType': package.type.name,
      'sourceRef': package.ref,
      'installedAt': DateTime.now().toUtc().toIso8601String(),
      'packageSha256': package.contents.hash,
    });
    _switch(id, record, package.contents, clearKv: preview.requiresReconsent);
    return record;
  }

  void uninstall(String id, {bool purgeKv = false}) {
    identifier(id);
    _switch(id, null, null, clearKv: purgeKv);
  }

  // 同卷暂存，提交阶段无 await。若注册表替换失败，回滚到旧目录。
  void _switch(
    String id,
    InstalledExtension? record,
    PackageContents? contents, {
    required bool clearKv,
  }) {
    final kv = ExtensionKvStore(root, id).existingFile();
    final reports = ReportStore(root, id).dir;
    final hasReports = reports.existsSync();
    if (hasReports) directory(reports);
    final retained = record == null && (kv != null || hasReports) && !clearKv
        ? _origin(id, registry.find(id))
        : null;
    final parent = directory(
      Directory(p.join(root.path, 'packages')),
      create: true,
    );
    final target = Directory(p.join(parent.path, id));
    final existing = plain(target.path);
    check(
      existing == FileSystemEntityType.notFound ||
          existing == FileSystemEntityType.directory,
      '包目录',
    );
    final transaction = parent.createTempSync('.install-');
    final savedReports = Directory(
      p.join(transaction.path, 'previous-reports'),
    );
    final savedKv = File(p.join(transaction.path, 'previous-kv.json'));
    final staged = Directory(p.join(transaction.path, 'new'));
    final backup = Directory(p.join(transaction.path, 'old'));
    try {
      if (contents != null) {
        staged.createSync();
        for (final item in contents.files.entries) {
          final file = File(p.joinAll([staged.path, ...item.key.split('/')]));
          file.parent.createSync(recursive: true);
          file.createSync(exclusive: true);
          file.writeAsBytesSync(item.value, flush: true);
        }
      }
      // 中断恢复时旧授权不能指向新脚本。先持久化停用，再隔离 KV。
      final old = clearKv ? registry.find(id) : null;
      if (old != null) {
        // 进程若在目录替换后中断，禁止用户误用旧记录的开关重新授权。
        registry.replace(
          id,
          InstalledExtension.fromJson({
            ...old.toJson(),
            'enabled': false,
            'replacementPending': true,
          }),
        );
      }
      var installed = false;
      try {
        if (clearKv && hasReports) reports.renameSync(savedReports.path);
        if (clearKv && kv != null) kv.renameSync(savedKv.path);
        if (existing == FileSystemEntityType.directory) {
          target.renameSync(backup.path);
        }
        if (contents != null) {
          staged.renameSync(target.path);
          installed = true;
        }
        registry.replace(id, record, retainedOrigin: retained);
      } catch (_) {
        if (installed) target.renameSync(staged.path);
        if (backup.existsSync()) backup.renameSync(target.path);
        if (savedKv.existsSync()) savedKv.renameSync(kv!.path);
        if (savedReports.existsSync()) savedReports.renameSync(reports.path);
        if (old != null) registry.replace(id, old);
        rethrow;
      }
      if (savedKv.existsSync()) savedKv.deleteSync();
      if (savedReports.existsSync()) savedReports.deleteSync(recursive: true);
      if (backup.existsSync()) backup.deleteSync(recursive: true);
    } finally {
      if (!backup.existsSync() &&
          !savedKv.existsSync() &&
          !savedReports.existsSync()) {
        transaction.deleteSync(recursive: true);
      }
    }
  }
}

const _sensitive = {
  ExtensionPermission.directFallback,
  ExtensionPermission.smartEntryDns,
  ExtensionPermission.networkChange,
  ExtensionPermission.trafficReadLedger,
  ExtensionPermission.proxySelectGroup,
};
