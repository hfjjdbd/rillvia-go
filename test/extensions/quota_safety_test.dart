import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:fl_clash/core/method.dart';
import 'package:fl_clash/extensions/installer.dart';
import 'package:fl_clash/extensions/manifest.dart';
import 'package:fl_clash/extensions/runtime.dart';
import 'package:fl_clash/extensions/validation.dart';
import 'package:rust_api/rust_api.dart';
import 'package:flutter_test/flutter_test.dart';
import 'fixtures.dart' as fixture;

const id = 'org.example.guard';
Json manifest(String name) => {
  ...fixture.app,
  'id': name,
  'permissions': [
    'providers:read_meta',
    'traffic:read_ledger',
    'proxy:select_group',
    'ui:dashboard_card',
  ],
  'actions': [
    {'id': 'alert', 'label': '提醒'},
  ],
  'triggers': [
    {'type': 'quota_threshold', 'actionId': 'alert'},
  ],
  'settings': [
    for (final entry in {
      'targetGroup': 'G',
      'backupMember': 'B',
      'enableAutoSwitch': true,
      'monthlyQuotaGiB': 100,
      'resetDay': 9,
      'cooldownMinutes': 6,
    }.entries)
      {
        'key': entry.key,
        'label': entry.key,
        'type': entry.value is bool
            ? 'boolean'
            : entry.value is String
            ? 'string'
            : 'number',
        'defaultValue': entry.value,
      },
  ],
};
Json config({int interval = 1, List<String> names = const ['left']}) => {
  'proxy-groups': [
    {
      'name': 'G',
      'type': 'select',
      'proxies': ['A', 'B'],
    },
  ],
  'proxy-providers': {
    for (final name in names) name: {'type': 'http', 'interval': interval},
  },
};
const row = <String, dynamic>{
  'complete': true,
  'upload': 100 * 1073741824,
  'download': 0,
  'periodStart': 1,
  'periodEnd': 30,
  'resetDay': 9,
  'ticket': 't',
  'selected': 'A',
  'routeVersion': 1,
};

class _Epoch implements PolicyEpochStore {
  Json saved = {};
  bool broken = false;
  @override
  Json read() => saved;
  @override
  void write(Json checkpoint) {
    if (broken) throw const FileSystemException();
    saved = checkpoint;
  }
}

void main() {
  late Directory root;
  late ExtensionInstaller i;
  late ExtensionRuntime r;
  late LedgerRpc rpc;
  late List<String> calls, warnings;
  Future<void> install(String name, {bool explicitDay = true}) async {
    final spec = manifest(name);
    if (!explicitDay) {
      (spec['settings'] as List).removeWhere((s) => s['key'] == 'resetDay');
    }
    final p = await i.installFromZipBytes(
      fixture.zip(manifest: spec, script: name),
      previewOnly: true,
    );
    i.installPreview(p, grantedPermissions: p.manifest.permissions);
  }

  ExtensionRuntime runtime() => ExtensionRuntime(
    i.registry,
    policyWarning: warnings.add,
    ledgerRpc: (m, a) => rpc(m, a),
    evaluator: ({required script, required hook, required contextJson}) async {
      calls.add(script);
      return ExtensionEvalResult(
        ok: true,
        durationMs: 1,
        logs: const [],
        resultJson: jsonEncode(
          hook == 'onAction'
              ? {'done': true, 'message': '提醒'}
              : {'title': '卡片'},
        ),
      );
    },
  );
  setUp(() async {
    root = Directory.systemTemp.createTempSync('quota-safety-');
    i = ExtensionInstaller.forAppData(root);
    warnings = [];
    calls = [];
    rpc = (m, a) async =>
        m == CoreMethod.ledgerDay ? {'resetDay': a['resetDay']} : row;
    await install(id);
    r = runtime();
  });
  tearDown(() {
    r.dispose();
    root.deleteSync(recursive: true);
  });
  Future<void> apply([Json? value]) async {
    await r.applyProfileExtensions(value ?? config());
    await r.ledger.syncDays();
  }

  Future<String> select() {
    final scope = r.activeBuild!.scopes[id]!;
    return r.ledger.select(i.registry.find(id)!, scope, {
      'sourceRef': scope.sources.keys.first,
      'groupName': 'G',
      'memberName': 'B',
    }, () => true);
  }

  for (final manual in [true, false]) {
    test('主策略与标记和删除同时失败后重启拒绝旧授权 ${manual ? '手动锁' : '撤权'}', () async {
      await apply();
      final guard = r.ledger, e = i.registry.find(id)!;
      guard.authorize(e, 'G', true);
      final file = File('${i.registry.root.path}/quota-policy.json');
      final before = file.readAsStringSync();
      final epoch = jsonDecode(before)['policyEpoch'];
      var failures = 0;
      Never fail() {
        failures++;
        throw const FileSystemException();
      }

      guard.writePolicy = (_, _, _) => fail();
      guard.writeMarker = (_, _, _) => fail();
      guard.deletePolicy = (_) => fail();
      expect(
        () => manual ? guard.manual(0, 'G') : guard.authorize(e, 'G', false),
        throwsStateError,
      );
      expect(failures, 3);
      expect(file.readAsStringSync(), before);
      final second = HostPolicyPreferences(i.registry.root).read();
      expect(second['minValidEpoch'], greaterThan(epoch));
      expect(second['faulted'], true);
      expect(second.toString(), isNot(contains('grant-')));
      r.dispose();
      warnings.clear();
      r = runtime();
      await apply();
      expect(await select(), 'persistence_fault');
      expect(r.ledger.granted(e, 'G'), false);
      expect(r.ledger.locked(0, 'G'), manual);
      await Future<void>.delayed(Duration.zero);
      expect(warnings, contains(LedgerGuard.faultMessage));
      r.ledger.retryPersistence();
      expect(r.ledger.persistenceFault, false);
      expect(await select(), 'not_authorized');
    });
  }
  test('双通道失败锁死会话并发出宿主告警', () async {
    final epoch = _Epoch();
    Json? alarm;
    r.dispose();
    r = ExtensionRuntime(
      i.registry,
      policyEpochStore: epoch,
      onPolicyAlarm: (a) => alarm = a,
      policyWarning: warnings.add,
      ledgerRpc: rpc,
    );
    await apply();
    r.ledger.authorize(i.registry.find(id)!, 'G', true);
    epoch.broken = true;
    r.ledger.writeMarker = (_, _, _) => throw const FileSystemException();
    r.ledger.deletePolicy = (_) => throw const FileSystemException();
    expect(() => r.ledger.manual(0, 'G'), throwsStateError);
    expect(await select(), 'persistence_fault');
    expect(alarm!['faulted'], true);
    expect(warnings, isNotEmpty);
    r.dispose();
    r = ExtensionRuntime(i.registry, policyEpochStore: epoch, ledgerRpc: rpc);
    r.ledger.restoreAlarm(alarm!);
    await apply();
    expect(r.ledger.locked(0, 'G'), true);
    expect(await select(), 'persistence_fault');
  });
  test('主策略回退即使无故障标记也拒绝旧授权', () async {
    await apply();
    final e = i.registry.find(id)!;
    r.ledger.authorize(e, 'G', true);
    final file = File('${i.registry.root.path}/quota-policy.json');
    final old = file.readAsBytesSync();
    r.ledger.authorize(e, 'G', false);
    file.writeAsBytesSync(old);
    r.dispose();
    r = runtime();
    await apply();
    expect(await select(), 'persistence_fault');
  });
  test('共享来源默认日同步展示触发和选择一致', () async {
    const second = 'org.example.second';
    await install(second);
    i.registry.configure(
      second,
      settings: {...i.registry.find(second)!.settings, 'resetDay': 17},
    );
    final days = <int>[];
    var day = 1;
    rpc = (m, a) async {
      if (m == CoreMethod.ledgerDay) {
        day = a['resetDay'];
        days.add(day);
      }
      if (m == CoreMethod.extensionSelect) return {'status': 'switched'};
      return {...row, 'resetDay': day};
    };
    await apply();
    final e = i.registry.find(second)!,
        g = r.ledger,
        scope = r.activeBuild!.scopes[second]!,
        s = g.sources(e).single;
    expect(days, [9]);
    expect(g.resetDay(e, s), 9);
    expect(g.pending(e, s), false);
    expect((await g.stats(e, scope)).single['complete'], true);
    await g.checkTriggers();
    expect(calls, [id, second]);
    g.authorize(e, 'G', true);
    expect(
      await g.select(e, scope, {
        'sourceRef': s.ref,
        'groupName': 'G',
        'memberName': 'B',
      }, () => true),
      'switched',
    );
    await g.setDay(s, 23);
    await g.syncDays();
    expect(days, [9, 23]);
    for (final ext in i.registry.activeExtensions) {
      expect(g.resetDay(ext, g.sources(ext).single), 23);
      expect(g.pending(ext, g.sources(ext).single), false);
    }
  });
  test('停用最后一个显式重置日后共享来源回退至 1 日且不再待同步', () async {
    const other = 'org.example.other';
    await install(other, explicitDay: false);
    var actual = 1;
    final writes = <int>[];
    rpc = (method, args) async {
      if (method == CoreMethod.ledgerDay) {
        actual = args['resetDay'];
        writes.add(actual);
      }
      return {...row, 'resetDay': actual};
    };
    await apply();
    expect(writes, [9]);
    i.registry.configure(id, enabled: false);
    await apply();
    final e = i.registry.activeExtensions.single;
    final source = r.ledger.sources(e).single;
    expect(e.settings.containsKey('resetDay'), false);
    expect(r.ledger.overridden(source), false);
    expect(r.ledger.resetDay(e, source), 1);
    expect(actual, 1);
    expect(r.ledger.pending(e, source), false);
    await r.ledger.syncDays(recheck: true);
    expect(writes, [9, 1]);
  });

  test('磁盘旧版坏项隔离且健康扩展可渲染触发', () async {
    const second = 'org.example.second';
    await install(second);
    final file = File('${i.registry.root.path}/registry.json');
    final raw = jsonDecode(file.readAsStringSync());
    raw['installed'].first['settings']['cooldownMinutes'] = 'broken';
    file.writeAsStringSync(jsonEncode(raw));
    expect(i.registry.activeExtensions.single.manifest.id, second);
    expect(i.registry.diagnostics.single, contains(id));
    await apply();
    expect((await r.renderExtensionCards()).keys, [second]);
    await r.ledger.checkTriggers();
    expect(calls, [second, second]);
    i.registry.configure(second, enabled: true);
    expect(jsonDecode(file.readAsStringSync())['installed'], hasLength(2));
    expect(i.registry.diagnostics.single, contains(id));
  });
  test('拒绝非法保留字段类型与范围', () {
    for (final key in [
      'cooldownMinutes',
      'warnPercent',
      'switchPercent',
      'criticalPercent',
      'monthlyQuotaGiB',
      'resetDay',
    ]) {
      expect(
        () => ExtensionManifest.fromJson({
          ...manifest(id),
          'settings': [
            {'key': key, 'label': key, 'type': 'string', 'defaultValue': '9'},
          ],
        }),
        throwsFormatException,
      );
      expect(() => validateQuotaValues({key: -1}), throwsFormatException);
    }
    expect(
      () => validateQuotaValues({'cooldownMinutes': 1441}),
      throwsFormatException,
    );
  });
  test('待决冷却先落盘，明确拒绝回滚，超时与未知结果跨重启保留', () async {
    await apply();
    r.ledger.authorize(i.registry.find(id)!, 'G', true);
    var count = 0;
    rpc = (m, a) async {
      if (m != CoreMethod.extensionSelect) return row;
      final policy =
          jsonDecode(
                File(
                  '${i.registry.root.path}/quota-policy.json',
                ).readAsStringSync(),
              )
              as Map;
      expect(policy.keys.any((k) => k.startsWith('until-')), true);
      count++;
      if (count == 1) return {'status': 'forbidden'};
      if (count == 2) throw TimeoutException('no reply');
      return {'status': 'unknown'};
    };
    expect(await select(), 'forbidden');
    expect(await select(), 'failed');
    expect(await select(), 'cooldown');
    r.dispose();
    r = runtime();
    await apply();
    expect(await select(), 'cooldown');
    r.ledger.clock = () => DateTime.now().add(const Duration(minutes: 7));
    expect(await select(), 'failed');
    expect(await select(), 'cooldown');
    expect(count, 3);
  });
  for (final op in ['safe', 'disable', 'dispose', 'build']) {
    test('账本等待期间失效零执行 $op', () async {
      await apply();
      final entered = Completer<void>(), gate = Completer<void>();
      rpc = (m, a) async {
        if (m == CoreMethod.ledgerStats) {
          if (!entered.isCompleted) entered.complete();
          await gate.future;
        }
        return row;
      };
      final cards = r.renderExtensionCards();
      final trigger = r.ledger.checkTriggers();
      await entered.future;
      switch (op) {
        case 'safe':
          i.setSafeMode(true);
        case 'disable':
          i.registry.configure(id, enabled: false);
        case 'dispose':
          r.dispose();
        case 'build':
          r.setAppliedBuild(null);
      }
      gate.complete();
      await cards;
      await trigger;
      expect(calls, isEmpty);
    });
  }
  for (final manual in [true, false]) {
    test('策略写失败禁切并阻断旧授权恢复 ${manual ? "手动锁" : "撤权"}', () async {
      await apply();
      final guard = r.ledger, e = i.registry.find(id)!;
      guard.authorize(e, 'G', true);
      guard.writePolicy = (_, _, _) => throw const FileSystemException();
      expect(
        () => manual ? guard.manual(0, 'G') : guard.authorize(e, 'G', false),
        throwsStateError,
      );
      expect(warnings.single, contains('禁用'));
      expect(await select(), 'persistence_fault');
      r.dispose();
      r = runtime();
      await apply();
      expect(r.ledger.persistenceFault, true);
      expect(await select(), 'persistence_fault');
      r.ledger.retryPersistence();
      expect(r.ledger.persistenceFault, false);
      if (manual) {
        expect(r.ledger.locked(0, 'G'), true);
      }
      expect(r.ledger.granted(e, 'G'), false);
      expect(await select(), 'not_authorized');
    });
  }
  test('来源定义变更同账期不重复触发', () async {
    await apply();
    await r.ledger.checkTriggers();
    final original = r.activeBuild!.scopes[id]!.sources.keys.single;
    await apply(config(interval: 90));
    expect(r.activeBuild!.scopes[id]!.sources.keys.single, isNot(original));
    await r.ledger.checkTriggers();
    expect(calls, [id]);
  });
  test('先存默认日后新增来源，部分失败同值重试并保留覆盖', () async {
    await apply(config(names: []));
    final synced = <String, int>{};
    var fail = true;
    rpc = (m, a) async {
      final name = a['providerName'] as String;
      if (name == 'right' && fail) throw StateError('offline');
      synced[name] = a['resetDay'];
      return {'resetDay': a['resetDay']};
    };
    await apply(config(names: ['left', 'right']));
    final guard = r.ledger,
        e = i.registry.find(id)!,
        sources = guard.sources(e);
    expect(synced, {'left': 9});
    expect(guard.pending(e, sources.last), true);
    fail = false;
    await guard.syncDays();
    expect(synced, {'left': 9, 'right': 9});
    expect(guard.pending(e, sources.last), false);
    await guard.setDay(sources.first, 15);
    await apply(config(names: ['left', 'right', 'third']));
    expect(synced, {'left': 15, 'right': 9, 'third': 9});
    await guard.setDay(guard.sources(e).first, null);
    expect(synced['left'], 9);
  });
  test('首个扩展计算失败不阻断后续触发', () async {
    const second = 'org.example.second';
    await install(second);
    await apply();
    var first = true;
    rpc = (m, a) async {
      if (first) {
        first = false;
        throw StateError('offline');
      }
      return row;
    };
    await r.ledger.checkTriggers();
    expect(calls, [second]);
  });
}
