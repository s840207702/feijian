import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:feijian_core/feijian_core.dart';
import 'package:feijian_engine/feijian_engine.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../../services/app_progress.dart';
import '../../services/batch_watch.dart';
import '../../services/desktop_paths.dart';
import '../../services/engine_service.dart';

/// 拖进来的一个文件。
class TongbuItem {
  TongbuItem({
    required this.path,
    required this.label,
    this.probe,
    this.problem,
    this.duration = 0,
    this.pcm,
    this.deviceKey = '',
    this.deviceName,
  });

  final String path;

  /// 给人看的名字（多个文件夹时带上子文件夹）。
  final String label;
  final ProbeResult? probe;

  /// 用不了的原因（读不了、没有声音、太短）；能用时为 null。
  final String? problem;

  /// 多长（秒）：按读出来的声音算，和对齐用的是同一个时间。
  final double duration;

  /// 读出来的声音（8000 Hz 单声道 16 位，临时文件）。
  final String? pcm;
  final String deviceKey;
  final String? deviceName;

  bool get ok => problem == null;
  bool get video => probe?.hasVideo ?? false;

  /// 画面实际显示的宽高（手机竖拍常存成横的 + 旋转）。
  (int, int)? get size {
    final w = probe?.width, h = probe?.height;
    if (w == null || h == null) return null;
    final turned = (probe!.rotation.abs() % 180) == 90;
    return turned ? (h, w) : (w, h);
  }
}

/// 时间线上的一行（一台设备）。
class TongbuLane {
  const TongbuLane(this.name, this.video, this.items);

  final String name;
  final bool video;

  /// 这行的文件在 [TongbuScan.items] 里的位置，按时间排好。
  final List<int> items;
}

/// 一次拖进来、对好的结果。用户在拿不准的片段上挑了位置、或者不要某段时，[layout] 和 [lanes] 会换。
class TongbuScan {
  TongbuScan(this.items, this.edges, this.layout);

  final List<TongbuItem> items;

  /// 能用的文件在 [items] 里的位置；[edges]、[layout] 里的编号都按这个顺序。
  late final List<int> usable = [
    for (final (i, f) in items.indexed)
      if (f.ok) i,
  ];
  final List<SyncEdge> edges;
  SyncLayout layout;
  final Map<int, int> choices = {};
  final Set<int> dropped = {};

  /// 第 [item] 个文件放在时间线的哪里；没对上、不要的是 null。
  SyncPlace? placeOf(int item) {
    final k = usable.indexOf(item);
    return k < 0 ? null : layout.places[k];
  }

  double endOf(int item) {
    final pl = placeOf(item)!;
    return pl.start + pl.scale * items[item].duration;
  }

  double get total => layout.total([for (final i in usable) items[i].duration]);

  List<TongbuLane> get lanes {
    final files = <SyncLaneFile>[
      for (final i in usable)
        if (placeOf(i) case final pl?)
          (
            index: i,
            key: items[i].deviceKey,
            name: items[i].deviceName,
            video: items[i].video,
            start: pl.start,
            end: endOf(i),
          ),
    ];
    return [for (final l in syncLanes(files)) TongbuLane(l.name, l.video, l.files)];
  }

  /// 读不了、没有声音、太短的。
  List<TongbuItem> get problems => [
    for (final f in items)
      if (!f.ok) f,
  ];

  /// 能读、但和别的都对不上的（不是这一场的）。
  List<TongbuItem> get unmatched => [
    for (final i in usable)
      if (placeOf(i) == null && !dropped.contains(usable.indexOf(i))) items[i],
  ];

  /// 拿不准、要用户试听挑的。
  List<int> get unsure => [
    for (final i in usable)
      if (placeOf(i)?.unsure ?? false) i,
  ];

  int get placedCount => usable.where((i) => placeOf(i) != null).length;
}

/// 出好的东西。
class TongbuOutcome {
  const TongbuOutcome({
    this.folder,
    this.files = const [],
    this.check,
    this.poster,
    this.errors = const [],
    this.cancelled = false,
    this.seconds = 0,
  });

  final String? folder;

  /// 每台设备一个文件。
  final List<String> files;

  /// 拼屏检查视频；只有录音、没有视频时为 null。
  final String? check;

  /// 拼屏里挑的一帧（做完的卡片上显示）。
  final String? poster;
  final List<(String, String)> errors;
  final bool cancelled;

  /// 用了多久（秒）。
  final double seconds;
}

class TongbuException implements Exception {
  TongbuException(this.message);
  final String message;
  @override
  String toString() => message;
}

/// 读出来的声音（8000 Hz 单声道 16 位的临时文件），按采样点随读随取，长录音不用整条放进内存。
class _PcmAudio implements SyncAudio {
  _PcmAudio(String path) : _file = File(path).openSync(), length = File(path).lengthSync() ~/ 2;

  final RandomAccessFile _file;

  @override
  final int length;

  @override
  Float64List read(int from, int count) {
    final out = Float64List(count);
    final lo = math.max(0, from), hi = math.min(length, from + count);
    if (hi <= lo) return out;
    _file.setPositionSync(lo * 2);
    final bytes = Uint8List.fromList(_file.readSync((hi - lo) * 2));
    final s = bytes.buffer.asInt16List(0, bytes.length ~/ 2);
    for (var i = 0; i < s.length; i++) {
      out[lo - from + i] = s[i] / 32768;
    }
    return out;
  }

  void close() => _file.closeSync();
}

/// 在另一个线程里算一条声音的起伏曲线（边读边算）。
Future<Float32List> _envelope(String pcm) => Isolate.run(() {
  final e = SyncEnvelope();
  final file = File(pcm).openSync();
  try {
    while (true) {
      final bytes = file.readSync(1 << 20);
      if (bytes.isEmpty) break;
      final whole = Uint8List.fromList(bytes.sublist(0, bytes.length - bytes.length % 2));
      final s = whole.buffer.asInt16List();
      e.add([for (final v in s) v / 32768]);
    }
  } finally {
    file.closeSync();
  }
  return e.close();
});

/// 在另一个线程里挂时间线（要读声音细对）。
/// 在另一个线程里算 [work]；[cancel] 一停就直接结束那个线程、返回 null（审查 R14：比对一大批文件要好一会儿，
/// 停了不能等它算完）。算的时候出错抛 [TongbuException]。
Future<T?> _killable<T>(T Function() work, CancelToken? cancel) async {
  if (cancel == null) return Isolate.run(work);
  if (cancel.isCancelled) return null;
  final port = ReceivePort();
  final iso = await Isolate.spawn<SendPort>(
    (sp) => Isolate.exit(sp, (work(),)),
    port.sendPort,
    onError: port.sendPort,
    onExit: port.sendPort,
  );
  cancel.onCancel(() => iso.kill(priority: Isolate.immediate));
  final msg = await port.first;
  port.close();
  if (cancel.isCancelled) return null;
  if (msg case (final T value,)) return value;
  if (msg case [final String error, _]) throw TongbuException('比对出错：$error');
  return null;
}

Future<SyncLayout?> _place(
  List<String> pcms,
  List<bool> video,
  List<SyncEdge> edges,
  Map<int, int> choices,
  Set<int> dropped, [
  CancelToken? cancel,
]) => _killable(() {
  final audio = [for (final f in pcms) _PcmAudio(f)];
  try {
    return syncPlace(audio: audio, video: video, edges: edges, choices: choices, dropped: dropped);
  } finally {
    for (final a in audio) {
      a.close();
    }
  }
}, cancel);

/// 机位：拖进来读声音、对好（[scan]），面板里看结果、挑拿不准的（[choose]、[drop]、[preview]），再出文件（[run]）。
class TongbuController extends ChangeNotifier {
  TongbuController(this.engine, {DateTime Function()? now, this.workDir, String Function()? outputBase})
    : _now = now ?? DateTime.now,
      _outputBase = outputBase ?? DesktopPaths.desktop;

  final EngineService engine;
  final DateTime Function() _now;
  final String Function() _outputBase;
  final Directory? workDir;
  bool _disposed = false;

  bool _scanning = false, _running = false;
  bool get busy => _scanning || _running;
  bool get running => _running;

  String? _status;
  String? get status => _status;

  CancelToken? _cancel;
  Directory? _temp;

  /// 最近一次对好的结果（面板用）。
  TongbuScan? scan;

  /// 最近一次出好的（做完的卡片用）；拖进新的一批或关掉卡片时清掉。
  TongbuOutcome? outcome;

  MediaExecutor get _exec => engine.executor!;

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  void _setStatus(String? s) {
    _status = s;
    _notify();
  }

  void cancel() => _cancel?.cancel();

  void closeOutcome() {
    outcome = null;
    _notify();
  }

  /// 文件和文件夹（递归）里的视频、音频，跳过以前出的成品。每个文件顺带算出“从文件夹看是哪台设备”：
  /// 拖进来好几个文件夹时，每个文件夹是一台；只拖一个文件夹、里面分了子文件夹时，每个子文件夹是一台。
  static Future<List<(String, String?)>> collect(List<String> paths, {List<String>? skipped}) async {
    final dirs = paths.where(FileSystemEntity.isDirectorySync).toList();
    final files = (await collectFiles(
      paths,
      skipped: skipped,
    )).where((f) => (isVideoFile(f) || isAudioFile(f)) && !_isOutput(f)).toList();
    String? folderOf(String f) {
      if (dirs.length > 1) {
        final d = dirs.where((d) => p.isWithin(d, f)).firstOrNull;
        return d == null ? null : p.basename(d);
      }
      if (dirs.length == 1) {
        final rel = p.split(p.relative(f, from: dirs.single));
        final subs = {
          for (final g in files)
            if (p.isWithin(dirs.single, g) && p.split(p.relative(g, from: dirs.single)).length > 1)
              p.split(p.relative(g, from: dirs.single)).first,
        };
        return rel.length > 1 && subs.length > 1 ? rel.first : null;
      }
      return null;
    }

    return [for (final f in files) (f, folderOf(f))];
  }

  static bool _isOutput(String f) => p.split(f).any((part) => part.startsWith('${syncFolderPrefix}_'));

  Future<void> _clearTemp() async {
    final t = _temp;
    _temp = null;
    try {
      if (t != null && t.existsSync()) await t.delete(recursive: true);
    } on FileSystemException {
      // 临时文件删不掉不影响结果。
    }
  }

  /// 读每个文件的声音、两两比、挂时间线。取消时返回 null。
  Future<TongbuScan?> analyze(List<(String, String?)> files) async {
    if (engine.executor == null) throw TongbuException(engine.unavailableReason ?? 'FFmpeg 不可用');
    if (busy) throw TongbuException('正在处理中，请稍候');
    _scanning = true;
    outcome = null;
    final cancel = _cancel = CancelToken();
    final base = files.length > 1 ? _commonBase([for (final f in files) f.$1]) : '';
    try {
      await _clearTemp();
      final temp = _temp = await (workDir ?? Directory.systemTemp).createTemp('tongbu_');
      final items = <TongbuItem>[];
      final envs = <Float32List>[];
      for (final (i, (path, folder)) in files.indexed) {
        if (cancel.isCancelled || _disposed) return null;
        final label = base.isEmpty ? p.basename(path) : p.relative(path, from: base);
        _setStatus('正在读声音 ${i + 1}/${files.length}…');
        AppProgress.set((i / files.length * 90).floor(), '正在读声音 ${i + 1}/${files.length}');
        TongbuItem bad(String problem, [ProbeResult? probe]) =>
            TongbuItem(path: path, label: label, probe: probe, problem: problem);
        final ProbeResult probe;
        try {
          probe = await _exec.probe(path);
        } catch (_) {
          items.add(bad('读不了'));
          continue;
        }
        if (!probe.hasAudio) {
          items.add(bad('没有声音', probe));
          continue;
        }
        final pcm = p.join(temp.path, 'a$i.pcm');
        final r = await _exec.run(syncDecodeArgs(path, pcm), cancel: cancel);
        if (cancel.isCancelled) return null;
        if (!r.ok || !File(pcm).existsSync()) {
          items.add(bad('读不了', probe));
          continue;
        }
        final duration = File(pcm).lengthSync() / 2 / kSyncSampleRate;
        if (duration < 3.5) {
          items.add(bad('太短（不到 4 秒）', probe));
          continue;
        }
        envs.add(await _envelope(pcm));
        final dims = probe.hasVideo ? _dims(probe) : null;
        final device = syncDevice(
          path: path,
          video: probe.hasVideo,
          tags: probe.tags,
          width: dims?.$1,
          height: dims?.$2,
          folder: folder,
        );
        items.add(
          TongbuItem(
            path: path,
            label: label,
            probe: probe,
            duration: duration,
            pcm: pcm,
            deviceKey: device.key,
            deviceName: device.name,
          ),
        );
      }
      if (cancel.isCancelled) return null;
      final ok = items.where((f) => f.ok).toList();
      if (ok.length < 2) {
        return scan = TongbuScan(items, const [], SyncLayout([for (final _ in ok) null], -1));
      }
      _setStatus('正在比对声音…');
      AppProgress.set(92, '正在比对声音');
      final edges = await _killable(() => syncMatchAll(envs), cancel);
      if (edges == null || cancel.isCancelled) return null;
      final layout = await _place(
        [for (final f in ok) f.pcm!],
        [for (final f in ok) f.video],
        edges,
        const {},
        const {},
        cancel,
      );
      if (layout == null || cancel.isCancelled) return null;
      return scan = TongbuScan(items, edges, layout);
    } finally {
      _scanning = false;
      _cancel = null;
      _status = null;
      cancel.isCancelled ? AppProgress.stopped() : AppProgress.reset();
      _notify();
    }
  }

  static (int, int) _dims(ProbeResult probe) {
    final w = probe.width ?? 0, h = probe.height ?? 0;
    return (probe.rotation.abs() % 180) == 90 ? (h, w) : (w, h);
  }

  static String _commonBase(List<String> files) {
    var base = p.dirname(files.first);
    while (!files.every((f) => p.isWithin(base, f))) {
      final up = p.dirname(base);
      if (up == base) return '';
      base = up;
    }
    return base;
  }

  Future<void> _replace() async {
    final s = scan;
    if (s == null) return;
    final ok = [for (final i in s.usable) s.items[i]];
    s.layout = (await _place(
      [for (final f in ok) f.pcm!],
      [for (final f in ok) f.video],
      s.edges,
      s.choices,
      s.dropped,
    ))!;
    _notify();
  }

  /// 拿不准的第 [item] 个文件改用第 [choice] 处。
  Future<void> choose(int item, int choice) async {
    final s = scan;
    if (s == null) return;
    s.choices[s.usable.indexOf(item)] = choice;
    await _replace();
  }

  /// 不要第 [item] 个文件。
  Future<void> drop(int item) async {
    final s = scan;
    if (s == null) return;
    s.dropped.add(s.usable.indexOf(item));
    await _replace();
  }

  /// 试听拿不准的第 [item] 个文件放在第 [choice] 处的样子：它的画面配上它挂靠的那条声音，最多 15 秒，做好用系统播放器打开。
  Future<String?> preview(int item, int choice) async {
    final s = scan;
    final temp = _temp;
    final pl = s?.placeOf(item);
    if (s == null || temp == null || pl == null || pl.parent == null) return null;
    final parentItem = s.usable[pl.parent!];
    final parent = s.placeOf(parentItem)!;
    final start = pl.choices.isEmpty ? pl.start : pl.choices[choice];
    final f = s.items[item], other = s.items[parentItem];
    // 从两边都有声音的地方开始：子文件第 t 秒在时间线第 start + t 秒（视频不拉伸），父文件第 (时间线 − 父起点) / 父倍率 秒。
    final from = math.max(0.0, parent.start - start) + 0.2;
    final otherFrom = (start + from - parent.start) / parent.scale;
    final seconds = math.min(15.0, math.min(f.duration - from, other.duration - otherFrom));
    if (seconds < 1) return null;
    final out = p.join(temp.path, 'preview_${item}_$choice.mp4');
    final plan = await engine.encodePlan();
    final media = f.video ? f.path : other.path;
    final sound = f.video ? other.path : f.path;
    final r = await _exec.run(
      syncPreviewArgs(
        video: media,
        videoFrom: f.video ? from : otherFrom,
        audio: sound,
        audioFrom: f.video ? otherFrom : from,
        seconds: seconds,
        output: out,
        encode: h264EncodeArgs(plan.encoder),
      ),
    );
    if (!r.ok) throw TongbuException('试听做不出来：${_tail(r.log)}');
    return out;
  }

  /// 大约要多久出完（秒）：按时间线长度和视频行数估（M 系列 Mac 实测约每行每秒 0.1 秒）。
  double estimate(TongbuScan s) {
    final lanes = s.lanes;
    final videos = lanes.where((l) => l.video).length;
    return s.total * (videos * 0.12 + (videos > 0 ? 0.05 : 0) + 0.01);
  }

  /// 每台设备出一条对齐好的文件，再出一条拼屏检查视频。都放进存放位置下新建的 `非丨机位导出_时间`。
  Future<TongbuOutcome> run(TongbuScan s) async {
    if (engine.executor == null) throw TongbuException(engine.unavailableReason ?? 'FFmpeg 不可用');
    if (busy) throw TongbuException('正在处理中，请稍候');
    final lanes = s.lanes;
    if (lanes.isEmpty) throw TongbuException('没有对上的文件');
    _running = true;
    outcome = null;
    final cancel = _cancel = CancelToken();
    final watch = Stopwatch()..start();
    final total = s.total;
    final files = <String>[];
    final made = MadeFiles();
    final errors = <(String, String)>[];
    String? folder, check, poster;
    final steps = lanes.length + (lanes.any((l) => l.video) ? 1 : 0);
    var step = 0;
    void report(double part, String what) {
      final pct = ((step + part.clamp(0.0, 1.0)) / steps * 100).floor().clamp(0, 99);
      AppProgress.set(pct, '出文件 ${step + 1}/$steps');
      _status = what;
      _notify();
    }

    try {
      final root = _outputBase();
      await Directory(root).create(recursive: true);
      folder = await createUniqueFolder(p.join(root, timestampedFolderName(syncFolderPrefix, _now())));
      final temp = _temp ?? await (workDir ?? Directory.systemTemp).createTemp('tongbu_');
      _temp = temp;
      final plan = await engine.encodePlan();
      final videoOuts = <(TongbuLane, String)>[];
      String? soundOut;
      // 文件名先一起定好（不互相重名，也不和拼屏重名）；每一步先写临时文件，成功了才改成正式的名字，
      // 失败只删自己那个临时文件，不碰已经出好的（审查 R06）。
      final names = syncOutputNames([for (final l in lanes) SyncLane(l.name, l.video, const [])]);
      for (final (k, lane) in lanes.indexed) {
        if (cancel.isCancelled || _disposed) break;
        report(0, '正在出 ${lane.name}（${step + 1}/$steps）');
        try {
          final out = await writeOutput(
            p.join(folder, names[k]),
            (part) => _renderLane(s, lane, part, total, temp.path, plan, cancel, (x) => report(x, _status ?? '')),
          );
          made.add(out);
          files.add(out);
          if (lane.video) {
            videoOuts.add((lane, out));
          } else {
            soundOut ??= out;
          }
        } on TongbuException catch (e) {
          if (cancel.isCancelled) break;
          errors.add((lane.name, e.message));
        }
        step++;
      }
      if (!cancel.isCancelled && videoOuts.isNotEmpty) {
        report(0, '正在出对齐检查（$steps/$steps）');
        try {
          final out = await writeOutput(
            p.join(folder, syncCheckName),
            (part) => _renderCheck(
              s,
              videoOuts,
              soundOut,
              part,
              total,
              temp.path,
              plan,
              cancel,
              (x) => report(x, _status ?? ''),
            ),
          );
          made.add(out);
          check = out;
          poster = await _poster(s, videoOuts.map((v) => v.$1).toList(), out, temp.path);
        } on TongbuException catch (e) {
          if (!cancel.isCancelled) errors.add(('对齐检查', e.message));
        }
        step++;
      }
    } on FileSystemException catch (e) {
      errors.add(('存放位置', '无法写入：${e.path ?? ''}\n${e.osError?.message ?? e.message}'));
    } finally {
      _running = false;
      _cancel = null;
      _status = null;
      _notify();
    }
    // 停了、一份都没出成：只删自己出的，文件夹空了才收走；你放进去的东西都留着（复审 B13）。
    if (cancel.isCancelled) {
      await made.deleteAll();
      if (folder != null) await removeIfEmpty(folder);
      AppProgress.stopped(note: files.isEmpty ? null : '这次生成的已删除');
      return const TongbuOutcome(cancelled: true);
    }
    if (files.isEmpty) {
      await made.deleteAll();
      if (folder != null) await removeIfEmpty(folder);
      AppProgress.reset();
      return TongbuOutcome(errors: errors);
    }
    AppProgress.set(100, '对齐好了');
    final o = TongbuOutcome(
      folder: folder,
      files: files,
      check: check,
      poster: poster,
      errors: errors,
      seconds: watch.elapsedMilliseconds / 1000,
    );
    outcome = o;
    _notify();
    return o;
  }

  Future<void> _renderLane(
    TongbuScan s,
    TongbuLane lane,
    String out,
    double total,
    String tempDir,
    EncodePlan plan,
    CancelToken cancel,
    void Function(double) report,
  ) async {
    final items = [for (final i in lane.items) s.items[i]];
    final places = [for (final i in lane.items) s.placeOf(i)!];
    final script = p.join(tempDir, 'lane_${DateTime.now().microsecondsSinceEpoch}.txt');
    final List<String> args;
    if (lane.video) {
      final first = items.first;
      final (w0, h0) = first.size ?? (1920, 1080);
      final width = w0 ~/ 2 * 2, height = h0 ~/ 2 * 2;
      final fpsText = first.probe?.frameRate ?? '30';
      final fps = parseFrameRate(fpsText);
      final segments = syncSegments(
        [for (final (k, f) in items.indexed) (start: places[k].start, duration: f.duration)],
        fps: fps,
        total: total,
      );
      final hdrs = [for (final f in items) engine.hdrFor(plan, f.probe?.colorTransfer, keep: false)];
      final clips = <SyncClipInput>[
        for (final (k, f) in items.indexed)
          (
            hasAudio: f.probe?.hasAudio ?? false,
            pre: hdrs[k].toSdr == null ? null : hdrToSdrFilter(hdrs[k].toSdr!),
            tempo: 1.0,
          ),
      ];
      await File(script).writeAsString(
        syncVideoLaneFilter(
          segments,
          clips,
          width: width,
          height: height,
          fps: fpsText.contains('/') ? fpsText : '$fps',
        ),
      );
      final bitRate = items.map((f) => f.probe?.videoBitRate ?? 0).reduce(math.max);
      final rate = engine.videoRate(
        plan,
        width: width,
        height: height,
        fps: fps,
        bitRate: bitRate > 0 ? bitRate : null,
        codec: first.probe?.videoCodec,
      );
      args = [
        '-y',
        '-loglevel',
        'error',
        for (final f in items) ...['-i', f.path],
        '-/filter_complex',
        script,
        '-map',
        '[v]',
        '-map',
        '[a]',
        ...h264EncodeArgs(plan.encoder, rate: rate),
        '-c:a',
        'aac',
        '-b:a',
        '256k',
        '-movflags',
        '+faststart',
        out,
      ];
    } else {
      final segments = syncSegments(
        [for (final (k, f) in items.indexed) (start: places[k].start, duration: f.duration * places[k].scale)],
        fps: 48000,
        total: total,
      );
      final clips = <SyncClipInput>[
        for (final (k, f) in items.indexed)
          (hasAudio: f.probe?.hasAudio ?? false, pre: null, tempo: 1 / places[k].scale),
      ];
      await File(script).writeAsString(syncAudioLaneFilter(segments, clips));
      args = [
        '-y',
        '-loglevel',
        'error',
        for (final f in items) ...['-i', f.path],
        '-/filter_complex',
        script,
        '-map',
        '[a]',
        '-c:a',
        'pcm_s24le',
        out,
      ];
    }
    final r = await _exec.run(
      args,
      cancel: cancel,
      totalDuration: Duration(microseconds: (total * 1e6).round()),
      onProgress: report,
    );
    await _deleteQuietly(script);
    if (cancel.isCancelled || !r.ok || !File(out).existsSync()) {
      await _deleteQuietly(out);
      if (cancel.isCancelled) throw TongbuException('已取消');
      throw TongbuException('出不来：${_tail(r.log)}');
    }
  }

  /// 拼屏里写字用的中文字体；找不到就不写字。
  static String? get _font {
    final candidates = Platform.isWindows
        ? [r'C:/Windows/Fonts/msyh.ttc', r'C:/Windows/Fonts/simhei.ttf']
        : ['/System/Library/Fonts/Hiragino Sans GB.ttc', '/System/Library/Fonts/STHeiti Medium.ttc'];
    return candidates.where((f) => File(f).existsSync()).firstOrNull;
  }

  Future<void> _renderCheck(
    TongbuScan s,
    List<(TongbuLane, String)> videos,
    String? sound,
    String out,
    double total,
    String tempDir,
    EncodePlan plan,
    CancelToken cancel,
    void Function(double) report,
  ) async {
    final portrait =
        videos.where((v) {
              final (w, h) = s.items[v.$1.items.first].size ?? (16, 9);
              return h > w;
            }).length *
            2 >=
        videos.length;
    final grid = syncCheckGrid(videos.length, portrait: portrait);
    final filter = syncCheckFilter(
      names: [for (final v in videos) v.$1.name],
      recording: [
        for (final v in videos) [for (final i in v.$1.items) (s.placeOf(i)!.start, s.endOf(i))],
      ],
      portrait: portrait,
      font: _font,
    );
    final script = p.join(tempDir, 'check_${DateTime.now().microsecondsSinceEpoch}.txt');
    await File(script).writeAsString(filter);
    final rate = VideoRate(
      width: grid.cols * grid.tileW,
      height: grid.rows * grid.tileH + 56,
      fps: 30,
      hardwareQuality: plan.hardwareQuality,
    );
    final r = await _exec.run(
      [
        '-y',
        '-loglevel',
        'error',
        for (final v in videos) ...['-i', v.$2],
        '-i',
        sound ?? videos.first.$2,
        '-/filter_complex',
        script,
        '-map',
        '[v]',
        '-map',
        '${videos.length}:a:0',
        ...h264EncodeArgs(plan.encoder, rate: rate),
        '-c:a',
        'aac',
        '-b:a',
        '192k',
        '-movflags',
        '+faststart',
        out,
      ],
      cancel: cancel,
      totalDuration: Duration(microseconds: (total * 1e6).round()),
      onProgress: report,
    );
    await _deleteQuietly(script);
    if (cancel.isCancelled || !r.ok || !File(out).existsSync()) {
      await _deleteQuietly(out);
      if (cancel.isCancelled) throw TongbuException('已取消');
      throw TongbuException('出不来：${_tail(r.log)}');
    }
  }

  /// 拼屏里挑一帧：几台都在录的时候（取中间）。
  Future<String?> _poster(TongbuScan s, List<TongbuLane> lanes, String check, String tempDir) async {
    final total = s.total;
    var best = total / 2, most = -1;
    for (var t = 0.5; t < total; t += math.max(0.5, total / 200)) {
      var n = 0;
      for (final l in lanes) {
        if (l.items.any((i) => s.placeOf(i)!.start <= t && s.endOf(i) >= t)) n++;
      }
      if (n > most) {
        most = n;
        best = t;
      }
    }
    final out = p.join(tempDir, 'poster_${DateTime.now().microsecondsSinceEpoch}.jpg');
    final r = await _exec.run([
      '-y',
      '-loglevel',
      'error',
      '-ss',
      best.toStringAsFixed(2),
      '-i',
      check,
      '-frames:v',
      '1',
      '-q:v',
      '3',
      out,
    ]);
    return r.ok && File(out).existsSync() ? out : null;
  }

  static Future<void> _deleteQuietly(String path) async {
    try {
      final f = File(path);
      if (await f.exists()) await f.delete();
    } on FileSystemException {
      // 删不掉就留着。
    }
  }

  static String _tail(String log) {
    final t = log.trim();
    return t.length > 400 ? t.substring(t.length - 400) : t;
  }

  @override
  void dispose() {
    _disposed = true;
    _cancel?.cancel();
    unawaited(_clearTemp());
    super.dispose();
  }
}
