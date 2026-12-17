import 'dart:math' as math;

import 'package:path/path.dart' as p;

import '../filter/filter.dart';
import '../edit/transcript.dart';
import 'sound.dart';

/// 录一段 / 补录（5.53.0）的规则：电平提示、裁掉首尾空白、响度对齐原片、命名和 FFmpeg 参数。
///
/// 录音一律是 48kHz 单声道 16 位：口播用不上双声道，降噪模型也正好吃 48kHz。
const int takeSampleRate = 48000;

/// 电平提示。看的是最近一小段的峰值（dBFS）。
enum TakeLevel {
  silent(''),
  low('太小'),
  good('合适'),
  clip('爆音');

  const TakeLevel(this.label);
  final String label;

  /// 说话的峰值落在 -24～-1 dB 算合适；低于 -24 后面调大会把底噪一起带上来，到 -1 就快削顶了。
  static const double lowDb = -24;
  static const double clipDb = -1;

  /// 低于它当作没在说话，不提示“太小”（不然一停顿就报）。
  static const double silentDb = -42;

  static TakeLevel of(double peakDb) => switch (peakDb) {
    >= clipDb => clip,
    >= lowDb => good,
    >= silentDb => low,
    _ => silent,
  };
}

/// 幅度（0～1）换成 dB，最低 -120。
double amplitudeDb(double v) => v <= 1e-6 ? -120 : 20 * math.log(v) / math.ln10;

/// 首尾各留一点，不切掉第一个字的气口、最后一个字的尾音（秒）。
const double _head = 0.12;
const double _tail = 0.22;

/// 裁掉首尾空白后留哪一段（秒）。分不出说话和空白时整条都留，宁可多留不切字。
({double start, double end}) trimTake(List<double> rms, {required int samples, int sampleRate = takeSampleRate}) {
  final total = samples / sampleRate;
  final all = (start: 0.0, end: total);
  final levels = filterLevels(rms);
  if (levels.silent || total < 0.3) return all;
  final voice = detectVoiceSegments(
    rms,
    sampleRate: sampleRate,
    totalSamples: samples,
    mode: FilterMode.steady,
    levels: levels,
  );
  // 键盘、鼠标“嗒”的一声很短，不当成开口或收尾（检测会往两边最多各挪 0.04 秒，算在里面）。
  // 检测时前后各多留的一点，碰到文件头尾就留不出来：说完马上停的最后一个字，不能再扣（5.54.6，原来会把“对”“好”裁掉）。
  const click = 0.2;
  const edge = 1e-6;
  double voiced((double, double) s) =>
      s.$2 -
      s.$1 -
      (s.$1 <= edge ? 0 : FilterMode.steady.headPadding) -
      (s.$2 >= total - edge ? 0 : FilterMode.steady.tailPadding);
  final spoken = [
    for (final s in voice)
      if (voiced(s) >= click) s,
  ];
  if (spoken.isEmpty) return all;
  final start = math.max(0.0, spoken.first.$1 + FilterMode.steady.headPadding - _head);
  final end = math.min(total, spoken.last.$2 - FilterMode.steady.tailPadding + _tail);
  return end - start < 0.2 ? all : (start: start, end: end);
}

/// 原片里参照哪一段：补录位置前后各这么多秒。整条的音量会被别处的大声、小声带偏，离得近的才是接缝两边听到的。
const double takeReferenceSeconds = 15;

/// 原片 [start]～[end] 附近说话有多响、底噪多大。[channels] 是原片音轨的声道数。[rms] 是整条原片每帧的音量（过滤找停顿时已经算好）。
FilterLevels referenceLevels(
  List<double> rms, {
  required double start,
  required double end,
  int channels = 2,
  int sampleRate = kFilterSampleRate,
}) {
  final hop = filterHopLength(sampleRate) / sampleRate;
  final from = ((start - takeReferenceSeconds) / hop).floor().clamp(0, rms.length);
  final to = ((end + takeReferenceSeconds) / hop).ceil().clamp(from, rms.length);
  final near = filterLevels(rms.sublist(from, to));
  // 附近一大片都没人说话时退回整条。
  final levels = near.silent ? filterLevels(rms) : near;
  // 检测时单声道的原片被 FFmpeg 变成了双声道，音量会小 3 dB，补回来才是它真正的音量。
  final lost = channels == 1 ? 3.01 : 0.0;
  return FilterLevels(levels.speechDb + lost, levels.floorDb + lost);
}

/// 补录要调大（正）或调小（负）多少 dB，说话声才和原片附近一样响。最多调 24 dB：再多底噪就压不住了。
double matchGainDb({required double referenceSpeechDb, required double takeSpeechDb}) {
  if (takeSpeechDb < -60 || referenceSpeechDb < -60) return 0;
  final gain = referenceSpeechDb - takeSpeechDb;
  return (gain.clamp(-24.0, 24.0) * 10).round() / 10;
}

/// 要不要默认打开降噪。非剪的降噪没有分档，只有做没做过：原片是降过噪的（文件名带“_降噪”），补录也降；
/// 没降过的，补录调到一样响以后底噪还比原片明显大（6 dB 以上）才降。反过来降得太干净，接缝处会突然“静”下来，也听得出来。
bool takeNeedsDenoise({
  required String source,
  required double referenceFloorDb,
  required double takeFloorDb,
  required double gainDb,
}) {
  if (p.basenameWithoutExtension(source).contains('_降噪')) return true;
  return takeFloorDb + gainDb > referenceFloorDb + 6 && takeFloorDb + gainDb > -60;
}

/// 补录的成品：原片旁边的 `原文件名_补录_01.wav`，占用了往后排。
String patchOutputPath(String source, String folder, {required bool Function(String) taken}) {
  final name = p.basenameWithoutExtension(source);
  for (var i = 1; ; i++) {
    final out = p.join(folder, '${name}_补录_${'$i'.padLeft(2, '0')}.wav');
    if (!taken(out)) return out;
  }
}

/// 自由录音的成品：共用存放位置里的 `录音_1217_1530.wav`，重名加 `_1`、`_2`。
String recordingOutputPath(String folder, DateTime now, {required bool Function(String) taken}) {
  String two(int v) => '$v'.padLeft(2, '0');
  final name = '录音_${two(now.month)}${two(now.day)}_${two(now.hour)}${two(now.minute)}';
  var out = p.join(folder, '$name.wav');
  for (var i = 1; taken(out); i++) {
    out = p.join(folder, '${name}_$i.wav');
  }
  return out;
}

String _s(double v) => v.toStringAsFixed(4);

/// 第一步：从录下来的原始数据里取 [start]～[end]，调好音量，存成降噪模型能吃的 32 位浮点。
/// 调大后会超的峰值用限幅器兜住（-1 dB），不削顶。
List<String> takePrepareArgs({
  required String pcm,
  required String output,
  required double start,
  required double end,
  double gainDb = 0,
}) => [
  '-y', '-loglevel', 'error', //
  '-f', 's16le', '-ar', '$takeSampleRate', '-ac', '1', '-i', pcm,
  '-af',
  [
    'atrim=start=${_s(start)}:end=${_s(end)}',
    'asetpts=PTS-STARTPTS',
    if (gainDb != 0) 'volume=${gainDb.toStringAsFixed(1)}dB',
    if (gainDb > 0) 'alimiter=limit=0.891:attack=2:release=60:level=false',
  ].join(','),
  '-f', 'f32le', '-c:a', 'pcm_f32le', output,
];

/// 第二步：浮点数据存成 WAV（48kHz 单声道 24 位），首尾各 8 毫秒淡入淡出，接进去不会“噗”一声。
/// [keep] 给了就只留这几段（去停顿），段与段直接相接。
List<String> takeEncodeArgs({
  required String input,
  required String output,
  required double seconds,
  List<VoiceSegment>? keep,
}) {
  const fade = 0.008;
  final segments = keep == null || keep.isEmpty ? [(0.0, seconds)] : keep;
  final n = segments.length;
  final graph = StringBuffer();
  if (n > 1) graph.write('[0:a]asplit=$n${[for (var i = 0; i < n; i++) '[s$i]'].join()};');
  for (final (i, (s, e)) in segments.indexed) {
    final length = e - s;
    graph.write(
      '${n > 1 ? '[s$i]' : '[0:a]'}atrim=start=${_s(s)}:end=${_s(e)},asetpts=PTS-STARTPTS,'
      'afade=t=in:d=$fade,afade=t=out:st=${_s(math.max(0, length - fade))}:d=$fade${n > 1 ? '[c$i];' : '[out]'}',
    );
  }
  if (n > 1) graph.write('${[for (var i = 0; i < n; i++) '[c$i]'].join()}concat=n=$n:v=0:a=1[out]');
  return [
    '-y', '-loglevel', 'error', //
    '-f', 'f32le', '-ar', '$takeSampleRate', '-ac', '1', '-i', input,
    '-filter_complex', '$graph', '-map', '[out]',
    '-c:a', 'pcm_s24le', '-rf64', 'auto', output,
  ];
}

/// 自由录音没有原片可对齐，调到和觅音“统一音量”一样的响度。返回要调多少 dB；没声音的、差不到半个 dB 的不调。
double evenGainDb(LoudnessStats? stats) {
  if (stats == null || stats.silent) return 0;
  final gain = (loudnessTarget - stats.integrated).clamp(-24.0, 24.0);
  return gain.abs() < 0.5 ? 0 : (gain * 10).round() / 10;
}

/// 处理好的 WAV 整条调 [gainDb]，强弱对比不变；调大后会超的峰值用限幅器兜住（-1.5 dB）。[limit] 为 true 时不调大也兜。
List<String> takeGainArgs({
  required String input,
  required String output,
  required double gainDb,
  bool limit = false,
}) => [
  '-y', '-loglevel', 'error', '-i', input, //
  '-af',
  [
    'volume=${gainDb.toStringAsFixed(1)}dB',
    if (gainDb > 0 || limit)
      'alimiter=limit=${math.pow(10, loudnessPeak / 20).toStringAsFixed(3)}:attack=2:release=60:level=false',
  ].join(','),
  '-c:a', 'pcm_s24le', '-rf64', 'auto', output,
];

/// 听原片的一段：[start]～[end] 存成 WAV 给系统播放器放。
List<String> originalClipArgs({
  required String source,
  required String output,
  required double start,
  required double end,
  int channels = 2,
}) => [
  '-y', '-loglevel', 'error', //
  '-ss', _s(math.max(0, start)), '-t', _s(math.max(0.05, end - math.max(0, start))), '-i', source,
  '-map', '0:a:0', '-vn', '-ac', channels == 1 ? '1' : '2', '-ar', '$takeSampleRate', '-c:a', 'pcm_s16le', output,
];

/// 连起来听：补录位置前后各几秒原片，中间是补录。
const double takeContextSeconds = 3;

/// 原片 [cutStart] 之前 [takeContextSeconds] 秒 + 补录 + [cutEnd] 之后同样长的原片，接成一条 WAV。
/// 插入时两个切点相同。紧挨着片头、片尾时那一边没有原片，就不接。
List<String> spliceAroundArgs({
  required String source,
  required String take,
  required String output,
  required double cutStart,
  required double cutEnd,
  required double duration,
  int channels = 2,
}) {
  final before = math.min(takeContextSeconds, cutStart), after = math.min(takeContextSeconds, duration - cutEnd);
  final head = before > 0.05, tail = after > 0.05;
  // 单声道的原片按单声道接；双声道的把补录原样放进两个声道（FFmpeg 自己变会小 3 dB）。
  final layout = channels == 1 ? 'mono' : 'stereo';
  final shape = 'aresample=$takeSampleRate,aformat=sample_fmts=fltp:channel_layouts=$layout';
  final spread =
      'aresample=$takeSampleRate,${channels == 1 ? '' : 'pan=stereo|c0=c0|c1=c0,'}aformat=sample_fmts=fltp:channel_layouts=$layout';
  final inputs = <String>[], chains = <String>[], labels = <String>[];
  void add(List<String> args, String shape) {
    final i = labels.length;
    inputs.addAll(args);
    chains.add('[$i:a:0]$shape[p$i]');
    labels.add('[p$i]');
  }

  if (head) add(['-ss', _s(cutStart - before), '-t', _s(before), '-i', source], shape);
  add(['-i', take], spread);
  if (tail) add(['-ss', _s(cutEnd), '-t', _s(after), '-i', source], shape);
  return [
    '-y', '-loglevel', 'error', //
    ...inputs,
    '-filter_complex', '${chains.join(';')};${labels.join()}concat=n=${labels.length}:v=0:a=1[out]',
    '-map', '[out]', '-c:a', 'pcm_s16le', output,
  ];
}

/// 用户输入的时间点（`1:23.5`、`83`、`0:12`），换成秒；看不懂返回 null。
double? parseTimePoint(String text) {
  final parts = text.trim().replaceAll('：', ':').replaceAll('。', '.').split(':');
  if (parts.isEmpty || parts.length > 3) return null;
  var seconds = 0.0;
  for (final (i, part) in parts.indexed) {
    final last = i == parts.length - 1;
    final v = last ? double.tryParse(part) : int.tryParse(part)?.toDouble();
    if (v == null || !v.isFinite || v < 0 || (i > 0 && v >= 60)) return null;
    seconds = seconds * 60 + v;
  }
  return seconds;
}

/// 补录按整句挑：逐字稿一行多半只到逗号，重录半句接不顺，把它们并到句号、问号为止。
/// 中间停了 [_sentenceGap] 秒以上、或者已经太长的不再往下并（一口气说不完，重录反而容易错）；没有标点的原样一行一句。
List<TranscriptLine> patchSentences(Transcript transcript) {
  final out = <TranscriptLine>[];
  var open = <TranscriptLine>[];
  void close() {
    if (open.isEmpty) return;
    final text = open.map((l) => l.fullText).join().replaceFirst(RegExp(r'[，、,；;：:]+$'), '');
    out.add(
      TranscriptLine(
        no: out.length + 1,
        start: open.first.start,
        end: open.last.end,
        text: open.map((l) => l.text).join(' '),
        punctuated: text,
      ),
    );
    open = [];
  }

  for (final l in transcript.lines) {
    if (open.isNotEmpty && (l.start - open.last.end > _sentenceGap || l.end - open.first.start > _sentenceSeconds)) {
      close();
    }
    open.add(l);
    if (l.punctuated == null || !RegExp(r'[，、,]$').hasMatch(l.fullText)) close();
  }
  close();
  return out;
}

const double _sentenceGap = 1.5;
const double _sentenceSeconds = 15;
