import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:feijian_engine/feijian_engine.dart';
import 'package:ffi/ffi.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../../services/app_progress.dart';
import '../../services/app_settings.dart';
import '../../services/desktop_paths.dart';
import '../../services/engine_service.dart';

/// 十种运镜（2026-12-14 定的），名字就是 `yunjing --style` 的参数。
const yunjingStyles = ['平推', '侧滑', '立起', '悬浮', '拉远揭示', '聚光', '放大镜', '分层浮起', '甩镜', '跳切'];

/// 幅度三档，在取景器上往上拖更猛、往下拖更收。
const yunjingAmps = ['轻', '中', '强'];

/// 背景：深色、浅色出 MP4，透明出带透明通道的 MOV。
const yunjingLooks = ['深色', '浅色', '透明'];

const yunjingImageExts = {'.png', '.jpg', '.jpeg', '.webp', '.heic', '.bmp', '.tif', '.tiff'};
const yunjingVideoExts = {'.mp4', '.mov', '.m4v'};

bool isYunjingInput(String path) {
  final ext = p.extension(path).toLowerCase();
  return yunjingImageExts.contains(ext) || yunjingVideoExts.contains(ext);
}

bool isYunjingVideo(String path) => yunjingVideoExts.contains(p.extension(path).toLowerCase());

/// 取景器要的数据（`yunjing preview` 的输出）：方案和每一帧镜头怎么摆。
class YunjingPreview {
  YunjingPreview(this.plan, this.fps, this.layers, this.frames);

  factory YunjingPreview.fromJson(Map<String, dynamic> j) =>
      YunjingPreview((j['plan'] as Map).cast<String, dynamic>(), j['fps'] as int, j['layers'] as bool, [
        for (final f in j['frames'] as List) [for (final x in f as List) (x as num).toDouble()],
      ]);

  final Map<String, dynamic> plan;
  final int fps;

  /// 有没有单独浮起的重点块（聚光、放大镜、分层浮起）。
  final bool layers;

  /// 每帧：u, v, Z, yaw, pitch, roll, bob，[layers] 时后面每块重点跟 lift, scale, pull, dim。
  final List<List<double>> frames;

  double get duration => (plan['duration'] as num).toDouble();
  double get aspect => (plan['width'] as num) / (plan['height'] as num);
  bool get isVideo => plan['kind'] == 'video';

  List<YunjingFocus> get focus => [
    for (final f in plan['focus'] as List) YunjingFocus.fromMap((f as Map).cast<String, dynamic>()),
  ];

  /// 点击：(成片里第几秒, u, v)。
  List<(double, double, double)> get clicks => [
    for (final c in (plan['clicks'] as List?) ?? const [])
      ((c['t'] as num).toDouble(), (c['u'] as num).toDouble(), (c['v'] as num).toDouble()),
  ];

  /// 成片第 [frame] 帧对应原片第几秒（录屏有快进）。
  double sourceTime(int frame) {
    final map = plan['timeMap'] as List?;
    if (map == null || map.isEmpty) return frame / fps;
    return (map[frame.clamp(0, map.length - 1)] as num).toDouble();
  }
}

/// 一处重点：box 是 [左, 上, 宽, 高]（0～1）。
class YunjingFocus {
  const YunjingFocus(this.box);

  factory YunjingFocus.fromMap(Map<String, dynamic> f) => switch (f['box']) {
    final List b when b.length == 4 => YunjingFocus([for (final x in b) (x as num).toDouble()]),
    _ => const YunjingFocus(null),
  };

  final List<double>? box;

  bool contains(double u, double v) =>
      box != null && u >= box![0] && u <= box![0] + box![2] && v >= box![1] && v <= box![1] + box![3];
}

/// 一次出片的结果。
class YunjingResult {
  const YunjingResult({required this.outputs, required this.errors, this.cancelled = false});

  final List<String> outputs;

  /// (文件名, 原因)
  final List<(String, String)> errors;
  final bool cancelled;
}

/// 运镜页（取景器）的状态和流程。
///
/// 拖进截图或录屏 → 小程序出方案和每一帧的镜头（`yunjing preview`），取景器当场照着播；
/// 换风格、拖幅度、点重点都只是重新要一份预览（很快）；按快门才用 `yunjing render` 出高清成片，放桌面。
/// 没拖东西时取景器播一张示例图。看哪里全靠规则，不用 AI。
class YunjingController extends ChangeNotifier {
  YunjingController(
    this.engine, {
    this.settings,
    String Function()? outputBase,
    this.binary,
    this.extraArgs = const [],
    Directory? workDir,
    this.demoImage,
  }) : _outputBase = outputBase ?? DesktopPaths.desktop,
       _ownsWork = workDir == null,
       _work = workDir ?? Directory(p.join(yunjingTempRoot(), 'run_$pid')) {
    if (_ownsWork) unawaited(sweepStaleYunjingRuns());
  }

  final EngineService engine;
  final AppSettings? settings;
  final String Function() _outputBase;

  /// 这个窗口自己的工作目录（录屏小图、方案）：每个开着的非剪各用各的，关页面时整个删掉（审查 R17）。
  final Directory _work;
  final bool _ownsWork;

  /// 示例图的路径（取一次）；没给就没有示例。
  final Future<String> Function()? demoImage;

  /// 额外传给小程序渲染的参数（测试里用小尺寸、少采样，跑得快）。
  List<String> extraArgs;

  /// 指定小程序的位置（测试用）；不给就按 [locateBinary] 找。
  final String? binary;

  static const _keys = (style: 'yunjing.style', amp: 'yunjing.amp', look: 'yunjing.look');

  static String _pick(String? saved, List<String> from, String fallback) => from.contains(saved) ? saved! : fallback;

  late String style = _pick(settings?.getString(_keys.style), yunjingStyles, '侧滑');
  late String amp = _pick(settings?.getString(_keys.amp), yunjingAmps, '轻');
  late String look = _pick(settings?.getString(_keys.look), yunjingLooks, '深色');

  /// 拖进来的文件；空的时候取景器播示例。第一个在取景器里，按快门时全部出片。
  List<String> files = const [];
  bool get isDemo => files.isEmpty;

  /// 取景器里的是 [files] 里第几个：排在前面的读不了时往后找第一个能看的（复审 W02）。
  int get previewIndex => _previewIndex;
  int _previewIndex = 0;

  /// 拖进来时试过、读不了的文件和原因。
  final unreadable = <String, String>{};

  YunjingPreview? preview;

  /// 取景器里的画面（截图或示例图；录屏用 [frameAt]）。
  ui.Image? still;

  /// 录屏正在分析：0～1；不在分析为 null。
  double? analyzing;

  /// 正在出片：0～1；不在出片为 null。
  double? shooting;

  /// 读不了、分析失败时的原因，显示在取景器上。
  String? error;

  /// 预览每次重来（换风格、换素材、改重点）时加一，取景器从头播。
  int generation = 0;

  Map<String, dynamic>? _plan;
  String? _framesDir;
  int _frameCount = 0;
  final Map<int, ui.Image> _frames = {};
  final Set<int> _decoding = {};
  int _loadSerial = 0;
  int _previewSerial = 0;
  Process? _process;
  CancelToken? _framesCancel;
  Future<void>? _framesJob;
  bool _cancelled = false;
  bool _disposed = false;

  /// 随包的小程序：环境变量 `FEIJIAN_YUNJING`（开发用）→ 程序旁边（打包脚本放进去的）。
  String? locateBinary() {
    if (binary case final b?) return File(b).existsSync() ? b : null;
    final env = Platform.environment['FEIJIAN_YUNJING'];
    if (env != null && File(env).existsSync()) return env;
    final name = Platform.isWindows ? 'yunjing.exe' : 'yunjing';
    final bundled = p.join(p.dirname(Platform.resolvedExecutable), name);
    return File(bundled).existsSync() ? bundled : null;
  }

  /// 不能用时给用户看的原因；能用时为 null。
  String? get unavailableReason {
    if (!Platform.isMacOS && !Platform.isWindows) return '运镜只有 Mac 和 Windows 版';
    if (locateBinary() == null) return '没找到运镜小程序，请重新安装非丨剪';
    return engine.unavailableReason;
  }

  /// 截图的重点能点着改；录屏的跟着操作走。
  bool get canEditFocus => preview?.plan['kind'] == 'image' && !isDemo && shooting == null;

  // MARK: 选项

  Future<void> setStyle(String v) => _set(() => style = v, _keys.style, v);
  Future<void> setAmp(String v) => _set(() => amp = v, _keys.amp, v);
  Future<void> setLook(String v) => _set(() => look = v, _keys.look, v, refresh: false);

  /// 幅度往上（+1）或往下（-1）一档；已经到头返回 false。
  bool stepAmp(int step) {
    final i = yunjingAmps.indexOf(amp) + step;
    if (i < 0 || i >= yunjingAmps.length) return false;
    setAmp(yunjingAmps[i]);
    return true;
  }

  Future<void> _set(VoidCallback change, String key, String value, {bool refresh = true}) async {
    change();
    _notify();
    final redo = refresh ? _refresh() : Future<void>.value();
    try {
      await settings?.setString(key, value);
    } catch (_) {
      // 设置文件写不进去：这次照样按选的来，下次打开回到默认
    }
    await redo;
  }

  // MARK: 素材

  /// 页面打开时放上示例图。
  Future<void> start() async {
    if (_plan != null || !isDemo || demoImage == null || locateBinary() == null) return;
    await _open(await demoImage!());
  }

  /// 拖进来：不支持的跳过；返回跳过了几个。
  Future<int> load(List<String> paths) async {
    final ok = paths.where((f) => File(f).existsSync() && isYunjingInput(f)).toList();
    if (ok.isEmpty) return paths.length;
    files = ok;
    unreadable.clear();
    for (final (i, f) in ok.indexed) {
      _previewIndex = i;
      final opening = _open(f);
      final mine = _loadSerial;
      await opening;
      // 等的时候又拖了别的、清掉了：交给后来的那次。
      if (mine != _loadSerial || _disposed) return paths.length - ok.length;
      if (preview != null) break;
      unreadable[f] = error ?? '读不了这个文件';
    }
    if (preview == null && ok.length > 1) {
      error = '这 ${ok.length} 个都读不了：${unreadable[ok.first]}';
      _notify();
    }
    return paths.length - ok.length;
  }

  /// 回到示例。
  Future<void> clear() async {
    files = const [];
    unreadable.clear();
    _previewIndex = 0;
    _plan = null;
    await start();
  }

  Future<void> _open(String path) async {
    final serial = ++_loadSerial;
    final bin = locateBinary();
    if (bin == null) return;
    _framesCancel?.cancel();
    _process?.kill();
    // 换片：上一段录屏的小图不再用了，删掉（还在取的那批停下后自己删）。
    final old = _framesDir;
    _resetFrames();
    if (old != null) unawaited(_deleteDir(old));
    error = null;
    preview = null;
    still = null;
    _plan = null;
    final video = isYunjingVideo(path);
    _notify();
    try {
      await _work.create(recursive: true);
      if (video) {
        analyzing = 0;
        _notify();
        unawaited(_framesJob = _extractFrames(path, serial));
        final planPath = p.join(_work.path, 'plan.json');
        final err = await _runTool(bin, ['plan', path, '--out', planPath], (kind, v) {
          if (serial == _loadSerial) {
            analyzing = v;
            _notify();
          }
        });
        if (serial != _loadSerial) return;
        analyzing = null;
        if (err != null) throw _Failed(_reason(err, path));
        _plan = (jsonDecode(await File(planPath).readAsString()) as Map).cast<String, dynamic>();
      } else {
        still = await _decode(path, 1600);
        if (serial != _loadSerial) return;
      }
      await _refresh(source: video ? null : path, serial: serial);
    } on _Failed catch (e) {
      if (serial == _loadSerial) error = e.message;
    } on FileSystemException catch (e) {
      if (serial == _loadSerial) error = '读不了：${fileProblem(e)}';
    } catch (e) {
      if (serial == _loadSerial) error = video ? '读不了这个文件' : _badImage;
    } finally {
      if (serial == _loadSerial) analyzing = null;
      _notify();
    }
  }

  Future<void> _lastRefresh = Future.value();

  /// 测试用：等最近一次重新要预览做完。
  @visibleForTesting
  Future<void> get settled => _lastRefresh;

  /// 重新要一份预览：第一次给截图本身（小程序自己找重点），之后给方案（重点可能改过）。
  Future<void> _refresh({String? source, int? serial, bool retime = false}) =>
      _lastRefresh = _refreshNow(source: source, serial: serial, retime: retime).catchError((Object e) {
        if (_disposed) return;
        error = '预览没做出来：${e is FileSystemException ? fileProblem(e) : e}';
        _notify();
      });

  Future<void> _refreshNow({String? source, int? serial, bool retime = false}) async {
    final bin = locateBinary();
    if (bin == null) return;
    if (source == null && _plan == null) return;
    final mine = ++_previewSerial;
    final input = source ?? await _writePlan();
    // 图带着方向标记时，有的格式取景器自己读不出方向：小程序会把摆正的图另存在这里（复审 W01）。
    final turned = source == null ? null : File(p.join(_work.path, 'still_$mine.png'));
    final r = await runWithApp(
      bin,
      [
        'preview',
        input,
        '--style',
        style,
        '--amp',
        amp,
        if (retime) ...['--retime', 'yes'],
        if (turned != null) ...['--still', turned.path],
      ],
      stdoutEncoding: utf8,
      stderrEncoding: utf8,
    );
    if (mine != _previewSerial || (serial != null && serial != _loadSerial) || _disposed) return;
    if (r.exitCode != 0) {
      final lines = '${r.stderr}'.trim().split('\n');
      error = lines.isEmpty || lines.last.isEmpty ? '读不了这个文件' : _reason(lines.last, input);
      _notify();
      return;
    }
    final pv = YunjingPreview.fromJson((jsonDecode('${r.stdout}') as Map).cast<String, dynamic>());
    if (turned != null && turned.existsSync()) {
      final upright = await _decode(turned.path, 1600);
      unawaited(deleteQuietly(turned.path));
      if (mine != _previewSerial || (serial != null && serial != _loadSerial) || _disposed) return;
      still = upright;
    }
    _plan = pv.plan;
    preview = pv;
    error = null;
    generation++;
    _notify();
  }

  Future<String> _writePlan([Map<String, dynamic>? plan, String? name]) async {
    final text = jsonEncode(plan ?? _plan);
    await _work.create(recursive: true);
    final f = File(p.join(_work.path, '${name ?? 'edit_$_previewSerial'}.json'));
    await f.writeAsString(text);
    return f.path;
  }

  static const _badImage = '读不了这张图，可能坏了；别的软件打得开的话，转成 PNG 再拖进来';

  /// 小程序说的原因去掉后面的完整路径（界面上本来就写着是哪个文件）。
  static String _reason(String line, String path) {
    final text = line.trim().replaceAll('：$path', '');
    return text == '读不了这张图' ? _badImage : text;
  }

  /// 截图上点一下：点在已有的重点里就去掉，不然在这里加一处（序号接在后面，最多 6 处）。录屏的重点跟着操作走，不让改。
  Future<void> toggleFocusAt(double u, double v) async {
    final plan = _plan;
    if (plan == null || !canEditFocus) return;
    final list = [for (final f in plan['focus'] as List) (f as Map).cast<String, dynamic>()];
    final hit = list.lastIndexWhere((f) => YunjingFocus.fromMap(f).contains(u, v));
    if (hit >= 0) {
      list.removeAt(hit);
    } else {
      if (list.length >= 6) return;
      final aspect = (plan['width'] as num) / (plan['height'] as num);
      const w = 0.28;
      final h = (w * aspect * 9 / 16).clamp(0.12, 0.5);
      final x0 = (u - w / 2).clamp(0.0, 1 - w), y0 = (v - h / 2).clamp(0.0, 1 - h);
      final zoom = (1 / (w * 1.35)).clamp(1.15, 2.4);
      list.add({
        't': 0,
        'u': _r(x0 + w / 2),
        'v': _r(y0 + h / 2),
        'zoom': _r(zoom),
        'box': [_r(x0), _r(y0), _r(w), _r(h)],
      });
    }
    plan['focus'] = list;
    await _refresh(retime: true);
  }

  /// 截图要看的几处整个换成 [boxes]（`[左, 上, 宽, 高]`，0～1，按顺序看）：AI 调用时由它说看哪里。
  /// 先 [load] 好；录屏的重点跟着操作走，不能换。
  Future<void> setFocus(List<List<double>> boxes) async {
    final plan = _plan;
    if (plan == null || !canEditFocus) return;
    plan['focus'] = [
      for (final [x, y, w, h] in boxes)
        {
          't': 0,
          'u': _r(x + w / 2),
          'v': _r(y + h / 2),
          'zoom': _r((1 / (math.max(w, h) * 1.35)).clamp(1.15, 2.4)),
          'box': [_r(x), _r(y), _r(w), _r(h)],
        },
    ];
    await _refresh(retime: true);
  }

  static double _r(num x) => (x * 1000).round() / 1000;

  // MARK: 录屏的画面

  void _resetFrames() {
    _frames.clear();
    _decoding.clear();
    _framesDir = null;
    _frameCount = 0;
  }

  static const _frameFps = 6;

  /// 录屏每秒取 6 张小图给取景器播（和分析一起跑）。
  Future<void> _extractFrames(String path, int serial) async {
    final exec = engine.executor;
    if (exec == null) return;
    final dir = Directory(p.join(_work.path, 'frames_$serial'));
    try {
      if (await dir.exists()) await dir.delete(recursive: true);
      await dir.create(recursive: true);
      final cancel = _framesCancel = CancelToken();
      final r = await exec.run([
        '-y',
        '-i',
        path,
        '-vf',
        'fps=$_frameFps,scale=960:-2',
        '-q:v',
        '5',
        p.join(dir.path, '%05d.jpg'),
      ], cancel: cancel);
      if (serial != _loadSerial || _disposed || !r.ok) {
        // 中途换了片、关了页面或没取成：这批小图没人用，取的进程已经停了，删掉。
        await _deleteDir(dir.path);
        return;
      }
      _framesDir = dir.path;
      _frameCount = dir.listSync().length;
      _notify();
    } catch (_) {
      // 取不出小图：取景器里板子空着照样动
    }
  }

  /// 成片第 [frame] 帧该显示的录屏画面；还没解出来就给最近一张解好的。
  ui.Image? frameAt(int frame) {
    final pv = preview, dir = _framesDir;
    if (pv == null || dir == null || _frameCount == 0) return null;
    final idx = (pv.sourceTime(frame) * _frameFps).round().clamp(0, _frameCount - 1);
    if (!_frames.containsKey(idx) && !_decoding.contains(idx)) {
      _decoding.add(idx);
      _decode(p.join(dir, '${(idx + 1).toString().padLeft(5, '0')}.jpg'), 960).then(
        (img) {
          _decoding.remove(idx);
          if (_disposed || _framesDir != dir) return;
          _frames[idx] = img;
          // 只留附近几十张
          if (_frames.length > 40) {
            final far = _frames.keys.toList()..sort((a, b) => (b - idx).abs().compareTo((a - idx).abs()));
            for (final k in far.take(_frames.length - 40)) {
              _frames.remove(k);
            }
          }
        },
        onError: (Object _) {
          _decoding.remove(idx);
        },
      );
    }
    if (_frames[idx] case final img?) return img;
    var best = -1;
    for (final k in _frames.keys) {
      if (best < 0 || (k - idx).abs() < (best - idx).abs()) best = k;
    }
    return best < 0 ? null : _frames[best];
  }

  static Future<ui.Image> _decode(String path, int maxWidth) async {
    final bytes = await File(path).readAsBytes();
    final buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
    final desc = await ui.ImageDescriptor.encoded(buffer);
    final codec = await desc.instantiateCodec(targetWidth: desc.width > maxWidth ? maxWidth : null);
    return (await codec.getNextFrame()).image;
  }

  // MARK: 出片

  /// 成片路径：存放位置里 `原名_运镜_风格.mp4`（透明是 .mov），重名加 _1、_2。
  /// 出片时传入按快门那一刻定下的 [style]、[look]、[folder]，一批里每张都一样（审查 R10）。
  String outputFor(String input, Set<String> reserved, {String? style, String? look, String? folder}) {
    final ext = (look ?? this.look) == '透明' ? '.mov' : '.mp4';
    final base = p.join(folder ?? _outputBase(), '${p.basenameWithoutExtension(input)}_运镜_${style ?? this.style}');
    var candidate = '$base$ext';
    for (var i = 1; reserved.contains(candidate.toLowerCase()) || File(candidate).existsSync(); i++) {
      candidate = '${base}_$i$ext';
    }
    reserved.add(candidate.toLowerCase());
    return candidate;
  }

  /// 按快门：取景器里那个按改过的方案出，其余的各自找重点。进度显示在快门和顶部进度条上。
  /// 哪个没做成记下原因接着做别的；临时文件夹写不进去之类的问题也算在那个文件上，不会卡在忙碌（复审 W09）。
  Future<YunjingResult> shoot() async {
    final bin = locateBinary();
    if (shooting != null || bin == null || isDemo) return const YunjingResult(outputs: [], errors: []);
    _cancelled = false;
    shooting = 0;
    final outputs = <String>[];
    final errors = <(String, String)>[];
    final reserved = <String>{};
    // 按快门这一刻定下这一批：要出的图、风格、幅度、背景、存放位置。出片过程中再改设置，留给下一批（审查 R10）。
    final batch = [...files];
    final (style0, look0, folder0) = (style, look, _outputBase());
    final opts = ['--style', style0, '--amp', amp, '--look', look0, ...extraArgs];
    final ff = engine.ffmpegPath;
    final ffArgs = ff != null && p.isAbsolute(ff) ? ['--ffmpeg', ff] : const <String>[];
    // 改过的方案只给取景器里那个用；出片过程中换风格会重做方案，所以先把这一刻的留下。
    final plan = _plan == null ? null : (jsonDecode(jsonEncode(_plan)) as Map).cast<String, dynamic>();
    final planIndex = _previewIndex;
    _notify();
    try {
      for (final (i, f) in batch.indexed) {
        if (_cancelled || _disposed) break;
        final label = batch.length == 1 ? '正在出片' : '正在出片 ${i + 1}/${batch.length}';
        final usePlan = i == planIndex && plan != null;
        final video = !usePlan && isYunjingVideo(f);
        final out = outputFor(f, reserved, style: style0, look: look0, folder: folder0);
        void report(double part) {
          if (_cancelled || _disposed) return;
          shooting = (i + part.clamp(0, 1)) / batch.length;
          AppProgress.set((shooting! * 100).floor().clamp(0, 99), label);
          _notify();
        }

        report(0);
        final temp = writingPath(out);
        final String? planPath;
        try {
          planPath = usePlan ? await _writePlan(plan, 'shoot') : null;
        } on FileSystemException catch (e) {
          errors.add((p.basename(f), '临时文件写不进去：${fileProblem(e)}'));
          continue;
        }
        final err = await _runTool(bin, [
          'render',
          f,
          if (planPath != null) ...['--plan', planPath],
          '--out',
          temp,
          ...opts,
          ...ffArgs,
        ], (kind, v) => kind == '分析' ? report(0.3 * v) : report((video ? 0.3 : 0) + (video ? 0.7 : 1) * v));
        if (_cancelled || err != null) {
          await deleteQuietly(temp);
          if (_cancelled) break;
          errors.add((p.basename(f), _reason(err!, f)));
          continue;
        }
        try {
          outputs.add(await commitFile(temp, out));
        } on FileSystemException catch (e) {
          errors.add((p.basename(f), e.message));
        }
      }
    } finally {
      shooting = null;
      if (!_disposed) {
        if (_cancelled) {
          AppProgress.stopped(made: outputs.length);
        } else {
          outputs.isEmpty ? AppProgress.reset() : AppProgress.set(100, '已完成');
        }
      }
      _notify();
    }
    return YunjingResult(outputs: outputs, errors: errors, cancelled: _cancelled);
  }

  /// 停止出片。
  void cancel() {
    if (shooting == null) return;
    _cancelled = true;
    _process?.kill();
    _notify();
  }

  /// 跑一次小程序；按行读“分析 0.123”“进度 0.123”。成功返回 null，失败返回原因。
  Future<String?> _runTool(String bin, List<String> args, void Function(String kind, double v) onProgress) async {
    final Process proc;
    try {
      proc = await Process.start(bin, args);
    } on ProcessException catch (e) {
      return '运镜小程序打不开：${e.message}';
    }
    _process = proc;
    endWithApp(proc);
    final err = StringBuffer();
    final errDone = proc.stderr.transform(utf8.decoder).forEach(err.write);
    await proc.stdout.transform(utf8.decoder).transform(const LineSplitter()).forEach((line) {
      final parts = line.trim().split(' ');
      if (parts.length == 2 && (parts[0] == '分析' || parts[0] == '进度')) {
        final v = double.tryParse(parts[1]);
        if (v != null) onProgress(parts[0], v);
      }
    });
    final code = await proc.exitCode;
    await errDone;
    if (identical(_process, proc)) _process = null;
    if (code == 0) return null;
    final lines = err.toString().trim().split('\n').where((l) => l.trim().isNotEmpty && !l.startsWith('分析 '));
    return lines.isEmpty ? '运镜失败（$code）' : lines.last.trim();
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  static Future<void> _deleteDir(String path) async {
    final d = Directory(path);
    for (var i = 0; i < 20; i++) {
      try {
        if (await d.exists()) await d.delete(recursive: true);
        return;
      } on FileSystemException {
        // Windows 上刚停掉的程序还占着文件一小会儿：等一下再删；还删不掉就留着，下次开机清。
        if (!Platform.isWindows) return;
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _process?.kill();
    _framesCancel?.cancel();
    // 等取小图的 ffmpeg 停了再删自己的工作目录；别人的、共用的根目录不动。
    if (_ownsWork) unawaited((_framesJob ?? Future<void>.value()).whenComplete(() => _deleteDir(_work.path)));
    super.dispose();
  }
}

class _Failed implements Exception {
  const _Failed(this.message);

  final String message;
}

/// 运镜放临时文件的根目录（示例图在这里；各窗口的工作目录是它下面的 `run_<进程号>`）。
String yunjingTempRoot() => p.join(Directory.systemTemp.path, 'feijian_yunjing');

/// 清掉已经退出的非剪留下的 `run_<进程号>`，以及 5.46.5 以前直接放在根目录、放了一天以上的小图和方案。
/// 还开着的（进程号还在）一律不动，根目录本身也不删。
Future<void> sweepStaleYunjingRuns({String? root}) async {
  final dir = Directory(root ?? yunjingTempRoot());
  try {
    if (!await dir.exists()) return;
    final old = DateTime.now().subtract(const Duration(days: 1));
    await for (final e in dir.list(followLinks: false)) {
      final name = p.basename(e.path);
      final run = RegExp(r'^run_(\d+)$').firstMatch(name);
      final bool stale;
      if (run != null) {
        final owner = int.parse(run.group(1)!);
        stale = owner != pid && !_alive(owner);
      } else if (name.startsWith('frames_') || name.startsWith('edit_') || name == 'plan.json') {
        stale = (await e.stat()).modified.isBefore(old);
      } else {
        stale = false;
      }
      if (!stale) continue;
      try {
        await e.delete(recursive: true);
      } on FileSystemException {
        // 下次再清。
      }
    }
  } on FileSystemException {
    // 根目录读不了：不清。
  }
}

/// 进程还在不在。拿不准（查不了）时当它还在，宁可不删。
bool _alive(int id) {
  if (Platform.isWindows) return _aliveOnWindows(id);
  try {
    final r = Process.runSync('kill', ['-0', '$id']);
    if (r.exitCode == 0) return true;
    return !'${r.stderr}'.contains('No such process');
  } on ProcessException {
    return true;
  }
}

bool _aliveOnWindows(int id) {
  final code = calloc<Uint32>();
  try {
    final kernel = DynamicLibrary.open('kernel32.dll');
    final open = kernel.lookupFunction<IntPtr Function(Uint32, Int32, Uint32), int Function(int, int, int)>(
      'OpenProcess',
    );
    final exitCode = kernel.lookupFunction<Int32 Function(IntPtr, Pointer<Uint32>), int Function(int, Pointer<Uint32>)>(
      'GetExitCodeProcess',
    );
    final close = kernel.lookupFunction<Int32 Function(IntPtr), int Function(int)>('CloseHandle');
    const queryLimited = 0x1000, stillActive = 259;
    final h = open(queryLimited, 0, id);
    if (h == 0) return false;
    final ok = exitCode(h, code);
    close(h);
    return ok == 0 || code.value == stillActive;
  } catch (_) {
    return true;
  } finally {
    calloc.free(code);
  }
}
