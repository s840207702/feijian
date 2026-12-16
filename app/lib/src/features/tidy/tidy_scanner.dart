import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:feijian_core/feijian_core.dart';
import 'package:feijian_engine/feijian_engine.dart';
import 'package:path/path.dart' as p;
import 'package:sherpa_onnx/sherpa_onnx.dart' as so;

import '../../services/app_settings.dart';
import '../../services/asr/asr_models.dart';
import '../../services/desktop_paths.dart';

/// 找文件、读文件信息：到达时间、拍摄时间、尺寸、时长、相机、画面指纹、有没有人说话。
///
/// 读过的记在缓存里（按路径、大小、修改时间），第二次打开只读新来的，很快。
/// 只读，不改任何文件。
class TidyScanner {
  TidyScanner(this.executor, {List<String>? roots, String? cacheFile, String? vadModel, this.workDir})
    : roots = roots ?? defaultRoots(),
      _cacheFile = cacheFile ?? p.join(p.dirname(AppSettings.instance.file.path), 'tidy_cache.json'),
      _vadModel = vadModel; // ignore: prefer_initializing_formals

  final MediaExecutor executor;

  /// 要看的文件夹（下载、桌面）。
  final List<String> roots;
  final String _cacheFile;
  final String? _vadModel;
  final Directory? workDir;

  /// 下载、桌面。
  static List<String> defaultRoots() => [DesktopPaths.downloads(), DesktopPaths.desktop()];

  /// 往下找几层子文件夹（只用来比重复：你建好的文件夹里有一样的，散放的那份就多余）。
  static const depth = 3;

  /// 子文件夹里最多看多少个（下载里堆了几千个时不拖慢）。
  static const maxOthers = 1500;

  /// 整理放到哪个文件夹（在 [roots] 第一个里）。
  static const destName = '整理';

  Map<String, Map<String, Object?>>? _cache;

  /// 找出所有视频、照片、录音（散放的 + 子文件夹里的），读好信息。
  /// [onProgress] 收到已读几个、一共几个（只算要新读的）。
  Future<List<TidyFile>> scan({void Function(int done, int total)? onProgress, bool Function()? cancelled}) async {
    final found = <(String path, String root)>[];
    for (final root in roots) {
      if (!Directory(root).existsSync()) continue;
      found.addAll(await _list(root));
    }
    return read(found, onProgress: onProgress, cancelled: cancelled);
  }

  /// 拖进来的文件、文件夹：全当成散放的一批（root 是它们所在的文件夹）。
  Future<List<TidyFile>> scanDropped(List<String> paths) async {
    final found = <(String, String)>[];
    for (final path in paths) {
      if (FileSystemEntity.isDirectorySync(path)) {
        await for (final e in Directory(path).list(followLinks: false)) {
          if (e is File && tidyMediaOf(e.path) != null && !tidyIgnored(p.basename(e.path)) && !isHiddenPath(e.path)) {
            found.add((e.path, path));
          }
        }
      } else if (tidyMediaOf(path) != null && !tidyIgnored(p.basename(path))) {
        found.add((path, p.dirname(path)));
      }
    }
    return read(found);
  }

  Future<List<(String, String)>> _list(String root) async {
    final loose = <(String, String)>[], others = <(String, String)>[];
    Future<void> walk(Directory dir, int level) async {
      try {
        await for (final e in dir.list(followLinks: false)) {
          final name = p.basename(e.path);
          if (tidyIgnored(name)) continue;
          if (e is Directory) {
            // 应用、照片图库、整理里的“待删”不进去。
            if (level >= depth || name.endsWith('.app') || name.endsWith('.photoslibrary') || name == tidyTrashFolder) {
              continue;
            }
            await walk(e, level + 1);
          } else if (e is File && tidyMediaOf(e.path) != null && !isHiddenPath(e.path)) {
            if (level == 0) {
              loose.add((e.path, root));
            } else if (others.length < maxOthers) {
              others.add((e.path, root));
            }
          }
        }
      } on FileSystemException {
        // 读不了的文件夹跳过。
      }
    }

    await walk(Directory(root), 0);
    return [...loose, ...others];
  }

  /// 读文件信息（有缓存的直接用）。
  Future<List<TidyFile>> read(
    List<(String path, String root)> files, {
    void Function(int done, int total)? onProgress,
    bool Function()? cancelled,
  }) async {
    final cache = _cache ??= _loadCache();
    final out = <TidyFile>[];
    final todo = <(String, String, FileStat)>[];
    for (final (path, root) in files) {
      final stat = File(path).statSync();
      if (stat.type != FileSystemEntityType.file || stat.size == 0) continue;
      final hit = cache[_key(path, stat)];
      if (hit != null) {
        out.add(_fromJson(path, root, stat, hit));
      } else {
        todo.add((path, root, stat));
      }
    }
    if (todo.isEmpty) return _distinct(out);
    final mac = Platform.isMacOS ? await _mdls([for (final t in todo) t.$1]) : const <String, Map<String, String>>{};
    final temp = await (await (workDir ?? Directory.systemTemp).create(recursive: true)).createTemp('tidy_');
    var done = 0;
    onProgress?.call(0, todo.length);
    try {
      // 同时读 3 个（每个一次 FFmpeg）。
      final queue = [...todo];
      Future<void> worker(int w) async {
        while (queue.isNotEmpty) {
          if (cancelled?.call() ?? false) return;
          final (path, root, stat) = queue.removeAt(0);
          try {
            final json = await _readOne(path, stat, mac[path] ?? const {}, p.join(temp.path, 'w$w'));
            cache[_key(path, stat)] = json;
            out.add(_fromJson(path, root, stat, json));
          } catch (_) {
            // 读不了（坏文件、没权限）的就不管它。
          }
          onProgress?.call(++done, todo.length);
        }
      }

      await Future.wait([for (var w = 0; w < 3; w++) worker(w)]);
    } finally {
      try {
        await temp.delete(recursive: true);
      } on FileSystemException {
        // 临时文件删不掉不影响结果。
      }
      _saveCache(cache);
    }
    return _distinct(out);
  }

  /// 同一个文件只留一个：拖了两次、路径只差大小写、下载和桌面其实是同一个文件夹时，会读到两条（复审 W05）。
  static List<TidyFile> _distinct(List<TidyFile> files) {
    final out = <TidyFile>[];
    final seen = <String, List<TidyFile>>{};
    for (final f in files) {
      final alike = seen['${f.size}|${f.quick}'] ??= [];
      if (alike.any((o) => isSameFile(o.path, f.path))) continue;
      alike.add(f);
      out.add(f);
    }
    return out;
  }

  static String _key(String path, FileStat s) => '$path|${s.size}|${s.modified.millisecondsSinceEpoch}';

  /// Mac 上一次问系统要一批文件的“添加日期”、拍摄日期、相机型号、尺寸。
  Future<Map<String, Map<String, String>>> _mdls(List<String> paths) async {
    // mdls -raw 按属性名的字母顺序输出（不管参数顺序），这里也按字母排。
    const names = [
      'kMDItemAcquisitionModel',
      'kMDItemContentCreationDate',
      'kMDItemDateAdded',
      'kMDItemPixelHeight',
      'kMDItemPixelWidth',
    ];
    final out = <String, Map<String, String>>{};
    for (var i = 0; i < paths.length; i += 80) {
      final part = paths.sublist(i, math.min(i + 80, paths.length));
      try {
        final r = await Process.run('/usr/bin/mdls', [
          '-raw',
          for (final n in names) ...['-name', n],
          ...part,
        ], stdoutEncoding: utf8);
        final values = '${r.stdout}'.split('\u0000');
        for (final (j, path) in part.indexed) {
          final m = <String, String>{};
          for (final (k, n) in names.indexed) {
            final v = j * names.length + k < values.length ? values[j * names.length + k].trim() : '(null)';
            if (v.isNotEmpty && v != '(null)') m[n] = v;
          }
          out[path] = m;
        }
      } catch (_) {
        // 问不到就用文件自己的时间。
      }
    }
    return out;
  }

  static DateTime? _mdDate(String? s) {
    if (s == null) return null;
    // “2026-12-09 09:56:22 +0000”
    final m = RegExp(r'^(\d{4}-\d\d-\d\d) (\d\d:\d\d:\d\d) \+0000$').firstMatch(s);
    return m == null ? null : DateTime.tryParse('${m[1]}T${m[2]}Z')?.toLocal();
  }

  Future<Map<String, Object?>> _readOne(String path, FileStat stat, Map<String, String> md, String tempBase) async {
    final media = tidyMediaOf(path)!;
    // 到达时间：Mac 上是“添加日期”（隔空投送、下载、拷贝进来的那一刻）；Windows 上 changed 就是创建时间。
    final added = _mdDate(md['kMDItemDateAdded']) ?? stat.changed;
    DateTime? shot = _mdDate(md['kMDItemContentCreationDate']);
    String? camera = md['kMDItemAcquisitionModel'];
    int? width = int.tryParse(md['kMDItemPixelWidth'] ?? ''), height = int.tryParse(md['kMDItemPixelHeight'] ?? '');
    var duration = 0.0;
    var hasAudio = media == TidyMedia.audio;
    if (media != TidyMedia.photo || width == null) {
      try {
        final r = await executor.probe(path);
        duration = media == TidyMedia.photo ? 0 : (r.duration?.inMicroseconds ?? 0) / 1e6;
        width = r.displayWidth ?? width;
        height = r.displayHeight ?? height;
        hasAudio = r.hasAudio;
        final tags = {for (final e in r.tags.entries) e.key.toLowerCase(): e.value};
        camera ??= tags['com.apple.quicktime.model'] ?? tags['com.android.model'] ?? tags['model'];
        shot =
            DateTime.tryParse(tags['com.apple.quicktime.creationdate'] ?? '')?.toLocal() ??
            DateTime.tryParse(tags['creation_time'] ?? '')?.toLocal() ??
            shot;
      } catch (_) {
        if (media != TidyMedia.photo) rethrow;
      }
    }

    final prints = <String>[];
    double? speech;
    if (media != TidyMedia.audio) {
      final outs = [for (var i = 0; i < (media == TidyMedia.video ? 3 : 1); i++) '$tempBase.$i.gray'];
      final pcm = media == TidyMedia.video && hasAudio ? '$tempBase.pcm' : null;
      final r = await executor.run(tidyProbeArgs(path, duration: duration, outs: outs, pcm: pcm));
      if (r.ok) {
        for (final o in outs) {
          final f = File(o);
          if (f.existsSync()) prints.add(base64.encode(tidyPrint(await f.readAsBytes())));
        }
        if (prints.length != outs.length) prints.clear();
        if (pcm != null && File(pcm).existsSync()) speech = await _speech(pcm);
      }
      for (final o in [...outs, ?pcm]) {
        try {
          File(o).deleteSync();
        } on FileSystemException {
          // 没生成就算了。
        }
      }
    } else {
      final pcm = '$tempBase.pcm';
      final r = await executor.run([
        '-hide_banner', '-nostats', '-v', 'error', '-i', path, //
        '-t', '90', '-ac', '1', '-ar', '16000', '-f', 's16le', '-y', pcm,
      ]);
      if (r.ok) speech = await _speech(pcm);
      try {
        File(pcm).deleteSync();
      } on FileSystemException {
        // 没生成就算了。
      }
    }
    return {
      'added': added.millisecondsSinceEpoch,
      'shot': shot?.millisecondsSinceEpoch,
      'w': width,
      'h': height,
      'dur': duration,
      'cam': camera,
      'speech': speech,
      'quick': await _quick(path, stat.size),
      'prints': prints,
    };
  }

  /// 快速指纹撞上的几个，再读整个文件比一遍（[TidyFile.full]）；只有整个内容一样才算一模一样。
  /// 一次一个文件地读，不会同时读一堆大文件。算过的记着（路径、大小、改动时间都没变就不再读）。
  Future<void> confirmSame(Iterable<TidyFile> files) async {
    final groups = <String, List<TidyFile>>{};
    for (final f in files) {
      if (f.quick case final q?) (groups[q] ??= []).add(f);
    }
    for (final g in groups.values) {
      if (g.length < 2) continue;
      for (final f in g) {
        if (f.full != null) continue;
        try {
          f.full = await _fullOf(f.path);
        } on FileSystemException {
          // 读不了的就不算一模一样。
        }
      }
    }
  }

  /// 现在再核一次：两个文件都在、不是同一个文件、整个内容一样。没改过的用算过的指纹，不重读。
  Future<bool> sameContent(String a, String b) async {
    final x = File(a).statSync(), y = File(b).statSync();
    if (x.type != FileSystemEntityType.file || y.type != FileSystemEntityType.file || x.size != y.size) return false;
    if (isSameFile(a, b)) return false;
    try {
      return await _fullOf(a) == await _fullOf(b);
    } on FileSystemException {
      return false;
    }
  }

  /// 文件挪了地方：算过的指纹跟着走（内容没变，不用再读一遍）。
  void moved(String from, String to) {
    final key = _key(to, File(to).statSync());
    if (_full['$from${key.substring(to.length)}'] case final hash?) _full[key] = hash;
  }

  Future<String> _fullOf(String path) async =>
      _full[_key(path, File(path).statSync())] ??= (await sha1.bind(File(path).openRead()).first).toString();

  final _full = <String, String>{};

  /// 文件大小 + 头尾各 64KB 的指纹。
  static Future<String> _quick(String path, int size) async {
    final raf = await File(path).open();
    try {
      const n = 64 * 1024;
      final head = await raf.read(n);
      Uint8List tail = Uint8List(0);
      if (size > n * 2) {
        await raf.setPosition(size - n);
        tail = await raf.read(n);
      }
      return sha1.convert([...utf8.encode('$size|'), ...head, ...tail]).toString();
    } finally {
      await raf.close();
    }
  }

  /// 有人说话的时间占几成：本地断句模型（silero-vad，随包带的，不用下载）。
  Future<double?> _speech(String pcm) async {
    final models = AsrModels.instance;
    var vad = _vadModel;
    if (vad == null) {
      try {
        await models.installBundled();
        vad = models.vadModel;
      } catch (_) {
        return null;
      }
    }
    final model = vad;
    if (File(pcm).lengthSync() < 3200) return 0;
    try {
      return await Isolate.run(() => _speechRatio(pcm, model));
    } catch (_) {
      return null;
    }
  }

  static TidyFile _fromJson(String path, String root, FileStat stat, Map<String, Object?> j) {
    DateTime? t(Object? v) => v is int ? DateTime.fromMillisecondsSinceEpoch(v) : null;
    return TidyFile(
      path: path,
      root: root,
      size: stat.size,
      added: t(j['added']) ?? stat.changed,
      shot: t(j['shot']),
      width: j['w'] as int?,
      height: j['h'] as int?,
      duration: (j['dur'] as num?)?.toDouble() ?? 0,
      camera: j['cam'] as String?,
      speech: (j['speech'] as num?)?.toDouble(),
      quick: j['quick'] as String?,
      prints: [for (final s in (j['prints'] as List?) ?? const []) base64.decode(s as String)],
    );
  }

  Map<String, Map<String, Object?>> _loadCache() {
    try {
      final raw = jsonDecode(File(_cacheFile).readAsStringSync());
      if (raw is Map && raw['v'] == 1 && raw['files'] is Map) {
        return {
          for (final e in (raw['files'] as Map).entries) e.key as String: Map<String, Object?>.from(e.value as Map),
        };
      }
    } catch (_) {
      // 没有或坏了就从头读。
    }
    return {};
  }

  void _saveCache(Map<String, Map<String, Object?>> cache) {
    // 只留还在的文件。
    cache.removeWhere((k, _) => !File(k.substring(0, k.indexOf('|'))).existsSync());
    try {
      File(_cacheFile)
        ..parent.createSync(recursive: true)
        ..writeAsStringSync(jsonEncode({'v': 1, 'files': cache}));
    } catch (_) {
      // 存不了下次重读。
    }
  }
}

/// 在后台 isolate 里跑：16kHz 单声道 PCM 里有人说话的时间占几成。
double _speechRatio(String pcm, String model) {
  so.initBindings();
  final vad = so.VoiceActivityDetector(
    config: so.VadModelConfig(
      sileroVad: so.SileroVadModelConfig(model: model, minSilenceDuration: 0.25, maxSpeechDuration: 30),
      sampleRate: 16000,
      debug: false,
    ),
    bufferSizeInSeconds: 120,
  );
  try {
    final bytes = File(pcm).readAsBytesSync();
    final data = ByteData.sublistView(bytes);
    final n = bytes.length ~/ 2;
    final samples = Float32List(n);
    for (var i = 0; i < n; i++) {
      samples[i] = data.getInt16(i * 2, Endian.little) / 32768.0;
    }
    var speech = 0;
    void drain() {
      while (!vad.isEmpty()) {
        speech += vad.front().samples.length;
        vad.pop();
      }
    }

    for (var i = 0; i < n; i += 512) {
      vad.acceptWaveform(Float32List.sublistView(samples, i, math.min(i + 512, n)));
      drain();
    }
    vad.flush();
    drain();
    return n == 0 ? 0 : math.min(1.0, speech / n);
  } finally {
    vad.free();
  }
}
