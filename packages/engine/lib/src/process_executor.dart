import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:feijian_core/feijian_core.dart' show findIccProfile, iccIsDisplayP3;
import 'package:path/path.dart' as p;

import 'binaries.dart';
import 'child_guard.dart';
import 'keyframes.dart';
import 'media_executor.dart';
import 'probe_problem.dart';
import 'progress_parser.dart';
import 'windows_args.dart';

/// 桌面端实现：用子进程运行 ffmpeg / ffprobe。
class ProcessMediaExecutor implements MediaExecutor, KeyframeReader, FrameStreamer, ImageProber {
  ProcessMediaExecutor(this.binaries);

  final FfmpegBinaries binaries;

  // Windows 上 ffmpeg 输出的文件名偶尔不是合法 UTF-8，不能因此崩溃。
  static const _utf8 = Utf8Codec(allowMalformed: true);
  static const _logTailLines = 30;

  @override
  String get description => '${binaries.source}：${binaries.ffmpeg}';

  @override
  Future<String?> version() async {
    try {
      final result = await Process.run(binaries.ffmpeg, ['-hide_banner', '-version'], stdoutEncoding: _utf8);
      if (result.exitCode != 0) return null;
      return (result.stdout as String).split('\n').first.trim();
    } on ProcessException {
      return null;
    }
  }

  /// 读取一个文件的信息最多等多久。网络盘、坏掉的外接盘上的文件可能让 ffprobe 一直读不完，
  /// 整批卡在“正在读取文件”；超时后结束 ffprobe，按读取失败处理。
  static const probeTimeout = Duration(seconds: 60);

  Future<ProcessResult> _runWithTimeout(String exe, List<String> args, Duration timeout) async {
    final process = await Process.start(exe, args);
    endWithApp(process);
    final out = process.stdout.transform(_utf8.decoder).join();
    final err = process.stderr.transform(_utf8.decoder).join();
    final code = await process.exitCode.timeout(
      timeout,
      onTimeout: () {
        process.kill(ProcessSignal.sigkill);
        throw TimeoutException('读取超时（${timeout.inSeconds} 秒）', timeout);
      },
    );
    return ProcessResult(process.pid, code, await out, await err);
  }

  @override
  Future<ProbeResult> probe(String path) async {
    final result = await _runWithTimeout(binaries.ffprobe, [
      '-v',
      'error',
      '-show_entries',
      'format=duration,start_time,bit_rate:format_tags:stream=codec_type,codec_name,width,height,r_frame_rate,duration,start_time,'
          'sample_aspect_ratio,bits_per_sample,bits_per_raw_sample,channels,sample_rate,pix_fmt,bit_rate,color_transfer:stream_disposition=attached_pic:stream_side_data=rotation:stream_tags=rotate',
      '-of',
      'json',
      path,
    ], probeTimeout);
    if (result.exitCode != 0) {
      throw ProbeFailedException(binaries.ffprobe, [path], (result.stderr as String).trim(), result.exitCode);
    }
    final json = jsonDecode(result.stdout as String) as Map<String, dynamic>;
    final streams = (json['streams'] as List? ?? const []).cast<Map<String, dynamic>>();
    // 跳过内嵌的封面图（attached_pic），它也是一条“视频流”。
    bool isCover(Map<String, dynamic> s) => (s['disposition'] as Map?)?['attached_pic'] == 1;
    final video = streams.where((s) => s['codec_type'] == 'video' && !isCover(s)).firstOrNull;
    final audio = streams.where((s) => s['codec_type'] == 'audio').firstOrNull;
    // 部分 MKV / 没写完的录制文件容器里没有总时长，改用视频流（再不行用音频流）的时长。
    final seconds = [
      (json['format'] as Map?)?['duration'],
      video?['duration'],
      audio?['duration'],
    ].map((v) => double.tryParse('${v ?? ''}')).where((v) => v != null && v > 0).firstOrNull;
    // MKV、WebM、FLV 不写每条流的时长；MP4 写了，但帧率不固定又有 B 帧时会写短。有声音、画面看着比文件短的，
    // 去看最后几帧的时间（复审 B01）。
    var picture = double.tryParse('${video?['duration'] ?? ''}');
    if (video != null && audio != null && seconds != null && (picture == null || picture < seconds - 0.5)) {
      final from = double.tryParse('${(json['format'] as Map?)?['start_time'] ?? ''}') ?? 0;
      final end = await _videoEnd(path, streams.indexOf(video), from + seconds);
      final start = double.tryParse('${video['start_time'] ?? ''}') ?? 0;
      if (end != null && end - start > (picture ?? 0)) picture = end - start;
    }
    return ProbeResult(
      duration: seconds == null ? null : Duration(microseconds: (seconds * 1e6).round()),
      hasAudio: streams.any((s) => s['codec_type'] == 'audio'),
      hasVideo: video != null,
      videoDuration: picture,
      rotation: () {
        final side = (video?['side_data_list'] as List?)?.cast<Map>().map((d) => d['rotation']).whereType<num>();
        final r = side?.firstOrNull ?? num.tryParse('${(video?['tags'] as Map?)?['rotate'] ?? ''}') ?? 0;
        return ((r.round() % 360) + 360) % 360;
      }(),
      sampleAspect: () {
        final parts = '${video?['sample_aspect_ratio'] ?? ''}'.split(':');
        final a = parts.length == 2 ? double.tryParse(parts[0]) : null,
            b = parts.length == 2 ? double.tryParse(parts[1]) : null;
        return a == null || b == null || a <= 0 || b <= 0 ? 1.0 : a / b;
      }(),
      width: video?['width'] as int?,
      height: video?['height'] as int?,
      frameRate: video?['r_frame_rate'] as String?,
      videoCodec: video?['codec_name'] as String?,
      audioCodec: audio?['codec_name'] as String?,
      pixelFormat: video?['pix_fmt'] as String?,
      colorTransfer: video?['color_transfer'] as String?,
      tags: {
        for (final MapEntry(:key, :value) in (((json['format'] as Map?)?['tags'] as Map?) ?? const {}).entries)
          '$key': '$value',
      },
      videoBitRate: () {
        int? rate(Object? v) {
          final n = int.tryParse('${v ?? ''}');
          return n == null || n <= 0 ? null : n;
        }

        final own = rate(video?['bit_rate']);
        if (own != null || video == null) return own;
        // 视频流没写码率：整个文件的减去其他流的（没写的按 0 算，结果偏大一点，用来封顶没有坏处）。
        final total = rate((json['format'] as Map?)?['bit_rate']);
        if (total == null) return null;
        final others = streams
            .where((s) => !identical(s, video) && !isCover(s))
            .fold<int>(0, (sum, s) => sum + (rate(s['bit_rate']) ?? 0));
        if (total <= others) return null;
        // 文件的码率是按整个文件的时长摊的：画面比文件短（音轨拖得很长）时按画面自己的时长还原，免得估低了把画面压糊。
        final all = double.tryParse('${(json['format'] as Map?)?['duration'] ?? ''}');
        final shown = picture;
        final stretch = all != null && shown != null && shown > 0 && all > shown ? all / shown : 1.0;
        return ((total - others) * stretch).round();
      }(),
      audioChannels: int.tryParse('${audio?['channels'] ?? ''}'),
      audioSampleRate: int.tryParse('${audio?['sample_rate'] ?? ''}'),
      audioBits: () {
        final bits = [
          audio?['bits_per_raw_sample'],
          audio?['bits_per_sample'],
        ].map((v) => int.tryParse('${v ?? ''}')).where((v) => v != null && v > 0);
        return bits.firstOrNull;
      }(),
      videoStartOffset: () {
        final v = double.tryParse('${video?['start_time'] ?? ''}');
        final f = double.tryParse('${(json['format'] as Map?)?['start_time'] ?? ''}');
        return v == null || f == null ? 0.0 : v - f;
      }(),
    );
  }

  /// 画面最后一帧结束的时间（和流的 start_time 同一个时间轴）。先跳到文件末尾前面最近的关键帧，只读那一小段；
  /// 没有索引、跳不过去（FLV）时把所有包的时间读一遍，不解码。读不出来返回 null。
  Future<double?> _videoEnd(String path, int stream, double fileEnd) async {
    for (final from in [fileEnd, null]) {
      try {
        final r = await _runWithTimeout(binaries.ffprobe, [
          '-v',
          'error',
          '-select_streams',
          '$stream',
          if (from != null) ...['-read_intervals', '$from%'],
          '-show_entries',
          'packet=pts_time,duration_time',
          '-of',
          'csv=p=0',
          path,
        ], probeTimeout);
        double? end;
        for (final line in const LineSplitter().convert(r.stdout as String)) {
          final v = line.split(',');
          final pts = double.tryParse(v.first);
          if (pts == null) continue;
          final t = pts + (v.length > 1 ? double.tryParse(v[1]) ?? 0 : 0);
          if (end == null || t > end) end = t;
        }
        if (end != null) return end;
      } catch (_) {
        // 读不出来就换下一种办法。
      }
    }
    return null;
  }

  /// 读图片的尺寸、有没有透明、是不是切块存的（HEIC / AVIF）、是不是 Display P3。
  @override
  Future<PictureInfo> probeImage(String path) async {
    final result = await _runWithTimeout(binaries.ffprobe, [
      '-v',
      'error',
      '-show_entries',
      'stream=index,codec_type,width,height,pix_fmt,color_primaries:stream_group=index,type',
      '-show_stream_groups',
      '-of',
      'json',
      path,
    ], probeTimeout);
    if (result.exitCode != 0) {
      throw ProbeFailedException(binaries.ffprobe, [path], (result.stderr as String).trim(), result.exitCode);
    }
    final json = jsonDecode(result.stdout as String) as Map<String, dynamic>;
    final streams = (json['streams'] as List? ?? const [])
        .cast<Map<String, dynamic>>()
        .where((s) => s['codec_type'] == 'video' && (s['width'] as int? ?? 0) > 0 && (s['height'] as int? ?? 0) > 0)
        .toList();
    if (streams.isEmpty) throw ProcessException(binaries.ffprobe, [path], '文件里没有画面');
    int area(int w, int h) => w * h;
    // 切块存的大图：文件里还可能有缩略图、景深图等别的图，取面积最大的那一组。
    ({int index, int width, int height, Map<String, dynamic>? tile})? grid;
    for (final g in (json['stream_groups'] as List? ?? const []).cast<Map<String, dynamic>>()) {
      if (g['type'] != 'Tile Grid') continue;
      final c = (g['components'] as List?)?.cast<Map<String, dynamic>>().firstOrNull;
      final w = c?['width'], h = c?['height'], index = g['index'];
      if (w is! int || h is! int || index is! int) continue;
      if (grid != null && area(grid.width, grid.height) >= area(w, h)) continue;
      final first = ((c?['subcomponents'] as List?)?.cast<Map>().firstOrNull)?['stream_index'];
      grid = (index: index, width: w, height: h, tile: streams.where((s) => s['index'] == first).firstOrNull);
    }
    final biggest = streams.reduce(
      (a, b) => area(a['width'] as int, a['height'] as int) >= area(b['width'] as int, b['height'] as int) ? a : b,
    );
    final useGrid =
        grid != null && area(grid.width, grid.height) >= area(biggest['width'] as int, biggest['height'] as int);
    final stream = useGrid ? (grid.tile ?? biggest) : biggest;
    final pix = '${stream['pix_fmt'] ?? ''}';
    final alphaChannel =
        pix.startsWith('yuva') ||
        pix.startsWith('gbrap') ||
        const ['rgba', 'argb', 'bgra', 'abgr', 'ya8', 'ya16'].any(pix.contains) ||
        pix == 'pal8';
    return PictureInfo(
      width: useGrid ? grid.width : biggest['width'] as int,
      height: useGrid ? grid.height : biggest['height'] as int,
      tileGrid: useGrid ? grid.index : null,
      // 能存透明不等于真有透明：Mac 截图、很多 PNG 带透明通道但每个点都是实心的，要按“真有透明的点”算，
      // 不然“转成 JPG”会把它们当成透明图存成 PNG。切块存的大图（HEIC）不细查。
      hasAlpha: alphaChannel && (useGrid || await _hasTransparentPixel(path, stream['index'] as int?)),
      displayP3: stream['color_primaries'] == 'smpte432' || await _hasDisplayP3Profile(path),
    );
  }

  /// 图片里有没有不是完全不透明的点：取出透明度，看最小值是不是 255。读不出来时当作有透明（宁可多留透明）。
  Future<bool> _hasTransparentPixel(String path, int? streamIndex) async {
    try {
      final result = await _runWithTimeout(binaries.ffmpeg, [
        '-hide_banner',
        '-i',
        path,
        '-map',
        '0:${streamIndex ?? 'v:0'}',
        '-vf',
        'format=rgba,alphaextract,signalstats,metadata=mode=print:key=lavfi.signalstats.YMIN',
        '-frames:v',
        '1',
        '-f',
        'null',
        '-',
      ], probeTimeout);
      final m = RegExp(r'YMIN=(\d+)').firstMatch('${result.stderr}');
      return m == null || int.parse(m.group(1)!) < 255;
    } catch (_) {
      return true;
    }
  }

  /// 文件里内嵌的色彩配置是不是 Display P3（只读开头 1MB，配置都在文件前部）。
  Future<bool> _hasDisplayP3Profile(String path) async {
    try {
      final file = await File(path).open();
      try {
        final head = await file.read(1 << 20);
        final icc = findIccProfile(head, inflate: (z) => Uint8List.fromList(zlib.decode(z)));
        return icc != null && iccIsDisplayP3(icc);
      } finally {
        await file.close();
      }
    } catch (_) {
      return false;
    }
  }

  @override
  Future<Keyframes> keyframes(String path) async {
    final result = await runWithApp(
      binaries.ffprobe,
      keyframeProbeArgs(path),
      stdoutEncoding: _utf8,
      stderrEncoding: _utf8,
    );
    if (result.exitCode != 0) {
      throw ProcessException(binaries.ffprobe, [path], (result.stderr as String).trim(), result.exitCode);
    }
    return parseKeyframes(const LineSplitter().convert(result.stdout as String));
  }

  @override
  Future<RunResult> run(
    List<String> args, {
    Duration? totalDuration,
    void Function(double progress)? onProgress,
    void Function(String line)? onLog,
    CancelToken? cancel,
  }) async {
    if (cancel?.isCancelled ?? false) {
      return const RunResult(exitCode: -1, cancelled: true, log: '');
    }
    final fixed = aacHangs() ? avoidAacHang(args) : args;
    // Windows 一条命令最多三万来字；macOS 大一些（1 MB），去停顿的段数很多（两小时的录音）时也会超（5.54.6）。
    final filter = oversizedFilterIndex(fixed, limit: Platform.isWindows ? kWindowsCommandLimit : 200000);
    if (filter == null) return _run(fixed, totalDuration, onProgress, onLog, cancel);
    // 滤镜太长，一条命令放不下：写进临时文件让 ffmpeg 自己读。
    final temp = await Directory.systemTemp.createTemp('feijian_filter_');
    try {
      final script = p.join(temp.path, 'filter.txt');
      await File(script).writeAsString(fixed[filter]);
      fixed
        ..[filter - 1] = '-/filter_complex'
        ..[filter] = script;
      return await _run(fixed, totalDuration, onProgress, onLog, cancel);
    } finally {
      try {
        await temp.delete(recursive: true);
      } on FileSystemException {
        // 临时文件删不掉不影响结果。
      }
    }
  }

  Future<RunResult> _run(
    List<String> args,
    Duration? totalDuration,
    void Function(double progress)? onProgress,
    void Function(String line)? onLog,
    CancelToken? cancel,
  ) async {
    if (cancel?.isCancelled ?? false) {
      return const RunResult(exitCode: -1, cancelled: true, log: '');
    }
    final process = await Process.start(binaries.ffmpeg, [
      '-hide_banner',
      '-nostdin',
      '-nostats',
      '-progress',
      'pipe:1',
      ...args,
    ]);
    endWithApp(process);

    var cancelled = false;
    cancel?.onCancel(() {
      cancelled = true;
      process.kill();
    });

    final parser = ProgressParser(totalDuration: totalDuration);
    final stdoutDone = process.stdout.transform(_utf8.decoder).transform(const LineSplitter()).forEach((line) {
      final progress = parser.addLine(line);
      if (progress != null) onProgress?.call(progress);
    });

    // stderr 必须持续读走，否则管道写满后 ffmpeg 会卡住。
    final tail = <String>[];
    final stderrDone = process.stderr.transform(_utf8.decoder).transform(const LineSplitter()).forEach((line) {
      onLog?.call(line);
      tail.add(line);
      if (tail.length > _logTailLines) tail.removeAt(0);
    });

    final exitCode = await process.exitCode;
    await Future.wait([stdoutDone, stderrDone]);
    return RunResult(exitCode: exitCode, cancelled: cancelled, log: tail.join('\n'));
  }

  @override
  Future<RunResult> streamFrames(
    List<String> args, {
    required int frameBytes,
    required void Function(Uint8List frame) onFrame,
    CancelToken? cancel,
  }) async {
    if (cancel?.isCancelled ?? false) {
      return const RunResult(exitCode: -1, cancelled: true, log: '');
    }
    final process = await Process.start(binaries.ffmpeg, [
      '-hide_banner',
      '-nostdin',
      '-nostats',
      '-loglevel',
      'error',
      ...args,
      '-f',
      'rawvideo',
      'pipe:1',
    ]);
    endWithApp(process);
    var cancelled = false;
    cancel?.onCancel(() {
      cancelled = true;
      process.kill();
    });

    final frame = Uint8List(frameBytes);
    var filled = 0;
    final stdoutDone = process.stdout.forEach((chunk) {
      var offset = 0;
      while (offset < chunk.length) {
        final n = (frameBytes - filled).clamp(0, chunk.length - offset);
        frame.setRange(filled, filled + n, chunk, offset);
        filled += n;
        offset += n;
        if (filled == frameBytes) {
          onFrame(frame);
          filled = 0;
        }
      }
    });
    final tail = <String>[];
    final stderrDone = process.stderr.transform(_utf8.decoder).transform(const LineSplitter()).forEach((line) {
      tail.add(line);
      if (tail.length > _logTailLines) tail.removeAt(0);
    });
    final exitCode = await process.exitCode;
    await Future.wait([stdoutDone, stderrDone]);
    return RunResult(exitCode: exitCode, cancelled: cancelled, log: tail.join('\n'));
  }
}
