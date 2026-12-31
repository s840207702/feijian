import 'dart:io';
import 'dart:math' as math;

import 'package:feijian_core/feijian_core.dart';
import 'package:feijian_engine/feijian_engine.dart';
import 'package:feijian_online/feijian_online.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../../services/app_progress.dart';
import '../../services/app_settings.dart';
import '../../services/asr/local_asr.dart';
import '../../services/batch_watch.dart';
import '../../services/engine_service.dart';
import '../../services/model_settings.dart';
import '../../services/proofread_settings.dart';

/// 语音识别：16k 单声道 PCM → 字幕。应用里用本机识别（[LocalAsr]），测试里可以替换。
typedef Transcriber = Future<List<SubtitleLine>> Function(
  String pcmPath, {
  required double duration,
  void Function(double progress)? onProgress,
  String? script,
  void Function(ScriptAlignment alignment)? onAligned,
  Map<String, String>? corrections,
  void Function(List<ScriptFix> fixes)? onCorrected,
});

Future<List<SubtitleLine>> _localTranscribe(
  String pcm, {
  required double duration,
  void Function(double progress)? onProgress,
  String? script,
  void Function(ScriptAlignment alignment)? onAligned,
  Map<String, String>? corrections,
  void Function(List<ScriptFix> fixes)? onCorrected,
}) async => subtitleLinesFromTranscript(
  await LocalAsr().transcribe(
    pcm,
    duration: duration,
    onProgress: onProgress,
    script: script,
    onAligned: onAligned,
    corrections: corrections ?? const {},
    onCorrected: onCorrected,
  ),
);

/// 拖进字幕页的口播稿：下一次本地识别时对着它改错字。
class SubtitleScript {
  const SubtitleScript(this.name, this.text);

  final String name;
  final String text;
}

/// 下载：分享文案或链接 → 下载结果；[onProgress] 报下载进度（顶部进度条用）。
typedef VideoDownloader = Future<DownloadResult> Function(
  String textOrUrl,
  String outputDir, {
  DownloadProgress? onProgress,
});

/// 一次识别/提取的结果。
class SubtitleOutcome {
  const SubtitleOutcome({
    required this.exportDir,
    required this.srtPath,
    required this.txtPath,
    required this.text,
    this.fcpxmlPath,
    this.title,
    this.scriptFixes,
    this.scriptMismatch = false,
    this.fixesPath,
    this.wordFixes = 0,
    this.aiFixes,
    this.aiError,
  });

  /// 按常用词纠正表改了几处。
  final int wordFixes;

  /// AI 校对改了几处；没开 AI 校对、或没成功时为 null。
  final int? aiFixes;

  /// 开了 AI 校对但没成功的原因（字幕照常按识别结果导出）。
  final String? aiError;

  /// 一共自动改了几处。
  int get totalFixes => wordFixes + (scriptFixes ?? 0) + (aiFixes ?? 0);

  /// 按口播稿改了几处；没用口播稿时为 null。
  final int? scriptFixes;

  /// 给了口播稿，但和这条视频对不上，没有使用。
  final bool scriptMismatch;

  /// 校对记录（改了哪些）的文件；没有改动时为 null。
  final String? fixesPath;

  final String exportDir;
  final String srtPath;
  final String txtPath;

  /// Final Cut 字幕；没开的为 null。
  final String? fcpxmlPath;
  final String text;
  final String? title;
}

/// 字幕页的状态和流程，对应 4.0 的三个入口：
///
/// * 拖入本地音视频 → 转 16k 单声道 PCM → 本机识别 → `非丨已提取_时间/文件名.srt + .txt`；
/// * “⚡下载”：剪贴板链接 → 下载到保存位置；
/// * “📋提取文案”：剪贴板链接 → 下载到临时目录 → 提取音频 → 识别 → 以视频标题保存 srt + txt。
class SubtitleController extends ChangeNotifier {
  SubtitleController(
    this.engine, {
    Transcriber? transcribe,
    VideoDownloader? download,
    DateTime Function()? now,
    Directory? tempRoot,
    ProofreadSettings? proofread,
    ModelSettings? models,
    this.aiClient,
    this.finalCutOnce,
  }) : _transcribe = transcribe ?? _localTranscribe,
       proofread = proofread ?? ProofreadSettings(),
       models = models ?? ModelSettings(),
       _download = download ?? _defaultDownloader(engine),
       _now = now ?? DateTime.now,
       _tempRoot = tempRoot ?? Directory.systemTemp;

  final EngineService engine;
  final Transcriber _transcribe;
  final VideoDownloader _download;
  final DateTime Function() _now;
  final Directory _tempRoot;

  /// 校对设置：常用词纠正表、识别完要不要 AI 校对。
  final ProofreadSettings proofread;

  /// AI 模型设置（和封面、剪辑页是同一份）。
  final ModelSettings models;

  /// 测试里替换 AI 校对用的模型。
  final Future<LlmClient> Function()? aiClient;

  static const _finalCutKey = 'subtitle.fcpxml';

  /// 软件里记住的“Final Cut 字幕”开关，默认关。
  static bool get savedFinalCut => AppSettings.instance.getString(_finalCutKey) == '1';

  /// AI 调用时直接指定，不改软件里记住的。
  final bool? finalCutOnce;

  /// 除了 SRT、TXT，再出一份 Final Cut Pro 能直接导入的字幕（.fcpxml）。
  bool get finalCut => finalCutOnce ?? savedFinalCut;

  Future<void> setFinalCut(bool on) async {
    final saving = AppSettings.instance.setString(_finalCutKey, on ? '1' : '0');
    _set(() {});
    await saving;
  }

  bool _recognizing = false;
  bool _downloading = false;
  bool _extracting = false;
  bool _disposed = false;

  bool get recognizing => _recognizing;
  bool get downloading => _downloading;
  bool get extracting => _extracting;
  bool get busy => _recognizing || _downloading || _extracting;

  /// 本地识别和链接提取都要识别、都用顶部进度条，一次只做一个。
  bool get transcribing => _recognizing || _extracting;

  static VideoDownloader _defaultDownloader(EngineService engine) {
    SmartVideoDownloader? cached;
    return (text, dir, {onProgress}) async {
      cached ??= SmartVideoDownloader(
        ytDlp: await ProcessYtDlp.locate(ffmpegPath: engine.ffmpegPath, onStart: endWithApp),
      );
      return cached!.download(text, dir, onProgress: onProgress);
    };
  }

  /// 下载进度显示在顶部进度条上，占 [from]~[to] 这一段：`37% - 正在下载 12.3MB`。
  /// 不知道总大小时停在 [from]，只写下了多少；同样的字不重复刷新。
  void Function(double?, int?) _downloadProgress(int from, int to) {
    var last = '';
    return (fraction, bytes) {
      final percent = fraction == null ? from : from + ((to - from) * fraction).floor();
      // 只写下了多少：yt-dlp 视频、声音分开下时进度是两段拼的，倒推不出总大小。
      final label = bytes == null ? '正在下载...' : '正在下载 ${_mb(bytes)}';
      if ('$percent$label' == last) return;
      last = '$percent$label';
      AppProgress.set(percent, label);
    };
  }

  static String _mb(int bytes) => '${(bytes / 1024 / 1024).toStringAsFixed(1)}MB';

  void _set(void Function() f) {
    f();
    if (!_disposed) notifyListeners();
  }

  static Future<void> _deleteQuietly(Directory? dir) async {
    try {
      if (dir != null && await dir.exists()) await dir.delete(recursive: true);
    } on FileSystemException {
      // Windows 上临时文件可能还被占着；删不掉不影响结果。
    }
  }

  /// 转成识别用的 PCM，返回路径、时长和原片信息。先确认有声音（没有声音的视频以前只提示“预处理失败”）。
  Future<(String, double, ProbeResult)> _prepareAudio(MediaExecutor executor, String input, String workDir) async {
    final ProbeResult probe;
    try {
      probe = await executor.probe(input);
      if (!probe.hasAudio) throw Exception('这个文件里没有声音，无法识别');
    } on ProcessException {
      throw Exception('无法读取这个文件，可能已损坏');
    }
    final pcm = p.join(workDir, 'voice.pcm');
    final pre = await executor.run(asrAudioArgs(input, pcm));
    if (!pre.ok) {
      throw Exception('音频预处理失败: ${pre.log.split('\n').where((l) => l.trim().isNotEmpty).lastOrNull ?? ''}');
    }
    final seconds = File(pcm).lengthSync() / 2 / 16000;
    return (pcm, math.max(seconds, (probe.duration?.inMilliseconds ?? 0) / 1000), probe);
  }

  /// 识别，进度条从 [from] 走到 [to]。[script] 是口播稿，[onAligned] 收到对稿结果。
  Future<List<SubtitleLine>> _recognize(
    String pcm,
    double duration,
    int from,
    int to,
    String label, {
    String? script,
    void Function(ScriptAlignment alignment)? onAligned,
    Map<String, String> corrections = const {},
    void Function(List<ScriptFix> fixes)? onCorrected,
  }) {
    AppProgress.set(from, label);
    return _transcribe(
      pcm,
      duration: duration,
      onProgress: (v) => AppProgress.set(from + ((to - from) * v).round(), label),
      script: script,
      onAligned: onAligned,
      corrections: corrections,
      onCorrected: onCorrected,
    );
  }

  /// 识别 + 校对，进度条从 [from] 走到 [to]：常用词纠正、对稿（[script]）在识别里做；
  /// 开了 AI 校对的话，识别完把字幕文字交给模型再找一遍错字。AI 没成功不影响字幕，原因记在结果里。
  Future<(List<SubtitleLine>, _Fixes)> _recognizeAndProofread(
    String pcm,
    double duration,
    int from,
    int to,
    String label, {
    SubtitleScript? script,
  }) async {
    final table = proofread.table;
    final ai = proofread.aiEnabled;
    final fixes = _Fixes(scriptName: script?.name);
    final asrEnd = ai ? from + ((to - from) * 0.7).round() : to;
    var lines = await _recognize(
      pcm,
      duration,
      from,
      asrEnd,
      label,
      script: script?.text,
      onAligned: (a) {
        fixes.scriptMismatch = a.coverage < kScriptMinCoverage;
        if (!fixes.scriptMismatch) fixes.script = a.fixes;
      },
      corrections: table.corrections,
      onCorrected: (f) => fixes.words = f,
    );
    if (lines.isEmpty) throw Exception('没有识别到说话声');
    if (!ai) return (lines, fixes);
    try {
      AppProgress.set(asrEnd, '语音识别完成，正在 AI 校对...');
      final client = await (aiClient ?? models.createClient)();
      fixes.aiModel = client.label;
      AppProgress.set(asrEnd, '正在 AI 校对（${client.label}）...');
      final transcript = Transcript([
        for (final (i, l) in lines.indexed) TranscriptLine(no: i + 1, start: l.start, end: l.end, text: l.text),
      ], duration: duration);
      final r = await aiProofread(
        client,
        transcript,
        script: script?.text,
        terms: table.terms,
        onProgress: (done, total) => AppProgress.set(
          asrEnd + ((to - asrEnd) * done / math.max(1, total)).round(),
          '正在 AI 校对（${client.label}）...',
        ),
      );
      lines = [for (final l in r.transcript.lines) SubtitleLine(l.start, l.end, l.text)];
      fixes.ai = r.applied;
    } catch (e) {
      fixes.aiError = '$e'.replaceFirst('Exception: ', '');
    }
    return (lines, fixes);
  }

  /// 存好字幕后：写校对记录，把改动数记进结果。
  Future<SubtitleOutcome> _withFixes(SubtitleOutcome o, _Fixes f) async {
    final record = proofreadRecord(
      wordFixes: f.words,
      scriptFixes: f.script ?? const [],
      scriptName: f.scriptName,
      aiFixes: f.ai ?? const [],
      aiModel: f.aiModel,
    );
    String? path;
    if (record != null) {
      path = p.join(o.exportDir, '${p.basenameWithoutExtension(o.srtPath)}-校对记录.txt');
      await File(path).writeAsString(record, flush: true);
    }
    return SubtitleOutcome(
      exportDir: o.exportDir,
      srtPath: o.srtPath,
      txtPath: o.txtPath,
      fcpxmlPath: o.fcpxmlPath,
      text: o.text,
      title: o.title,
      scriptFixes: f.script?.length,
      scriptMismatch: f.scriptMismatch,
      fixesPath: path,
      wordFixes: f.words.length,
      aiFixes: f.ai?.length,
      aiError: f.aiError,
    );
  }

  static String _doneLabel(SubtitleOutcome o) => o.totalFixes == 0 ? '处理完成' : '处理完成，改了 ${o.totalFixes} 处错字';

  /// 拖进来的口播稿；识别成功后清掉（下一条视频是另一份稿子）。
  SubtitleScript? script;

  /// 读口播稿文件（.txt / .md / .srt）。读不出来或是空的返回给用户看的原因。
  Future<String?> loadScript(String path) async {
    try {
      final text = cleanScript(await File(path).readAsString());
      if (text.isEmpty) return '这个文件里没有文字';
      _set(() => script = SubtitleScript(p.basename(path), text));
      return null;
    } catch (_) {
      return '读不出这个文件（要是 UTF-8 文字）';
    }
  }

  void clearScript() => _set(() => script = null);

  /// 本地音视频识别（4.0 拖入字幕海报）。出错时抛出带说明的异常。
  Future<SubtitleOutcome> recognizeFile(String filePath, String outputRoot) async {
    if (!isSubtitleSource(filePath)) throw const FormatException(subtitleFormatHint);
    final executor = engine.executor;
    if (executor == null) throw StateError(engine.unavailableReason ?? 'FFmpeg 不可用');
    if (transcribing) throw Exception('正在识别另一个文件，请稍等');
    _set(() => _recognizing = true);
    Directory? temp;
    try {
      temp = await _tempRoot.createTemp('asr_temp_');
      final (pcm, duration, probe) = await _prepareAudio(executor, filePath, temp.path);
      final used = script;
      final (lines, fixes) = await _recognizeAndProofread(
        pcm,
        duration,
        30,
        85,
        used == null ? '正在语音识别（本机）...' : '正在语音识别并对稿（本机）...',
        script: used,
      );
      AppProgress.set(85, '正在生成字幕文件...');
      final outcome = await _withFixes(
        await _save(lines, outputRoot, p.basenameWithoutExtension(filePath), probe: probe, duration: duration),
        fixes,
      );
      // 用过的稿子清掉：下一条视频是另一份稿子。
      if (used != null) script = null;
      AppProgress.set(100, _doneLabel(outcome));
      return outcome;
    } catch (_) {
      AppProgress.reset();
      rethrow;
    } finally {
      await _deleteQuietly(temp);
      _set(() => _recognizing = false);
    }
  }

  /// “⚡下载”：下载到保存位置。
  Future<DownloadResult> downloadLink(String url, String outputRoot) async {
    if (_downloading) return const DownloadResult.failure('正在下载上一个，请稍等');
    _set(() => _downloading = true);
    try {
      AppProgress.set(2, '正在解析链接...');
      final result = await _download(url, outputRoot, onProgress: _downloadProgress(5, 99));
      if (result.ok) {
        AppProgress.set(100, '下载完成');
      } else {
        AppProgress.reset();
      }
      return result;
    } on FileSystemException catch (e) {
      AppProgress.reset();
      return DownloadResult.failure('保存位置无法写入：${e.path ?? outputRoot}\n${e.osError?.message ?? e.message}');
    } finally {
      _set(() => _downloading = false);
    }
  }

  /// “📋提取文案”：下载到临时目录 → 提取音频 → 识别 → 保存。图集没有音轨，直接报错（与 4.0 相同）。
  Future<SubtitleOutcome> extractLink(String url, String outputRoot) async {
    final executor = engine.executor;
    if (executor == null) throw StateError(engine.unavailableReason ?? 'FFmpeg 不可用');
    if (transcribing) throw Exception('正在识别另一个文件，请稍等');
    _set(() => _extracting = true);
    Directory? temp;
    try {
      temp = await _tempRoot.createTemp('subtitle_online_');
      // 下载和转码分开放：下载的文件和转出来的音频不会撞名（同一个文件既读又写会失败）。
      final downloads = await Directory(p.join(temp.path, 'download')).create();
      final work = await Directory(p.join(temp.path, 'work')).create();
      AppProgress.set(2, '正在解析链接...');
      final result = await _download(url, downloads.path, onProgress: _downloadProgress(5, 44));
      if (!result.ok) throw Exception(result.error ?? '视频下载失败');
      if (result.isAlbum) {
        throw Exception('检测到这是图集/图文作品，已支持通过下载按钮保存图片文件夹，但图集没有音轨，不能提取字幕。');
      }
      final media = result.filePath;
      if (media == null || !File(media).existsSync()) throw Exception('下载完成但未找到媒体文件');
      final title = (result.title?.isNotEmpty ?? false) ? result.title! : p.basenameWithoutExtension(media);

      AppProgress.set(45, '正在提取音频...');
      final (pcm, duration, probe) = await _prepareAudio(executor, media, work.path);

      final (lines, fixes) = await _recognizeAndProofread(pcm, duration, 55, 88, '正在识别文案（本机）...');

      AppProgress.set(88, '正在保存结果...');
      final outcome = await _withFixes(
        await _save(lines, outputRoot, subtitleTitleFileName(title), title: title, probe: probe, duration: duration),
        fixes,
      );
      AppProgress.set(100, _doneLabel(outcome));
      return outcome;
    } catch (_) {
      AppProgress.reset();
      rethrow;
    } finally {
      await _deleteQuietly(temp);
      _set(() => _extracting = false);
    }
  }

  /// 保存 SRT 和 TXT，开了“Final Cut 字幕”再存一份 FCPXML（画面大小、帧率跟原片 [probe]）。导出文件夹每次独占一个（同一秒导出两次时加 `_2`，不会覆盖上一次的同名字幕）；
  /// 几个文件都先写临时文件，都写好了才改名。
  Future<SubtitleOutcome> _save(
    List<SubtitleLine> lines,
    String outputRoot,
    String baseName, {
    required ProbeResult probe,
    required double duration,
    String? title,
  }) async {
    final exportDir = await createUniqueFolder(p.join(outputRoot, subtitleExportFolderName(_now())));
    final text = buildTxt(lines);
    final made = MadeFiles();
    Future<String> save(String name, String content) async {
      final out = await writeOutput(p.join(exportDir, name), (temp) => File(temp).writeAsString(content, flush: true));
      made.add(out);
      return out;
    }

    final String srt, txt;
    String? fcpxml;
    try {
      srt = await save('$baseName.srt', buildSrt(lines));
      txt = await save('$baseName.txt', text);
      if (finalCut) {
        fcpxml = await save(
          '$baseName.fcpxml',
          buildFcpxml(
            lines,
            title: baseName,
            duration: duration,
            width: probe.displayWidth,
            height: probe.displayHeight,
            rate: FcpFrameRate.of(probe.frameRate),
          ),
        );
      }
    } catch (_) {
      await made.deleteAll();
      await removeIfEmpty(exportDir);
      rethrow;
    }
    return SubtitleOutcome(
      exportDir: exportDir,
      srtPath: srt,
      txtPath: txt,
      fcpxmlPath: fcpxml,
      text: text,
      title: title,
    );
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}

/// 一次识别里各处自动改的字。
class _Fixes {
  _Fixes({this.scriptName});

  final String? scriptName;
  List<ScriptFix> words = const [];
  List<ScriptFix>? script;
  bool scriptMismatch = false;
  List<ScriptFix>? ai;
  String? aiModel;
  String? aiError;
}

/// 识别出错时给用户看的说明。
String friendlyAsrError(Object error) {
  if (error is AsrModelsMissing) return '还没有下载识别模型';
  var message = '$error'.replaceFirst('Exception: ', '').replaceFirst('FormatException: ', '');
  if (message.toLowerCase().contains('preprocess')) message = '音频预处理失败，请确保文件格式正确';
  return message;
}
