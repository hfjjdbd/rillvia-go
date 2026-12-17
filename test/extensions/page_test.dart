import 'dart:convert';
import 'dart:io';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/extensions/installer.dart';
import 'package:fl_clash/extensions/manifest.dart';
import 'package:fl_clash/manager/app_manager.dart';
import 'package:fl_clash/state.dart';
import 'package:fl_clash/providers/app.dart';
import 'package:fl_clash/providers/extensions.dart';
import 'package:fl_clash/providers/state.dart';
import 'package:fl_clash/ui/ui.dart';
import 'package:fl_clash/views/extensions/extensions.dart';
import 'package:fl_clash/views/navigation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/test_app.dart';
import 'fixtures.dart';

final manifest = <String, dynamic>{
  ...app,
  'author': 'SampleAuthor',
  'homepage': 'https://example.org',
  'repository': 'https://github.com/example/demo',
  'permissions': ['storage:kv', 'profile:patch', 'profile:read_meta'],
  'settings': [
    {'key': 'a', 'type': 'boolean', 'label': '自动运行', 'defaultValue': true},
    {
      'key': 'b',
      'type': 'string',
      'label': '名称',
      'defaultValue': 'ABC',
      'section': '基本信息',
      'description': '填写显示名称',
      'placeholder': '例如 测试',
      'required': true,
    },
    {
      'key': 'c',
      'type': 'number',
      'label': '次数',
      'section': '基本信息',
      'min': 1,
      'max': 10,
      'defaultValue': 4,
    },
    {
      'key': 'd',
      'type': 'select',
      'label': '地区',
      'options': ['广州', '深圳'],
      'defaultValue': '广州',
    },
    {
      'key': 'e',
      'type': 'multi_select',
      'label': '标签',
      'options': ['工作', '日常'],
      'defaultValue': ['日常'],
    },
    {
      'key': 'f',
      'type': 'string_list',
      'label': '列表',
      'placeholder': '例如 US',
      'section': '其他',
      'defaultValue': ['示例条目'],
    },
    {
      'key': 'g',
      'type': 'string',
      'label': '令牌',
      'secret': true,
      'section': '其他',
    },
    {
      'key': 'h',
      'type': 'string',
      'label': '备注',
      'multiline': true,
      'section': '其他',
    },
  ],
};

void main() {
  testWidgets('stable 无预览角标，保留应用安全模式警示', (tester) async {
    globalState.appEnv = 'stable';
    for (final safe in [false, true]) {
      await tester.pumpWidget(
        TestApp(
          key: ValueKey(safe),
          overrides: [safeModeProvider.overrideWith((_) => safe)],
          child: const AppEnvManager(child: SizedBox.shrink()),
        ),
      );
      await tester.pumpAndSettle();
      final banners = find.descendant(
        of: find.byType(AppEnvManager),
        matching: find.byType(Banner),
      );
      if (safe) {
        expect(tester.widget<Banner>(banners).message, 'SAFE MODE');
      } else {
        expect(banners, findsNothing);
      }
    }
  });
  test('扩展在移动和桌面工具正上方，日志和抓包开关不影响位置', () {
    for (final logs in [true, false]) {
      for (final capture in [true, false]) {
        for (final mode in [
          NavigationItemMode.desktop,
          NavigationItemMode.mobile,
        ]) {
          final items = navigationItemsForMode(
            navigation.getItems(
              openLogs: logs,
              hasProxies: true,
              capturing: capture,
            ),
            mode,
          );
          final labels = items.map((e) => e.label).toList();
          expect(labels.indexOf(PageLabel.extensions), greaterThanOrEqualTo(0));
          expect(
            labels.indexOf(PageLabel.tools),
            labels.indexOf(PageLabel.extensions) + 1,
          );
          expect(
            shownPageLabelOf(PageLabel.extensions, items),
            PageLabel.extensions,
          );
        }
      }
    }
  });
  for (final mode in [ThemeMode.light, ThemeMode.dark]) {
    testWidgets('必填布尔项无默认值，直接保存为关闭，重置恢复关闭 $mode', (tester) async {
      final definition = ExtensionManifest.fromJson({
        ...app,
        'author': 'SampleAuthor',
        'homepage': 'https://example.org',
        'repository': 'https://github.com/example/demo',
        'settings': [
          {'key': 'flag', 'type': 'boolean', 'label': '开关', 'required': true},
        ],
      });
      await tester.pumpWidget(
        TestApp(
          wrapInProviderScope: true,
          theme: ThemeData(brightness: Brightness.light),
          darkTheme: ThemeData(brightness: Brightness.dark),
          themeMode: mode,
          child: const SizedBox.shrink(key: ValueKey('settings-host')),
        ),
      );
      await tester.pumpAndSettle();
      Future<void> save(
        Map<String, dynamic> initial,
        bool expected, {
        bool reset = false,
      }) async {
        final result = showNestedSheet<Map<String, dynamic>>(
          tester.element(find.byKey(const ValueKey('settings-host'))),
          builder: (_) => ExtensionSettingsPage(definition, initial),
        );
        await tester.pumpAndSettle();
        expect(find.text('开关'), findsOneWidget);
        if (reset) {
          await tester.tap(find.text('重置默认'));
          await tester.pumpAndSettle();
        }
        await tester.tap(find.text('保存'));
        await tester.pumpAndSettle();
        expect(find.byType(ExtensionSettingsPage), findsNothing);
        expect(await result, {'flag': expected});
      }

      await save({}, false);
      await save({'flag': true}, true);
      await save({'flag': true}, false, reset: true);
    });

    testWidgets('扩展空态、已安装、安全模式、设置及确认弹窗 $mode', (tester) async {
      const size = Size(390, 844);
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final temp = Directory.systemTemp.createTempSync('m2-page-');
      addTearDown(() => temp.deleteSync(recursive: true));
      final http = MockHttp();
      final installer = ExtensionInstaller.forAppData(temp, httpClient: http);
      final c = ExtensionsController(installer);
      addTearDown(c.dispose);
      final container = ProviderContainer(
        overrides: [
          extensionsProvider.overrideWith((_) async => c),
          viewSizeProvider.overrideWithBuild((_, _) => size),
        ],
      );
      addTearDown(container.dispose);
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: TestApp(
            theme: ThemeData(brightness: Brightness.light),
            darkTheme: ThemeData(brightness: Brightness.dark),
            themeMode: mode,
            locale: const Locale('zh', 'CN'),
            child: const ExtensionsView(),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.text('暂无扩展'), findsOneWidget);
      expect(
        tester.element(find.byType(NullStatus)).colorScheme.brightness,
        mode == ThemeMode.light ? Brightness.light : Brightness.dark,
      );
      final preview = await installer.installFromZipBytes(
        zip(manifest: manifest, extra: 'README.md'),
        previewOnly: true,
      );
      final context = tester.element(find.byType(ExtensionsView));
      final confirmation = showFloatingDialog<bool>(
        context: context,
        child: ExtensionInstallDialog(preview),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('profile:patch'), findsOneWidget);
      expect(find.textContaining(preview.packageSha256), findsOneWidget);
      expect(installer.registry.installed, isEmpty);
      await tester.tap(find.text('确认授权并安装'));
      await tester.pumpAndSettle();
      expect(await confirmation, true);
      c.change(
        (i) => i.installPreview(
          preview,
          grantedPermissions: preview.manifest.permissions,
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('示例'), findsOneWidget);
      expect(find.textContaining('安全模式'), findsNothing);
      expect(find.byType(Chip), findsNothing);
      expect(find.byKey(const ValueKey('主页')), findsOneWidget);
      expect(find.byKey(const ValueKey('GitHub / 源码')), findsOneWidget);
      Future<void> tap(Finder target) async {
        await tester.tap(target);
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
      }

      Future<void> button(String name) => tap(find.byKey(ValueKey(name)));
      Future<void> search(String query) async {
        await tester.enterText(find.byType(EditableText), query);
        await tester.pumpAndSettle();
      }

      await search('sampleauthor');
      expect(find.text('示例'), findsOneWidget);
      await search('通用');
      expect(find.text('示例'), findsOneWidget);
      await search('missing');
      expect(find.text('示例'), findsNothing);
      await search('');
      await tap(find.text('示例'));
      expect(find.text('x'), findsOneWidget);
      await tap(find.text('权限与安全'));
      expect(find.text('storage:kv'), findsOneWidget);
      expect(find.text('来源信任键 · originKey'), findsOneWidget);
      await tester.drag(find.text('storage:kv'), const Offset(0, -360));
      await tester.pumpAndSettle();
      expect(find.text(preview.packageSha256), findsOneWidget);
      await button('关闭');
      await button('扩展开发指南');
      expect(find.text('最小扩展包'), findsOneWidget);
      await button('关闭');
      await button('通过 URL / 本地安装扩展');
      expect(find.text('导入本地目录'), findsOneWidget);
      expect(find.text('导入 ZIP'), findsOneWidget);
      await button('关闭');
      await button('商店源与安全模式');
      expect(find.text('添加官方示范源'), findsOneWidget);
      await tap(find.text('安全模式'));
      await button('关闭');
      expect(find.textContaining('已暂停全部扩展'), findsOneWidget);
      expect(installer.activeExtensions, isEmpty);
      await tap(find.text('恢复'));
      expect(installer.registry.safeMode, isFalse);
      final index = store(zip());
      const url = 'https://example.org/readme.md';
      const icon = 'https://example.org/icon.svg';
      index['extensions'].single.addAll(<String, dynamic>{
        'id': 'org.example.other',
        'name': '远程示例',
        'readmeUrl': url,
        'iconUrl': icon,
      });
      http.responses[source] = utf8.encode(jsonEncode(index));
      http.responses[url] = utf8.encode(
        '# 远程说明\n## 安装方法\n### 代码\n- 条目\n1. 一\n---\n[项目](https://example.org)\n```\n示例代码\n```',
      );
      http.responses[icon] = utf8.encode(
        '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 16 16"><circle cx="8" cy="8" r="7"/></svg>',
      );
      await c.refresh(Uri.parse(source), subscribe: true);
      await tap(find.text('市场'));
      expect(http.calls, contains(icon));
      expect(http.calls, isNot(contains(url)));
      await search('远程');
      await tap(find.text('远程示例'));
      expect(find.text('远程说明'), findsOneWidget);
      expect(find.text('项目'), findsOneWidget);
      expect(find.text('示例代码'), findsOneWidget);
      expect(find.text('状态与日志'), findsNothing);
      expect(find.text('安装'), findsOneWidget);
      await button('关闭');
      await search('');
      await tap(find.text('已安装'));
      await button('设置');
      expect(find.text('示例 · 设置'), findsOneWidget);
      final saveY = tester.getCenter(find.text('保存')).dy;
      expect(saveY, greaterThan(size.height - 80));
      final scrollable = find
          .descendant(
            of: find.byType(ExtensionSettingsPage),
            matching: find.byType(Scrollable),
          )
          .first;
      Future<void> reveal(String label) async {
        await tester.scrollUntilVisible(
          find.text(label),
          100,
          scrollable: scrollable,
        );
        await tester.pumpAndSettle();
        expect(find.text(label), findsOneWidget);
      }

      Finder input(String key) => find.byKey(ValueKey('input-$key'));
      Future<void> enter(String key, String text) async {
        await tester.ensureVisible(input(key));
        await tester.enterText(input(key), text);
        await tester.pumpAndSettle();
        expect(find.byType(AlertDialog), findsNothing);
      }

      expect(find.text('基本信息'), findsOneWidget);
      expect(find.text('填写显示名称'), findsOneWidget);
      await tap(
        find.descendant(
          of: find.byType(ExtensionSettingsPage),
          matching: find.byType(Switch),
        ),
      );
      await enter('b', '');
      expect(find.text('例如 测试'), findsOneWidget);
      expect(find.text('请输入有效内容'), findsOneWidget);
      await enter('b', '新名称');
      await enter('c', '11');
      expect(find.textContaining('请输入有效数字'), findsOneWidget);
      await tap(find.text('保存'));
      expect(find.byType(ExtensionSettingsPage), findsOneWidget);
      await enter('c', '7');
      expect(find.textContaining('请输入有效数字'), findsNothing);
      await tap(find.text('广州'));
      await tap(find.text('深圳'));
      await reveal('工作');
      await tap(find.text('工作'));
      await reveal('示例条目');
      await tap(find.text('示例条目'));
      expect(find.text('示例条目'), findsNothing);
      expect(find.text('例如 US'), findsOneWidget);
      await enter('f', 'US');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pumpAndSettle();
      expect(find.text('US'), findsOneWidget);
      await enter('f', ' JP ');
      await button('添加列表');
      expect(find.text('JP'), findsOneWidget);
      await reveal('令牌');
      await enter('g', 'abc');
      expect(tester.widget<TextField>(input('g')).obscureText, isTrue);
      await button('显示内容');
      expect(tester.widget<TextField>(input('g')).obscureText, isFalse);
      await button('隐藏内容');
      await reveal('备注');
      expect(tester.widget<TextField>(input('h')).maxLines, 3);
      await enter('h', '一\n二');
      expect(tester.getCenter(find.text('保存')).dy, saveY);
      await tap(find.text('保存'));
      expect(installer.registry.find(id)!.settings, {
        'a': false,
        'b': '新名称',
        'c': 7,
        'd': '深圳',
        'e': ['日常', '工作'],
        'f': ['US', 'JP'],
        'g': 'abc',
        'h': '一\n二',
      });
      expect(tester.takeException(), isNull);
    });
  }
}
