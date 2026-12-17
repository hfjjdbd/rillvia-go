import 'dart:io';
import 'package:fl_clash/core/method.dart';
import 'package:fl_clash/extensions/runtime.dart';
import 'package:fl_clash/extensions/installer.dart';
import 'package:fl_clash/extensions/card_model.dart';
import 'package:fl_clash/extensions/manifest.dart';
import 'package:flutter_test/flutter_test.dart';

const id = 'dev.rillvia.go.quota-guard';

void main() {
  test('月账本只白名单返回，远程与本机完全分离', () {
    final row = publicLedger({
      'upload': 1,
      'download': 2,
      'periodStart': 3,
      'periodEnd': 4,
      'resetDay': 1,
      'complete': true,
      'ticket': 'private',
      'ip': 'private',
      'remote': {
        'upload': 100,
        'download': 200,
        'total': 400,
        'expire': 500,
        'url': 'private',
      },
    }, 'ref');
    expect(row['upload'] + row['download'], 3);
    expect(row['remote']['download'], 200);
    expect(row.toString(), isNot(contains('private')));
  });
  test('限权、逐组锁、冷却、升级重新授权与安全模式', () async {
    final dir = Directory.systemTemp.createTempSync('ledger-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final i = ExtensionInstaller.forAppData(dir);
    Future<ExtensionInstallPreview> preview() => i.installFromDirectory(
      Directory('extensions/quota-guard').absolute,
      previewOnly: true,
    );
    final p = await preview();
    i.installPreview(p, grantedPermissions: p.manifest.permissions);
    final m = p.manifest.toJson();
    for (final t in [
      {'type': 'invalid', 'actionId': 'refresh_ledger'},
      {'type': 'schedule_due', 'actionId': 'missing'},
    ]) {
      expect(
        () => ExtensionManifest.fromJson({
          ...m,
          'triggers': [t],
        }),
        throwsFormatException,
      );
    }
    final bar = {
      'label': 'a',
      'usedText': '1',
      'limitText': '2',
      'ratio': 0.5,
      'tone': 'warning',
    };
    for (final bars in [
      List.filled(9, bar),
      [
        {...bar, 'ratio': 1.1},
      ],
      [
        {...bar, 'tone': 'raw'},
      ],
    ]) {
      expect(
        () => ExtensionCardModel.fromJson({
          'title': 'a',
          'bars': bars,
        }, p.manifest),
        throwsFormatException,
      );
    }
    i.registry.configure(
      id,
      settings: {
        'targetGroup': 'G',
        'backupMember': 'B',
        'enableAutoSwitch': true,
        'cooldownMinutes': 1,
      },
    );
    var calls = 0, complete = true;
    final r = ExtensionRuntime(
      i.registry,
      ledgerRpc: (method, args) async {
        if (method == CoreMethod.extensionSelect) {
          calls++;
          expect(args['expectedRouteVersion'], 9);
          return {'status': 'switched'};
        }
        return {
          'complete': complete,
          'upload': 95 * 1073741824,
          'download': 0,
          'ticket': 't',
          'routeVersion': 9,
          'resetDay': 1,
          'selected': 'A',
        };
      },
    );
    final b = await r.applyProfileExtensions({
      'proxy-groups': [
        {
          'name': 'G',
          'type': 'select',
          'proxies': ['A', 'B'],
        },
        {'name': 'GLOBAL', 'type': 'select'},
      ],
      'proxy-providers': {
        'sample': {'type': 'file'},
      },
    });
    final guard = r.ledger,
        scope = b.snapshot!.scopes[id]!,
        e = i.registry.find(id)!;
    var now = DateTime(2026, 1, 1);
    guard.clock = () => now;
    Future<String> attempt([String member = 'B']) => guard.select(e, scope, {
      'sourceRef': scope.sources.keys.first,
      'groupName': 'G',
      'memberName': member,
    }, () => !i.registry.safeMode);
    expect(guard.groups, ['G']);
    expect(await attempt(), 'not_authorized');
    guard.authorize(e, 'G', true);
    expect(await attempt('DIRECT'), 'not_authorized');
    guard.manual(0, 'G');
    expect(await attempt(), 'manual_locked');
    guard.manual(0, 'G', locked: false);
    complete = false;
    expect(await attempt(), 'ledger_incomplete');
    complete = true;
    expect(await attempt(), 'switched');
    now = now.add(const Duration(minutes: 4));
    expect(await attempt(), 'cooldown');
    now = now.add(const Duration(minutes: 1));
    expect(await attempt(), 'switched');
    expect(calls, 2);
    final next = await preview();
    expect(next.requiresReconsent, isTrue);
    expect(() => i.installPreview(next), throwsStateError);
    i.setSafeMode(true);
    await guard.checkTriggers(remind: (_) => fail('安全模式触发'));
    expect(await attempt(), 'not_authorized');
  });
}
