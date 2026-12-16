import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:feijian_core/feijian_core.dart';
import 'package:feijian_engine/feijian_engine.dart';
import 'package:material_ui/material_ui.dart' show BuildContext, FileImage, precacheImage;
import 'package:path/path.dart' as p;

/// 拖入面板顶上的小缩略图（长边 240 像素的 PNG），放在系统临时目录的 `feijian_thumbs/` 里，按文件路径、大小、
/// 修改时间缓存，同一个文件不重复做。
///
/// * 视频：FFmpeg 取开头附近的一帧。
/// * 图片、PDF：macOS 用系统自带的 `sips`（HEIC 切块的大图、PDF 第一页都认，一张约 0.1 秒）；别的系统图片用 FFmpeg，
///   PDF 不做缩略图（显示图标）。
/// * 音频和做不出来的：返回 null，界面显示图标。
///
/// 系统自带的快速查看（qlmanage）在后台进程里会卡住，不用（2026-12-12 实测）。
class Thumbnails {
  Thumbnails({Directory? dir, this.executor})
    : _dir = dir ?? Directory(p.join(Directory.systemTemp.path, 'feijian_thumbs'));

  static Thumbnails? _instance;
  static Thumbnails get instance => _instance ??= Thumbnails();
  static set instance(Thumbnails value) => _instance = value;

  final Directory _dir;

  /// 做视频缩略图用的 FFmpeg；页面打开时交进来。为 null 时视频显示图标。
  MediaExecutor? executor;

  static const edge = 240;
  final Map<String, Future<File?>> _pending = {};

  /// 同时最多做几张：拖进来几百个文件时不一下子开几百个进程。
  static const _parallel = 3;
  int _running = 0;
  final List<Completer<void>> _waiting = [];

  /// 已经做好的缩略图（按文件路径）：面板一打开就能直接画出来，不用先闪一下图标。
  final Map<String, File> _ready = {};

  /// [path] 做好了的缩略图；还没做好或做不出来时为 null。
  File? ready(String path) => _ready[path];

  /// 先把 [paths] 的缩略图做好并解码进图片缓存（面板打开前调用，和读文件信息同时进行）。
  /// 调用方自己决定最多等多久，见 [waitFor]。
  Future<void> prepare(BuildContext context, Iterable<String> paths) => Future.wait([
    for (final path in paths)
      of(path).then((f) async {
        if (f != null && context.mounted) await precacheImage(FileImage(f), context, onError: (_, _) {});
      }),
  ]);

  /// 等 [prepare] 做完，最多 [limit]：缩略图慢的（大视频、网络盘）不拖住面板，面板打开后再补上。
  static Future<void> waitFor(Future<void> prepared, [Duration limit = const Duration(milliseconds: 300)]) async {
    try {
      // 先转成真正的 Future<void>：传进来的可能是 Future<List<…>>，直接 timeout 会因为 onTimeout 的类型不对出错。
      await prepared.then<void>((_) {}).timeout(limit);
    } catch (_) {
      // 超时或做不出来：面板照常打开，缩略图之后再补上。
    }
  }

  /// [path] 的缩略图；做不出来时为 null。
  Future<File?> of(String path) {
    final FileStat stat;
    try {
      stat = File(path).statSync();
    } on FileSystemException {
      return Future.value();
    }
    if (stat.type != FileSystemEntityType.file) return Future.value();
    final key = sha1.convert(utf8.encode('$path|${stat.size}|${stat.modified.microsecondsSinceEpoch}')).toString();
    return _pending[key] ??= _make(path, File(p.join(_dir.path, '$key.png'))).then((f) {
      if (f != null) _ready[path] = f;
      return f;
    });
  }

  Future<File?> _make(String path, File out) async {
    _prune();
    if (out.existsSync() && out.lengthSync() > 0) {
      try {
        out.setLastModifiedSync(DateTime.now());
      } on FileSystemException {
        // 改不了时间只是可能早点被清掉，不影响显示。
      }
      return out;
    }
    final video = isVideoFile(path) || isGaihuaVideo(path);
    final pdf = isPdfFile(path);
    final image = isImageFile(path);
    if (!video && !pdf && !image) return null;
    await _slot();
    try {
      await _dir.create(recursive: true);
      final part = File('${out.path}.part.png');
      final bool ok;
      if (!video && Platform.isMacOS) {
        final r = await Process.run('/usr/bin/sips', ['-s', 'format', 'png', '-Z', '$edge', path, '--out', part.path]);
        ok = r.exitCode == 0;
      } else if (pdf) {
        // Mac 上面用系统的 sips；别的系统用转换页那套 PDF 库画第一页。
        final file = await PdfFile.open(path);
        try {
          await file.renderPage(1, part.path, png: true, dpi: 60);
        } finally {
          await file.close();
        }
        ok = true;
      } else {
        final exec = executor;
        if (exec == null) return null;
        final r = await exec.run([
          '-y', '-loglevel', 'error',
          // 视频取第 1 秒（开头常是黑场）；不到 1 秒的取第一帧。
          if (video) ...['-ss', '1'],
          '-i', path,
          '-frames:v', '1',
          '-vf', 'scale=$edge:$edge:force_original_aspect_ratio=decrease',
          part.path,
        ]);
        if (!r.ok && video) {
          final again = await exec.run([
            '-y', '-loglevel', 'error', '-i', path, '-frames:v', '1', //
            '-vf', 'scale=$edge:$edge:force_original_aspect_ratio=decrease', part.path,
          ]);
          ok = again.ok;
        } else {
          ok = r.ok;
        }
      }
      if (!ok || !part.existsSync() || part.lengthSync() == 0) {
        if (part.existsSync()) part.deleteSync();
        return null;
      }
      await part.rename(out.path);
      return out;
    } catch (_) {
      return null;
    } finally {
      _release();
    }
  }

  bool _pruned = false;

  /// 每次打开 App 第一次用时，删掉 7 天没用过的缩略图，缓存不会越攒越多。
  void _prune() {
    if (_pruned) return;
    _pruned = true;
    final old = DateTime.now().subtract(const Duration(days: 7));
    try {
      for (final f in _dir.listSync().whereType<File>()) {
        if (f.statSync().modified.isBefore(old)) f.deleteSync();
      }
    } on FileSystemException {
      // 目录还没有，或者删不掉：不影响做缩略图。
    }
  }

  Future<void> _slot() async {
    if (_running < _parallel) {
      _running++;
      return;
    }
    final c = Completer<void>();
    _waiting.add(c);
    await c.future;
  }

  void _release() {
    if (_waiting.isNotEmpty) {
      _waiting.removeAt(0).complete();
    } else {
      _running--;
    }
  }
}
