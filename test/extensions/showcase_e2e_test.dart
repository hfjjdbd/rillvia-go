import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:fl_clash/extensions/installer.dart';
import 'package:fl_clash/core/method.dart';
import 'package:fl_clash/extensions/kv_store.dart';
import 'package:fl_clash/extensions/runtime.dart';
import 'package:fl_clash/providers/app.dart';
import 'package:fl_clash/providers/extensions.dart';
import 'package:fl_clash/ui/ui.dart';
import 'package:fl_clash/views/dashboard/widgets/extension_cards.dart';
import 'package:fl_clash/views/extensions/extensions.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/test_app.dart';
import 'fixtures.dart' as fixture;
import '../plugins/code_forge/support.dart' show initEditorNative, settle;

const ai = 'dev.rillvia.go.ai-guard';
const filter = 'dev.rillvia.go.egress-filter';
const nodes = ['A', 'B', 'C', 'D', 'E', 'F', 'Skip'];
final config = <String, dynamic>{
  'proxies': [
    for (final n in nodes) {'name': n, 'type': 'ss'},
  ],
  'proxy-groups': [
    {'name': 'Proxy', 'type': 'select', 'proxies': nodes},
  ],
  'rules': ['DOMAIN-SUFFIX,openai.com,DIRECT', 'MATCH,Proxy'],
};

final externalConfig = <String, dynamic>{
  ...config,
  'proxy-providers': {
    'source-left': {'type': 'file'},
    'source-right': {'type': 'http'},
  },
};

class _Core {
  String generation = 'before';
  final calls = <String>[];
  Future<Map<String, dynamic>> list(String name, int cursor, int limit) async =>
      {
        'ready': true,
        'generation': generation,
        'total': 2,
        'nextCursor': cursor == 0 ? 1 : null,
        'nodes': [
          {
            'key': cursor == 0 ? 'shared.node' : 'other.*',
            'type': 'Trojan',
            'udp': true,
          },
        ],
      };
  Completer<Map<String, dynamic>>? pending;
  String? current;
  int cancels = 0, seq = 0;
  bool hold = false, paused = false, expired = false;
  late List<Map<String, dynamic>> rows;
  late Map<String, dynamic> plan;
  Future<Map<String, dynamic>> batch(Map<String, dynamic> args) async {
    final op = args['op'];
    if (expired && op == 'snapshot') {
      throw const CoreMethodException(
        code: 'job_expired',
        message: 'job expired',
      );
    }
    if (op == 'cancel') {
      paused = false;
      if (current == args['jobRef'] && pending != null) {
        cancels++;
        pending = null;
      }
      return {};
    }
    if (op == 'start') {
      paused = false;
      current = args['jobRef'];
      plan = args;
      seq = 0;
      final targets = (args['targets'] as List).cast<Map<String, dynamic>>();
      calls.addAll(
        targets
            .map((t) => t['providerName'] ?? 'inline')
            .cast<String>()
            .toSet(),
      );
      rows = [for (final t in targets) fixtureRow(t, args)];
    }
    if (op == 'pause') paused = true;
    if (op == 'resume') {
      paused = false;
      hold = false;
    }
    final state = paused
        ? 'paused'
        : op == 'resume'
        ? 'completed'
        : hold || pending != null
        ? 'scanning'
        : 'completed';
    final count = state == 'completed'
        ? rows.length
        : state == 'paused'
        ? 1
        : 0;
    return {
      'state': state,
      'seq': op == 'snapshot' ? seq : ++seq,
      'jobRef': current,
      'networkEpoch': 3,
      'total': rows.length,
      'completed': count,
      'passed': count,
      'unstable': 0,
      'failed': 0,
      'rows': rows.take(count).toList(),
    };
  }

  Map<String, dynamic> fixtureRow(
    Map<String, dynamic> t,
    Map<String, dynamic> args,
  ) {
    final name = t['proxyName'];
    return {
      'nodeRef': t['nodeRef'],
      'ok': true,
      'stable': true,
      'countryCode': name == 'C' ? 'JP' : 'US',
      'region': name == 'D' ? 'Nevada' : 'California',
      'city': name == 'E' ? 'Oakland' : 'San Jose',
      'connect204Ms': name == 'F'
          ? 3000
          : name == 'A'
          ? 70
          : name == 'shared.node'
          ? 60
          : 30,
      'geoMs': 30,
      'tlsMs': 12,
      'reasonCode': 'ok',
      'services': [
        for (final id in args['services'])
          {'serviceId': id, 'status': 'ok', 'reasonCode': 'available'},
      ],
      'quality': {
        'type': args['quality'] == true
            ? (name == 'A' ? 'hosting' : 'residential')
            : 'unknown',
        'risk': 'low',
      },
      'private': 'must be stripped',
    };
  }
}

Future<void> acceptReport(
  ExtensionsController c,
  Map<String, dynamic> profile, {
  int profileId = 0,
  Map<String, dynamic>? intent,
}) async {
  final r = c.runtime;
  await r.applyReport(
    filter,
    () async {
      final result = await r.applyProfileExtensions(
        profile,
        profileId: profileId,
      );
      return result.reports.every((s) => s.error == null);
    },
    report: r.latest(filter),
    intent: intent ?? c.installer.registry.find(filter)!.settings,
  );
}

Future<ExtensionsController> _install(Directory dir, _Core core) async {
  await initEditorNative();
  final i = ExtensionInstaller.forAppData(dir);
  for (final name in ['ai-guard', 'egress-filter']) {
    final preview = await i.installFromDirectory(
      Directory('extensions/$name').absolute,
      previewOnly: true,
    );
    i.installPreview(preview, grantedPermissions: preview.manifest.permissions);
  }
  i.registry.configure(
    filter,
    settings: {
      'countries': ['us'],
      'regions': ['LIF'],
      'cities': ['jose'],
      'excludeKeywords': ['SKIP'],
    },
  );
  expect(i.registry.find(filter)!.manifest.version, '1.2.0');
  expect(i.registry.find(ai)!.manifest.version, '1.0.0');
  return ExtensionsController(i, providerReader: core.list, batch: core.batch);
}

const quota = 'dev.rillvia.go.quota-guard';

class _Meter {
  int used = 10, switches = 0, period = 1;
  int? right;
  bool complete = true;
  Future<Map<String, dynamic>> rpc(
    CoreMethod method,
    Map<String, dynamic> args,
  ) async {
    if (method == CoreMethod.extensionSelect) {
      expect(args['memberName'], 'B');
      expect(args['groupName'], 'Proxy');
      switches++;
      return {'status': 'switched'};
    }
    return {
      'upload':
          (args['providerName'] == 'source-right' ? right ?? used : used) *
          1073741824,
      'download': 0,
      'periodStart': period,
      'periodEnd': period + 1,
      'resetDay': 1,
      'complete': complete,
      'ticket': 't',
      'routeVersion': 4,
      'selected': 'A',
      'remote': {
        'upload': 3 * 1073741824,
        'download': 0,
        'total': 0,
        'expire': 0,
      },
    };
  }

  Future<ExtensionsController> install(Directory root) async {
    await initEditorNative();
    final i = ExtensionInstaller.forAppData(root);
    final p = await i.installFromDirectory(
      Directory('extensions/quota-guard').absolute,
      previewOnly: true,
    );
    i.installPreview(p, grantedPermissions: p.manifest.permissions);
    expect(p.manifest.version, '1.0.0');
    i.registry.configure(
      quota,
      settings: {
        'enableAutoSwitch': true,
        'targetGroup': 'Proxy',
        'backupMember': 'B',
      },
    );
    final c = ExtensionsController(
      i,
      ledgerRpc: rpc,
      providerReader: _Core().list,
    );
    await c.runtime.applyProfileExtensions(externalConfig);
    await c.refreshCards();
    return c;
  }
}

void main() {
  test('1.3 来源错峰越线只处理本次越界，提醒去重跨重启', () async {
    final root = Directory.systemTemp.createTempSync('staggered-');
    addTearDown(() => root.deleteSync(recursive: true));
    final meter = _Meter()..right = 5;
    final c = await meter.install(root);
    addTearDown(c.dispose);
    final alerts = <String>[];
    c.runtime.ledger.authorize(
      c.installer.registry.find(quota)!,
      'Proxy',
      true,
    );
    meter.used = 99;
    await c.runtime.ledger.checkTriggers(remind: alerts.add);
    expect(alerts.single, contains('已切新连接'));
    final next = ExtensionsController(
      c.installer,
      ledgerRpc: meter.rpc,
      providerReader: _Core().list,
    );
    addTearDown(next.dispose);
    await next.runtime.applyProfileExtensions(externalConfig);
    await next.runtime.ledger.checkTriggers(remind: alerts.add);
    expect(alerts, hasLength(1));
    meter.right = 80;
    await next.runtime.ledger.checkTriggers(remind: alerts.add);
    expect(alerts.last, contains('预警'));
    expect(meter.switches, 1);
  });
  test('1.3 真实 QuickJS 计量、80/95 单次提醒、授权、冷却、手动锁与缺口', () async {
    final root = Directory.systemTemp.createTempSync('quota-');
    addTearDown(() => root.deleteSync(recursive: true));
    final meter = _Meter();
    final c = await meter.install(root);
    addTearDown(c.dispose);
    final guard = c.runtime.ledger;
    final card = c.cards[quota]!;
    expect(card.bars.first.ratio, 0.1);
    expect(card.table!.rows.first[2], '3.00 GiB');
    final alerts = <String>[];
    Future<void> tick() => guard.checkTriggers(remind: alerts.add);
    await tick();
    expect(alerts, isEmpty);
    meter.used = 80;
    await Future.wait([tick(), tick()]);
    await tick();
    expect(alerts, hasLength(1));
    expect(alerts.single, contains('预警'));
    meter.used = 95;
    await tick();
    await tick();
    expect(alerts, hasLength(2));
    expect(alerts.last, contains('仅提醒'));
    expect(meter.switches, 0);
    guard.authorize(c.installer.registry.find(quota)!, 'Proxy', true);
    Future<String> apply() => c.runAction(quota, 'apply_switch_now');
    expect(await apply(), contains('已切新连接'));
    expect(await apply(), contains('冷却'));
    guard.manual(0, 'Proxy');
    expect(await apply(), contains('手动锁定'));
    guard.manual(0, 'Proxy', locked: false);
    meter.complete = false;
    expect(await apply(), contains('账本不完整'));
    expect(meter.switches, 1);
    await c.runAction(quota, 'reset_alerts');
    await tick();
    expect(alerts, hasLength(3));
    meter.period++;
    await tick();
    expect(alerts, hasLength(4));
    c.installer.setSafeMode(true);
    meter.period++;
    await tick();
    expect(alerts, hasLength(4));
  });
  for (final mode in [ThemeMode.light, ThemeMode.dark]) {
    testWidgets('配额进度与逐组开关 $mode', (tester) async {
      const size = Size(800, 1100);
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final root = Directory.systemTemp.createTempSync('quota-ui-');
      addTearDown(() => root.deleteSync(recursive: true));
      final c = (await tester.runAsync(() => _Meter().install(root)))!;
      addTearDown(c.dispose);
      final container = ProviderContainer(
        overrides: [
          extensionsProvider.overrideWith((_) async => c),
          viewSizeProvider.overrideWithBuild((_, _) => size),
        ],
      );
      addTearDown(container.dispose);
      Future<void> show(Widget child) async {
        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: TestApp(
              theme: ThemeData(brightness: Brightness.light),
              darkTheme: ThemeData(brightness: Brightness.dark),
              themeMode: mode,
              locale: const Locale('zh', 'CN'),
              child: child,
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
      }

      await show(const ExtensionCards(gap: 12));
      expect(find.byType(LinearProgressIndicator), findsNWidgets(2));
      expect(
        tester.element(find.text('月度配额守卫')).colorScheme.brightness,
        mode == ThemeMode.light ? Brightness.light : Brightness.dark,
      );
      await show(const ExtensionsView());
      await tester.tap(find.text('月度配额守卫'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('状态与日志'));
      await tester.pumpAndSettle();
      expect(find.byType(LinearProgressIndicator), findsNWidgets(2));
      await tester.tap(find.text('权限与安全'));
      await tester.pumpAndSettle();
      final toggle = find.byWidgetPredicate(
        (w) => w is Switch && w.semanticLabel == '授权 Proxy',
      );
      await tester.ensureVisible(toggle);
      await tester.pumpAndSettle();
      expect(tester.widget<Switch>(toggle).value, false);
      await tester.tap(toggle);
      await tester.pumpAndSettle();
      expect(tester.widget<Switch>(toggle).value, true);
      c.runtime.ledger.manual(0, 'Proxy');
      await tester.pumpAndSettle();
      final unlock = find.text('解除锁定 · Proxy');
      await tester.ensureVisible(unlock);
      await tester.pumpAndSettle();
      await tester.tap(unlock);
      await tester.pumpAndSettle();
      expect(c.runtime.ledger.locked(0, 'Proxy'), false);
      expect(tester.takeException(), isNull);
    });
  }

  test('1.2 真实 QuickJS 批量三阶段、暂停续跑、复筛应用、失败还原与回滚', () async {
    final root = Directory.systemTemp.createTempSync('batch-');
    addTearDown(() => root.deleteSync(recursive: true));
    final core = _Core()..hold = true;
    final c = await _install(root, core);
    addTearDown(c.dispose);
    final r = c.runtime;
    c.installer.registry.configure(
      filter,
      settings: {
        'probeRounds': 3,
        'enableIpQuality': true,
        'checkServices': ['chatgpt', 'claude'],
      },
    );
    await r.applyProfileExtensions(config);
    final future = c.runAction(filter, 'probe_now');
    while (r.job(filter)?.started != true) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(core.plan['services'], ['chatgpt', 'claude']);
    expect(core.plan['rounds'], 3);
    await expectLater(c.runAction(filter, 'probe_now'), throwsFormatException);
    r.acceptFrame({'jobRef': core.current, 'seq': 3, 'state': 'completed'});
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(r.progress(filter)?.completed, 0);
    await r.applyProfileExtensions(config);
    expect(r.runningAction(filter), 'probe_now');
    await r.job(filter)!.pause();
    final checkpoint = r.reports(filter).checkpoint;
    expect(jsonDecode(checkpoint.readAsStringSync())['pending'], hasLength(6));
    expect(r.progress(filter)?.completed, 1);
    final disk = checkpoint.readAsStringSync();
    await r.applyProfileExtensions(config);
    expect(checkpoint.readAsStringSync(), disk);
    expect(r.job(filter)!.phase, ProbePhase.paused);
    checkpoint.writeAsStringSync(
      jsonEncode(jsonDecode(disk)..['templateVersion'] = 0),
    );
    await expectLater(r.resumeJob(filter), throwsFormatException);
    checkpoint.writeAsStringSync(disk);
    r.acceptFrame({'jobRef': core.current, 'seq': 1});
    await r.resumeJob(filter);
    await future;
    expect(checkpoint.existsSync(), false);
    final report = r.latest(filter)!;
    expect(jsonEncode(report), isNot(contains('must be stripped')));
    expect(r.receipt(filter)!['patchApplied'], false);
    final intent = {
      'countries': ['US'],
      'regions': ['California'],
      'cities': ['San Jose'],
      'excludeHosting': true,
      'requiredServices': ['chatgpt', 'claude'],
      'fastestN': 1,
    };
    await acceptReport(c, config, intent: intent);
    final receipt = r.reports(filter).applied;
    expect(r.canRollback(receipt), false);
    await expectLater(
      r.applyReport(filter, () async => fail('不得提交空选集'), rollback: true),
      throwsFormatException,
    );
    expect(r.reports(filter).applied, receipt);
    expect(receipt['current']['inline'], [1]);
    await acceptReport(c, config, intent: {...intent, 'fastestN': 2});
    Future<bool> rebuild() async {
      await r.applyProfileExtensions(config);
      return true;
    }

    await r.applyReport(filter, rebuild, rollback: true);
    expect(r.reports(filter).applied['current']['inline'], [1]);
    var attempts = 0;
    await expectLater(
      r.applyReport(
        filter,
        () async {
          attempts++;
          if (attempts == 1) {
            r.rejectBuild(null);
            return false;
          }
          return rebuild();
        },
        report: report,
        intent: {},
      ),
      throwsFormatException,
    );
    expect(attempts, 2);
    expect(r.reports(filter).applied['current']['inline'], [1]);
    expect(r.receipt(filter)!['patchApplied'], true);
    expect(core.calls, hasLength(1));
  });
  test('已过期的暂停任务释放占位并可直接重测', () async {
    final root = Directory.systemTemp.createTempSync('expired-');
    addTearDown(() => root.deleteSync(recursive: true));
    final core = _Core()..hold = true;
    final c = await _install(root, core);
    addTearDown(c.dispose);
    final r = c.runtime;
    await r.applyProfileExtensions(config);
    final scan = expectLater(
      c.runAction(filter, 'probe_now'),
      throwsA(anyOf(isA<StateError>(), isA<FormatException>())),
    );
    while (r.job(filter)?.started != true) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    await r.job(filter)!.pause();
    core.expired = true;
    await expectLater(r.resumeJob(filter), throwsStateError);
    expect(r.runningAction(filter), isNull);
    expect(r.reports(filter).checkpoint.existsSync(), false);
    core.expired = false;
    core.hold = false;
    await c.runAction(filter, 'probe_now');
    await scan;
    expect(r.latest(filter), isNotNull);
  });
  test('内联组不得覆盖普通主组，预览和脚本均拦截', () async {
    final root = Directory.systemTemp.createTempSync('collision-');
    addTearDown(() => root.deleteSync(recursive: true));
    final c = await _install(root, _Core());
    addTearDown(c.dispose);
    final r = c.runtime;
    await r.applyProfileExtensions(config);
    await c.runAction(filter, 'probe_now');
    await acceptReport(c, config);
    final collision = {
      ...config,
      'proxy-groups': [
        {
          'name': 'Egress Filtered',
          'type': 'select',
          'proxies': ['C'],
        },
      ],
    };
    final built = await r.applyProfileExtensions(collision);
    expect(built.warnings.join(), contains('同名策略组冲突'));
    expect(built.config['proxy-groups'], collision['proxy-groups']);
    expect(
      r.groupConflict(c.installer.registry.find(filter)!, r.latest(filter)!),
      true,
    );
    await expectLater(acceptReport(c, collision), throwsFormatException);
  });
  test('来源不可用且恢复仅返回基础配置时不得误报恢复成功', () async {
    final root = Directory.systemTemp.createTempSync('restore-');
    addTearDown(() => root.deleteSync(recursive: true));
    final core = _Core();
    final c = await _install(root, core);
    addTearDown(c.dispose);
    final r = c.runtime;
    await r.applyProfileExtensions(externalConfig);
    await c.runAction(filter, 'probe_now');
    await acceptReport(c, externalConfig);
    final saved = r.reports(filter).applied;
    final before = r.activeBuild!;
    var directRestores = 0;
    await expectLater(
      r.applyReport(
        filter,
        () async {
          // 丢失新候选应答后重新枚举会得到空来源。恢复须走已验证快照。
          r.rejectBuild(null);
          core.generation = 'changed';
          r.restoreVerified = () async {
            directRestores++;
            r.setAppliedBuild(before);
            return true;
          };
          return false;
        },
        report: r.latest(filter),
        intent: {'fastestN': 1},
      ),
      throwsFormatException,
    );
    expect(directRestores, 1);
    expect(r.receipt(filter)!['patchApplied'], true);
    expect(r.activeBuild!.managed, before.managed);
    core.generation = 'before';
    var attempts = 0;
    await expectLater(
      r.applyReport(
        filter,
        () async {
          if (++attempts == 1) {
            r.rejectBuild(null);
            return false;
          }
          core.generation = 'changed';
          await r.applyProfileExtensions(externalConfig);
          return true;
        },
        report: r.latest(filter),
        intent: {'fastestN': 1},
      ),
      throwsStateError,
    );
    expect(attempts, 2);
    expect(r.receipt(filter)!['applied'], false);
    expect(r.reports(filter).applied, saved);
  });
  testWidgets('自定义动作断点跨运行态恢复，含保密设置的工作台与回执不复制设置', (tester) async {
    final dir = Directory.systemTemp.createTempSync('custom-resume-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final controller = (await tester.runAsync(() async {
      await initEditorNative();
      final manifest =
          jsonDecode(
                File(
                  'extensions/egress-filter/manifest.json',
                ).readAsStringSync(),
              )
              as Map<String, dynamic>;
      manifest.remove('readme');
      manifest['entry'] = 'src/main.js';
      manifest['actions'] = [
        {'id': 'scan_custom', 'label': '自定义实测', 'confirmText': '确认自定义实测？'},
      ];
      manifest['settings'].addAll([
        {
          'key': 'keep',
          'label': '自定义密文',
          'type': 'string',
          'defaultValue': 'private-marker',
          'secret': true,
        },
        {
          'key': 'unrelated',
          'label': '无关设置',
          'type': 'string',
          'defaultValue': 'unrelated-marker',
        },
      ]);
      final installer = ExtensionInstaller.forAppData(dir);
      final script = File(
        'extensions/egress-filter/dist/index.js',
      ).readAsStringSync().replaceAll('probe_now', 'scan_custom');
      final preview = await installer.installFromZipBytes(
        fixture.zip(manifest: manifest, script: script),
        previewOnly: true,
      );
      installer.installPreview(
        preview,
        grantedPermissions: preview.manifest.permissions,
      );
      final core = _Core()..hold = true;
      final first = ExtensionRuntime(installer.registry, batch: core.batch);
      await first.applyProfileExtensions(config);
      final scan = first.runAction(filter, 'scan_custom');
      while (first.job(filter)?.started != true) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      await first.job(filter)!.pause();
      final file = first.reports(filter).checkpoint;
      final disk = file.readAsStringSync();
      expect(jsonDecode(disk)['actionId'], 'scan_custom');
      expect(jsonDecode(disk)['planDigest'], hasLength(64));
      await first.cancelAction(filter);
      await scan;
      // 重建宿主，模拟仍持有已暂停任务的独立内核。
      core.paused = true;
      file.writeAsStringSync(disk);
      final c = ExtensionsController(installer, batch: core.batch);
      await c.runtime.applyProfileExtensions(config);
      final e = installer.registry.find(filter)!;
      final action = c.runtime.resumableAction(e.manifest)!;
      expect(action.id, 'scan_custom');
      expect(action.confirmText, isNotNull);
      await c.runAction(filter, action.id, restore: true);
      await acceptReport(c, config);
      final stored = jsonEncode([
        disk,
        c.runtime.latest(filter),
        c.runtime.reports(filter).applied,
      ]);
      expect(stored, isNot(contains('private-marker')));
      expect(stored, isNot(contains('unrelated-marker')));
      expect(core.calls, hasLength(1));
      return c;
    }))!;
    addTearDown(controller.dispose);
    await tester.pumpWidget(
      TestApp(
        child: ReportWorkbench(
          controller,
          controller.installer.registry.find(filter)!,
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('国家 / 地区'), findsOneWidget);
    expect(find.textContaining('private-marker'), findsNothing);
    expect(tester.takeException(), isNull);
  });
  test('拒绝跨来源续跑，取消后忽略迟到事件且不写入报告', () async {
    final root = Directory.systemTemp.createTempSync('batch-generation-');
    addTearDown(() => root.deleteSync(recursive: true));
    final core = _Core()..hold = true;
    final controller = await _install(root, core);
    addTearDown(controller.dispose);
    final r = controller.runtime;
    await r.applyProfileExtensions(externalConfig);
    final scan = controller.runAction(filter, 'probe_now');
    while (r.job(filter)?.started != true) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    await r.job(filter)!.pause();
    core.generation = 'updated';
    await expectLater(r.resumeJob(filter), throwsFormatException);
    await r.cancelAction(filter);
    expect(await scan, '已取消');
    r.acceptFrame({'jobRef': core.current, 'seq': 5, 'state': 'completed'});
    expect(r.reports(filter).history(), isEmpty);
    expect(r.latest(filter), isNull);
  });
  test('真实沙盒拒绝越权、未知原语、超额状态、超过八步和非原子写入', () async {
    await initEditorNative();
    final dir = Directory.systemTemp.createTempSync('rillvia-action-limits-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final i = ExtensionInstaller.forAppData(dir);
    final pkg = dir.createTempSync('pkg-');
    const actions = ['write', 'probe', 'unknown', 'large', 'mixed', 'quota'];
    for (final access in [0, 1, 2]) {
      final allow = access > 0;
      final id = 'org.example.test-$access';
      File('${pkg.path}/manifest.json').writeAsStringSync(
        jsonEncode({
          'name': 'Test',
          'version': '1.0.0',
          'entry': 'main.js',
          'apiVersion': '1',
          'id': id,
          'description': 'Test',
          'permissions': allow
              ? [
                  'storage:kv',
                  'core:probe_egress',
                  if (access == 2) 'profile:read_meta',
                ]
              : [],
          'actions': [
            for (final a in actions) {'id': a, 'label': a},
          ],
        }),
      );
      File('${pkg.path}/main.js').writeAsStringSync(r'''
        function onAction(ctx) {
          if (!Object.isFrozen(ctx)) throw Error("context");
          if (ctx.actionId==="write") return {done:true,kvDeletes:[]};
          if (ctx.actionId==="mixed") return {done:true,call:{},kvDeletes:["old"]};
          if (ctx.actionId==="quota") return {done:true,kvDeletes:["old"],kvUpdates:{x:"a".repeat(2097152)}};
          return {done:false,state:ctx.actionId==="large"?"x".repeat(262145):null,
            call:{primitive:ctx.actionId==="unknown"?"other":"core.probeEgress",args:{nodeNames:["A"]}}};
        }
      ''');
      final preview = await i.installFromDirectory(pkg, previewOnly: true);
      i.installPreview(
        preview,
        grantedPermissions: preview.manifest.permissions,
      );
      int calls = 0;
      final runtime = ExtensionRuntime(
        i.registry,
        cancelProbe: (_) async => true,
        probe:
            ({
              required requestId,
              required nodeNames,
              required concurrency,
              required timeoutMs,
            }) async {
              calls++;
              return {'results': [], 'cancelled': false};
            },
      );
      await runtime.applyProfileExtensions({
        'proxies': [
          {'name': 'B'},
        ],
      });
      await expectLater(runtime.runAction(id, 'probe'), throwsFormatException);
      expect(calls, 0);
      await runtime.applyProfileExtensions(config);
      final kv = ExtensionKvStore(i.registry.root, id)..set('old', 1);
      for (final key
          in allow
              ? ['unknown', 'large', 'mixed', 'quota', 'probe']
              : ['write', 'probe']) {
        await expectLater(runtime.runAction(id, key), throwsFormatException);
        expect(kv.readAll(), {'old': 1});
        expect(runtime.records(id).single.error, isNotNull);
        expect(runtime.runningAction(id), isNull);
      }
      expect(calls, access == 2 ? 7 : 0);
      if (access == 1) {
        expect(runtime.records(id).single.error, contains('profile:read_meta'));
      }
    }
  });
  test('真实安装与 QuickJS 分流、出口探测、持久化、取消和清空', () async {
    final dir = Directory.systemTemp.createTempSync('rillvia-showcase-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final core = _Core();
    final c = await _install(dir, core);
    addTearDown(c.dispose);
    int rebuilds = 0;
    c.onConfigChanged = () => rebuilds++;
    final runtime = c.runtime;
    final first = await runtime.applyProfileExtensions(config);
    expect(first.reports.map((r) => r.error), everyElement(isNull));
    expect(
      first.config['rules'],
      containsAll([
        'DOMAIN-SUFFIX,openai.com,Proxy',
        'DOMAIN-SUFFIX,claude.ai,Proxy',
        'DOMAIN-SUFFIX,gemini.google.com,Proxy',
        'DOMAIN-SUFFIX,stripe.com,Proxy',
      ]),
    );
    expect(first.config['dns']['nameserver-policy']['+.openai.com'], [
      'https://1.1.1.1/dns-query',
    ]);
    expect(first.warnings.join(), contains('冲突'));
    expect(first.warnings.join(), contains('暂无'));
    expect(first.config['proxy-groups'], hasLength(1));
    await c.refreshCards();
    expect(c.cards[ai]!.metrics.map((m) => m.value), [
      '4',
      'Proxy',
      '未生效（DNS 未启用）',
    ]);
    expect(c.cards[ai]!.badgeTone, 'warning');
    expect(c.cards[ai]!.subtitle, contains('冲突'));
    expect(await c.runAction(filter, 'probe_now'), '合格 6 / 6 · 不稳定 0 · 失败 0');
    expect(rebuilds, 0);
    final store = ExtensionKvStore(c.installer.registry.root, filter);
    final saved = jsonEncode(store.get('reportRef'));
    expect(saved, isNot(contains('must be stripped')));
    expect(saved, startsWith('"r'));
    expect(core.rows, hasLength(6));
    expect(runtime.receipt(filter)!['patchApplied'], false);
    await acceptReport(c, config);
    expect(ExtensionKvStore(c.installer.registry.root, ai).readAll(), isEmpty);
    final built = await runtime.applyProfileExtensions(config);
    expect(built.config['proxy-groups'].last['proxies'], ['A', 'B']);
    expect(built.config['proxy-groups'].last['type'], 'fallback');
    expect(c.cards[filter]!.metrics.first.value, '2');
    expect(c.cards[filter]!.actions, ['probe_now']);
    final empty = await runtime.applyProfileExtensions({
      ...config,
      'proxies': [],
    }, rememberProfile: false);
    expect(empty.config['proxy-groups'], hasLength(1));
    expect(empty.warnings.join(), contains('过期'));
    for (final field in [
      {'type': 'trojan'},
      {'server': '203.0.113.11'},
      {'password': 'mock-only-secret'},
    ]) {
      final changed = await runtime.applyProfileExtensions({
        ...config,
        'proxies': [
          {'name': 'A', 'type': 'ss', ...field},
          ...(config['proxies'] as List).skip(1),
        ],
      }, rememberProfile: false);
      expect(changed.warnings.join(), contains('过期'));
      expect(changed.config['proxy-groups'], hasLength(1));
      expect(saved, isNot(contains('mock-only-secret')));
    }
    core.current = null;
    core.pending = Completer();
    final waiting = c.runAction(filter, 'probe_now');
    while (core.current == null && runtime.runningAction(filter) != null) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    await runtime.cancelAction(filter);
    expect(await waiting, '已取消');
    expect(core.cancels, 1);
    expect(runtime.runningAction(filter), isNull);
    expect(jsonEncode(store.get('reportRef')), saved);
    expect(rebuilds, 0);
    expect(
      runtime
          .records(filter)
          .firstWhere((r) => r.hook == 'onAction')
          .logs
          .last
          .text,
      contains('已取消'),
    );
    await c.runAction(filter, 'clear_cache');
    expect(store.readAll(), isEmpty);
    expect(rebuilds, 0);
    expect(c.cards[filter]!.metrics.first.value, '0');
    await expectLater(runtime.runAction(ai, 'probe_now'), throwsStateError);
    c.installer.registry.configure(ai, settings: {'targetGroup': 'Missing'});
    final missing = await runtime.applyProfileExtensions(config);
    expect(missing.warnings.join(), contains('找不到'));
    expect(missing.config['rules'], config['rules']);
    c.change((i) => i.setSafeMode(true));
    expect(c.cards, isEmpty);
    await expectLater(runtime.runAction(filter, 'probe_now'), throwsStateError);
  });

  test('AI Guard 只使用已应用的构建摘要，预览、告警、DNS 关闭和校验失败均不误报', () async {
    final temp = Directory.systemTemp.createTempSync('rillvia-build-');
    addTearDown(() => temp.deleteSync(recursive: true));
    final c = await _install(temp, _Core());
    addTearDown(c.dispose);
    final runtime = c.runtime;
    final clean = {
      ...config,
      'rules': ['MATCH,Proxy'],
      'dns': {'enable': true},
    };
    await c.refreshCards();
    expect(c.cards[ai]!.badgeTone, 'warning');
    final built = await runtime.applyProfileExtensions(
      clean,
      rememberProfile: false,
    );
    await c.refreshCards();
    expect(c.cards[ai]!.badgeTone, 'warning');
    c.applied(built.snapshot);
    await c.refreshCards();
    expect(c.cards[ai]!.badgeTone, 'success');
    expect(c.cards[ai]!.metrics.last.value, '已生效');
    await runtime.applyProfileExtensions(config, rememberProfile: false);
    await c.refreshCards();
    expect(c.cards[ai]!.badgeTone, 'success');
    expect(c.cards[ai]!.metrics.last.value, '已生效');
    await runtime.applyProfileExtensions({
      ...config,
      'dns': {'enable': true},
    });
    await c.refreshCards();
    expect(c.cards[ai]!.badgeTone, 'warning');
    expect(c.cards[ai]!.subtitle, contains('冲突'));
    expect(c.cards[ai]!.metrics.last.value, '已生效');
    await runtime.applyProfileExtensions({
      ...clean,
      'dns': {'enable': false},
    });
    await c.refreshCards();
    expect(c.cards[ai]!.badgeTone, 'warning');
    expect(c.cards[ai]!.metrics.last.value, contains('DNS 未启用'));
    await runtime.applyProfileExtensions(
      clean,
      validate: (_) async => throw StateError('internal detail'),
    );
    await c.refreshCards();
    expect(c.cards[ai]!.badgeTone, 'warning');
    expect(c.cards[ai]!.subtitle, '扩展执行或配置校验失败');
    expect(c.cards[ai]!.metrics.last.value, contains('补丁未应用'));
    c.installer.registry.configure(ai, settings: {'enableNoEcsDoh': false});
    await runtime.applyProfileExtensions(clean);
    await c.refreshCards();
    expect(c.cards[ai]!.metrics.last.value, contains('已在扩展设置中关闭'));
    c.installer.registry.configure(ai, settings: {});
    final override = await c.installer.installFromZipBytes(
      fixture.zip(
        manifest: {
          ...fixture.app,
          'permissions': ['profile:patch'],
        },
        script:
            '''function onProfileBuild(){return {patchDns:{nameserverPolicy:{"+.openai.com":["1.1.1.1"]}}}}''',
      ),
      previewOnly: true,
    );
    c.installer.installPreview(
      override,
      grantedPermissions: override.manifest.permissions,
    );
    await runtime.applyProfileExtensions(clean);
    await c.refreshCards();
    expect(c.cards[ai]!.badgeTone, 'warning');
    expect(c.cards[ai]!.metrics.last.value, contains('DNS 策略已被覆盖'));
  });

  test('后续扩展才创建的目标组不能让 AI Guard 显示成功', () async {
    final temp = Directory.systemTemp.createTempSync('rillvia-build-');
    addTearDown(() => temp.deleteSync(recursive: true));
    final c = await _install(temp, _Core());
    addTearDown(c.dispose);
    c.installer.registry.configure(
      ai,
      settings: {'targetGroup': 'Egress Filtered'},
    );
    await c.runtime.applyProfileExtensions(config);
    await c.runAction(filter, 'probe_now');
    await acceptReport(c, config);
    final built = await c.runtime.applyProfileExtensions({
      ...config,
      'dns': {'enable': true},
    });
    expect(built.config['proxy-groups'].last['name'], 'Egress Filtered');
    expect(built.config['rules'], config['rules']);
    expect(built.snapshot!.summaries[ai]!['patchApplied'], false);
    await c.refreshCards();
    final card = c.cards[ai]!;
    expect(card.badgeTone, 'warning');
    expect(card.subtitle, contains('找不到目标策略组'));
    expect(card.metrics[1].value, '未找到');
    expect(card.metrics.last.value, contains('补丁未应用'));
  });

  test('纯 proxy-providers 配置未就绪时不发出探测', () async {
    final temp = Directory.systemTemp.createTempSync('rillvia-build-');
    addTearDown(() => temp.deleteSync(recursive: true));
    final core = _Core();
    final c = await _install(temp, core);
    addTearDown(c.dispose);
    final pending = ExtensionRuntime(c.installer.registry);
    await pending.applyProfileExtensions({
      'proxy-providers': {
        'sample': {'type': 'file'},
      },
    });
    final message = await pending.runAction(filter, 'probe_now');
    expect(message.message, contains('尚未就绪'));
    expect(core.current, isNull);
  });

  test('来源分页超过 256 个节点，按小批回报进度且只预览前 100 行', () async {
    final temp = Directory.systemTemp.createTempSync('rillvia-pages-');
    addTearDown(() => temp.deleteSync(recursive: true));
    final core = _Core();
    final installed = await _install(temp, core);
    addTearDown(installed.dispose);
    final c = ExtensionsController(
      installed.installer,
      batch: core.batch,

      providerReader: (name, cursor, limit) async {
        final end = (cursor + limit).clamp(0, 257);
        return {
          'ready': true,
          'generation': 'one',
          'total': 257,
          'nextCursor': end < 257 ? end : null,
          'nodes': [
            for (var i = cursor; i < end; i++)
              {'key': 'sample-$i', 'type': 'Trojan', 'udp': false},
          ],
        };
      },
    );
    addTearDown(c.dispose);
    final progress = <int>{};
    c.addListener(() {
      final p = c.runtime.progress(filter);
      if (p != null && p.phase == '整理结果') progress.add(p.completed);
    });
    final profile = {
      ...config,
      'proxy-providers': {
        'sample': {'type': 'file'},
      },
    };
    await c.runtime.applyProfileExtensions(profile);
    expect(
      await c.runAction(filter, 'probe_now'),
      '合格 257 / 257 · 不稳定 0 · 失败 0',
    );
    expect(core.rows, hasLength(257));
    await acceptReport(c, profile);
    expect(progress, contains(257));
    expect(c.cards[filter]!.table!.rows, hasLength(100));
    final built = await c.runtime.applyProfileExtensions(profile);
    expect(
      built.snapshot!.receipts[filter]!.values.single.members,
      hasLength(257),
    );
  });

  test('双来源同名节点实测、匿名缓存、回执、换卡、换代和撤权', () async {
    final temp = Directory.systemTemp.createTempSync('rillvia-providers-');
    addTearDown(() => temp.deleteSync(recursive: true));
    final core = _Core();
    final c = await _install(temp, core);
    addTearDown(c.dispose);
    final r = c.runtime;
    final phases = <String>{};
    final samples = <ActionProgress>[];
    c.addListener(() {
      if (r.progress(filter) case final p?) {
        phases.add(p.phase);
        if (p.phase != '准备') samples.add(p);
      }
    });
    await r.applyProfileExtensions(externalConfig, profileId: 1);
    expect(await c.runAction(filter, 'probe_now'), '合格 4 / 4 · 不稳定 0 · 失败 0');
    expect(phases, containsAll(['整理结果', '已完成']));
    expect(core.calls, ['source-left', 'source-right']);
    expect(samples.map((p) => p.total), everyElement(4));
    expect(samples.last.phase, '已完成');
    expect(ExtensionKvStore(c.installer.registry.root, filter).readAll().keys, [
      'reportRef',
    ]);
    final saved = jsonEncode(r.latest(filter));
    await acceptReport(c, externalConfig, profileId: 1);
    expect(r.receipt(filter)!['groups'].first['added'], 2);
    expect(saved, contains('node_'));
    expect(saved, contains('src_'));
    expect(saved, isNot(contains('shared.node')));
    expect(saved, isNot(contains('source-left')));
    final accepted = <Map<String, dynamic>>[];
    final built = await r.applyProfileExtensions(
      externalConfig,
      profileId: 1,
      validate: (candidate) async => accepted.add(candidate),
    );
    expect(built.reports.map((r) => r.error), everyElement(isNull));
    expect(accepted.last, same(built.config));
    final groups = built.config['proxy-groups'] as List;
    expect(groups, hasLength(3));
    expect(groups[1]['use'], ['source-left']);
    expect(groups[2]['use'], ['source-right']);
    expect(groups[1]['filter'], r'\Ashared\.node\z`\Aother\.\*\z');
    expect(r.receipt(filter)!['groups'].first['added'], 0);
    await c.refreshCards();
    expect(c.cards[filter]!.table!.rows, hasLength(4));
    expect(c.cards[filter]!.metrics.first.value, '4');
    final left = groups[1]['name'] as String;
    final right = groups[2]['name'] as String;
    final reversed = await r.applyProfileExtensions(
      {
        ...externalConfig,
        'proxy-providers': {
          'source-right': {'type': 'http'},
          'source-left': {'type': 'file'},
        },
      },
      profileId: 1,
      selectedMap: {left: 'shared.node', right: 'other.*'},
    );
    expect(reversed.config['proxy-groups'][1]['name'], right);
    expect(reversed.config['proxy-groups'][2]['name'], left);
    expect(reversed.snapshot!.repairs, isEmpty);
    final restored = ExtensionRuntime(
      c.installer.registry,
      providerReader: core.list,
      batch: core.batch,
    );
    final resumed = await restored.applyProfileExtensions(
      externalConfig,
      profileId: 1,
      selectedMap: {left: 'shared.node', right: 'other.*'},
    );
    expect(resumed.snapshot!.repairs, isEmpty);
    expect(resumed.snapshot!.receipts[filter], hasLength(2));
    final rejected = await r.applyProfileExtensions(
      externalConfig,
      profileId: 1,
      validate: (_) async => throw const FormatException(),
    );
    expect(rejected.config['proxy-groups'], hasLength(1));
    expect(r.receipt(filter)!['applied'], false);
    final other = await r.applyProfileExtensions(externalConfig, profileId: 2);
    expect(other.warnings.join(), contains('过期'));
    expect(other.config['proxy-groups'], hasLength(1));
    expect(await r.providerChanged('source-left'), false);
    core.generation = 'after';
    expect(await r.providerChanged('source-left'), true);
    expect(await r.providerChanged('absent'), false);
    expect(r.isStale(filter, r.latest(filter)!), true);
    await c.refreshCards();
    expect(c.cards[filter]!.subtitle, contains('来源已更新'));
    final stale = await r.applyProfileExtensions(externalConfig, profileId: 1);
    expect(stale.warnings.join(), contains('过期'));
    expect(stale.config['proxy-groups'], hasLength(1));
    r.rejectBuild(built.snapshot);
    expect(r.receipt(filter)!['applied'], false);
    expect(r.receipt(filter)!['error'], contains('内核'));
    core.generation = 'before';
    c.installer.registry.configure(
      filter,
      enabled: false,
      grantedPermissions: [],
    );
    expect(
      (await r.applyProfileExtensions(
        externalConfig,
        profileId: 1,
      )).config['proxy-groups'],
      hasLength(1),
    );
    await expectLater(c.runAction(filter, 'probe_now'), throwsStateError);
  });

  testWidgets('同源升级删除运行中的动作，扩展页在取消返回前保留启动标题', (tester) async {
    final temp = Directory.systemTemp.createTempSync('rillvia-upgrade-');
    addTearDown(() => temp.deleteSync(recursive: true));
    final http = fixture.MockHttp();
    final installer = ExtensionInstaller(temp, httpClient: http);
    Future<ExtensionInstallPreview> preview(bool upgrade) {
      http.responses[fixture.release] = fixture.zip(
        manifest: {
          ...fixture.app,
          'permissions': ['core:probe_egress', 'profile:read_meta'],
          'version': upgrade ? '1.1.0' : '1.0.0',
          'actions': [
            if (!upgrade) {'id': 'old', 'label': '原动作'},
            {'id': 'keep', 'label': '保留动作'},
          ],
        },
        script:
            '''function onAction(){return {done:false,call:{primitive:"core.probeEgress",args:{nodeNames:["A"]}}}}''',
      );
      return installer.installFromGitHubUrl(
        Uri.parse(fixture.release),
        previewOnly: true,
      );
    }

    await tester.runAsync(initEditorNative);
    final before = await preview(false);
    installer.installPreview(
      before,
      grantedPermissions: before.manifest.permissions,
    );
    final pending = Completer<Map<String, dynamic>>();
    var cancels = 0;
    var started = false;
    final c = ExtensionsController(
      installer,
      probe:
          ({
            required requestId,
            required nodeNames,
            required timeoutMs,
            required concurrency,
          }) {
            started = true;
            return pending.future;
          },
      cancelProbe: (_) async {
        cancels++;
        return true;
      },
    );
    addTearDown(c.dispose);
    await c.runtime.applyProfileExtensions(config);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          extensionsProvider.overrideWith((_) async => c),
          viewSizeProvider.overrideWithBuild((_, _) => const Size(800, 600)),
        ],
        child: const TestApp(child: ExtensionsView()),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('示例'));
    await tester.pumpAndSettle();
    expect(find.text('原动作'), findsNothing);
    await tester.tap(find.text('状态与日志'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('原动作'));
    await settle(tester);
    expect(started, isTrue);
    final next = await preview(true);
    expect(next.originChanged, isFalse);
    c.change((i) => i.installPreview(next));
    await tester.pump();
    expect(tester.takeException(), isNull);
    expect(find.text('原动作'), findsOneWidget);
    expect(find.text('取消中…'), findsOneWidget);
    expect(cancels, 1);
    pending.complete({'cancelled': true, 'results': []});
    await tester.pumpAndSettle();
    expect(find.text('原动作'), findsNothing);
    expect(find.text('保留动作'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  for (final mode in [ThemeMode.light, ThemeMode.dark]) {
    testWidgets('概览与扩展页触发、取消、确认 $mode', (tester) async {
      const size = Size(980, 1000);
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final temp = Directory.systemTemp.createTempSync('rillvia-cards-');
      addTearDown(() => temp.deleteSync(recursive: true));
      final core = _Core();
      final c = (await tester.runAsync(() async {
        final c = await _install(temp, core);
        await c.runtime.applyProfileExtensions(config);
        await c.refreshCards();
        return c;
      }))!;
      addTearDown(c.dispose);
      final container = ProviderContainer(
        overrides: [
          extensionsProvider.overrideWith((_) async => c),
          viewSizeProvider.overrideWithBuild((_, _) => size),
        ],
      );
      addTearDown(container.dispose);
      Future<void> show(Widget page) async {
        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: TestApp(
              theme: ThemeData(brightness: Brightness.light),
              darkTheme: ThemeData(brightness: Brightness.dark),
              themeMode: mode,
              locale: const Locale('zh', 'CN'),
              child: page,
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
      }

      for (final page in [
        const ExtensionCards(gap: 12),
        const ExtensionsView(),
      ]) {
        await show(page);
        expect(
          tester.element(find.text('AI Guard')).colorScheme.brightness,
          mode == ThemeMode.light ? Brightness.light : Brightness.dark,
        );
        if (page is ExtensionsView) {
          expect(find.text('命中节点'), findsNothing);
          expect(find.text('立即实测出口'), findsNothing);
          expect(find.byType(Chip), findsNothing);
          final cards = find.descendant(
            of: find.byType(GridView),
            matching: find.byType(Card),
          );
          expect(cards, findsNWidgets(2));
          expect(tester.getSize(cards.first), tester.getSize(cards.last));
          await tester.tap(find.text('Egress Filter'));
          await tester.pumpAndSettle();
          expect(find.byType(SideSheet), findsOneWidget);
          expect(find.text('使用步骤'), findsOneWidget);
          expect(find.text('主页'), findsOneWidget);
          expect(find.text('GitHub'), findsOneWidget);
          await tester.tap(find.text('状态与日志'));
          await tester.pumpAndSettle();
          expect(find.textContaining('最近构建'), findsOneWidget);
        }
        expect(find.text('命中节点'), findsOneWidget);
        core.pending = Completer();
        core.current = null;
        await tester.tap(find.text('立即实测出口'));
        await settle(tester);
        expect(core.current, isNotNull);
        expect(find.byType(LinearProgressIndicator), findsOneWidget);
        await tester.tap(find.text('暂停'));
        await settle(tester);
        expect(find.text('继续'), findsOneWidget);
        expect(find.textContaining('已暂停 · 1/6'), findsOneWidget);
        expect(tester.takeException(), isNull);
        await tester.tap(find.text('取消'));
        await settle(tester);
        expect(c.runtime.runningAction(filter), isNull);
        expect(find.text('立即实测出口'), findsOneWidget);
      }
      expect(core.cancels, 2);
      await tester.runAsync(() async {
        await c.runtime.applyProfileExtensions(externalConfig);
        await c.runAction(filter, 'probe_now');
        await acceptReport(c, externalConfig);
        await c.runtime.applyProfileExtensions(externalConfig);
        await c.refreshCards();
      });
      await tester.pumpAndSettle();
      expect(find.text('编号'), findsOneWidget);
      expect(find.text('配置回执 · 已应用'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.tap(find.text('筛选工作台与历史报告'));
      await tester.pumpAndSettle();
      expect(find.text('国家 / 地区'), findsOneWidget);
      await tester.tap(find.text('收起筛选条件'));
      await tester.pumpAndSettle();
      expect(find.text('应用本次筛选'), findsOneWidget);
      expect(
        tester
            .widget<TextButton>(find.widgetWithText(TextButton, '恢复上次已应用版本'))
            .onPressed,
        isNull,
      );
      expect(tester.takeException(), isNull);
      await tester.tap(find.byKey(const ValueKey('关闭')).last);
      await tester.pumpAndSettle();
      await tester.tap(find.text('清空缓存'));
      await tester.pumpAndSettle();
      expect(find.textContaining('清空上次'), findsOneWidget);
      await tester.tap(find.text('确认'));
      await settle(tester, 12);
      await tester.pumpAndSettle();
      expect(
        c.runtime
            .records(filter)
            .firstWhere((r) => r.hook == 'onAction')
            .logs
            .last
            .text,
        contains('已清空'),
      );
      await tester.tap(find.byKey(const ValueKey('关闭')));
      await tester.pumpAndSettle();
      c.change((i) => i.setSafeMode(true));
      await show(const ExtensionCards(gap: 12));
      expect(find.text('立即实测出口'), findsNothing);
    });
  }
}
