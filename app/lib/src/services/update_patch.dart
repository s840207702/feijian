import 'dart:convert';
import 'dart:io';

import 'package:archive/archive_io.dart' show extractFileToDisk;
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

/// 小包和正在用的这份对不上（文件被改过、缺了），拼不出新版：改下整包。
class PatchMismatch implements Exception {
  const PatchMismatch(this.path);

  final String path;

  @override
  String toString() => '拼不出新版：$path';
}

/// 用小包拼出完整的新版。大部分文件每版都一样（ffmpeg 就占了大半），更新时只下改动过的那几个。
///
/// 小包由 `tools/version_json.py` 打，里面是：
/// - `manifest.json`：新版的完整文件清单，每个文件的位置、大小、SHA-256（`x` 是能不能执行，`link` 是快捷方式指向哪）；
/// - `files/<SHA-256>`：改动过的文件。
///
/// 没在小包里的从 [current]（正在用的这份，只读不改）拷过来。[to] 里的每个文件都按清单核对过，
/// 有一个对不上就抛 [PatchMismatch]，调用方清掉重来。
///
/// 要算几百 MB 的 SHA-256，放在单独的 Isolate 里跑。
Future<void> assembleFromPatch({
  required String zip,
  required String current,
  required String to,
  required String version,
}) async {
  final tmp = '$to.files';
  await extractFileToDisk(zip, tmp);
  final json = jsonDecode(File(p.join(tmp, 'manifest.json')).readAsStringSync());
  if (json is! Map || json['format'] != 'feijian-update/0.1' || json['version'] != version) {
    throw const PatchMismatch('manifest.json');
  }
  final entries = [for (final e in json['files'] as List) _Entry.parse(e as Map)];
  File source(_Entry e) {
    final changed = File(p.join(tmp, 'files', e.sha256));
    return changed.existsSync() ? changed : File(p.joinAll([current, ...e.parts]));
  }

  // 先只看在不在、大小对不对：不对的话不用白拷几百 MB。
  final files = entries.where((e) => e.link == null).toList();
  for (final e in files) {
    final f = source(e);
    if (!f.existsSync() || f.lengthSync() != e.size) throw PatchMismatch(e.path);
  }
  final executable = <String>[];
  for (final e in files) {
    final out = p.joinAll([to, ...e.parts]);
    Directory(p.dirname(out)).createSync(recursive: true);
    source(e).copySync(out);
    if (_sha256(File(out)) != e.sha256) throw PatchMismatch(e.path);
    if (e.executable) executable.add(out);
  }
  // 快捷方式最后放，前面的文件就不会顺着它写到别处去。
  for (final e in entries) {
    if (e.link case final link?) Link(p.joinAll([to, ...e.parts])).createSync(link, recursive: true);
  }
  if (Platform.isMacOS) {
    if (executable.isNotEmpty) _run('/bin/chmod', ['755', ...executable]);
    // 用户自己从网上下载的那份带着“来自网络”的标记，拷过来的文件也带着；新版已经逐个核对过，去掉，不然系统又要拦一次。
    _run('/usr/bin/xattr', ['-dr', 'com.apple.quarantine', to]);
  }
  Directory(tmp).deleteSync(recursive: true);
}

void _run(String exe, List<String> args) {
  final r = Process.runSync(exe, args);
  if (r.exitCode != 0) throw PatchMismatch('$exe ${r.stderr}');
}

String _sha256(File file) {
  final out = _Digest();
  final hasher = sha256.startChunkedConversion(out);
  final f = file.openSync();
  try {
    while (true) {
      final b = f.readSync(1 << 20);
      if (b.isEmpty) break;
      hasher.add(b);
    }
  } finally {
    f.closeSync();
  }
  hasher.close();
  return out.value!.toString();
}

class _Digest implements Sink<Digest> {
  Digest? value;

  @override
  void add(Digest data) => value = data;

  @override
  void close() {}
}

class _Entry {
  const _Entry(this.path, {this.size = 0, this.sha256 = '', this.executable = false, this.link});

  final String path;
  final int size;
  final String sha256;
  final bool executable;
  final String? link;

  List<String> get parts => path.split('/');

  static final _sha = RegExp(r'^[0-9a-f]{64}$');

  static _Entry parse(Map<dynamic, dynamic> e) {
    final path = e['path'];
    if (path is! String || !_inside(path)) throw PatchMismatch('$path');
    final link = e['link'];
    if (link != null) {
      if (link is! String || !_inside(link)) throw PatchMismatch(path);
      return _Entry(path, link: link);
    }
    final size = e['size'], sha = e['sha256'];
    if (size is! int || sha is! String || !_sha.hasMatch(sha)) throw PatchMismatch(path);
    return _Entry(path, size: size, sha256: sha, executable: e['x'] == true);
  }

  /// 只认软件文件夹里面的位置。
  static bool _inside(String path) =>
      path.isNotEmpty &&
      path.split('/').every((s) => s.isNotEmpty && s != '.' && s != '..' && !s.contains(r'\') && !s.contains(':'));
}
