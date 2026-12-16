import 'dart:math' as math;

import '../asr/script_align.dart' show loosePinyin, spellingSimilarity;
import '../edit/transcript.dart';
import 'filter.dart';

/// 去口误：口播里说到一半说错、从前面某个字重新说的，把前一遍剪掉，留最后一遍。全靠规则，不用大模型，也不用口播稿。
///
/// 办法：拿本地识别出来的逐字稿按读音比。从某个字起，后面说的和前面不远处说过的几乎一样，前面那一遍就是说错丢掉的。
/// 识别模型常把同一句话两遍写成不同的同音字，所以比读音、平翘舌和前后鼻音不分。
///
/// 正常的排比、强调（“一个管音频一个管视频”）也会重复，怎么分开：真说错重来的，重来之前几乎都停了半秒以上。
/// 停过的，前一遍大半能对上就算；没停的，要开头一连 [_longRun] 个字都一样、整体八成对得上才算。
///
/// 2026-12-16 拿 8 条真口播原片（77 分钟）对着当时精剪定下的删除核过：107 处该删的剪中 91 处；
/// 另外多剪的 4 处，听写出来看都是精剪漏掉的真重说；两条没有口误的一处没剪。
/// 12 万字写好的稿子当没有口误的样本，误碰 2 处。剪不到的多是换了说法重讲、半句废话，那些要听懂意思，规则不管。

/// 一处说错重来：前一遍从 [start] 说到 [end]（重来的那一遍开口的地方），单位秒。
class Retake {
  const Retake({
    required this.start,
    required this.end,
    required this.before,
    required this.lastDropped,
    required this.dropped,
    required this.kept,
  });

  final double start;
  final double end;

  /// 前一遍开口之前那个字的开始时间、前一遍最后一个字的开始时间：找剪口时不越过它们。
  final double before;
  final double lastDropped;

  /// 剪掉的那一遍说的字，和留下的那一遍开头说的字。
  final String dropped;
  final String kept;

  double get seconds => end - start;
}

/// 重来之前停了这么久（秒，两个字开口的间隔）算停过。
const double _pause = 0.5;

/// 没停过时，开头要一连这么多个字都一样。
const int _longRun = 7;

/// 往回找多少个字。
const int _lookBack = 70;

/// 前一遍至少这么多个字：更短的重复（“一步一步”“真的真的”）多半是正常说话。
const int _shortest = 4;

/// 找出逐字稿里说错重来的地方，按时间排好、互不重叠。没有逐字时间的逐字稿找不了，返回空。
List<Retake> findRetakes(Transcript transcript) {
  final words = [for (final l in transcript.lines) ...l.words];
  final n = words.length;
  if (n < 2 * _shortest) return const [];
  final keys = [for (final w in words) _key(w.text)];

  final found = <({int from, int to, double score})>[];
  for (var j = _shortest; j < n; j++) {
    final paused = words[j].start - words[j - 1].start >= _pause;
    ({int from, int to, double score})? best;
    for (var i = math.max(0, j - _lookBack); i <= j - _shortest; i++) {
      var run = 0;
      while (i + run < j && j + run < n && _same(keys[i + run], keys[j + run])) {
        run++;
      }
      if (run < (paused ? 3 : _longRun)) continue;
      final length = j - i;
      final matched = _common(keys, i, j, j, math.min(n, j + length + 3));
      final share = matched / length;
      final isRetake = paused ? share >= 0.72 || (share >= 0.5 && run >= 4 && length >= 8) : share >= 0.8;
      if (!isRetake) continue;
      final score = matched * share;
      if (best == null || score > best.score) best = (from: i, to: j, score: score);
    }
    if (best != null) found.add(best);
  }

  // 同一处会从好几个字找到：留对得最多的。连着错两三遍的是几段首尾相接，各留各的。
  found.sort((a, b) {
    final c = b.score.compareTo(a.score);
    return c != 0 ? c : a.from.compareTo(b.from);
  });
  final picked = <({int from, int to, double score})>[];
  for (final f in found) {
    if (picked.every((p) => f.to <= p.from || f.from >= p.to)) picked.add(f);
  }
  picked.sort((a, b) => a.from.compareTo(b.from));

  String text(int from, int to) => joinSpokenWords([for (final w in words.sublist(from, to)) w.text]);
  return [
    for (final r in picked)
      Retake(
        start: words[r.from].start,
        end: words[r.to].start,
        before: r.from == 0 ? 0 : words[r.from - 1].start,
        lastDropped: words[r.to - 1].start,
        dropped: text(r.from, r.to),
        kept: text(r.to, math.min(n, r.to + (r.to - r.from))),
      ),
  ];
}

/// 把逐字的词连成一句：英文单词两边留空格，汉字之间不留。
String joinSpokenWords(Iterable<String> words) {
  final b = StringBuffer();
  var last = '';
  for (final w in words) {
    if (w.isEmpty) continue;
    if (last.isNotEmpty && (_latin.hasMatch(w) || _latin.hasMatch(last))) b.write(' ');
    b.write(w);
    last = w;
  }
  return b.toString();
}

/// 从有声段 [segments] 里去掉说错的那几遍。识别给的时间有几十到一百毫秒的误差，剪口放在附近最安静的地方。
List<VoiceSegment> dropRetakes(
  List<VoiceSegment> segments,
  List<Retake> retakes, {
  required List<double> rms,
  required int sampleRate,
}) {
  if (retakes.isEmpty || segments.isEmpty) return segments;
  final hop = filterHopLength(sampleRate) / sampleRate;
  // 开口前后找剪口：不早于上一个字开口后 0.08 秒，最多往前 0.25 秒、往后 0.04 秒。
  double seam(double previous, double start) =>
      quietestFrame(rms, hop, math.max(previous + 0.08, start - 0.25), start + 0.04, start);
  var kept = segments;
  for (final r in retakes) {
    final from = r.start <= 0 ? 0.0 : seam(r.before, r.start), to = seam(r.lastDropped, r.end);
    if (to <= from) continue;
    kept = [
      for (final (s, e) in kept)
        if (e <= from || s >= to)
          (s, e)
        else ...[
          // 剪剩下的碎片（不到 0.12 秒）是剪口边上的保护时长，不是说话。
          if (from - s >= _sliver) (s, from),
          if (e - to >= _sliver) (to, e),
        ],
    ];
  }
  return kept;
}

const double _sliver = 0.12;

/// 两段话按读音最多能按顺序对上几个字：[a, aEnd) 和 [b, bEnd)。
int _common(List<String> keys, int a, int aEnd, int b, int bEnd) {
  final m = bEnd - b;
  var previous = List.filled(m + 1, 0);
  for (var i = a; i < aEnd; i++) {
    final row = List.filled(m + 1, 0);
    for (var k = 0; k < m; k++) {
      row[k + 1] = _same(keys[i], keys[b + k]) ? previous[k] + 1 : math.max(previous[k + 1], row[k]);
    }
    previous = row;
  }
  return previous[m];
}

final _cjk = RegExp(r'^[一-鿿]$');
final _latin = RegExp(r'^[A-Za-z0-9.%+\-_]+$');
final _keys = <String, String>{};

/// 一个字的读音；英文单词转小写。汉字前面加个记号，不会和同样拼法的英文单词算成一样。
String _key(String word) => _keys[word] ??= _cjk.hasMatch(word) ? '·${loosePinyin(word)}' : word.toLowerCase();

/// 读音一样；英文单词识别得最不稳（同一个名字两遍写法不同），拼写差不多也算。
bool _same(String a, String b) =>
    a == b ||
    (a.length > 2 && b.length > 2 && _latin.hasMatch(a) && _latin.hasMatch(b) && spellingSimilarity(a, b) >= 0.65);
