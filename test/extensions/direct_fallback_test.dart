import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:fl_clash/core/method.dart';
import 'package:fl_clash/extensions/installer.dart';
import 'package:fl_clash/extensions/manifest.dart';
import 'package:fl_clash/extensions/runtime.dart';
import 'package:fl_clash/extensions/validation.dart';
import 'package:fl_clash/providers/app.dart';
import 'package:fl_clash/providers/extensions.dart';
import 'package:fl_clash/ui/ui.dart';
import 'package:fl_clash/views/dashboard/widgets/extension_cards.dart';
import 'package:fl_clash/views/extensions/extensions.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/test_app.dart';
import '../plugins/code_forge/support.dart' show initEditorNative;
import 'fixtures.dart' as fixture;

const _id = 'dev.rillvia.go.net-adapt';
const _config = <String, dynamic>{
  'proxy-groups': [
    {
      'name': 'Domestic',
      'type': 'select',
      'hidden': false,
      'proxies': ['DIRECT', 'BackupGroup'],
    },
    {
      'name': 'BackupGroup',
      'type': 'fallback',
      'hidden': true,
      'proxies': ['NodeA'],
    },
  ],
  'proxy-providers': {
    'internal-name': {'type': 'file'},
  },
};

class _Core {
  final requests = <(CoreMethod, Json)>[];
  Completer<Json>? delayed;
  String effectiveMode = 'night';
  Future<Json> list(String name, int cursor, int limit) async => {
    'ready': true,
    'generation': 'gen-1',
    'total': 1,
    'nodes': [
      {'key': 'raw-node', 'type': 'Http', 'udp': false},
    ],
  };
  Future<Json> request(CoreMethod m, Json args) async {
    requests.add((m, args));
    if (m == CoreMethod.directFallback) {
      if (args['op'] == 'status' && delayed != null) return delayed!.future;
      if (args['op'] == 'stop') return {'enabled': false};
      return {
        'enabled': true,
        'configuredMode': args['mode'] ?? 'auto',
        'effectiveMode': effectiveMode,
        'networkEpoch': 7,
        'ipv6Connections': 4,
        'ipv4Connections': 2,
        'fallbackConnections': 3,
        'rejectedUnsafe': 1,
        'cacheHits': 9,
        'probeFailures': 0,
        'cacheSize': args['op'] == 'clear_cache' ? 0 : 5,
        'updated': '2026-12-17T03:00:00Z',
        'secretDomain': 'never-forward.example',
      };
    }
    return {'enabled': false, 'networkEpoch': 7, 'sources': const {}};
  }
}

Future<ExtensionInstaller> _install(Directory root) async {
  final i = ExtensionInstaller.forAppData(root);
  final preview = await i.installFromDirectory(
    Directory('extensions/net-adapt').absolute,
    previewOnly: true,
  );
  expect(preview.manifest.version, '1.1.0');
  i.installPreview(preview, grantedPermissions: preview.manifest.permissions);
  return i;
}

Future<void> _armDirect(ExtensionRuntime r) async {
  await r.applyProfileExtensions(_config, profileId: 11);
  final e = r.registry.find(_id)!;
  await r.directFallback.setTargetGroup(e, 'Domestic');
  await r.directFallback.setFallbackGroup(e, 'BackupGroup');
  await r.directFallback.authorize(e, 'master', true);
}

void main() {
  late Directory root;
  late _Core core;
  setUp(() {
    root = Directory.systemTemp.createTempSync('direct-fallback-test-');
    core = _Core();
  });
  tearDown(() {
    if (root.parent.absolute.path == Directory.systemTemp.absolute.path &&
        root.path
            .split(Platform.pathSeparator)
            .last
            .startsWith('direct-fallback-test-')) {
      root.deleteSync(recursive: true);
    }
  });

  test('物理直连权限闭集、字段校验与升级/跨源重新授权', () async {
    final i = await _install(root);
    final e = i.registry.find(_id)!;
    final raw = e.manifest.toJson();
    expect(
      () => ExtensionManifest.fromJson({
        ...raw,
        'settings': [
          {
            'key': 'restrictStart',
            'type': 'string',
            'label': 'bad',
            'defaultValue': '99:99',
          },
        ],
      }),
      throwsFormatException,
    );
    expect(
      () => ExtensionManifest.fromJson({
        ...raw,
        'settings': [
          {
            'key': 'directMode',
            'type': 'select',
            'label': 'bad',
            'options': ['auto', 'evil'],
            'defaultValue': 'auto',
          },
        ],
      }),
      throwsFormatException,
    );
    final preview = await i.installFromDirectory(
      Directory('extensions/net-adapt').absolute,
      previewOnly: true,
    );
    expect(
      preview.addedPermissions,
      contains(ExtensionPermission.directFallback),
    );
    expect(() => i.installPreview(preview), throwsStateError);
    final other = await i.installFromZipBytes(
      fixture.zip(
        manifest: {
          ...fixture.app,
          'id': _id,
          'permissions': ['network:direct_fallback'],
        },
      ),
      previewOnly: true,
    );
    expect(other.originChanged, true);
    expect(
      () => i.installPreview(other, allowOriginChange: true),
      throwsStateError,
    );
    // 用户输入非法起止时刻必须在保存校验阶段被拒绝。
    expect(
      () => e.manifest.validateSettings({'restrictStart': '25:61'}),
      throwsFormatException,
    );
    expect(
      () => e.manifest.validateSettings({'restrictEnd': 'not-a-time'}),
      throwsFormatException,
    );
  });

  test('多扩展隔离：第二扩展无法读取或清空首个活跃扩展的直连会话', () async {
    final i = await _install(root);
    final peer = await i.installFromZipBytes(
      fixture.zip(
        manifest: {
          ...fixture.app,
          'id': 'dev.rillvia.go.peer-direct',
          'name': 'Peer Direct',
          'permissions': ['network:direct_fallback'],
        },
      ),
      previewOnly: true,
    );
    i.installPreview(peer, grantedPermissions: peer.manifest.permissions);
    i.registry.configure('dev.rillvia.go.peer-direct', enabled: true);
    final r = ExtensionRuntime(
      i.registry,
      ledgerRpc: core.request,
      providerReader: core.list,
    );
    addTearDown(r.dispose);
    await _armDirect(r);
    final peerExt = i.registry.find('dev.rillvia.go.peer-direct')!;
    await r.directFallback.setTargetGroup(peerExt, 'Domestic');
    await r.directFallback.setFallbackGroup(peerExt, 'BackupGroup');
    await r.directFallback.authorize(peerExt, 'master', true);
    final beforeClear = core.requests
        .where(
          (x) =>
              x.$1 == CoreMethod.directFallback && x.$2['op'] == 'clear_cache',
        )
        .length;
    final peerStatus = await r.directFallback.status(peerExt, clearCache: true);
    expect(peerStatus['enabled'], false);
    expect(
      core.requests
          .where(
            (x) =>
                x.$1 == CoreMethod.directFallback &&
                x.$2['op'] == 'clear_cache',
          )
          .length,
      beforeClear,
    );
  });

  test('默认关闭零 RPC，宿主授权、手动覆写优先、清空缓存、脱敏卡片与切卡停用', () async {
    await initEditorNative();
    final i = await _install(root);
    final c = ExtensionsController(
      i,
      ledgerRpc: core.request,
      providerReader: core.list,
    );
    addTearDown(c.dispose);
    final r = c.runtime;
    await r.applyProfileExtensions(_config, profileId: 11);
    await c.refreshCards();
    expect(
      core.requests.where((x) => x.$1 == CoreMethod.directFallback),
      isEmpty,
    );
    expect(c.cards[_id]!.badgeText, '未启用');

    final e = i.registry.find(_id)!;
    expect(r.directFallback.targetGroupCandidates, ['Domestic']);
    expect(r.directFallback.fallbackGroupCandidates('Domestic'), [
      'BackupGroup',
    ]);
    await r.directFallback.authorize(e, 'master', true);
    // 未选定目标组与备用组时不启用。
    expect(
      core.requests.where(
        (x) => x.$1 == CoreMethod.directFallback && x.$2['op'] == 'apply',
      ),
      isEmpty,
    );

    await r.directFallback.setTargetGroup(e, 'Domestic');
    await r.directFallback.setFallbackGroup(e, 'BackupGroup');
    final applyCall = core.requests.lastWhere(
      (x) => x.$1 == CoreMethod.directFallback && x.$2['op'] == 'apply',
    );
    expect(applyCall.$2['targetGroup'], 'Domestic');
    expect(applyCall.$2['fallbackGroup'], 'BackupGroup');
    expect(applyCall.$2['mode'], 'auto');
    expect(applyCall.$2['schedule'], {
      'weekdays': [1, 2, 3, 4, 5],
      'startSec': 3600,
      'endSec': 23400,
    });

    // 宿主模式覆写优先于扩展设置。
    await r.directFallback.setOverrideMode(e, 'day');
    expect(core.requests.last.$2['mode'], 'day');

    // 脱敏状态与真实 QuickJS 动作、卡片验证。
    final st = await r.directFallback.status(e);
    expect(jsonEncode(st), isNot(contains('never-forward')));
    expect(await c.runAction(_id, 'clear_direct_cache'), contains('已清空'));
    expect(
      core.requests.where(
        (x) => x.$1 == CoreMethod.directFallback && x.$2['op'] == 'clear_cache',
      ),
      hasLength(1),
    );
    expect(c.cards[_id]!.metrics, isNotEmpty);
    expect(c.cards[_id]!.metrics.first.value, contains('宿主覆写'));

    // 切卡立即撤销授权并停止 Core 挂载。
    await r.applyProfileExtensions(_config, profileId: 12);
    expect(r.directFallback.granted(e), false);
    expect(
      core.requests
          .lastWhere((x) => x.$1 == CoreMethod.directFallback)
          .$2['op'],
      'stop',
    );
  });

  test('持久化故障保护与延迟 RPC 安全模式/停用零 JS 执行', () async {
    final i = await _install(root);
    final r = ExtensionRuntime(
      i.registry,
      ledgerRpc: core.request,
      providerReader: core.list,
    );
    addTearDown(r.dispose);
    await _armDirect(r);
    r.ledger.writePolicy = (_, _, _) => throw const FileSystemException();
    await expectLater(
      r.directFallback.authorize(i.registry.find(_id)!, 'master', false),
      throwsStateError,
    );
    expect(
      core.requests
          .lastWhere((x) => x.$1 == CoreMethod.directFallback)
          .$2['op'],
      'stop',
    );
    final next = ExtensionRuntime(
      i.registry,
      ledgerRpc: core.request,
      providerReader: core.list,
    );
    addTearDown(next.dispose);
    await next.applyProfileExtensions(_config, profileId: 11);
    expect(next.ledger.persistenceFault, true);
    expect(next.directFallback.granted(i.registry.find(_id)!), false);

    // 延迟 RPC 期间开启安全模式 -> JS evaluator 0 次调用。
    for (final safe in [true, false]) {
      final dir = Directory.systemTemp.createTempSync('df-safe-');
      addTearDown(() => dir.deleteSync(recursive: true));
      final inst = await _install(dir);
      var calls = 0;
      final c2 = _Core();
      final rt = ExtensionRuntime(
        inst.registry,
        ledgerRpc: c2.request,
        providerReader: c2.list,
        evaluator:
            ({required hook, required script, required contextJson}) async {
              calls++;
              throw StateError('unexpected');
            },
      );
      addTearDown(rt.dispose);
      await _armDirect(rt);
      c2.delayed = Completer();
      final pending = rt.renderExtensionCards();
      await Future<void>.delayed(Duration.zero);
      if (safe) {
        inst.setSafeMode(true);
      } else {
        inst.registry.configure(_id, enabled: false);
      }
      c2.delayed!.complete({'enabled': true});
      expect(await pending, isEmpty);
      expect(calls, 0);
    }
  });

  for (final mode in [ThemeMode.light, ThemeMode.dark]) {
    testWidgets('原生物理直连回退权限页与仪表盘卡片 $mode', (tester) async {
      const size = Size(850, 1150);
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final c = (await tester.runAsync(() async {
        await initEditorNative();
        final i = await _install(root);
        final controller = ExtensionsController(
          i,
          ledgerRpc: core.request,
          providerReader: core.list,
        );
        await _armDirect(controller.runtime);
        await controller.refreshCards();
        return controller;
      }))!;
      addTearDown(c.dispose);
      Future<void> show(Widget child) async {
        await tester.pumpWidget(
          TestApp(
            overrides: [
              extensionsProvider.overrideWith((_) async => c),
              viewSizeProvider.overrideWithBuild((_, _) => size),
            ],
            theme: ThemeData(brightness: Brightness.light),
            darkTheme: ThemeData(brightness: Brightness.dark),
            themeMode: mode,
            locale: const Locale('zh', 'CN'),
            child: child,
          ),
        );
        await tester.pumpAndSettle();
      }

      await show(const ExtensionCards(gap: 12));
      expect(find.textContaining('直连回退'), findsOneWidget);
      await show(const ExtensionsView());
      await tester.tap(find.text('网络自适应（Net Adapt）'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('权限与安全'));
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(
        find.text('跟随扩展'),
        200,
        scrollable: find.byType(Scrollable).last,
      );
      expect(find.text('启用物理直连回退'), findsOneWidget);
      expect(find.text('目标选择组'), findsOneWidget);
      expect(find.text('备用策略组'), findsOneWidget);
      expect(find.text('跟随扩展'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }
}
