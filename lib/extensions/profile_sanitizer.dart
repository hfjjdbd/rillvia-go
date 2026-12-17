import 'validation.dart';

/// 逐字段重新构造。规则只公开类型和顺序，避免暴露内网域名、路径及参数。
final class ProfileMetaSnapshot {
  final Json _data;
  Json toJson() => _data;

  ProfileMetaSnapshot.fromConfig(Map config)
    : _data = freeze(_snapshot(config));

  static Json _snapshot(Map config) {
    Iterable<Map> rows(String key) =>
        config[key] is List ? (config[key] as List).whereType<Map>() : const [];
    String label(Object? v) =>
        v is String &&
            v.length <= 256 &&
            !RegExp(
              r'://|[\x00-\x1f]|(?:token|password)=',
              caseSensitive: false,
            ).hasMatch(v)
        ? v
        : '';
    String type(Object? v) =>
        v is String && RegExp(r'^[a-zA-Z0-9-]{1,32}$').hasMatch(v) ? v : '';
    final dns = config['dns'] is Map ? config['dns'] as Map : const {};
    return {
      'proxies': [
        for (final p in rows('proxies'))
          {
            'name': label(p['name']),
            'type': type(p['type']),
            'udp': p['udp'] == true,
          },
      ],
      'proxyGroups': [
        for (final g in rows('proxy-groups'))
          {
            'name': label(g['name']),
            'type': type(g['type']),
            'hidden': g['hidden'] == true,
            'proxies': [
              if (g['proxies'] case final List ps)
                for (final p in ps.whereType<String>()) label(p),
            ],
          },
      ],
      'proxyProviders': [
        if (config['proxy-providers'] case final Map providers)
          for (final e in providers.entries)
            if (e.value is Map) {'type': type(e.value['type'])},
      ],
      'rules': [
        if (config['rules'] case final List rules)
          for (final line in rules.take(2000).whereType<String>())
            type(line.split(',').first.trim().toUpperCase()),
      ],
      'dns': {
        'enable': dns['enable'] == true,
        'ipv6': dns['ipv6'] == true,
        'enhancedMode':
            const {
              'fake-ip',
              'redir-host',
              'normal',
            }.contains(dns['enhanced-mode'])
            ? dns['enhanced-mode']
            : null,
      },
    };
  }
}
