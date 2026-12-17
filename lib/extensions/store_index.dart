import 'dart:convert';

import 'manifest.dart';
import 'validation.dart';

final class ExtensionStoreIndex {
  final String name;
  final Uri homepage;
  final int schemaVersion;
  final List<ExtensionStoreEntry> extensions;

  ExtensionStoreIndex.fromJson(
    Json json, {
    Uri? indexUrl,
    bool allowInsecureLoopbackForTest = false,
  }) : schemaVersion = typed<int>(json['schemaVersion'], 'schemaVersion'),
       name = displayName(json['name']),
       homepage = webUrl(json['homepage']),
       extensions = unique(
         array(json['extensions'], 'extensions').map(
           (e) => ExtensionStoreEntry.fromJson(
             object(e),
             indexUrl: indexUrl,
             allowInsecureLoopbackForTest: allowInsecureLoopbackForTest,
           ),
         ),
         (e) => e.id,
       ) {
    only(json, 'schemaVersion name homepage extensions');
    check(schemaVersion == 1, 'schemaVersion');
  }
}

final class ExtensionStoreEntry {
  final String id, name, version, description, sha256, author, apiVersion;
  final Uri downloadUrl, repository;
  final Uri? indexUrl, homepage, readmeUrl, iconUrl;

  // 绑定实际请求的索引地址，不能信任索引自报的 homepage。
  String get originKey {
    final index = indexUrl;
    if (index == null) return 'store:unbound';
    final path = downloadUrl.pathSegments;
    final owner =
        downloadUrl.host == 'github.com' ||
            downloadUrl.host == 'raw.githubusercontent.com'
        ? path.take(2).join('/').toLowerCase()
        : null;
    return 'store:${jsonEncode([index.removeFragment().toString(), downloadUrl.origin, owner, repository.removeFragment().toString(), author])}';
  }

  final List<ExtensionPermission> permissions;

  ExtensionStoreEntry.fromJson(
    Json json, {
    Uri? indexUrl,
    bool allowInsecureLoopbackForTest = false,
  }) : indexUrl = indexUrl == null
           ? null
           : webUrl(
               indexUrl.toString(),
               allowInsecureLoopbackForTest: allowInsecureLoopbackForTest,
             ),
       id = identifier(json['id']),
       name = displayName(json['name']),
       version = semver(json['version']),
       description = text(json['description'], 'description'),
       sha256 = digest(json['sha256']),
       author = text(json['author'], 'author'),
       apiVersion = api(json['apiVersion']),
       homepage = json.containsKey('homepage')
           ? webUrl(json['homepage'])
           : null,
       readmeUrl = json.containsKey('readmeUrl')
           ? webUrl(json['readmeUrl'])
           : null,
       iconUrl = json.containsKey('iconUrl') ? webUrl(json['iconUrl']) : null,
       repository = webUrl(json['repository']),
       downloadUrl = webUrl(
         json['downloadUrl'],
         allowInsecureLoopbackForTest: allowInsecureLoopbackForTest,
       ),
       permissions = ExtensionPermission.parse(json['permissions']) {
    only(
      json,
      'id name version description downloadUrl sha256 permissions author repository apiVersion homepage readmeUrl iconUrl',
    );
  }

  void verify(ExtensionManifest m) {
    check(
      m.id == id &&
          m.name == name &&
          (m.author == null || m.author == author) &&
          (m.repository == null || m.repository == repository) &&
          m.version == version &&
          m.apiVersion == apiVersion &&
          m.permissions.length == permissions.length &&
          m.permissions.toSet().containsAll(permissions),
      '索引与包不符',
    );
  }
}
