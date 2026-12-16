import 'dart:async';
import 'dart:io';

import 'package:feijian_core/feijian_core.dart';
import 'package:feijian_engine/feijian_engine.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../../services/app_progress.dart';
import '../../services/batch_watch.dart';
import '../../services/desktop_paths.dart';
import '../../services/engine_service.dart';
import '../../services/sound/denoiser.dart';
import '../../services/sound/separator.dart';
import '../../services/sound/sound_models.dart';

/// 拖进来的一个视频或音频，和读出来的信息。
class SoundItem {
  const SoundItem(this.path, this.probe);
  final String path;
  final ProbeResult probe;

  bool get isVideo => isVideoFile(path);
}

/// 拖入后的检查结果：能处理的，和“跳过了哪些”之类的提示。
typedef SoundDrop = ({List<SoundItem> items, List<String> notes});

/// 一批处理完的结果。
class SoundResult {
  const SoundResult({
    required this.action,
    required this.outputs,
    required this.errors,
    this.folder,
    this.cancelled = false,
    this.silent = 0,
    this.untouched = 0,
    this.keep = SeparateKeep.both,
  });

  final SoundAction action;

  /// 人声分离留了哪一份。
  final SeparateKeep keep;
  final List<String> outputs;

  /// 失败的文件和原因。
  final List<(String, String)> errors;

  /// 新建的输出文件夹；只有一个文件、直接放桌面时为 null。
  final String? folder;

  /// 中途点了停止（已经做完的留着）。
  final bool cancelled;

  /// 音量统一时完全没声音、没法调的个数。
  final int silent;

  /// 音量统一时本来就够标准、没动的个数（多个文件时原样放进了输出文件夹，算在 [outputs] 里）。
  final int untouched;
}

/// 觅音里“音量统一”“降噪”“人声分离”的流程。
///
/// 这几件事都不是一条 FFmpeg 命令能做完的（音量要先量再调，降噪、人声分离要解出来交给模型再存回去），所以不走任务队列，
/// 一个一个做，进度直接报给顶部进度条；一次只做一批，[busy] 期间可以 [cancel]。命令和文件名规则在 feijian_core 里。
class SoundController extends ChangeNotifier {
  SoundController(
    this.engine, {
    String Function()? outputBase,
    DateTime Function()? now,
    this.workDir,
    PcmDenoiser Function()? denoiser,
    PcmSeparator Function()? separator,
  }) : _outputBase = outputBase ?? DesktopPaths.desktop,
       _now = now ?? DateTime.now,
       _denoiser = denoiser ?? (() => SherpaDenoiser(model: SoundModels.instance.denoiseModel)),
       _separator = separator ?? (() => SherpaSeparator(model: SoundModels.instance.separateModel));

  final EngineService engine;
  final String Function() _outputBase;
  final DateTime Function() _now;
  final PcmDenoiser Function() _denoiser;
  final PcmSeparator Function() _separator;

  /// 降噪、人声分离时放中间文件的地方，默认系统临时目录。
  final Directory? workDir;

  bool _disposed = false;
  bool _inspecting = false;
  bool _busy = false;
  String _busyText = '';
  CancelToken? _cancel;

  /// 正在读拖进来的文件。
  bool get inspecting => _inspecting;

  /// 正在处理一批。
  bool get busy => _busy;

  /// 正在做什么，盖在海报上显示。
  String get busyText => _busyText;

  /// 停止：正在做的这个文件丢掉，已经做完的留着。
  void cancel() => _cancel?.cancel();

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  /// 展开文件夹，挑出视频和音频，读出时长、声道；没有声音的、读不了的跳过并提示。
  Future<SoundDrop> inspect(List<String> paths) async {
    final exec = engine.executor;
    if (exec == null || _inspecting) return (items: const <SoundItem>[], notes: const <String>[]);
    _inspecting = true;
    _notify();
    try {
      final skippedDirs = <String>[];
      final files = await collectFiles(paths, skipped: skippedDirs);
      final notes = <String>[if (skippedDirs.isNotEmpty) _some('无法读取的文件夹，已跳过', skippedDirs)];
      final candidates = files.where(isSoundFile).toList();
      if (candidates.isEmpty) return (items: const <SoundItem>[], notes: [...notes, '没有找到视频或音频']);
      if (candidates.length != files.length) {
        notes.add('共 ${files.length} 个文件，其中 ${candidates.length} 个是视频或音频，其余已忽略');
      }
      final probes = List<ProbeResult?>.filled(candidates.length, null);
      var next = 0;
      Future<void> worker() async {
        while (next < candidates.length && !_disposed) {
          final i = next++;
          try {
            probes[i] = await exec.probe(candidates[i]);
          } catch (_) {}
        }
      }

      await Future.wait(List.generate(4, (_) => worker()));
      final items = <SoundItem>[];
      final silent = <String>[], bad = <String>[];
      for (final (i, file) in candidates.indexed) {
        final probe = probes[i];
        if (probe == null) {
          bad.add(p.basename(file));
        } else if (!probe.hasAudio) {
          silent.add(p.basename(file));
        } else {
          items.add(SoundItem(file, probe));
        }
      }
      if (silent.isNotEmpty) notes.add(_some('没有声音，已跳过', silent));
      if (bad.isNotEmpty) notes.add(_some('无法读取（文件可能已损坏），已跳过', bad));
      return (items: items, notes: notes);
    } finally {
      _inspecting = false;
      _notify();
    }
  }

  static String _some(String reason, List<String> names) {
    final shown = names.take(3).map(p.basename).join('、');
    return '$reason：$shown${names.length > 3 ? ' 等 ${names.length} 个' : ''}';
  }

  /// 开始处理（[action] 是音量统一、降噪或人声分离）。做完（或停止）才返回；一开始就做不了时返回原因，不调 [onDone]。
  /// 人声分离时 [keep] 说留哪一份（5.33.0）。
  Future<String?> run(
    List<SoundItem> items,
    SoundAction action, {
    required void Function(SoundResult) onDone,
    SeparateKeep keep = SeparateKeep.both,
  }) async {
    assert(action != SoundAction.extract);
    if (_busy) return '上一批还在处理，请稍等';
    final exec = engine.executor;
    if (exec == null) return engine.unavailableReason ?? 'FFmpeg 不可用';
    if (items.isEmpty) return '没有可处理的文件';
    final base = _outputBase();
    final single = items.length == 1;
    final String folder;
    try {
      folder = single
          ? base
          : await createUniqueFolder(p.join(base, timestampedFolderName(miyinBatchFolderPrefix, _now())));
    } on FileSystemException catch (e) {
      return '无法创建输出文件夹：${e.path ?? ''}\n${e.osError?.message ?? e.message}';
    }
    final what = switch (action) {
      SoundAction.denoise => '正在降噪',
      SoundAction.separate => '正在分离人声',
      _ => '正在统一音量',
    };
    final cancel = _start('$what…');
    final reserved = <String>{};
    final queueTaken = outputTaken(engine.queue);
    bool taken(String c) => reserved.contains(p.normalize(c).toLowerCase()) || queueTaken(c);

    // 进度按时长算：长的文件占的份额大。
    double seconds(SoundItem f) => (f.probe.duration?.inMilliseconds ?? 0) / 1000 + 1;
    final total = items.fold(0.0, (sum, f) => sum + seconds(f));
    var before = 0.0;
    final outputs = <String>[];
    final errors = <(String, String)>[];
    var silent = 0, untouched = 0;
    try {
      for (final (i, item) in items.indexed) {
        if (cancel.isCancelled || _disposed) break;
        final name = p.basename(item.path);
        final label = single ? what : '$what ${i + 1}/${items.length}';
        void report(double part) {
          if (cancel.isCancelled || _disposed) return;
          AppProgress.set(((before + seconds(item) * part.clamp(0, 1)) * 100 / total).floor().clamp(0, 99), label);
        }

        report(0);
        final format = soundOutputFor(item.path, bits: item.probe.audioBits);
        String plan(String extension) {
          final out = soundOutputPath(item.path, folder, action: action, extension: extension, taken: taken);
          reserved.add(p.normalize(out).toLowerCase());
          return out;
        }

        try {
          final String? out;
          if (action == SoundAction.separate) {
            final paths = separateOutputPaths(item.path, folder, taken: taken, keep: keep);
            final kept = [if (keep.vocalsKept) paths.vocals, if (keep.musicKept) paths.music];
            reserved.addAll(kept.map((c) => p.normalize(c).toLowerCase()));
            outputs.addAll(await _separate(exec, item, paths, keep, report, cancel));
            out = null;
          } else if (action == SoundAction.denoise) {
            out = await _denoise(exec, item, format, plan, report, cancel);
          } else {
            final r = await _loudness(exec, item, format, plan, report, cancel, copyUntouched: !single);
            out = r.output;
            if (r.silent) silent++;
            if (r.untouched) untouched++;
          }
          if (out != null) outputs.add(out);
        } on _Failed catch (e) {
          errors.add((name, e.message));
        } on SoundCancelled {
          // 下一轮循环开头会停。
        } on SoundException catch (e) {
          errors.add((name, e.message));
        } on FileSystemException catch (e) {
          // 写不进去（磁盘满、没权限）：后面的也一样，不再继续。
          errors.add((name, '写不了文件：${e.osError?.message ?? e.message}'));
          break;
        } catch (e) {
          errors.add((name, '$e'));
        }
        before += seconds(item);
      }
    } finally {
      _finish(outputs.length);
    }
    if (!single && outputs.isEmpty) await removeIfEmpty(folder);
    if (_disposed) return null;
    onDone(
      SoundResult(
        action: action,
        outputs: outputs,
        errors: errors,
        folder: single || outputs.isEmpty ? null : folder,
        cancelled: cancel.isCancelled,
        silent: silent,
        untouched: untouched,
        keep: keep,
      ),
    );
    return null;
  }

  /// 音量统一：先量一遍，再按量出来的数整体调。
  Future<({String? output, bool silent, bool untouched})> _loudness(
    MediaExecutor exec,
    SoundItem item,
    SoundOutput format,
    String Function(String extension) plan,
    void Function(double) report,
    CancelToken cancel, {
    required bool copyUntouched,
  }) async {
    final duration = item.probe.duration;
    final log = StringBuffer();
    final measured = await exec.run(
      loudnessMeasureArgs(item.path),
      totalDuration: duration,
      onProgress: (v) => report(v * 0.45),
      onLog: (line) => log.writeln(line),
      cancel: cancel,
    );
    if (measured.cancelled) throw const SoundCancelled();
    final stats = parseLoudness('$log\n${measured.log}');
    if (!measured.ok || stats == null) throw const _Failed('量不出音量（文件可能已损坏）');
    if (stats.silent) return (output: null, silent: true, untouched: false);
    if (stats.alreadyThere) {
      // 本来就够标准：只有一个文件时不用出成品；一批里的原样放进输出文件夹，成品是完整的一套。
      if (!copyUntouched) return (output: null, silent: false, untouched: true);
      final out = await writeOutput(plan(p.extension(item.path)), (temp) => File(item.path).copy(temp));
      return (output: out, silent: false, untouched: true);
    }
    final out = await writeOutput(plan(format.extension), (temp) async {
      final applied = await exec.run(
        loudnessApplyArgs(
          input: item.path,
          output: temp,
          stats: stats,
          format: format,
          sampleRate: item.probe.audioSampleRate,
        ),
        totalDuration: duration,
        onProgress: (v) => report(0.45 + v * 0.55),
        cancel: cancel,
      );
      if (applied.cancelled) throw const SoundCancelled();
      if (!applied.ok) throw _Failed(_lastLine(applied.log));
    });
    return (output: out, silent: false, untouched: false);
  }

  /// 降噪：把声音解成原始数据 → 交给模型 → 存回去（视频的画面原样搬）。
  Future<String?> _denoise(
    MediaExecutor exec,
    SoundItem item,
    SoundOutput format,
    String Function(String extension) plan,
    void Function(double) report,
    CancelToken cancel,
  ) async {
    final work = workDir ?? Directory.systemTemp;
    await work.create(recursive: true);
    final temp = await work.createTemp('feijian_sound_');
    try {
      final channels = denoiseChannels(item.probe.audioChannels);
      final raw = p.join(temp.path, 'in.f32'), clean = p.join(temp.path, 'out.f32');
      final decoded = await exec.run(
        denoiseDecodeArgs(input: item.path, output: raw, channels: channels),
        totalDuration: item.probe.duration,
        onProgress: (v) => report(v * 0.05),
        cancel: cancel,
      );
      if (decoded.cancelled) throw const SoundCancelled();
      if (!decoded.ok) throw _Failed(_lastLine(decoded.log));
      await _denoiser().denoise(
        input: raw,
        output: clean,
        channels: channels,
        onProgress: (v) => report(0.05 + v * 0.85),
        isCancelled: () => cancel.isCancelled || _disposed,
      );
      await deleteQuietly(raw);
      return await writeOutput(plan(format.extension), (temp) async {
        final encoded = await exec.run(
          denoiseEncodeArgs(source: item.path, pcm: clean, output: temp, channels: channels, format: format),
          totalDuration: item.probe.duration,
          onProgress: (v) => report(0.9 + v * 0.1),
          cancel: cancel,
        );
        if (encoded.cancelled) throw const SoundCancelled();
        if (!encoded.ok) throw _Failed(_lastLine(encoded.log));
      });
    } finally {
      try {
        await temp.delete(recursive: true);
      } on FileSystemException {
        // 临时文件删不掉不影响结果。
      }
    }
  }

  /// 人声分离：把声音解成原始数据 → 交给模型分成两条 → 各存一个 WAV。两个都存好才算成，否则都不留。
  /// 时间几乎都花在模型上（解码、存盘比它快几十倍），进度也按这个比例分。
  Future<List<String>> _separate(
    MediaExecutor exec,
    SoundItem item,
    ({String vocals, String music}) paths,
    SeparateKeep keep,
    void Function(double) report,
    CancelToken cancel,
  ) async {
    final work = workDir ?? Directory.systemTemp;
    await work.create(recursive: true);
    final temp = await work.createTemp('feijian_sound_');
    final made = MadeFiles();
    var ok = false;
    try {
      final raw = p.join(temp.path, 'in.f32');
      final vocals = p.join(temp.path, 'vocals.f32'), music = p.join(temp.path, 'music.f32');
      final decoded = await exec.run(
        separateDecodeArgs(input: item.path, output: raw),
        totalDuration: item.probe.duration,
        onProgress: (v) => report(v * 0.02),
        cancel: cancel,
      );
      if (decoded.cancelled) throw const SoundCancelled();
      if (!decoded.ok) throw _Failed(_lastLine(decoded.log));
      await _separator().separate(
        input: raw,
        vocals: vocals,
        music: music,
        onProgress: (v) => report(0.02 + v * 0.94),
        isCancelled: () => cancel.isCancelled || _disposed,
      );
      await deleteQuietly(raw);
      final saved = <String>[];
      final encode = [if (keep.vocalsKept) (vocals, paths.vocals), if (keep.musicKept) (music, paths.music)];
      for (final (i, (pcm, out)) in encode.indexed) {
        final to = await writeOutput(out, (temp) async {
          final encoded = await exec.run(
            separateEncodeArgs(pcm: pcm, output: temp),
            totalDuration: item.probe.duration,
            onProgress: (v) => report(0.96 + (i + v) * 0.04 / encode.length),
            cancel: cancel,
          );
          if (encoded.cancelled) throw const SoundCancelled();
          if (!encoded.ok) throw _Failed(_lastLine(encoded.log));
        });
        made.add(to);
        saved.add(to);
      }
      ok = true;
      return saved;
    } finally {
      if (!ok) await made.deleteAll();
      try {
        await temp.delete(recursive: true);
      } on FileSystemException {
        // 临时文件删不掉不影响结果。
      }
    }
  }

  static String _lastLine(String log) {
    final lines = log.trim().split('\n').where((l) => l.trim().isNotEmpty);
    return lines.isEmpty ? '处理失败' : lines.last.trim();
  }

  CancelToken _start(String text) {
    _busy = true;
    _busyText = text;
    _notify();
    return _cancel = CancelToken();
  }

  void _finish(int made) {
    final stopped = _cancel?.isCancelled ?? false;
    _busy = false;
    _cancel = null;
    if (!_disposed) {
      if (stopped) {
        AppProgress.stopped(made: made);
      } else if (made > 0) {
        AppProgress.set(100, '已完成');
      } else {
        AppProgress.reset();
      }
    }
    _notify();
  }

  @override
  void dispose() {
    _disposed = true;
    _cancel?.cancel();
    super.dispose();
  }
}

class _Failed implements Exception {
  const _Failed(this.message);
  final String message;
}
