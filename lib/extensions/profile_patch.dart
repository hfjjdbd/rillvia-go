import 'scope.dart';
import 'validation.dart';

String boundedText(Object? raw, String key, int max) {
  final s = text(raw, key);
  check(s.length <= max && !RegExp(r'[\x00-\x1f\x7f-\x9f]').hasMatch(s), key);
  return s;
}

List<String> _strings(
  Object? raw,
  String key, {
  int count = 500,
  int length = 2048,
  bool required = false,
}) {
  final list = array(raw, key);
  check(list.length <= count && (!required || list.isNotEmpty), key);
  return [for (final s in list) boundedText(s, key, length)];
}

Json _group(Json g) {
  only(
    g,
    'name type proxies url interval tolerance lazy hidden filter exclude-filter',
  );
  boundedText(g['name'], 'name', 256);
  check(
    const {
      'select',
      'url-test',
      'fallback',
      'load-balance',
    }.contains(g['type']),
    'type',
  );
  _strings(g['proxies'], 'proxies', length: 256, required: true, count: 4096);
  for (final k in ['filter', 'exclude-filter']) {
    if (g.containsKey(k)) boundedText(g[k], k, 512);
  }
  if (g.containsKey('url')) {
    final url = boundedText(g['url'], 'url', 2048);
    webUrl(url.startsWith('http://') ? 'https://${url.substring(7)}' : url);
  }
  for (final k in ['interval', 'tolerance']) {
    if (g.containsKey(k)) {
      final n = typed<int>(g[k], k);
      check(n >= (k == 'interval' ? 1 : 0) && n <= 2147483647, k);
    }
  }
  for (final k in ['lazy', 'hidden']) {
    if (g.containsKey(k)) typed<bool>(g[k], k);
  }
  return g;
}

void _resolver(Object? raw) {
  final value = boundedText(raw, 'DNS', 1024);
  check(!RegExp(r'[\s@\\]').hasMatch(value), 'DNS');
  if (value.contains('://')) {
    final uri = Uri.parse(value);
    check(
      const {
            'tls',
            'tcp',
            'udp',
            'https',
            'quic',
            'h3',
            'system',
          }.contains(uri.scheme) &&
          (uri.host.isNotEmpty || value == 'system://'),
      'DNS',
    );
  } else {
    check(RegExp(r'^[a-zA-Z0-9.:\[\]-]+$').hasMatch(value), 'DNS');
  }
}

List<String> _resolvers(Object? raw) {
  final values = _strings(raw, 'DNS', count: 32, required: true);
  values.forEach(_resolver);
  return values;
}

Json _dns(Json dns) {
  only(dns, 'nameserverPolicy nameserver fallback respectRules');
  final policy = <String, dynamic>{};
  if (dns.containsKey('nameserverPolicy')) {
    final entries = object(dns['nameserverPolicy']);
    check(entries.length <= 500, 'nameserverPolicy');
    for (final e in entries.entries) {
      final k = boundedText(e.key, 'DNS key', 256);
      check(
        RegExp(r'^[a-zA-Z0-9_.*+:-]+$').hasMatch(k) &&
            !{'__proto__', 'constructor', 'prototype'}.contains(k),
        'DNS key',
      );
      if (e.value is String) {
        _resolver(e.value);
        policy[k] = e.value;
      } else {
        policy[k] = _resolvers(e.value);
      }
    }
  }
  return {
    if (policy.isNotEmpty) 'nameserver-policy': policy,
    for (final k in ['nameserver', 'fallback'])
      if (dns.containsKey(k)) k: _resolvers(dns[k]),
    if (dns.containsKey('respectRules'))
      'respect-rules': typed<bool>(dns['respectRules'], 'respectRules'),
  };
}

final class ExtensionBuildReceipt {
  final String groupName, sourceRef;
  final List<String> members;
  final int added, removed;
  final bool repaired;
  ExtensionBuildReceipt(
    this.groupName,
    this.sourceRef,
    this.members,
    List<String> before,
    this.repaired,
  ) : added = members.toSet().difference(before.toSet()).length,
      removed = before.toSet().difference(members.toSet()).length;
  Json toJson() => {
    'groupName': groupName,
    'sourceRef': sourceRef,
    'selected': members.length,
    'added': added,
    'removed': removed,
    'repaired': repaired,
  };
}

Json _selection(Json raw) {
  only(
    raw,
    'groupName groupType sourceRef nodeRefs hidden url interval tolerance',
  );
  final name = boundedText(raw['groupName'], 'groupName', 256);
  check(
    name == name.trim() &&
        !name.contains(',') &&
        !const {
          'GLOBAL',
          'DIRECT',
          'PASS',
          'REJECT',
          'REJECT-DROP',
          'COMPATIBLE',
          'DEFAULT',
          'DNS',
          'PASS-RULE',
          'REMATCH',
        }.contains(name.toUpperCase()),
    '保留组名',
  );
  check(
    const {'fallback', 'select', 'url-test'}.contains(raw['groupType']),
    'groupType',
  );
  boundedText(raw['sourceRef'], 'sourceRef', 128);
  final refs = _strings(raw['nodeRefs'], 'nodeRefs', count: 4096, length: 128);
  check(refs.toSet().length == refs.length, '重复节点');
  _group({
    'name': name,
    'type': raw['groupType'],
    'proxies': ['DIRECT'],
    for (final k in ['url', 'interval', 'tolerance', 'hidden'])
      if (raw.containsKey(k)) k: raw[k],
  });
  return freeze(raw);
}

// Mihomo 按反引号拆分，再按表达式顺序选取。严格锚定并编码分隔符。
String _exact(String name) =>
    r'\A' + RegExp.escape(name).replaceAll('`', r'\x60') + r'\z';

final class ProfilePatch {
  final List<String> prependRules, appendRules, warnings;
  final List<Json> upsertProxyGroups, providerSelections;
  final Json patchDns;

  ProfilePatch._(
    this.prependRules,
    this.appendRules,
    this.warnings,
    this.upsertProxyGroups,
    this.patchDns,
    this.providerSelections,
  );
  factory ProfilePatch.fromJson(Json raw, {bool allowSelections = false}) {
    only(
      raw,
      'prependRules appendRules warnings upsertProxyGroups patchDns${allowSelections ? ' providerSelections' : ''}',
    );
    List<dynamic> items(String k) =>
        raw.containsKey(k) ? array(raw[k], k) : const [];
    final groups = items('upsertProxyGroups');
    check(groups.length <= 128, 'upsertProxyGroups');
    final selections = items('providerSelections');
    check(selections.length <= 16, 'providerSelections');
    return ProfilePatch._(
      _strings(items('prependRules'), 'prependRules'),
      _strings(items('appendRules'), 'appendRules'),
      _strings(items('warnings'), 'warnings', count: 64, length: 512),
      unique(
        groups.map((g) => _group(freeze(object(g)))),
        (Json g) => g['name'],
      ),
      raw.containsKey('patchDns') ? _dns(object(raw['patchDns'])) : {},
      unique(
        selections.map((g) => _selection(object(g))),
        (Json g) => g['groupName'],
      ),
    );
  }

  ({
    Json config,
    List<String> warnings,
    List<ExtensionBuildReceipt> receipts,
    Map<String, String> repairs,
  })
  apply(
    Json base, {
    ProviderScope? scope,
    Map<String, String> selectedMap = const {},
    Map<String, ExtensionBuildReceipt> previous = const {},
    Set<String> protectedGroups = const {},
    bool rejectOverwrite = false,
    Json? bindings,
  }) {
    final receipts = <ExtensionBuildReceipt>[];
    final repairs = <String, String>{};
    check(
      !upsertProxyGroups.any((g) => protectedGroups.contains(g['name'])),
      '受管组冲突',
    );
    final out = {...base};
    final notes = [...warnings];
    if (prependRules.isNotEmpty || appendRules.isNotEmpty) {
      final rules = List<String>.from(base['rules'] ?? const []);
      String match(String rule) {
        final parts = rule.split(',');
        if (parts.last == 'no-resolve') parts.removeLast();
        if (parts.length > 1) parts.removeLast();
        return parts.join(',');
      }

      final seen = rules.map(match).toSet();
      for (final rule in [...prependRules, ...appendRules]) {
        if (!seen.add(match(rule)) && notes.length < 128) {
          notes.add('规则冲突或重复 · $rule');
        }
      }
      if (appendRules.isNotEmpty && rules.any((s) => s.startsWith('MATCH,'))) {
        notes.add('追加规则位于 MATCH 之后');
      }
      out['rules'] = [...prependRules, ...rules, ...appendRules];
    }
    if (upsertProxyGroups.isNotEmpty) {
      final groups = [...?base['proxy-groups'] as List?];
      for (final g in upsertProxyGroups) {
        final i = groups.indexWhere((e) => e['name'] == g['name']);
        if (i < 0) {
          groups.add(g);
        } else {
          check(!rejectOverwrite, '同名策略组冲突，拒绝覆盖现有策略组');
          notes.add('覆盖同名策略组 · ${g['name']}');
          groups[i] = g;
        }
      }
      out['proxy-groups'] = groups;
    }
    if (providerSelections.isNotEmpty) {
      if (scope == null) throw const FormatException('来源未授权');
      final groups = [...?out['proxy-groups'] as List?];
      final used = {
        for (final p in (base['proxies'] as List? ?? const []).whereType<Map>())
          p['name'],
        for (final g in groups.whereType<Map>()) g['name'],
        for (final src in scope.sources.values) ...src.names.values,
      };
      for (final s in providerSelections) {
        final name = s['groupName'] as String;
        check(used.add(name), '组名冲突');
        final src = scope.source(s['sourceRef']);
        final refs = List<String>.from(s['nodeRefs']);
        final before = previous[name];
        final members = refs.isEmpty
            ? <String>[]
            : [
                for (final t in scope.resolve(src.ref, refs))
                  t['proxyName'] as String,
              ];
        final pick = selectedMap[name];
        final priorSource =
            before?.sourceRef ?? bindings?[scope.groupRef(name)];
        final rebound =
            (bindings != null || before != null) && priorSource != src.ref;
        if (members.isNotEmpty &&
            pick != null &&
            (rebound || !members.contains(pick))) {
          repairs[name] = members.first;
          notes.add(rebound ? '$name · 来源已变更，改选首项' : '$name · 原选择已淘汰，改选首项');
        }
        receipts.add(
          ExtensionBuildReceipt(
            name,
            src.ref,
            members,
            before?.sourceRef == src.ref ? before!.members : const [],
            repairs.containsKey(name),
          ),
        );
        if (members.isEmpty) {
          notes.add('$name · 空选集，跳过生成');
          continue;
        }
        if (members.length == 1 && s['groupType'] == 'fallback') {
          notes.add('$name · 仅有一个成员，无备用节点');
        }
        groups.add({
          'name': name,
          'type': s['groupType'],
          'use': [src.name],
          'empty-fallback': 'REJECT',
          'rillvia-generation': src.coreGeneration,
          'filter': members.map(_exact).join('`'),
          'hidden': s['hidden'] ?? false,
          for (final k in ['url', 'interval', 'tolerance'])
            if (s.containsKey(k)) k: s[k],
        });
      }
      if (receipts.any((r) => r.members.isNotEmpty)) {
        out['proxy-groups'] = groups;
      }
    }
    if (patchDns.isNotEmpty) {
      final dns = Map<String, dynamic>.from(base['dns'] ?? const {});
      out['dns'] = {
        ...dns,
        ...patchDns,
        if (patchDns['nameserver-policy'] case final Map policy)
          'nameserver-policy': {
            ...?dns['nameserver-policy'] as Map?,
            ...policy,
          },
      };
    }
    return (config: out, warnings: notes, receipts: receipts, repairs: repairs);
  }
}
