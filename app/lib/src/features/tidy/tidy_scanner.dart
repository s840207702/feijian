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
import '../../services/asr/local_asr.dart';
import '../../services/desktop_paths.dart';

/// 听一段 16kHz 单声道 PCM 说了什么：每句的开始时间（秒）和字。听不了时返回 null（不记下来，下次再听）。
typedef TidyHear = Future<List<(double start, String text)>?> Function(
  String pcm,
  double seconds, {
  void Function(double progress)? onProgress,
  bool Function()? cancelled,
});

/// 读几张图上的字（图片路径 → 从上到下的每一行，没字是空列表）。读不了的图不在结果里（下次再试）；
/// 读字的程序找不到、出错时返回 null。
typedef TidySee = Future<Map<String, List<String>>?> Function(List<String> images);

/// 找文件、读文件信息：到达时间、拍摄时间、尺寸、时长、相机、画面指纹、有没有人说话。
/// 点开一批时再读内容（[readContent]）：听开头说了什么、读画面上的字，给起名用。
///
/// 读过的记在缓存里（按路径、大小、修改时间），第二次打开只读新来的，很快。
/// 只读，不改任何文件。
class TidyScanner {
  TidyScanner(
    this.executor, {
    List<String>? roots,
    String? cacheFile,
    String? vadModel,
    this.workDir,
    TidyHear? hear,
    bool Function()? canHear,
    TidySee? see,
  }) : _hear = hear ?? _localHear,
       _canHear = canHear ?? (hear == null ? () => AsrModels.instance.ready : () => true),
       _see = see ?? _systemSee,
       roots = roots ?? defaultRoots(),
       _cacheFile = cacheFile ?? p.join(p.dirname(AppSettings.instance.file.path), 'tidy_cache.json'),
       _vadModel = vadModel; // ignore: prefer_initializing_formals

  final MediaExecutor executor;

  /// 要看的文件夹（下载、桌面）。
  final List<String> roots;
  final String _cacheFile;
  final String? _vadModel;
  final Directory? workDir;
  final TidyHear _hear;
  final bool Function() _canHear;
  final TidySee _see;

  /// 一次最多听几个、读几个（一批几百个时不一直等）。
  static const maxHear = 30, maxSee = 60;

  /// 听的时候每个文件占的格子（秒）：开头 [tidyHearSeconds] 秒，后面补静音，好按时间分回各个文件。
  static const _slot = tidyHearSeconds + 2;

  /// 一次交给读字程序几张（好有进度，出错只丢这几张）。
  static const _seeChunk = 10;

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

  /// 读内容（起名用）：有人说话的听开头 [tidyHearSeconds] 秒，[see] 为 true 时再读截图、录屏画面上的字。
  /// 都在本机，读到的记在 [TidyFile.heard]、[TidyFile.seen] 和缓存里，再打开不重读。
  /// [onProgress] 收到读到第几个、一共几个。读不了的跳过、不记下来，不影响整理。
  Future<void> readContent(
    List<TidyFile> files, {
    bool see = false,
    bool Function()? cancelled,
    void Function(int done, int total)? onProgress,
  }) async {
    bool stop() => cancelled?.call() ?? false;
    final cache = _cache ??= _loadCache();
    final entries = <TidyFile, Map<String, Object?>>{};
    for (final f in files) {
      final Map<String, Object?>? entry;
      try {
        entry = cache[_key(f.path, File(f.path).statSync())];
      } on FileSystemException {
        continue;
      }
      // 没在缓存里的（拖进来还没读完之类）照样读，只是不记下来。
      entries[f] = entry ?? <String, Object?>{};
      if (entries[f]!['heard'] case final String h) f.heard = h.isEmpty ? null : h;
      if (entries[f]!['seen'] case final List l) f.seen = l.isEmpty ? null : [for (final x in l) '$x'];
    }
    final hear = _canHear()
        ? [
            for (final MapEntry(key: f, value: e) in entries.entries)
              if (tidyShouldHear(f) && !e.containsKey('heard')) f,
          ].take(maxHear).toList()
        : const <TidyFile>[];
    final look = see
        ? [
            for (final MapEntry(key: f, value: e) in entries.entries)
              if (tidyShouldSee(f) && !e.containsKey('seen')) f,
          ].take(maxSee).toList()
        : const <TidyFile>[];
    if (hear.isEmpty && look.isEmpty) return;
    final total = hear.length + look.length;
    onProgress?.call(0, total);
    final temp = await (await (workDir ?? Directory.systemTemp).create(recursive: true)).createTemp('tidy_read_');
    try {
      if (hear.isNotEmpty) await _hearAll(hear, entries, temp, stop, (d) => onProgress?.call(d, total));
      if (look.isNotEmpty && !stop()) {
        await _seeAll(look, entries, temp, stop, (d) => onProgress?.call(hear.length + d, total));
      }
    } finally {
      try {
        await temp.delete(recursive: true);
      } on FileSystemException {
        // 临时文件删不掉不影响结果。
      }
      _saveCache(cache);
    }
  }

  /// 把要听的开头排成一条（每个占一格 [_slot] 秒），只跑一次识别：模型只加载一次，几十个也快。
  /// 识别出的每句按开始时间分回各自的文件。
  Future<void> _hearAll(
    List<TidyFile> hear,
    Map<TidyFile, Map<String, Object?>> entries,
    Directory temp,
    bool Function() stop,
    void Function(int done) progress,
  ) async {
    const bytesPerSecond = 16000 * 2;
    final slotBytes = (_slot * bytesPerSecond).round();
    final joined = p.join(temp.path, 'hear.pcm');
    final sink = File(joined).openWrite();
    final got = <int>{}; // 抽出了声音的格子
    try {
      for (final (i, f) in hear.indexed) {
        if (stop()) return;
        final pcm = p.join(temp.path, 'h$i.pcm');
        final args = asrAudioArgs(f.path, pcm);
        // 只读开头：-t 写在 -i 前面，FFmpeg 读够了就停。
        args.insertAll(args.indexOf('-i'), ['-t', '$tidyHearSeconds']);
        final r = await executor.run(args);
        var bytes = Uint8List(0);
        if (r.ok && File(pcm).existsSync()) {
          bytes = File(pcm).readAsBytesSync();
          got.add(i);
        }
        if (bytes.length > slotBytes) bytes = bytes.sublist(0, slotBytes);
        sink
          ..add(bytes)
          ..add(Uint8List(slotBytes - bytes.length));
      }
    } finally {
      await sink.close();
    }
    if (got.isEmpty || stop()) return;
    List<(double, String)>? lines;
    try {
      lines = await _hear(
        joined,
        hear.length * _slot,
        onProgress: (x) => progress((x.clamp(0.0, 1.0) * hear.length).floor()),
        cancelled: stop,
      );
    } catch (_) {
      lines = null;
    }
    if (lines == null || stop()) return;
    final texts = <int, List<String>>{};
    for (final (start, text) in lines) {
      final t = text.trim();
      if (t.isNotEmpty) (texts[(start / _slot).floor()] ??= []).add(t);
    }
    for (final i in got) {
      final clean = tidyJoinHeard(texts[i] ?? const []);
      entries[hear[i]]!['heard'] = clean;
      hear[i].heard = clean.isEmpty ? null : clean;
    }
    progress(hear.length);
  }

  /// 读截图、录屏上的字：录屏取 4 成处的一帧，图片直接读；每次交给读字程序 [_seeChunk] 张。
  Future<void> _seeAll(
    List<TidyFile> look,
    Map<TidyFile, Map<String, Object?>> entries,
    Directory temp,
    bool Function() stop,
    void Function(int done) progress,
  ) async {
    var done = 0;
    for (var from = 0; from < look.length; from += _seeChunk) {
      if (stop()) return;
      final images = <TidyFile, String>{};
      for (final (j, f) in look.skip(from).take(_seeChunk).indexed) {
        if (f.media == TidyMedia.photo) {
          images[f] = f.path;
          continue;
        }
        final png = p.join(temp.path, 's${from + j}.png');
        final at = (f.duration * 0.4).toStringAsFixed(2);
        final r = await executor.run(['-y', '-loglevel', 'error', '-ss', at, '-i', f.path, '-frames:v', '1', png]);
        if (r.ok && File(png).existsSync()) images[f] = png;
      }
      final read = images.isEmpty ? const <String, List<String>>{} : await _see(images.values.toList());
      if (read == null) return; // 读字的程序用不了：这次不读了，下次再试
      for (final MapEntry(key: f, value: image) in images.entries) {
        final lines = read[image];
        if (lines == null) continue; // 这张读不了，下次再试
        entries[f]!['seen'] = lines;
        f.seen = lines.isEmpty ? null : lines;
      }
      done += math.min(_seeChunk, look.length - from);
      progress(done);
    }
  }

  /// 用字幕那套本机识别听。
  static Future<List<(double, String)>?> _localHear(
    String pcm,
    double seconds, {
    void Function(double progress)? onProgress,
    bool Function()? cancelled,
  }) async {
    if (!AsrModels.instance.ready) return null;
    final t = await LocalAsr().transcribe(pcm, duration: seconds, onProgress: onProgress, isCancelled: cancelled);
    return [for (final l in t.lines) (l.start, l.fullText)];
  }

  /// 用随包的小程序读字（`yunjing ocr`：Mac 是系统的文字识别，Windows 是系统的 OCR）。一次最多等一分钟。
  static Future<Map<String, List<String>>?> _systemSee(List<String> images) async {
    final bin = tidyOcrBinary();
    if (bin == null) return null;
    final r = await runWithApp(
      bin,
      ['ocr', ...images],
      stdoutEncoding: utf8,
      stderrEncoding: utf8,
      timeout: const Duration(minutes: 1),
    );
    if (r.exitCode != 0) return null;
    return parseTidyOcr(r.stdout as String);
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
      )
      // 点开过、读过内容的（全部整理时不再读，读过的照样用来起名）。
      ..heard = switch (j['heard']) {
        final String h when h.isNotEmpty => h,
        _ => null,
      }
      ..seen = switch (j['seen']) {
        final List l when l.isNotEmpty => [for (final x in l) '$x'],
        _ => null,
      };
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
    // 另一个地方（AI 工具、另开的非剪）可能也写过：把那边新读的并进来，不把它盖掉。
    for (final MapEntry(:key, :value) in _loadCache().entries) {
      final mine = cache[key];
      if (mine == null) {
        cache[key] = value;
      } else {
        for (final MapEntry(key: k, value: v) in value.entries) {
          mine.putIfAbsent(k, () => v);
        }
      }
    }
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

/// 读字的小程序：环境变量 `FEIJIAN_YUNJING`（开发用）→ 程序旁边（打包脚本放进去的，和运镜是同一个）。
String? tidyOcrBinary() {
  final env = Platform.environment['FEIJIAN_YUNJING'];
  if (env != null && File(env).existsSync()) return env;
  final bundled = p.join(p.dirname(Platform.resolvedExecutable), Platform.isWindows ? 'yunjing.exe' : 'yunjing');
  return File(bundled).existsSync() ? bundled : null;
}

/// `yunjing ocr` 的输出：每张图一行 JSON {"path", "lines"}；读不了的是 {"path", "error"}，和认不出的行一样跳过。
Map<String, List<String>> parseTidyOcr(String out) {
  final m = <String, List<String>>{};
  for (final line in const LineSplitter().convert(out)) {
    try {
      final j = jsonDecode(line);
      if (j is Map && j['path'] is String && j['lines'] is List) {
        m[j['path'] as String] = [
          for (final l in j['lines'] as List)
            if (l is String && l.trim().isNotEmpty) l.trim(),
        ];
      }
    } on FormatException {
      // 不是 JSON 的行（警告之类）跳过。
    }
  }
  return m;
}

/// 把听到的几句接成一段：识别出的句子自己带了标点的直接接，没带的补个逗号（不出现“，，”）。
String tidyJoinHeard(List<String> lines) {
  final b = StringBuffer();
  for (final l in lines.map((l) => l.trim()).where((l) => l.isNotEmpty)) {
    if (b.isNotEmpty && !RegExp(r'[。！？!?，,；;：:、]$').hasMatch(b.toString())) b.write('，');
    b.write(l);
  }
  return b.toString().replaceAllMapped(RegExp(r'([，,])[，,]+'), (m) => m[1]!);
}
