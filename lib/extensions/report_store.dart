import 'dart:convert';
import 'dart:io';
import 'package:path/path.dart' as p;
import 'filesystem.dart';
import 'kv_store.dart';
import 'registry.dart';
import 'validation.dart';

const serviceIds = [
  'google',
  'github',
  'youtube',
  'chatgpt',
  'claude',
  'gemini',
  'netflix',
  'disney',
  'prime_video',
  'spotify',
  'tiktok',
  'discord',
  'bilibili',
];
const qualityTypes = [
  'residential',
  'mobile',
  'business',
  'hosting',
  'unknown',
];

// 扩展可以自行定义任意同名字段。只接受已知类型，密文设置连默认值也不读取。
Json filterIntent(Object? raw, {InstalledExtension? extension}) {
  if (raw is! Map) return {};
  final secret = {
    if (extension != null)
      for (final field in extension.manifest.settings)
        if (field.secret) field.key,
  };
  final out = <String, dynamic>{};
  for (final key in [
    'countries',
    'regions',
    'cities',
    'protocols',
    'types',
    'requiredServices',
    'keep',
    'drop',
  ]) {
    final value = raw[key];
    if (secret.contains(key) || value is! List || value.length > 4096) continue;
    if (!value.every(
      (v) =>
          v is String &&
          v.isNotEmpty &&
          v.length <= 128 &&
          !RegExp(r'[\x00-\x1f]').hasMatch(v),
    )) {
      continue;
    }
    if (key == 'types' && !value.every(qualityTypes.contains) ||
        key == 'requiredServices' && !value.every(serviceIds.contains)) {
      continue;
    }
    out[key] = value.whereType<String>().toSet().toList();
  }
  for (final k in ['requireStable', 'excludeHosting', 'keepUnknown', 'exact']) {
    if (!secret.contains(k) && raw[k] is bool) out[k] = raw[k];
  }
  for (final k in ['maxLatencyMs', 'fastestN']) {
    final v = raw[k];
    if (!secret.contains(k) &&
        v is num &&
        v.isFinite &&
        v >= 0 &&
        v <= (k == 'fastestN' ? 4096 : 15000)) {
      out[k] = v.toInt();
    }
  }
  return out;
}

Json groupSettings(InstalledExtension e) {
  final settings = e.settings;
  final hidden = {
    for (final f in e.manifest.settings)
      if (f.secret) f.key,
  };
  final name = settings['groupName'], type = settings['groupType'];
  return {
    if (!hidden.contains('groupName') &&
        name is String &&
        name.trim().isNotEmpty &&
        name.length <= 256)
      'groupName': name.trim(),
    if (!hidden.contains('groupType') &&
        const ['select', 'url-test', 'fallback'].contains(type))
      'groupType': type,
  };
}

class ReportStore {
  static const limit = 16 * 1024 * 1024;
  final Directory dir;
  final ExtensionKvStore _kv;
  ReportStore(Directory root, String id)
    : _kv = ExtensionKvStore(root, id),
      dir = Directory(p.join(root.path, 'reports', identifier(id)));
  File _file(String ref) {
    check(RegExp(r'^r[0-9]{16,20}$').hasMatch(ref), 'reportRef');
    return File(p.join(dir.path, '$ref.json'));
  }

  File get checkpoint => File(p.join(dir.path, 'paused.json'));
  File get receiptFile => File(p.join(dir.path, 'applied.json'));
  Json get applied => readJson(receiptFile, limit, {});
  File _pending(String ref) => File('${_file(ref).path}.pending');
  // 进程在 KV 落盘和提升间退出时，只有 KV 指向的候选可以补交。
  void _recover(String ref) {
    final pending = _pending(ref);
    if (!pending.existsSync()) return;
    directory(dir);
    check(plain(pending.path) == FileSystemEntityType.file, '暂存报告');
    if (_kv.get('reportRef') == ref && !_file(ref).existsSync()) {
      pending.renameSync(_file(ref).path);
    } else {
      pending.deleteSync();
    }
  }

  Json read(String ref) {
    _recover(ref);
    return readJson(_file(ref), limit, {});
  }

  List<String> history() {
    if (!dir.existsSync()) return [];
    for (final f in directory(
      dir,
    ).listSync(followLinks: false).whereType<File>()) {
      final name = p.basename(f.path);
      if (RegExp(r'^r[0-9]{16,20}\.json\.pending$').hasMatch(name)) {
        _recover(name.split('.').first);
      }
    }
    return directory(dir)
        .listSync(followLinks: false)
        .whereType<File>()
        .map((f) => p.basename(f.path))
        .where(RegExp(r'^r[0-9]{16,20}\.json$').hasMatch)
        .map(p.basenameWithoutExtension)
        .toList()
      ..sort((a, b) => b.compareTo(a));
  }

  void commit(Json report, Json updates, List<String> deletes) {
    final ref = text(report['reportRef'], 'reportRef');
    final target = _file(ref), pending = _pending(ref);
    final oldFile = _kv.existingFile();
    final before = _kv.readAll();
    check(updates['reportRef'] == ref && !target.existsSync(), '候选报告');
    atomicJson(pending, report, limit);
    try {
      _kv.apply(updates, deletes);
      try {
        pending.renameSync(target.path);
      } catch (_) {
        if (oldFile == null) {
          _kv.clear();
        } else {
          atomicJson(oldFile, before, ExtensionKvStore.maxBytes);
        }
        rethrow;
      }
    } finally {
      if (pending.existsSync()) pending.deleteSync();
    }
    _prune();
  }

  void save(Json report) =>
      commit(report, {'reportRef': report['reportRef']}, const []);

  void _prune() {
    try {
      for (final old in history().skip(5)) {
        _file(old).deleteSync();
      }
    } on FileSystemException {
      // 提交已完成，下次提交重试清理，不能把已生效引用报告为失败。
    }
  }

  void clearPause() {
    if (plain(checkpoint.path) == FileSystemEntityType.file) {
      checkpoint.deleteSync();
    }
  }

  // 旧版本的 intent 可能含有整份设置。回滚、再次提交时也必须重新投影。
  void record(Json next, Json? previous, {InstalledExtension? extension}) {
    Json project(Json value) => {
      for (final key in [
        'profileRef',
        'generations',
        'templateVersion',
        'reportRef',
        'plan',
        'groups',
        'inline',
        'groupName',
        'groupType',
      ])
        if (value.containsKey(key)) key: value[key],
      'intent': filterIntent(value['intent'], extension: extension),
    };
    atomicJson(receiptFile, {
      'current': project(next),
      if (previous != null) 'previous': project(previous),
      'appliedAt': DateTime.now().toUtc().toIso8601String(),
    }, limit);
  }

  // 只导出定型数据。序号不会跨报告关联，省略来源、精确位置、IP 和所有宿主标识。
  static String export(Json report, {bool markdown = false}) {
    final rows = <Json>[];
    for (final r in (report['rows'] as List).cast<Json>()) {
      final code = r['countryCode'];
      final quality = r['quality']?['type'];
      rows.add({
        'index': rows.length + 1,
        'ok': r['ok'] == true,
        'stable': r['stable'] == true,
        'country': code is String && RegExp(r'^[A-Z]{2}$').hasMatch(code)
            ? code
            : 'unknown',
        'connect204Ms': r['connect204Ms'] is int ? r['connect204Ms'] : null,
        'quality': qualityTypes.contains(quality) ? quality : 'unknown',
        'services': {
          for (final s in r['services'] ?? [])
            if (serviceIds.contains(s['serviceId']) &&
                const [
                  'ok',
                  'unknown',
                  'restricted',
                  'blocked',
                ].contains(s['status']))
              s['serviceId']: s['status'],
        },
      });
    }
    if (!markdown) return jsonEncode({'rows': rows});
    return [
      '# 匿名出口报告',
      '|序号|连通|稳定|国家|204 ms|类型|服务|',
      '|---|---|---|---|---|---|---|',
      for (final r in rows) '|${r.values.join("|")}|',
    ].join('\n');
  }
}

class ReportFilter {
  final List<Json> rows;
  final Json intent;
  final reasons = <String, String>{};
  final selected = <Json>[];
  ReportFilter(this.rows, Json raw) : intent = filterIntent(raw) {
    final keep = values('keep').toSet(), drop = values('drop').toSet();
    final regular = <Json>[];
    final order = <String, int>{};
    for (final row in rows) {
      final String key = row['nodeRef'];
      order[key] = order.length;
      final reason = row['ok'] != true
          ? '连通或地区核验失败'
          : drop.contains(key)
          ? '手动排除'
          : keep.contains(key)
          ? '手动保留'
          : _reason(row);
      reasons[key] = reason;
      if (reason == '手动保留') selected.add(row);
      if (reason == '入选') regular.add(row);
    }
    final n = intent['fastestN'] is int ? intent['fastestN'] : 0;
    int compare(Json a, Json b) {
      if (n > 0) {
        final d = (a['connect204Ms'] as int).compareTo(b['connect204Ms']);
        if (d != 0) return d;
      }
      return order[a['nodeRef']]!.compareTo(order[b['nodeRef']]!);
    }

    if (n > 0) regular.sort(compare);
    for (final r in regular) {
      if (n <= 0 || selected.length < n) {
        selected.add(r);
      } else {
        reasons[r['nodeRef']] = '超出最快 $n 条';
      }
    }
    selected.sort(compare);
  }
  List<String> values(String key) => switch (intent[key]) {
    List list => list.whereType<String>().toList(),
    _ => [],
  };
  bool matches(Json row, String key) {
    final list = values(key);
    final field = const {
      'countries': 'countryCode',
      'regions': 'region',
      'cities': 'city',
      'protocols': 'protocol',
    }[key]!;
    final v = (row[field] ?? '').toString().toLowerCase();
    return list.isEmpty ||
        list.any(
          (s) =>
              intent['exact'] != true && (key == 'regions' || key == 'cities')
              ? v.contains(s.trim().toLowerCase())
              : v == s.trim().toLowerCase(),
        );
  }

  Map<String, int> options(String key) {
    final counts = <String, int>{};
    for (final r in rows) {
      if (r['ok'] != true ||
          key != 'countryCode' && !matches(r, 'countries') ||
          key == 'city' && !matches(r, 'regions')) {
        continue;
      }
      final String v = r[key] ?? '';
      if (v.isNotEmpty) counts[v] = (counts[v] ?? 0) + 1;
    }
    return counts;
  }

  String _reason(Json row) {
    for (final k in ['countries', 'regions', 'cities', 'protocols']) {
      if (!matches(row, k)) return k == 'protocols' ? '协议不符' : '地区不符';
    }
    if (intent['requireStable'] == true && row['stable'] != true) {
      return '出口不稳定';
    }
    if (row['connect204Ms'] > (intent['maxLatencyMs'] ?? 15000)) return '延迟超限';
    final type = row['quality']?['type'] ?? 'unknown';
    final allowed = values('types');
    if (type == 'unknown') {
      if (intent['keepUnknown'] == false) return '未知类型（手动排除）';
    } else if (type == 'hosting' && intent['excludeHosting'] == true ||
        allowed.isNotEmpty && !allowed.contains(type)) {
      return 'IP 类型不符';
    }
    for (final id in values('requiredServices')) {
      if (!(row['services'] as List).any(
        (s) => s['serviceId'] == id && s['status'] == 'ok',
      )) {
        return '$id 未通过';
      }
    }
    return '入选';
  }

  List<Json> search(String term) => rows
      .where(
        (r) => [
          r['label'],
          r['countryCode'],
          r['region'],
          r['city'],
          r['protocol'],
        ].join(' ').toLowerCase().contains(term.trim().toLowerCase()),
      )
      .toList();
  List<String> get keys => [for (final r in selected) r['nodeRef'] as String];
  Map<String, List<String>> get groups {
    final out = <String, List<String>>{};
    for (final r in selected) {
      (out[r['sourceRef']] ??= []).add(r['nodeRef']);
    }
    return out;
  }

  Json diff(Map before) {
    final prev = before.values.expand((v) => List<String>.from(v)).toSet();
    final next = keys.toSet(), after = groups;
    return {
      'before': prev.length,
      'after': next.length,
      'added': next.difference(prev).toList(),
      'removed': prev.difference(next).toList(),
      'defaults': {
        for (final k in {...before.keys, ...after.keys})
          if ((before[k] as List?)?.firstOrNull != after[k]?.firstOrNull)
            k: [(before[k] as List?)?.firstOrNull, after[k]?.firstOrNull],
      },
      'single': after.values.where((v) => v.length == 1).length,
    };
  }
}
