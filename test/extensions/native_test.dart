import 'dart:convert';
import 'dart:io';

import 'package:fl_clash/extensions/installer.dart';
import 'package:fl_clash/extensions/runtime.dart';
import 'package:flutter_test/flutter_test.dart';

import '../plugins/code_forge/support.dart' show initEditorNative;
import 'fixtures.dart';

void main() {
  test('真实 FRB 评估、日志、脱敏上下文与补丁合并', () async {
    await initEditorNative();
    final dir = Directory.systemTemp.createTempSync('rillviago-native-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final input = dir.createTempSync('package-');
    File('${input.path}/manifest.json').writeAsStringSync(
      jsonEncode({
        ...app,
        'entry': 'main.js',
        'permissions': [
          'profile:read_meta',
          'profile:patch',
          'ui:dashboard_card',
        ],
      }),
    );
    File('${input.path}/main.js').writeAsStringSync(r"""
      async function onProfileBuild(ctx) {
        const node = ctx.profileMeta.proxies[0];
        if (node.password || !Object.isFrozen(node) || ctx.kv) throw Error('context');
        console.info(node.name);
        return {prependRules:['DOMAIN,example.org,DIRECT']};
      }
      function onRenderCard() { return {title:'native'}; }
    """);
    final i = ExtensionInstaller.forAppData(dir);
    final preview = await i.installFromDirectory(input, previewOnly: true);
    i.installPreview(preview, grantedPermissions: preview.manifest.permissions);
    final runtime = ExtensionRuntime(i.registry);
    final result = await runtime.applyProfileExtensions({
      'proxies': [
        {'name': 'A', 'password': 'dummy-password'},
      ],
      'rules': ['MATCH,DIRECT'],
    });
    expect(result.reports.single.error, isNull);
    expect(result.reports.single.logs.single.text, 'A');
    expect(result.config['rules'], [
      'DOMAIN,example.org,DIRECT',
      'MATCH,DIRECT',
    ]);
    expect((await runtime.renderExtensionCards())[id]?.title, 'native');
  });
}
