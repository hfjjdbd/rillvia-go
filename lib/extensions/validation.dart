import 'dart:convert';
import 'dart:io';

typedef Json = Map<String, dynamic>;

void check(bool ok, String field) {
  if (!ok) throw FormatException('无效或不支持的 $field');
}

Json object(Object? value) {
  if (value is! Json) throw const FormatException('需要 JSON 对象');
  return value;
}

List<dynamic> array(Object? value, String field) {
  if (value is! List) throw FormatException('需要数组 $field');
  return value;
}

String text(Object? value, String field) {
  if (value is! String || value.trim().isEmpty) {
    throw FormatException('需要非空字符串 $field');
  }
  return value;
}

String? optional(Json json, String key) =>
    json.containsKey(key) ? text(json[key], key) : null;

T typed<T>(Object? value, String field) {
  if (value is! T) throw FormatException('类型错误 $field');
  return value;
}

void only(Json json, String fields) {
  final allowed = fields.split(' ').toSet();
  check(json.keys.every(allowed.contains), '字段');
}

List<T> unique<T>(Iterable<T> items, String Function(T) key) {
  final seen = <String>{};
  return List.unmodifiable(
    items.map((item) {
      check(seen.add(key(item)), '重复字段 ${key(item)}');
      return item;
    }),
  );
}

dynamic freeze(Object? value) => switch (value) {
  Json obj => Map<String, dynamic>.unmodifiable(
    obj.map((k, v) => MapEntry(k, freeze(v))),
  ),
  List list => List.unmodifiable(list.map(freeze)),
  null || bool() || String() => value,
  num n when n.isFinite => n,
  _ => throw const FormatException('非法 JSON 值'),
};

String identifier(Object? raw) {
  final id = text(raw, 'id');
  check(RegExp(r'^[a-z0-9]+(\.[a-z0-9-]+){2,}$').hasMatch(id), 'id');
  relativePath(id);
  return id;
}

String relativePath(Object? raw) {
  final path = text(raw, 'path');
  final reserved = RegExp(
    r'^(con|prn|aux|nul|com[1-9¹²³]|lpt[1-9¹²³])(\.|$)',
    caseSensitive: false,
  );
  for (final part in path.split('/')) {
    check(
      part.isNotEmpty &&
          !part.endsWith('.') &&
          !part.endsWith(' ') &&
          !RegExp(r'[\x00-\x1f\\:<>|"?*]').hasMatch(part) &&
          !reserved.hasMatch(part),
      '路径',
    );
  }
  return path;
}

String semver(Object? raw) {
  final v = text(raw, 'version');
  final match = RegExp(
    r'^(?:0|[1-9]\d*)\.(?:0|[1-9]\d*)\.(?:0|[1-9]\d*)(?:-([0-9a-zA-Z-]+(?:\.[0-9a-zA-Z-]+)*))?(?:\+[0-9a-zA-Z-]+(?:\.[0-9a-zA-Z-]+)*)?$',
  ).firstMatch(v);
  if (match == null ||
      (match[1]?.split('.').any(RegExp(r'^0\d+$').hasMatch) ?? false)) {
    throw const FormatException('需要 SemVer 版本号');
  }
  return v;
}

/// 比较已通过 semver 校验的版本。忽略构建元数据，数字长度不限。
int compareSemver(String left, String right) {
  List<String> identifiers(String version) =>
      version.split('+').first.replaceFirst('-', '.').split('.');
  final a = identifiers(left);
  final b = identifiers(right);
  final number = RegExp(r'^\d+$');
  for (var i = 0; i < a.length && i < b.length; i++) {
    final x = a[i], y = b[i];
    if (x == y) continue;
    final nx = number.hasMatch(x), ny = number.hasMatch(y);
    if (nx != ny) return nx ? -1 : 1;
    if (nx && x.length != y.length) return x.length.compareTo(y.length);
    return x.compareTo(y);
  }
  // 正式版高于预发布版，预发布标识互为前缀时较长者优先。
  if (a.length == 3 || b.length == 3) return b.length.compareTo(a.length);
  return a.length.compareTo(b.length);
}

String api(Object? raw) {
  check(raw == '1', 'apiVersion');
  return '1';
}

String displayName(Object? raw) {
  final name = text(raw, 'name');
  check(name.runes.length <= 64, 'name');
  return name;
}

String digest(Object? raw) {
  final sha = text(raw, 'sha256');
  check(RegExp(r'^[a-fA-F0-9]{64}$').hasMatch(sha), 'sha256');
  return sha.toLowerCase();
}

bool _publicV4(List<int> bytes, {required bool allowFakeIp}) {
  final a = bytes[0], b = bytes[1], c = bytes[2];
  return !(a == 0 ||
      a == 10 ||
      a == 127 ||
      a >= 224 ||
      (a == 100 && b >= 64 && b <= 127) ||
      (a == 169 && b == 254) ||
      (a == 172 && b >= 16 && b <= 31) ||
      (a == 192 && b == 168) ||
      (a == 192 && b == 0 && (c == 0 || c == 2)) ||
      (a == 192 && b == 88 && c == 99) ||
      (a == 198 && b == 51 && c == 100) ||
      (a == 203 && b == 0 && c == 113) ||
      (!allowFakeIp && a == 198 && (b == 18 || b == 19)));
}

/// 仅域名解析的 A / AAAA 记录允许 Mihomo Fake-IP，不能由 URL 直接指定。
bool publicAddress(InternetAddress ip, {bool fromDns = false}) {
  final bytes = ip.rawAddress;
  if (ip.type == InternetAddressType.IPv4) {
    return _publicV4(bytes, allowFakeIp: fromDns);
  }
  if (ip.type != InternetAddressType.IPv6) return false;
  final prefix = bytes[0] * 256 + bytes[1];
  final subnet = bytes[2] * 256 + bytes[3];
  if (fromDns) {
    // 2001:2::/48
    if (prefix == 0x2001 && subnet == 2 && bytes[4] == 0 && bytes[5] == 0) {
      return true;
    }
    if (prefix == 0xfc00 && subnet < 0x4000) return true;
  }
  // 其余仅接受全球单播，排除映射地址、文档网段、6to4 和 Teredo。
  return prefix >= 0x2000 &&
      prefix <= 0x3fff &&
      prefix != 0x2002 &&
      !(prefix == 0x2001 && (subnet == 0x0db8 || subnet < 0x200)) &&
      !(prefix == 0x3fff && subnet < 0x1000);
}

String normalizedHost(Uri uri) =>
    uri.host.toLowerCase().replaceFirst(RegExp(r'\.$'), '');

bool testLoopback(String host) =>
    const {'localhost', '127.0.0.1', '::1'}.contains(host);

Uri webUrl(Object? value, {bool allowInsecureLoopbackForTest = false}) {
  final raw = text(value, 'URL');
  final uri = Uri.parse(raw);
  check(
    !RegExp(r'[\s\\\x00-\x1f]').hasMatch(raw) &&
        uri.hasAuthority &&
        uri.host.isNotEmpty &&
        uri.userInfo.isEmpty &&
        (uri.scheme == 'https' ||
            (allowInsecureLoopbackForTest &&
                uri.scheme == 'http' &&
                const {'localhost', '127.0.0.1', '::1'}.contains(uri.host))),
    'URL',
  );
  final host = normalizedHost(uri);
  check(uri.port > 0 && uri.port <= 65535 && !host.contains('%'), 'URL 端口或主机');
  if (allowInsecureLoopbackForTest && testLoopback(host)) return uri;
  final literal = InternetAddress.tryParse(host);
  if (literal != null) {
    check(publicAddress(literal), '非公网地址');
  } else {
    // 拒绝单标签、数字简写、八进制与十六进制等平台相关的主机写法。
    final labels = host.split('.');
    check(
      labels.length >= 2 &&
          labels.last != 'localhost' &&
          labels.every(
            RegExp(r'^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$').hasMatch,
          ) &&
          !labels.every(RegExp(r'^(?:[0-9]+|0x[0-9a-f]+)$').hasMatch),
      '非公网主机',
    );
  }
  return uri;
}

Json decodeObject(List<int> bytes) => object(jsonDecode(utf8.decode(bytes)));
