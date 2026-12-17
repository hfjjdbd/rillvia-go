import 'dart:convert';
import 'dart:io';

import 'package:fl_clash/extensions/installer.dart';
import 'package:fl_clash/extensions/kv_store.dart';
import 'package:fl_clash/extensions/manifest.dart';
import 'package:fl_clash/extensions/store_index.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'fixtures.dart';

void main() {
  const grants = [ExtensionPermission.storageKv];
  const other = 'https://github.com/another/demo/releases/download/v1/demo.zip';
  const payload = {
    ...app,
    'settings': [
      {
        'key': 'account',
        'type': 'string',
        'label': 'Account',
        'defaultValue': 'empty',
      },
    ],
  };
  late Directory root;
  late ExtensionInstaller installer;
  late ExtensionKvStore kv;
  late MockHttp http;
  late List<int> bytes;
  setUp(() {
    root = Directory.systemTemp.createTempSync('rillviago-origin-');
    bytes = zip(manifest: payload);
    http = MockHttp();
    http.responses[release] = bytes;
    http.responses[other] = bytes;
    installer = ExtensionInstaller(root, httpClient: http);
    kv = ExtensionKvStore(root, id);
  });
  tearDown(() => root.deleteSync(recursive: true));

  Future<void> github() async {
    await installer.installFromGitHubUrl(
      Uri.parse(release),
      grantedPermissions: grants,
    );
    installer.registry.configure(id, settings: {'account': 'private'});
    kv.set('value', 'old');
  }

  Future<ExtensionStoreEntry> entry({
    String index = source,
    Map<String, dynamic> overrides = const {},
  }) async {
    final data = store(bytes);
    (data['extensions'].first as Map).addAll(overrides);
    http.responses[index] = utf8.encode(jsonEncode(data));
    final result = await installer.fetchStoreIndex(Uri.parse(index));
    http.responses[result.extensions.single.downloadUrl.toString()] = bytes;
    return result.extensions.single;
  }

  test('同版本不同 GitHub 仓库，必须确认、重新授权并手动启用，旧预览失效', () async {
    await github();
    installer = ExtensionInstaller(root, httpClient: http);
    final previous = installer.activeExtensions.single;
    expect(previous.originKey, 'github:example/demo');
    final oldPreview = await installer.installFromGitHubUrl(
      Uri.parse(release),
      previewOnly: true,
    );
    final url = Uri.parse(other);
    final preview = await installer.installFromGitHubUrl(
      url,
      previewOnly: true,
    );
    expect(preview.originChanged, isTrue);
    expect(preview.requiresReconsent, isTrue);
    expect(preview.addedPermissions, grants.toSet());
    expect(preview.oldVersion, preview.manifest.version);
    await expectLater(installer.installFromGitHubUrl(url), throwsStateError);
    await expectLater(
      installer.installFromGitHubUrl(url, grantedPermissions: grants),
      throwsStateError,
    );
    await expectLater(
      installer.installFromGitHubUrl(url, allowOriginChange: true),
      throwsStateError,
    );
    expect(
      () => installer.installPreview(
        preview,
        allowOriginChange: true,
        grantedPermissions: [],
      ),
      throwsStateError,
    );
    expect(kv.get('value'), 'old');
    expect(installer.activeExtensions.single.originKey, previous.originKey);
    final record = installer.installPreview(
      preview,
      allowOriginChange: true,
      grantedPermissions: grants,
    );
    expect(record.enabled, isFalse);
    expect(record.originKey, 'github:another/demo');
    expect(record.settings['account'], 'empty');
    expect(installer.activeExtensions, isEmpty);
    expect(kv.readAll(), isEmpty);
    expect(() => installer.installPreview(oldPreview), throwsStateError);
    installer.registry.configure(id, enabled: true);
    expect(installer.activeExtensions.single.grantedPermissions, grants);
  });

  test('GitHub 大小写与版本路径不改变归属，作者变化需确认', () async {
    await github();
    final url = release
        .replaceFirst('example/demo', 'Example/Demo')
        .replaceFirst('/v1/', '/v2/');
    http.responses[url] = bytes;
    final update = await installer.installFromGitHubUrl(Uri.parse(url));
    expect(update.originChanged, isFalse);
    expect(kv.get('value'), 'old');
    http.responses[url] = zip(manifest: {...payload, 'author': 'other'});
    await expectLater(
      installer.installFromGitHubUrl(Uri.parse(url)),
      throwsStateError,
    );
  });

  test('商店绑定实际索引、下载域名、GitHub 归属、作者和仓库，换源拒绝继承', () async {
    await installer.installFromStoreEntry(
      await entry(),
      grantedPermissions: grants,
    );
    kv.set('value', 'old');
    final same = await entry(
      overrides: {'downloadUrl': release.replaceFirst('/v1/', '/v2/')},
    );
    expect(
      (await installer.installFromStoreEntry(same)).originChanged,
      isFalse,
    );
    for (final different in [
      await entry(index: 'https://another.example/store.json'),
      await entry(index: 'https://example.org/another.json'),
      await entry(
        overrides: {'downloadUrl': 'https://cdn.example.org/demo.zip'},
      ),
      await entry(overrides: {'downloadUrl': other}),
      await entry(overrides: {'author': 'other'}),
      await entry(
        overrides: {'repository': 'https://github.com/example/another'},
      ),
      ExtensionStoreEntry.fromJson(store(bytes)['extensions'].first),
    ]) {
      final preview = await installer.installFromStoreEntry(
        different,
        previewOnly: true,
      );
      expect(preview.originChanged, isTrue);
      expect(preview.requiresReconsent, isTrue);
      await expectLater(
        installer.installFromStoreEntry(different),
        throwsStateError,
      );
      expect(
        installer.activeExtensions.single.sourceRef,
        same.downloadUrl.toString(),
      );
      expect(kv.get('value'), 'old');
    }
    final replacement = await entry(overrides: {'author': 'other'});
    await installer.installFromStoreEntry(
      replacement,
      allowOriginChange: true,
      grantedPermissions: grants,
    );
    expect(kv.readAll(), isEmpty);
    expect(installer.activeExtensions, isEmpty);
  });

  test('商店和包内声明的作者、仓库必须一致', () async {
    final item = await entry();
    for (final patch in [
      {'author': 'other'},
      {'repository': 'https://git.example.org/ex/demo'},
    ]) {
      expect(
        () => item.verify(ExtensionManifest.fromJson({...app, ...patch})),
        throwsFormatException,
      );
    }
  });

  test('同 ID 跨类型、本地目录和 ZIP 均不能自动继承', () async {
    await github();
    final folder = Directory(p.join(root.path, 'local'))..createSync();
    File(
      p.join(folder.path, 'manifest.json'),
    ).writeAsStringSync(jsonEncode(payload));
    File(p.join(folder.path, 'src', 'main.js')).createSync(recursive: true);
    final file = File(p.join(root.path, 'local.zip'))..writeAsBytesSync(bytes);
    await expectLater(
      installer.installFromStoreEntry(await entry()),
      throwsStateError,
    );
    await expectLater(installer.installFromDirectory(folder), throwsStateError);
    await expectLater(installer.installFromZipFile(file), throwsStateError);
    await expectLater(installer.installFromZipBytes(bytes), throwsStateError);
    expect(kv.get('value'), 'old');
    await installer.installFromZipFile(
      file,
      allowOriginChange: true,
      grantedPermissions: grants,
    );
    expect(kv.readAll(), isEmpty);
    expect(installer.activeExtensions, isEmpty);
    await expectLater(installer.installFromZipFile(file), throwsStateError);
    await installer.installFromDirectory(
      folder,
      allowOriginChange: true,
      grantedPermissions: grants,
    );
    await expectLater(installer.installFromDirectory(folder), throwsStateError);
  });

  test('卸载保留 KV 后仅同源可恢复数据，授权仍需重新确认', () async {
    await github();
    installer.uninstall(id);
    installer = ExtensionInstaller(root, httpClient: http);
    await expectLater(
      installer.installFromGitHubUrl(Uri.parse(other)),
      throwsStateError,
    );
    await installer.installFromGitHubUrl(Uri.parse(release));
    expect(installer.activeExtensions, isEmpty);
    expect(kv.get('value'), 'old');
    installer.uninstall(id);
    await installer.installFromGitHubUrl(
      Uri.parse(other),
      allowOriginChange: true,
      grantedPermissions: grants,
    );
    expect(kv.readAll(), isEmpty);
    expect(installer.activeExtensions, isEmpty);
  });

  test('没有归属的旧版记录和孤立 KV 默认不可信', () async {
    await github();
    final file = File(p.join(root.path, 'registry.json'));
    final data = jsonDecode(file.readAsStringSync());
    data['installed'].first.remove('originKey');
    file.writeAsStringSync(jsonEncode(data));
    await expectLater(
      installer.installFromGitHubUrl(Uri.parse(release)),
      throwsStateError,
    );
    file.deleteSync();
    await expectLater(
      installer.installFromGitHubUrl(Uri.parse(release)),
      throwsStateError,
    );
    expect(kv.get('value'), 'old');
  });

  test('注册表提交失败回滚包和 KV', () async {
    await github();
    // 大于注册表限制的合法字符串设置使提交失败，旧包、设置及 KV 均应恢复。
    final preview = await installer.installFromGitHubUrl(
      Uri.parse(other),
      previewOnly: true,
    );
    expect(
      () => installer.installPreview(
        preview,
        allowOriginChange: true,
        grantedPermissions: grants,
        settings: {'account': 'x' * (16 * 1024 * 1024)},
      ),
      throwsFormatException,
    );
    expect(installer.activeExtensions.single.originKey, 'github:example/demo');
    expect(kv.get('value'), 'old');
    expect(
      Directory(
        p.join(root.path, 'packages'),
      ).listSync().map((e) => p.basename(e.path)),
      [id],
    );
  });
}
