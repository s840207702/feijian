import 'dart:math' as math;
import 'dart:typed_data';

import 'tongbu_math.dart';

export 'tongbu_math.dart';

/// 机位（5.46.0 叫同步，5.46.1 改名）：几台手机、相机、无线麦同时录同一场，各自开停。按共同的现场声音把每个文件放到同一条时间线上，
/// 每台设备出一条对齐好的文件（起点、长度都一样，没在录的地方黑屏或静音），拖进剪辑软件都放在 0 秒就是齐的。
///
/// 不用 AI：
/// 1. 每个文件算“声音起伏”曲线（[SyncEnvelope]）。
/// 2. 两两比（[syncMatchAll]），允许只重叠一部分；够明显才算一条连线，两处差不多像的标“拿不准”。
/// 3. 从最长的视频出发，沿最可信的连线一个个挂上去（[syncPlace]）：和录音不重叠的片段靠别的机位挂上。
/// 4. 每条连线用只看相位的办法细对到 1/8000 秒，重叠够长的两头各对一次，算出时钟快慢。
///
/// 这里都是纯计算；读声音、跑 FFmpeg 在 App 里。

/// 一条声音：8000 Hz 单声道，按采样点读一段（读到外面的部分补 0）。
abstract interface class SyncAudio {
  /// 一共多少个采样点。
  int get length;

  Float64List read(int from, int count);
}

/// 内存里的一条声音（测试、短素材用）。
class SyncMemoryAudio implements SyncAudio {
  SyncMemoryAudio(this.samples);

  final Float64List samples;

  @override
  int get length => samples.length;

  @override
  Float64List read(int from, int count) {
    final out = Float64List(count);
    for (var i = 0; i < count; i++) {
      final j = from + i;
      if (j >= 0 && j < samples.length) out[i] = samples[j];
    }
    return out;
  }
}

/// 两个文件之间的一条连线：[b] 的开头在 [a] 的第 `match.offset` 秒。
typedef SyncEdge = ({int a, int b, SyncMatch match});

/// 所有文件两两比，留下够可信的连线。同一台设备的前后两段不会重叠，比了也连不上，所以不用先分设备。
/// [progress] 报告比到第几对。
List<SyncEdge> syncMatchAll(List<Float32List> envs, {void Function(int done, int total)? progress}) {
  final spectra = SyncSpectra();
  final edges = <SyncEdge>[];
  final total = envs.length * (envs.length - 1) ~/ 2;
  var done = 0;
  for (var i = 0; i < envs.length; i++) {
    for (var j = i + 1; j < envs.length; j++) {
      final m = syncMatch(envs[i], envs[j], spectra: spectra, ida: i, idb: j);
      if (m != null) edges.add((a: i, b: j, match: m));
      progress?.call(++done, total);
    }
  }
  return edges;
}

/// 子文件和父文件的时间换算：父文件第 `a + b × t` 秒 = 子文件第 t 秒。[b] 是两台设备的时钟快慢比。
typedef SyncMap = ({double a, double b});

const double _win = 4.0, _search = 0.06;

/// 子文件 [child] 的第 [tc] 秒在父文件 [parent] 里是第几秒（粗略位置：子文件开头在父文件第 [offset] 秒）。对不了返回 null。
double? _refine(SyncAudio parent, SyncAudio child, double offset, double tc) {
  const sr = kSyncSampleRate;
  final c0 = (tc * sr).round();
  final pad = (_search * sr).round();
  final r0 = ((offset + tc) * sr).round() - pad;
  // 窗口不超出两边文件：重叠只有几秒时缩短窗口，至少 1 秒。
  final count = math.min((_win * sr).round(), math.min(child.length - c0, parent.length - r0 - 2 * pad));
  if (c0 < 0 || count < sr || r0 < 0) return null;
  final ref = parent.read(r0, count + 2 * pad);
  final seg = Float64List(count + 2 * pad)..setRange(pad, pad + count, child.read(c0, count));
  final d = syncGccPhat(ref, seg, pad);
  return (r0 + pad + d) / sr;
}

/// 在粗略位置 [offset] 附近细对：重叠的开头对一次；重叠够长时结尾再对一次，算出时钟快慢。
/// 细对失败时按粗略位置、不拉伸。
SyncMap syncRefine(SyncAudio parent, SyncAudio child, double offset) {
  final dp = parent.length / kSyncSampleRate, dc = child.length / kSyncSampleRate;
  final ov0 = math.max(0.0, -offset), ov1 = math.min(dc, dp - offset);
  final head = ov0 + 0.3, tail = ov1 - _win - 0.3;
  final h = _refine(parent, child, offset, head);
  if (h == null) return (a: offset, b: 1.0);
  if (tail - head > 8) {
    final t = _refine(parent, child, offset, tail);
    if (t != null) {
      final b = (t - h) / (tail - head);
      // 差出千分之二以上不是时钟问题，是对错了一头：不拉伸。
      if ((b - 1).abs() <= 0.002) return (a: h - b * head, b: b);
    }
  }
  return (a: h - head, b: 1.0);
}

/// 一个文件放在时间线上的哪里：时间线第 `start + scale × t` 秒 = 文件第 t 秒。
/// [choices] 有两个时是“拿不准”的：两处都像，[chosen] 是现在用的那处（时间线上的起点）。
class SyncPlace {
  const SyncPlace({
    required this.start,
    required this.scale,
    this.parent,
    this.choices = const [],
    this.chosen = 0,
    this.score = 0,
  });

  final double start;
  final double scale;

  /// 靠哪个文件挂上来的；基准文件是 null。
  final int? parent;
  final List<double> choices;
  final int chosen;

  /// 连线的可信度（越大越可信）。
  final double score;

  bool get unsure => choices.length > 1;

  SyncPlace shifted(double by) => SyncPlace(
    start: start - by,
    scale: scale,
    parent: parent,
    choices: [for (final c in choices) c - by],
    chosen: chosen,
    score: score,
  );
}

/// 挂好以后的结果：[places] 和文件一一对应，没对上的（或用户不要的）是 null。时间线从最早的文件开头算起。
class SyncLayout {
  const SyncLayout(this.places, this.reference);

  final List<SyncPlace?> places;

  /// 基准文件（最长的视频）。
  final int reference;

  /// 时间线多长（秒）：最晚结束的文件。
  double total(List<double> durations) {
    var end = 0.0;
    for (final (i, p) in places.indexed) {
      if (p != null) end = math.max(end, p.start + p.scale * durations[i]);
    }
    return end;
  }
}

/// 能当骨架的文件至少多长：长录音里很少有整段重复的内容，比出来的位置靠得住。
const double kSyncAnchorSeconds = 20;

/// 把文件挂到时间线上，分两步：
///
/// 1. 骨架：从最长的视频出发，只用“两头都至少 20 秒、而且有把握”的连线，每次挑最可信的一条，把没挂的挂上去。
/// 2. 短片段最后挂：把它和所有已挂上的文件比出来的位置都算一遍，挨得近的归成一处、分数相加；
///    最高的一处明显胜出就放那；第二处也差不多（同一句话说了两遍），标“拿不准”，两处都给用户挑。
///    短片段如果先挂，会拿它当桥把别的文件挂错地方（它在两处都像）。
///
/// 3. 录音设备的时钟快慢，按和它重叠最长的视频再量一遍（挂上去时用的那条连线可能只重叠几秒，量不准），
///    用量好的快慢重挂一遍：靠这条录音挂上的片段才不会差出几毫秒。
///
/// [choices] 是用户在拿不准的文件上选的第几处，[dropped] 是用户不要的。
SyncLayout syncPlace({
  required List<SyncAudio> audio,
  required List<bool> video,
  required List<SyncEdge> edges,
  Map<int, int> choices = const {},
  Set<int> dropped = const {},
}) {
  final first = _place(audio, video, edges, choices, dropped, const {});
  final scales = <int, double>{};
  double sec(int i) => audio[i].length / kSyncSampleRate;
  for (final (c, pc) in first.places.indexed) {
    if (pc == null || video[c]) continue;
    int? best;
    var most = 12.0; // 至少重叠 12 秒才量得准
    for (final (q, pq) in first.places.indexed) {
      if (pq == null || !video[q]) continue;
      final overlap = math.min(pc.start + pc.scale * sec(c), pq.start + sec(q)) - math.max(pc.start, pq.start);
      if (overlap > most) {
        most = overlap;
        best = q;
      }
    }
    if (best == null) continue;
    final map = syncRefine(audio[best], audio[c], pc.start - first.places[best]!.start);
    if (map.b != 1.0) scales[c] = map.b;
  }
  return scales.isEmpty ? first : _place(audio, video, edges, choices, dropped, scales);
}

/// [scales]：已经量好的录音时钟快慢，挂它和靠它挂的文件时用。
SyncLayout _place(
  List<SyncAudio> audio,
  List<bool> video,
  List<SyncEdge> edges,
  Map<int, int> choices,
  Set<int> dropped,
  Map<int, double> scales,
) {
  final n = audio.length;
  final live = [
    for (var i = 0; i < n; i++)
      if (!dropped.contains(i)) i,
  ];
  if (live.isEmpty) return SyncLayout(List.filled(n, null), -1);
  int longest(Iterable<int> ids) => ids.reduce((x, y) => audio[y].length > audio[x].length ? y : x);
  final usable = [
    for (final e in edges)
      if (!dropped.contains(e.a) && !dropped.contains(e.b)) e,
  ];
  // 从连上的文件最多的那一组里挑起点（一样多比连线分数）：混进一个毫不相干、又最长的视频时，
  // 不能拿它当起点，把别的都挂不上（审查 R07）。互不相连的几组不硬拼，只放这一组，别的算没对上。
  final group = {for (final i in live) i: i};
  int root(int i) => group[i] == i ? i : (group[i] = root(group[i]!));
  for (final e in usable) {
    group[root(e.a)] = root(e.b);
  }
  final members = <int, List<int>>{}, weight = <int, double>{};
  for (final i in live) {
    (members[root(i)] ??= []).add(i);
  }
  for (final e in usable) {
    weight[root(e.a)] = (weight[root(e.a)] ?? 0) + e.match.score;
  }
  final best = members.keys.reduce((x, y) {
    final c = members[y]!.length.compareTo(members[x]!.length);
    return c > 0 || (c == 0 && (weight[y] ?? 0) > (weight[x] ?? 0)) ? y : x;
  });
  final videos = members[best]!.where((i) => video[i]);
  final ref = longest(videos.isEmpty ? members[best]! : videos);
  final places = List<SyncPlace?>.filled(n, null);
  places[ref] = const SyncPlace(start: 0, scale: 1);
  bool anchor(int i) => audio[i].length >= kSyncAnchorSeconds * kSyncSampleRate;

  // c 的开头在 p 的第几秒（match.offset 是 b 的开头在 a 的第几秒）。
  double offsetOf(SyncEdge e, int p, double o) => e.a == p ? o : -o;

  SyncPlace attach(int p, int c, double offset, {List<double> choices = const [], int chosen = 0, double score = 0}) {
    final parent = places[p]!;
    final map = syncRefine(audio[p], audio[c], offset);
    return SyncPlace(
      start: parent.start + parent.scale * map.a,
      // 视频的时钟就是时间线的时钟（视频不拉伸）；录音按量出来的快慢。
      scale: video[c] ? 1.0 : (scales[c] ?? parent.scale * map.b),
      parent: p,
      choices: choices,
      chosen: chosen,
      score: score,
    );
  }

  // 1. 骨架。
  if (anchor(ref)) {
    while (true) {
      (SyncEdge, int, int)? best;
      for (final e in usable) {
        if (e.match.alternative != null || !anchor(e.a) || !anchor(e.b)) continue;
        for (final (p, c) in [(e.a, e.b), (e.b, e.a)]) {
          if (places[p] != null && places[c] == null && (best == null || e.match.score > best.$1.match.score)) {
            best = (e, p, c);
          }
        }
      }
      if (best == null) break;
      final (e, p, c) = best;
      places[c] = attach(p, c, offsetOf(e, p, e.match.offset), score: e.match.score);
    }
  }

  // 2. 剩下的（短片段、没连上骨架的），每次挂和已挂文件连线最强的那个。
  while (true) {
    int? next;
    var nextScore = -1.0;
    for (final e in usable) {
      for (final (p, c) in [(e.a, e.b), (e.b, e.a)]) {
        if (places[p] != null && places[c] == null && e.match.score > nextScore) {
          next = c;
          nextScore = e.match.score;
        }
      }
    }
    if (next == null) break;
    final c = next;
    // 每条连线说的位置（时间线上的起点，粗略），拿不准的连线两处都算。
    final votes = <({double at, double score, int parent, double offset})>[];
    for (final e in usable) {
      final p = e.a == c ? e.b : (e.b == c ? e.a : -1);
      if (p < 0 || places[p] == null) continue;
      final pl = places[p]!;
      for (final (o, z) in [
        (e.match.offset, e.match.score),
        if (e.match.alternative != null) (e.match.alternative!, e.match.second),
      ]) {
        final off = offsetOf(e, p, o);
        votes.add((at: pl.start + pl.scale * off, score: z, parent: p, offset: off));
      }
    }
    votes.sort((x, y) => x.at.compareTo(y.at));
    // 挨得近（0.1 秒以内）的归成一处，分数相加；每处用其中最可信的那条连线细对。
    final spots = <({double score, int parent, double offset, double top})>[];
    var group = <({double at, double score, int parent, double offset})>[];
    void flush() {
      if (group.isEmpty) return;
      final top = group.reduce((x, y) => y.score > x.score ? y : x);
      spots.add((
        score: group.fold(0.0, (s, v) => s + v.score),
        parent: top.parent,
        offset: top.offset,
        top: top.score,
      ));
      group = [];
    }

    for (final v in votes) {
      if (group.isNotEmpty && v.at - group.last.at > 0.1) flush();
      group.add(v);
    }
    flush();
    spots.sort((x, y) => y.score.compareTo(x.score));
    final unsure = spots.length > 1 && spots[1].score * kSyncSure > spots[0].score;
    if (!unsure) {
      places[c] = attach(spots[0].parent, c, spots[0].offset, score: spots[0].top);
      continue;
    }
    final two = [for (final s in spots.take(2)) attach(s.parent, c, s.offset, score: s.top)];
    final pick = (choices[c] ?? 0).clamp(0, 1);
    final got = two[pick];
    places[c] = SyncPlace(
      start: got.start,
      scale: got.scale,
      parent: got.parent,
      choices: [for (final t in two) t.start],
      chosen: pick,
      score: got.score,
    );
  }
  final origin = places.whereType<SyncPlace>().map((p) => p.start).reduce(math.min);
  return SyncLayout([for (final p in places) p?.shifted(origin)], ref);
}

// ───────────────────────── 设备、分行 ─────────────────────────

/// 一个文件属于哪台设备：[key] 一样的放进同一行，[name] 是给人看的名字（读不到机型时为 null，之后按“机位 A”“录音”起名）。
///
/// 依据（按顺序）：拖进来的是文件夹、文件分在几个子文件夹里时，子文件夹就是一台设备（[folder]）；
/// 视频里记了机型（iPhone、不少相机会写）的按机型和画面大小；都没有的看文件名开头（IMG、DSC、C0001 的 C）和画面大小。
/// 同一型号的两台手机分不出来也没关系：它们的片段在时间上会叠在一起，[syncLanes] 会自动拆成两行。
({String key, String? name}) syncDevice({
  required String path,
  required bool video,
  Map<String, String> tags = const {},
  int? width,
  int? height,
  String? folder,
}) {
  if (folder != null && folder.isNotEmpty) return (key: 'dir:$folder', name: folder);
  String? tag(List<String> keys) {
    for (final k in keys) {
      for (final e in tags.entries) {
        if (e.key.toLowerCase() == k && e.value.trim().isNotEmpty) return e.value.trim();
      }
    }
    return null;
  }

  final size = width != null && height != null ? '${width}x$height' : '';
  final model = tag(['com.apple.quicktime.model', 'model', 'com.android.model']);
  if (model != null) {
    final make = tag(['com.apple.quicktime.make', 'make', 'com.android.manufacturer']);
    final name = make == null || make == 'Apple' || model.toLowerCase().startsWith(make.toLowerCase())
        ? model
        : '$make $model';
    return (key: 'model:$name:$size:$video', name: name);
  }
  final base = path.split(RegExp(r'[\\/]')).last;
  final stem = base.contains('.') ? base.substring(0, base.lastIndexOf('.')) : base;
  final prefix = RegExp(r'^[^\d]*').stringMatch(stem)!.replaceAll(RegExp(r'[_\-\s]+$'), '').toUpperCase();
  return (key: 'name:$prefix:$size:$video', name: null);
}

/// 时间线上的一行（一台设备）：[files] 按开始时间排好。
class SyncLane {
  const SyncLane(this.name, this.video, this.files);

  final String name;
  final bool video;
  final List<int> files;
}

/// 一个放好的文件，用来分行。
typedef SyncLaneFile = ({int index, String key, String? name, bool video, double start, double end});

/// 按设备分行：同一台设备一行；同一台设备的片段在时间上叠在一起（两台同型号的手机），拆成两行。
/// 先放录音、再放视频，各自按最早开始的排。没名字的视频叫“机位 A”“机位 B”，录音叫“录音”“录音 2”；重名的后面加 2、3。
List<SyncLane> syncLanes(List<SyncLaneFile> files) {
  final byKey = <String, List<SyncLaneFile>>{};
  // 同一台设备（同一个子文件夹）里录音和视频分开成行：一行要么全是视频、要么全是录音（审查 R05）。
  for (final f in files) {
    byKey.putIfAbsent('${f.key}|${f.video}', () => []).add(f);
  }
  final both = {
    for (final f in files)
      if (f.name != null && files.any((g) => g.name == f.name && g.video != f.video)) f.name!,
  };
  final rows = <({String? name, bool video, List<SyncLaneFile> files})>[];
  for (final group in byKey.values) {
    group.sort((x, y) => x.start.compareTo(y.start));
    final subs = <List<SyncLaneFile>>[];
    for (final f in group) {
      final fit = subs.where((s) => s.last.end <= f.start + 0.5).firstOrNull;
      if (fit != null) {
        fit.add(f);
      } else {
        subs.add([f]);
      }
    }
    for (final s in subs) {
      final name = group.first.name;
      // 同一个名字下既有视频又有录音：录音那行叫“相机 录音”。
      final audioOfBoth = name != null && !group.first.video && both.contains(name);
      rows.add((name: audioOfBoth ? '$name 录音' : name, video: group.first.video, files: s));
    }
  }
  rows.sort((x, y) {
    if (x.video != y.video) return x.video ? 1 : -1;
    return x.files.first.start.compareTo(y.files.first.start);
  });
  final used = <String, int>{};
  var letter = 0, audios = 0;
  return [
    for (final r in rows)
      () {
        var name =
            r.name ??
            (r.video ? '机位 ${String.fromCharCode(65 + letter++ % 26)}' : (audios++ == 0 ? '录音' : '录音 $audios'));
        final count = used[name] = (used[name] ?? 0) + 1;
        if (count > 1) name = '$name $count';
        return SyncLane(name, r.video, [for (final f in r.files) f.index]);
      }(),
  ];
}

// ───────────────────────── 出文件 ─────────────────────────

/// 一批成品放进的文件夹名前缀。
const String syncFolderPrefix = '非丨机位导出';

/// 拼屏检查视频的文件名。
const String syncCheckName = '对齐检查.mp4';

/// 文件名里不能用的字符换掉。
String syncFileName(String name) => name.replaceAll(RegExp(r'[\\/:*?"<>|]'), '_').trim();

/// 每一行出的文件名（带扩展名）：换掉不能用的字符以后再去重（不分大小写），也不和 [syncCheckName] 重名，
/// 重的后面加“ 2”“ 3”（审查 R06）。
List<String> syncOutputNames(List<SyncLane> lanes) {
  final taken = {syncCheckName.toLowerCase()};
  return [
    for (final l in lanes)
      () {
        final ext = l.video ? '.mp4' : '.wav';
        final clean = syncFileName(l.name);
        final base = clean.isEmpty ? (l.video ? '机位' : '录音') : clean;
        var name = '$base$ext';
        for (var k = 2; !taken.add(name.toLowerCase()); k++) {
          name = '$base $k$ext';
        }
        return name;
      }(),
  ];
}

/// 读声音给机位对齐用：8000 Hz 单声道 16 位，从文件起点算（中间断了的补静音，采样点就是时间）。
List<String> syncDecodeArgs(String input, String output) => [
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
  '1',
  '-ar',
  '$kSyncSampleRate',
  '-f',
  's16le',
  '-acodec',
  'pcm_s16le',
  output,
];

/// 一行里的一段：[clip] 为 null 是空着（黑屏、静音），否则是第几个片段。[frames] 是画面帧数（录音行就是采样点数），
/// [samples] 是 48000 Hz 的声音采样点数。前后相接，从时间线 0 秒排到结尾，加起来正好是整条时间线。
typedef SyncSegment = ({int? clip, int frames, int samples});

/// 把一行的片段排成“空、片段、空、片段……”，每段长度取整到帧（[fps]，录音行给 48000）。
/// 片段按开始时间给；同一行前一段还没完后一段就开始时（一般是两台没分开），前一段在后一段开头处截断。
List<SyncSegment> syncSegments(
  List<({double start, double duration})> clips, {
  required double fps,
  required double total,
}) {
  int samplesAt(int frame) => (frame * 48000 / fps).round();
  final order = [for (var i = 0; i < clips.length; i++) i]..sort((x, y) => clips[x].start.compareTo(clips[y].start));
  final totalF = (total * fps).round();
  final out = <SyncSegment>[];
  var at = 0;
  void push(int? clip, int to) {
    if (to <= at) return;
    out.add((clip: clip, frames: to - at, samples: samplesAt(to) - samplesAt(at)));
    at = to;
  }

  for (final (k, i) in order.indexed) {
    final c = clips[i];
    final s = math.max(at, (c.start * fps).round());
    var e = math.min(totalF, (c.start * fps).round() + (c.duration * fps).floor());
    if (k + 1 < order.length) e = math.min(e, math.max(s, (clips[order[k + 1]].start * fps).round()));
    push(null, s);
    push(i, e);
  }
  push(null, totalF);
  return out;
}

/// 一个片段怎么读：[pre] 是画面先做的处理（HDR 转普通画面），[tempo] 是声音要快多少（录音设备时钟慢了要加快）。
typedef SyncClipInput = ({bool hasAudio, String? pre, double tempo});

const String _audioFormat = 'aformat=sample_fmts=fltp:sample_rates=48000:channel_layouts=stereo';

/// 一行视频的滤镜：第 i 个片段是第 i 个输入。每段补齐到正好的帧数和采样点数再接起来，后面的段不会挪位置。
/// 输出 `[v]`、`[a]`。
String syncVideoLaneFilter(
  List<SyncSegment> segments,
  List<SyncClipInput> clips, {
  required int width,
  required int height,
  required String fps,
}) {
  final parts = <String>[];
  final labels = StringBuffer();
  for (final (k, s) in segments.indexed) {
    final c = s.clip;
    if (c == null) {
      parts.add('color=c=black:s=${width}x$height:r=$fps,trim=end_frame=${s.frames},setsar=1,format=yuv420p[v$k]');
      parts.add('anullsrc=r=48000:cl=stereo,atrim=end_sample=${s.samples}[a$k]');
    } else {
      final clip = clips[c];
      final pre = clip.pre == null ? '' : '${clip.pre},';
      parts.add(
        '[$c:v]${pre}setpts=PTS-STARTPTS,fps=$fps,'
        'scale=$width:$height:force_original_aspect_ratio=decrease,pad=$width:$height:(ow-iw)/2:(oh-ih)/2:black,'
        'setsar=1,format=yuv420p,tpad=stop=-1:stop_mode=clone,trim=end_frame=${s.frames},setpts=PTS-STARTPTS[v$k]',
      );
      parts.add(
        clip.hasAudio
            ? '[$c:a]aresample=48000:async=1:first_pts=0${_tempo(clip.tempo)},$_audioFormat,apad,'
                  'atrim=end_sample=${s.samples},asetpts=PTS-STARTPTS[a$k]'
            : 'anullsrc=r=48000:cl=stereo,atrim=end_sample=${s.samples}[a$k]',
      );
    }
    labels.write('[v$k][a$k]');
  }
  parts.add('${labels}concat=n=${segments.length}:v=1:a=1[v][a]');
  return parts.join(';\n');
}

/// 一行录音的滤镜（[fps] 当 48000 排的 [segments]）：输出 `[a]`。
String syncAudioLaneFilter(List<SyncSegment> segments, List<SyncClipInput> clips) {
  final parts = <String>[];
  final labels = StringBuffer();
  for (final (k, s) in segments.indexed) {
    final c = s.clip;
    if (c == null || !clips[c].hasAudio) {
      parts.add('anullsrc=r=48000:cl=stereo,atrim=end_sample=${s.samples}[a$k]');
    } else {
      parts.add(
        '[$c:a]aresample=48000:async=1:first_pts=0${_tempo(clips[c].tempo)},$_audioFormat,apad,'
        'atrim=end_sample=${s.samples},asetpts=PTS-STARTPTS[a$k]',
      );
    }
    labels.write('[a$k]');
  }
  parts.add('${labels}concat=n=${segments.length}:v=0:a=1[a]');
  return parts.join(';\n');
}

/// 录音设备时钟快慢差万分之几：按比例改采样率再换回 48000（像把磁带放快一点点），每个采样点都在该在的位置；
/// 音高跟着变万分之几，听不出来。不用 atempo：它把波形切开再拼，位置会差几毫秒、还忽前忽后。
String _tempo(double t) => (t - 1).abs() < 1e-6 ? '' : ',asetrate=${(48000 * t).toStringAsFixed(4)},aresample=48000';

/// 写进画面的字：去掉会把滤镜搞乱的符号。
String _drawText(String s) => s.replaceAll(RegExp(r"[\\'%:;,\[\]]"), ' ');

/// 拼屏检查视频的排法：几台设备几列几行、每格多大。竖拍多就按竖格（360×640），横拍多按横格（640×360）。
({int cols, int rows, int tileW, int tileH}) syncCheckGrid(int count, {required bool portrait}) {
  final cols = count <= 3
      ? count
      : count == 4
      ? (portrait ? 4 : 2)
      : (math.sqrt(count).ceil() + (portrait ? 1 : 0)).clamp(1, count);
  final rows = (count / cols).ceil();
  return portrait ? (cols: cols, rows: rows, tileW: 360, tileH: 640) : (cols: cols, rows: rows, tileW: 640, tileH: 360);
}

/// 拼屏检查视频的滤镜：输入 0..n-1 是对齐好的各台视频，每格左上角写设备名，没在录的时候中间写“没在录”，
/// 顶上一条写时间。[font] 为 null（找不到中文字体）时不写字。输出 `[v]`。
String syncCheckFilter({
  required List<String> names,
  required List<List<(double, double)>> recording,
  required bool portrait,
  String? font,
}) {
  final n = names.length;
  final g = syncCheckGrid(n, portrait: portrait);
  final parts = <String>[];
  // 冒号在滤镜里是分隔符，引号里也要转义（Windows 的 `C:/Windows/...`）。
  final f = font == null ? '' : "fontfile='${font.replaceAll("'", '').replaceAll(':', r'\:')}':";
  for (var i = 0; i < n; i++) {
    final on = recording[i].isEmpty
        ? '0'
        : recording[i].map((r) => 'between(t,${r.$1.toStringAsFixed(2)},${r.$2.toStringAsFixed(2)})').join('+');
    final text = font == null
        ? ''
        : ",drawtext=${f}text='${_drawText(names[i])}':x=14:y=14:fontsize=24:fontcolor=white:"
              'box=1:boxcolor=black@0.55:boxborderw=7,'
              "drawtext=${f}text='没在录':x=(w-tw)/2:y=(h-th)/2:fontsize=30:fontcolor=white@0.6:enable='not($on)'";
    parts.add(
      '[$i:v]fps=30,scale=${g.tileW}:${g.tileH}:force_original_aspect_ratio=decrease,'
      'pad=${g.tileW}:${g.tileH}:(ow-iw)/2:(oh-ih)/2:color=0x101014,setsar=1$text[t$i]',
    );
  }
  final layout = [for (var i = 0; i < n; i++) '${(i % g.cols) * g.tileW}_${(i ~/ g.cols) * g.tileH}'].join('|');
  final stack = n == 1
      ? '[t0]null'
      : '${[for (var i = 0; i < n; i++) '[t$i]'].join()}xstack=inputs=$n:layout=$layout:fill=0x101014';
  final clock = font == null ? '' : ",drawtext=${f}text='%{pts\\:hms}':x=(w-tw)/2:y=14:fontsize=26:fontcolor=white";
  parts.add('$stack,pad=iw:ih+56:0:56:color=0x18181b$clock,format=yuv420p[v]');
  return parts.join(';\n');
}

/// 试听：拿不准的片段从 [videoFrom] 秒起放 [seconds] 秒画面，配上它挂靠的那条声音从 [audioFrom] 秒起的同一段。
/// 口型、手势对得上，就是这个位置。
List<String> syncPreviewArgs({
  required String video,
  required double videoFrom,
  required String audio,
  required double audioFrom,
  required double seconds,
  required String output,
  required List<String> encode,
}) => [
  '-y',
  '-loglevel',
  'error',
  '-ss',
  videoFrom.toStringAsFixed(3),
  '-t',
  seconds.toStringAsFixed(3),
  '-i',
  video,
  '-ss',
  math.max(0, audioFrom).toStringAsFixed(3),
  '-t',
  seconds.toStringAsFixed(3),
  '-i',
  audio,
  '-map',
  '0:v:0',
  '-map',
  '1:a:0',
  '-vf',
  "scale='min(1280,iw)':-2,format=yuv420p",
  ...encode,
  '-c:a',
  'aac',
  '-b:a',
  '192k',
  '-shortest',
  '-movflags',
  '+faststart',
  output,
];
