import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart' show getCrc32;
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import 'filesystem.dart';
import 'manifest.dart';
import 'validation.dart';

const maxPackageBytes = 16 * 1024 * 1024;
const maxExtensionAssetBytes = 256 * 1024;
const maxEntries = 256;

final class PackageContents {
  final Map<String, Uint8List> files;
  final String hash;
  late final ExtensionManifest manifest;

  PackageContents._(this.files, this.hash) {
    final data = files['manifest.json'];
    if (data == null) throw const FormatException('缺少 manifest.json');
    final json = decodeObject(data);
    if (files.containsKey('README.md')) {
      json.putIfAbsent('readme', () => 'README.md');
    }
    manifest = ExtensionManifest.fromJson(json);
    for (final path in [manifest.readme, manifest.iconPath].nonNulls) {
      final bytes = files[path];
      check(
        bytes != null && bytes.length <= maxExtensionAssetBytes,
        '扩展资源 $path',
      );
    }
    check(files.containsKey(manifest.entry), '缺少入口');
  }

  factory PackageContents.local(Directory dir) {
    final collector = _Collector();
    void visit(Directory folder, String prefix) {
      for (final entry in folder.listSync(followLinks: false)) {
        final name = '$prefix${p.basename(entry.path)}';
        final isDir = plain(entry.path) == FileSystemEntityType.directory;
        collector.reserve(name);
        if (isDir) {
          visit(Directory(entry.path), '$name/');
        } else {
          collector.add(name, readBytes(File(entry.path), collector.remaining));
        }
      }
    }

    visit(directory(dir), '');
    final files = collector.files;
    final names = files.keys.toList()..sort();
    final hashes = {
      for (final name in names) name: sha256.convert(files[name]!).toString(),
    };
    return PackageContents._(
      files,
      sha256.convert(utf8.encode(jsonEncode(hashes))).toString(),
    );
  }

  factory PackageContents.zip(List<int> input, {String? expectedSha256}) {
    check(input.length <= maxPackageBytes, 'ZIP 大小');
    final bytes = Uint8List.fromList(input);
    final hash = sha256.convert(bytes).toString();
    if (expectedSha256 != null) {
      check(digest(expectedSha256) == hash, 'SHA-256');
    }
    final contents = _ZipReader(bytes).read();
    if (contents.files.containsKey('manifest.json')) {
      return PackageContents._(contents.files, hash);
    }
    check(contents.files.isNotEmpty, '空包');
    final top = contents.files.keys.first.split('/').first;
    check(
      !contents.files.containsKey(top) &&
          contents.names.every((s) => s.startsWith('$top/') || s == top),
      '多个根目录',
    );
    return PackageContents._({
      for (final e in contents.files.entries)
        e.key.substring(top.length + 1): e.value,
    }, hash);
  }
}

class _Collector {
  int remaining = maxPackageBytes;
  final names = <String>{};
  final _seen = <String>{};
  final files = <String, Uint8List>{};

  void reserve(String name) {
    relativePath(name);
    check(
      names.length < maxEntries && _seen.add(name.toLowerCase()),
      '重复路径或条目过多',
    );
    names.add(name);
  }

  void add(String name, Uint8List bytes) {
    remaining -= bytes.length;
    check(remaining >= 0, '解包上限');
    files[name] = bytes;
  }
}

// 仅接受单卷 ZIP32 的 STORE 和 DEFLATE。逐条读取，避免先分配不受限的条目表或解压缓冲区。
class _ZipReader {
  final Uint8List bytes;
  final ByteData data;
  _ZipReader(this.bytes) : data = ByteData.sublistView(bytes);

  int u16(int offset) => data.getUint16(offset, Endian.little);
  int u32(int offset) => data.getUint32(offset, Endian.little);
  String nameAt(int start, int count) =>
      utf8.decode(bytes.sublist(start, start + count));

  _Collector read() {
    try {
      return _parse();
    } on RangeError {
      throw const FormatException('ZIP 截断');
    }
  }

  _Collector _parse() {
    final out = _Collector();
    var end = bytes.length - 22;
    while (end >= 0 &&
        end >= bytes.length - 65557 &&
        !(u32(end) == 0x06054b50 && end + 22 + u16(end + 20) == bytes.length)) {
      end--;
    }
    check(
      end >= 0 && end >= bytes.length - 65557 && u32(end + 4) == 0,
      'ZIP 目录',
    );
    final count = u16(end + 10);
    check(count == u16(end + 8) && count <= maxEntries, '条目数');
    final central = u32(end + 16);
    check(central + u32(end + 12) == end, '中央目录');
    var pos = central;
    for (var i = 0; i < count; i++) {
      check(u32(pos) == 0x02014b50 && u16(pos + 34) == 0, 'ZIP 条目');
      final flags = u16(pos + 8);
      final method = u16(pos + 10);
      check(flags & ~0x080e == 0 && (method == 0 || method == 8), '加密或压缩算法');
      final size = u32(pos + 24);
      final compressed = u32(pos + 20);
      final raw = nameAt(pos + 46, u16(pos + 28));
      final folder = raw.endsWith('/');
      final name = folder ? raw.substring(0, raw.length - 1) : raw;
      out.reserve(name);
      final attrs = u32(pos + 38);
      final kind = (attrs >> 16) & 0xf000;
      check(
        attrs & 0x400 == 0 && (kind == 0 || kind == (folder ? 0x4000 : 0x8000)),
        '链接或特殊文件',
      );
      check(size <= out.remaining && (!folder || size == 0), '解压大小');
      final local = u32(pos + 42);
      check(
        u32(local) == 0x04034b50 &&
            flags == u16(local + 6) &&
            method == u16(local + 8) &&
            raw == nameAt(local + 30, u16(local + 26)),
        '本地文件头',
      );
      final start = local + 30 + u16(local + 26) + u16(local + 28);
      check(start + compressed <= central, 'ZIP 数据范围');
      final source = Uint8List.sublistView(bytes, start, start + compressed);
      final decoded = method == 0 ? source : _inflate(source, size);
      check(
        decoded.length == size && getCrc32(decoded) == u32(pos + 16),
        '长度或 CRC',
      );
      if (!folder) out.add(name, decoded);
      pos += 46 + u16(pos + 28) + u16(pos + 30) + u16(pos + 32);
    }
    check(pos == end, '条目数量不符');
    return out;
  }

  Uint8List _inflate(Uint8List input, int size) {
    final sink = _LimitedSink(size);
    final decoder = ZLibDecoder(raw: true).startChunkedConversion(sink);
    for (var start = 0; start < input.length; start += 4096) {
      decoder.add(
        Uint8List.sublistView(
          input,
          start,
          (start + 4096).clamp(0, input.length),
        ),
      );
    }
    decoder.close();
    return sink.bytes.takeBytes();
  }
}

class _LimitedSink implements Sink<List<int>> {
  final int limit;
  final bytes = BytesBuilder(copy: false);
  _LimitedSink(this.limit);
  @override
  void add(List<int> data) {
    check(bytes.length + data.length <= limit, '实际解压大小');
    bytes.add(data);
  }

  @override
  void close() {}
}
