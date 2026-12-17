import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:path/path.dart' as p;

import 'validation.dart';

// Dart 的 Link 类型不能覆盖所有 Windows 重解析点。
final _attributes = DynamicLibrary.open('kernel32.dll')
    .lookupFunction<
      Uint32 Function(Pointer<Utf16>),
      int Function(Pointer<Utf16>)
    >('GetFileAttributesW');

FileSystemEntityType plain(String path) {
  final type = FileSystemEntity.typeSync(path, followLinks: false);
  if (type == FileSystemEntityType.notFound) return type;
  check(
    type == FileSystemEntityType.directory || type == FileSystemEntityType.file,
    '文件类型',
  );
  if (Platform.isWindows) {
    final name = path.toNativeUtf16();
    try {
      check(_attributes(name) & 0x400 == 0, '重解析点');
    } finally {
      calloc.free(name);
    }
  } else if (type == FileSystemEntityType.file) {
    check(FileStat.statSync(path).mode & 0xf000 == 0x8000, '非常规文件');
  }
  return type;
}

Directory directory(Directory dir, {bool create = false}) {
  var path = p.rootPrefix(dir.absolute.path);
  for (final part in p.split(dir.absolute.path).skip(1)) {
    check(part != '..', '父路径');
    path = p.join(path, part);
    if (plain(path) == FileSystemEntityType.notFound && create) {
      Directory(path).createSync();
    }
    check(plain(path) == FileSystemEntityType.directory, '目录 $path');
  }
  return dir.absolute;
}

Uint8List readBytes(File file, int limit) {
  directory(file.parent);
  check(plain(file.path) == FileSystemEntityType.file, '普通文件');
  final input = file.openSync();
  try {
    final size = input.lengthSync();
    check(size <= limit, '文件大小');
    final bytes = input.readSync(size);
    check(bytes.length == size && input.lengthSync() == size, '文件变更');
    return bytes;
  } finally {
    input.closeSync();
  }
}

Json readJson(File file, int limit, Json fallback) {
  directory(file.parent, create: true);
  if (plain(file.path) == FileSystemEntityType.notFound) return fallback;
  return decodeObject(readBytes(file, limit));
}

void atomicJson(File target, Json json, int limit) {
  final bytes = utf8.encode(jsonEncode(json));
  check(bytes.length <= limit, 'JSON 字节上限');
  directory(target.parent, create: true);
  final type = plain(target.path);
  check(
    type == FileSystemEntityType.notFound || type == FileSystemEntityType.file,
    '目标文件',
  );
  final temp = File('${target.path}.${Random.secure().nextInt(1 << 32)}.tmp');
  temp.createSync(exclusive: true);
  try {
    temp.writeAsBytesSync(bytes, flush: true);
    temp.renameSync(target.path);
  } catch (_) {
    if (temp.existsSync()) temp.deleteSync();
    rethrow;
  }
}
