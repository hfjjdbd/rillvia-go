import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:fl_clash/extensions/card_model.dart';
import 'package:fl_clash/extensions/installer.dart';
import 'package:fl_clash/extensions/kv_store.dart';
import 'package:fl_clash/extensions/manifest.dart';
import 'package:fl_clash/extensions/profile_patch.dart';
import 'package:fl_clash/extensions/profile_sanitizer.dart';
import 'package:fl_clash/extensions/runtime.dart';
import 'package:rust_api/rust_api.dart';
import 'package:test/test.dart';
import 'fixtures.dart';

const domain = 'node.secret.corp.invalid';
const token = 'dummy-7ee99d49abc000';
const url =
    'https://node.secret.corp.invalid/subscribe?token=dummy-7ee99d49abc000';
const uuid = '7c10be68-4567-4c3c-b598-713230c81abc';
const key = 'REDACTEDQXdUMzBncHNFeGFtcGxlZHVtbXlrZXk=';
const group = {
  'name': 'G',
  'type': 'select',
  'proxies': ['A'],
};
const config = <String, dynamic>{
  'secret': token,
  'proxies': [
    {
      'name': 'A',
      'type': 'vless',
      'udp': true,
      'server': domain,
      'password': 'P@ss-2026',
      'port': 19443,
      'uuid': uuid,
      'private-key': key,
      'sni': domain,
      'servername': domain,
      'ws-opts': {
        'headers': {'Host': domain},
      },
      'auth': token,
    },
  ],
  'proxy-groups': [
    {...group, 'url': url},
  ],
  'proxy-providers': {
    'P': {
      'type': 'http',
      'url': url,
      'path': 'private-path',
      'header': {'Authorization': 'Bearer $token'},
      'override': {'sni': domain},
    },
  },
  'rules': ['DOMAIN,$domain,G', 'MATCH,G'],
  'dns': {
    'enable': true,
    'enhanced-mode': 'fake-ip',
    'nameserver-policy': {domain: url},
  },
};

void main() {
  test('元数据按字段重建，不泄露订阅、凭据或私有域名', () {
    final meta = ProfileMetaSnapshot.fromConfig(config);
    final data = jsonEncode(meta);
    for (final s in [
      domain,
      token,
      url,
      uuid,
      key,
      'private-path',
      'P@ss-2026',
      '19443',
      'password',
      'header',
      'server',
      'private-key',
      'auth',
    ]) {
      expect(data, isNot(contains(s)));
    }
    expect(meta.toJson()['proxies'], [
      {'name': 'A', 'type': 'vless', 'udp': true},
    ]);
    expect(meta.toJson()['proxyProviders'], [
      {'type': 'http'},
    ]);
    expect(meta.toJson()['proxyGroups'], [
      {...group, 'hidden': false},
    ]);
    expect(meta.toJson()['rules'], ['DOMAIN', 'MATCH']);
    expect(meta.toJson()['dns'], {
      'enable': true,
      'enhancedMode': 'fake-ip',
      'ipv6': false,
    });
  });

  test('补丁拒绝跨域字段、越界值和嵌套结构', () {
    for (final raw in <Map<String, dynamic>>[
      for (final k in [
        'proxies',
        'proxy-providers',
        'secret',
        'tun',
        'listeners',
        'external-controller',
      ])
        {k: []},
      {'prependRules': List.filled(501, 'a')},
      {
        'appendRules': [''],
      },
      {
        'prependRules': ['a\nb'],
      },
      {
        'warnings': [null],
      },
      {'appendRules': null},
      for (final field in [
        {'type': 'direct'},
        {
          'use': ['P'],
        },
        {'interval': -1},
        {'hidden': 1},
        {
          'proxies': [{}],
        },
      ])
        {
          'upsertProxyGroups': [
            {...group, ...field},
          ],
        },
      for (final field in [
        {'enable': true},
        {'respectRules': 1},
        {'nameserver': []},
        {
          'fallback': [1],
        },
        {
          'nameserverPolicy': {'bad\nkey': 'a'},
        },
        {
          'nameserverPolicy': {
            'test': {'path': url},
          },
        },
      ])
        {'patchDns': field},
    ]) {
      expect(
        () => ProfilePatch.fromJson(raw),
        throwsFormatException,
        reason: raw.toString(),
      );
    }
  });

  test('合并保留基础 DNS、原始配置，报告重复规则与同名组', () {
    final r = ProfilePatch.fromJson({
      'prependRules': ['DOMAIN,$domain,DIRECT'],
      'appendRules': ['MATCH,DIRECT'],
      'upsertProxyGroups': [group],
      'patchDns': {
        'respectRules': true,
        'nameserverPolicy': {
          '+.example.org': ['1.1.1.1'],
        },
      },
      'warnings': ['提示'],
    }).apply(config);
    expect(r.config['dns']['enable'], true);
    expect(r.config['dns']['respect-rules'], true);
    expect(r.config['dns']['nameserver-policy'][domain], url);
    expect(r.config['dns']['nameserver-policy']['+.example.org'], ['1.1.1.1']);
    expect(r.config['proxy-groups'], [group]);
    expect(r.config['rules'].first, 'DOMAIN,$domain,DIRECT');
    expect(config['rules'], hasLength(2));
    expect(r.warnings, contains('提示'));
    expect(r.warnings.join(), contains('冲突'));
  });

  test('卡片仅接受声明的动作和受限纯数据', () {
    final m = ExtensionManifest.fromJson({
      ...app,
      'actions': [
        {'id': 'refresh', 'label': '刷新'},
      ],
    });
    ExtensionCardModel parse(Map<String, dynamic> data) =>
        ExtensionCardModel.fromJson({'title': '卡片', ...data}, m);
    expect(
      parse({
        'actions': ['refresh'],
      }).actions,
      ['refresh'],
    );
    for (final raw in <Map<String, dynamic>>[
      {
        'actions': ['exec'],
      },
      {'html': 'test'},
      {'badgeTone': 'blue'},
      {'subtitle': 'a' * 241},
      {
        'metrics': List.filled(7, {'label': 'a', 'value': 'b'}),
      },
      {
        'metrics': [
          {'label': 'x', 'value': 'b', 'url': 'a'},
        ],
      },
    ]) {
      expect(() => parse(raw), throwsFormatException);
    }
  });

  late Directory dir;
  late ExtensionInstaller installer;
  setUp(() {
    dir = Directory.systemTemp.createTempSync('m2-runtime-');
    installer = ExtensionInstaller.forAppData(dir);
  });
  tearDown(() => dir.deleteSync(recursive: true));
  Future<void> add(String name, List<String> permissions) async {
    final path = dir.createTempSync();
    File('${path.path}/manifest.json').writeAsStringSync(
      jsonEncode({
        ...app,
        'id': 'org.test.$name',
        'entry': 'main.js',
        'permissions': permissions,
      }),
    );
    File('${path.path}/main.js').writeAsStringSync(name);
    final preview = await installer.installFromDirectory(
      path,
      previewOnly: true,
    );
    installer.installPreview(
      preview,
      grantedPermissions: preview.manifest.permissions,
    );
  }

  test('按稳定顺序隔离超时、非法补丁、内核拒绝和脚本异常，严格按权限传参', () async {
    for (final name in [
      'first',
      'timeout',
      'invalid',
      'bad',
      'error',
      'last',
    ]) {
      await add(name, [
        'profile:patch',
        if (name == 'last') ...['profile:read_meta', 'storage:kv'],
      ]);
    }
    await add('card', ['ui:dashboard_card']);
    await add('passive', ['profile:read_meta']);
    installer.registry.configure('org.test.first', enabled: true);
    ExtensionKvStore(installer.root, 'org.test.last').set('only', 1);
    final seen = <String, Map>{};
    final runtime = ExtensionRuntime(
      installer.registry,
      evaluator:
          ({required script, required hook, required contextJson}) async {
            seen[script] = jsonDecode(contextJson);
            if (script == 'error') throw StateError('boom');
            return ExtensionEvalResult(
              ok: script != 'timeout',
              error: 'timeout',
              durationMs: 9,
              logs: const [
                ExtensionLog(level: 'info', text: 'ok', truncated: false),
              ],
              resultJson: jsonEncode(switch (script) {
                'card' => {'title': '卡片'},
                'invalid' => {'secret': true},
                _ => {
                  'appendRules': ['DOMAIN,$script.org,DIRECT'],
                  'warnings': [script],
                },
              }),
            );
          },
    );
    final result = await runtime.applyProfileExtensions(
      config,
      validate: (candidate) async {
        if (candidate['rules'].last == 'DOMAIN,bad.org,DIRECT') {
          throw const FormatException('invalid');
        }
      },
    );
    expect(result.config['rules'], [
      ...config['rules'],
      'DOMAIN,first.org,DIRECT',
      'DOMAIN,last.org,DIRECT',
    ]);
    expect(result.reports.where((r) => r.error != null), hasLength(4));
    expect(result.reports.first.logs.single.text, 'ok');
    expect(seen['first']!.keys, ['settings']);
    expect(seen['last']!['kv'], {'only': 1});
    expect(seen['last']!['profileMeta']['rules'], hasLength(3));
    expect(jsonEncode(seen), isNot(contains(token)));
    expect((await runtime.renderExtensionCards()).keys, ['org.test.card']);
    expect(seen['card']!.keys, ['settings']);
    expect(seen.containsKey('passive'), false);
    installer.setSafeMode(true);
    seen.clear();
    expect((await runtime.applyProfileExtensions(config)).config, same(config));
    expect(await runtime.renderExtensionCards(), isEmpty);
    expect(seen, isEmpty);
  });

  test('宿主截止时间跳过挂起的 evaluator，后续补丁和卡片继续执行', () async {
    for (final name in ['blocked', 'next']) {
      await add(name, ['profile:patch', 'ui:dashboard_card']);
    }
    final blocked = Completer<ExtensionEvalResult>();
    final runtime = ExtensionRuntime(
      installer.registry,
      hostTimeout: const Duration(milliseconds: 30),
      evaluator:
          ({required hook, required script, required contextJson}) async {
            if (script == 'blocked') return blocked.future;
            return ExtensionEvalResult(
              ok: true,
              durationMs: 1,
              logs: const [],
              resultJson: hook == 'onProfileBuild'
                  ? '{"appendRules":["MATCH,DIRECT"]}'
                  : '{"title":"后续卡片"}',
            );
          },
    );
    const bound = Duration(seconds: 2);
    final result = await runtime.applyProfileExtensions(config).timeout(bound);
    expect(result.reports.first.error, contains('宿主等待超时'));
    expect(result.reports.first.logs.single.level, 'error');
    expect(result.reports.last.error, isNull);
    expect(result.config['rules'].last, 'MATCH,DIRECT');
    final cards = await runtime.renderExtensionCards().timeout(bound);
    expect(cards.keys, ['org.test.next']);
    expect(blocked.isCompleted, isFalse);
    blocked.complete(
      const ExtensionEvalResult(
        ok: true,
        durationMs: 999,
        logs: [],
        resultJson: '{"appendRules":["MATCH,REJECT"]}',
      ),
    );
    await Future<void>.delayed(Duration.zero);
    expect(result.config['rules'].last, 'MATCH,DIRECT');
    expect(
      runtime.records('org.test.blocked').map((r) => r.error),
      everyElement(contains('宿主等待超时')),
    );
  });

  test('商店刷新和移除来源不撤销在途执行', () async {
    await add('a', ['profile:patch']);
    final r = installer.registry;
    final revision = r.revision;
    r.refreshSource(Uri.parse(source), '测试');
    r.removeSource(Uri.parse(source));
    expect(r.revision, revision);
    r.configure('org.test.a', enabled: false);
    expect(r.revision, greaterThan(revision));
  });

  test('执行期间切入安全模式会丢弃在途补丁并停止后续调用', () async {
    await add('a', ['profile:patch']);
    await add('b', ['profile:patch']);
    var count = 0;
    final runtime = ExtensionRuntime(
      installer.registry,
      evaluator:
          ({required script, required hook, required contextJson}) async {
            count++;
            installer.setSafeMode(true);
            return const ExtensionEvalResult(
              ok: true,
              durationMs: 1,
              logs: [],
              resultJson: '{"appendRules":["MATCH,DIRECT"]}',
            );
          },
    );
    expect((await runtime.applyProfileExtensions(config)).config, same(config));
    expect(count, 1);
  });
}
