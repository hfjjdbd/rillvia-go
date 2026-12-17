import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:yaml/yaml.dart';

import 'filesystem.dart';
import 'validation.dart';

final class StaticProviderException implements Exception {
  final String detail;
  const StaticProviderException(this.detail);
  @override
  String toString() => '静态来源渲染失败 · $detail';
}

bool _address(String value) {
  if (value.contains('%') || value.contains(RegExp(r'\s'))) return false;
  final ip = InternetAddress.tryParse(value);
  if (ip != null) {
    final b = ip.rawAddress;
    bool safeV4(int offset) {
      final first = b[offset], second = b[offset + 1];
      return first != 0 &&
          first != 127 &&
          first < 224 &&
          !(first == 169 && second == 254);
    }

    if (b.length == 4) return safeV4(0);
    if (b.take(10).every((n) => n == 0) && b[10] == 255 && b[11] == 255) {
      return safeV4(12);
    }
    return !b.take(12).every((n) => n == 0) &&
        b.first != 255 &&
        !(b.first == 254 && b[1] & 192 == 128);
  }
  final host = value.toLowerCase();
  if (host == 'localhost' || host.endsWith('.localhost')) return false;
  // 拒绝可以被解析器当作简写、八进制或十六进制 IPv4 的名称。
  if (host
      .split('.')
      .every((s) => RegExp(r'^(?:[0-9]+|0x[a-f0-9]+)$').hasMatch(s))) {
    return false;
  }
  return value.length <= 253 &&
      value
          .split('.')
          .every(
            (s) => RegExp(
              r'^[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?$',
            ).hasMatch(s),
          );
}

Json expandProviderHosts(Map yaml) {
  final hosts = yaml['hosts'];
  check(hosts is Map, 'hosts');
  final aliases = <String, String>{};
  for (final e in (hosts as Map).entries) {
    final alias = text(e.key, 'hosts');
    final target = text(e.value, 'hosts');
    check(
      _address(alias) &&
          _address(target) &&
          !aliases.containsKey(alias.toLowerCase()),
      '别名地址',
    );
    aliases[alias.toLowerCase()] = target;
  }
  for (final target in aliases.values) {
    check(!aliases.containsKey(target.toLowerCase()), '别名必须单跳');
  }
  final rawNodes = array(yaml['proxies'], 'proxies');
  check(rawNodes.isNotEmpty, 'proxies');
  final nodes = <Json>[];
  for (final value in rawNodes) {
    check(value is Map, 'proxies');
    final node = Map<String, dynamic>.from(value as Map);
    final server = node['server'];
    if (server is String && aliases.containsKey(server.toLowerCase())) {
      node['server'] = aliases[server.toLowerCase()];
      if (node['sni'] == null && node['servername'] == null) {
        node[const {'vmess', 'vless'}.contains(node['type'])
                ? 'servername'
                : 'sni'] =
            server;
      }
    }
    nodes.add(node);
  }
  return {'proxies': nodes};
}

typedef StaticProviderInput = ({
  String path,
  int profileId,
  String providerName,
});

bool isRenderedProvider(String? path) {
  if (path == null) return false;
  final file = File(path);
  return p.basename(file.parent.parent.parent.path) == 'rendered' &&
      int.tryParse(p.basename(file.parent.parent.path)) != null &&
      RegExp(r'^[a-f0-9]{32}$').hasMatch(p.basename(file.parent.path)) &&
      RegExp(r'^[a-f0-9]{64}\.yaml$').hasMatch(p.basename(path));
}

// 在 compute 边界内消除解析器可能附带的源文件片段。
String renderStaticProvider(StaticProviderInput source) {
  try {
    return _render(source);
  } on YamlException catch (error) {
    final pos = error.span?.start;
    if (pos == null) throw const StaticProviderException('YAML 格式错误');
    throw StaticProviderException(
      'YAML 第 ${pos.line + 1} 行，第 ${pos.column + 1} 列',
    );
  } on FormatException {
    throw const StaticProviderException('文件格式或单跳别名无效');
  } catch (_) {
    throw const StaticProviderException('读取或写入失败');
  }
}

String _render(StaticProviderInput source) {
  final input = File(source.path);
  if (!input.existsSync()) return source.path;
  const maxSize = 32 * 1024 * 1024;
  final bytes = readBytes(input, maxSize);
  final content = utf8.decode(bytes);
  final doc = loadYaml(content);
  if (doc is! Map) return source.path;
  final rawNodes = array(doc['proxies'], 'proxies');
  check(rawNodes.isNotEmpty && rawNodes.every((e) => e is Map), 'proxies');
  if (!doc.containsKey('hosts')) return source.path;
  final normalized = expandProviderHosts(doc);
  final owner = sha256
      .convert(utf8.encode(source.providerName))
      .toString()
      .substring(0, 32);
  final hash = sha256.convert(utf8.encode(jsonEncode(normalized)));
  final output = File(
    p.join(
      input.parent.path,
      'rendered',
      source.profileId.toString(),
      owner,
      '$hash.yaml',
    ),
  );
  if (!output.existsSync() ||
      sha256.convert(readBytes(output, maxSize)) != hash) {
    atomicJson(output, normalized, maxSize);
  }
  return output.path;
}
