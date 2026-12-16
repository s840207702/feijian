/// 挪文件、交成品：绝不覆盖已经在那里的东西，失败只清理自己写的（2026-12-15 复审 B04、B05、W06）。
///
/// Dart 自带的 `File.rename` 会直接盖掉目标位置上的文件，而“先看看有没有、再改名”中间有空档，
/// 所以这里用系统自己的“目标已存在就失败”的改名。
library;

import 'dart:ffi';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:feijian_core/feijian_core.dart' show writingPrefix;
import 'package:ffi/ffi.dart';
import 'package:path/path.dart' as p;

final _random = Random();

/// [output] 旁边（同一个文件夹，改名一下就到位）的一个独占临时文件名，扩展名不变（FFmpeg 靠它认格式）。
String writingPath(String output) {
  final id = _random.nextInt(0x7fffffff).toRadixString(36);
  return p.join(p.dirname(output), '$writingPrefix$id${p.extension(output)}');
}

/// 两个路径是不是同一个文件（大小写不同、从链接的文件夹进来、一个是指向另一个的链接、硬链接都认得出）。
bool isSameFile(String a, String b) {
  if (a == b) return true;
  try {
    // identicalSync 不看链接指到哪，先找到真正的文件再比。
    return FileSystemEntity.identicalSync(File(a).resolveSymbolicLinksSync(), File(b).resolveSymbolicLinksSync());
  } on FileSystemException {
    return false;
  }
}

/// 比较两个路径用的样子：Mac 和 Windows 的默认文件系统都不分大小写。
String pathKey(String path) => p.normalize(p.absolute(path)).toLowerCase();

/// 改名（同一个盘里挪）。[to] 已经有东西时抛 [PathExistsException]，绝不覆盖。
void renameNoReplace(String from, String to) {
  if (Platform.isWindows) return _renameWindows(from, to);
  if (Platform.isMacOS || Platform.isIOS) {
    final code = _renameApple(from, to);
    if (code == 0) return;
    // U 盘之类的格式不支持“不覆盖地改名”：改用占位的办法。
    if (code != _enotsup && code != _einval) throw _problem('挪不过去', from, to, code);
  }
  _renameWithPlaceholder(from, to);
}

/// 先占住目标的名字（已经有就失败），再用改名换掉自己占位的空文件。
void _renameWithPlaceholder(String from, String to) {
  if (FileSystemEntity.typeSync(from, followLinks: false) == FileSystemEntityType.notFound) {
    throw PathNotFoundException(from, const OSError('No such file or directory', 2), '挪不过去');
  }
  File(to).createSync(exclusive: true);
  try {
    File(from).renameSync(to);
  } catch (_) {
    File(to).deleteSync();
    rethrow;
  }
}

/// 做一个成品：[make] 往给它的临时文件里写，写完才交到 [output]（名字被后来的文件占了就加序号），
/// 返回真正的位置。[make] 出错、被取消（抛异常）时只清掉那个临时文件。
Future<String> writeOutput(String output, Future<void> Function(String temp) make) async {
  final temp = writingPath(output);
  try {
    await make(temp);
  } catch (_) {
    await deleteQuietly(temp);
    rethrow;
  }
  return commitFile(temp, output);
}

/// 把写好的 [temp] 交成 [output]；名字被后来的文件占了就换成“名字_2”“名字_3”…，返回真正的位置。
/// Windows 上刚写好的文件常被杀毒软件看一眼，挪不动时等一会儿再试；一直挪不动就留着临时文件，
/// 在报错里说清楚在哪，做好的东西不丢。
Future<String> commitFile(String temp, String output) async {
  final stem = p.withoutExtension(output), ext = p.extension(output);
  var tries = 0;
  for (var n = 1; ;) {
    final to = n == 1 ? output : '${stem}_$n$ext';
    try {
      renameNoReplace(temp, to);
      return to;
    } on PathExistsException {
      n++;
    } on PathNotFoundException {
      throw FileSystemException('没有写出文件', output);
    } on FileSystemException catch (e) {
      if (Platform.isWindows && tries++ < 15) {
        await Future<void>.delayed(const Duration(milliseconds: 200));
        continue;
      }
      throw FileSystemException('做好了，但改不了名（${fileProblem(e)}），先放在 ${p.basename(temp)}', temp);
    }
  }
}

/// 删掉自己写的文件；没有、删不掉都不报错。Windows 上刚停掉的程序还会占着文件一小会儿，等一下再删。
Future<void> deleteQuietly(String path) async {
  final f = File(path);
  for (var i = 0; i < 20; i++) {
    try {
      if (f.existsSync()) f.deleteSync();
      return;
    } on FileSystemException {
      if (!Platform.isWindows) return;
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
  }
}

/// 这一批自己做出来的文件。中途取消要收拾时只删这些，而且只删没被换过、改过的：
/// 用户放进输出文件夹的东西、拿同名文件换掉的，都不动（复审 B13）。
class MadeFiles {
  final _files = <String, (int, DateTime)>{};

  void add(String path) {
    final s = File(path).statSync();
    _files[path] = (s.size, s.modified);
  }

  Future<void> deleteAll() async {
    for (final MapEntry(key: path, value: (size, modified)) in _files.entries) {
      final s = File(path).statSync();
      if (s.type == FileSystemEntityType.file && s.size == size && s.modified == modified) await deleteQuietly(path);
    }
    _files.clear();
  }
}

/// 挪一个文件：同一个盘直接改名；确实不在同一个盘才复制，核对过再删原来的。
/// [to] 已经有东西时抛 [PathExistsException]。失败时原来的文件不动，也不留下没人知道的副本。
Future<void> moveFile(String from, String to) async {
  try {
    renameNoReplace(from, to);
    return;
  } on FileSystemException catch (e) {
    if (!_crossDevice(e, from, to)) rethrow;
  }
  final temp = writingPath(to);
  try {
    await File(from).copy(temp);
    if (!await _sameEnds(from, temp)) {
      throw FileSystemException('复制出来的和原来的不一样', from);
    }
    renameNoReplace(temp, to);
  } catch (_) {
    await deleteQuietly(temp);
    rethrow;
  }
  try {
    await File(from).delete();
  } on FileSystemException {
    await deleteQuietly(to);
    rethrow;
  }
}

/// 给用户看的原因，一句话。
String fileProblem(FileSystemException e) {
  final code = e.osError?.errorCode;
  if (e is PathNotFoundException) return '找不到这个文件了';
  if (e is PathExistsException) return '那里已经有同名的了';
  if (Platform.isWindows) {
    switch (code) {
      case 32 || 33:
        return '正被别的软件打开，关掉它再试';
      case 5 || 19:
        return '没有权限，或者正被别的软件打开';
      case 39 || 112:
        return '磁盘满了';
    }
  } else {
    switch (code) {
      case 1 || 13:
        return '没有权限，或者文件被锁定了';
      case 16 || 26:
        return '正被别的软件打开，关掉它再试';
      case 28 || 69:
        return '磁盘满了';
      case 30:
        return '这个盘不能写';
    }
  }
  final text = e.osError?.message.trim() ?? '';
  return text.isEmpty ? e.message : text;
}

/// 隐藏文件：Mac 上是点开头；Windows 上还有“隐藏”“系统”两个属性。
bool isHiddenPath(String path) {
  if (p.basename(path).startsWith('.')) return true;
  if (!Platform.isWindows) return false;
  final name = _longPath(path).toNativeUtf16();
  try {
    final a = _windows.attributes(name);
    const hidden = 0x2, system = 0x4, invalid = 0xFFFFFFFF;
    return a != invalid && a & (hidden | system) != 0;
  } finally {
    malloc.free(name);
  }
}

/// 大小一样，开头、结尾各 64KB 也一样。复制出错时系统会报错，这里再兜一道（U 盘拔了、网络盘断了）。
Future<bool> _sameEnds(String a, String b) async {
  final fa = await File(a).open();
  try {
    final fb = await File(b).open();
    try {
      final size = await fa.length();
      if (size != await fb.length()) return false;
      const n = 64 * 1024;
      for (final at in {0, max(0, size - n)}) {
        await fa.setPosition(at);
        await fb.setPosition(at);
        if (!_equal(await fa.read(n), await fb.read(n))) return false;
      }
      return true;
    } finally {
      await fb.close();
    }
  } finally {
    await fa.close();
  }
}

bool _equal(Uint8List a, Uint8List b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

bool _crossDevice(FileSystemException e, String from, String to) {
  final code = e.osError?.errorCode;
  if (Platform.isWindows) {
    // 17：不在同一个盘。错误码偶尔取不到，再看一眼盘符。
    return code == 17 ||
        (code == 0 && p.rootPrefix(p.absolute(from)).toLowerCase() != p.rootPrefix(p.absolute(to)).toLowerCase());
  }
  return code == 18; // EXDEV
}

/// 按系统的错误码和现场情况，变成 Dart 的异常。
FileSystemException _problem(String message, String from, String to, int code) {
  final os = OSError('', code);
  bool there(String path) => FileSystemEntity.typeSync(path, followLinks: false) != FileSystemEntityType.notFound;
  if (!there(from)) return PathNotFoundException(from, os, message);
  if (there(to)) return PathExistsException(to, os, message);
  return FileSystemException(message, from, os);
}

// ---------- Mac ----------

const _enotsup = 45, _einval = 22, _renameExcl = 4;

final _apple = () {
  final lib = DynamicLibrary.process();
  return (
    rename: lib
        .lookupFunction<
          Int32 Function(Pointer<Utf8>, Pointer<Utf8>, Uint32),
          int Function(Pointer<Utf8>, Pointer<Utf8>, int)
        >('renamex_np', isLeaf: true),
    errno: lib.lookupFunction<Pointer<Int32> Function(), Pointer<Int32> Function()>('__error', isLeaf: true),
  );
}();

/// 返回 0 或错误码。
int _renameApple(String from, String to) {
  final a = from.toNativeUtf8(), b = to.toNativeUtf8();
  try {
    final errno = _apple.errno(); // 先叫一次：第一次调用要准备，免得把后面的错误码冲掉。
    return _apple.rename(a, b, _renameExcl) == 0 ? 0 : errno.value;
  } finally {
    malloc
      ..free(a)
      ..free(b);
  }
}

// ---------- Windows ----------

final _windows = () {
  final lib = DynamicLibrary.open('kernel32.dll');
  return (
    move: lib
        .lookupFunction<
          Int32 Function(Pointer<Utf16>, Pointer<Utf16>, Uint32),
          int Function(Pointer<Utf16>, Pointer<Utf16>, int)
        >('MoveFileExW', isLeaf: true),
    lastError: lib.lookupFunction<Uint32 Function(), int Function()>('GetLastError', isLeaf: true),
    attributes: lib.lookupFunction<Uint32 Function(Pointer<Utf16>), int Function(Pointer<Utf16>)>('GetFileAttributesW'),
  );
}();

/// 太长的路径要加前缀，系统才认。
String _longPath(String path) {
  if (path.length < 240 || path.startsWith(r'\\?\')) return path;
  final full = p.normalize(p.absolute(path));
  return full.startsWith(r'\\') ? r'\\?\UNC\' + full.substring(2) : r'\\?\' + full;
}

void _renameWindows(String from, String to) {
  final a = _longPath(from).toNativeUtf16(), b = _longPath(to).toNativeUtf16();
  try {
    _windows.lastError(); // 先叫一次，理由同上。
    // 不给“替换”“跨盘复制”两个选项：有同名的、不在同一个盘都直接失败。
    if (_windows.move(a, b, 0) != 0) return;
    throw _problem('挪不过去', from, to, _windows.lastError());
  } finally {
    malloc
      ..free(a)
      ..free(b);
  }
}
