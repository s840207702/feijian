/// 整理（5.38.0）：把下载、桌面上散放的视频、照片、录音按“一次传过来的一批”理进一个文件夹。
///
/// 这里只有纯规则：分批、认类型、找重复和很像的、起名字、算出要挪哪些文件；给大模型复核的提示词和解析。
/// 读文件信息、抽画面指纹、听有没有人说话、真的挪文件都在 App 里。
library;

import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:path/path.dart' as p;

import '../output_planner.dart' show writingPrefix;

/// 文件是什么。[label] 是界面上和新名字里用的字。
enum TidyKind {
  talk('口播'),
  finished('成片'),
  screenRec('录屏'),
  screenshot('截图'),
  footage('实拍'),
  photo('照片'),
  image('图片'),
  clip('素材'),
  audio('录音');

  const TidyKind(this.label);
  final String label;

  static TidyKind? byLabel(String s) => values.where((k) => k.label == s.trim()).firstOrNull;
}

/// 视频、照片、音频。
enum TidyMedia { video, photo, audio }

const tidyVideoExts = {'.mp4', '.mov', '.m4v', '.mkv', '.avi', '.webm', '.mts', '.insv', '.3gp'};
const tidyPhotoExts = {'.jpg', '.jpeg', '.heic', '.heif', '.png', '.dng', '.webp', '.gif', '.avif', '.tif', '.tiff'};
const tidyAudioExts = {'.m4a', '.mp3', '.wav', '.aac', '.flac', '.caf', '.amr', '.ogg', '.opus'};

/// 按扩展名认视频、照片、音频；别的（安装包、文档、压缩包）返回 null，不管。
TidyMedia? tidyMediaOf(String path) {
  final ext = p.extension(path).toLowerCase();
  if (tidyVideoExts.contains(ext)) return TidyMedia.video;
  if (tidyPhotoExts.contains(ext)) return TidyMedia.photo;
  if (tidyAudioExts.contains(ext)) return TidyMedia.audio;
  return null;
}

/// 传到一半的临时文件（隔空投送、浏览器、LocalSend 下载中的）、非剪正在写的和系统文件：不算。
bool tidyIgnored(String name) {
  final n = name.toLowerCase();
  return n.startsWith('.') ||
      n.startsWith('~') ||
      n.startsWith(writingPrefix) ||
      n.endsWith('.download') ||
      n.endsWith('.crdownload') ||
      n.endsWith('.part') ||
      n.endsWith('.partial') ||
      n.endsWith('.tmp');
}

/// 手机屏幕的尺寸（截图、录屏正好是这么大）。
const _phoneScreens = {
  (1290, 2796),
  (1179, 2556),
  (1170, 2532),
  (1284, 2778),
  (1206, 2622),
  (1320, 2868),
  (1125, 2436),
  (1242, 2688),
  (828, 1792),
  (750, 1334),
  (1242, 2208),
  (1080, 2400),
  (1080, 2340),
  (1440, 3200),
  (1440, 3120),
  (1260, 2800),
};

/// 一个文件读出来的信息。
class TidyFile {
  TidyFile({
    required this.path,
    required this.root,
    required this.size,
    required this.added,
    this.shot,
    this.width,
    this.height,
    this.duration = 0,
    this.camera,
    this.speech,
    this.quick,
    this.prints = const [],
  }) : media = tidyMediaOf(path) ?? TidyMedia.photo;

  final String path;

  /// 在哪个文件夹下面找到的（下载、桌面）。
  final String root;
  final int size;

  /// 到这台电脑的时间（Mac 上是“添加日期”，Windows 上是创建时间）。
  final DateTime added;

  /// 拍摄时间（文件里记的），没有时为 null。
  final DateTime? shot;
  final int? width;
  final int? height;

  /// 秒；照片是 0。
  final double duration;

  /// 拍摄的相机或手机型号，例如“iPhone 15 Pro Max”。
  final String? camera;

  /// 有人说话的时间占几成（0～1）；没有声音为 null。
  final double? speech;

  /// 文件大小 + 头尾各一段的指纹：一样的只是“可能同一个”（中间改过、换了配音也会一样），要再比 [full]。
  final String? quick;

  /// 整个文件内容的指纹。只给 [quick] 撞上的几个算（读整个文件慢），没算时为 null。
  String? full;

  /// 画面指纹（每个 32 字节，16×16 的明暗差）。视频是开头、中间、结尾三帧，照片一个。
  final List<Uint8List> prints;

  final TidyMedia media;

  String get name => p.basename(path);
  String get ext => p.extension(path).toLowerCase();

  /// 直接放在下载、桌面上（没进子文件夹）。
  bool get loose => p.equals(p.dirname(path), root);

  DateTime get when => shot ?? added;
  bool get landscape => (width ?? 0) > (height ?? 0);

  late final TidyKind kind = tidyKindOf(this);

  /// 本机听出来的开头几十秒说了什么（有人说话的视频、录音）；没听、听不了为 null。
  String? heard;

  /// 本机从画面上读出来的字，一行一条（截图、录屏、图片）；没读、读不了为 null。
  List<String>? seen;
}

/// 读内容时听开头多少秒。
const tidyHearSeconds = 40.0;

/// 有人说话占几成以上才去听（只有几句环境里的人声的实拍不听）。
const tidyHearSpeech = 0.2;

/// 要不要听这个文件开头说了什么：有人说话的视频、录音。
bool tidyShouldHear(TidyFile f) => f.media != TidyMedia.photo && (f.speech ?? 0) >= tidyHearSpeech;

/// 要不要读这个文件画面上的字：只读截图、录屏。
/// 别的图不读：相机拍的多半没字；没有相机信息的图（微信存的图之类）里常有证件、发票、聊天记录，不往外发。
bool tidyShouldSee(TidyFile f) => switch (f.kind) {
  TidyKind.screenshot || TidyKind.screenRec => true,
  _ => false,
};

/// 开场白：句子以这些开头的，不拿来当名字。“我是”只在短句里算（“我是飞哥”），“我是怎么做到的”照用。
final _greeting = RegExp(r'^(大家好|哈喽|嗨|hello|hi\b|欢迎|各位|朋友们|老铁|宝子|家人们)', caseSensitive: false);
bool _isGreeting(String t) => _greeting.hasMatch(t) || (t.startsWith('我是') && t.runes.length <= 6);

/// “今天跟大家聊一聊”这类引子：去掉，后面的才是内容（“怎么给口播补录”）。
final _leadIn = RegExp(
  r'^(那么|那|好的?|今天|这期|这一期|这次|本期)?(我们|咱们|我)?(就|来|再)?(给大家|跟大家|和大家)?(来)?(聊聊|说说|讲讲|聊|说|讲|分享)(一下|一聊|一说|一讲)?',
);

/// 去掉引子。光一个“聊”“说”“讲”“分享”打头不算引子（“聊天记录怎么导出”“说明书写错了”“讲究火候”）：
/// 前面得有“今天”“我们”“给大家”之类，或者后面跟着“一下”，或者是“聊聊”这样叠着说的。
String _stripLeadIn(String t) {
  final m = _leadIn.firstMatch(t);
  if (m == null) return t;
  final before = [for (var i = 1; i <= 5; i++) m.group(i)].any((g) => g != null);
  final verb = m.group(6)!;
  final lead = before || m.group(7) != null || const {'聊聊', '说说', '讲讲'}.contains(verb);
  return lead ? t.substring(m.end).trim() : t;
}

/// 发给 AI 之前把长串数字遮掉（手机号、身份证号、银行卡号、订单号）：起名用不上，也不该发出去。
String tidyMaskDigits(String s) => s.replaceAllMapped(RegExp(r'\d[\d\s\-]{5,}\d'), (m) {
  final digits = m[0]!.replaceAll(RegExp(r'\D'), '');
  return digits.length >= 7 ? '*' * digits.length : m[0]!;
});

/// 没有 AI 时用听到的起名：开头第一句有内容的话（跳过“大家好，我是…”这类开场白），最长 16 个字。听不出来返回空。
String tidyHeardTitle(String? heard) {
  if (heard == null) return '';
  for (final sentence in heard.split(RegExp(r'[。！？!?\n]+'))) {
    final parts = [for (final x in sentence.split(RegExp(r'[，,；;：:、]+'))) x.trim()]..removeWhere((x) => x.isEmpty);
    for (final (i, part) in parts.indexed) {
      var t = _stripLeadIn(part);
      if (t.runes.length < 4 || _isGreeting(t)) continue;
      // 识别出的逗号常把一句话断得太碎（“今天带你们去成都，最火的一家火锅店”“300，块钱”）：
      // 同一句里太短的接上后面的，接上不超过 16 个字才接；数字被断开的总是接上。
      for (final next in parts.skip(i + 1)) {
        final cut = RegExp(r'\d$').hasMatch(t);
        if (!cut && (t.runes.length >= 12 || t.runes.length + next.runes.length > 16)) break;
        t = '$t$next';
      }
      return tidyTextTitle(t);
    }
  }
  return '';
}

/// 认类型：全是本地规则（文件名、尺寸、有没有相机信息、有没有人说话）。
TidyKind tidyKindOf(TidyFile f) {
  final n = f.name;
  final size = (f.width ?? 0, f.height ?? 0);
  final screen = _phoneScreens.contains(size) || _phoneScreens.contains((size.$2, size.$1));
  switch (f.media) {
    case TidyMedia.audio:
      return TidyKind.audio;
    case TidyMedia.photo:
      if (n.startsWith('截屏') || n.startsWith('截图') || n.startsWith('Screenshot') || n.startsWith('屏幕截图')) {
        return TidyKind.screenshot;
      }
      if (f.camera != null) return TidyKind.photo;
      if (screen && (f.ext == '.png' || f.ext == '.jpg' || f.ext == '.jpeg')) return TidyKind.screenshot;
      return TidyKind.image;
    case TidyMedia.video:
      if (n.startsWith('ScreenRecording') ||
          n.startsWith('录屏') ||
          n.startsWith('屏幕录制') ||
          n.startsWith('Screen Recording')) {
        return TidyKind.screenRec;
      }
      if (screen && f.camera == null) return TidyKind.screenRec;
      final talking = (f.speech ?? 0) >= 0.5;
      // 导出的成片：没有相机信息的 MP4、一分钟以上、一直有人说话（原始口播多是手机录的 MOV）。
      if (talking && f.camera == null && f.ext == '.mp4' && f.duration >= 60) return TidyKind.finished;
      if (talking) return TidyKind.talk;
      if (f.camera != null) return TidyKind.footage;
      return TidyKind.clip;
  }
}

/// 一次传过来的一批（同一个文件夹里，到达时间前后隔不到 [gap]）。
class TidyBatch {
  TidyBatch(this.files);

  final List<TidyFile> files;

  String get root => files.first.root;
  DateTime get start => files.first.added;
  DateTime get end => files.last.added;

  /// 每种几个（按 [TidyKind] 的顺序）。
  Map<TidyKind, int> get counts {
    final m = <TidyKind, int>{};
    for (final k in TidyKind.values) {
      final n = files.where((f) => f.kind == k).length;
      if (n > 0) m[k] = n;
    }
    return m;
  }

  /// 用来认出“这一批”的标识（第一个文件的路径和到达时间）。
  String get id => '${files.first.path}|${start.millisecondsSinceEpoch}';
}

/// 隔这么久以上算新的一批。样片里 12-07 晚上的口播和 45 分钟后的截图、录屏是一套，所以放到 1 小时。
const tidyBatchGap = Duration(hours: 1);

/// 只分散放的文件：按所在文件夹分开，每个文件夹里按到达时间排，隔 [gap] 以上切开。最近的一批在最前面。
List<TidyBatch> tidyBatches(Iterable<TidyFile> files, {Duration gap = tidyBatchGap}) {
  final byRoot = <String, List<TidyFile>>{};
  for (final f in files.where((f) => f.loose)) {
    byRoot.putIfAbsent(f.root, () => []).add(f);
  }
  final out = <TidyBatch>[];
  for (final list in byRoot.values) {
    list.sort((a, b) => a.added.compareTo(b.added));
    var cur = <TidyFile>[];
    for (final f in list) {
      if (cur.isNotEmpty && f.added.difference(cur.last.added) > gap) {
        out.add(TidyBatch(cur));
        cur = [];
      }
      cur.add(f);
    }
    if (cur.isNotEmpty) out.add(TidyBatch(cur));
  }
  out.sort((a, b) => b.end.compareTo(a.end));
  return out;
}

// ---------- 画面指纹 ----------

/// 抽画面指纹用的 FFmpeg 参数：一次跑完，视频取开头、中间、结尾三帧（照片一帧），
/// 每帧缩成 17×16 的灰度原始像素写到 [outs]；视频有声音时顺便把前 90 秒转成 16kHz 单声道 PCM 写到 [pcm]，
/// 用来听有没有人说话。
List<String> tidyProbeArgs(String input, {required double duration, required List<String> outs, String? pcm}) {
  final video = outs.length > 1;
  final times = video ? [math.min(0.3, duration / 3), duration / 2, math.max(0.0, duration - 0.5)] : [0.0];
  return [
    '-hide_banner',
    '-nostats',
    '-v',
    'error',
    for (final t in times) ...[
      if (t > 0) ...['-ss', t.toStringAsFixed(3)],
      '-i',
      input,
    ],
    for (final (i, out) in outs.indexed) ...[
      '-map',
      '$i:v:0',
      '-frames:v',
      '1',
      '-vf',
      'scale=17:16:flags=area,format=gray',
      '-f',
      'rawvideo',
      '-y',
      out,
    ],
    if (pcm != null) ...['-map', '0:a:0?', '-t', '90', '-ac', '1', '-ar', '16000', '-f', 's16le', '-y', pcm],
  ];
}

/// 17×16 灰度像素 → 指纹：每行相邻两点比明暗（256 位，32 字节）。
Uint8List tidyPrint(Uint8List gray) {
  final out = Uint8List(32);
  if (gray.length < 17 * 16) return out;
  var bit = 0;
  for (var y = 0; y < 16; y++) {
    for (var x = 0; x < 16; x++) {
      if (gray[y * 17 + x + 1] > gray[y * 17 + x]) out[bit >> 3] |= 1 << (bit & 7);
      bit++;
    }
  }
  return out;
}

/// 两个指纹差几位（0～256）。
int tidyDistance(Uint8List a, Uint8List b) {
  var d = 0;
  for (var i = 0; i < math.min(a.length, b.length); i++) {
    var x = a[i] ^ b[i];
    while (x != 0) {
      d += x & 1;
      x >>= 1;
    }
  }
  return d;
}

/// 差到这么多以内算“很像”（同一段录了两遍、同一张改了两版）。样片里两张不同群的二维码差 61，不会混进来。
const tidyAlikeDistance = 34;

/// 中间那帧（照片就是唯一那帧）的距离；三帧都比时取最大的。没有指纹返回 null。
(int mid, int worst)? _distance(TidyFile a, TidyFile b) {
  if (a.prints.isEmpty || b.prints.isEmpty || a.prints.length != b.prints.length) return null;
  final ds = [for (var i = 0; i < a.prints.length; i++) tidyDistance(a.prints[i], b.prints[i])];
  final mid = ds[ds.length ~/ 2];
  return (mid, ds.reduce(math.max));
}

bool _closeDuration(TidyFile a, TidyFile b) =>
    a.media != TidyMedia.video ||
    (a.duration - b.duration).abs() <= math.max(1.5, 0.12 * math.max(a.duration, b.duration));

/// 是不是同一个东西：整个文件内容一模一样才算（会自动进待删）。
/// 画面一样、时长一样的不算：可能换了配音、改了中间，归到“很像”让用户挑（2026-12-15 审查 R02）。
bool tidySame(TidyFile a, TidyFile b) {
  if (a.media != b.media || a.path == b.path) return false;
  return a.quick != null && a.quick == b.quick && a.full != null && a.full == b.full;
}

/// 很像但不一定是同一个（画面差 0～[tidyAlikeDistance]；画面一样、内容不一样的也在这，比如换了配音）。返回画面差，不像返回 null。
int? tidyAlike(TidyFile a, TidyFile b) {
  if (a.media != b.media || a.media == TidyMedia.audio || a.path == b.path || tidySame(a, b)) return null;
  if (!_closeDuration(a, b)) return null;
  final d = _distance(a, b);
  if (d == null || d.$1 > tidyAlikeDistance) return null;
  return d.$1;
}

// ---------- 起名字 ----------

/// 没意思的原名：IMG_1234、一串乱码、ScreenRecording_… 这种，不留。
final _junkName = RegExp(
  // 去掉末尾序号后只剩前缀的（“Screenshot 2”→“Screenshot”）也算
  r'^(IMG|DSC|DJI|VID|PXL|MVIMG|GOPR|GH\d|DSCF|P\d{6,}|WechatIMG|mmexport|Screenshot|ScreenRecording|Screen Recording)([\s_\-\d]|$)|'
  r'^(截屏|截图|屏幕截图|录屏|屏幕录制)([\s_\-\d]|$)|'
  // 手机录音机的默认名（“新录音 12”“New Recording 3”）：没说内容
  r'^(新录音|录音|语音备忘录|New Recording|Voice Memo|Recording)(\s*\d+)?$|'
  r'^[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-|'
  r'^[0-9a-f]{24,}$|^[A-Za-z0-9_\-]{18,26}$|^(视频|video|magic_video|exec|fei-clipboard|watermark)[\-_]|^[A-Z]\d{2,3}$|'
  r'^\d+$',
  caseSensitive: false,
);

/// 原名里值得留下的字（最多 [max] 个字）；没意思的返回空字符串。
String tidyTitle(String name, {int max = 24}) {
  var stem = p.basenameWithoutExtension(name).trim();
  stem = stem.replaceAll(RegExp(r'\s*\(\d+\)$|\s+\d{1,2}$|[_\-]\d{1,2}$'), '');
  stem = stem.replaceAll(RegExp(r'[\\/:*?"<>|\r\n]'), ' ').trim();
  stem = stem.replaceAll(RegExp(r'[。．.…，,、\s]+$'), '');
  if (stem.isEmpty || _junkName.hasMatch(stem)) return '';
  final chars = stem.runes.toList();
  if (chars.length <= max) return stem;
  // 太长：在标点处断开，断不了就硬截。
  final cut = String.fromCharCodes(chars.take(max));
  final at = cut.lastIndexOf(RegExp(r'[，,。！!？?；;：:\s]'));
  return (at >= max ~/ 2 ? cut.substring(0, at) : cut).trim();
}

/// 一句话（听到的、AI 起的）整理成能放进文件名的标题：斜杠换成空格，点照留（“3.5 元”不当成扩展名），最长 [max] 个字。
String tidyTextTitle(String text, {int max = 16}) => tidyTitle('${text.replaceAll(RegExp(r'[\\/]'), ' ')}.t', max: max);

/// 一天里的哪段：凌晨、上午、中午、下午、晚上。
String tidyDayPart(DateTime t) => switch (t.hour) {
  < 6 => '凌晨',
  < 11 => '上午',
  < 13 => '中午',
  < 18 => '下午',
  _ => '晚上',
};

String _two(int v) => v.toString().padLeft(2, '0');

/// 没有 AI 时一批的文件夹名：“12-07 晚上”。
String tidyDefaultFolder(TidyBatch b) => '${_two(b.start.month)}-${_two(b.start.day)} ${tidyDayPart(b.start)}';

/// 文件夹名里不能有的字去掉，最长 30 个字；开头、结尾的点和空格也去掉（Windows 会自己吃掉结尾的点，
/// “待删.”其实就是“待删”）。和待删文件夹撞名时叫“待删 2”：理好的不能和待删的混在一起（复审 B03、W08）。
String tidyCleanFolder(String s) {
  final t = s.replaceAll(RegExp(r'[\\/:*?"<>|\x00-\x1f]'), ' ').replaceAll(RegExp(r'\s+'), ' ').trim();
  final name = String.fromCharCodes(t.runes.take(30)).replaceAll(RegExp(r'^[.\s]+|[.\s]+$'), '');
  return name == tidyTrashFolder ? '$tidyTrashFolder 2' : name;
}

// ---------- 方案 ----------

/// 一对很像的：留哪个由用户点。
class TidyPair {
  TidyPair(this.a, this.b, {this.distance, this.why, this.keep});

  final TidyFile a;
  final TidyFile b;
  final int? distance;

  /// AI 说的理由（脚本找出来的为 null）。
  String? why;

  /// 留哪个；为 null 表示两个都留。默认两个都留：没证明一模一样的不替用户删（2026-12-15 审查 R02）。
  TidyFile? keep;

  TidyFile? get drop => keep == null ? null : (identical(keep, a) ? b : a);
}

/// 一模一样的：[file] 进待删，[same] 是留着的那份。
class TidyDup {
  TidyDup(this.file, this.same);
  final TidyFile file;
  final TidyFile same;
}

/// 理一批的方案。
class TidyPlan {
  TidyPlan({required this.batch, required this.folder, this.dups = const [], this.pairs = const []});

  final TidyBatch batch;

  /// 文件夹名（不含“整理/”）。
  String folder;

  /// 文件夹名是 AI 起的（用户改过就不算了）。
  bool folderFromAi = false;

  final List<TidyDup> dups;
  List<TidyPair> pairs;

  /// AI 的话（一两句）。
  List<String> notes = const [];

  /// AI 改过类型的（文件路径 → 类型）。
  Map<String, TidyKind> kindFixes = const {};

  /// AI 按内容起的短标题（文件路径 → 标题）。
  Map<String, String> titles = const {};

  /// AI 复核到哪了。
  TidyReviewState review = TidyReviewState.none;

  TidyKind kindOf(TidyFile f) => kindFixes[f.path] ?? f.kind;

  /// 要进待删的：一模一样的，加上很像里没留的。
  List<TidyFile> get trashed => [
    for (final d in dups) d.file,
    for (final pr in pairs)
      if (pr.drop case final d?) d,
  ];

  /// 理进文件夹的（按拍摄时间排）。
  List<TidyFile> get kept {
    final out = {for (final t in trashed) t.path};
    return batch.files.where((f) => !out.contains(f.path)).toList()..sort((a, b) => a.when.compareTo(b.when));
  }

  /// 新名字：类型 + 序号 + 原名里有意思的字。序号按类型各自从 01 数。
  Map<String, String> get names {
    final seq = <TidyKind, int>{};
    final out = <String, String>{};
    for (final f in kept) {
      final k = kindOf(f);
      final n = seq[k] = (seq[k] ?? 0) + 1;
      // AI 起的 > 原名里有意思的字 > 本机听到的第一句。
      final own = tidyTitle(f.name);
      final title = titles[f.path] ?? (own.isNotEmpty ? own : tidyHeardTitle(f.heard));
      out[f.path] = '${k.label} ${_two(n)}${title.isEmpty ? '' : ' $title'}${f.ext}';
    }
    return out;
  }

  /// 这一批里每种几个（用改过的类型）。
  Map<TidyKind, int> get counts {
    final m = <TidyKind, int>{};
    for (final f in batch.files) {
      m[kindOf(f)] = (m[kindOf(f)] ?? 0) + 1;
    }
    return {
      for (final k in TidyKind.values)
        if (m[k] != null) k: m[k]!,
    };
  }
}

/// AI 复核到哪了：[reading] 是本机在听、在读内容（还没问 AI）。
enum TidyReviewState { none, reading, running, done, failed }

/// 定出一批的方案：一模一样的（和这批里的、和别处的比，包括你建好的文件夹）进待删，很像的配成对。
/// [others] 是扫到的所有文件（含子文件夹里的）。
/// 名字像存了第二份的：“IMG_4001 2.JPG”“视频 (1).mp4”“截图 副本.png”“a copy.mov”。
bool _looksCopy(String name) => RegExp(
  r'(\s\d{1,2}|\s?\(\d+\)|\s?副本\d*|\scopy(\s\d+)?)$',
  caseSensitive: false,
).hasMatch(p.basenameWithoutExtension(name));

TidyPlan tidyPlan(TidyBatch batch, Iterable<TidyFile> others) {
  final dups = <TidyDup>[];
  final gone = <String>{};
  final files = [...batch.files]..sort((a, b) => a.added.compareTo(b.added));
  // 先和别处（子文件夹、别的批）比：那边有一样的，这边这份就多余。
  final inBatch = {for (final f in files) f.path};
  for (final f in files) {
    final same = others.where((o) => !inBatch.contains(o.path) && tidySame(f, o)).firstOrNull;
    if (same != null) {
      dups.add(TidyDup(f, same));
      gone.add(f.path);
    }
  }
  // 再在这一批里比：留原名的那份（不是“ 2”“(1)”“副本”的），都一样时留最早到的。
  final order = [...files]
    ..sort((a, b) {
      final c = (_looksCopy(a.name) ? 1 : 0).compareTo(_looksCopy(b.name) ? 1 : 0);
      return c != 0 ? c : a.added.compareTo(b.added);
    });
  for (var i = 0; i < order.length; i++) {
    if (gone.contains(order[i].path)) continue;
    for (var j = i + 1; j < order.length; j++) {
      if (gone.contains(order[j].path)) continue;
      if (tidySame(order[i], order[j])) {
        dups.add(TidyDup(order[j], order[i]));
        gone.add(order[j].path);
      }
    }
  }
  final pairs = <TidyPair>[];
  final paired = <String>{};
  final left = files.where((f) => !gone.contains(f.path)).toList();
  final candidates = <(int, TidyFile, TidyFile)>[];
  for (var i = 0; i < left.length; i++) {
    for (var j = i + 1; j < left.length; j++) {
      final d = tidyAlike(left[i], left[j]);
      if (d != null) candidates.add((d, left[i], left[j]));
    }
  }
  candidates.sort((x, y) => x.$1.compareTo(y.$1));
  for (final (d, a, b) in candidates) {
    if (paired.contains(a.path) || paired.contains(b.path)) continue;
    paired
      ..add(a.path)
      ..add(b.path);
    pairs.add(TidyPair(a, b, distance: d));
  }
  return TidyPlan(batch: batch, folder: tidyDefaultFolder(batch), dups: dups, pairs: pairs);
}

/// 一次挪动：从 [from] 挪到 [to]。
typedef TidyMove = ({String from, String to});

/// [dir] 里给 [name] 找个没人用的位置：被占了就在后面加“ 2”“ 3”。
String tidyFreePath(String dir, String name, bool Function(String path) taken) {
  final stem = p.basenameWithoutExtension(name), ext = p.extension(name);
  for (var n = 1; ; n++) {
    final c = p.join(dir, n == 1 ? name : '$stem $n$ext');
    if (!taken(c)) return c;
  }
}

/// 算出要挪哪些文件：理进 [folder]（不给时是 `<dest>/<方案里的文件夹名>/`），待删的进 `<dest>/待删/`。
/// 重名时后面加“ 2”“ 3”。[exists] 判断路径是否已被占用（真实文件系统里的）。
/// 只差大小写的（Clip.mp4、clip.mp4）在 Mac 和 Windows 上是同一个位置，也算重名（复审 B04）。
List<TidyMove> tidyMoves(TidyPlan plan, String dest, {required bool Function(String path) exists, String? folder}) {
  final taken = <String>{};
  String free(String dir, String name) {
    final c = tidyFreePath(dir, name, (c) => taken.contains(c.toLowerCase()) || exists(c));
    taken.add(c.toLowerCase());
    return c;
  }

  final clean = tidyCleanFolder(plan.folder);
  folder ??= p.join(dest, clean.isEmpty ? tidyDefaultFolder(plan.batch) : clean);
  final names = plan.names;
  return [
    for (final f in plan.kept) (from: f.path, to: free(folder, names[f.path]!)),
    for (final f in plan.trashed) (from: f.path, to: free(p.join(dest, tidyTrashFolder), f.name)),
  ];
}

/// 待删文件夹的名字。
const tidyTrashFolder = '待删';

// ---------- AI 复核 ----------

/// 给大模型复核的话：只有文字（文件名、类型、时长、尺寸、有没有人说话），不发图片、不传原文件。
(String system, String user) tidyReviewPrompt(TidyPlan plan) {
  String clock(double s) => s <= 0 ? '' : '${s ~/ 60}:${_two(s.round() % 60)}';
  String t(DateTime d) => '${_two(d.month)}-${_two(d.day)} ${_two(d.hour)}:${_two(d.minute)}';
  final b = plan.batch;
  final lines = [
    for (final f in b.files)
      '- ${f.name} | ${f.kind.label} | ${f.media.name}${f.duration > 0 ? ' ${clock(f.duration)}' : ''}'
          '${f.width != null ? ' ${f.width}x${f.height}' : ''}'
          '${f.speech != null ? ' | 说话占比 ${(f.speech! * 100).round()}%' : ''}'
          ' | 拍摄 ${t(f.when)}${f.camera != null ? ' | ${f.camera}' : ''}'
          '${_content(f)}',
  ];
  final pairs = [for (final pr in plan.pairs) '- ${pr.a.name} 和 ${pr.b.name}'];
  final dups = [for (final d in plan.dups) '- ${d.file.name}（和 ${p.basename(d.same.path)} 一模一样）'];
  const system =
      '你在帮一位自媒体创作者整理刚传到电脑上的一批素材。本地脚本已经认出了类型、找出了重复，你只做复核，'
      '回答必须是一个 JSON 对象，不要别的文字。';
  final user =
      '''
这一批是 ${t(b.start)} 到 ${t(b.end)} 传到「${p.basename(b.root)}」的 ${b.files.length} 个文件：
${lines.join('\n')}
${pairs.isEmpty ? '' : '\n脚本觉得很像、要用户挑留哪个的：\n${pairs.join('\n')}\n'}${dups.isEmpty ? '' : '\n脚本认定一模一样、要进待删的：\n${dups.join('\n')}\n'}
类型只能是：${TidyKind.values.map((k) => k.label).join('、')}。口播是原始录的人说话视频，成片是剪好导出的。

请回 JSON：
{
  "folder": "给这一批起的文件夹名，6～14 个字，说清是什么内容（看文件名猜；看不出就用“几月几日 + 类型”，不要编）",
  "notes": ["最多 2 句、每句 30 字以内，只写真正有用的发现，例如“口播和后面的截图、录屏是一套”；没有就空数组"],
  "pairs": [{"a": "文件名", "b": "文件名", "keep": "留哪个的文件名", "why": "20 字以内的理由"}],
  "kinds": [{"file": "文件名", "kind": "改成的类型", "why": "理由"}],
  "titles": [{"file": "文件名", "title": "4～12 个字，说清这个文件讲的、拍的是什么"}]
}
pairs 写两种：脚本挑出的很像的，看文件名、时长说一句留哪个更好；脚本漏掉的、明显是同一段录了两遍或同一张改了两版的（例如名字只差一个“2”、时长接近）。没有就空数组。
kinds 只写脚本明显认错的，没有就空数组。
titles 给每个文件起一个短标题，会接在“口播 01”这样的类型和序号后面当新名字：看“听到”“画面上的字”和原名，说清内容（例如“火锅店开场”“美团订单页”），
不要写类型、日期、序号，不要“大家好”这类开场白；原名本来就说清了内容的照用原名；什么都看不出来的不写。文件夹名也照内容起。''';
  return (system, user);
}

/// 给 AI 看的内容：听到的（最多 120 字）、画面上的字（最多 8 行、100 字）。都没有时为空。
String _content(TidyFile f) {
  String cut(String s, int n) => s.runes.length <= n ? s : '${String.fromCharCodes(s.runes.take(n))}…';
  final heard = tidyMaskDigits(f.heard?.trim() ?? '');
  final seen = tidyMaskDigits((f.seen ?? const []).map((l) => l.trim()).where((l) => l.isNotEmpty).take(8).join(' / '));
  return '${heard.isEmpty ? '' : ' | 听到：${cut(heard, 120)}'}${seen.isEmpty ? '' : ' | 画面上的字：${cut(seen, 100)}'}';
}

/// AI 复核的结果。
class TidyAdvice {
  const TidyAdvice({
    this.folder,
    this.notes = const [],
    this.pairs = const [],
    this.kinds = const {},
    this.titles = const {},
  });

  final String? folder;
  final List<String> notes;

  /// (a, b, 留哪个, 理由)，都是文件名。
  final List<(String, String, String?, String)> pairs;

  /// 文件名 → 类型。
  final Map<String, TidyKind> kinds;

  /// 文件名 → 短标题。
  final Map<String, String> titles;
}

/// 解析 AI 的回答（容忍前后多了字、包了 ```json）。解析不了返回 null。
TidyAdvice? parseTidyAdvice(String text) {
  final start = text.indexOf('{'), end = text.lastIndexOf('}');
  if (start < 0 || end <= start) return null;
  Object? json;
  try {
    json = jsonDecode(text.substring(start, end + 1));
  } catch (_) {
    return null;
  }
  if (json is! Map) return null;
  String? str(Object? v) => v is String && v.trim().isNotEmpty ? v.trim() : null;
  final pairs = <(String, String, String?, String)>[];
  for (final e in (json['pairs'] is List ? json['pairs'] as List : const [])) {
    if (e is! Map) continue;
    final a = str(e['a']), b = str(e['b']);
    if (a == null || b == null || a == b) continue;
    pairs.add((a, b, str(e['keep']), str(e['why']) ?? ''));
  }
  final kinds = <String, TidyKind>{};
  for (final e in (json['kinds'] is List ? json['kinds'] as List : const [])) {
    if (e is! Map) continue;
    final f = str(e['file']), k = TidyKind.byLabel(str(e['kind']) ?? '');
    if (f != null && k != null) kinds[f] = k;
  }
  return TidyAdvice(
    folder: str(json['folder']) == null ? null : tidyCleanFolder(str(json['folder'])!),
    notes: [
      for (final n in (json['notes'] is List ? json['notes'] as List : const []))
        if (str(n) case final s?) s,
    ].take(2).toList(),
    pairs: pairs,
    kinds: kinds,
    titles: {
      for (final e in (json['titles'] is List ? json['titles'] as List : const []))
        if (e is Map)
          if ((str(e['file']), str(e['title'])) case (final f?, final t?))
            if (tidyTextTitle(t) case final clean when clean.isNotEmpty) f: clean,
    },
  );
}

/// 把 AI 的建议放进方案：文件夹名、说明、补上脚本漏掉的“很像”、改认错的类型。只认这一批里真有的文件名。
void tidyApplyAdvice(TidyPlan plan, TidyAdvice advice) {
  final byName = {for (final f in plan.batch.files) f.name: f};
  final trashed = {for (final d in plan.dups) d.file.path};
  if (advice.folder case final f? when f.isNotEmpty) {
    plan
      ..folder = f
      ..folderFromAi = true;
  }
  plan.notes = advice.notes;
  final paired = {
    for (final pr in plan.pairs) ...[pr.a.path, pr.b.path],
  };
  final added = <TidyPair>[];
  for (final (a, b, keep, why) in advice.pairs) {
    final fa = byName[a], fb = byName[b];
    if (fa == null || fb == null || fa.media != fb.media) continue;
    // 脚本已经挑出的一对：只写上 AI 的理由（留哪个还是你点，不替你改）。
    if (plan.pairs.where((pr) => {pr.a.path, pr.b.path}.containsAll([fa.path, fb.path])).firstOrNull case final pr?) {
      if (why.isNotEmpty) pr.why = why;
      continue;
    }
    if (paired.contains(fa.path) ||
        paired.contains(fb.path) ||
        trashed.contains(fa.path) ||
        trashed.contains(fb.path)) {
      continue;
    }
    paired
      ..add(fa.path)
      ..add(fb.path);
    // AI 说留哪个只写在理由里，默认两个都留，还是你点。
    final hint = keep == a ? '（AI 建议留 $a）' : (keep == b ? '（AI 建议留 $b）' : '');
    added.add(TidyPair(fa, fb, why: why.isEmpty && hint.isEmpty ? null : '$why$hint'));
  }
  plan.pairs = [...plan.pairs, ...added];
  plan.kindFixes = {
    for (final MapEntry(:key, :value) in advice.kinds.entries)
      if (byName[key] case final f?) f.path: value,
  };
  plan.titles = {
    for (final MapEntry(:key, :value) in advice.titles.entries)
      if (byName[key] case final f?) f.path: value,
  };
}
