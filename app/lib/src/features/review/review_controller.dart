import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:feijian_core/feijian_core.dart';
import 'package:feijian_engine/feijian_engine.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../../services/app_progress.dart';
import '../../services/app_settings.dart';
import '../../services/asr/asr_models.dart';
import '../../services/asr/local_asr.dart';
import '../../services/desktop_paths.dart';
import '../../services/engine_service.dart';

/// 一条视频审到哪了。
enum ReviewStage {
  /// 排队。
  waiting,

  /// 在查声音、画面、文件信息。
  checking,

  /// 在听口播。
  listening,

  /// 审完了。
  done,

  /// 读不了。
  failed,
}

/// 口播查了没有。
enum ReviewWords {
  /// 还没听。
  pending,

  /// 听完了。
  done,

  /// 识别模型还没下载，没听。
  noModel,

  /// 没声音，不用听。
  none,

  /// 听的时候出错了。
  failed,
}

/// 用 FFmpeg 查的三项，各自可能查不成。
enum ReviewCheck { sound, head, tail }

/// 没查成的几项怎么说：“声音、结尾画面”。
String reviewCheckNames(Set<ReviewCheck> checks) {
  final head = checks.contains(ReviewCheck.head), tail = checks.contains(ReviewCheck.tail);
  return [
    if (checks.contains(ReviewCheck.sound)) '声音',
    if (head && tail) '开头和结尾的画面' else if (head) '开头的画面' else if (tail) '结尾的画面',
  ].join('、');
}

/// 修到哪了。
enum ReviewFixStage { none, waiting, fixing, done, failed }

/// 拖进来的一条视频（或音频）。
class ReviewItem {
  ReviewItem(this.path);

  final String path;
  String get name => p.basename(path);

  ReviewStage stage = ReviewStage.waiting;

  /// 听口播的进度（0～1）。
  double progress = 0;

  /// 读不了的原因。
  String? error;

  ProbeResult? probe;
  ReviewMedia? media;
  ReviewSignals sound = const ReviewSignals();
  ReviewSignals head = const ReviewSignals();
  ReviewSignals tail = const ReviewSignals();

  /// 没查成的几项（原片的、修好后复查的）。没查成不等于没问题（复审 B08）。
  Set<ReviewCheck> missed = const {};
  Set<ReviewCheck> afterMissed = const {};

  /// 识别出的台词（开始时间、带标点的一句）。
  List<(double, String)> lines = const [];
  ReviewWords words = ReviewWords.pending;

  /// 查出来的问题（口播的随听完加进来）。
  List<ReviewIssue> issues = const [];

  /// 用户取消勾选、这次不修的。
  final Set<ReviewKind> off = {};

  ReviewFixStage fixStage = ReviewFixStage.none;
  double fixProgress = 0;
  String? output;
  String? fixError;

  /// 修好后再审一遍的结果（口播的说法照原样带过来）。
  List<ReviewIssue>? after;

  bool get reviewed => stage == ReviewStage.done || stage == ReviewStage.failed;

  /// 口播查完了（或者没声音，不用查）。
  bool get wordsChecked => words == ReviewWords.done || words == ReviewWords.none;

  /// 修过了，但修好的文件没能再审一遍（不知道还剩什么）。
  bool get recheckMissing => fixStage == ReviewFixStage.done && after == null;

  /// 现在这份（修好的看修后的）还有哪几项没查成。
  Set<ReviewCheck> get unchecked => after != null ? afterMissed : missed;

  /// 能发：都查完了、没有没查成的、没读错、口播也查了，剩下的问题（修过的按复查结果）一处都没有。
  /// 列表的小签、细节里的一行、标题旁的汇总都按这一个算（审查 R08）：没勾、没修的不算“可以发”。
  bool get publishable =>
      reviewed && error == null && wordsChecked && unchecked.isEmpty && !recheckMissing && current.clean;

  /// 勾上要修的。
  List<ReviewIssue> get chosen => [
    for (final i in issues)
      if (i.fixable && !off.contains(i.kind)) i,
  ];

  /// 结论用的问题：修好了的看修后再审的。
  List<ReviewIssue> get current => after ?? issues;

  /// 时长、横竖屏一句话：“竖屏 · 5:05”。
  String get meta {
    final m = media;
    if (m == null) return '';
    final shape = !m.hasVideo
        ? '音频'
        : m.portrait
        ? '竖屏'
        : (m.width ?? 0) == (m.height ?? 0)
        ? '方形'
        : '横屏';
    return '$shape · ${reviewClock(m.duration)}';
  }
}

/// 时长的写法：`5:05`、`1:02:03`。
String reviewClock(double seconds) {
  final s = seconds.round();
  final h = s ~/ 3600, m = s % 3600 ~/ 60, r = s % 60;
  String two(int v) => v.toString().padLeft(2, '0');
  return h > 0 ? '$h:${two(m)}:${two(r)}' : '$m:${two(r)}';
}

/// 整批在哪一步。
enum ReviewPhase { idle, reviewing, reviewed, fixing, fixed }

/// 审片：拖进来马上一条一条审（先把每条的声音、画面、信息查完，再一条一条听口播），
/// 审完在面板里勾选，一键修好；修好的另存一份，再审一遍。
class ReviewController extends ChangeNotifier {
  ReviewController(this.engine, {String Function()? outputBase, AsrModels? models, this.workDir})
    : _outputBase = outputBase ?? DesktopPaths.desktop,
      _models = models; // ignore: prefer_initializing_formals

  /// 点过“不算”的词（换行分开）。
  static const ignoredKey = 'review.ignored';

  final EngineService engine;
  final String Function() _outputBase;
  final AsrModels? _models;
  final Directory? workDir;

  AsrModels get models => _models ?? AsrModels.instance;

  List<ReviewItem> items = const [];
  ReviewPhase phase = ReviewPhase.idle;
  CancelToken? _cancel;
  bool _disposed = false;

  /// 正在听口播（模型下载完后补听时，整批已经审完）。
  bool _listening = false;

  bool get busy => phase == ReviewPhase.reviewing || phase == ReviewPhase.fixing || _listening;
  bool get fixing => phase == ReviewPhase.fixing;

  MediaExecutor get _exec => engine.executor!;

  Future<Directory> _temp(String prefix) async =>
      (await (workDir ?? Directory.systemTemp).create(recursive: true)).createTemp(prefix);

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  static Set<String> get ignored => {
    for (final w in (AppSettings.instance.getString(ignoredKey) ?? '').split('\n'))
      if (w.trim().isNotEmpty) w.trim(),
  };

  /// 文件和文件夹（递归）里的视频、音频，跳过审片修好的成品。
  static Future<List<String>> collect(List<String> paths, {List<String>? skipped}) async =>
      (await collectFiles(paths, skipped: skipped)).where((f) => isFilterMedia(f) && !isReviewOutput(f)).toList();

  /// 审完了几条。
  int get doneCount => items.where((i) => i.reviewed).length;

  /// 勾上要修的一共几处。
  int get fixCount => items.fold(0, (s, i) => s + i.chosen.length);

  /// 能修的一共几处（不管勾没勾）。
  int get fixable => items.fold(0, (s, i) => s + i.issues.fixCount);
  int get lookCount => items.fold(0, (s, i) => s + i.current.lookCount);
  int get cleanCount => items.where((i) => i.reviewed && i.error == null && i.current.clean).length;

  /// 有识别模型没下载、口播没听的。
  bool get missingModel => items.any((i) => i.words == ReviewWords.noModel);

  void cancel() => _cancel?.cancel();

  /// 开审。面板一弹出就调用，审完返回。
  Future<void> review(List<String> files) async {
    if (engine.executor == null) throw StateError(engine.unavailableReason ?? 'FFmpeg 不可用');
    items = [for (final f in files) ReviewItem(f)];
    phase = ReviewPhase.reviewing;
    final cancel = _cancel = CancelToken();
    _notify();
    try {
      for (final (i, item) in items.indexed) {
        if (cancel.isCancelled || _disposed) return;
        AppProgress.set((i / files.length * 40).floor(), '正在审片 ${i + 1}/${files.length}');
        await _check(item, cancel);
        _notify();
      }
      await _listen(cancel);
    } finally {
      if (!_disposed) {
        phase = cancel.isCancelled ? ReviewPhase.idle : ReviewPhase.reviewed;
        _cancel = null;
        cancel.isCancelled ? AppProgress.stopped() : AppProgress.reset();
        _notify();
      }
    }
  }

  /// 查声音、开头结尾的画面、文件信息。
  Future<void> _check(ReviewItem item, CancelToken cancel) async {
    item.stage = ReviewStage.checking;
    _notify();
    try {
      final r = item.probe = await _exec.probe(item.path);
      final duration = (r.duration?.inMicroseconds ?? 0) / 1e6;
      if (duration <= 0 || (!r.hasVideo && !r.hasAudio)) throw const FormatException();
      final m = item.media = ReviewMedia(
        duration: duration,
        hasVideo: r.hasVideo,
        hasAudio: r.hasAudio,
        width: r.displayWidth,
        height: r.displayHeight,
        fps: r.frameRate == null ? null : parseFrameRate(r.frameRate),
        videoBitRate: r.videoBitRate,
        videoCodec: r.videoCodec,
        colorTransfer: r.colorTransfer,
        tags: r.tags,
      );
      final s = await _measure(item.path, m, cancel);
      if (cancel.isCancelled) return;
      item
        ..sound = s.sound
        ..head = s.head
        ..tail = s.tail
        ..missed = s.missed;
      _refresh(item);
      // 音量没查成时不知道有没有声音，口播照样听一遍。
      final silent = item.sound.loudness == null && !item.missed.contains(ReviewCheck.sound);
      item.words = m.hasAudio && !silent ? ReviewWords.pending : ReviewWords.none;
      item.stage = item.words == ReviewWords.pending ? ReviewStage.listening : ReviewStage.done;
      item.progress = 0;
    } catch (_) {
      item
        ..stage = ReviewStage.failed
        ..error = '读不了，可能不是视频或文件坏了';
    }
  }

  /// 跑三次 FFmpeg：整条的声音、开头和结尾的画面。哪项没跑成记在 missed 里，不当成“没问题”（复审 B08）。
  Future<({ReviewSignals sound, ReviewSignals head, ReviewSignals tail, Set<ReviewCheck> missed})> _measure(
    String path,
    ReviewMedia m,
    CancelToken cancel,
  ) async {
    var sound = const ReviewSignals(), head = const ReviewSignals(), tail = const ReviewSignals();
    final missed = <ReviewCheck>{};
    if (m.hasAudio) {
      final r = await _exec.run(reviewSoundArgs(path), cancel: cancel);
      if (r.ok && r.log.contains('Summary:')) {
        sound = parseReviewSound(r.log, duration: m.duration);
      } else {
        missed.add(ReviewCheck.sound);
      }
    }
    if (m.hasVideo) {
      // 命令跑成了但那一段一帧画面都没有（画面坏了、比声音早结束），也是没查成。
      bool seen(RunResult r) => r.ok && !r.log.contains('nothing was encoded');
      final h = await _exec.run(reviewPictureArgs(path), cancel: cancel);
      if (seen(h)) {
        head = parseReviewPicture(h.log, end: math.min(kReviewEdgeSeconds, m.duration));
      } else {
        missed.add(ReviewCheck.head);
      }
      final from = math.max(0.0, m.duration - kReviewEdgeSeconds);
      if (from > 0) {
        final t = await _exec.run(reviewPictureArgs(path, from: from), cancel: cancel);
        if (seen(t)) {
          tail = parseReviewPicture(t.log, offset: from, end: m.duration);
        } else {
          missed.add(ReviewCheck.tail);
        }
      } else {
        // 短片头尾是同一段，查一次。
        tail = head;
        if (missed.contains(ReviewCheck.head)) missed.add(ReviewCheck.tail);
      }
    }
    return (sound: sound, head: head, tail: tail, missed: missed);
  }

  /// 按现在的检查结果和台词重新定出问题（点了“不算”之后也走这里）。
  void _refresh(ReviewItem item) {
    final m = item.media;
    if (m == null) return;
    final hits = findReviewWords(item.lines, ignored: ignored);
    item.issues = reviewIssues(
      m,
      sound: item.sound,
      head: item.head,
      tail: item.tail,
      hits: hits,
      soundChecked: !item.missed.contains(ReviewCheck.sound),
    );
    final after = item.after;
    if (after != null) {
      item.after = [
        for (final i in after)
          if (i.kind != ReviewKind.words) i,
        if (hits.isNotEmpty) ...item.issues.where((i) => i.kind == ReviewKind.words),
      ];
    }
  }

  /// 一条一条听口播。模型没下载时记下来，面板上请用户下载。
  Future<void> _listen(CancelToken cancel) async {
    final todo = items.where((i) => i.words == ReviewWords.pending).toList();
    if (todo.isEmpty) return;
    if (!models.ready) {
      for (final i in todo) {
        i
          ..words = ReviewWords.noModel
          ..stage = ReviewStage.done;
      }
      _notify();
      return;
    }
    final temp = await _temp('review_asr_');
    try {
      for (final (n, item) in todo.indexed) {
        if (cancel.isCancelled || _disposed) return;
        item.stage = ReviewStage.listening;
        _notify();
        void report(double v) {
          item.progress = v.clamp(0.0, 1.0);
          AppProgress.set(40 + ((n + item.progress) / todo.length * 60).floor(), '正在听口播 ${n + 1}/${todo.length}');
          _notify();
        }

        try {
          final pcm = p.join(temp.path, 'voice_$n.pcm');
          final pre = await _exec.run(asrAudioArgs(item.path, pcm), cancel: cancel);
          if (cancel.isCancelled) return;
          if (!pre.ok) throw StateError(pre.log);
          report(0.05);
          final seconds = File(pcm).lengthSync() / 2 / 16000;
          final t = await LocalAsr(models).transcribe(
            pcm,
            duration: seconds,
            onProgress: (v) => report(0.05 + v * 0.95),
            isCancelled: () => cancel.isCancelled,
          );
          await _delete(pcm);
          item
            ..lines = [for (final l in t.lines) (l.start, l.punctuated ?? l.text)]
            ..words = ReviewWords.done;
          _refresh(item);
        } on AsrCancelled {
          return;
        } catch (_) {
          item.words = ReviewWords.failed;
        }
        item.stage = ReviewStage.done;
        _notify();
      }
    } finally {
      try {
        await temp.delete(recursive: true);
      } on FileSystemException {
        // 临时文件删不掉不影响结果。
      }
    }
  }

  /// 识别模型下载好了：把没听的补听一遍。
  Future<void> listenAgain() async {
    if (busy) return;
    for (final i in items.where((i) => i.words == ReviewWords.noModel)) {
      i
        ..words = ReviewWords.pending
        ..stage = ReviewStage.listening;
    }
    _listening = true;
    final cancel = _cancel = CancelToken();
    _notify();
    try {
      await _listen(cancel);
    } finally {
      _listening = false;
      _cancel = null;
      cancel.isCancelled ? AppProgress.stopped() : AppProgress.reset();
      _notify();
    }
  }

  /// 勾上 / 取消一处要修的。
  void toggle(ReviewItem item, ReviewKind kind) {
    if (!item.off.remove(kind)) item.off.add(kind);
    _notify();
  }

  /// 点“不算”：这个词以后不再报，这一批里所有视频一起更新。
  Future<void> ignore(String word) async {
    final all = {...ignored, word.trim()};
    await AppSettings.instance.setString(ignoredKey, all.join('\n'));
    for (final i in items) {
      _refresh(i);
    }
    _notify();
  }

  /// 把勾上的全修好：另存到存放位置，修完再审一遍。取消时删掉这次生成的文件。
  Future<void> fix() async {
    if (busy || fixCount == 0) return;
    final todo = items.where((i) => i.chosen.isNotEmpty).toList();
    phase = ReviewPhase.fixing;
    for (final i in todo) {
      i
        ..fixStage = ReviewFixStage.waiting
        ..fixProgress = 0
        ..fixError = null;
    }
    final cancel = _cancel = CancelToken();
    _notify();
    final made = MadeFiles();
    Directory? temp;
    try {
      temp = await _temp('review_fix_');
      final root = _outputBase();
      await Directory(root).create(recursive: true);
      for (final (n, item) in todo.indexed) {
        if (cancel.isCancelled || _disposed) break;
        item.fixStage = ReviewFixStage.fixing;
        _notify();
        void report(double v) {
          item.fixProgress = v.clamp(0.0, 1.0);
          AppProgress.set(((n + item.fixProgress) / todo.length * 100).floor(), '正在修 ${n + 1}/${todo.length}');
          _notify();
        }

        try {
          final out = await _fixOne(item, root, temp.path, cancel, report, made);
          if (cancel.isCancelled) break;
          item
            ..output = out
            ..fixStage = ReviewFixStage.done;
          await _recheck(item, out, cancel);
        } catch (e) {
          if (cancel.isCancelled) break;
          item
            ..fixStage = ReviewFixStage.failed
            ..fixError = e is StateError ? e.message : '$e';
        }
        _notify();
      }
    } on FileSystemException catch (e) {
      for (final i in todo.where((i) => i.fixStage != ReviewFixStage.done)) {
        i
          ..fixStage = ReviewFixStage.failed
          ..fixError = '存放位置写不进去：${e.osError?.message ?? e.message}';
      }
    } finally {
      if (temp != null) {
        try {
          await temp.delete(recursive: true);
        } on FileSystemException {
          // 临时文件删不掉不影响结果。
        }
      }
      if (cancel.isCancelled) {
        await made.deleteAll();
        for (final i in todo) {
          i
            ..fixStage = ReviewFixStage.none
            ..output = null
            ..after = null;
        }
      }
      _cancel = null;
      if (!_disposed) {
        phase = cancel.isCancelled ? ReviewPhase.reviewed : ReviewPhase.fixed;
        if (cancel.isCancelled) {
          AppProgress.stopped();
        } else if (!items.any((i) => i.fixStage == ReviewFixStage.done)) {
          AppProgress.reset();
        } else {
          AppProgress.set(100, '处理完成');
        }
        _notify();
      }
    }
  }

  Future<String> _fixOne(
    ReviewItem item,
    String root,
    String tempDir,
    CancelToken cancel,
    void Function(double) report,
    MadeFiles made,
  ) async {
    final fix = ReviewFix(item.path, item.media!, item.chosen, sourceCodec: item.probe?.videoCodec);
    final plan = reviewOutputPath(
      item.path,
      root,
      taken: (c) => FileSystemEntity.typeSync(c) != FileSystemEntityType.notFound,
    );
    final text = fix.filterScript();
    String? script;
    if (text != null) {
      script = p.join(tempDir, 'fix_${DateTime.now().microsecondsSinceEpoch}.txt');
      await File(script).writeAsString(text);
    }
    final out = await writeOutput(plan, (temp) async {
      final r = await _exec.run(
        fix.args(temp, script: script),
        cancel: cancel,
        totalDuration: Duration(microseconds: (fix.duration * 1e6).round()),
        onProgress: report,
      );
      if (cancel.isCancelled) throw StateError('已取消');
      final file = File(temp);
      if (!r.ok || !file.existsSync() || file.lengthSync() < 1024) {
        final last = r.log.trim().split('\n').where((l) => l.trim().isNotEmpty).lastOrNull ?? '';
        throw StateError('没修成：$last');
      }
    });
    made.add(out);
    report(1);
    return out;
  }

  /// 修好的文件再审一遍（不再听口播：说的话没变，口播的说法照原样带过来）。
  Future<void> _recheck(ReviewItem item, String out, CancelToken cancel) async {
    try {
      final r = await _exec.probe(out);
      final m = item.media!;
      final media = ReviewMedia(
        duration: (r.duration?.inMicroseconds ?? 0) / 1e6,
        hasVideo: r.hasVideo,
        hasAudio: r.hasAudio,
        width: r.displayWidth,
        height: r.displayHeight,
        fps: m.fps,
        videoBitRate: r.videoBitRate,
        videoCodec: r.videoCodec,
        colorTransfer: r.colorTransfer,
        tags: r.tags,
      );
      final s = await _measure(out, media, cancel);
      final again = reviewIssues(
        media,
        sound: s.sound,
        head: s.head,
        tail: s.tail,
        soundChecked: !s.missed.contains(ReviewCheck.sound),
      );
      item.afterMissed = s.missed;
      // 画质偏低按原片说：修的时候没重新编码画面时码率不变，重新编码过的不算“平台压过”。
      item.after = [
        for (final i in again)
          if (i.kind != ReviewKind.lowQuality) i,
        ...item.issues.where((i) => i.kind == ReviewKind.words || i.kind == ReviewKind.lowQuality),
      ]..sort((a, b) => a.level.index.compareTo(b.level.index));
    } catch (_) {
      item.after = null;
    }
  }

  /// 修好的文件在哪：一个时是那个文件，几个时是存放位置。
  String? get revealTarget {
    final outs = [
      for (final i in items)
        if (i.output != null) i.output!,
    ];
    if (outs.isEmpty) return null;
    return outs.length == 1 ? outs.single : p.dirname(outs.first);
  }

  static Future<void> _delete(String path) async {
    try {
      final f = File(path);
      if (await f.exists()) await f.delete();
    } on FileSystemException {
      // 删不掉就留着。
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _cancel?.cancel();
    super.dispose();
  }
}
