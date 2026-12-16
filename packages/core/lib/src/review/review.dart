import 'dart:math' as math;

import 'package:path/path.dart' as p;

import '../video_rate.dart';

/// 审片（5.36.0）：要发的视频发出去之前查一遍，能修的一键修好。全部在本机，不靠大模型。
///
/// 查四类东西：
/// * 声音：太小、太响、有爆音、忽大忽小（整条视频的响度和峰值）；
/// * 开头结尾：没声音、黑屏、画面定住不动（只查头尾：中间人停住想事情也会被当成定格）；
/// * 画面和文件：HDR（发到平台发灰）、画质偏低、帧率太低、带着平台的视频编号、带着拍摄地点；
/// * 口播：本地语音识别出台词，对着词表找敏感说法（极限用语、效果承诺、引流、粗口）。
///
/// 这里只放纯函数：检查用的 FFmpeg 参数、读日志、定出问题、修的参数。跑命令、识别在 App 里。

// ───────────────────────── 检查 ─────────────────────────

/// 开头、结尾各看多少秒的画面（黑屏、定格只在头尾才算问题）。
const double kReviewEdgeSeconds = 12;

/// 整条视频的声音：响度、峰值（ebur128）和没声音的段（silencedetect）。只解码声音，5 分钟的视频一两秒。
List<String> reviewSoundArgs(String input) => [
  '-hide_banner',
  '-nostats',
  '-i',
  input,
  '-map',
  '0:a:0',
  '-af',
  'ebur128=peak=true:framelog=quiet,silencedetect=n=-45dB:d=0.4',
  '-f',
  'null',
  '-',
];

/// 开头或结尾 [kReviewEdgeSeconds] 秒的画面：黑屏（blackdetect）、定住不动（freezedetect）。
/// 缩小到 240 宽再看，快、也不受噪点影响。[from] 是从哪一秒开始看（结尾那段）。
/// 输入前寻址再解码是精确到帧的，日志里的时间从 0 算起，读的时候加回 [from]。
List<String> reviewPictureArgs(String input, {double from = 0, double seconds = kReviewEdgeSeconds}) => [
  '-hide_banner',
  '-nostats',
  if (from > 0) ...['-ss', from.toStringAsFixed(3)],
  '-t',
  seconds.toStringAsFixed(3),
  '-i',
  input,
  '-map',
  '0:v:0',
  '-vf',
  'scale=240:-2,blackdetect=d=0.2:pix_th=0.10,freezedetect=n=0.003:d=1',
  '-an',
  '-f',
  'null',
  '-',
];

/// 一段时间：[start] 到 [end]（秒）。
typedef ReviewSpan = (double start, double end);

/// 从检查日志里读出来的东西。时间都按原视频算（秒）。
class ReviewSignals {
  const ReviewSignals({
    this.loudness,
    this.range,
    this.truePeak,
    this.silences = const [],
    this.blacks = const [],
    this.freezes = const [],
  });

  /// 整体响度（LUFS）、忽大忽小的程度（LRA，LU）、最高峰值（dBTP）。没声音或读不到时为 null。
  final double? loudness;
  final double? range;
  final double? truePeak;

  /// 没声音的段（相邻的已合并）。
  final List<ReviewSpan> silences;

  /// 黑屏、画面定住的段。
  final List<ReviewSpan> blacks;
  final List<ReviewSpan> freezes;

  ReviewSignals merge(ReviewSignals other) => ReviewSignals(
    loudness: loudness ?? other.loudness,
    range: range ?? other.range,
    truePeak: truePeak ?? other.truePeak,
    silences: [...silences, ...other.silences],
    blacks: [...blacks, ...other.blacks],
    freezes: [...freezes, ...other.freezes],
  );
}

final _num = r'(-?\d+(?:\.\d+)?|-?inf)';
final RegExp _silenceStart = RegExp('silence_start: $_num');
final RegExp _silenceEnd = RegExp('silence_end: $_num');
final RegExp _black = RegExp('black_start:$_num black_end:$_num');
final RegExp _freezeStart = RegExp('freeze_start: $_num');
final RegExp _freezeEnd = RegExp('freeze_end: $_num');
final RegExp _summaryValue = RegExp(r'^\s*(I|LRA|Peak):\s+' + _num);

double? _parse(String s) => s.endsWith('inf') ? null : double.tryParse(s);

/// 读 [reviewSoundArgs] 的日志。[duration] 是视频多长：结尾一直没声音时日志里只有开始没有结束。
ReviewSignals parseReviewSound(String log, {required double duration}) {
  final silences = <ReviewSpan>[];
  double? open;
  double? loudness, range, peak;
  var summary = false;
  for (final line in log.split('\n')) {
    final s = _silenceStart.firstMatch(line);
    if (s != null) open = math.max(0, _parse(s.group(1)!) ?? 0);
    final e = _silenceEnd.firstMatch(line);
    if (e != null && open != null) {
      silences.add((open, _parse(e.group(1)!) ?? duration));
      open = null;
    }
    if (line.contains('Summary:')) summary = true;
    if (!summary) continue;
    final m = _summaryValue.firstMatch(line);
    if (m == null) continue;
    final v = _parse(m.group(2)!);
    switch (m.group(1)) {
      case 'I':
        loudness ??= v;
      case 'LRA':
        range ??= v;
      case 'Peak':
        peak ??= v;
    }
  }
  if (open != null && duration > open) silences.add((open, duration));
  // 完全没声音时 ebur128 写 -70，算没有。
  if (loudness != null && loudness <= -69) loudness = null;
  return ReviewSignals(loudness: loudness, range: range, truePeak: peak, silences: _join(silences));
}

/// 读 [reviewPictureArgs] 的日志，时间加上 [offset]（看的是结尾那段时）。[end] 是看的那段在哪结束：
/// 一直定到最后时日志里只有开始。
ReviewSignals parseReviewPicture(String log, {double offset = 0, required double end}) {
  final blacks = <ReviewSpan>[], freezes = <ReviewSpan>[];
  double? freezeOpen;
  for (final line in log.split('\n')) {
    final b = _black.firstMatch(line);
    if (b != null) blacks.add((offset + (_parse(b.group(1)!) ?? 0), offset + (_parse(b.group(2)!) ?? 0)));
    final fs = _freezeStart.firstMatch(line);
    if (fs != null) freezeOpen = offset + (_parse(fs.group(1)!) ?? 0);
    final fe = _freezeEnd.firstMatch(line);
    if (fe != null && freezeOpen != null) {
      freezes.add((freezeOpen, offset + (_parse(fe.group(1)!) ?? 0)));
      freezeOpen = null;
    }
  }
  if (freezeOpen != null && end > freezeOpen) freezes.add((freezeOpen, end));
  return ReviewSignals(blacks: _join(blacks), freezes: _join(freezes));
}

/// 按时间排好，挨着的（间隔不到 0.05 秒）连成一段。
List<ReviewSpan> _join(List<ReviewSpan> spans) {
  final sorted = [...spans]..sort((a, b) => a.$1.compareTo(b.$1));
  final out = <ReviewSpan>[];
  for (final s in sorted) {
    if (s.$2 <= s.$1) continue;
    if (out.isNotEmpty && s.$1 - out.last.$2 < 0.05) {
      out[out.length - 1] = (out.last.$1, math.max(out.last.$2, s.$2));
    } else {
      out.add(s);
    }
  }
  return out;
}

// ───────────────────────── 口播里的敏感说法 ─────────────────────────

/// 敏感说法的种类。
enum ReviewWordKind {
  extreme('极限用语'),
  promise('效果承诺'),
  traffic('引流'),
  swear('粗口'),
  bait('诱导互动');

  const ReviewWordKind(this.label);
  final String label;
}

/// 词表（5.36.0 先放常见的；“不算”的词用户点了就不再报，存在设置里）。
/// 大多数来自广告法的极限用语和平台常见的限流说法；宁可少报，误报多了没人看。
const Map<ReviewWordKind, List<String>> reviewWords = {
  ReviewWordKind.extreme: [
    '最好', '最佳', '最强', '最高级', '最便宜', '最优', '最先进', '最牛', '最火', //
    '第一', '唯一', '顶级', '顶尖', '国家级', '世界级', '全球首', '史上', '全网最',
    '万能', '永久', '绝对', '百分百', '100%', '首个', '首选', '独家', '王牌', '无敌', '销量冠军',
  ],
  ReviewWordKind.promise: [
    '稳赚', '躺赚', '保赚', '月入', '日入', '年入', '包过', '包赚', '根治', '治愈', //
    '零风险', '无副作用', '立竿见影', '一夜暴富', '保证有效',
  ],
  ReviewWordKind.traffic: [
    '微信', '加v', '加微', 'vx', 'v信', '威信', '薇信', '私信我', '扫码', '淘宝', '拼多多', '闲鱼', //
  ],
  ReviewWordKind.swear: ['他妈', '妈的', '卧槽', '我操', '我靠', '草泥马', '牛逼', '傻逼', '尼玛', 'tmd', '特么'],
  ReviewWordKind.bait: ['不转不是', '扣1', '扣个1', '点赞过万', '求关注'],
};

/// 词表里的词出现在这些说法里时不算（“第一步”不是极限用语，“操作”不是粗口）。
const List<String> reviewWordExceptions = [
  '第一步', '第一句', '第一次', '第一个', '第一条', '第一天', '第一期', '第一集', '第一批', '第一眼', '第一时间', //
  '第一遍', '第一种', '第一部分', '第一点', '第一章', '第一段', '第一张', '之一', '唯一的区别',
  '最好是', '最好别', '最好不要', '最好先', '最好还是', '最好能', '最好把', '最好在', '最好再', '最好用来',
  '绝对值', '微信公众号', '史上第', // “史上第”留给“第一”判断
];

/// “提高 50% 以上”“翻 3 倍”这类效果承诺。
final RegExp _promisePattern = RegExp(r'(提高|提升|增长|增加|涨|翻)了?\d+(\.\d+)?(%|倍)(以上)?');

/// 口播里的一处敏感说法。
class ReviewWordHit {
  const ReviewWordHit({required this.at, required this.word, required this.kind, required this.sentence});

  /// 这句话从第几秒开始。
  final double at;

  /// 命中的词（原样，用来在句子里标出来）。
  final String word;
  final ReviewWordKind kind;

  /// 整句话（带标点）。
  final String sentence;
}

String _plain(String s) => s.toLowerCase().replaceAll(RegExp(r'\s+'), '');

/// 在台词里找敏感说法。[lines] 是一句一句的（开始时间、带标点的文字）；[ignored] 是用户点过“不算”的词。
/// 同一句里同一种只报一次（报最先出现的词），一句里有几种分别报。
List<ReviewWordHit> findReviewWords(List<(double, String)> lines, {Set<String> ignored = const {}}) {
  final ignore = {for (final w in ignored) _plain(w)};
  final hits = <ReviewWordHit>[];
  for (final (at, sentence) in lines) {
    var text = _plain(sentence);
    for (final ok in reviewWordExceptions) {
      text = text.replaceAll(ok, '＿' * ok.length);
    }
    final found = <ReviewWordKind, (int, String)>{};
    void take(ReviewWordKind kind, int index, String word) {
      if (ignore.contains(_plain(word))) return;
      final had = found[kind];
      if (had == null || index < had.$1) found[kind] = (index, word);
    }

    for (final MapEntry(key: kind, value: words) in reviewWords.entries) {
      for (final w in words) {
        final i = text.indexOf(_plain(w));
        if (i >= 0) take(kind, i, _original(sentence, w));
      }
    }
    for (final m in _promisePattern.allMatches(text)) {
      take(ReviewWordKind.promise, m.start, _original(sentence, m.group(0)!));
    }
    final ordered = found.entries.toList()..sort((a, b) => a.value.$1.compareTo(b.value.$1));
    for (final e in ordered) {
      hits.add(ReviewWordHit(at: at, word: e.value.$2, kind: e.key, sentence: sentence.trim()));
    }
  }
  return hits;
}

/// [word] 在原句里的样子（识别结果里数字和字母之间常有空格：“50 %”“V X”），找不到时用词表里的写法。
String _original(String sentence, String word) {
  final chars = _plain(word).split('');
  final pattern = RegExp(chars.map(RegExp.escape).join(r'\s*'), caseSensitive: false);
  return pattern.firstMatch(sentence)?.group(0) ?? word;
}

// ───────────────────────── 定出问题 ─────────────────────────

/// 一个视频（或音频）的基本信息：从 ffprobe 来，App 里拼好交进来。
class ReviewMedia {
  const ReviewMedia({
    required this.duration,
    required this.hasVideo,
    required this.hasAudio,
    this.width,
    this.height,
    this.fps,
    this.videoBitRate,
    this.videoCodec,
    this.colorTransfer,
    this.tags = const {},
  });

  final double duration;
  final bool hasVideo;
  final bool hasAudio;

  /// 显示出来的宽高（已经按旋转转正）。
  final int? width;
  final int? height;
  final double? fps;
  final int? videoBitRate;
  final String? videoCodec;
  final String? colorTransfer;

  /// 文件里的说明信息（ffprobe 的 format tags，键名小写）。
  final Map<String, String> tags;

  bool get portrait => (width ?? 0) < (height ?? 0);
  HdrTransfer? get hdr => HdrTransfer.of(colorTransfer);
}

/// 问题有三种：能一键修的、要你看看的（软件改不了，例如口播里的说法）、知道就行的。
enum ReviewLevel { fix, look, info }

/// 问题是哪一种（修的时候按它决定怎么修）。
enum ReviewKind {
  loud,
  quiet,
  peak,
  uneven,
  headSilence,
  earlyPause,
  headBlack,
  headFreeze,
  tailBlack,
  tailFreeze,
  platformMark,
  location,
  hdr,
  noSound,
  lowQuality,
  lowFps,
  words,
  landscape,
}

/// 查出来的一个问题。
class ReviewIssue {
  const ReviewIssue({
    required this.kind,
    required this.level,
    required this.title,
    this.detail = '',
    this.action,
    this.cut,
    this.hits = const [],
    this.gain,
  });

  final ReviewKind kind;
  final ReviewLevel level;

  /// 一句话说是什么问题：“声音太响”。
  final String title;

  /// 再说清楚一点：“发出去会被平台整体压小，听着发挤”。
  final String detail;

  /// 修的话做什么：“调到正常音量”（只有能修的有）。
  final String? action;

  /// 修的时候剪掉哪一段（开头、结尾、开头的长停顿）。
  final ReviewSpan? cut;

  /// 口播里的敏感说法（[ReviewKind.words]）。
  final List<ReviewWordHit> hits;

  /// 音量要调多少分贝（声音太响、太小时）。
  final double? gain;

  bool get fixable => level == ReviewLevel.fix;
}

/// 声音统一到的响度（和觅音的“音量统一”一样）、峰值上限。
const double kReviewLoudness = -16;
const double kReviewPeak = -1.5;

/// 低于它算太小、高于它算太响（LUFS）。
const double kReviewQuiet = -19;
const double kReviewLoud = -11;

/// 峰值高于它算有爆音风险（dBTP）：平台转码后容易破音。
const double kReviewPeakRisk = -0.5;

/// 忽大忽小：响度范围超过它（LU）。
const double kReviewUneven = 15;

/// 前几秒里停顿超过它（秒）算太长：前几秒最容易被划走。
const double kReviewEarlyWindow = 8;
const double kReviewEarlyPause = 1.5;

/// 剪开头、结尾、停顿时两边留一点，不贴着说话。
const double _pad = 0.15;

String _secs(double s) => s < 10 ? s.toStringAsFixed(1) : s.round().toString();

/// 定出问题。[sound] 是 [parseReviewSound] 的结果，[head]、[tail] 是开头、结尾画面的结果；
/// [hits] 是口播里找到的敏感说法（还没听或没法听时为空）。[soundChecked] 为 false 是声音没查成，不能说成“没有声音”。
/// 返回顺序：能修的、要你看的、知道就行的。
List<ReviewIssue> reviewIssues(
  ReviewMedia m, {
  ReviewSignals sound = const ReviewSignals(),
  ReviewSignals head = const ReviewSignals(),
  ReviewSignals tail = const ReviewSignals(),
  List<ReviewWordHit> hits = const [],
  bool soundChecked = true,
}) {
  final out = <ReviewIssue>[];
  final d = m.duration;

  // 声音。
  final lufs = sound.loudness;
  if (m.hasAudio && !soundChecked) {
    // 不知道有没有问题，由调用的地方说“声音没查成”。
  } else if (!m.hasAudio || lufs == null) {
    out.add(
      ReviewIssue(
        kind: ReviewKind.noSound,
        level: ReviewLevel.look,
        title: '没有声音',
        detail: m.hasAudio ? '整条都没声音，看看是不是忘了开麦' : '文件里没有声音，看看是不是导出时漏了',
      ),
    );
  } else {
    final peakRisk = (sound.truePeak ?? -99) > kReviewPeakRisk;
    if ((sound.range ?? 0) > kReviewUneven) {
      out.add(
        const ReviewIssue(
          kind: ReviewKind.uneven,
          level: ReviewLevel.fix,
          title: '声音忽大忽小',
          detail: '有的地方听不清、有的地方震耳朵',
          action: '拉平到正常音量',
        ),
      );
    } else if (lufs > kReviewLoud) {
      out.add(
        ReviewIssue(
          kind: ReviewKind.loud,
          level: ReviewLevel.fix,
          title: '声音太响',
          detail: '发出去会被平台整体压小，听着发挤',
          action: '调到正常音量',
          gain: kReviewLoudness - lufs,
        ),
      );
    } else if (lufs < kReviewQuiet) {
      out.add(
        ReviewIssue(
          kind: ReviewKind.quiet,
          level: ReviewLevel.fix,
          title: '声音偏小',
          detail: '比大多数视频小一截，刷到时听不清',
          action: '调到正常音量',
          gain: kReviewLoudness - lufs,
        ),
      );
    } else if (peakRisk) {
      out.add(
        const ReviewIssue(
          kind: ReviewKind.peak,
          level: ReviewLevel.fix,
          title: '有爆音风险',
          detail: '声音最响的地方顶到头了，平台转码后可能破音',
          action: '压住最响的地方，别的不动',
        ),
      );
    }
  }

  // 开头：没声音、黑屏、定住，从 0 秒连着的才算；剪到三者里最晚结束的那个。
  ReviewSpan? fromZero(List<ReviewSpan> spans, double min) =>
      spans.where((s) => s.$1 <= 0.1 && s.$2 - s.$1 >= min && s.$2 < d - 1).firstOrNull;
  final headSilence = m.hasAudio && lufs != null ? fromZero(sound.silences, 0.8) : null;
  final headBlack = m.hasVideo ? fromZero(head.blacks, 0.2) : null;
  final headFreeze = m.hasVideo ? fromZero(head.freezes, 1.0) : null;
  if (headBlack != null) {
    out.add(
      ReviewIssue(
        kind: ReviewKind.headBlack,
        level: ReviewLevel.fix,
        title: '开头 ${_secs(headBlack.$2)} 秒黑屏',
        detail: '刷到时先看见一片黑，容易被划走',
        action: '剪掉',
        cut: (0, headBlack.$2),
      ),
    );
  } else if (headFreeze != null) {
    out.add(
      ReviewIssue(
        kind: ReviewKind.headFreeze,
        level: ReviewLevel.fix,
        title: '开头 ${_secs(headFreeze.$2)} 秒画面不动',
        detail: '像是卡住了，容易被划走',
        action: '剪掉',
        cut: (0, math.max(0, headFreeze.$2 - 0.05)),
      ),
    );
  }
  if (headSilence != null) {
    final picture = headBlack?.$2 ?? headFreeze?.$2 ?? 0;
    // 黑屏、定格已经把这段剪了的不再单独报。
    if (headSilence.$2 - _pad > picture + 0.3) {
      out.add(
        ReviewIssue(
          kind: ReviewKind.headSilence,
          level: ReviewLevel.fix,
          title: '开头 ${_secs(headSilence.$2)} 秒没声音',
          detail: '前几秒最容易被划走，开口越早越好',
          action: '剪掉，留一点点气口',
          cut: (0, headSilence.$2 - _pad),
        ),
      );
    }
  }

  // 开头几秒里的长停顿（不贴着 0 秒的）：剪掉中间，两边各留一点。
  if (m.hasAudio && lufs != null) {
    final pause = sound.silences
        .where((s) => s.$1 > 0.1 && s.$1 < kReviewEarlyWindow && s.$2 - s.$1 >= kReviewEarlyPause && s.$2 < d - 1)
        .firstOrNull;
    if (pause != null) {
      out.add(
        ReviewIssue(
          kind: ReviewKind.earlyPause,
          level: ReviewLevel.fix,
          title: '开头停顿太长',
          detail: '第 ${_secs(pause.$1)}～${_secs(pause.$2)} 秒有 ${_secs(pause.$2 - pause.$1)} 秒没声音，前几秒最容易被划走',
          action: '剪掉停顿',
          cut: (pause.$1 + _pad, pause.$2 - _pad),
        ),
      );
    }
  }

  // 结尾：黑屏、定住到最后的才算（只是没声音不算：片尾画面还在动，常常是故意的）。
  ReviewSpan? toEnd(List<ReviewSpan> spans, double min) =>
      spans.where((s) => s.$2 >= d - 0.15 && s.$2 - s.$1 >= min && s.$1 > 1).lastOrNull;
  final tailBlack = m.hasVideo ? toEnd(tail.blacks, 0.2) : null;
  final tailFreeze = m.hasVideo ? toEnd(tail.freezes, 1.5) : null;
  if (tailBlack != null) {
    out.add(
      ReviewIssue(
        kind: ReviewKind.tailBlack,
        level: ReviewLevel.fix,
        title: '结尾 ${_secs(d - tailBlack.$1)} 秒黑屏',
        detail: '看完最后一眼是黑的，也会拉低完播',
        action: '剪掉',
        cut: (tailBlack.$1, d),
      ),
    );
  } else if (tailFreeze != null) {
    // 定住的那段里还在说话就不剪（例如最后一张图上说结束语）。
    final quiet = sound.silences.any((s) => s.$1 <= tailFreeze.$1 + 0.3 && s.$2 >= d - 0.15);
    if (quiet || !m.hasAudio) {
      out.add(
        ReviewIssue(
          kind: ReviewKind.tailFreeze,
          level: ReviewLevel.fix,
          title: '结尾 ${_secs(d - tailFreeze.$1)} 秒画面不动、没声音',
          detail: '像是卡住了，看的人会直接划走',
          action: '剪掉',
          cut: (tailFreeze.$1 + 0.05, d),
        ),
      );
    }
  }

  // 文件里的信息。
  final platform = reviewPlatformMark(m.tags);
  if (platform != null) {
    out.add(
      ReviewIssue(
        kind: ReviewKind.platformMark,
        level: ReviewLevel.fix,
        title: '带着$platform的视频编号',
        detail: '从$platform下载的文件都有，重发可能被认成搬运',
        action: '清掉',
      ),
    );
  }
  if (reviewHasLocation(m.tags)) {
    out.add(
      const ReviewIssue(
        kind: ReviewKind.location,
        level: ReviewLevel.fix,
        title: '带着拍摄地点',
        detail: '文件里记着在哪儿拍的，别人下载就能看到',
        action: '清掉',
      ),
    );
  }

  // 画面。
  if (m.hasVideo) {
    if (m.hdr != null) {
      out.add(
        const ReviewIssue(
          kind: ReviewKind.hdr,
          level: ReviewLevel.fix,
          title: 'HDR 视频',
          detail: '手机默认拍的 HDR，发到平台常常发灰、发白',
          action: '转成普通画面',
        ),
      );
    }
    final quality = reviewLowQuality(m);
    if (quality != null) {
      out.add(ReviewIssue(kind: ReviewKind.lowQuality, level: ReviewLevel.look, title: '画质偏低', detail: quality));
    }
    final fps = m.fps;
    if (fps != null && fps > 1 && fps < 23) {
      out.add(
        ReviewIssue(
          kind: ReviewKind.lowFps,
          level: ReviewLevel.look,
          title: '帧率太低',
          detail: '每秒只有 ${fps.round()} 帧，看着一卡一卡的',
        ),
      );
    }
    if (!m.portrait && (m.width ?? 0) > 0) {
      out.add(
        ReviewIssue(
          kind: ReviewKind.landscape,
          level: ReviewLevel.info,
          title: '横屏',
          detail: '${m.width}×${m.height}，发抖音、视频号会上下留黑边',
        ),
      );
    }
  }

  if (hits.isNotEmpty) {
    out.add(
      ReviewIssue(
        kind: ReviewKind.words,
        level: ReviewLevel.look,
        title: '口播里 ${hits.length} 处敏感说法',
        detail: '可能被限流，改口播或字幕',
        hits: hits,
      ),
    );
  }

  out.sort((a, b) => a.level.index.compareTo(b.level.index));
  return out;
}

/// 文件里带着哪个平台的视频编号（抖音下载的文件 comment 里是 `vid:v0200fg…`）；没有时为 null。
String? reviewPlatformMark(Map<String, String> tags) {
  for (final e in tags.entries) {
    final k = e.key.toLowerCase(), v = e.value.toLowerCase();
    if ((k == 'comment' || k == 'description') && RegExp(r'^vid:v\w{10,}').hasMatch(v.trim())) return '抖音';
  }
  return null;
}

/// 文件里记着拍摄地点（iPhone 的 `com.apple.quicktime.location.ISO6709`、安卓的 `location`）。
bool reviewHasLocation(Map<String, String> tags) =>
    tags.keys.any((k) => k.toLowerCase().contains('location') && !k.toLowerCase().contains('accuracy'));

/// 画质偏低的说法；不低时为 null。按短边和码率估：720p 低于 1.5 Mbps、1080p 低于 2.5 Mbps
/// （H.265 按六成算），短边不到 720 的直接算低。
String? reviewLowQuality(ReviewMedia m) {
  final w = m.width, h = m.height;
  if (w == null || h == null || w <= 0 || h <= 0) return null;
  final short = math.min(w, h);
  final size = '$w×$h';
  if (short < 720) return '$size，尺寸太小，发出去会糊；有原片就用原片';
  final rate = m.videoBitRate;
  if (rate == null) return null;
  final hevc = const {'hevc', 'h265', 'av1', 'vp9'}.contains(m.videoCodec);
  final floor = (short >= 1080 ? 2.5e6 : 1.5e6) * (hevc ? 0.6 : 1);
  if (rate >= floor) return null;
  return '$size · ${(rate / 1e6).toStringAsFixed(1)} Mbps，像是平台压过的版本，有原片就用原片';
}

/// 一个文件的结论：能修几处、要你看几处。
extension ReviewCounts on List<ReviewIssue> {
  int get fixCount => where((i) => i.fixable).length;
  int get lookCount => where((i) => i.level == ReviewLevel.look).length;

  /// 没有要修、要看的：可以发。
  bool get clean => fixCount == 0 && lookCount == 0;
}

// ───────────────────────── 修 ─────────────────────────

/// 成品叫 `名字_审过.mp4`。
const String reviewOutputSuffix = '审过';

/// 修好的文件存成什么格式：MP4、MOV、M4V 照旧，别的（MKV、AVI、WebM…）换成 MP4，平台都收。
String reviewOutputExtension(String input) {
  final ext = p.extension(input).toLowerCase();
  return const {'.mp4', '.mov', '.m4v'}.contains(ext) ? ext : '.mp4';
}

/// 成品路径：`名字_审过.mp4`，重名时 `名字_审过_1.mp4`。
String reviewOutputPath(String input, String folder, {required bool Function(String) taken}) {
  final ext = reviewOutputExtension(input);
  final base = '${p.basenameWithoutExtension(input)}_$reviewOutputSuffix';
  var candidate = p.join(folder, '$base$ext');
  for (var i = 1; taken(candidate) || p.equals(candidate, input); i++) {
    candidate = p.join(folder, '${base}_$i$ext');
  }
  return candidate;
}

final RegExp _outputStem = RegExp('_$reviewOutputSuffix(_\\d+)?\$');

/// 是不是审片修好的成品（再拖进来时跳过：存放位置就是素材文件夹时，不把上次的成品再审一遍）。
bool isReviewOutput(String path) => _outputStem.hasMatch(p.basenameWithoutExtension(path));

/// 怎么修一个文件：把勾上的问题合成一次 FFmpeg。
///
/// * 要剪（开头、结尾、开头的长停顿）或转 HDR 时画面重新编码（H.264，画质 CRF 18）；不用时画面原样拷过去，几秒就好；
/// * 调音量、压峰值时声音重新编码（AAC 192k），不用时原样拷；
/// * 清视频编号、拍摄地点时去掉文件里的说明信息（画面方向不受影响）。
class ReviewFix {
  ReviewFix(this.input, this.media, List<ReviewIssue> chosen, {this.sourceCodec})
    : issues = [
        for (final i in chosen)
          if (i.fixable) i,
      ];

  /// 原片路径。
  final String input;
  final ReviewMedia media;
  final List<ReviewIssue> issues;

  /// 原片画面的编码名（换容器时判断能不能原样拷）。
  final String? sourceCodec;

  bool _has(ReviewKind k) => issues.any((i) => i.kind == k);

  /// 留下的段（剪了东西时）；不剪时为 null。
  late final List<ReviewSpan>? keep = () {
    final cuts = _join([for (final i in issues) ?i.cut]);
    if (cuts.isEmpty) return null;
    final d = media.duration;
    final keep = <ReviewSpan>[];
    var at = 0.0;
    for (final c in cuts) {
      if (c.$1 - at > 0.05) keep.add((at, math.min(c.$1, d)));
      at = math.max(at, c.$2);
    }
    if (d - at > 0.05) keep.add((at, d));
    return keep.isEmpty ? null : keep;
  }();

  /// 剪完多长（秒）。
  double get duration => keep == null ? media.duration : keep!.fold(0.0, (s, k) => s + k.$2 - k.$1);

  /// 声音要怎么处理；不动时为 null。
  String? get soundFilter {
    if (!media.hasAudio) return null;
    final limit = math.pow(10, kReviewPeak / 20).toStringAsFixed(3);
    final limiter = 'alimiter=limit=$limit:attack=5:release=60:level=false:latency=true';
    if (_has(ReviewKind.uneven)) {
      return 'loudnorm=I=$kReviewLoudness:TP=$kReviewPeak:LRA=7,aresample=48000';
    }
    final gain = issues.where((i) => i.gain != null).firstOrNull?.gain;
    if (gain != null) return 'volume=${gain.toStringAsFixed(2)}dB,$limiter';
    if (_has(ReviewKind.peak)) return limiter;
    return null;
  }

  /// 画面要重新编码。
  bool get encodeVideo => media.hasVideo && (keep != null || _has(ReviewKind.hdr) || (_changesContainer && !_copyable));

  bool get encodeAudio => media.hasAudio && (keep != null || soundFilter != null || _changesContainer);

  bool get _stripInfo => _has(ReviewKind.platformMark) || _has(ReviewKind.location);

  /// 换了容器（MKV、AVI 之类存成 MP4）。
  bool get _changesContainer => reviewOutputExtension(input) != p.extension(input).toLowerCase();

  bool get _copyable => const {'h264', 'hevc', 'mpeg4', 'av1'}.contains(sourceCodec);

  /// 滤镜脚本（写进临时文件，用 `-/filter_complex` 读）；画面、声音都原样拷时为 null。
  String? filterScript() {
    final parts = <String>[];
    final k = keep;
    final hdr = _has(ReviewKind.hdr) ? media.hdr : null;
    final video = encodeVideo;
    final audio = encodeAudio;
    if (!video && !audio) return null;
    final vPost = [if (hdr != null) hdrToSdrFilter(hdr), 'format=yuv420p'].join(',');
    final aPost = soundFilter;
    if (k != null && k.length > 1) {
      // 剪成几段再接起来。
      final buf = StringBuffer();
      for (final (i, s) in k.indexed) {
        final range = 'start=${s.$1.toStringAsFixed(3)}:end=${s.$2.toStringAsFixed(3)}';
        if (video) buf.write('[0:v:0]trim=$range,setpts=PTS-STARTPTS[v$i];');
        if (audio) buf.write('[0:a:0]atrim=$range,asetpts=PTS-STARTPTS[a$i];');
      }
      for (var i = 0; i < k.length; i++) {
        if (video) buf.write('[v$i]');
        if (audio) buf.write('[a$i]');
      }
      buf.write('concat=n=${k.length}:v=${video ? 1 : 0}:a=${audio ? 1 : 0}');
      buf.write(video && audio ? '[vc][ac];' : (video ? '[vc];' : '[ac];'));
      parts.add(buf.toString());
      if (video) parts.add('[vc]$vPost[vout]');
      if (audio) parts.add('[ac]${aPost ?? 'anull'}[aout]');
    } else {
      final range = k == null ? null : 'start=${k.single.$1.toStringAsFixed(3)}:end=${k.single.$2.toStringAsFixed(3)}';
      if (video) {
        parts.add('[0:v:0]${range == null ? '' : 'trim=$range,setpts=PTS-STARTPTS,'}$vPost[vout]');
      }
      if (audio) {
        final chain = [if (range != null) 'atrim=$range,asetpts=PTS-STARTPTS', ?aPost].join(',');
        parts.add('[0:a:0]${chain.isEmpty ? 'anull' : chain}[aout]');
      }
    }
    return parts.join(';\n');
  }

  /// FFmpeg 参数。[script] 是 [filterScript] 写成的文件（为 null 时不用）。
  List<String> args(String output, {String? script}) {
    final video = encodeVideo, audio = encodeAudio;
    final mp4 = const {'.mp4', '.mov', '.m4v'}.contains(p.extension(output).toLowerCase());
    return [
      '-y',
      '-loglevel',
      'error',
      '-i',
      input,
      if (script != null) ...['-/filter_complex', script],
      if (media.hasVideo) ...['-map', video && script != null ? '[vout]' : '0:v:0'],
      if (media.hasAudio) ...['-map', audio && script != null ? '[aout]' : '0:a:0'],
      if (media.hasVideo)
        ...(video ? ['-c:v', 'libx264', '-preset', 'medium', '-crf', '18', '-pix_fmt', 'yuv420p'] : ['-c:v', 'copy']),
      if (media.hasAudio) ...(audio ? ['-c:a', 'aac', '-b:a', '192k', '-ar', '48000'] : ['-c:a', 'copy']),
      if (_stripInfo) ...['-map_metadata', '-1'] else ...['-map_metadata', '0'],
      '-map_chapters',
      '-1',
      '-avoid_negative_ts',
      'make_zero',
      '-max_muxing_queue_size',
      '1024',
      if (mp4) ...['-movflags', '+faststart'],
      output,
    ];
  }
}
