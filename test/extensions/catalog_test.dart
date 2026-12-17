import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:fl_clash/extensions/installer.dart';
import 'package:fl_clash/extensions/kv_store.dart';
import 'package:fl_clash/extensions/runtime.dart';
import 'package:fl_clash/providers/extensions.dart';
import 'package:fl_clash/providers/app.dart';
import 'package:fl_clash/ui/ui.dart';
import 'package:fl_clash/views/extensions/extensions.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rust_api/rust_api.dart';

import '../helpers/test_app.dart';
import 'fixtures.dart';

// 挂起脚本返回值，让界面经真实运行时触发取消和丢弃迟到结果。
class _Controller extends ExtensionsController {
  _Controller(super.installer);
  final pending = Completer<ExtensionEvalResult>();
  @override
  ExtensionRuntime get runtime => _runtime;
  late final _runtime = ExtensionRuntime(
    installer.registry,
    onReport: notifyListeners,
    evaluator: ({required hook, required script, required contextJson}) =>
        pending.future,
  );
}

void main() {
  late Directory root;
  late MockHttp http;
  late ExtensionInstaller installer;
  late _Controller c;

  setUp(() {
    root = Directory.systemTemp.createTempSync('extension-catalog-');
    http = MockHttp();
    installer = ExtensionInstaller.forAppData(root, httpClient: http);
    c = _Controller(installer);
  });

  tearDown(() {
    c.dispose();
    root.deleteSync(recursive: true);
  });

  Future<void> mount(WidgetTester tester) async {
    await tester.pumpWidget(
      TestApp(
        overrides: [
          extensionsProvider.overrideWith((_) async => c),
          viewSizeProvider.overrideWithBuild((_, _) => const Size(800, 600)),
        ],
        locale: const Locale('zh', 'CN'),
        child: const ExtensionsView(),
      ),
    );
    await tester.pumpAndSettle();
  }

  Finder button(String name) => find.byKey(ValueKey(name));
  final header = button('extension-header');
  testWidgets('异源市场详情只读且不能操作已安装授权', (tester) async {
    final p = await installer.installFromZipBytes(
      zip(
        manifest: {
          ...app,
          'permissions': [
            'providers:read_meta',
            'traffic:read_ledger',
            'proxy:select_group',
            'network:smart_entry_dns',
            'events:network_change',
          ],
          'settings': [
            {
              'key': 'backupMember',
              'label': '备用',
              'type': 'string',
              'defaultValue': 'B',
            },
          ],
        },
      ),
      previewOnly: true,
    );
    installer.installPreview(p, grantedPermissions: p.manifest.permissions);
    final installed = installer.registry.find(id)!;
    await c.runtime.applyProfileExtensions({
      'proxy-groups': [
        {'name': 'G', 'type': 'select'},
      ],
    });
    final guard = c.runtime.ledger;
    guard.authorize(installed, 'G', true);
    guard.manual(0, 'G');
    final index = store(zip());
    index['extensions'].single['name'] = '市场版本';
    http.responses[source] = utf8.encode(jsonEncode(index));
    await c.refresh(Uri.parse(source), subscribe: true);
    await mount(tester);
    await tester.tap(find.text('市场'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('市场版本'));
    await tester.pumpAndSettle();
    expect(
      find.descendant(of: header, matching: find.text('切换来源')),
      findsOneWidget,
    );
    expect(find.text('状态与日志'), findsNothing);
    await tester.tap(find.text('权限与安全'));
    await tester.pumpAndSettle();
    expect(find.text('逐组自动切线'), findsNothing);
    expect(find.text('启用智能入口 DNS'), findsNothing);
    expect(find.text('允许预置地域 ECS'), findsNothing);
    expect(find.textContaining('解除锁定'), findsNothing);
    expect(find.textContaining('重置日'), findsNothing);
    expect(guard.granted(installed, 'G'), true);
    expect(guard.locked(0, 'G'), true);
    expect(tester.takeException(), isNull);
  });
  testWidgets('本地同 ID 从市场换源需再次授权，确认清理 KV，同源仅更高版本可更新', (tester) async {
    final preview = await installer.installFromZipBytes(
      zip(),
      previewOnly: true,
    );
    installer.installPreview(
      preview,
      grantedPermissions: preview.manifest.permissions,
    );
    final kv = ExtensionKvStore(installer.registry.root, id)..set('old', true);
    Future<void> offer(String version) async {
      final bytes = zip(manifest: {...app, 'version': version});
      final index = store(bytes);
      index['extensions'].single['version'] = version;
      http.responses[release] = bytes;
      http.responses[source] = utf8.encode(jsonEncode(index));
      await c.refresh(Uri.parse(source), subscribe: true);
      await tester.pumpAndSettle();
    }

    await mount(tester);
    await offer('1.0.0');
    await tester.tap(find.text('市场'));
    await tester.pumpAndSettle();
    await tester.tap(button('切换来源'));
    await tester.pumpAndSettle();
    expect(http.calls, contains(release));
    expect(find.text('确认切换来源'), findsOneWidget);
    expect(find.textContaining('清空旧 KV 和设置'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(kv.readAll(), {'old': true});
    await tester.tap(find.text('示例'));
    await tester.pumpAndSettle();
    await tester.tap(find.descendant(of: header, matching: find.text('切换来源')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('确认授权并安装'));
    await tester.pumpAndSettle();
    expect(kv.readAll(), isEmpty);
    expect(installer.registry.find(id)!.enabled, isFalse);
    expect(
      installer.registry.find(id)!.originKey,
      c.indexes.values.single.extensions.single.originKey,
    );
    await tester.tap(button('关闭'));
    await tester.pumpAndSettle();
    for (final version in ['1.0.0', '1.0.0+build.9', '1.0.0-rc.2', '0.9.9']) {
      await offer(version);
      expect(tester.widget<IconButton>(button('已安装')).onPressed, isNull);
    }
    await offer('1.0.1-rc.2');
    expect(tester.widget<IconButton>(button('更新')).onPressed, isNotNull);
    await tester.tap(find.text('示例'));
    await tester.pumpAndSettle();
    expect(
      find.descendant(of: header, matching: find.text('更新')),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('已安装详情仅三项核心按钮，在状态与日志中确认、运行动作并取消', (tester) async {
    final preview = await installer.installFromZipBytes(
      zip(
        manifest: {
          ...app,
          'homepage': 'https://example.org',
          'repository': 'https://github.com/example/demo',
          'settings': [
            {'key': 'flag', 'label': '开关', 'type': 'boolean'},
          ],
          'actions': [
            {'id': 'clear', 'label': '清空缓存', 'confirmText': '确定清空缓存？'},
            {'id': 'probe', 'label': '立即实测出口'},
          ],
        },
      ),
      previewOnly: true,
    );
    installer.installPreview(
      preview,
      grantedPermissions: preview.manifest.permissions,
    );
    installer.registry.configure(id, enabled: true);
    await mount(tester);
    await tester.tap(find.text('示例'));
    await tester.pumpAndSettle();
    expect(tester.widget<Wrap>(header).children, hasLength(3));
    for (final title in ['停用', '主页', 'GitHub']) {
      expect(
        find.descendant(of: header, matching: find.text(title)),
        findsOneWidget,
      );
    }
    expect(find.text('设置'), findsNothing);
    expect(find.byType(ExtensionActionButtons), findsNothing);
    await tester.tap(find.text('状态与日志'));
    await tester.pumpAndSettle();
    expect(find.byType(ExtensionActionButtons), findsOneWidget);
    expect(find.text('立即实测出口'), findsOneWidget);
    await tester.tap(find.text('清空缓存'));
    await tester.pumpAndSettle();
    expect(find.text('确定清空缓存？'), findsOneWidget);
    expect(c.runtime.runningAction(id), isNull);
    await tester.tap(find.text('确认'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 700));
    await tester.pump();
    expect(c.runtime.runningAction(id), 'clear');
    expect(find.byType(LinearProgressIndicator), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pump();
    expect(c.runtime.cancelling(id), isTrue);
    expect(find.text('取消中…'), findsOneWidget);
    c.pending.complete(
      const ExtensionEvalResult(
        ok: true,
        durationMs: 1,
        logs: [],
        resultJson: '{"done":true}',
      ),
    );
    await tester.pumpAndSettle();
    expect(c.runtime.runningAction(id), isNull);
    expect(c.runtime.records(id).single.logs.last.text, contains('已取消'));
    expect(tester.takeException(), isNull);
  });
}
