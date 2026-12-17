import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import 'filesystem.dart';
import 'validation.dart';

typedef ProviderReader =
    Future<Json> Function(String name, int cursor, int limit);

// 仅宿主持有随机密钥。重启后仍能验证 KV，脚本无法用字典猜名称。
List<int> scopeSecret(Directory root) {
  final file = File(p.join(root.path, 'provider-scope.json'));
  final saved = readJson(file, 256, {});
  if (saved.isNotEmpty) return base64Decode(text(saved['key'], 'key'));
  final random = Random.secure();
  final key = List.generate(32, (_) => random.nextInt(256));
  atomicJson(file, {'key': base64Encode(key)}, 256);
  return key;
}

typedef ProviderDefinition = ({String type, String digest});
Map<String, ProviderDefinition> providerDefinitions(Json config) {
  final providers = config['proxy-providers'];
  return {
    if (providers is Map)
      for (final entry in providers.entries)
        if (entry.key is String &&
            entry.value is Map &&
            const {'file', 'http', 'inline'}.contains(entry.value['type']))
          entry.key as String: (
            type: entry.value['type'] as String,
            digest: sha256
                .convert(utf8.encode(jsonEncode(entry.value)))
                .toString(),
          ),
  };
}

class ProviderSource {
  final String name, ref, type;
  String generation = '', coreGeneration = '';
  final nodes = <String, Json>{};
  final names = <String, String>{};
  ProviderSource(this.name, this.ref, this.type);
  bool get ready => generation.isNotEmpty;
  Json get meta => {
    'sourceRef': ref,
    'type': type,
    'ready': ready,
    'generation': generation,
    'nodeCount': nodes.length,
  };
}

// 使用完整连接定义，包括协议选项和认证字段。裸摘要只在宿主内流转。
String inlineContentDigest(Json config) => sha256
    .convert(utf8.encode(jsonEncode(config['proxies'] ?? const [])))
    .toString();

class ProviderScope {
  late final String inlineGeneration;
  final Map<String, ProviderSource> sources = {};
  final String profileRef;
  final Hmac _hmac;
  ProviderScope._(this._hmac, this.profileRef);

  String _ref(String prefix, List<Object> values) =>
      '${prefix}_${_hmac.convert(utf8.encode(jsonEncode(values))).toString().substring(0, 32)}';

  String inlineRef(String name) => _ref('node', [inlineGeneration, name]);

  String groupRef(String name) => _ref('group', [name]);

  static Future<ProviderScope> load({
    required List<int> secret,
    required String extensionId,
    required String originKey,
    required int profileId,
    required Map<String, ProviderDefinition> definitions,
    required ProviderReader? reader,
    String inlineDigest = '',
  }) async {
    final key = Hmac(sha256, secret)
        .convert(utf8.encode(jsonEncode([extensionId, originKey, profileId])))
        .bytes;
    final scope = ProviderScope._(
      Hmac(sha256, key),
      sha256.convert(key).toString(),
    );
    scope.inlineGeneration = scope._ref('inline', [inlineDigest]);
    for (final entry in definitions.entries) {
      final ref = scope._ref('src', [entry.key, entry.value.digest]);
      final source = scope.sources[ref] = ProviderSource(
        entry.key,
        ref,
        entry.value.type,
      );
      if (reader == null) continue;
      // 一次构建/动作内冻结所有页。代际变化或 IPC 失败时整源保持 pending。
      try {
        final rows = <Json>[];
        String? generation;
        while (true) {
          final page = await reader(entry.key, rows.length, 256);
          if (page['ready'] != true) break;
          generation ??= text(page['generation'], 'generation');
          check(generation == page['generation'], '来源已更新');
          final items = array(page['nodes'], 'nodes');
          rows.addAll(items.map(object));
          if (page['nextCursor'] != null) {
            check(
              items.isNotEmpty &&
                  page['nextCursor'] == rows.length &&
                  rows.length < page['total'],
              'cursor',
            );
            continue;
          }
          check(rows.length == page['total'], 'total');
          final stamp = scope._ref('gen', [ref, generation]);
          for (final row in rows) {
            final name = text(row['key'], 'key');
            final node = scope._ref('node', [ref, stamp, name]);
            check(!source.names.containsKey(node), '来源内重名');
            source.names[node] = name;
            final type = text(row['type'], 'type');
            source.nodes[node] = {
              'nodeRef': node,
              'type': RegExp(r'^[a-zA-Z0-9-]{1,32}$').hasMatch(type)
                  ? type
                  : 'unknown',
              'udp': row['udp'] == true,
            };
          }
          source.generation = stamp;
          source.coreGeneration = generation;
          break;
        }
      } catch (_) {
        source.nodes.clear();
        source.names.clear();
      }
    }
    return scope;
  }

  ProviderSource source(String ref) {
    final src = sources[ref];
    if (src == null) throw const FormatException('来源引用无效');
    return src;
  }

  Json list(String ref, int cursor, int limit) {
    final src = source(ref);
    final start = cursor.clamp(0, src.nodes.length);
    final rows = src.nodes.values
        .skip(start)
        .take(limit.clamp(1, 256))
        .toList();
    final end = start + rows.length;
    return {
      ...src.meta,
      'total': src.nodes.length,
      'nodes': rows,
      'nextCursor': end < src.nodes.length ? end : null,
    };
  }

  List<Json> resolve(String ref, Iterable<String> refs) {
    final src = source(ref);
    check(src.ready, '来源尚未就绪');
    return [
      for (final node in refs)
        {
          'providerName': src.name,
          'proxyName': text(src.names[node], '节点归属或代际'),
          'generation': src.coreGeneration,
          'nodeRef': node,
        },
    ];
  }
}
