import 'dart:math' as math;

import 'filter.dart';

/// 补录接进成片（5.53.0）：成片是一段段拼起来的，原片段用原来的声音和画面，补录段用新录的声音。
///
/// 补录段的画面：替换一句时，把原来那句的画面快放或慢放到和新录的一样长；中间插一句时，画面停在前一帧。

/// 一处补录。[end] <= [start] 是插入。[seconds] 是新录的多长。
class PatchSpan {
  const PatchSpan({required this.start, required this.end, required this.seconds});

  final double start;
  final double end;
  final double seconds;

  bool get insert => end <= start;
}

/// 成片里的一段。
sealed class CutPiece {
  const CutPiece();

  /// 在成片里多长。
  double get seconds;
}

/// 原片的 [start]～[end]。
class SourcePiece extends CutPiece {
  const SourcePiece(this.start, this.end);

  final double start;
  final double end;

  @override
  double get seconds => end - start;
}

/// 第 [patch] 处补录（[PatchSpan] 列表里的下标）。画面用原片 [from]～[to]；[to] <= [from] 时停在 [from] 之前那一帧。
class PatchPiece extends CutPiece {
  const PatchPiece(this.patch, this.seconds, this.from, this.to);

  final int patch;
  @override
  final double seconds;
  final double from;
  final double to;

  bool get still => to <= from;
}

/// 切口往两边找最安静的地方，最远这么多秒；往说话那边最多 [_patchInto] 秒。识别给的起止时间有几十到一百毫秒误差。
const double _patchReach = 0.25;
const double _patchInto = 0.04;

/// 重录 [start]～[end] 那一句时从哪里切开：放在前后停顿里最安静的一帧，不碰前一句（到 [before] 结束）和后一句（从 [after] 开始）。
({double start, double end}) patchCut(
  List<double> rms, {
  required double start,
  required double end,
  required double before,
  required double after,
  int sampleRate = kFilterSampleRate,
}) {
  final hop = filterHopLength(sampleRate) / sampleRate;
  // 停顿归两边各一半：挨着的两句都重录时，切口不会交叉。
  final lo = math.max(start - _patchReach, (math.min(before, start) + start) / 2);
  final hi = math.min(end + _patchReach, (math.max(after, end) + end) / 2);
  final a = quietestFrame(rms, hop, lo, start + _patchInto, start);
  final b = quietestFrame(rms, hop, end - _patchInto, hi, end);
  return b - a < 0.1 ? (start: start, end: end) : (start: math.max(0, a), end: b);
}

/// 在 [at] 插一句时从哪里切开：附近 0.2 秒里最安静的一帧，不切在字中间。
double insertCut(List<double> rms, double at, {int sampleRate = kFilterSampleRate}) {
  final hop = filterHopLength(sampleRate) / sampleRate;
  return quietestFrame(rms, hop, math.max(0, at - 0.2), at + 0.2, at);
}

/// 把补录放进要留下的 [segments]（按时间排好），得到成片的每一段。
///
/// 重录的那句从原片里拿掉，新录的放在原位；插入点在一段中间时从那里切开。重录和去口误、去停顿碰到一起时补录优先。
/// 切剩下的碎片（不到 0.12 秒）是切口边上的空白，不留。
List<CutPiece> patchedPieces(List<VoiceSegment> segments, List<PatchSpan> patches, {required double duration}) {
  const sliver = 0.12;
  final order = [for (var i = 0; i < patches.length; i++) i];
  final replaced = [
    for (final s in patches)
      if (!s.insert) s,
  ];
  // 插入点落在重录的那句里面：挪到离得近的那一头。
  double place(PatchSpan s) {
    if (!s.insert) return s.start;
    for (final r in replaced) {
      if (s.start > r.start && s.start < r.end) return s.start - r.start < r.end - s.start ? r.start : r.end;
    }
    return s.start;
  }

  order.sort((a, b) {
    final d = place(patches[a]).compareTo(place(patches[b]));
    if (d != 0) return d;
    // 同一处：先插的在前，重录的在后。
    if (patches[a].insert != patches[b].insert) return patches[a].insert ? -1 : 1;
    return a.compareTo(b);
  });

  var kept = [
    for (final (s, e) in segments)
      if (math.min(e, duration) - math.max(0.0, s) >= 0.03) (math.max(0.0, s), math.min(e, duration)),
  ];
  for (final s in patches) {
    final (from, to) = s.insert ? (place(s), place(s)) : (s.start, s.end);
    kept = [
      for (final (a, b) in kept)
        if (b <= from || a >= to) (a, b) else ...[if (from - a >= sliver) (a, from), if (b - to >= sliver) (to, b)],
    ];
  }

  final out = <CutPiece>[];
  var next = 0;
  for (final i in order) {
    final s = patches[i], at = place(s);
    while (next < kept.length && kept[next].$1 < at) {
      out.add(SourcePiece(kept[next].$1, kept[next].$2));
      next++;
    }
    if (s.insert) {
      // 停在刚放完的那一帧：前一段收尾的地方；插在最前面时用后一段开头那一帧。
      final still = switch (out.lastOrNull) {
        SourcePiece(:final end) => end,
        PatchPiece(:final from, :final to) => math.max(from, to),
        null => next < kept.length ? kept[next].$1 : at,
      };
      out.add(PatchPiece(i, s.seconds, still, still));
    } else {
      out.add(PatchPiece(i, s.seconds, math.max(0, s.start), math.min(duration, s.end)));
    }
  }
  for (final (a, b) in kept.skip(next)) {
    out.add(SourcePiece(a, b));
  }
  return out;
}

/// 两段原片之间留的间隔：中间真的剪掉了东西才留；挨着补录的、原本就连着的不留。
double _gapAfter(List<CutPiece> pieces, int i, double gapKeep) {
  if (i + 1 >= pieces.length) return 0;
  final a = pieces[i], b = pieces[i + 1];
  return a is SourcePiece && b is SourcePiece && b.start - a.end > 0.001 ? gapKeep : 0;
}

/// 成片多长。[mode] 为 null 是“只换补录”，停顿不动。
double estimatePieces(List<CutPiece> pieces, FilterMode? mode) {
  var total = 0.0;
  for (final (i, x) in pieces.indexed) {
    total += x.seconds + _gapAfter(pieces, i, mode?.gapKeep ?? 0);
  }
  return total;
}

/// 有补录时的滤镜。第 0 个输入是原片，第 `1 + patch` 个是补录的 WAV。其余规则和 [buildFilterComplex] 一样。
///
/// [channels] 是原片音轨的声道数：单声道的整条按单声道拼，多声道的并成双声道。FFmpeg 自己把单声道变成双声道时会小 3 dB，
/// 补录单独变、原片不变的话，两边就不一样响了。
String? buildPatchedFilterComplex(
  List<CutPiece> pieces,
  FilterMode? mode, {
  required bool video,
  required int channels,
  int sampleRate = 48000,
  double frameRate = 30,
  double videoTailPad = 0,
}) {
  if (pieces.isEmpty) return null;
  final fps = frameRate.isFinite && frameRate >= 1 && frameRate <= 120 ? math.min(frameRate, 60.0) : 30.0;
  final fpsText = fps == fps.roundToDouble() ? fps.toStringAsFixed(0) : fps.toStringAsFixed(6);
  final n = pieces.length;
  final mono = channels == 1;
  final layout = mono ? 'mono' : 'stereo';
  final shape = 'aresample=$sampleRate,aformat=sample_fmts=fltp:channel_layouts=$layout';
  final sources = [
    for (final (i, x) in pieces.indexed)
      if (x is SourcePiece) i,
  ];
  String t(double v) => v.toStringAsFixed(6);
  final parts = <String>[];
  // 画面、声音晚开始的，前面补上（画面补第一帧、声音补静音），和找停顿时的时间轴一样从 0 算：
  // 不补的话，第一段会被 setpts 挪到 0，开头这一段音画错开（5.54.6）。
  if (video) {
    final tail = videoTailPad > 0 ? ',tpad=stop_mode=clone:stop_duration=${t(videoTailPad)}' : '';
    parts.add('[0:V:0]fps=$fpsText:start_time=0$tail,split=$n${[for (var i = 0; i < n; i++) '[vs$i]'].join()}');
  }
  if (sources.isNotEmpty) {
    parts.add(
      '[0:a:0]aresample=async=1:first_pts=0,$shape,asplit=${sources.length}${[for (final i in sources) '[as$i]'].join()}',
    );
  }
  for (final (i, x) in pieces.indexed) {
    final length = math.max(0.001, x.seconds);
    final pad = _gapAfter(pieces, i, mode?.gapKeep ?? 0);
    final vpad = pad > 0 ? ',tpad=stop_mode=clone:stop_duration=${t(pad)}' : '';
    final apad = pad > 0 ? ',apad=pad_dur=${t(pad)}' : '';
    switch (x) {
      case SourcePiece(:final start, :final end):
        if (video) parts.add('[vs$i]trim=start=${t(start)}:end=${t(end)},setpts=PTS-STARTPTS$vpad[v$i]');
        final fade = math.min((mode?.fadeMs ?? 6) / 1000.0, math.max(0.001, length / 2));
        parts.add(
          '[as$i]atrim=start=${t(start)}:end=${t(end)},asetpts=PTS-STARTPTS,'
          'afade=t=in:st=0:d=${fade.toStringAsFixed(4)},'
          'afade=t=out:st=${t(math.max(0, length - fade))}:d=${fade.toStringAsFixed(4)}$apad[a$i]',
        );
      case PatchPiece(:final patch, :final from, :final to, :final still):
        if (video) {
          // 先多补几帧再按长度裁：快慢放、单帧算出来差一帧时不会露出空当。
          final hold = ',tpad=stop_mode=clone:stop_duration=${t(length + 0.2)},trim=duration=${t(length)}';
          if (still) {
            // 窗口留两帧宽，一定框得住一帧：取它最后一帧。贴着片头时取第一帧，和接着放的对得上（5.54.6，原来取成第二帧，会倒跳一下）。
            final head = from - 2.05 / fps <= 0;
            final s = math.max(0.0, from - 2.05 / fps);
            parts.add(
              '[vs$i]trim=start=${t(s)}:end=${t(s + 2.05 / fps)},setpts=PTS-STARTPTS,'
              '${head ? '' : 'reverse,'}trim=end_frame=1,setpts=PTS-STARTPTS,fps=$fpsText$hold,setpts=PTS-STARTPTS[v$i]',
            );
          } else {
            parts.add(
              '[vs$i]trim=start=${t(from)}:end=${t(to)},setpts=(PTS-STARTPTS)*${(length / (to - from)).toStringAsFixed(8)},'
              'fps=$fpsText$hold,setpts=PTS-STARTPTS[v$i]',
            );
          }
        }
        // 补录的 WAV 是单声道，首尾已经淡入淡出过。
        final spread = mono ? '' : ',pan=stereo|c0=c0|c1=c0';
        parts.add(
          '[${patch + 1}:a:0]aresample=$sampleRate$spread,aformat=sample_fmts=fltp:channel_layouts=$layout,'
          'apad,atrim=duration=${t(length)},asetpts=PTS-STARTPTS[a$i]',
        );
    }
  }
  if (video) {
    parts
      ..add(
        '${[for (var i = 0; i < n; i++) '[v$i][a$i]'].join()}concat=n=$n:v=1:a=1[vcat]${mono ? '[acat]' : '[aout]'}',
      )
      ..add('[vcat]scale=trunc(iw*sar/2)*2:trunc(ih/2)*2,setsar=1[vout]');
    // 视频的声音固定出双声道：原样放进两个声道，整条和原片一样响。
    if (mono) parts.add('[acat]pan=stereo|c0=c0|c1=c0[aout]');
  } else {
    parts.add('${[for (var i = 0; i < n; i++) '[a$i]'].join()}concat=n=$n:v=0:a=1[aout]');
  }
  return parts.join(';');
}

/// 把补录的 WAV 排在原片后面当输入：插进 [filterVideoArgs]、[filterAudioArgs] 拼好的命令里。
List<String> withPatchInputs(List<String> args, List<String> patches) {
  final at = args.indexOf('-i') + 2;
  return [
    ...args.take(at),
    for (final f in patches) ...['-i', f],
    ...args.skip(at),
  ];
}
