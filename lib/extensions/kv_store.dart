import 'dart:io';

import 'package:path/path.dart' as p;

import 'filesystem.dart';
import 'validation.dart';

final class ExtensionKvStore {
  static const maxBytes = 2 * 1024 * 1024;
  final File _file;

  ExtensionKvStore(Directory extensionsRoot, String extensionId)
    : _file = File(
        p.join(
          extensionsRoot.absolute.path,
          'kv',
          '${identifier(extensionId)}.json',
        ),
      );

  File? existingFile() {
    directory(_file.parent, create: true);
    final type = plain(_file.path);
    if (type == FileSystemEntityType.notFound) return null;
    check(type == FileSystemEntityType.file, 'KV 文件');
    return _file;
  }

  Json readAll() => readJson(_file, maxBytes, {});
  Object? get(String key) => readAll()[key];
  void set(String key, Object? value) =>
      atomicJson(_file, readAll()..[key] = freeze(value), maxBytes);
  void remove(String key) =>
      atomicJson(_file, readAll()..remove(key), maxBytes);
  void apply(Json updates, List<String> deletes) {
    final next = readAll();
    for (final key in deletes) {
      next.remove(key);
    }
    next.addAll(freeze(updates) as Json);
    atomicJson(_file, next, maxBytes);
  }

  void clear() {
    directory(_file.parent, create: true);
    if (plain(_file.path) == FileSystemEntityType.file) _file.deleteSync();
  }
}
