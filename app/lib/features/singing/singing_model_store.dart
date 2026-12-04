import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:archive/archive.dart'
    show InputFileStream, ZipDirectory, ZipFileHeader;
import 'package:crypto/crypto.dart';

import 'singing_model_lock.dart';

class SingingPack {
  const SingingPack(this.name, this.bytes, this.identity);
  final String name, identity;
  final int bytes;
}

class SingingModelStore {
  SingingModelStore(this.root);
  final Directory root;
  Directory get current => Directory('${root.path}/current');
  Directory get _previous => Directory('${root.path}/previous');
  Directory get _staging => Directory('${root.path}/incoming');
  Directory get _removing => Directory('${root.path}/removing');

  Future<SingingPack?> recover() => withSingingModelLock(root, _recover);

  Future<SingingPack?> _recover() async {
    await root.create(recursive: true);
    if (await _removing.exists()) await _removing.delete(recursive: true);
    if (await _staging.exists()) await _staging.delete(recursive: true);
    final installed = await _describe();
    if (installed != null) {
      if (await _previous.exists()) await _previous.delete(recursive: true);
      return installed;
    }
    // Older versions removed files directly from current. A partial tree can
    // neither serve inference nor take precedence over a complete previous pack.
    await _retireCurrent();
    if (!await _previous.exists()) return null;
    await _previous.rename(current.path);
    final restored = await _describe();
    if (restored == null) await _retireCurrent();
    return restored;
  }

  Future<SingingPack?> describe() => withSingingModelLock(root, _describe);

  /// The QQ catalog can prefer the currently installed voice when two
  /// recordings differ only by timbre, without recovery or model loading.
  Future<SingingPack?> describeInstalled() async {
    try {
      return await _describe();
    } on FileSystemException {
      // An import swapped the directory during this optional preference read.
      return null;
    }
  }

  Future<SingingPack?> _describe() async {
    final file = File('${current.path}/manifest.json');
    if (!await file.exists()) return null;
    if (await file.length() > _manifestLimit) return null;
    late final _PackManifest manifest;
    try {
      manifest = _PackManifest.parse(await file.readAsBytes());
    } on FormatException {
      return null; // The picker can replace an incomplete package.
    }
    for (final item in manifest.entries.entries) {
      final local = File('${current.path}/${item.key}');
      if (!await local.exists() || await local.length() != item.value.bytes) {
        return null;
      }
    }
    return manifest.describe(await file.length());
  }

  Future<SingingPack> install(File zip) {
    final directory = root.path, zipPath = zip.path;
    // The extraction worker owns the lock until the directory swap finishes,
    // even if the caller's Flutter engine disappears while it is inflating.
    return Isolate.run(() => _installInWorker(directory, zipPath));
  }

  static Future<SingingPack> _installInWorker(
    String directory,
    String zipPath,
  ) {
    final store = SingingModelStore(Directory(directory));
    return withSingingModelLock(store.root, () => store._install(zipPath));
  }

  Future<SingingPack> _install(String path) async {
    await _recover();
    await _staging.create();
    try {
      final pack = await _extractPack(path, _staging.path);
      if (await current.exists()) await current.rename(_previous.path);
      try {
        await _staging.rename(current.path);
      } catch (_) {
        if (!await current.exists() && await _previous.exists()) {
          await _previous.rename(current.path);
        }
        rethrow;
      }
      if (await _previous.exists()) await _previous.delete(recursive: true);
      return pack;
    } finally {
      if (await _staging.exists()) await _staging.delete(recursive: true);
    }
  }

  Future<void> remove() => withSingingModelLock(root, _remove);

  Future<void> _remove() async {
    // Before the rename a crash may leave the old pack usable. After it, only
    // the disposable directory remains and recovery cannot resurrect the pack.
    if (await _previous.exists()) await _previous.delete(recursive: true);
    if (await _staging.exists()) await _staging.delete(recursive: true);
    if (await _removing.exists()) await _removing.delete(recursive: true);
    await _retireCurrent();
  }

  Future<void> _retireCurrent() async {
    if (!await current.exists()) return;
    await current.rename(_removing.path);
    await _removing.delete(recursive: true);
  }
}

const _packLimit = 1536 * 1024 * 1024;
const _manifestLimit = 64 * 1024;
const _graphs = {
  'content.onnx',
  'pitch.onnx',
  'condition.onnx',
  'flow.onnx',
  'vocoder.onnx',
  'separation.onnx',
};

class _PackManifest {
  _PackManifest(this.name, this.entries, this.bytes);
  final String name;
  final Map<String, ({int bytes, String hash})> entries;
  final int bytes;

  SingingPack describe(int manifestBytes) {
    // Reuse the hashes already checked on install. This works for existing
    // packs and avoids reading hundreds of MB when the app reopens.
    final paths = entries.keys.toList()..sort();
    final inventory = [
      for (final path in paths)
        [path, entries[path]!.bytes, entries[path]!.hash],
    ];
    final identity = sha256.convert(utf8.encode(jsonEncode(inventory)));
    return SingingPack(name, bytes + manifestBytes, identity.toString());
  }

  static _PackManifest parse(List<int> bytes) {
    final data = jsonDecode(utf8.decode(bytes));
    if (data is! Map ||
        data['format'] != 'little-whale-singing' ||
        data['version'] != 1 ||
        data['files'] is! List ||
        data['name'] is! String ||
        (data['name'] as String).trim().isEmpty ||
        (data['name'] as String).length > 100) {
      throw const FormatException('请选择适配本 App 的歌声模型 ZIP 包');
    }
    final entries = <String, ({int bytes, String hash})>{};
    int total = 0;
    for (final row in data['files']) {
      if (row is! Map ||
          row['path'] is! String ||
          !_safePath(row['path']) ||
          row['path'] == 'manifest.json' ||
          entries.containsKey(row['path']) ||
          row['bytes'] is! int ||
          (row['bytes'] as int) <= 0 ||
          row['sha256'] is! String ||
          !RegExp(r'^[0-9a-f]{64}$').hasMatch(row['sha256'])) {
        throw const FormatException('模型包中的文件清单有误');
      }
      total += row['bytes'] as int;
      entries[row['path']] = (
        bytes: row['bytes'] as int,
        hash: row['sha256'] as String,
      );
    }
    if (!_graphs.every(entries.containsKey) ||
        total > _packLimit ||
        entries.length > 100) {
      throw const FormatException('模型文件不全或大小超出支持范围');
    }
    return _PackManifest(data['name'], entries, total);
  }
}

bool _safePath(String name) =>
    name.isNotEmpty &&
    name.length <= 200 &&
    !name.contains('\\') &&
    !name.contains(':') &&
    !RegExp(r'[\x00-\x1f]').hasMatch(name) &&
    name.split('/').every((p) => p.isNotEmpty && p != '.' && p != '..');

Stream<List<int>> _contents(ZipFileHeader entry) {
  // Pass incremental deflate output straight through to the file and SHA sink.
  // Decoding whole ArchiveFile.content can materialize an entire ONNX graph.
  final raw = entry.file!.getStream(decompress: false);
  Stream<List<int>> chunks() async* {
    while (!raw.isEOS) {
      yield raw.readBytes(min(64 * 1024, raw.length)).toUint8List();
    }
  }

  return entry.compressionMethod == 0
      ? chunks()
      : ZLibCodec(raw: true).decoder.bind(chunks());
}

Future<SingingPack> _extractPack(String zip, String stage) async {
  if (File(zip).lengthSync() > _packLimit) {
    throw const FormatException('模型压缩包过大');
  }
  final input = InputFileStream(zip);
  try {
    final headers = (ZipDirectory()..read(input)).fileHeaders;
    if (headers.isEmpty || headers.length > 128) {
      throw const FormatException('无法读取歌声模型包目录');
    }
    final files = <String, ZipFileHeader>{};
    for (final h in headers) {
      final name = h.filename;
      final directory = name.endsWith('/');
      if (!_safePath(directory ? name.substring(0, name.length - 1) : name) ||
          h.file?.filename != name ||
          h.generalPurposeBitFlag & 1 != 0 ||
          (h.externalFileAttributes >> 16) & 0xf000 == 0xa000 ||
          h.file!.flags & 1 != 0 ||
          !{0, 8}.contains(h.compressionMethod)) {
        throw const FormatException('模型包目录、文件类型或压缩方式不受支持');
      }
      if (directory) continue;
      if (files.containsKey(name)) throw const FormatException('模型包内文件重复');
      files[name] = h;
    }
    final meta = files.remove('manifest.json');
    if (meta == null ||
        meta.uncompressedSize <= 0 ||
        meta.uncompressedSize > _manifestLimit) {
      throw const FormatException('缺少歌声模型清单或清单过大');
    }
    final bytes = BytesBuilder(copy: false);
    await for (final chunk in _contents(meta)) {
      if (bytes.length + chunk.length > _manifestLimit) {
        throw const FormatException('歌声模型清单过大');
      }
      bytes.add(chunk);
    }
    final raw = bytes.takeBytes();
    final manifest = _PackManifest.parse(raw);
    if (files.length != manifest.entries.length ||
        !files.keys.every(manifest.entries.containsKey)) {
      throw const FormatException('模型包内文件与清单不一致');
    }
    for (final item in manifest.entries.entries) {
      final h = files[item.key]!;
      if (h.uncompressedSize != item.value.bytes) {
        throw FormatException('文件大小不符：${item.key}');
      }
      final file = File('$stage/${item.key}');
      file.parent.createSync(recursive: true);
      final out = file.openSync(mode: FileMode.write);
      int length = 0;
      try {
        final digest = await sha256
            .bind(
              _contents(h).map((chunk) {
                length += chunk.length;
                if (length > item.value.bytes) {
                  throw FormatException('文件过大：${item.key}');
                }
                out.writeFromSync(chunk);
                return chunk;
              }),
            )
            .first;
        if (length != item.value.bytes ||
            digest.toString() != item.value.hash) {
          throw FormatException('文件校验失败：${item.key}');
        }
      } finally {
        out.closeSync();
      }
    }
    await File('$stage/manifest.json').writeAsBytes(raw, flush: true);
    return manifest.describe(raw.length);
  } finally {
    await input.close();
  }
}
