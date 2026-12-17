import 'dart:convert';
import 'dart:io';
import 'package:fl_clash/extensions/report_store.dart';
import 'package:fl_clash/extensions/kv_store.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final rows = [
    for (var i = 0; i < 4; i++)
      <String, dynamic>{
        'label': 'node$i',
        'nodeRef': 'ref$i',
        'sourceRef': 'source',
        'ok': true,
        'stable': i != 3,
        'countryCode': i == 0 ? 'JP' : 'US',
        'region': i == 0 ? 'Tokyo' : 'CA',
        'city': i == 1 ? 'Oakland' : 'Other',
        'protocol': 'ss',
        'connect204Ms': 40 - i,
        'quality': {
          'type': i == 0
              ? 'hosting'
              : i == 1
              ? 'unknown'
              : 'business',
        },
        'services': [
          {
            'serviceId': 'chatgpt',
            'status': i == 2 ? 'restricted' : 'ok',
            'body': 'sensitive',
          },
        ],
        'server': 'sensitive',
        'password': 'sensitive',
        'uuid': 'sensitive',
      },
  ];
  test('动态交并集、手选跨搜索保留、默认保序与最快 N', () {
    final f = ReportFilter(rows, {
      'countries': ['JP', 'US'],
      'regions': ['CA'],
      'cities': ['Oakland', 'Other'],
      'keep': ['ref0'],
      'drop': ['ref2'],
      'requiredServices': ['chatgpt'],
    });
    expect(f.options('city'), {'Oakland': 1, 'Other': 2});
    expect(f.search('node2'), hasLength(1));
    expect(f.keys, ['ref0', 'ref1', 'ref3']);
    final next = ReportFilter(rows, {'fastestN': 1});
    expect(next.keys, ['ref3']);
    final diff = next.diff(f.groups);
    expect(diff['removed'], ['ref0', 'ref1']);
    expect(diff['defaults']['source'], ['ref0', 'ref3']);
    expect(diff['single'], 1);
  });
  test('千行报告筛选排序不改变手选或原始顺序', () {
    final all = [
      for (var i = 0; i < 1000; i++)
        {
          ...rows[i % 4],
          'nodeRef': 'n$i',
          'label': '测试 $i',
          'connect204Ms': 1000 - i,
        },
    ];
    final intent = {
      'fastestN': 2,
      'keep': ['n0'],
      'drop': ['n999'],
    };
    final f = ReportFilter(all, intent);
    expect(f.keys, ['n998', 'n0']);
    expect(f.search('测试 999'), hasLength(1));
    expect(ReportFilter(all, intent).keys, ['n998', 'n0']);
    expect(all.first['nodeRef'], 'n0');
  });
  test('KV 超额不发布新报告，不提前裁剪任何历史', () {
    final root = Directory.systemTemp.createTempSync('atomic-report-');
    addTearDown(() => root.deleteSync(recursive: true));
    const id = 'org.example.test';
    final store = ReportStore(root, id), kv = ExtensionKvStore(root, id);
    for (var i = 0; i < 5; i++) {
      final ref = 'r100000000000000$i';
      store.commit({'reportRef': ref, 'rows': rows}, {'reportRef': ref}, []);
    }
    final before = store.history(), saved = kv.readAll();
    const next = 'r1000000000000005';
    expect(
      () => store.commit(
        {'reportRef': next, 'rows': rows},
        {'reportRef': next, 'overflow': 'a' * ExtensionKvStore.maxBytes},
        [],
      ),
      throwsFormatException,
    );
    expect(store.history(), before);
    expect(store.dir.listSync(), hasLength(5));
    expect(kv.readAll(), saved);
    expect(store.read(next), isEmpty);
    store.commit({'reportRef': next, 'rows': rows}, {'reportRef': next}, []);
    expect(store.history(), [next, ...before.take(4)]);
  });
  test('筛选意图拒绝类型错配与未知字段', () {
    final r = ReportFilter(rows, {
      'countries': 5,
      'types': ['invalid'],
      'keep': true,
      'fastestN': '3',
      'maxLatencyMs': {},
      'arbitrary': 123,
      'excludeHosting': true,
    });
    expect(r.intent, {'excludeHosting': true});
    expect(r.keys, ['ref1', 'ref2', 'ref3']);
  });
  test('六源全 HTTPS，未知不自动淘汰', () {
    final source = File('core/extension_quality.go').readAsStringSync();
    expect('https://'.allMatches(source), hasLength(6));
    expect(source.contains('http://'), false);
    expect(
      ReportFilter(rows, {
        'types': ['business'],
        'excludeHosting': true,
      }).keys,
      ['ref1', 'ref2', 'ref3'],
    );
  });
  test('仅保留五份、原子写入、匿名导出白名单', () {
    final root = Directory.systemTemp.createTempSync('reports-');
    addTearDown(() => root.deleteSync(recursive: true));
    final store = ReportStore(root, 'org.example.test');
    for (var i = 0; i < 7; i++) {
      store.save({'reportRef': 'r100000000000000$i', 'rows': rows});
    }
    expect(store.history(), hasLength(5));
    expect(store.history().last, endsWith('2'));
    expect(store.dir.listSync(), hasLength(5));
    expect(() => store.read('../escape'), throwsFormatException);
    for (final md in [false, true]) {
      final output = ReportStore.export(
        store.read(store.history().first),
        markdown: md,
      );
      for (final forbidden in [
        'server',
        'uuid',
        'sensitive',
        'password',
        'nodeRef',
        'sourceRef',
        'Oakland',
      ]) {
        expect(output, isNot(contains(forbidden)));
      }
      if (!md) expect(jsonDecode(output)['rows'], hasLength(4));
    }
  });
}
