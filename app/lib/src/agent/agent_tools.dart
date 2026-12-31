import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:feijian_core/feijian_core.dart';
import 'package:feijian_engine/feijian_engine.dart';
import 'package:path/path.dart' as p;

import '../features/convert/convert_output.dart';
import '../features/convert/image_controller.dart';
import '../features/convert/pdf_controller.dart';
import '../features/filter/filter_controller.dart';
import '../features/gaihua/gaihua_controller.dart';
import '../features/miyin/miyin_controller.dart';
import '../features/miyin/sound_controller.dart';
import '../features/montage/montage_controller.dart';
import '../features/protect/phone_frame_painter.dart';
import '../features/protect/protect_controller.dart';
import '../features/record/record_controller.dart';
import '../features/review/review_controller.dart';
import '../features/split/split_controller.dart';
import '../features/subtitle/subtitle_controller.dart';
import '../features/tidy/tidy_controller.dart';
import '../features/tidy/tidy_scanner.dart';
import '../features/tongbu/tongbu_controller.dart';
import '../features/watermark/watermark_controller.dart';
import '../features/watermark/watermark_renderer.dart';
import '../features/yunjing/yunjing_controller.dart';
import '../services/app_settings.dart';
import '../services/asr/asr_models.dart';
import '../services/batch_watch.dart';
import '../services/engine_service.dart';
import '../services/proofread_settings.dart';
import '../services/sound/sound_models.dart';
import 'agent_args.dart';
import 'agent_job.dart';

/// 给 AI 用的工具：软件里 12 个功能各一个（整理分成出方案、挪、撤销三步），加一个看文件信息的。
/// 用的就是各页面自己的控制器，做出来的和在软件里点的一样；不写用户的设置。
class AgentTools {
  AgentTools(this._engine, {String Function()? outputBase}) : _base = outputBase ?? ConvertOutput.base;

  final Future<EngineService> Function() _engine;
  final String Function() _base;

  static const _paths = '视频等文件或文件夹的完整路径，可以给几个';
  static const _out = '成品放到哪个文件夹（完整路径，没有会新建）。不给就放在软件里设的位置';

  static final _output = AgentParam.text(_out);

  late final List<AgentTool> all = [
    _info,
    _convert,
    _audio,
    _split,
    _montage,
    _filter,
    _patch,
    _sync,
    _subtitle,
    _watermark,
    _frame,
    _camera,
    _tidyPlanTool,
    _tidyApply,
    _tidyUndo,
    _review,
  ];

  // ---------- 公用 ----------

  Future<EngineService> _ready() async {
    final e = await _engine();
    if (!e.isAvailable) throw AgentProblem(e.unavailableReason ?? 'FFmpeg 不可用');
    return e;
  }

  /// 排进队列做的那种：[start] 返回原因就是做不了，否则等这一批做完。
  static Future<T> _batch<T>(
    AgentJob job,
    Future<String?> Function(void Function(T result) onDone) start, {
    required void Function() stop,
  }) async {
    final done = Completer<T>();
    job.onCancel(() {
      stop();
      // 停在排进队列之前时不会有“这一批做完了”，别一直等。
      Timer(const Duration(seconds: 8), () {
        if (!done.isCompleted) done.completeError(const AgentProblem('已停下'));
      });
    });
    final problem = await start((r) {
      if (!done.isCompleted) done.complete(r);
    });
    if (problem != null) {
      done.future.ignore();
      throw AgentProblem(problem);
    }
    if (job.cancelled) stop();
    return done.future;
  }

  /// 照给的先后收集（文件夹里的按文件名排）：合成 PDF 时谁在前由 AI 定。
  static Future<List<String>> _inOrder(List<String> paths) async => {
    for (final path in paths) ...await collectFiles([path]),
  }.toList();

  static List<(String, String)> _errors(List<BatchError> list) => [for (final e in list) (e.name, e.reason)];

  static String _seconds(double s) => s < 60 ? '${s.toStringAsFixed(1)} 秒' : '${s ~/ 60} 分 ${(s % 60).round()} 秒';

  /// 时间点：1:02.3。
  static String _clock(double s) => '${s ~/ 60}:${(s % 60).toStringAsFixed(1).padLeft(4, '0')}';

  static double _round(num v) => (v * 100).round() / 100;

  static void _needAsr() {
    if (!AsrModels.instance.ready) {
      throw AgentProblem('识别模型还没下载（${AsrModels.downloadLabel}，只用下一次）。请用户打开非丨剪，在“字幕”页拖一条视频进去，会提示下载，下好再来');
    }
  }

  // ---------- 看文件 ----------

  late final _info = AgentTool(
    name: 'media_info',
    title: '看文件信息',
    about: '看视频、音频、图片、PDF 的时长、尺寸、帧率、编码、大小、有没有声音。给文件夹会列出里面所有能处理的文件。',
    params: {'paths': AgentParam.paths(_paths)},
    readOnly: true,
    run: (a, job) async {
      final engine = await _ready();
      final files = (await collectFiles(a.paths())).where((f) => convertKindOf(f) != null).toList();
      if (files.isEmpty) throw const AgentProblem('没有能处理的视频、音频、图片或 PDF');
      const most = 200;
      final rows = List<Map<String, Object?>?>.filled(files.length.clamp(0, most), null);
      var next = 0;
      Future<void> worker() async {
        while (next < rows.length && !job.cancelled) {
          final i = next++;
          rows[i] = await _describe(engine, files[i]);
        }
      }

      await Future.wait([for (var i = 0; i < 4; i++) worker()]);
      job.check();
      return AgentResult(
        files.length > most ? '一共 ${files.length} 个文件，下面是前 $most 个：' : '一共 ${files.length} 个文件：',
        detail: [for (final r in rows) '- ${r!['path']}：${r['about']}'].join('\n'),
        data: {'files': rows},
      );
    },
  );

  static Future<Map<String, Object?>> _describe(EngineService engine, String path) async {
    final kind = convertKindOf(path)!;
    final bytes = File(path).lengthSync();
    final size = bytes < 1024 * 1024
        ? '${(bytes / 1024).ceil()} KB'
        : bytes < 1024 * 1024 * 1024
        ? '${(bytes / 1024 / 1024).toStringAsFixed(1)} MB'
        : '${(bytes / 1024 / 1024 / 1024).toStringAsFixed(2)} GB';
    final base = {'path': path, 'kind': kind.label, 'bytes': bytes};
    if (kind == ConvertKind.pdf) return {...base, 'about': 'PDF，$size'};
    final ProbeResult r;
    try {
      r = await engine.executor!.probe(path);
    } catch (_) {
      return {...base, 'about': '读不了，$size', 'problem': '读不了'};
    }
    final w = r.displayWidth, h = r.displayHeight;
    final fps = parseFrameRate(r.frameRate);
    final seconds = (r.videoDuration ?? (r.duration?.inMicroseconds ?? 0) / 1e6);
    final moving = kind != ConvertKind.image;
    final picture = r.hasVideo && w != null && h != null && kind != ConvertKind.audio;
    return {
      ...base,
      if (picture) ...{'width': w, 'height': h},
      if (moving) ...{'seconds': _round(seconds), 'hasAudio': r.hasAudio},
      if (kind == ConvertKind.video) ...{'fps': _round(fps), 'videoCodec': r.videoCodec, 'hdr': r.isHdr},
      'about': [
        kind.label,
        if (picture) '$w×$h',
        if (moving) _seconds(seconds),
        if (kind == ConvertKind.video) ...['${_round(fps)} 帧', '${r.videoCodec}${r.isHdr ? ' HDR' : ''}'],
        if (moving && !r.hasAudio) '没有声音',
        size,
      ].join('，'),
    };
  }

  // ---------- 转换 ----------

  static const _compress = '压缩图片', _splitPdf = '拆 PDF', _mergePdf = '合并 PDF';
  static final _sizes = [...popularSizes, ...proSizes];
  static final _videoFormats = [
    for (final f in [...popularFormats, ...otherFormats]) f.ext.substring(1),
  ];
  static final _imageFormats = [for (final f in ImageFormat.values) f.extension.substring(1)];
  static final _audioFormats = [for (final f in AudioFormat.values) f.name];

  late final _convert = AgentTool(
    name: 'convert',
    title: '转换',
    about:
        '改格式、改尺寸、压缩，视频、音频、图片、PDF 都行。to 填要变成什么：视频填 ${_videoFormats.join('/')}（gif 自动压到 10MB 内）'
        '或画面比例 ${_sizes.map((s) => s.ratio).join('、')}（画面放不满的地方补边）；图片填 ${_imageFormats.join('/')}、pdf（几张合成一个，按给的先后）或“$_compress”；'
        'PDF 填 jpg/png（每页一张）、“$_splitPdf”、“$_mergePdf”；音频填 ${_audioFormats.join('/')}（给的是视频就把声音提取出来）。'
        '一次给了几种文件时，只处理对得上的。',
    params: {
      'paths': AgentParam.paths(_paths),
      'to': AgentParam.pick(
        {
          ..._videoFormats,
          for (final s in _sizes) s.ratio,
          ..._imageFormats,
          'pdf',
          _compress,
          _splitPdf,
          _mergePdf,
          ..._audioFormats,
        }.toList(),
        '要变成什么',
        required: true,
      ),
      'output_dir': _output,
    },
    run: (a, job) async {
      final engine = await _ready();
      final to = a.pick('to')!, dir = a.outputDir(_base);
      final files = await _inOrder(a.paths());
      List<String> of(ConvertKind k) => [
        for (final f in files)
          if (convertKindOf(f) == k) f,
      ];
      final videos = of(ConvertKind.video), audios = of(ConvertKind.audio);
      final images = of(ConvertKind.image), pdfs = of(ConvertKind.pdf);
      final size = _sizes.where((s) => s.ratio == to).firstOrNull;

      if (size != null || _videoFormats.contains(to)) {
        if (videos.isEmpty) throw AgentProblem('里面没有视频，变不成 $to');
        return _video(engine, job, videos, to, size, dir, files.length - videos.length);
      }
      if (_audioFormats.contains(to)) {
        final format = AudioFormat.values.byName(to);
        if (audios.isNotEmpty) return _sound(engine, job, audios, format, dir, extract: false);
        if (videos.isNotEmpty) return _sound(engine, job, videos, format, dir, extract: true);
        throw AgentProblem('里面没有音频或视频，变不成 $to');
      }
      if (to == _splitPdf || to == _mergePdf || (images.isEmpty && pdfs.isNotEmpty && (to == 'jpg' || to == 'png'))) {
        if (pdfs.isEmpty) throw const AgentProblem('里面没有 PDF');
        final action = switch (to) {
          _splitPdf => PdfAction.split,
          _mergePdf => PdfAction.merge,
          'png' => PdfAction.toPng,
          _ => PdfAction.toJpg,
        };
        final c = PdfConvertController(engine, outputBase: () => dir);
        try {
          final drop = await c.inspect(pdfs);
          if (drop.pdfs.isEmpty) throw AgentProblem(drop.notes.join('\n'));
          final r = await _batch<PdfResult>(job, (done) => c.run(drop.pdfs, action, onDone: done), stop: c.cancel);
          return _pdfResult(r, drop.notes);
        } finally {
          c.dispose();
        }
      }
      if (images.isEmpty) throw AgentProblem('里面没有图片，变不成 $to');
      return _image(engine, job, images, to, dir);
    },
  );

  static AgentResult _pdfResult(PdfResult r, List<String> notes) => AgentResult(
    r.cancelled ? '停下了，做好 ${r.outputs.length} 个。' : '做好 ${r.outputs.length} 个。',
    outputs: r.outputs,
    folder: r.folder,
    failed: r.errors,
    notes: [...notes, if (r.skipped > 0) '${r.skipped} 个只有一页，不用拆'],
  );

  Future<AgentResult> _video(
    EngineService engine,
    AgentJob job,
    List<String> videos,
    String to,
    SizeOption? size,
    String dir,
    int ignored,
  ) async {
    final c = GaihuaController(engine, outputBase: () => dir);
    try {
      final drop = await c.inspect(videos);
      if (drop.videos.isEmpty) throw AgentProblem(drop.message ?? '没有能处理的视频');
      final r = await _batch<GaihuaResult>(
        job,
        (done) =>
            size == null ? c.convert(drop.videos, '.$to', onDone: done) : c.resize(drop.videos, size, onDone: done),
        stop: () {
          c.cancelGif();
          c.stopEncoding();
        },
      );
      return AgentResult(
        size == null ? '转成 $to，做好 ${r.outputs.length} 个。' : '改成 ${size.ratio}（${size.label}），做好 ${r.outputs.length} 个。',
        outputs: r.outputs,
        folder: r.folder,
        failed: r.errors,
        notes: [
          ...drop.notes,
          if (ignored > 0) '$ignored 个不是视频，没动',
          for (final (name, s) in r.trimmed) '$name 太长，动图只留了前 ${_seconds(s)}',
        ],
      );
    } finally {
      c.dispose();
    }
  }

  Future<AgentResult> _image(EngineService engine, AgentJob job, List<String> files, String to, String dir) async {
    final c = ImageConvertController(engine, outputBase: () => dir);
    final pdf = PdfConvertController(engine, outputBase: () => dir);
    try {
      final drop = await c.inspect(files);
      if (drop.images.isEmpty) throw AgentProblem(drop.notes.join('\n'));
      if (to == 'pdf') {
        final r = await _batch<PdfResult>(job, (done) => pdf.fromImages(drop.images, onDone: done), stop: pdf.cancel);
        return _pdfResult(r, drop.notes);
      }
      final choice = switch (to) {
        _compress => const ImageChoice.compress(),
        'ico' => const ImageChoice.ico(),
        _ => ImageChoice.format(ImageFormat.values.byName(to)),
      };
      final r = await _batch<ImageResult>(
        job,
        (done) => c.run(drop.images, choice, onDone: done),
        stop: c.stopEncoding,
      );
      String mb(int b) => '${(b / 1024 / 1024).toStringAsFixed(1)} MB';
      return AgentResult(
        to == _compress
            ? '压好 ${r.outputs.length} 张${r.bytesAfter > 0 ? '，一共从 ${mb(r.bytesBefore)} 变成 ${mb(r.bytesAfter)}' : ''}。'
            : '转成 $to，做好 ${r.outputs.length} 张。',
        outputs: r.outputs,
        folder: r.folder,
        failed: r.errors,
        notes: [
          ...drop.notes,
          if (r.skipped > 0) '${r.skipped} 张本来就是这种格式，没动',
          if (r.notSmaller > 0) '${r.notSmaller} 张已经很小，再压反而变大，没出新的',
        ],
      );
    } finally {
      c.dispose();
      pdf.dispose();
    }
  }

  // ---------- 觅音 ----------

  Future<AgentResult> _sound(
    EngineService engine,
    AgentJob job,
    List<String> files,
    AudioFormat format,
    String dir, {
    required bool extract,
  }) async {
    final c = MiyinController(engine, outputBase: () => dir)
      ..mode = extract ? MiyinMode.extractAudio : MiyinMode.convertAudio;
    try {
      var notes = const <String>[];
      final r = await _batch<MiyinBatchResult>(job, (done) async {
        var queued = false;
        final before = c.lastOutputFolder;
        c.onBatchFinished = done;
        notes = extract
            ? await c.handlePaths(files, extractAs: format)
            : await c.handlePaths(files, chooseFormat: (_) async => format);
        queued = c.lastOutputFolder != before;
        return queued ? null : (notes.isEmpty ? '没有能处理的文件' : notes.join('\n'));
      }, stop: c.stopEncoding);
      return AgentResult(
        '${extract ? '提取声音' : '转成 ${format.label}'}，做好 ${r.outputs.length} 个。',
        outputs: r.outputs,
        folder: r.single ? null : r.outputFolder,
        failed: _errors(r.errors),
        notes: notes,
      );
    } finally {
      c.dispose();
    }
  }

  late final _audio = AgentTool(
    name: 'audio',
    title: '觅音',
    about:
        '处理声音，视频、音频都能给：提取音频（把视频的声音单独存出来）；音量统一（忽大忽小调成一样响，画面不动）；'
        '降噪（去底噪、电流声，画面不动）；人声分离（人声、配乐各存一份 WAV）。全在本机做。',
    params: {
      'paths': AgentParam.paths(_paths),
      'action': AgentParam.pick([for (final a in SoundAction.values) a.label], '做什么', required: true),
      'format': AgentParam.pick(_audioFormats, '提取音频存成什么格式，默认 wav'),
      'keep': AgentParam.pick([for (final k in SeparateKeep.values) k.label], '人声分离留哪份，默认“两份都要”'),
      'output_dir': _output,
    },
    run: (a, job) async {
      final engine = await _ready();
      final action = a.choose('action', SoundAction.values, (v) => v.label, SoundAction.extract);
      final dir = a.outputDir(_base);
      if (action == SoundAction.extract) {
        final format = a.choose('format', AudioFormat.values, (v) => v.name, AudioFormat.wav);
        return _sound(engine, job, a.paths(), format, dir, extract: true);
      }
      if ((action == SoundAction.denoise && !SoundModels.instance.denoiseReady) ||
          (action == SoundAction.separate && !SoundModels.instance.separateReady)) {
        throw AgentProblem('${action.label}要用的模型还没下载（只用下一次）。请用户打开非丨剪，在“觅音”页点一次${action.label}，会提示下载，下好再来');
      }
      final c = SoundController(engine, outputBase: () => dir);
      try {
        final drop = await c.inspect(a.paths());
        if (drop.items.isEmpty) throw AgentProblem(drop.notes.isEmpty ? '没有能处理的文件' : drop.notes.join('\n'));
        final r = await _batch<SoundResult>(
          job,
          (done) => c.run(
            drop.items,
            action,
            onDone: done,
            keep: a.choose('keep', SeparateKeep.values, (v) => v.label, SeparateKeep.both),
          ),
          stop: c.cancel,
        );
        return AgentResult(
          r.cancelled ? '停下了，做好 ${r.outputs.length} 个。' : '${action.label}，做好 ${r.outputs.length} 个。',
          outputs: r.outputs,
          folder: r.folder,
          failed: r.errors,
          notes: [
            ...drop.notes,
            if (r.silent > 0) '${r.silent} 个几乎没有声音，没处理',
            if (r.untouched > 0) '${r.untouched} 个音量本来就合适，没动',
          ],
        );
      } finally {
        c.dispose();
      }
    },
  );

  // ---------- 分割 ----------

  late final _split = AgentTool(
    name: 'split',
    title: '分割',
    about:
        '把视频切成一段一段。按时长：每段在最短、最长之间；按镜头：在换镜头的地方切。'
        '按时长切、原片是 H.264、没开随机变速时不重新压缩，画质不变，也快很多。给文件夹时处理里面的视频（不进子文件夹）。',
    params: {
      'paths': AgentParam.paths('视频或文件夹的完整路径'),
      'by': AgentParam.pick(const ['时长', '镜头'], '按什么切', required: true),
      'min_seconds': AgentParam.number('按时长切：每段最短几秒（整数）', min: 1),
      'max_seconds': AgentParam.number('按时长切：每段最长几秒（整数）；和最短一样就是固定长度', min: 1),
      'sensitivity': AgentParam.pick([
        for (final s in ShotSensitivity.values) s.label,
      ], '按镜头切的灵敏度，默认“中”；切漏了用“高”，切碎了用“低”'),
      'random_speed': AgentParam.flag('每段随机变速 0.95～1.05 倍（去重用），默认不开'),
      'output_dir': _output,
    },
    run: (a, job) async {
      final engine = await _ready();
      final speed = a.flag('random_speed');
      final SplitOptions options;
      if (a.pick('by') == '时长') {
        final min = a.number('min_seconds') ?? a.number('max_seconds');
        final max = a.number('max_seconds') ?? min;
        if (min == null || max == null) throw const AgentProblem('按时长切要给 min_seconds、max_seconds（秒）');
        if (min.round() > max.round()) throw const AgentProblem('最短不能比最长还长');
        options = SplitOptions.duration(minSeconds: min.round(), maxSeconds: max.round(), randomSpeed: speed);
      } else {
        options = SplitOptions.shot(
          randomSpeed: speed,
          sensitivity: a.choose('sensitivity', ShotSensitivity.values, (v) => v.label, ShotSensitivity.medium),
        );
      }
      final dir = a.outputDir(_base);
      final outputs = <String>[], folders = <String>[], failed = <(String, String)>[], notes = <String>[];
      var lossless = 0;
      for (final path in a.paths()) {
        job.check();
        final c = SplitController(engine, defaultExport: () => dir);
        try {
          if (c.setInput(path) case final problem?) {
            failed.add((p.basename(path), problem));
            continue;
          }
          final r = await _batch<SplitBatchResult>(
            job,
            (done) {
              c.onBatchFinished = done;
              return c.start(options);
            },
            stop: () {
              c.cancelPreparing();
              c.stopEncoding();
            },
          );
          outputs.addAll(r.outputs);
          if (r.outputs.isNotEmpty) folders.add(r.outputFolder);
          failed.addAll(_errors(r.errors));
          notes.addAll(r.notes);
          lossless += r.losslessClips;
        } on AgentProblem catch (e) {
          if (job.cancelled) rethrow;
          failed.add((p.basename(path), e.message));
        } finally {
          c.dispose();
        }
      }
      return AgentResult(
        '切出 ${outputs.length} 段${lossless > 0 ? '，其中 $lossless 段没有重新压缩' : ''}。',
        outputs: outputs,
        folder: folders.length == 1 ? folders.single : null,
        failed: failed,
        notes: notes,
        data: {'lossless': lossless, if (folders.length > 1) 'folders': folders},
      );
    },
  );

  // ---------- 混剪 ----------

  late final _montage = AgentTool(
    name: 'montage',
    title: '混剪',
    about:
        '把一个素材文件夹里的视频打散重新拼成几条成片，画面不重复；能拼几条看素材总长。'
        '“穿插”按镜头取段、不同素材穿插着来；“首尾相接”把素材整条接起来再按时长切。',
    params: {
      'folder': AgentParam.text('素材文件夹的完整路径（里面的视频和一级子文件夹）', required: true),
      'seconds': AgentParam.number('每条成片几秒', min: kMontageMinTarget, required: true),
      'mode': AgentParam.pick([for (final m in MontageMode.values) m.label], '默认“穿插”'),
      'pace': AgentParam.pick([for (final m in MontagePace.values) m.label], '穿插时切换的节奏，默认“适中”'),
      'order': AgentParam.pick([for (final m in MontageOrder.values) m.label], '素材的先后，默认“乱序”'),
      'mute': AgentParam.flag('去掉原来的声音，默认不去'),
      'skip_waste': AgentParam.flag('穿插时跳过黑场和静止画面，默认跳过'),
      'fill': AgentParam.pick([for (final m in MontageFill.values) m.label], '画面比例不一样的地方怎么补，默认“模糊背景”'),
      'output_dir': _output,
    },
    run: (a, job) async {
      final engine = await _ready();
      final dir = a.outputDir(_base);
      final c = MontageController(engine, defaultExport: () => dir);
      try {
        final warning = await c.setSource(a.path('folder')!);
        if (c.source == null) throw AgentProblem(warning ?? '素材文件夹用不了');
        c
          ..setTarget('${a.number('seconds')}')
          ..setOrder(a.choose('order', MontageOrder.values, (v) => v.label, c.order))
          ..setMute(a.flag('mute'))
          ..setOptions(
            mode: a.choose('mode', MontageMode.values, (v) => v.label, c.mode),
            pace: a.choose('pace', MontagePace.values, (v) => v.label, c.pace),
            skipWaste: a.flag('skip_waste', or: true),
            fill: a.choose('fill', MontageFill.values, (v) => v.label, c.fill),
          );
        final r = await _batch<MontageBatchResult>(
          job,
          (done) {
            c.onBatchFinished = done;
            return c.start();
          },
          stop: () {
            c.cancelAnalysis();
            c.stopEncoding();
          },
        );
        return AgentResult(
          '拼出 ${r.outputs.length} 条成片，用了 ${r.sourceCount} 个素材。',
          outputs: r.outputs,
          folder: r.outputFolder,
          failed: _errors(r.errors),
          notes: [?warning, if (r.skippedSeconds >= 0.1) '跳过了 ${_seconds(r.skippedSeconds)}的黑场、静止画面'],
        );
      } finally {
        c.dispose();
      }
    },
  );

  // ---------- 过滤 ----------

  late final _filter = AgentTool(
    name: 'trim_pauses',
    title: '过滤',
    about:
        '剪掉口播里的停顿，也能去口误（一句话说错了重说一遍的，剪掉前面那遍，在本机听、按规则判断）。视频、音频都行。'
        'preview 为 true 时只看三档各能剪多少、找到哪些口误，不出成品。${[for (final m in FilterMode.values) '“${m.shortName}”${m.tooltip.replaceAll('\n', '，')}'].join('；')}。',
    params: {
      'paths': AgentParam.paths(_paths),
      'mode': AgentParam.pick([
        for (final m in FilterMode.values) m.shortName,
      ], '剪多狠，默认“${FilterMode.refined.shortName}”'),
      'remove_retakes': AgentParam.flag('顺便去口误，默认不去'),
      'preview': AgentParam.flag('只看能剪多少，不出成品'),
      'output_dir': _output,
    },
    run: (a, job) async {
      final engine = await _ready();
      final retakes = a.flag('remove_retakes');
      if (retakes) _needAsr();
      final mode = a.choose('mode', FilterMode.values, (v) => v.shortName, FilterMode.refined);
      final dir = a.outputDir(_base);
      final c = FilterController(engine, outputBase: () => dir);
      job.onCancel(c.cancel);
      try {
        final files = await FilterController.collect(a.paths());
        if (files.isEmpty) throw const AgentProblem('没有能处理的视频或音频');
        final scan = await c.scan(files);
        job.check();
        if (scan == null) throw const AgentProblem('已停下');
        final problems = [for (final f in scan.problems) (f.label, f.problem!)];
        if (scan.usable.isEmpty) return AgentResult('一个都处理不了。', failed: problems);
        if (retakes) {
          scan.dropRetakes = true;
          if (!await c.listen(scan)) throw const AgentProblem('已停下');
        }
        final cuts = [
          for (final f in scan.usable)
            for (final r in f.dropped) (f, r),
        ];
        final heard = [
          if (retakes) cuts.isEmpty ? '没找到口误。' : '口误 ${cuts.length} 处（剪掉的 → 留下的开头）：',
          for (final (f, r) in cuts)
            '- ${scan.usable.length > 1 ? '${f.label} ' : ''}${_clock(r.start)} “${r.dropped}” → “${r.kept}…”',
        ].join('\n');
        final data = {
          if (retakes)
            'retakes': [
              for (final (f, r) in cuts)
                {'file': f.path, 'start': _round(r.start), 'end': _round(r.end), 'dropped': r.dropped, 'kept': r.kept},
            ],
        };
        if (a.flag('preview')) {
          return AgentResult(
            '${scan.usable.length} 个文件，原来一共 ${_seconds(scan.duration)}：'
            '${[for (final m in FilterMode.values) '“${m.shortName}”剩 ${_seconds(scan.result(m))}'].join('，')}。',
            notes: [for (final (name, why) in problems) '$name：$why'],
            detail: heard,
            data: {
              'seconds': _round(scan.duration),
              'result': {for (final m in FilterMode.values) m.shortName: _round(scan.result(m))},
              ...data,
            },
          );
        }
        final r = await c.run(scan, mode);
        if (r.cancelled) throw const AgentProblem('已停下，做了一半的已删掉');
        return AgentResult(
          r.results.isEmpty && r.errors.isEmpty
              ? '几乎没有停顿可剪，没有出新文件。'
              : '“${mode.shortName}”剪好 ${r.results.length} 个，从 ${_seconds(r.originalSeconds)} 变成 ${_seconds(r.processedSeconds)}，'
                    '短了 ${r.reductionPercent.toStringAsFixed(0)}%。',
          outputs: [for (final f in r.results) f.output],
          folder: r.folder,
          failed: [...problems, ...r.errors],
          notes: [if (r.untouched > 0 && r.folder != null) '${r.untouched} 个几乎没有停顿，原样放进去了'],
          detail: heard,
          data: {'seconds': _round(r.originalSeconds), 'result': _round(r.processedSeconds), ...data},
        );
      } on FilterException catch (e) {
        throw AgentProblem(e.message);
      } finally {
        c.dispose();
      }
    },
  );

  // ---------- 补录 ----------

  late final _patch = AgentTool(
    name: 'patch_line',
    title: '补录',
    about:
        '把一条录好的声音换进口播里：说错的一句换掉，或者漏掉的一句插进去。给原片、新录的声音和时间（秒），切口自动挪到附近最安静的地方，'
        '响度自动对齐原片那附近。视频的画面：换一句时跟着快放或慢放到一样长，插一句时停在前一帧。'
        '哪句在几秒先用 subtitle 出字幕看。原片不动，成品另存；不剪停顿，要剪的再用 trim_pauses。',
    params: {
      'path': AgentParam.text('原片（视频或音频）的完整路径', required: true),
      'audio': AgentParam.text('新录的那句声音文件的完整路径，首尾空白会自动裁掉', required: true),
      'start': AgentParam.number('从第几秒换；只给 start 就是在这里插一句', min: 0, required: true),
      'end': AgentParam.number('换到第几秒，不给就是插入', min: 0),
      'match_loudness': AgentParam.flag('响度对齐原片，默认对齐'),
      'denoise': AgentParam.flag('给新录的声音降噪，默认不降；底噪比原片大时会在结果里提醒'),
      'output_dir': _output,
    },
    run: (a, job) async {
      final engine = await _ready();
      final path = a.path('path')!, audio = a.path('audio')!;
      final start = a.number('start')!, end = a.number('end');
      if (end != null && end - start < 0.1) throw const AgentProblem('“end”要比“start”大');
      final denoise = a.flag('denoise');
      if (denoise && !SoundModels.instance.denoiseReady) {
        throw const AgentProblem('降噪模型还没下载：先在非剪的觅音里用一次降噪，或者不降噪');
      }
      final dir = a.outputDir(_base);
      final c = FilterController(engine, outputBase: () => dir);
      job.onCancel(c.cancel);
      RecordController? take;
      final temp = await Directory.systemTemp.createTemp('feijian_patch_');
      try {
        // 只补录、不剪停顿：一直在说话、有配乐分不出停顿的也能补。
        final scan = await c.scan([path], patchOnly: true);
        job.check();
        if (scan == null) throw const AgentProblem('已停下');
        final f = scan.items.single;
        if (!f.ok) throw AgentProblem(f.problem!);
        if (start > f.duration || (end ?? 0) > f.duration + 0.5) {
          throw AgentProblem('时间超出了原片，原片一共 ${_seconds(f.duration)}');
        }
        // 片尾那句的结束时间超了一点会按片尾算，算完太短的照样不收（不然悄悄变成插入）。
        if (end != null && math.min(end, f.duration) - start < 0.1) {
          throw AgentProblem('“start”离片尾太近，原片一共 ${_seconds(f.duration)}');
        }
        final target = end == null
            ? f.insertTarget(start)
            : f.replaceTarget(start, math.min(end, f.duration), before: math.max(0, start - 0.5), after: end + 0.5);
        take = RecordController(executor: engine.executor!, target: target, workRoot: temp);
        await take.prepare();
        final made = await take.importTake(audio);
        take
          ..setMatchLoudness(a.flag('match_loudness', or: true))
          ..setDenoise(denoise);
        job.check();
        final wav = p.join(temp.path, 'patch.wav');
        final seconds = await take.export(wav);
        job.check(); // 处理新录的声音时喊停的，不再出整条片子
        f.addPatch(LinePatch(target, wav, seconds));
        final gain = take.gainOf(made);
        final r = await c.run(scan, null);
        if (r.cancelled) throw const AgentProblem('已停下，做了一半的已删掉');
        if (r.errors.isNotEmpty) throw AgentProblem(r.errors.first.$2);
        final out = r.results.single;
        return AgentResult(
          '${target.insert ? '在 ${_clock(target.start)} 插进了一句' : '换掉了 ${_clock(target.start)}～${_clock(target.end)} 那句'}，'
          '新的 ${_seconds(seconds)}，全片从 ${_seconds(out.originalSeconds)} 变成 ${_seconds(out.processedSeconds)}。',
          outputs: [out.output],
          notes: [
            if (gain != 0) '新录的${gain > 0 ? '调大' : '调小'}了 ${gain.abs().toStringAsFixed(1)} dB，和前后一样响',
            if (take.denoiseAdvised && !denoise) '新录的底噪比原片大，听得出来的话加上 denoise 再做一次',
            ?switch (made.flaw) {
              final flaw? => '新录的声音$flaw',
              null => null,
            },
          ],
          data: {
            'start': _round(target.start),
            'end': _round(target.end),
            'patch': _round(seconds),
            'gain_db': gain,
            'seconds': _round(out.originalSeconds),
            'result': _round(out.processedSeconds),
          },
        );
      } on FilterException catch (e) {
        throw AgentProblem(e.message);
      } on RecordException catch (e) {
        throw AgentProblem(e.message);
      } finally {
        take?.dispose();
        c.dispose();
        // 等录音那边松开锁、删完自己的文件夹（Windows 上开着的文件删不掉）。
        await take?.closed;
        for (var i = 0; i < 5 && temp.existsSync(); i++) {
          try {
            await temp.delete(recursive: true);
          } on FileSystemException {
            // 临时文件删不掉不影响结果；Windows 上过一会儿再试。
            await Future<void>.delayed(Duration(milliseconds: 150 * (i + 1)));
          }
        }
      }
    },
  );

  // ---------- 机位 ----------

  late final _sync = AgentTool(
    name: 'sync_cameras',
    title: '机位',
    about:
        '几台相机、手机、录音笔同时录的同一场，按声音对齐，每台出一条一样长的文件，拖进剪辑软件就是对好的；'
        '有两路以上时再出一条拼屏，用来检查对没对上。至少给两个有声音的文件。',
    params: {'paths': AgentParam.paths('同一场的所有文件，或者放着它们的文件夹（每台设备一个子文件夹更准）'), 'output_dir': _output},
    run: (a, job) async {
      final engine = await _ready();
      final dir = a.outputDir(_base);
      final c = TongbuController(engine, outputBase: () => dir);
      job.onCancel(c.cancel);
      try {
        final files = await TongbuController.collect(a.paths());
        if (files.length < 2) throw const AgentProblem('至少要两个视频或音频');
        final scan = await c.analyze(files);
        job.check();
        if (scan == null) throw const AgentProblem('已停下');
        final problems = [for (final i in scan.problems) (i.label, i.problem!)];
        if (scan.usable.length < 2) {
          return AgentResult('能用的不到两个，对不了。', failed: problems);
        }
        if (scan.placedCount < 2) throw const AgentProblem('这些文件的声音对不上，可能不是同一场录的');
        final places = [
          for (final i in scan.usable)
            if (scan.placeOf(i) case final place?) (scan.items[i], place),
        ]..sort((x, y) => x.$2.start.compareTo(y.$2.start));
        final r = await c.run(scan);
        if (r.cancelled) throw const AgentProblem('已停下');
        return AgentResult(
          '对齐好了，出了 ${r.files.length} 条，每条 ${_seconds(r.seconds)}。',
          outputs: [...r.files, ?r.check],
          folder: r.folder,
          failed: [...problems, ...r.errors],
          notes: [
            for (final i in scan.unmatched) '${i.label} 和别的都对不上，没放进去',
            for (final i in scan.unsure) '${scan.items[i].label} 拿不准，请看一眼拼屏确认',
          ],
          detail: [
            '各文件从第几秒开始：',
            for (final (item, place) in places) '- ${item.label}：${_clock(place.start)}',
          ].join('\n'),
          data: {
            'check': r.check,
            'places': [
              for (final (item, place) in places) {'file': item.path, 'start': _round(place.start)},
            ],
          },
        );
      } on TongbuException catch (e) {
        throw AgentProblem(e.message);
      } finally {
        c.dispose();
      }
    },
  );

  // ---------- 字幕 ----------

  static const _maxText = 20000;

  late final _subtitle = AgentTool(
    name: 'subtitle',
    title: '字幕',
    about:
        '把视频、音频里说的话变成字幕（SRT）和文案（TXT），在本机识别，不上传；结果里带全文。'
        '给口播稿的话按稿子改正错别字。也能给抖音、B站、小红书等平台的链接：提取文案，或者只下载视频。',
    params: {
      'paths': AgentParam.paths('视频或音频的完整路径，可以给几个或给文件夹', required: false),
      'url': AgentParam.text('视频链接（和 paths 二选一），整段分享文字也行'),
      'link_action': AgentParam.pick(const ['提取文案', '下载视频'], '给链接时做什么，默认“提取文案”'),
      'script': AgentParam.text('口播稿文件（txt、md）的完整路径，只在处理一个文件时有用'),
      'final_cut': AgentParam.flag('再出一份 Final Cut Pro 能直接导入的字幕（.fcpxml，每句都能改字、改样式），默认照软件里的开关'),
      'output_dir': _output,
    },
    online: true,
    run: (a, job) async {
      final engine = await _ready();
      final url = a.text('url');
      if ((url == null) == !a.has('paths')) throw const AgentProblem('paths 和 url 给一个');
      final download = a.pick('link_action') == '下载视频';
      if (url == null || !download) _needAsr();
      final dir = a.outputDir(_base);
      final c = SubtitleController(
        engine,
        proofread: _WordsOnly(),
        finalCutOnce: a.flag('final_cut', or: SubtitleController.savedFinalCut),
      );
      try {
        if (url != null && download) {
          final r = await c.downloadLink(url, dir);
          if (!r.ok) throw AgentProblem(r.error ?? '下载失败');
          return AgentResult(
            '下载好了：${r.title ?? ''}${r.isAlbum ? '（图集 ${r.imageCount} 张）' : ''}',
            outputs: [r.filePath!],
          );
        }
        final done = <SubtitleOutcome>[], failed = <(String, String)>[];
        if (url != null) {
          done.add(await c.extractLink(url, dir));
        } else {
          final files = (await collectFiles(a.paths())).where(isSubtitleSource).toList();
          if (files.isEmpty) throw const AgentProblem(subtitleFormatHint);
          final script = a.path('script');
          if (script != null && files.length > 1) throw const AgentProblem('口播稿一次只能配一个视频');
          for (final f in files) {
            job.check();
            if (script != null) {
              if (await c.loadScript(script) case final problem?) throw AgentProblem('口播稿用不了：$problem');
            }
            try {
              done.add(await c.recognizeFile(f, dir));
            } catch (e) {
              failed.add((p.basename(f), friendlyAsrError(e)));
            }
          }
        }
        final text = [
          for (final o in done) ...[if (done.length > 1) '【${p.basenameWithoutExtension(o.txtPath)}】', o.text],
        ].join('\n');
        return AgentResult(
          '识别好 ${done.length} 个。',
          outputs: [
            for (final o in done) ...[o.srtPath, o.txtPath, ?o.fcpxmlPath],
          ],
          failed: failed,
          notes: [
            for (final o in done)
              if (o.scriptMismatch) '口播稿和视频里说的对不上，没有按稿子改' else if (o.totalFixes > 0) '改了 ${o.totalFixes} 处错字',
          ],
          detail: text.length > _maxText
              ? '全文（太长，只列前 $_maxText 字，其余看 TXT）：\n${text.substring(0, _maxText)}'
              : '全文：\n$text',
          data: {'text': text},
        );
      } on AgentProblem {
        rethrow;
      } catch (e) {
        throw AgentProblem(friendlyAsrError(e));
      } finally {
        c.dispose();
      }
    },
  );

  // ---------- 水印 ----------

  late final _watermark = AgentTool(
    name: 'watermark',
    title: '水印',
    about: '给视频打水印，文字或图片（自己的 logo）。样式没给的几项照软件里上次用的来。',
    params: {
      'paths': AgentParam.paths('视频或文件夹的完整路径'),
      'text': AgentParam.text('水印文字（和 image 二选一）'),
      'image': AgentParam.text('水印图片（PNG、JPG、WebP）的完整路径'),
      'placement': AgentParam.pick([for (final v in WatermarkPlacement.values) v.label], '随机换位置、固定在一处、铺满画面'),
      'anchor': AgentParam.pick([for (final v in WatermarkAnchor.values) v.label], '固定时放哪'),
      'density': AgentParam.pick([for (final v in WatermarkDensity.values) v.label], '平铺时多密'),
      'color': AgentParam.text('文字颜色，例如 #FFFFFF'),
      'opacity': AgentParam.number('不透明度', min: WatermarkStyle.minOpacity, max: WatermarkStyle.maxOpacity),
      'scale': AgentParam.number('大小，1 是标准', min: WatermarkStyle.minScale, max: WatermarkStyle.maxScale),
      'angle': AgentParam.number('倾斜角度，0 是水平', min: WatermarkStyle.minAngle, max: WatermarkStyle.maxAngle),
      'bold': AgentParam.flag('加粗'),
      'edge': AgentParam.pick([for (final v in WatermarkEdge.values) v.label], '文字边缘'),
      'always': AgentParam.flag('一直显示；不然隔一会儿出现一次'),
      'output_dir': _output,
    },
    run: (a, job) async {
      final engine = await _ready();
      final text = a.text('text'), image = a.path('image');
      if ((text == null) == (image == null)) throw const AgentProblem('text 和 image 给一个');
      final dir = a.outputDir(_base);
      int? color;
      if (a.text('color') case final c?) {
        color = int.tryParse(c.replaceFirst('#', ''), radix: 16);
        if (color == null || color > 0xFFFFFF) throw const AgentProblem('颜色写成 #FFFFFF 这样');
      }
      final renderer = WatermarkRenderer();
      // 读用户上次的样式，但不把这次的写回去。
      final saved = WatermarkController(engine, overlay: renderer.overlayFor, settings: AppSettings.instance);
      final style = saved.style;
      saved.dispose();
      final c = WatermarkController(
        engine,
        overlay: renderer.overlayFor,
        checkImage: WatermarkRenderer.checkImage,
        outputBase: () => dir,
      );
      try {
        c.setStyle(
          style.copyWith(
            color: color,
            opacity: a.number('opacity'),
            scale: a.number('scale'),
            angle: a.number('angle'),
            bold: a.has('bold') ? a.flag('bold') : null,
            edge: a.choose('edge', WatermarkEdge.values, (v) => v.label, style.edge),
            placement: a.choose('placement', WatermarkPlacement.values, (v) => v.label, style.placement),
            anchor: a.choose('anchor', WatermarkAnchor.values, (v) => v.label, style.anchor),
            density: a.choose('density', WatermarkDensity.values, (v) => v.label, style.density),
            always: a.has('always') ? a.flag('always') : null,
          ),
        );
        if (image != null) {
          if (await c.setImage(image) case final problem?) throw AgentProblem(problem);
        } else {
          c.setText(text!);
        }
        final note = await c.handlePaths(a.paths());
        if (c.files.isEmpty) throw AgentProblem(note ?? '没有能处理的视频');
        final r = await _batch<WatermarkBatchResult>(job, (done) {
          c.onBatchFinished = done;
          return c.start();
        }, stop: c.stop);
        return AgentResult(
          '打好 ${r.outputs.length} 个。',
          outputs: r.outputs,
          folder: r.single ? null : r.outputFolder,
          failed: _errors(r.errors),
          notes: [?note],
          detail: '用的样式：${_styleText(c.style, image: image != null)}',
        );
      } finally {
        c.dispose();
      }
    },
  );

  static String _styleText(WatermarkStyle s, {required bool image}) => [
    switch (s.placement) {
      WatermarkPlacement.roam => '随机换位置',
      WatermarkPlacement.fixed => '固定在${s.anchor.label}',
      WatermarkPlacement.tile => '平铺（${s.density.label}）',
    },
    '不透明度 ${s.opacity}',
    '大小 ${s.scale}',
    '倾斜 ${s.angle.round()}°',
    if (!image) '颜色 #${s.color.toRadixString(16).padLeft(6, '0').toUpperCase()}',
    s.always ? '一直显示' : '出现 ${s.showSeconds} 秒、隐藏 ${s.hideSeconds} 秒',
  ].join('，');

  // ---------- 加壳 ----------

  late final _frame = AgentTool(
    name: 'phone_frame',
    title: '加壳',
    about:
        '给截图、录屏套上手机壳，底是透明的（图片出 PNG，视频出带透明通道的 MOV）。横的自动用横放的手机。'
        '拼贴：几张图并排拼成一张，或 2～4 个视频放进同一台手机。机型不给就用软件里上次选的。',
    params: {
      'paths': AgentParam.paths('截图、录屏或文件夹的完整路径'),
      'phone': AgentParam.pick([for (final s in phoneSpecs) s.label], '机型'),
      'color': AgentParam.text('配色的名字，不给用这个机型的第一种；写错会告诉你有哪些'),
      'collage': AgentParam.flag('拼贴，默认一个一个来'),
      'compress': AgentParam.flag('图片拼贴时压到 2MB 以内，方便发微信，默认不压'),
      'output_dir': _output,
    },
    run: (a, job) async {
      final engine = await _ready();
      var model = PhoneModel.parse(AppSettings.instance.getString('protect.phone'));
      if (a.pick('phone') case final name?) {
        final spec = phoneSpecs.firstWhere((s) => s.label == name);
        if (spec.id != model.spec.id) model = PhoneModel(spec);
      }
      if (a.text('color') case final color?) {
        final hit = model.spec.finishes.where((f) => f.name == color).firstOrNull;
        if (hit == null) {
          throw AgentProblem('${model.label} 没有“$color”，有：${model.spec.finishes.map((f) => f.name).join('、')}');
        }
        model = PhoneModel(model.spec, hit);
      }
      final dir = a.outputDir(_base);
      final c = ProtectController(
        engine,
        frameFor: (m) => phoneFrameFile(m, Directory(p.join(Directory.systemTemp.path, 'feijian_protect'))),
        outputBase: () => dir,
      );
      try {
        c
          ..setModel(model)
          ..setCollage(a.flag('collage'));
        final files = await collectFiles(a.paths());
        final images = files.where(isProtectImage).toList(), videos = files.where(isProtectVideo).toList();
        if (images.isEmpty && videos.isEmpty) throw const AgentProblem('没有能加壳的图片或视频');
        final made = <ProtectResult>[];
        if (images.isNotEmpty) {
          final r = await c.handleImages(images, chooseCompress: () async => a.flag('compress'));
          if (r != null) made.add(r);
        }
        job.check();
        if (videos.isNotEmpty) {
          made.add(
            await _batch<ProtectResult>(job, (done) => c.handleVideos(videos, onDone: done), stop: c.stopEncoding),
          );
        }
        final outputs = [for (final r in made) ...r.outputs];
        return AgentResult(
          '套好 ${model.label}（${model.finish.name}），${outputs.length} 个。',
          outputs: outputs,
          folder: made.length == 1 ? made.single.folder : null,
          failed: [for (final r in made) ..._errors(r.errors)],
          notes: [for (final r in made) ...r.notes],
        );
      } finally {
        c.dispose();
      }
    },
  );

  // ---------- 运镜 ----------

  late final _camera = AgentTool(
    name: 'camera_move',
    title: '运镜',
    about:
        '把截图或录屏做成 3D 运镜视频：画面像一块板子立在空间里，镜头推近、侧滑，一处处看重点（1920×1080）。'
        '看哪里默认按规则找（截图找字多的地方，录屏跟鼠标和变化）；只有一张截图时，可以用 focus 指定看哪几处。',
    params: {
      'paths': AgentParam.paths('截图或录屏（mp4、mov）的完整路径，可以给几个'),
      'style': AgentParam.pick(yunjingStyles, '风格，默认“侧滑”'),
      'strength': AgentParam.pick(yunjingAmps, '幅度，默认“轻”'),
      'background': AgentParam.pick(yunjingLooks, '背景，默认“深色”；“透明”出带透明通道的 MOV'),
      'focus': AgentParam.boxes('只有一张截图时：按顺序看哪几处，最多 6 处。每处 [左, 上, 宽, 高]，是占画面的比例（0～1，左上角是 0）'),
      'output_dir': _output,
    },
    run: (a, job) async {
      final engine = await _ready();
      final dir = a.outputDir(_base);
      final c = YunjingController(engine, outputBase: () => dir);
      job.onCancel(c.cancel);
      try {
        if (c.unavailableReason case final why?) throw AgentProblem(why);
        c
          ..style = a.pick('style') ?? c.style
          ..amp = a.pick('strength') ?? c.amp
          ..look = a.pick('background') ?? c.look;
        final files = (await collectFiles(a.paths())).where(isYunjingInput).toList();
        if (files.isEmpty) throw const AgentProblem('没有能用的截图或录屏');
        final focus = a.boxes('focus');
        if (focus.isNotEmpty) {
          if (files.length != 1 || isYunjingVideo(files.single)) throw const AgentProblem('focus 只能配一张截图');
          if (focus.length > 6) throw const AgentProblem('focus 最多 6 处');
          await c.load(files);
          if (c.preview == null) throw AgentProblem(c.error ?? '读不了这张图');
          await c.setFocus(focus);
          if (c.error case final e?) throw AgentProblem(e);
        } else {
          c.files = files;
        }
        job.check();
        final r = await c.shoot();
        if (r.cancelled) throw const AgentProblem('已停下');
        return AgentResult('“${c.style}”做好 ${r.outputs.length} 条。', outputs: r.outputs, failed: r.errors);
      } finally {
        c.dispose();
      }
    },
  );

  // ---------- 整理 ----------

  TidyController? _tidy;
  final _plans = <String, TidyPlan>{};
  final _moved = <TidyResult>[];
  var _planSerial = 0;

  Future<TidyController> _tidyController() async {
    final engine = await _ready();
    // 文件夹名由调用的 AI 起，不再另外叫一次模型。
    return _tidy ??= TidyController(TidyScanner(engine.executor!), client: () async => null);
  }

  static List<String> _planLines(TidyController c, TidyPlan plan) {
    final names = plan.names, dest = c.destFor(plan);
    return [
      '放进：$dest',
      for (final f in plan.kept) '- ${f.name} → ${names[f.path]}',
      for (final d in plan.dups) '- ${d.file.name} → 待删（和 ${d.same.path} 一模一样）',
      for (final pr in plan.pairs) '- ${pr.a.name} 和 ${pr.b.name} 很像，两个都留着',
    ];
  }

  late final _tidyPlanTool = AgentTool(
    name: 'tidy_plan',
    title: '整理：出方案',
    about:
        '把散在“下载”和“桌面”上的视频、照片、录音理清楚：按时间分批，每批放哪个文件夹、改成什么名字、哪些是一模一样的重复。'
        '只出方案，不动文件。也可以给 paths，只理那个文件夹或那几个文件。'
        '最近 3 批的每个文件带着在本机听到的开头（heard）、截图录屏上的字（seen），可以照内容在 tidy_apply 的 titles 里起名。',
    params: {'paths': AgentParam.paths('只理这些文件或这个文件夹；不给就看“下载”和“桌面”', required: false)},
    readOnly: true,
    run: (a, job) async {
      final c = await _tidyController();
      final plans = <TidyPlan>[];
      if (a.has('paths')) {
        if (await c.planDropped(a.paths()) case final plan?) plans.add(plan);
      } else {
        await c.refresh();
        plans.addAll([for (final b in c.batches) tidyPlan(b, c.files)]);
      }
      job.check();
      if (plans.isEmpty) return const AgentResult('没有要理的视频、照片、录音。');
      // 在本机读内容：有人说话的听开头，截图、录屏读画面上的字（起名用，原文件不出这台电脑）。
      // 只读最近的 3 批（每批最多听 30 个、读 60 张），下载里攒了几十批时不让这一步跑上半小时；读过的记着，下次很快。
      for (final plan in plans.take(3)) {
        await c.scanner.readContent(plan.batch.files, see: true, cancelled: () => job.cancelled);
        job.check();
      }
      _plans.clear();
      final lines = <String>[], rows = <Map<String, Object?>>[];
      for (final plan in plans) {
        final id = 'p${++_planSerial}';
        _plans[id] = plan;
        final names = plan.names;
        lines
          ..add(
            '方案 $id（${plan.batch.files.length} 个，${[for (final e in plan.counts.entries) '${e.key.label} ${e.value}'].join('、')}）',
          )
          ..addAll(_planLines(c, plan));
        rows.add({
          'plan': id,
          'folder': c.destFor(plan),
          'files': [
            for (final f in plan.kept)
              {
                'from': f.path,
                'name': names[f.path],
                if (f.heard case final h?) 'heard': h.length > 200 ? '${h.substring(0, 200)}…' : h,
                if (f.seen case final s?) 'seen': s.take(12).toList(),
              },
          ],
          'duplicates': [
            for (final d in plan.dups) {'from': d.file.path, 'sameAs': d.same.path},
          ],
        });
      }
      return AgentResult(
        '分成 ${plans.length} 批，还没有动任何文件。给用户看过、同意了再用 tidy_apply 挪。',
        detail: lines.join('\n'),
        data: {'plans': rows},
      );
    },
  );

  late final _tidyApply = AgentTool(
    name: 'tidy_apply',
    title: '整理：照方案挪',
    about: '照 tidy_plan 出的方案挪文件、改名，重复的放进“待删”文件夹（不会删除）。会动用户的原文件，先要用户同意。挪完能用 tidy_undo 撤销。',
    params: {
      'plan': AgentParam.text('方案编号，例如 p1', required: true),
      'folder': AgentParam.text('换个文件夹名，例如“12-07 咖啡馆探店”；不给就用方案里的'),
      'titles': AgentParam.texts('按内容起名：原文件路径 → 4～12 个字的标题（例如“火锅店开场”），会接在“口播 01”这样的类型和序号后面；不给的照方案里的名字'),
    },
    run: (a, job) async {
      final c = await _tidyController();
      final id = a.text('plan')!, plan = _plans[id];
      if (plan == null) throw AgentProblem('没有方案 $id（挪过了或者过期了），重新用 tidy_plan 出一份');
      if (a.text('folder') case final name?) plan.folder = name;
      final given = a.texts('titles');
      if (given.isNotEmpty) {
        plan.titles = {
          ...plan.titles,
          for (final f in plan.batch.files)
            for (final MapEntry(:key, :value) in given.entries)
              if (p.equals(key, f.path))
                if (tidyTextTitle(value) case final t when t.isNotEmpty) f.path: t,
        };
      }
      final r = await c.run(plan, refreshAfter: false);
      _plans.remove(id);
      if (r.moves.isNotEmpty) _moved.add(r);
      return AgentResult(
        '理好 ${r.keptCount} 个，放进 ${r.folder}${r.trashCount > 0 ? '；${r.trashCount} 个重复的在“待删”里' : ''}。',
        outputs: [for (final m in r.moves) m.to],
        failed: [for (final f in r.failed) (f.task.name, f.reason)],
        data: {
          'moves': [
            for (final m in r.moves) {'from': m.from, 'to': m.to},
          ],
        },
      );
    },
  );

  late final _tidyUndo = AgentTool(
    name: 'tidy_undo',
    title: '整理：撤销',
    about: '把这次连接里 tidy_apply 最后挪的那一批放回原处、改回原名。可以连着撤。',
    params: const {},
    run: (a, job) async {
      final c = await _tidyController();
      if (_moved.isEmpty) throw const AgentProblem('没有能撤销的（只能撤这次连接里挪过的）');
      c.last = _moved.removeLast();
      final r = await c.undo();
      if (c.last case final left?) _moved.add(left);
      return AgentResult(
        '放回去 ${r.restored} 个。',
        notes: [
          for (final m in r.occupied) '${p.basename(m.to)} 没放回去：原来的位置已经有同名文件',
          for (final m in r.missing) '${p.basename(m.to)} 找不到了',
          for (final m in [...r.failed, ...r.cleared]) '${p.basename(m.to)} 没放回去',
        ],
      );
    },
  );

  // ---------- 审片 ----------

  late final _review = AgentTool(
    name: 'review',
    title: '审片',
    about:
        '发布前检查一遍成片：声音太响太小、开头结尾的黑场、静止画面、空白、平台水印痕迹、定位信息、HDR、画质帧率，'
        '再听一遍口播找平台可能限流的说法。fix 为 true 时把能自动修的修好，另存一份再复查。',
    params: {
      'paths': AgentParam.paths('成片或文件夹的完整路径'),
      'fix': AgentParam.flag('顺便把能修的修好，默认只检查'),
      'transcript': AgentParam.flag('结果里带上口播的逐句文字和时间，默认不带'),
      'output_dir': _output,
    },
    run: (a, job) async {
      final engine = await _ready();
      final dir = a.outputDir(_base);
      final c = ReviewController(engine, outputBase: () => dir);
      job.onCancel(c.cancel);
      try {
        final files = await ReviewController.collect(a.paths());
        if (files.isEmpty) throw const AgentProblem('没有能审的视频或音频');
        await c.review(files);
        job.check();
        if (a.flag('fix') && c.fixCount > 0) await c.fix();
        job.check();
        final lines = <String>[], rows = <Map<String, Object?>>[];
        for (final i in c.items) {
          if (i.error != null) continue;
          lines.add('【${i.name}】${i.publishable ? '可以发' : ''}');
          if (i.output != null) lines.add('已修：${[for (final x in i.chosen) x.title].join('、')}');
          for (final x in i.current) {
            lines.add('- ${x.title}${x.detail.isEmpty ? '' : '：${x.detail}'}${x.fixable ? '（能自动修）' : ''}');
            for (final h in x.hits) {
              lines.add('  ${_clock(h.at)} “${h.word}”：${h.sentence}');
            }
          }
          for (final m in i.unchecked) {
            lines.add(
              '- ${switch (m) {
                ReviewCheck.sound => '声音',
                ReviewCheck.head => '开头的画面',
                ReviewCheck.tail => '结尾的画面',
              }}没查成',
            );
          }
          if (i.words == ReviewWords.failed) lines.add('- 口播没听成');
          if (a.flag('transcript') && i.lines.isNotEmpty) {
            lines.addAll(['口播：', for (final (at, text) in i.lines) '  ${_clock(at)} $text']);
          }
          rows.add({
            'file': i.path,
            'ok': i.publishable,
            'output': ?i.output,
            'issues': [
              for (final x in i.current)
                {
                  'kind': x.kind.name,
                  'title': x.title,
                  'detail': x.detail,
                  'fixable': x.fixable,
                  if (x.hits.isNotEmpty)
                    'hits': [
                      for (final h in x.hits) {'at': _round(h.at), 'word': h.word, 'sentence': h.sentence},
                    ],
                },
            ],
            if (a.flag('transcript'))
              'lines': [
                for (final (at, text) in i.lines) {'at': _round(at), 'text': text},
              ],
          });
        }
        final good = c.items.where((i) => i.publishable).length;
        final fixed = [for (final i in c.items) ?i.output];
        return AgentResult(
          '审了 ${c.items.length} 条，$good 条可以直接发'
          '${c.lookCount > 0 ? '，有 ${c.lookCount} 处要人看一眼' : ''}${fixed.isEmpty ? '' : '；修好 ${fixed.length} 条'}。',
          outputs: fixed,
          failed: [
            for (final i in c.items)
              if (i.error ?? i.fixError case final why?) (i.name, why),
          ],
          notes: [if (c.missingModel) '识别模型还没下载，口播没听。请用户打开非丨剪，在“字幕”页拖一条视频进去下载'],
          detail: lines.join('\n'),
          data: {'items': rows},
        );
      } finally {
        c.dispose();
      }
    },
  );
}

/// 识别完只按用户填的常用词表改，不再另外叫一次 AI 校对：调用的那个 AI 自己就能看全文。
class _WordsOnly extends ProofreadSettings {
  @override
  bool get aiEnabled => false;
}
