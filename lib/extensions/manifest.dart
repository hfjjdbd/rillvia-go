import 'validation.dart';

enum ExtensionPermission {
  directFallback('network:direct_fallback'),
  networkChange('events:network_change'),
  smartEntryDns('network:smart_entry_dns'),
  trafficReadLedger('traffic:read_ledger'),
  proxySelectGroup('proxy:select_group'),
  profileReadMeta('profile:read_meta'),
  profilePatch('profile:patch'),
  providersReadMeta('providers:read_meta'),
  providersSelectGroup('providers:select_group'),
  coreProbeServices('core:probe_services'),
  coreProbeIpQuality('core:probe_ip_quality'),
  coreProbeEgress('core:probe_egress'),
  storageKv('storage:kv'),
  uiDashboardCard('ui:dashboard_card');

  final String value;
  const ExtensionPermission(this.value);
  static List<ExtensionPermission> parse(Object? raw) {
    final set = <ExtensionPermission>{};
    for (final item in array(raw, 'permissions')) {
      set.add(
        values.firstWhere(
          (p) => p.value == item,
          orElse: () => throw const FormatException('未知权限'),
        ),
      );
    }
    return List.unmodifiable(set);
  }
}

String _key(Object? raw) {
  final key = text(raw, 'key');
  check(RegExp(r'^[a-zA-Z0-9_.-]+$').hasMatch(key), 'key');
  return key;
}

num? _bound(Json json, String key) =>
    json.containsKey(key) ? typed<num>(json[key], key) : null;

final class ExtensionSettingField {
  final String key, label, type;
  final String? description, placeholder, section;
  final bool multiline, secret;
  final Object? defaultValue;
  final List<String> options;
  final num? min, max;
  final bool required;
  final Json _json;

  ExtensionSettingField.fromJson(Json json)
    : _json = freeze(json),
      key = _key(json['key']),
      label = text(json['label'], 'label'),
      description = optional(json, 'description'),
      placeholder = optional(json, 'placeholder'),
      section = optional(json, 'section'),
      multiline =
          json.containsKey('multiline') &&
          typed<bool>(json['multiline'], 'multiline'),
      secret =
          json.containsKey('secret') && typed<bool>(json['secret'], 'secret'),
      type = text(json['type'], 'type'),
      defaultValue = freeze(json['defaultValue']),
      options = List.unmodifiable(
        array(
          json.containsKey('options') ? json['options'] : [],
          'options',
        ).map((e) => text(e, 'option')),
      ),
      min = _bound(json, 'min'),
      max = _bound(json, 'max'),
      required = json.containsKey('required')
          ? typed<bool>(json['required'], 'required')
          : false {
    only(
      json,
      'key label description type defaultValue options min max required placeholder section multiline secret',
    );
    check(!multiline || type == 'string', 'multiline');
    check(!secret || type == 'string', 'secret');
    check(!secret || !multiline, 'secret/multiline');
    final choice = type == 'select' || type == 'multi_select';
    check(
      choice ||
          const {'boolean', 'string', 'number', 'string_list'}.contains(type),
      'type',
    );
    check(
      choice
          ? options.isNotEmpty && options.toSet().length == options.length
          : !json.containsKey('options'),
      'options',
    );
    check(
      (min == null && max == null) ||
          type == 'number' && (min == null || max == null || min! <= max!),
      'min/max',
    );
    if (json.containsKey('defaultValue')) validate(defaultValue);
  }

  void validate(Object? value) {
    check(switch (type) {
      'boolean' => value is bool,
      'number' =>
        value is num &&
            value.isFinite &&
            (min == null || value >= min!) &&
            (max == null || value <= max!),
      'string' => value is String && (!required || value.trim().isNotEmpty),
      'select' => value is String && options.contains(value),
      'multi_select' || 'string_list' =>
        value is List &&
            (!required || value.isNotEmpty) &&
            value.every((v) => v is String) &&
            (type == 'string_list' ||
                value.toSet().length == value.length &&
                    value.every(options.contains)),
      _ => false,
    }, key);
  }

  Json toJson() => _json;
}

final class ExtensionActionDef {
  final String id, label;
  final String? description, confirmText;
  final Json _json;
  ExtensionActionDef.fromJson(Json json)
    : _json = freeze(json),
      id = _key(json['id']),
      label = text(json['label'], 'label'),
      description = optional(json, 'description'),
      confirmText = optional(json, 'confirmText') {
    only(json, 'id label description confirmText');
  }
  Json toJson() => _json;
}

// 这些字段由宿主读取，不能由清单改变语义或放宽取值。
const _quotaRanges = <String, (num, num)>{
  'monthlyQuotaGiB': (0, 8589934591),
  'warnPercent': (1, 99),
  'criticalPercent': (1, 100),
  'switchPercent': (1, 100),
  'resetDay': (1, 28),
  'cooldownMinutes': (1, 1440),
};
String? _quotaType(String key) => switch (key) {
  'enableAutoSwitch' => 'boolean',
  'targetGroup' || 'backupMember' => 'string',
  _ => _quotaRanges.containsKey(key) ? 'number' : null,
};
void validateQuotaValues(Json values) {
  for (final entry in values.entries) {
    final k = entry.key, v = entry.value;
    switch (_quotaType(k)) {
      case 'number':
        final (min, max) = _quotaRanges[k]!;
        check(
          v is num &&
              v.isFinite &&
              v >= min &&
              v <= max &&
              (k == 'monthlyQuotaGiB' || v == v.toInt()),
          k,
        );
      case 'boolean':
        check(v is bool, k);
      case 'string':
        check(v is String, k);
    }
  }
}

int? parseClockSeconds(String value) {
  final match = RegExp(
    r'^([01]\d|2[0-3]):([0-5]\d)(?::([0-5]\d))?$',
  ).firstMatch(value.trim());
  if (match == null) return null;
  final h = int.parse(match.group(1)!);
  final m = int.parse(match.group(2)!);
  final s = match.group(3) == null ? 0 : int.parse(match.group(3)!);
  return h * 3600 + m * 60 + s;
}

const directWeekdayCodes = <String, int>{
  'sun': 0,
  'mon': 1,
  'tue': 2,
  'wed': 3,
  'thu': 4,
  'fri': 5,
  'sat': 6,
};

final class ExtensionManifest {
  final String id, name, version, apiVersion, entry, description;
  final List<ExtensionPermission> permissions;
  final String? author, license, readme, icon;
  String? get iconPath => icon != null && icon!.contains('.') ? icon : null;
  final Uri? homepage, repository;
  final List<ExtensionSettingField> settings;
  final List<ExtensionActionDef> actions;
  final List<Json> triggers;

  ExtensionManifest.fromJson(Json json)
    : id = identifier(json['id']),
      name = displayName(json['name']),
      version = semver(json['version']),
      apiVersion = api(json['apiVersion']),
      entry = relativePath(json['entry']),
      description = text(json['description'], 'description'),
      permissions = ExtensionPermission.parse(json['permissions']),
      author = optional(json, 'author'),
      readme = json.containsKey('readme') ? relativePath(json['readme']) : null,
      icon = json.containsKey('icon') ? relativePath(json['icon']) : null,
      license = optional(json, 'license'),
      homepage = json.containsKey('homepage') ? webUrl(json['homepage']) : null,
      repository = json.containsKey('repository')
          ? webUrl(json['repository'])
          : null,
      settings = unique(
        array(
          json.containsKey('settings') ? json['settings'] : [],
          'settings',
        ).map((v) => ExtensionSettingField.fromJson(object(v))),
        (f) => f.key,
      ),
      triggers = unique(
        array(
          json['triggers'] ?? [],
          'triggers',
        ).map((v) => freeze(object(v)) as Json),
        (t) => text(t['type'], 'type'),
      ),
      actions = unique(
        array(
          json.containsKey('actions') ? json['actions'] : [],
          'actions',
        ).map((v) => ExtensionActionDef.fromJson(object(v))),
        (a) => a.id,
      ) {
    only(
      json,
      'id name version apiVersion entry description permissions author license homepage repository readme icon settings actions triggers',
    );
    for (final t in triggers) {
      only(t, 'type actionId');
      check(
        const {
              'network_change',
              'quota_threshold',
              'schedule_due',
              'provider_changed',
            }.contains(t['type']) &&
            actions.any((a) => a.id == t['actionId'] && a.confirmText == null),
        'triggers',
      );
      if (t['type'] == 'network_change') {
        check(
          permissions.contains(ExtensionPermission.networkChange),
          'events:network_change',
        );
      }
      if (t['type'] == 'quota_threshold') {
        check(
          permissions.contains(ExtensionPermission.trafficReadLedger),
          'traffic:read_ledger',
        );
      }
      if (t['type'] == 'provider_changed') {
        check(
          permissions.contains(ExtensionPermission.providersReadMeta),
          'providers:read_meta',
        );
      }
    }
    if (permissions.contains(ExtensionPermission.directFallback)) {
      for (final f in settings) {
        switch (f.key) {
          case 'directMode':
            check(
              f.type == 'select' &&
                  f.options.every(const {'auto', 'day', 'night'}.contains),
              f.key,
            );
          case 'restrictWeekdays':
            check(
              f.type == 'multi_select' &&
                  f.options.every(directWeekdayCodes.containsKey),
              f.key,
            );
          case 'restrictStart':
          case 'restrictEnd':
            check(
              f.type == 'string' &&
                  (f.defaultValue == null ||
                      f.defaultValue is String &&
                          parseClockSeconds(f.defaultValue as String) != null),
              f.key,
            );
          case 'selectionTimeoutMs':
            check(
              f.type == 'number' &&
                  (f.min ?? 0) >= 500 &&
                  (f.max ?? 6000) <= 5000,
              f.key,
            );
        }
      }
    }
    if (permissions.contains(ExtensionPermission.smartEntryDns)) {
      for (final f in settings) {
        switch (f.key) {
          case 'template':
            check(
              f.type == 'select' &&
                  f.options.every(
                    const {'public', 'dedicated', 'private'}.contains,
                  ),
              f.key,
            );
          case 'allowEcs':
          case 'allowDot':
            check(f.type == 'boolean' && f.defaultValue != true, f.key);
          case 'budgetMs':
            check(
              f.type == 'number' &&
                  (f.min ?? 0) >= 1000 &&
                  (f.max ?? 11000) <= 10000,
              f.key,
            );
        }
      }
    }
    if (permissions.contains(ExtensionPermission.trafficReadLedger)) {
      for (final field in settings) {
        final type = _quotaType(field.key);
        if (type == null) continue;
        check(field.type == type, field.key);
        if (field.defaultValue != null) {
          validateQuotaValues({field.key: field.defaultValue});
        }
        if (_quotaRanges[field.key] case final bounds?) {
          check(
            (field.min ?? bounds.$1) >= bounds.$1 &&
                (field.max ?? bounds.$2) <= bounds.$2,
            field.key,
          );
        }
      }
      check(
        permissions.contains(ExtensionPermission.providersReadMeta),
        'providers:read_meta',
      );
    }
    if (permissions.contains(ExtensionPermission.proxySelectGroup)) {
      check(
        permissions.contains(ExtensionPermission.trafficReadLedger),
        'traffic:read_ledger',
      );
    }
    if (icon case final value?) {
      check(
        RegExp(r'^[A-Za-z][A-Za-z0-9_-]{0,63}$').hasMatch(value) ||
            RegExp(
              r'(?:^|/)[^/]+[.](png|svg)$',
              caseSensitive: false,
            ).hasMatch(value),
        'icon',
      );
    }
    check(entry.endsWith('.js') && entry.split('/').last.length > 3, 'entry');
  }

  void validateSettings(Json values) {
    check(
      values.keys.every((key) => settings.any((field) => field.key == key)),
      '未知设置',
    );
    if (permissions.contains(ExtensionPermission.trafficReadLedger)) {
      validateQuotaValues(values);
    }
    if (permissions.contains(ExtensionPermission.directFallback)) {
      for (final key in ['restrictStart', 'restrictEnd']) {
        if (values.containsKey(key)) {
          final v = values[key];
          check(v is String && parseClockSeconds(v) != null, key);
        }
      }
    }
    for (final field in settings) {
      if (values.containsKey(field.key)) {
        field.validate(values[field.key]);
      } else {
        check(!field.required || field.defaultValue != null, field.key);
      }
    }
  }

  Json resolveWithDefaults(Json values) {
    validateSettings(values);
    return freeze(<String, dynamic>{
      for (final f in settings)
        if (f.defaultValue != null) f.key: f.defaultValue,
      ...values,
    });
  }

  Json toJson() => {
    'id': id,
    'name': name,
    'version': version,
    'apiVersion': apiVersion,
    'entry': entry,
    'description': description,
    'permissions': [for (final p in permissions) p.value],
    if (author != null) 'author': author,
    if (readme != null) 'readme': readme,
    if (icon != null) 'icon': icon,
    if (license != null) 'license': license,
    if (homepage != null) 'homepage': homepage.toString(),
    if (repository != null) 'repository': repository.toString(),
    'settings': [for (final f in settings) f.toJson()],
    if (triggers.isNotEmpty) 'triggers': triggers,
    'actions': [for (final a in actions) a.toJson()],
  };
}
