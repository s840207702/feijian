import 'dart:math' as math;
import 'dart:typed_data';

import 'package:path/path.dart' as p;

/// 过滤：自动去掉视频/音频里的静音段。算法沿用 4.0 `filter_tab.py`：
///
/// 1. 音频转单声道 44.1kHz，按 20ms 帧长、8ms 帧移算 RMS（等价于 librosa `feature.rms`，center 补零）；
/// 2. RMS ≥ 阈值的帧算有声，间隔短于“最小静音时长”的有声段合并；
/// 3. 每段前后留保护时长，重叠的再合并；
/// 4. FFmpeg 按同一组时间窗裁剪视频和音频，段间留一点间隔、音频淡入淡出，最后拼接。
///
/// 5.33.2 起：静音线跟着这条录音的说话音量走（[filterLevels]），录得小声不会把说话剪掉；
/// 说话和空白的音量差不多（一直在说、或配乐风扇声太大）时不剪；切口往外挪到附近最安静的一帧。

const Set<String> filterVideoExtensions = {
  '.mp4', '.avi', '.mov', '.mkv', '.wmv', '.flv', '.webm', '.m4v', '.mpeg', '.mpg', '.3gp', '.3g2', '.f4v', //
  '.vob', '.ts', '.mts', '.m2ts', '.divx', '.xvid', '.asf', '.rm', '.rmvb', '.ogv', '.mxf', '.dv',
};

const Set<String> filterAudioExtensions = {
  '.mp3', '.wav', '.m4a', '.aac', '.wma', '.ogg', '.flac', '.alac', '.aiff', '.ape', '.opus', '.ac3', '.amr', //
  '.mid', '.midi', '.pcm', '.au', '.ra', '.rm',
};

bool isFilterVideo(String path) => filterVideoExtensions.contains(p.extension(path).toLowerCase());
bool isFilterMedia(String path) {
  final ext = p.extension(path).toLowerCase();
  return filterVideoExtensions.contains(ext) || filterAudioExtensions.contains(ext);
}

enum FilterMode {
  steady('稳健', '稳健模式', 0xFF4CAF50, '适合网课剪辑、教学演示\n只剪超过 0.8 秒的长停顿', -29, 0.80, 0.06, 0.14, 0.02, 8),
  refined('精炼', '精炼模式', 0xFF2196F3, '适合访谈、vlog、中长视频\n剪掉超过 0.25 秒的停顿', -32, 0.25, 0.04, 0.12, 0.01, 6),
  // 5.33.2：0.05 秒会切进词和词之间（6 分钟口播切成 261 段，59 段不到 0.4 秒），改成 0.15 秒，只剪真正的停顿。
  compact('紧凑', '紧凑模式', 0xFFFF5722, '适合短视频口播，节奏快\n剪掉超过 0.15 秒的停顿', -29, 0.15, 0.03, 0.08, 0.005, 4);

  const FilterMode(
    this.shortName,
    this.label,
    this.color,
    this.tooltip,
    this.silenceDb,
    this.minSilenceDur,
    this.headPadding,
    this.tailPadding,
    this.gapKeep,
    this.fadeMs,
  );

  /// 文件名里的模式名。
  final String shortName;

  /// 静音线（dB）：说话音量是 [kFilterReferenceSpeechDb] 时的值，实际按 [filterLevels] 量出的说话音量平移。
  final String label;
  final int color;
  final String tooltip;
  final double silenceDb;
  final double minSilenceDur;
  final double headPadding;
  final double tailPadding;
  final double gapKeep;
  final int fadeMs;
}

/// 检测用的采样率（4.0 视频提取为 44.1kHz）。
const int kFilterSampleRate = 44100;
const int _frameMs = 20;
const int _hopMs = 8;

int filterFrameLength(int sr) => math.max(1, sr * _frameMs ~/ 1000);
int filterHopLength(int sr) => math.max(1, sr * _hopMs ~/ 1000);

/// 逐块输入 16 位单声道采样，算出每帧 RMS（与 librosa `rms(center=True, pad_mode='constant')` 相同）。
/// 不需要把整段音频放进内存。
class RmsAnalyzer {
  RmsAnalyzer(this.sampleRate) : frameLength = filterFrameLength(sampleRate), hop = filterHopLength(sampleRate) {
    _append(Float64List(frameLength ~/ 2)); // 前面补零
  }

  final int sampleRate;
  final int frameLength;
  final int hop;

  final List<double> rms = [];
  int samples = 0;

  // 待用的平方值，_buf[0] 对应补零后信号的 _bufStart 位置。
  Float64List _buf = Float64List(0);
  int _len = 0;
  int _bufStart = 0;
  bool _closed = false;

  void addInt16(Int16List chunk) {
    final squares = Float64List(chunk.length);
    for (var i = 0; i < chunk.length; i++) {
      final v = chunk[i] / 32768.0;
      squares[i] = v * v;
    }
    samples += chunk.length;
    _append(squares);
  }

  /// 双声道交错采样（左右左右……）：每个时刻取两个声道的平均能量。
  ///
  /// 4.0 先混成单声道再算：左右声道反相（一边是另一边取反）的有效声音相加后抵消成 0，会被当成静音剪掉。
  /// 两个声道相同时结果与混成单声道完全一样，阈值不用改。
  void addStereoInt16(Int16List interleaved) {
    final n = interleaved.length ~/ 2;
    final squares = Float64List(n);
    for (var i = 0; i < n; i++) {
      final l = interleaved[2 * i] / 32768.0, r = interleaved[2 * i + 1] / 32768.0;
      squares[i] = (l * l + r * r) / 2;
    }
    samples += n;
    _append(squares);
  }

  /// 输入结束，补上尾部的零并算完剩下的帧。
  List<double> close() {
    if (!_closed) {
      _closed = true;
      _append(Float64List(frameLength ~/ 2));
    }
    return rms;
  }

  void _append(Float64List squares) {
    if (_len + squares.length > _buf.length) {
      final next = Float64List(math.max(_buf.length * 2, _len + squares.length));
      next.setRange(0, _len, _buf);
      _buf = next;
    }
    _buf.setRange(_len, _len + squares.length, squares);
    _len += squares.length;
    _drain();
  }

  void _drain() {
    var t = rms.length;
    // 帧 t 覆盖 [t*hop, t*hop + frameLength)
    while (t * hop + frameLength <= _bufStart + _len) {
      final from = t * hop - _bufStart;
      var sum = 0.0;
      for (var i = from; i < from + frameLength; i++) {
        sum += _buf[i];
      }
      rms.add(math.sqrt(sum / frameLength));
      t++;
    }
    // 丢掉之后的帧不会再用到的部分
    final keepFrom = t * hop - _bufStart;
    if (keepFrom > 0 && keepFrom <= _len) {
      _buf.setRange(0, _len - keepFrom, _buf, keepFrom);
      _len -= keepFrom;
      _bufStart += keepFrom;
    }
  }
}

typedef VoiceSegment = (double, double);

/// 定静音线时的参照说话音量：各模式的 [FilterMode.silenceDb] 是按说话声（最响的 5% 那一截）在这个音量时调的。
const double kFilterReferenceSpeechDb = -16;

/// 说话声比空白响不到这么多分贝：分不出哪里在说话（一直在说，或者背景声太大），不剪。
const double kFilterMinContrastDb = 18;

/// 一条录音的音量：[speechDb] 是说话声的音量（每帧音量的第 95 百分位），[floorDb] 是空白处的音量（第 5 百分位：
/// 停顿只占一成不到的紧凑口播也量得到）。
class FilterLevels {
  const FilterLevels(this.speechDb, this.floorDb);

  final double speechDb;
  final double floorDb;

  /// 说话声比空白响多少。
  double get contrastDb => speechDb - floorDb;

  /// 分得出哪里在说话、哪里是空白。
  bool get separable => contrastDb >= kFilterMinContrastDb;

  /// 整段几乎没有声音（说话声都不到 -60 dB）。
  bool get silent => speechDb < -60;

  /// 这条录音用的静音线：按说话音量平移（最多调低 30 dB、调高 10 dB）。
  double thresholdDb(FilterMode mode) => mode.silenceDb + (speechDb - kFilterReferenceSpeechDb).clamp(-30.0, 10.0);
}

double _db(double v) => v <= 1e-6 ? -120 : 20 * math.log(v) / math.ln10;

/// 量出说话声和空白处的音量。
FilterLevels filterLevels(List<double> rms) {
  if (rms.isEmpty) return const FilterLevels(kFilterReferenceSpeechDb, -120);
  final db = [for (final v in rms) _db(v)]..sort();
  double at(double q) => db[(q * (db.length - 1)).round()];
  return FilterLevels(at(0.95), at(0.05));
}

/// [lo, hi] 秒里音量最小的一帧的时间；一样安静时取离 [fallback] 近的。
double quietestFrame(List<double> rms, double hop, double lo, double hi, double fallback) {
  if (hi <= lo || rms.isEmpty) return fallback;
  final a = (lo / hop).ceil().clamp(0, rms.length - 1), b = (hi / hop).floor().clamp(0, rms.length - 1);
  if (b < a) return fallback;
  var best = a;
  for (var k = a; k <= b; k++) {
    if (rms[k] < rms[best] || (rms[k] == rms[best] && (k * hop - fallback).abs() < (best * hop - fallback).abs())) {
      best = k;
    }
  }
  return best * hop;
}

/// 切口往外挪的最大距离（秒）：只往空白那边挪，不会多剪说话。
const double _snap = 0.04;

/// 短于这么多秒的空当不剪（5.33.2）。
const double _minCut = 0.1;

/// 4.0 `detect_voice_segments`：返回有声段（秒，已含前后保护）。
List<VoiceSegment> detectVoiceSegments(
  List<double> rms, {
  required int sampleRate,
  required int totalSamples,
  required FilterMode mode,
  FilterLevels? levels,
}) {
  if (rms.isEmpty || totalSamples == 0 || sampleRate <= 0) return [];
  final hop = filterHopLength(sampleRate);
  double time(int i) => i * hop / sampleRate;
  final threshold = math.pow(10, (levels ?? filterLevels(rms)).thresholdDb(mode) / 20.0);
  final minSilenceFrames = math.max(1, (mode.minSilenceDur * sampleRate / hop).toInt());
  final totalDuration = totalSamples / sampleRate;

  final raw = <(int, int)>[];
  var inVoice = false;
  var segStart = 0;
  for (var i = 0; i < rms.length; i++) {
    final v = rms[i] >= threshold;
    if (v && !inVoice) {
      segStart = i;
      inVoice = true;
    } else if (!v && inVoice) {
      raw.add((segStart, i));
      inVoice = false;
    }
  }
  if (inVoice) raw.add((segStart, rms.length));
  if (raw.isEmpty) return [];

  // 合并短停顿
  final merged = <List<int>>[
    [raw.first.$1, raw.first.$2],
  ];
  for (final (s, e) in raw.skip(1)) {
    if (s - merged.last[1] < minSilenceFrames) {
      merged.last[1] = e;
    } else {
      merged.add([s, e]);
    }
  }

  final last = math.max(0, rms.length - 1);
  final result = <VoiceSegment>[];
  for (final [sf, ef] in merged) {
    final startIdx = math.min(sf, last);
    final endIdx = math.min(math.max(ef, 0), last);
    var ts = math.max(0.0, time(startIdx) - mode.headPadding);
    var te = math.min(totalDuration, time(endIdx) + mode.tailPadding);
    // 切口往外挪到附近最安静的一帧（只往空白那边挪，说话的部分只多不少）。
    ts = quietestFrame(rms, hop / sampleRate, math.max(0.0, ts - _snap), ts, ts);
    te = quietestFrame(rms, hop / sampleRate, te, math.min(totalDuration, te + _snap), te);
    if (te - ts >= 0.03) result.add((ts, te));
  }
  if (result.isEmpty) return [];

  // 合并因保护时长重叠的段；剩下的空当不到 [_minCut] 秒也不剪（省不了时间，只多一个接缝）。
  final merged2 = <List<double>>[
    [result.first.$1, result.first.$2],
  ];
  for (final (s, e) in result.skip(1)) {
    if (s - merged2.last[1] < _minCut) {
      merged2.last[1] = math.max(merged2.last[1], e);
    } else {
      merged2.add([s, e]);
    }
  }
  return [
    for (final [s, e] in merged2)
      if (e - s >= 0.03) (s, e),
  ];
}

List<VoiceSegment> _valid(List<VoiceSegment> segments, double mediaDuration) => [
  for (final (s, e) in segments)
    if (s < mediaDuration && math.min(mediaDuration, e) - math.max(0.0, s) >= 0.03)
      (math.max(0.0, s), math.min(mediaDuration, e)),
];

/// 4.0 `estimate_output_duration`：有声段总长 + 段间间隔。
double estimateFilteredDuration(List<VoiceSegment> segments, double mediaDuration, FilterMode mode) {
  if (segments.isEmpty || mediaDuration <= 0) return mediaDuration;
  final valid = _valid(segments, mediaDuration);
  if (valid.isEmpty) return mediaDuration;
  return valid.fold(0.0, (sum, s) => sum + s.$2 - s.$1) + mode.gapKeep * (valid.length - 1);
}

/// 被剪掉的静音段数（含开头、结尾的静音）。
int countRemovedSegments(List<VoiceSegment> segments, double mediaDuration) {
  final valid = _valid(segments, mediaDuration);
  if (valid.isEmpty) return 0;
  var n = valid.length - 1;
  if (valid.first.$1 > 0.03) n++;
  if (mediaDuration - valid.last.$2 > 0.03) n++;
  return n;
}

/// 4.0 `build_ffmpeg_filter`：视频输出 `[vout][aout]`，音频输出 `[aout]`。没有有效段时返回 null。
///
/// 与 4.0 的差异：
/// * 只取第一条真正的画面（跳过内嵌封面图）和第一条音轨，检测用的也是这一条（多音轨时以前可能检测 B 轨、裁 A 轨）；
/// * 画面先转成固定帧率 [frameRate]（低帧率、可变帧率的录屏，短窗口里可能一帧都没有，导出没有画面的视频）；
/// * 声音比画面长时，最后一帧延长 [videoTailPad] 秒，画面结束后的讲话不会丢；
/// * 最后统一成方形像素、偶数宽高（奇数宽高 libx264 会失败）。
String? buildFilterComplex(
  List<VoiceSegment> segments,
  double mediaDuration,
  FilterMode mode, {
  required bool video,
  double frameRate = 30,
  double videoTailPad = 0,
}) {
  final valid = _valid(segments, mediaDuration);
  if (valid.isEmpty) return null;
  final n = valid.length;
  final partsV = <String>[];
  final partsA = <String>[];
  final fps = frameRate.isFinite && frameRate >= 1 && frameRate <= 120 ? math.min(frameRate, 60.0) : 30.0;
  final fpsText = fps == fps.roundToDouble() ? fps.toStringAsFixed(0) : fps.toStringAsFixed(6);
  if (video) {
    final tail = videoTailPad > 0 ? ',tpad=stop_mode=clone:stop_duration=${videoTailPad.toStringAsFixed(6)}' : '';
    // 画面、声音晚开始的，前面补上，和找停顿时的时间轴一样从 0 算（5.54.6，原来第一段会音画错开）。
    partsV.add('[0:V:0]fps=$fpsText:start_time=0$tail,split=$n${[for (var i = 0; i < n; i++) '[vs$i]'].join()}');
  }
  partsA.add('[0:a:0]aresample=async=1:first_pts=0,asplit=$n${[for (var i = 0; i < n; i++) '[as$i]'].join()}');
  for (final (i, (s, e)) in valid.indexed) {
    final dur = math.max(0.001, e - s);
    final fade = math.min(mode.fadeMs / 1000.0, math.max(0.001, dur / 2.0));
    final fadeOutStart = math.max(0.0, dur - fade);
    final pad = i < n - 1 ? mode.gapKeep : 0.0;
    final ss = s.toStringAsFixed(6), es = e.toStringAsFixed(6);
    if (video) {
      partsV.add(
        '[vs$i]trim=start=$ss:end=$es,setpts=PTS-STARTPTS'
        '${pad > 0 ? ',tpad=stop_mode=clone:stop_duration=${pad.toStringAsFixed(6)}' : ''}[v$i]',
      );
    }
    partsA.add(
      '[as$i]atrim=start=$ss:end=$es,asetpts=PTS-STARTPTS,'
      'afade=t=in:st=0:d=${fade.toStringAsFixed(4)},'
      'afade=t=out:st=${fadeOutStart.toStringAsFixed(6)}:d=${fade.toStringAsFixed(4)}'
      '${pad > 0 ? ',apad=pad_dur=${pad.toStringAsFixed(6)}' : ''}[a$i]',
    );
  }
  if (video) {
    final ins = [for (var i = 0; i < n; i++) '[v$i][a$i]'].join();
    return [
      ...partsV,
      ...partsA,
      '${ins}concat=n=$n:v=1:a=1[vcat][aout]',
      '[vcat]scale=trunc(iw*sar/2)*2:trunc(ih/2)*2,setsar=1[vout]',
    ].join(';');
  }
  final ins = [for (var i = 0; i < n; i++) '[a$i]'].join();
  return [...partsA, '${ins}concat=n=$n:v=0:a=1[aout]'].join(';');
}

/// 提取检测用音频：44.1kHz 双声道 16 位裸数据，取第一条音轨。
///
/// 按原片的时间轴对齐（音轨比文件起点晚开始时在前面补静音），检测出的时间就是裁剪用的时间
/// （以前音轨晚 2 秒开始时，检测到的第 0 秒其实是原片的第 2 秒，会剪掉讲话）。
List<String> filterDetectAudioArgs(String input, String output) => [
  '-y',
  '-loglevel',
  'error',
  '-i',
  input,
  '-map',
  '0:a:0',
  '-af',
  'aresample=async=1:first_pts=0',
  '-ac',
  '2',
  '-ar',
  '$kFilterSampleRate',
  '-f',
  's16le',
  '-acodec',
  'pcm_s16le',
  output,
];

/// 视频裁剪：libx264 veryfast crf20，音频 AAC 192k 双声道。
///
/// 5.33.2 以前精炼用 medium crf18、稳健紧凑用 ultrafast crf18：6 分钟的竖屏口播前者 58 秒 323MB，
/// 后者 10 秒 536MB；veryfast crf20 是 22 秒 198MB，画质比 ultrafast crf18 更接近 medium（和转换页改尺寸同一档）。
///
/// 滤镜写在 [filterScript] 文件里由 FFmpeg 读取：停顿多的长视频滤镜有几万字，Windows 命令行最长 32767 字符。
List<String> filterVideoArgs(String input, String output, String filterScript) => [
  '-y',
  '-loglevel',
  'error',
  '-i',
  input,
  '-/filter_complex',
  filterScript,
  '-map',
  '[vout]',
  '-map',
  '[aout]',
  '-c:v',
  'libx264',
  '-preset',
  'veryfast',
  '-crf',
  '20',
  '-pix_fmt',
  'yuv420p',
  '-c:a',
  'aac',
  '-b:a',
  '192k',
  '-ar',
  '44100',
  '-ac',
  '2',
  '-avoid_negative_ts',
  'make_zero',
  '-max_muxing_queue_size',
  '1024',
  if (const {'.mp4', '.mov', '.m4v'}.contains(p.extension(output).toLowerCase())) ...['-movflags', '+faststart'],
  output,
];

/// 音频裁剪：按扩展名选编码器（扩展名先经 [filterOutputExtension] 换成写得出来的格式）。
/// WAV、FLAC 源是 24 位时保留 24 位（[sourceBits]）。
List<String> filterAudioArgs(String input, String output, String filterScript, {int? sourceBits}) {
  final hiRes = (sourceBits ?? 16) > 16;
  final codec = switch (p.extension(output).toLowerCase()) {
    '.wav' => ['-c:a', hiRes ? 'pcm_s24le' : 'pcm_s16le'],
    '.flac' => ['-c:a', 'flac', '-sample_fmt', hiRes ? 's32' : 's16'],
    '.mp3' => ['-c:a', 'libmp3lame', '-q:a', '2'],
    '.ogg' => ['-c:a', 'libvorbis', '-q:a', '5'],
    '.opus' => ['-c:a', 'libopus', '-b:a', '128k'],
    '.wma' => ['-c:a', 'wmav2', '-b:a', '192k'],
    _ => ['-c:a', 'aac', '-b:a', '192k'],
  };
  return [
    '-y',
    '-loglevel',
    'error',
    '-i',
    input,
    '-/filter_complex',
    filterScript,
    '-map',
    '[aout]',
    ...codec,
    output,
  ];
}

/// 需要重新编码时的输出扩展名：H.264/AAC 放不进的容器（WebM、WMV、AVI、FLV、RMVB 等）改成 mp4，
/// 写不出来的音频格式（AC3、AIFF、APE、AMR 等）改成 m4a。不剪、原样复制时保留原扩展名。
String filterOutputExtension(String input, {required bool video}) {
  final ext = p.extension(input).toLowerCase();
  if (video) return const {'.mp4', '.mov', '.mkv', '.m4v'}.contains(ext) ? ext : '.mp4';
  return const {'.wav', '.flac', '.mp3', '.ogg', '.opus', '.wma', '.m4a', '.aac'}.contains(ext) ? ext : '.m4a';
}

/// 批量的文件夹：`非丨过滤导出_20261129_183005`（5.34.0 起和觅音一样，以前是 `已过滤_精炼_时间`）。
const String filterBatchFolderPrefix = '非丨过滤导出';

/// 只换补录、不剪停顿的成品叫 `采访_已补录.mp4`（5.53.0）。
const String filterPatchedName = '已补录';

/// 成品路径：`文件夹/采访_精炼.mp4`（5.34.0 起，以前是 `已过滤_精炼_95s_采访_时间.mp4`）；
/// 重名或者会盖掉原文件时加 `_1`、`_2`。
String filterOutputPath(
  String input,
  String folder,
  FilterMode? mode, {
  required String extension,
  required bool Function(String) taken,
}) {
  final base = '${p.basenameWithoutExtension(input)}_${mode?.shortName ?? filterPatchedName}';
  var candidate = p.join(folder, '$base$extension');
  for (var i = 1; taken(candidate) || p.equals(candidate, input); i++) {
    candidate = p.join(folder, '${base}_$i$extension');
  }
  return candidate;
}

final RegExp _outputStem = RegExp(r'_(稳健|精炼|紧凑)(_\d+)?$');

/// [path] 是不是本模块生成的文件或在生成的文件夹里，只看拖入的根目录 [root] 以下的部分。
/// 存放位置就是素材文件夹时，再次拖入这个文件夹不会把上次的成品再过滤一遍。
/// 认得现在的 `名字_精炼.mp4`、`非丨过滤导出_时间`，也认得 5.34.0 以前的 `已过滤_` 开头。
bool isFilterOutput(String path, {String? root}) {
  final rel = root != null && p.isWithin(root, path) ? p.relative(path, from: root) : p.basename(path);
  final parts = p.split(rel);
  if (parts.any((part) => part.startsWith('已过滤_'))) return true;
  if (parts.take(parts.length - 1).any((part) => part.startsWith('${filterBatchFolderPrefix}_'))) return true;
  // 整个文件夹拖进来时，补录存下的 WAV、只换了补录的成品不再剪；单独拖进来的照样能接着剪。
  if (root != null && _patchOutput.hasMatch(p.basename(path))) return true;
  return _outputStem.hasMatch(p.basenameWithoutExtension(path));
}

final RegExp _patchOutput = RegExp(r'(_补录_\d{2,}\.wav|_已补录(_\d+)?\.[^.]+)$', caseSensitive: false);

/// 批量时保持原有目录结构：相对于所有输入文件的共同目录。
String filterBasePath(List<String> files) {
  final dirs = files.map(p.dirname).toSet();
  if (dirs.length == 1) return dirs.single;
  var common = p.split(files.first);
  for (final f in files.skip(1)) {
    final parts = p.split(f);
    var i = 0;
    while (i < common.length && i < parts.length && common[i] == parts[i]) {
      i++;
    }
    common = common.sublist(0, i);
  }
  return common.isEmpty ? '' : p.joinAll(common);
}
