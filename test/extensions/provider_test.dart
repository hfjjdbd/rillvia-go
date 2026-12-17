import 'dart:convert';
import 'dart:io';

import 'package:fl_clash/extensions/card_model.dart';
import 'package:fl_clash/extensions/manifest.dart';
import 'package:fl_clash/extensions/profile_patch.dart';
import 'package:fl_clash/extensions/provider_importer.dart';
import 'package:fl_clash/extensions/scope.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fixtures.dart';

const config = <String, dynamic>{
  'proxy-providers': {
    'first': {'type': 'file'},
    'second': {'type': 'http'},
  },
  'proxies': [
    {'name': 'inline'},
  ],
  'proxy-groups': [
    {'name': 'existing'},
  ],
};
Future<ProviderScope> scoped({
  int profile = 1,
  String origin = 'local',
  String id = 'test',
  String generation = 'one',
}) => ProviderScope.load(
  secret: List.filled(32, 1),
  extensionId: id,
  originKey: origin,
  profileId: profile,
  definitions: providerDefinitions(config),
  reader: (name, cursor, limit) async => {
    'ready': true,
    'generation': generation,
    'total': 2,
    'nextCursor': null,
    'nodes': [
      for (final key in ['a.+[x]`', 'same'])
        {'key': key, 'type': 'Trojan', 'udp': true, 'ignore': 'internal'},
    ],
  },
);
void main() {
  test('匿名作用域隔离，名称和未授权属性不进入分页', () async {
    final scope = await scoped();
    final a = scope.sources.values.first;
    final b = scope.sources.values.last;
    expect(a.names.keys.last, isNot(b.names.keys.last));
    expect(scope.list(a.ref, 0, -1)['nextCursor'], 1);
    expect(scope.list(a.ref, 2, 300)['nodes'], isEmpty);
    final raw = jsonEncode(scope.list(a.ref, 0, 256));
    for (final v in ['first', 'same', 'internal']) {
      expect(raw, isNot(contains(v)));
    }
    expect((await scoped()).sources.keys, scope.sources.keys);
    for (final changed in [
      await scoped(profile: 2),
      await scoped(origin: 'new'),
      await scoped(id: 'other'),
    ]) {
      expect(changed.sources.keys, isNot(contains(a.ref)));
      expect(
        changed.sources.values.first.names.keys.last,
        isNot(a.names.keys.last),
      );
    }
    final next = await scoped(generation: 'two');
    expect(() => next.resolve(a.ref, a.names.keys), throwsFormatException);
  });
  test('严格编译、空集、单项、冲突与手动选择修复', () async {
    final scope = await scoped();
    final source = scope.sources.values.first;
    final refs = source.names.keys.toList();
    final selection = {
      'groupName': 'G',
      'groupType': 'fallback',
      'nodeRefs': refs,
      'sourceRef': source.ref,
    };
    ProfilePatch parse([Map<String, dynamic> change = const {}]) =>
        ProfilePatch.fromJson({
          'providerSelections': [
            {...selection, ...change},
          ],
        }, allowSelections: true);
    expect(
      () => ProfilePatch.fromJson({
        'providerSelections': [selection],
      }),
      throwsFormatException,
    );
    expect(
      () => ProfilePatch.fromJson({
        'providerSelections': List.filled(17, selection),
      }, allowSelections: true),
      throwsFormatException,
    );
    for (final change in <Map<String, dynamic>>[
      {'groupType': 'relay'},
      {'hidden': 1},
      {'interval': 0},
      {'filter': '.*'},
      {'url': 'file:///tmp'},
      {
        'nodeRefs': [refs.first, refs.first],
      },
      {'sourceRef': scope.sources.keys.last},
      {'sourceRef': 'unknown'},
      for (final name in [
        'inline',
        'existing',
        'same',
        'DIRECT',
        'GLOBAL',
        ' ',
      ])
        {'groupName': name},
    ]) {
      expect(
        () => parse(change).apply(config, scope: scope),
        throwsFormatException,
      );
    }
    final full = parse().apply(
      config,
      scope: scope,
      selectedMap: {'G': 'same'},
    );
    expect(full.repairs, isEmpty);
    expect(
      full.config['proxy-groups'].last['filter'],
      r'\Aa\.\+\[x\]\x60\z`\Asame\z',
    );
    expect(full.config['proxy-groups'].last['use'], ['first']);
    final group = full.config['proxy-groups'].last;
    expect(group['rillvia-generation'], source.coreGeneration);
    expect(group['empty-fallback'], 'REJECT');
    final other = scope.sources.values.last;
    final rebound =
        parse({
          'sourceRef': other.ref,
          'nodeRefs': other.names.keys.toList(),
        }).apply(
          config,
          scope: scope,
          selectedMap: {'G': 'same'},
          previous: {'G': full.receipts.single},
        );
    expect(rebound.repairs, {'G': 'a.+[x]`'});
    expect(rebound.warnings.join(), contains('来源已变更'));
    final single =
        parse({
          'nodeRefs': [refs.first],
        }).apply(
          config,
          scope: scope,
          selectedMap: {'G': 'same'},
          previous: {'G': full.receipts.single},
        );
    expect(single.receipts.single.removed, 1);
    expect(single.repairs, {'G': 'a.+[x]`'});
    expect(single.warnings.join(), contains('仅有一个'));
    final empty = parse({'nodeRefs': []}).apply(config, scope: scope);
    expect(empty.config['proxy-groups'], hasLength(1));
    expect(empty.warnings.join(), contains('空选集'));
  });
  test('静态别名单跳展开，不改原件、不覆盖明确 TLS 主机名', () {
    final tmp = Directory.systemTemp.createTempSync('provider-render-');
    addTearDown(() => tmp.deleteSync(recursive: true));
    final raw = File('${tmp.path}/original.yaml');
    const original = '''hosts:
  alias.example.test: 203.0.113.10
proxies:
  - {type: trojan, server: alias.example.test}
  - {type: vmess, server: alias.example.test}
  - {server: alias.example.test, sni: keep.example.test}
  - {server: alias.example.test, servername: keep.example.test}
  - {server: unchanged.example.test}
''';
    raw.writeAsStringSync(original);
    String render(int profile, String name) => renderStaticProvider((
      path: raw.path,
      profileId: profile,
      providerName: name,
    ));
    final file = File(render(1, 'a'));
    expect(isRenderedProvider(file.path), true);
    expect(isRenderedProvider(raw.path), false);
    expect(render(2, 'a'), isNot(file.path));
    expect(render(1, 'b'), isNot(file.path));
    expect(file.path, isNot(raw.path));
    expect(raw.readAsStringSync(), original);
    final data = jsonDecode(file.readAsStringSync());
    expect(data.containsKey('hosts'), false);
    final nodes = data['proxies'];
    expect(nodes.first['server'], '203.0.113.10');
    expect(nodes.first['sni'], 'alias.example.test');
    expect(nodes[1]['servername'], 'alias.example.test');
    expect(nodes[2]['sni'], 'keep.example.test');
    expect(nodes[3].containsKey('sni'), false);
    expect(nodes[4], {'server': 'unchanged.example.test'});
    raw.writeAsStringSync(original.replaceAll('203.0.113.10', '203.0.113.11'));
    expect(render(1, 'a'), isNot(file.path));
    expect(file.existsSync(), true);
  });
  test('损坏的 YAML 仅暴露错误类别与位置', () {
    final tmp = Directory.systemTemp.createTempSync('yaml-failure-');
    addTearDown(() => tmp.deleteSync(recursive: true));
    final input = File('${tmp.path}/input.yaml')
      ..writeAsStringSync(
        'hosts: {}\nproxies: [{password: mock-only-secret]}\n',
      );
    expect(
      () => renderStaticProvider((
        path: input.path,
        profileId: 1,
        providerName: 'test',
      )),
      throwsA(
        isA<StaticProviderException>()
            .having(
              (e) => e.toString(),
              '错误位置',
              matches(RegExp(r'YAML 第 \d+ 行，第 \d+ 列$')),
            )
            .having(
              (e) => e.toString(),
              '脱敏',
              isNot(contains('mock-only-secret')),
            ),
      ),
    );
  });
  test('静态别名拒绝环路、多跳及危险地址', () {
    for (final hosts in [
      {'a.test': 'b.test', 'b.test': 'a.test'},
      {'a.test': 'b.test', 'B.test': '203.0.113.10'},
      for (final target in [
        '127.0.0.1',
        '127.255.1.2',
        '::1',
        '::ffff:127.0.0.1',
        '0.0.0.0',
        '0.1.2.3',
        '::',
        '169.254.4.5',
        'fe80::1',
        'febf::1',
        'localhost',
        'a.LocalHost',
        'localhost.',
        '127.1',
        '0x7f000001',
        '224.0.0.1',
        'ff02::1',
      ])
        {'alias.example.test': target},
      {'a.test': 42},
      {'a.test': '999.999.999.999'},
      {'a.test': 'bad host'},
      {'a.test': 'a.test:443'},
      {for (var i = 0; i < 9; i++) '$i.test': '${i + 1}.test'},
    ]) {
      expect(
        () => expandProviderHosts({'hosts': hosts, 'proxies': []}),
        throwsFormatException,
      );
    }
  });
  test('结果表限制列、行、单元格和字段', () {
    final manifest = ExtensionManifest.fromJson(app);
    for (final table in [
      {'columns': List.filled(5, 'x'), 'rows': []},
      {
        'columns': ['x'],
        'rows': List.filled(101, ['ok']),
      },
      {
        'columns': ['x'],
        'rows': [
          [1],
        ],
      },
      {
        'columns': ['x'],
        'rows': [
          ['a', 'b'],
        ],
      },
      {
        'columns': ['x'],
        'rows': [],
        'html': 'x',
      },
    ]) {
      expect(
        () => ExtensionCardModel.fromJson({
          'title': 'x',
          'table': table,
        }, manifest),
        throwsFormatException,
      );
    }
  });
}
