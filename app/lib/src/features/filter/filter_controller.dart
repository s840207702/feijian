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
import '../../services/app_settings.dart';
import '../../services/asr/local_asr.dart';
import '../../services/batch_watch.dart';
import '../../services/desktop_paths.dart';
import '../../services/engine_service.dart';
import '../record/record_controller.dart' show PatchTarget;

/// 某个模式下一个文件怎么剪：留哪些段、剪完多长。
class FilterPlan {
  FilterPlan(this.segments, this.duration, this.mode, {this.retakes = 0, this.pieces})
    : estimated = pieces != null
          ? estimatePieces(pieces, mode)
          : segments.isEmpty || mode == null
          ? duration
          : estimateFilteredDuration(segments, duration, mode),
      removedCount = segments.isEmpty || mode == null ? 0 : countRemovedSegments(segments, duration);

  final List<VoiceSegment> segments;
  final double duration;

  /// 为 null 是只换补录，停顿不动。
  final FilterMode? mode;

  /// 有补录时成片的每一段；没有补录时为 null，照 [segments] 剪。
  final List<CutPiece>? pieces;

  /// 剪完大约多长（秒）。
  final double estimated;

  /// 剪掉几处。
  final int removedCount;

  /// 其中几处是说错重来的。
  final int retakes;

  double get removedSeconds => duration - estimated;

  /// 值得剪：剪掉不到半秒、或者不到 1% 且不到 3 秒（1 小时的录音里 30 秒的空白也值得剪）时不剪。有说错重来的、有补录的一定剪。
  bool get worth {
    if (pieces != null) return true;
    if (retakes > 0 && segments.isNotEmpty) return true;
    final reduction = duration > 0 ? removedSeconds / duration * 100 : 0.0;
    return segments.isNotEmpty && !(removedSeconds < 0.5 || (reduction < 1.0 && removedSeconds < 3.0));
  }

  /// 成片多长：不值得剪的按原长。
  double get result => worth ? estimated : duration;
}

/// 拖进来的一个文件：读过、找过停顿了（5.34.0 起先找停顿，面板上三个模式直接写剪完多长）。
class FilterItem {
  FilterItem._(
    this.path, {
    required this.label,
    this.probe,
    this.problem,
    this.problemShort,
    this.rms = const [],
    this.samples = 0,
    this.duration = 0,
    this.audioEnd = 0,
    this.videoEnd = 0,
    this.levels,
    this.noPauses = false,
    List<LinePatch>? patches,
  }) : patches = patches ?? [];

  final String path;

  /// 写给人看的名字（批量时是相对拖入位置的路径，同名文件分得清）。
  final String label;
  final ProbeResult? probe;

  /// 不能剪的原因（完整一句）；能剪时为 null。
  final String? problem;

  /// 面板里的短说法：“分不出停顿”“没有声音”。
  final String? problemShort;

  /// 每帧音量（找停顿用）。
  final List<double> rms;
  final int samples;

  /// 原片多长（秒）。
  final double duration;
  final double audioEnd;
  final double videoEnd;
  final FilterLevels? levels;

  bool get ok => problem == null;
  bool get video => probe?.hasVideo ?? false;

  /// 一直在说话、背景声太大，分不出停顿：不剪停顿，只能补录（5.55.0，原来整个文件跳过，连补录也进不去）。
  final bool noPauses;

  /// 分不出停顿（面板上提示先去觅音降噪）。
  bool get unclear => noPauses;

  static const unclearShort = '分不出停顿';

  /// 说错重来的地方（去口误用）；还没听过时为 null。
  List<Retake>? get retakes => _retakes;
  List<Retake>? _retakes;

  /// 听出来的逐字稿（去口误、补录共用，听一遍就够）；还没听过、没听成时为 null。
  Transcript? get transcript => _transcript;
  Transcript? _transcript;

  /// 补录：哪几处换成、插进了新录的声音。原片不动，撤掉就还是原来的。
  final List<LinePatch> patches;

  LinePatch? patchAt(double start, double end) =>
      patches.where((x) => x.target.start == start && x.target.end == end).firstOrNull;

  /// 同一处重新补录时换掉上一次的。
  void addPatch(LinePatch patch) {
    removePatch(patchAt(patch.target.start, patch.target.end));
    patches
      ..add(patch)
      ..sort((a, b) => a.target.start.compareTo(b.target.start));
    _plans.clear();
  }

  void removePatch(LinePatch? patch) {
    patches.remove(patch);
    _plans.clear();
  }

  /// 原片音轨几个声道。
  int get channels => probe?.audioChannels ?? 2;

  /// 重录 [start]～[end] 那一句：切口放在前后停顿最安静的地方，[before]、[after] 是前一句的结尾、后一句的开头。
  PatchTarget replaceTarget(double start, double end, {double before = 0, double? after, String text = ''}) {
    final cut = patchCut(rms, start: start, end: end, before: before, after: after ?? duration);
    return _target(cut.start, math.min(cut.end, duration), text);
  }

  /// 在 [at] 插一句。
  PatchTarget insertTarget(double at, {String text = ''}) {
    // 声音已经完了、后面只有画面的地方，没有字可避开，就插在这里（5.54.6，原来都会挪到声音的结尾，插两句会互相顶掉）。
    final cut = audioEnd > 0 && at >= audioEnd - 0.2 ? at : insertCut(rms, at);
    return _target(math.min(cut, duration), math.min(cut, duration), text);
  }

  PatchTarget _target(double start, double end, String text) => PatchTarget(
    source: path,
    start: start,
    end: end,
    duration: duration,
    channels: channels,
    text: text,
    reference: referenceLevels(rms, start: start, end: end, channels: channels),
  );

  /// 找出来了、但自己点了“留着”的。
  final Set<Retake> _spared = {};
  bool _dropRetakes = false;

  bool isSpared(Retake r) => _spared.contains(r);

  /// 这次要剪掉的。
  List<Retake> get dropped => [
    if (_dropRetakes)
      for (final r in _retakes ?? const <Retake>[])
        if (!_spared.contains(r)) r,
  ];

  final Map<FilterMode?, FilterPlan> _plans = {};

  /// [mode] 为 null 是只换补录。
  FilterPlan plan(FilterMode? mode) => _plans[mode] ??= _plan(mode);

  List<CutPiece>? _pieces(List<VoiceSegment> segments) => patches.isEmpty
      ? null
      : patchedPieces(segments, [
          for (final x in patches) PatchSpan(start: x.target.start, end: x.target.end, seconds: x.seconds),
        ], duration: duration);

  FilterPlan _plan(FilterMode? mode) {
    if (!ok) return FilterPlan(const [], duration, mode);
    // 分不出停顿的不剪停顿：选了模式也只换补录。
    if (mode == null || noPauses) {
      final whole = [(0.0, duration)];
      return FilterPlan(whole, duration, null, pieces: _pieces(whole));
    }
    final voice = detectVoiceSegments(
      rms,
      sampleRate: kFilterSampleRate,
      totalSamples: samples,
      mode: mode,
      levels: levels,
    );
    final cuts = dropped;
    final segments = dropRetakes(voice, cuts, rms: rms, sampleRate: kFilterSampleRate);
    return FilterPlan(segments, duration, mode, retakes: cuts.length, pieces: _pieces(segments));
  }
}

/// 一处补录：补在哪、存好的 WAV、多长。
class LinePatch {
  const LinePatch(this.target, this.path, this.seconds);

  final PatchTarget target;
  final String path;
  final double seconds;
}

/// 一次拖进来的所有文件。
class FilterScan {
  FilterScan(this.items, {this.base = ''});

  final List<FilterItem> items;

  /// 批量时保持子目录结构的起点。
  final String base;

  List<FilterItem> get usable => [
    for (final f in items)
      if (f.ok) f,
  ];
  List<FilterItem> get problems => [
    for (final f in items)
      if (!f.ok) f,
  ];

  /// 去口误：连说错重来的前一遍一起剪掉（先 [FilterController.listen] 听过才有）。
  bool get dropRetakes => _dropRetakes;
  bool _dropRetakes = false;
  set dropRetakes(bool on) {
    _dropRetakes = on;
    for (final f in items) {
      f
        .._dropRetakes = on
        .._plans.clear();
    }
  }

  /// 能剪的文件都听过了。
  bool get listened => usable.every((f) => f._retakes != null);

  /// 一共找到几处说错重来的。
  int get retakeCount => usable.fold(0, (n, f) => n + (f._retakes?.length ?? 0));

  /// 一共补录了几处。
  int get patchCount => usable.fold(0, (n, f) => n + f.patches.length);

  /// 这次要剪掉几处。
  int get droppedCount => usable.fold(0, (n, f) => n + f.dropped.length);

  /// 某一处留着不剪（[keep] 为 false 时改回剪掉）。
  void spare(FilterItem item, Retake retake, bool keep) {
    keep ? item._spared.add(retake) : item._spared.remove(retake);
    item._plans.clear();
  }

  /// 能剪的文件原来一共多长（秒）。
  double get duration => usable.fold(0.0, (s, f) => s + f.duration);

  /// 选了 [mode] 时真正要处理的：只换补录时是补过的；选了模式时，分不出停顿又没补录的跳过。
  List<FilterItem> taken(FilterMode? mode) => [
    for (final f in usable)
      if ((mode != null && !f.noPauses) || f.patches.isNotEmpty) f,
  ];

  /// 选了 [mode] 时要处理的原来一共多长（秒）。
  double before(FilterMode? mode) => taken(mode).fold(0.0, (s, f) => s + f.duration);

  /// 某个模式下剪完一共多长（秒）。
  double result(FilterMode? mode) => taken(mode).fold(0.0, (s, f) => s + f.plan(mode).result);

  /// 这个模式下至少有一个文件值得剪（分不出停顿的不算，它们只能补录）。
  bool worth(FilterMode mode) => usable.any((f) => !f.noPauses && f.plan(mode).worth);

  /// 能补录、但分不出停顿的。
  List<FilterItem> get noPauses => [
    for (final f in usable)
      if (f.noPauses) f,
  ];

  /// 全都分不出停顿：三个模式都不能点，只能补录。
  bool get onlyPatch => usable.isNotEmpty && usable.every((f) => f.noPauses);

  /// 选了 [mode] 时跳过几个：剪不了的，加上分不出停顿、又没补录的。
  int skipped(FilterMode? mode) =>
      problems.length + (mode == null ? 0 : noPauses.where((f) => f.patches.isEmpty).length);
}

/// 单个文件的处理结果。
class FilterFileResult {
  const FilterFileResult({
    required this.input,
    required this.output,
    required this.originalSeconds,
    required this.processedSeconds,
    required this.removedSegments,
  });

  final String input;
  final String output;
  final double originalSeconds;
  final double processedSeconds;
  final int removedSegments;

  double get reductionPercent => originalSeconds > 0 ? (originalSeconds - processedSeconds) / originalSeconds * 100 : 0;
}

class FilterOutcome {
  const FilterOutcome({
    required this.results,
    required this.errors,
    this.folder,
    this.cancelled = false,
    this.untouched = 0,
  });

  final List<FilterFileResult> results;

  /// 失败的文件（批量时是相对拖入位置的路径）及原因。
  final List<(String, String)> errors;

  /// 批量时新建的文件夹。
  final String? folder;
  final bool cancelled;

  /// 几乎没有停顿、没剪的文件数（批量时原样放进文件夹，单个时不生成文件）。
  final int untouched;

  double get originalSeconds => results.fold(0.0, (s, r) => s + r.originalSeconds);
  double get processedSeconds => results.fold(0.0, (s, r) => s + r.processedSeconds);

  /// 总体精简比例。
  double get reductionPercent => originalSeconds > 0 ? (originalSeconds - processedSeconds) / originalSeconds * 100 : 0;
}

/// 听写一段声音，得到带逐字时间的逐字稿。
typedef FilterTranscriber = Future<Transcript> Function(
  String pcmPath, {
  required double duration,
  void Function(double progress)? onProgress,
  bool Function()? isCancelled,
});

class FilterException implements Exception {
  FilterException(this.message);
  final String message;
  @override
  String toString() => message;
}

/// 读出检测用的声音、算每帧音量（在另一个线程里算，长视频找停顿时窗口不卡）。
Future<(List<double>, int)> _analyze(String raw) => Isolate.run(() {
  final analyzer = RmsAnalyzer(kFilterSampleRate);
  final file = File(raw).openSync();
  try {
    const block = 1 << 20; // 4 的倍数：不会把一个双声道采样切开
    while (true) {
      final bytes = file.readSync(block);
      if (bytes.isEmpty) break;
      final whole = bytes.length - bytes.length % 4;
      analyzer.addStereoInt16(Uint8List.fromList(bytes.sublist(0, whole)).buffer.asInt16List());
    }
  } finally {
    file.closeSync();
  }
  return (analyzer.close(), analyzer.samples);
});

/// 过滤：拖进来先找停顿（[scan]），面板里选模式后再剪（[run]）。
class FilterController extends ChangeNotifier {
  FilterController(
    this.engine, {
    DateTime Function()? now,
    this.workDir,
    String Function()? outputBase,
    this.transcriber,
  }) : _now = now ?? DateTime.now,
       _outputBase = outputBase ?? DesktopPaths.desktop;

  /// 上次用的模式。
  static const modeKey = 'filter.mode';

  /// 去口误开着没有。
  static const retakesKey = 'filter.dropRetakes';
  static bool get retakesOn => AppSettings.instance.getString(retakesKey) == 'on';
  static set retakesOn(bool on) => unawaited(AppSettings.instance.setString(retakesKey, on ? 'on' : 'off'));

  final EngineService engine;
  final DateTime Function() _now;
  final String Function() _outputBase;
  final Directory? workDir;
  final FilterTranscriber? transcriber;
  bool _disposed = false;

  /// 上次用的模式（面板上标出来）；没用过时为 null。
  static FilterMode? get lastMode =>
      FilterMode.values.where((m) => m.name == AppSettings.instance.getString(modeKey)).firstOrNull;

  bool _scanning = false;
  bool _running = false;

  /// 正在找停顿。
  bool get scanning => _scanning;

  /// 正在剪。
  bool get running => _running;
  bool get busy => _scanning || _running || _listening;

  bool _listening = false;

  /// 正在听说了什么（去口误）。
  bool get listening => _listening;

  /// 听到哪了（0～1）。
  double get listenProgress => _listenProgress;
  double _listenProgress = 0;

  /// 海报上显示的当前步骤。
  String? _status;
  String? get status => _status;

  CancelToken? _cancel;

  MediaExecutor get _exec => engine.executor!;

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  /// 文件和文件夹（递归）里支持的视频、音频。跳过本模块以前生成的成品（存放位置就是素材文件夹时，
  /// 再次拖入不会把上次的成品再过滤一遍）。[skipped] 收集读不了的子文件夹。
  static Future<List<String>> collect(List<String> paths, {List<String>? skipped}) async {
    final dirs = paths.where(FileSystemEntity.isDirectorySync).toList();
    String? rootOf(String f) => dirs.where((d) => p.isWithin(d, f)).firstOrNull;
    return (await collectFiles(
      paths,
      skipped: skipped,
    )).where((f) => isFilterMedia(f) && !isFilterOutput(f, root: rootOf(f))).toList();
  }

  void cancel() => _cancel?.cancel();

  void _setStatus(String s) {
    _status = s;
    _notify();
  }

  /// 读每个文件、找停顿。取消时返回 null。读不了、没有声音的文件记下原因，不中断；分不出停顿的记下 [FilterItem.noPauses]，只能补录。
  /// [patchOnly] 是只补录、不剪停顿（AI 调用补录）：几乎听不出说话声的也照样能补。
  Future<FilterScan?> scan(List<String> files, {bool patchOnly = false}) async {
    if (engine.executor == null) throw FilterException(engine.unavailableReason ?? 'FFmpeg 不可用');
    if (busy) throw FilterException('正在处理中，请稍候');
    if (files.isEmpty) throw FilterException('没有可处理的文件');
    _scanning = true;
    final cancel = _cancel = CancelToken();
    final base = files.length > 1 ? filterBasePath(files) : '';
    final items = <FilterItem>[];
    Directory? temp;
    _setStatus('正在找停顿…');
    try {
      temp = await (workDir ?? Directory.systemTemp).createTemp('filter_scan_');
      for (final (i, f) in files.indexed) {
        if (cancel.isCancelled || _disposed) return null;
        final label = files.length == 1 || base.isEmpty ? p.basename(f) : p.relative(f, from: base);
        void report(double part) => AppProgress.set(
          ((i + part) / files.length * 100).floor(),
          files.length == 1 ? '正在找停顿...' : '正在找停顿 ${i + 1}/${files.length}',
        );
        report(0);
        items.add(await _scanFile(f, label, temp.path, cancel, report, patchOnly: patchOnly));
      }
      if (cancel.isCancelled) return null;
      return FilterScan(items, base: base);
    } finally {
      try {
        if (temp != null && temp.existsSync()) await temp.delete(recursive: true);
      } on FileSystemException {
        // 临时文件删不掉不影响结果。
      }
      _scanning = false;
      _cancel = null;
      _status = null;
      cancel.isCancelled ? AppProgress.stopped() : AppProgress.reset();
      _notify();
    }
  }

  /// 补过的句子，按文件记着：做完一档想换一档、关掉面板又拖进来，不用重录。软件关掉就忘，WAV 还在原片旁边。
  final Map<String, ({DateTime modified, List<LinePatch> patches})> _patched = {};

  List<LinePatch> _remembered(String input, DateTime modified) {
    final old = _patched[input];
    // 原片改过，时间对不上了；WAV 挪走、删掉的也不算。
    final list = old == null || old.modified != modified
        ? <LinePatch>[]
        : (old.patches..removeWhere((x) => !File(x.path).existsSync()));
    _patched[input] = (modified: modified, patches: list);
    return list;
  }

  Future<FilterItem> _scanFile(
    String input,
    String label,
    String tempDir,
    CancelToken cancel,
    void Function(double) report, {
    bool patchOnly = false,
  }) async {
    FilterItem bad(String problem, String short, [ProbeResult? probe]) =>
        FilterItem._(input, label: label, probe: probe, problem: problem, problemShort: short);
    final ProbeResult probe;
    try {
      probe = await _exec.probe(input);
    } catch (e) {
      return bad('无法读取文件（可能已损坏）', '读不了');
    }
    if (!probe.hasAudio) return bad('没有音轨，无法检测停顿', '没有声音', probe);
    // 按实际有没有画面决定，不按扩展名（只有声音的 .mp4 按音频处理）。
    final video = probe.hasVideo;
    report(0.1);
    final raw = p.join(tempDir, 'detect_${DateTime.now().microsecondsSinceEpoch}.pcm');
    final List<double> rms;
    final int samples;
    try {
      final extract = await _exec.run(filterDetectAudioArgs(input, raw), cancel: cancel);
      if (cancel.isCancelled) return bad('任务已被取消', '已取消', probe);
      if (!extract.ok) return bad('音频提取失败：${_tail(extract.log)}', '读不了', probe);
      report(0.7);
      (rms, samples) = await _analyze(raw);
    } on FileSystemException catch (e) {
      return bad('读取检测数据失败：${e.message}', '读不了', probe);
    } finally {
      await deleteQuietly(raw);
    }
    report(1);
    // 检测用的声音已经按原片时间轴对齐（从文件起点算），时间直接用于裁剪。
    final audioEnd = samples / kFilterSampleRate;
    final container = (probe.duration?.inMicroseconds ?? 0) / 1e6;
    final duration = video ? math.max(container, audioEnd) : (audioEnd > 0 ? audioEnd : container);
    final videoEnd = probe.videoDuration == null ? container : probe.videoStartOffset + probe.videoDuration!;
    // 静音线跟着这条录音的说话音量走（5.33.2）；说话和空白差不多响时分不出来，宁可不剪。
    final levels = filterLevels(rms);
    final DateTime modified;
    try {
      modified = File(input).lastModifiedSync();
    } on FileSystemException {
      // 读的时候被挪走、外接盘断开：只跳过这一个（5.54.6，原来整批都停）。
      return bad('文件读到一半不见了，可能挪走了或者外接盘断开了', '读不了', probe);
    }
    if (levels.silent) return bad('没有检测到说话声', '没有声音', probe);
    final item = FilterItem._(
      input,
      label: label,
      probe: probe,
      rms: rms,
      samples: samples,
      duration: duration,
      audioEnd: audioEnd,
      videoEnd: videoEnd,
      levels: levels,
      noPauses: !levels.separable,
      patches: _remembered(input, modified),
    );
    if (!patchOnly && !item.noPauses && item.plan(FilterMode.steady).segments.isEmpty) {
      return bad('没有检测到说话声', '没有声音', probe);
    }
    return item;
  }

  /// 去口误：听一遍说了什么，找出说错重来的地方，记在各个文件上；听过的不重听。全在本机，要先下载好识别模型。
  /// 停下来时返回 false。某个文件听不了就当没有口误，不耽误去停顿。
  Future<bool> listen(FilterScan scan) async {
    // 上一次还没收尾（刚关掉选句面板）：等它停稳，听过的不重听。
    await _untilListened();
    if (busy) throw FilterException('正在处理中，请稍候');
    final todo = [
      for (final f in scan.usable)
        if (f._retakes == null) f,
    ];
    if (todo.isEmpty) return true;
    _listening = true;
    _listenProgress = 0;
    final cancel = _cancel = CancelToken();
    final total = todo.fold(0.0, (s, f) => s + f.duration);
    var done = 0.0;
    Directory? temp;
    _notify();
    try {
      temp = await (workDir ?? Directory.systemTemp).createTemp('filter_listen_');
      for (final (i, f) in todo.indexed) {
        void report(double part) {
          _listenProgress = total <= 0 ? 0 : ((done + f.duration * part) / total).clamp(0.0, 1.0);
          AppProgress.set((_listenProgress * 100).floor(), '正在找口误...');
          _notify();
        }

        report(0);
        final pcm = p.join(temp.path, 'voice_$i.pcm');
        final r = await _exec.run(asrAudioArgs(f.path, pcm), cancel: cancel);
        if (cancel.isCancelled || _disposed) return false;
        if (!r.ok) {
          f._retakes = const [];
        } else {
          final transcript = await (transcriber ?? LocalAsr().transcribe)(
            pcm,
            duration: f.duration,
            onProgress: report,
            isCancelled: () => cancel.isCancelled || _disposed,
          );
          f._transcript = transcript;
          f._retakes = findRetakes(transcript);
        }
        f._plans.clear();
        await deleteQuietly(pcm);
        done += f.duration;
      }
      return true;
    } on AsrCancelled {
      return false;
    } on AsrException catch (e) {
      throw FilterException(e.toString());
    } on AsrModelsMissing catch (e) {
      throw FilterException(e.toString());
    } finally {
      try {
        if (temp != null && temp.existsSync()) await temp.delete(recursive: true);
      } on FileSystemException {
        // 临时文件删不掉不影响结果。
      }
      _listening = false;
      _cancel = null;
      AppProgress.reset();
      _notify();
    }
  }

  /// 等正在听的停下来（识别要算完手上这一小块才停，最多等十几秒）。
  Future<void> _untilListened() async {
    for (var i = 0; _listening && !_disposed && i < 300; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
  }

  /// 按 [mode] 剪 [scan] 里能剪的文件；[mode] 为 null 是只把补录换进去，停顿不动，没有补录的文件不管。一个文件存到存放位置；多个放进新建的 `非丨过滤导出_时间`，保持子目录结构。
  /// 几乎没有停顿的：一个时不生成文件，多个时原样放进文件夹（一批成品都在一起）。
  ///
  /// 单个文件出错时记下原因，继续处理其余文件。取消时只删除这一批生成的文件和因此空了的文件夹。
  Future<FilterOutcome> run(FilterScan scan, FilterMode? mode) async {
    if (engine.executor == null) throw FilterException(engine.unavailableReason ?? 'FFmpeg 不可用');
    if (_listening) {
      // 还在听（只换补录用不上口误，或者选句面板刚关、还没停稳）：停下来再剪（5.54.6，原来直接报“正在处理中”）。
      _cancel?.cancel();
      await _untilListened();
    }
    if (busy) throw FilterException('正在处理中，请稍候');
    // 分不出停顿的：补录过就只换补录，没补录的跳过。
    final items = scan.taken(mode);
    if (items.isEmpty) throw FilterException('没有可处理的文件');
    for (final f in items) {
      for (final x in f.patches) {
        if (!File(x.path).existsSync()) throw FilterException('找不到补录的声音，可能挪走或删掉了：\n${x.path}');
      }
    }
    if (mode != null) unawaited(AppSettings.instance.setString(modeKey, mode.name));
    _running = true;
    final cancel = _cancel = CancelToken();
    final single = mode == null ? items.length == 1 : scan.items.length == 1;
    final results = <FilterFileResult>[];
    final made = MadeFiles();
    final errors = <(String, String)>[];
    var untouched = 0;
    String? folder;
    Directory? temp;
    final reserved = <String>{};
    final queueTaken = outputTaken(engine.queue);
    bool taken(String c) => reserved.contains(p.normalize(c).toLowerCase()) || queueTaken(c);
    // 进度按时长算：长的文件占的份额大。
    final total = items.fold(0.0, (s, f) => s + f.plan(mode).result + 1);
    var done = 0.0;
    _setStatus(single ? '正在剪…' : '正在剪 1/${items.length}…');
    try {
      temp = await (workDir ?? Directory.systemTemp).createTemp('filter_tab_');
      final root = _outputBase();
      await Directory(root).create(recursive: true);
      if (!single) {
        // 同一秒内连开两批时文件夹加 _2，两批不会写进同一个文件夹。
        folder = await createUniqueFolder(p.join(root, timestampedFolderName(filterBatchFolderPrefix, _now())));
      }
      for (final (i, f) in items.indexed) {
        if (cancel.isCancelled || _disposed) break;
        final share = f.plan(mode).result + 1;
        if (!single) _setStatus('正在剪 ${i + 1}/${items.length}…');
        final rel = scan.base.isEmpty ? '' : p.relative(p.dirname(f.path), from: scan.base);
        final dir = folder == null ? root : (rel == '.' || rel.isEmpty ? folder : p.join(folder, rel));
        void report(double part) => AppProgress.set(
          ((done + share * part.clamp(0.0, 1.0)) / total * 100).floor(),
          single ? '正在剪...' : '正在剪 ${i + 1}/${items.length}',
        );
        report(0);
        try {
          final plan = f.plan(mode);
          if (!plan.worth) {
            untouched++;
            if (!single) results.add(await _copy(f, dir, mode!, taken, reserved));
          } else {
            results.add(await _cut(f, plan, dir, temp.path, cancel, taken, reserved, report));
          }
          if (results.isNotEmpty) made.add(results.last.output);
        } on FilterException catch (e) {
          if (cancel.isCancelled) break;
          errors.add((f.label, e.message));
        }
        done += share;
      }
    } on FileSystemException catch (e) {
      errors.add(('存放位置', '无法写入：${e.path ?? ''}\n${e.osError?.message ?? e.message}'));
    } finally {
      try {
        if (temp != null && temp.existsSync()) await temp.delete(recursive: true);
      } on FileSystemException {
        // 临时文件删不掉不影响结果。
      }
      _running = false;
      _cancel = null;
      _status = null;
      _notify();
    }
    if (cancel.isCancelled) {
      await made.deleteAll();
      if (folder != null) await _removeEmptyTree(folder);
      AppProgress.stopped(note: results.isEmpty ? null : '这次生成的已删除');
      return FilterOutcome(results: const [], errors: const [], folder: folder, cancelled: true);
    }
    if (folder != null && results.isEmpty) await _removeEmptyTree(folder);
    if (results.isNotEmpty) {
      AppProgress.set(100, '处理完成');
    } else {
      AppProgress.reset();
    }
    return FilterOutcome(
      results: results,
      errors: errors,
      folder: results.isEmpty ? null : folder,
      untouched: untouched,
    );
  }

  String _reserve(String path, Set<String> reserved) {
    reserved.add(p.normalize(path).toLowerCase());
    return path;
  }

  /// 几乎没有停顿：原样复制一份。
  Future<FilterFileResult> _copy(
    FilterItem f,
    String dir,
    FilterMode mode,
    bool Function(String) taken,
    Set<String> reserved,
  ) async {
    await Directory(dir).create(recursive: true);
    final plan = _reserve(
      filterOutputPath(f.path, dir, mode, extension: p.extension(f.path), taken: (c) => taken(c) || _exists(c)),
      reserved,
    );
    final String out;
    try {
      out = await writeOutput(plan, (temp) => File(f.path).copy(temp));
    } on FileSystemException catch (e) {
      throw FilterException('复制失败：${e.osError?.message ?? e.message}');
    }
    return FilterFileResult(
      input: f.path,
      output: out,
      originalSeconds: f.duration,
      processedSeconds: f.duration,
      removedSegments: 0,
    );
  }

  Future<FilterFileResult> _cut(
    FilterItem f,
    FilterPlan plan,
    String dir,
    String tempDir,
    CancelToken cancel,
    bool Function(String) taken,
    Set<String> reserved,
    void Function(double) report,
  ) async {
    final probe = f.probe!;
    final video = f.video;
    final frameRate = parseFrameRate(probe.frameRate);
    final videoTailPad = video ? math.max(0.0, f.audioEnd - f.videoEnd) : 0.0;
    final pieces = plan.pieces;
    final filter = pieces != null
        ? buildPatchedFilterComplex(
            pieces,
            plan.mode,
            video: video,
            channels: f.channels,
            sampleRate: probe.audioSampleRate ?? takeSampleRate,
            frameRate: frameRate,
            videoTailPad: videoTailPad,
          )
        : buildFilterComplex(
            plan.segments,
            f.duration,
            plan.mode!,
            video: video,
            frameRate: frameRate,
            videoTailPad: videoTailPad,
          );
    if (filter == null) throw FilterException('没有检测到说话声');
    await Directory(dir).create(recursive: true);
    final extension = filterOutputExtension(f.path, video: video);
    final name = _reserve(
      filterOutputPath(f.path, dir, plan.mode, extension: extension, taken: (c) => taken(c) || _exists(c)),
      reserved,
    );
    final script = p.join(tempDir, 'filter_${DateTime.now().microsecondsSinceEpoch}.txt');
    await File(script).writeAsString(filter);
    final out = await writeOutput(name, (temp) async {
      final args = video
          ? filterVideoArgs(f.path, temp, script)
          : filterAudioArgs(f.path, temp, script, sourceBits: probe.audioBits);
      final r = await _exec.run(
        pieces == null ? args : withPatchInputs(args, [for (final x in f.patches) x.path]),
        cancel: cancel,
        totalDuration: Duration(microseconds: (plan.estimated * 1e6).round()),
        onProgress: report,
      );
      await deleteQuietly(script);
      if (cancel.isCancelled) throw FilterException('任务已被取消');
      if (!r.ok) throw FilterException('${video ? '视频处理' : '音频保存'}失败：${_tail(r.log)}');
      final file = File(temp);
      if (!file.existsSync() || file.lengthSync() < 1024) throw FilterException('输出文件无效');
    });
    // 成片实际时长（估算没算上帧对齐等细节），读不到时用估算值。
    var processed = plan.estimated;
    try {
      final d = (await _exec.probe(out)).duration;
      if (d != null && d > Duration.zero) processed = d.inMicroseconds / 1e6;
    } catch (_) {}
    return FilterFileResult(
      input: f.path,
      output: out,
      originalSeconds: f.duration,
      processedSeconds: processed,
      removedSegments: plan.removedCount,
    );
  }

  static bool _exists(String path) => FileSystemEntity.typeSync(path) != FileSystemEntityType.notFound;

  /// 删除 [folder] 里空了的子文件夹（从深到浅），最后 [folder] 本身空了也删掉。别的文件一概不动。
  static Future<void> _removeEmptyTree(String folder) async {
    try {
      final dir = Directory(folder);
      if (!await dir.exists()) return;
      final subdirs = await dir.list(recursive: true).where((e) => e is Directory).map((e) => e.path).toList();
      subdirs.sort((a, b) => b.length.compareTo(a.length));
      for (final d in subdirs) {
        await removeIfEmpty(d);
      }
    } on FileSystemException {
      // 留给用户处理。
    }
    await removeIfEmpty(folder);
  }

  static String _tail(String log) {
    final t = log.trim();
    return t.length > 500 ? t.substring(t.length - 500) : t;
  }

  @override
  void dispose() {
    _disposed = true;
    _cancel?.cancel();
    super.dispose();
  }
}
