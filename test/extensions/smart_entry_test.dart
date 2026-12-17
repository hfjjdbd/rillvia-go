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
import 'package:rust_api/rust_api.dart';

import '../helpers/test_app.dart';
import '../plugins/code_forge/support.dart' show initEditorNative;
import 'fixtures.dart' as fixture;

const id = 'dev.rillvia.go.net-adapt';
const config = <String, dynamic>{
  'proxy-providers': {
    'internal-name': {'type': 'file'},
  },
};

class _Core {
  int epoch = 1;
  final requests = <Json>[];
  Completer<Json>? delayed;
  Future<Json> list(String name, int cursor, int limit) async => {
    'ready': true,
    'generation': 'source-generation',
    'total': 1,
    'nodes': [
      {'key': 'raw-node', 'type': 'Http', 'udp': false},
    ],
  };
  Future<Json> request(CoreMethod m, Json args) async {
    expect(m, CoreMethod.smartEntry);
    requests.add(args);
    if (args['op'] == 'read' && delayed != null) return delayed!.future;
    return {
      'enabled': true,
      'networkEpoch': epoch,
      'ssid': 'never-forward',
      'sources': {
        'internal-name': {
          'ready': 2,
          'total': 4,
          'winners': 3,
          'updated': '2026-01-01T00:00:00Z',
          'host': 'never-forward',
          'ip': 'never-forward',
          'sni': 'never-forward',
          'failures': {'probe_failed': 1, 'never-forward': 99},
        },
      },
    };
  }
}

Future<ExtensionInstaller> install(Directory root) async {
  final i = ExtensionInstaller.forAppData(root);
  final preview = await i.installFromDirectory(
    Directory('extensions/net-adapt').absolute,
    previewOnly: true,
  );
  expect(preview.manifest.version, '1.1.0');
  i.installPreview(preview, grantedPermissions: preview.manifest.permissions);
  return i;
}

Future<void> arm(ExtensionRuntime runtime) async {
  await runtime.applyProfileExtensions(config, profileId: 7);
  final e = runtime.registry.find(id)!;
  final guard = runtime.network;
  await guard.authorize(e, 'master', true);
  await guard.authorize(e, guard.sources(e).single.ref, true);
}

void main() {
  late Directory root;
  late _Core core;
  setUp(() {
    root = Directory.systemTemp.createTempSync('net-adapt-test-');
    core = _Core();
  });
  tearDown(() {
    if (root.parent.absolute.path == Directory.systemTemp.absolute.path &&
        root.path
            .split(Platform.pathSeparator)
            .last
            .startsWith('net-adapt-test-')) {
      root.deleteSync(recursive: true);
    }
  });
  test('网络权限闭集、升级和跨源重新确认', () async {
    final i = await install(root);
    final e = i.registry.find(id)!;
    final raw = e.manifest.toJson();
    for (final list in [
      ['network:smart_entry_dns'],
      ['events:network_change', 'network:other'],
    ]) {
      expect(
        () => ExtensionManifest.fromJson({...raw, 'permissions': list}),
        throwsFormatException,
      );
    }
    final preview = await i.installFromDirectory(
      Directory('extensions/net-adapt').absolute,
      previewOnly: true,
    );
    expect(
      preview.addedPermissions,
      containsAll([
        ExtensionPermission.networkChange,
        ExtensionPermission.smartEntryDns,
      ]),
    );
    expect(() => i.installPreview(preview), throwsStateError);
    final other = await i.installFromZipBytes(
      fixture.zip(
        manifest: {
          ...fixture.app,
          'id': id,
          'permissions': ['network:smart_entry_dns', 'events:network_change'],
        },
      ),
      previewOnly: true,
    );
    expect(other.originChanged, true);
    expect(
      () => i.installPreview(other, allowOriginChange: true),
      throwsStateError,
    );
    expect(
      i
          .installPreview(
            other,
            allowOriginChange: true,
            grantedPermissions: other.manifest.permissions,
          )
          .enabled,
      false,
    );
  });
  test('真实 QuickJS 默认不预热，双开关、模板、健康卡片与切卡撤回', () async {
    await initEditorNative();
    final i = await install(root);
    final c = ExtensionsController(
      i,
      ledgerRpc: core.request,
      providerReader: core.list,
    );
    addTearDown(c.dispose);
    final r = c.runtime;
    await r.applyProfileExtensions(config, profileId: 7);
    await c.refreshCards();
    expect(c.cards[id]!.badgeText, '未启用');
    final e = i.registry.find(id)!;
    await r.network.authorize(e, 'master', true);
    expect(core.requests.where((a) => a['op'] == 'apply'), isEmpty);
    final ref = r.network.sources(e).single.ref;
    await r.network.authorize(e, ref, true);
    final grant = core.requests.last['grants'].single;
    expect(grant['ecs'], false);
    expect(grant['dot'], false);
    expect(await c.runAction(id, 'warm'), contains('已请求预热'));
    expect(core.requests.where((a) => a['op'] == 'refresh'), hasLength(1));
    expect(c.cards[id]!.bars.single.ratio, 0.5);
    expect(c.cards[id]!.table!.rows.single[1], '3');
    final data = jsonEncode(await r.network.health(e));
    for (final raw in [
      'internal-name',
      'raw-node',
      'never-forward',
      'source-generation',
    ]) {
      expect(data, isNot(contains(raw)));
    }
    i.registry.configure(
      id,
      settings: {'allowEcs': true, 'allowDot': true, 'budgetMs': 4500},
    );
    expect(core.requests.last['op'], 'stop');
    await r.applyProfileExtensions(config, profileId: 7);
    await r.network.settled;
    expect(core.requests.last['grants'].single['ecs'], false);
    await r.network.authorize(i.registry.find(id)!, 'ecs', true);
    expect(core.requests.last['grants'].single['ecs'], true);
    expect(core.requests.last['grants'].single['budgetMs'], 4500);
    await r.applyProfileExtensions(config, profileId: 9);
    expect(r.network.granted(e), false);
    expect(core.requests.last['op'], 'poll');
  });
  test('双通道保存失败与重启均拒绝旧授权', () async {
    final i = await install(root);
    ExtensionRuntime runtime() => ExtensionRuntime(
      i.registry,
      ledgerRpc: core.request,
      providerReader: core.list,
    );
    final r = runtime();
    addTearDown(r.dispose);
    await arm(r);
    r.ledger.writePolicy = (_, _, _) => throw const FileSystemException();
    await expectLater(
      r.network.authorize(i.registry.find(id)!, 'master', false),
      throwsStateError,
    );
    expect(core.requests.last['op'], 'stop');
    final next = runtime();
    addTearDown(next.dispose);
    await next.applyProfileExtensions(config, profileId: 7);
    expect(next.ledger.persistenceFault, true);
    expect(next.network.granted(i.registry.find(id)!), false);
  });
  for (final safe in [true, false]) {
    test('延迟健康 RPC 后暂停或停用，JS 零执行 safe=$safe', () async {
      final i = await install(root);
      var calls = 0;
      final r = ExtensionRuntime(
        i.registry,
        ledgerRpc: core.request,
        providerReader: core.list,
        evaluator:
            ({required hook, required script, required contextJson}) async {
              calls++;
              throw StateError('unexpected');
            },
      );
      addTearDown(r.dispose);
      await arm(r);
      core.delayed = Completer();
      final pending = r.renderExtensionCards();
      await Future<void>.delayed(Duration.zero);
      expect(core.requests.last['op'], 'read');
      if (safe) {
        i.setSafeMode(true);
      } else {
        i.registry.configure(id, enabled: false);
      }
      expect(core.requests.last['op'], 'stop');
      core.delayed!.complete({});
      expect(await pending, isEmpty);
      expect(calls, 0);
    });
  }
  testWidgets('网络代次去抖、单飞与事件白名单', (tester) async {
    final i = await install(root);
    final contexts = <Json>[];
    final block = Completer<void>();
    final r = ExtensionRuntime(
      i.registry,
      ledgerRpc: core.request,
      providerReader: core.list,
      evaluator:
          ({required hook, required script, required contextJson}) async {
            contexts.add(jsonDecode(contextJson) as Json);
            await block.future;
            return const ExtensionEvalResult(
              ok: true,
              durationMs: 1,
              logs: [],
              resultJson: '{"done":true,"rebuildProfile":true}',
            );
          },
    );
    try {
      await arm(r);
      for (final epoch in [2, 3, 4]) {
        core.epoch = epoch;
        await r.network.poll();
      }
      await tester.pump(const Duration(milliseconds: 351));
      expect(contexts.single['event'], {
        'reason': 'route_changed',
        'networkEpoch': 4,
      });
      expect(jsonEncode(contexts), isNot(contains('never-forward')));
      expect(contexts.single.containsKey('profileMeta'), false);
      core.epoch = 5;
      await r.network.connectivityChanged();
      expect(core.requests.last['op'], 'connectivity');
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(contexts, hasLength(1));
      expect(r.network.networkEpoch, 5);
      block.complete();
      await tester.pump(const Duration(milliseconds: 1));
      expect(contexts.last['event'], {
        'reason': 'connectivity_changed',
        'networkEpoch': 5,
      });
      expect(contexts, hasLength(2));
      i.setSafeMode(true);
      await tester.pump(const Duration(seconds: 2));
      expect(contexts, hasLength(2));
    } finally {
      r.dispose();
    }
  });
  for (final mode in [ThemeMode.light, ThemeMode.dark]) {
    testWidgets('原生网络健康卡片与来源授权 $mode', (tester) async {
      const size = Size(850, 1150);
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final c = (await tester.runAsync(() async {
        await initEditorNative();
        final i = await install(root);
        final controller = ExtensionsController(
          i,
          ledgerRpc: core.request,
          providerReader: core.list,
        );
        await arm(controller.runtime);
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
      expect(find.byType(LinearProgressIndicator), findsOneWidget);
      await show(const ExtensionsView());
      await tester.tap(find.text('网络自适应（Net Adapt）'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('权限与安全'));
      await tester.pumpAndSettle();
      expect(find.text('启用智能入口 DNS'), findsOneWidget);
      expect(find.text('允许预置地域 ECS'), findsOneWidget);
      expect(find.textContaining('来源 1 ·'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }
}
