import 'package:fl_clash/extensions/manifest.dart';
import 'package:fl_clash/extensions/store_index.dart';
import 'package:fl_clash/extensions/validation.dart' show compareSemver;
import 'package:test/test.dart';

import 'fixtures.dart';

void main() {
  test('市场 SemVer 优先级与构建元数据', () {
    const versions = [
      '1.0.0-alpha',
      '1.0.0-alpha.1',
      '1.0.0-alpha.beta',
      '1.0.0-beta',
      '1.0.0-beta.2',
      '1.0.0-beta.11',
      '1.0.0-rc.1',
      '1.0.0',
      '1.0.1',
      '1.10.0',
      '2.0.0',
      '9999999999999999999999.0.0',
    ];
    for (final (i, a) in versions.indexed) {
      for (final (j, b) in versions.indexed) {
        expect(compareSemver('$a+meta.9', '$b+1').sign, i.compareTo(j));
      }
    }
  });

  test('展示属性往返保留，旧清单默认单行明文，拒绝错误类型', () {
    const base = {'key': 'x', 'type': 'string', 'label': '名称'};
    final old = ExtensionSettingField.fromJson(base);
    expect(old.secret || old.multiline, isFalse);
    expect(old.placeholder, isNull);
    expect(old.section, isNull);
    final field = {
      ...base,
      'section': '账户',
      'secret': true,
      'placeholder': '输入令牌',
    };
    expect(ExtensionSettingField.fromJson(field).toJson(), field);
    for (final invalid in [
      {'secret': 1},
      {'section': false},
      {'multiline': 'true'},
      {'placeholder': 3},
      {'type': 'boolean', 'multiline': true},
      {'type': 'number', 'secret': true},
      {'secret': true, 'multiline': true},
    ]) {
      expect(
        () => ExtensionSettingField.fromJson({...base, ...invalid}),
        throwsFormatException,
      );
    }
  });

  test('清单字段必填，拒绝拼写错误', () {
    for (final key in app.keys) {
      expect(
        () => ExtensionManifest.fromJson({...app}..remove(key)),
        throwsFormatException,
        reason: key,
      );
    }
    expect(
      () => ExtensionManifest.fromJson({...app, 'permssions': []}),
      throwsFormatException,
    );
  });
  final cases = <String, List<Object?>>{
    'version': [
      '1',
      '01.1.0',
      'v1.0.0',
      '1.0.0-01',
      '1.0.0+',
      '1.0.0-rc..1',
      '1.0.0\n',
    ],
    'id': [
      'a.b',
      'a..b.c',
      'a/b.c.d',
      'C:a.b.c',
      'A.b.c',
      'con.b.c',
      'a.b.c ',
      'a.b.c\n',
    ],
    'apiVersion': [1, '2', null],
    'permissions': [
      ['unknown'],
      [1],
      true,
    ],
    'name': [' ', 'a' * 65],
    'readme': ['../a.md', '/a.md', r'a\b.md', 'C:/a.md', 'docs/../a.md'],
    'icon': [
      '../a.png',
      '/a.svg',
      'icon.exe',
      'dir/unknown',
      'https://example.org/icon.png',
    ],
    'entry': [
      'file.txt',
      '../x.js',
      '/x.js',
      'c:/x.js',
      r'a\b.js',
      './x.js',
      'dir/../x.js',
      'a//x.js',
      'con.js',
      'a.js:x.js',
    ],
    'homepage': [
      'http://localhost',
      'https:example.org',
      'https://user@example.org',
      'https://',
    ],
    'repository': ['git://example.org'],
    'actions': [
      [
        {'id': 'a/b', 'label': 'x'},
      ],
      [
        {'id': 'x', 'label': 'x'},
        {'id': 'x', 'label': 'y'},
      ],
    ],
  };
  for (final e in cases.entries) {
    test('拒绝非法 ${e.key}', () {
      for (final value in e.value) {
        expect(
          () => ExtensionManifest.fromJson({...app, e.key: value}),
          throwsFormatException,
          reason: '$value',
        );
      }
    });
  }
  test('权限去重和 SemVer 预发布及构建元数据', () {
    final m = ExtensionManifest.fromJson({
      ...app,
      'version': '0.9.1-rc.1+build.03',
      'permissions': [
        ...ExtensionPermission.values.map((p) => p.value),
        'storage:kv',
      ],
    });
    expect(m.permissions, ExtensionPermission.values);
    expect(ExtensionManifest.fromJson(m.toJson()).toJson(), m.toJson());
  });
  test('六种设置类型、默认值、必填、边界和选项校验', () {
    final fields = [
      {'type': 'boolean', 'defaultValue': false},
      {'type': 'number', 'min': 0, 'max': 1, 'defaultValue': 1},
      {'type': 'string', 'required': true},
      {
        'type': 'select',
        'options': ['a', 'b'],
        'defaultValue': 'a',
      },
      {
        'type': 'multi_select',
        'options': ['a', 'b'],
      },
      {'type': 'string_list'},
    ];
    final m = ExtensionManifest.fromJson({
      ...app,
      'settings': [
        for (final (i, f) in fields.indexed)
          {'key': 'k$i', 'label': '字段$i', ...f},
      ],
      'actions': [
        {'id': 'run', 'label': '运行', 'confirmText': '继续？'},
      ],
    });
    expect(m.actions.single.confirmText, '继续？');
    expect(m.resolveWithDefaults({'k2': 'ok'}), {
      'k0': false,
      'k1': 1,
      'k2': 'ok',
      'k3': 'a',
    });
    m.validateSettings({
      'k2': 'ok',
      'k1': 0,
      'k4': ['a'],
      'k5': ['x'],
    });
    expect(() => m.validateSettings({}), throwsFormatException);
    for (final bad in [
      {'k0': 0},
      {'k1': 2},
      {'k1': -1},
      {'k1': double.nan},
      {'k2': ''},
      {'k3': 'z'},
      {
        'k4': ['a', 'z'],
      },
      {
        'k4': ['b', 'b'],
      },
      {
        'k5': [1],
      },
      {'other': 1},
    ]) {
      expect(
        () => m.validateSettings({'k2': 'ok', ...bad}),
        throwsFormatException,
      );
    }
  });
  test('拒绝无效设置 schema', () {
    for (final field in [
      {'type': 'number', 'min': 2, 'max': 1},
      {'type': 'string', 'defaultValue': 1},
      {'type': 'select'},
      {'type': 'multi_select', 'options': []},
      {'type': 'boolean', 'key': 'x/y'},
      {'type': 'invalid'},
    ]) {
      expect(
        () => ExtensionSettingField.fromJson({
          'key': 'x',
          'label': 'X',
          ...field,
        }),
        throwsFormatException,
      );
    }
  });
  test('商店版本、唯一性、地址、权限及摘要', () {
    final data = store([]);
    final entry = data['extensions'].first as Map<String, dynamic>;
    for (final value in ['1', 2, 1.0]) {
      expect(
        () => ExtensionStoreIndex.fromJson({...data, 'schemaVersion': value}),
        throwsFormatException,
      );
    }
    expect(
      () => ExtensionStoreIndex.fromJson({
        ...data,
        'extensions': [entry, entry],
      }),
      throwsFormatException,
    );
    for (final patch in [
      {'sha256': 'a' * 63},
      {'sha256': 'z' * 64},
      {'downloadUrl': 'http://localhost/a.zip'},
      {
        'permissions': ['x'],
      },
      {'apiVersion': '2'},
    ]) {
      expect(
        () => ExtensionStoreEntry.fromJson({...entry, ...patch}),
        throwsFormatException,
      );
    }
    ExtensionStoreEntry.fromJson({
      ...entry,
      'downloadUrl': 'http://127.0.0.1/a.zip',
    }, allowInsecureLoopbackForTest: true);
    expect(
      () => ExtensionStoreEntry.fromJson({
        ...entry,
        'downloadUrl': 'http://example.org/a.zip',
      }, allowInsecureLoopbackForTest: true),
      throwsFormatException,
    );
  });
}
