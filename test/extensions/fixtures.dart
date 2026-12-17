import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:fl_clash/extensions/installer.dart';

const id = 'org.example.demo';
const app = <String, dynamic>{
  'id': id,
  'name': '示例',
  'description': '通用示例',
  'entry': 'src/main.js',
  'apiVersion': '1',
  'version': '1.0.0',
  'permissions': ['storage:kv'],
};
const release = 'https://github.com/example/demo/releases/download/v1/demo.zip';
const source = 'https://example.org/store.json';

Map<String, dynamic> store(List<int> bytes) => {
  'schemaVersion': 1,
  'name': '示例商店',
  'homepage': 'https://example.org',
  'extensions': [
    {
      ...app,
      'downloadUrl': release,
      'sha256': sha256.convert(bytes).toString(),
      'author': 'example',
      'repository': 'https://github.com/example/demo',
    }..remove('entry'),
  ],
};

Uint8List zip({
  Map<String, dynamic> manifest = app,
  String prefix = '',
  String? extra,
  int? mode,
  int size = 1000,
  String? script,
  int count = 0,
  bool missing = false,
}) {
  final archive = Archive()
    ..addFile(
      ArchiveFile.string('${prefix}manifest.json', jsonEncode(manifest)),
    );
  if (!missing) {
    archive.addFile(
      ArchiveFile.bytes(
        '${prefix}src/main.js',
        script == null ? Uint8List(size) : utf8.encode(script),
      ),
    );
  }
  if (extra != null) {
    final file = ArchiveFile.string(extra, 'x');
    if (mode != null) file.mode = mode;
    archive.addFile(file);
  }
  for (var i = 0; i < count; i++) {
    archive.addFile(ArchiveFile.string('file$i', 'x'));
  }
  return ZipEncoder().encodeBytes(archive);
}

class MockHttp implements ExtensionHttpClient {
  final responses = <String, List<int>>{};
  final calls = <String>[];
  @override
  Future<List<int>> get(Uri uri, {required int maxBytes}) async {
    calls.add(uri.toString());
    return responses[uri.toString()] ?? (throw StateError('unexpected $uri'));
  }
}
