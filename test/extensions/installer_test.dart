import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:fl_clash/extensions/installer.dart';
import 'package:fl_clash/extensions/kv_store.dart';
import 'package:fl_clash/extensions/manifest.dart';
import 'package:fl_clash/extensions/package_reader.dart';
import 'package:fl_clash/extensions/registry.dart';
import 'package:fl_clash/extensions/store_index.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'fixtures.dart';

Link makeLink(String path, String target) {
  final link = Link(path);
  if (!Platform.isWindows) return link..createSync(target);
  final result = Process.runSync(
    'pwsh.exe',
    [
      '-NoProfile',
      '-NonInteractive',
      '-Command',
      r"$ErrorActionPreference='Stop'; New-Item -ItemType Junction -Path $env:TEST_LINK -Target $env:TEST_TARGET | Out-Null",
    ],
    environment: {'TEST_LINK': path, 'TEST_TARGET': target},
  );
  if (result.exitCode != 0) throw StateError(result.stderr.toString());
  return link;
}

void main() {
  late Directory temp, root;
  late ExtensionInstaller installer;
  late MockHttp http;
  late ExtensionKvStore kv;
  const grants = [ExtensionPermission.storageKv];
  File installed(String name) => File(p.join(root.path, 'packages', id, name));
  setUp(() {
    temp = Directory.systemTemp.createTempSync('rillviago-test-');
    root = Directory(p.join(temp.path, 'extensions'));
    http = MockHttp();
    installer = ExtensionInstaller.forAppData(temp, httpClient: http);
    kv = ExtensionKvStore(root, id);
  });
  tearDown(() {
    temp.deleteSync(recursive: true);
  });

  test('自动识别 README，图标与文档在安装和展示时均受 256 KiB 限制', () async {
    final src = Directory(p.join(temp.path, 'demo'))..createSync();
    File(p.join(src.path, 'src', 'main.js')).createSync(recursive: true);
    final icon = File(p.join(src.path, 'icon.png'))..writeAsStringSync('png');
    final doc = File(p.join(src.path, 'README.md'))
      ..writeAsBytesSync(Uint8List(maxExtensionAssetBytes));
    File(
      p.join(src.path, 'manifest.json'),
    ).writeAsStringSync(jsonEncode({...app, 'icon': 'icon.png'}));
    await installer.installFromDirectory(src, grantedPermissions: grants);
    final m = installer.registry.find(id)!.manifest;
    expect(m.readme, 'README.md');
    expect(installer.readAsset(m), hasLength(256 * 1024));
    expect(utf8.decode(installer.readAsset(m, icon: true)), 'png');
    for (final file in [doc, icon]) {
      file.writeAsBytesSync(Uint8List(maxExtensionAssetBytes + 1));
      expect(() => PackageContents.local(src), throwsFormatException);
      file.writeAsStringSync('ok');
    }
    installed(
      'README.md',
    ).writeAsBytesSync(Uint8List(maxExtensionAssetBytes + 1));
    expect(() => installer.readAsset(m), throwsFormatException);
    for (final key in ['readme', 'icon']) {
      final data = {...app, key: 'assets/missing.svg'};
      expect(
        () => PackageContents.zip(zip(manifest: data)),
        throwsFormatException,
      );
      expect(
        () => PackageContents.zip(
          zip(manifest: data, extra: 'assets/missing.svg', mode: 0xa1ff),
        ),
        throwsFormatException,
      );
    }
    expect(
      PackageContents.zip(
        zip(manifest: {...app, 'icon': 'shield'}),
      ).manifest.iconPath,
      isNull,
    );
  });

  test('市场资源 URL 和响应大小校验', () async {
    final raw = store(zip())['extensions'].single as Map<String, dynamic>;
    for (final key in ['readmeUrl', 'iconUrl', 'homepage']) {
      for (final bad in [
        'http://example.org/a',
        'https://127.0.0.1/a',
        'https://user@example.org',
      ]) {
        expect(
          () => ExtensionStoreEntry.fromJson({...raw, key: bad}),
          throwsFormatException,
        );
      }
    }
    final uri = Uri.parse('https://example.org/resource');
    http.responses[uri.toString()] = Uint8List(256 * 1024);
    expect(await installer.fetchAsset(uri), hasLength(256 * 1024));
    http.responses[uri.toString()] = Uint8List(256 * 1024 + 1);
    await expectLater(installer.fetchAsset(uri), throwsFormatException);
    await expectLater(
      installer.fetchAsset(Uri.parse('https://localhost/')),
      throwsFormatException,
    );
    expect(http.calls, hasLength(2));
  });

  test('本地目录、嵌套入口、缺失入口和条目上限', () async {
    final src = Directory(p.join(temp.path, 'src'))..createSync();
    File(p.join(src.path, 'manifest.json')).writeAsStringSync(jsonEncode(app));
    await expectLater(
      installer.installFromDirectory(src),
      throwsFormatException,
    );
    final js = File(p.join(src.path, 'src', 'main.js'))
      ..createSync(recursive: true)
      ..writeAsStringSync('ok');
    await installer.installFromDirectory(src, grantedPermissions: grants);
    expect(installed('src/main.js').readAsStringSync(), 'ok');
    expect(
      installer.activeExtensions.single.sourceType,
      ExtensionSourceType.local,
    );
    js.writeAsBytesSync(Uint8List(maxPackageBytes));
    await expectLater(
      installer.installFromDirectory(src),
      throwsFormatException,
    );
    js.writeAsStringSync('x');
    for (var i = 0; i < 255; i++) {
      File(p.join(src.path, 'f$i')).createSync();
    }
    await expectLater(
      installer.installFromDirectory(src),
      throwsFormatException,
    );
  });
  test('拒绝源目录、父级和 KV 目录的链接或 Windows 联接', () async {
    final src = Directory(p.join(temp.path, 'src'))..createSync();
    final other = Directory(p.join(temp.path, 'other'))..createSync();
    File(p.join(src.path, 'manifest.json')).writeAsStringSync(jsonEncode(app));
    File(p.join(other.path, 'main.js')).writeAsStringSync('ok');
    final link = makeLink(p.join(src.path, 'src'), other.path);
    try {
      await expectLater(
        installer.installFromDirectory(src),
        throwsFormatException,
      );
      await expectLater(
        installer.installFromDirectory(Directory(link.path)),
        throwsFormatException,
      );
      await expectLater(
        installer.installFromZipFile(File(p.join(link.path, 'main.js'))),
        throwsFormatException,
      );
    } finally {
      link.deleteSync();
    }
    root.createSync();
    final redirect = makeLink(p.join(root.path, 'kv'), other.path);
    try {
      expect(() => kv.set('x', 1), throwsFormatException);
    } finally {
      redirect.deleteSync();
    }
    expect(other.listSync(), hasLength(1));
  });
  test('KV 按 UTF-8 序列化计算 2 MiB，失败保留原文件，按 ID 隔离', () {
    final other = ExtensionKvStore(root, 'org.example.other');
    other.set('x', true);
    final exact = 'a' * (ExtensionKvStore.maxBytes - 8);
    kv.set('x', exact);
    expect(kv.get('x'), exact);
    expect(() => kv.set('x', '$exact中'), throwsFormatException);
    expect(kv.get('x'), exact);
    kv.remove('x');
    expect(other.get('x'), true);
    expect(kv.readAll(), isEmpty);
    expect(
      () => ExtensionKvStore(root, '../org.example.demo'),
      throwsFormatException,
    );
    expect(Directory(p.join(root.path, 'kv')).listSync(), hasLength(2));
  });

  test('换包中断后，即使重启也不能用旧授权重新启用，重新安装可恢复', () async {
    await installer.installFromZipBytes(zip(), grantedPermissions: grants);
    final old = installer.registry.find(id)!;
    installer.registry.replace(
      id,
      InstalledExtension.fromJson({
        ...old.toJson(),
        'enabled': false,
        'replacementPending': true,
      }),
    );
    final restarted = ExtensionInstaller(root);
    expect(restarted.activeExtensions, isEmpty);
    expect(
      () => restarted.registry.configure(id, enabled: true),
      throwsFormatException,
    );
    await restarted.installFromZipBytes(
      zip(),
      grantedPermissions: grants,
      allowOriginChange: true,
    );
    restarted.registry.configure(id, enabled: true);
    expect(restarted.activeExtensions.single.replacementPending, isFalse);
  });

  test('同源升级增加来源权限必须重新确认', () async {
    http.responses[release] = zip();
    final first = await installer.installFromGitHubUrl(
      Uri.parse(release),
      previewOnly: true,
    );
    installer.installPreview(first, grantedPermissions: grants);
    http.responses[release] = zip(
      manifest: {
        ...app,
        'version': '1.1.0',
        'permissions': [
          'storage:kv',
          'providers:read_meta',
          'providers:select_group',
          'core:probe_services',
          'core:probe_ip_quality',
        ],
      },
    );
    final next = await installer.installFromGitHubUrl(
      Uri.parse(release),
      previewOnly: true,
    );
    expect(next.requiresReconsent, true);
    expect(next.addedPermissions, {
      ExtensionPermission.providersReadMeta,
      ExtensionPermission.providersSelectGroup,
      ExtensionPermission.coreProbeServices,
      ExtensionPermission.coreProbeIpQuality,
    });
    await expectLater(
      installer.installFromGitHubUrl(Uri.parse(release)),
      throwsStateError,
    );
    expect(installer.activeExtensions.single.grantedPermissions, grants);
    expect(
      installer
          .installPreview(next, grantedPermissions: next.addedPermissions)
          .enabled,
      true,
    );
  });
  test('预览不安装，升级重查授权、确认后清空 KV，拒绝时旧包仍可用', () async {
    final bytes = zip();
    http.responses[release] = bytes;
    final first = await installer.installFromGitHubUrl(
      Uri.parse(release),
      previewOnly: true,
    );
    expect(first.addedPermissions, grants.toSet());
    expect(first.isUpgrade, isFalse);
    expect(installed('manifest.json').existsSync(), isFalse);
    installer.installPreview(first, grantedPermissions: grants);
    kv.set('k', 1);
    final next = zip(
      manifest: {
        ...app,
        'version': '2.0.0',
        'permissions': ['storage:kv', 'profile:patch'],
      },
      size: 7,
    );
    http.responses[release] = next;
    final preview = await installer.installFromGitHubUrl(
      Uri.parse(release),
      previewOnly: true,
    );
    expect(preview.oldVersion, '1.0.0');
    expect(preview.isUpgrade, isTrue);
    expect(preview.addedPermissions, {ExtensionPermission.profilePatch});
    expect(preview.originChanged, isFalse);
    await expectLater(
      installer.installFromGitHubUrl(Uri.parse(release)),
      throwsStateError,
    );
    expect(installed('src/main.js').lengthSync(), 1000);
    expect(kv.get('k'), 1);
    expect(installer.activeExtensions.single.manifest.version, '1.0.0');
    installer.installPreview(
      preview,
      grantedPermissions: preview.addedPermissions,
    );
    expect(installed('src/main.js').lengthSync(), 7);
    expect(kv.get('k'), isNull);
    expect(
      installer.activeExtensions.single.packageSha256,
      sha256.convert(next).toString(),
    );
    expect(
      installed('').parent.listSync().where(
        (e) => p.basename(e.path).startsWith('.install-'),
      ),
      isEmpty,
    );
  });

  test('首次未授权保持禁用，safeMode 重启持久化，卸载可选保留 KV', () async {
    await installer.installFromZipBytes(zip());
    expect(installer.activeExtensions, isEmpty);
    expect(
      () => installer.registry.configure(id, enabled: true),
      throwsFormatException,
    );
    installer.registry.configure(id, enabled: true, grantedPermissions: grants);
    expect(installer.activeExtensions, hasLength(1));
    installer.setSafeMode(true);
    final reopened = ExtensionInstaller(root);
    expect(reopened.activeExtensions, isEmpty);
    reopened.setSafeMode(false);
    expect(reopened.activeExtensions, hasLength(1));
    kv.set('key', 'value');
    reopened.uninstall(id);
    expect(reopened.registry.installed, isEmpty);
    expect(installed('manifest.json').existsSync(), isFalse);
    expect(kv.get('key'), 'value');
    reopened.uninstall(id, purgeKv: true);
    expect(kv.get('key'), isNull);
    expect(() => reopened.uninstall('../bad'), throwsFormatException);
  });

  test('ZIP 文件、单层外包目录、SHA-256、CRC', () async {
    final bytes = zip(prefix: 'demo-1.0/');
    final file = File(p.join(temp.path, 'a.zip'))..writeAsBytesSync(bytes);
    await expectLater(
      installer.installFromZipFile(file, expectedSha256: 'a' * 64),
      throwsFormatException,
    );
    await installer.installFromZipFile(
      file,
      expectedSha256: sha256.convert(bytes).toString().toUpperCase(),
    );
    expect(installed('manifest.json').existsSync(), isTrue);
    bytes[centralOffset(bytes) + 16] ^= 1;
    await expectLater(
      installer.installFromZipBytes(bytes),
      throwsFormatException,
    );
  });
  test('Zip-Slip、混合根、别名、链接、不完整包和数量限制', () async {
    for (final path in [
      '/tmp/a',
      '../x',
      'a/../x',
      r'a\..\b',
      'c:/a',
      'a//x',
      'a/./x',
      'x:ads',
      'CON',
      'Manifest.json',
      'a.',
    ]) {
      await expectLater(
        installer.installFromZipBytes(zip(extra: path)),
        throwsFormatException,
        reason: path,
      );
    }
    for (final bytes in [
      zip(extra: 'link', mode: 0xa1ff),
      zip(missing: true),
      zip(prefix: 'repo/', extra: 'evil'),
      zip(prefix: 'repo/sub/'),
      zip(count: 255),
      Uint8List(10),
    ]) {
      await expectLater(
        installer.installFromZipBytes(bytes),
        throwsFormatException,
      );
    }
    expect(installed('manifest.json').existsSync(), isFalse);
  });
  test('实际解压长度超出伪造声明、包体积和累计解压上限', () async {
    final bytes = zip(size: 1024 * 1024);
    final header = centralOffset(bytes);
    final view = ByteData.sublistView(bytes);
    final second =
        header +
        46 +
        view.getUint16(header + 28, Endian.little) +
        view.getUint16(header + 30, Endian.little) +
        view.getUint16(header + 32, Endian.little);
    view.setUint32(second + 24, 1, Endian.little);
    await expectLater(
      installer.installFromZipBytes(bytes),
      throwsFormatException,
    );
    await expectLater(
      installer.installFromZipBytes(zip(size: maxPackageBytes)),
      throwsFormatException,
    );
    await expectLater(
      installer.installFromZipBytes(Uint8List(maxPackageBytes + 1)),
      throwsFormatException,
    );
  });
  test('商店订阅刷新、校验下载、拒绝索引与包身份或权限不符', () async {
    final bytes = zip();
    final data = store(bytes);
    http.responses[source] = utf8.encode(jsonEncode(data));
    http.responses[release] = bytes;
    final url = Uri.parse(source);
    final index = await installer.fetchStoreIndex(url, subscribe: true);
    await installer.fetchStoreIndex(url);
    expect(installer.registry.sources.single.url, url);
    await installer.installFromStoreEntry(
      index.extensions.single,
      grantedPermissions: grants,
    );
    expect(installer.activeExtensions.single.sourceRef, release);
    installer.registry.removeSource(url);
    expect(installer.registry.sources, isEmpty);
    final entry = data['extensions'].first as Map<String, dynamic>;
    for (final patch in [
      {'id': 'org.other.demo'},
      {'version': '2.0.0'},
      {'permissions': []},
      {'sha256': '1' * 64},
    ]) {
      await expectLater(
        installer.installFromStoreEntry(
          ExtensionStoreEntry.fromJson({...entry, ...patch}),
        ),
        throwsFormatException,
      );
    }
  });
  test('GitHub Release 直链和最新资产，预览后提交无需重新请求', () async {
    const repo = 'https://github.com/example/demo';
    const api = 'https://api.github.com/repos/example/demo/releases/latest';
    http.responses[release] = zip();
    http.responses[api] = utf8.encode(
      jsonEncode({
        'assets': [
          {'browser_download_url': release},
        ],
      }),
    );
    final preview = await installer.installFromGitHubUrl(
      Uri.parse(repo),
      previewOnly: true,
    );
    installer.installPreview(preview, grantedPermissions: grants);
    expect(http.calls, [api, release]);
    expect(
      installer.activeExtensions.single.sourceType,
      ExtensionSourceType.github,
    );
    await installer.installFromGitHubUrl(Uri.parse(release));
    expect(http.calls.last, release);
    http.responses[api] = utf8.encode('{"assets":[]}');
    await expectLater(
      installer.installFromGitHubUrl(Uri.parse(repo)),
      throwsFormatException,
    );
  });
  test('非 HTTPS、冒牌仓库和过大响应在提交前拒绝', () async {
    for (final uri in [
      'http://github.com/example/demo',
      'https://github.com.evil/example/demo',
      'https://github.com/a/b/raw/x.zip',
    ]) {
      await expectLater(
        installer.installFromGitHubUrl(Uri.parse(uri)),
        throwsFormatException,
      );
    }
    await expectLater(
      installer.fetchStoreIndex(Uri.parse('http://localhost/index.json')),
      throwsFormatException,
    );
    expect(http.calls, isEmpty);
    http.responses[source] = Uint8List(2 * 1024 * 1024 + 1);
    await expectLater(
      installer.fetchStoreIndex(Uri.parse(source)),
      throwsFormatException,
    );
  });
}

int centralOffset(Uint8List bytes) =>
    ByteData.sublistView(bytes).getUint32(bytes.length - 6, Endian.little);
