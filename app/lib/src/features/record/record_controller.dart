import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:feijian_core/feijian_core.dart';
import 'package:feijian_engine/feijian_engine.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../../services/app_settings.dart';
import '../../services/audio_preview.dart';
import '../../services/disk_space.dart';
import '../../services/mic.dart';
import '../../services/sound/denoiser.dart';
import '../../services/sound/sound_models.dart';
import 'record_session.dart';

/// 补在原片哪里。[start] == [end] 是插入，否则是替换这一句。
class PatchTarget {
  const PatchTarget({
    required this.source,
    required this.start,
    required this.end,
    required this.duration,
    this.channels = 2,
    this.text = '',
    this.reference,
  });

  /// 原片。
  final String source;
  final double start;
  final double end;

  /// 原片多长（秒）。
  final double duration;

  /// 原片音轨几个声道。
  final int channels;

  /// 这句的文字（提词）；插入、没有字幕时为空。
  final String text;

  /// 原片这附近说话有多响、底噪多大。
  final FilterLevels? reference;

  bool get insert => end <= start;
}

/// 录好的一条。
class Take {
  Take({
    required this.no,
    required this.pcm,
    required this.samples,
    required this.rms,
    required this.peaks,
    required this.peakDb,
  }) : levels = filterLevels(rms),
       trim = trimTake(rms, samples: samples);

  /// 第几条（删掉别的也不变）。
  final int no;

  /// 录下来的原始数据：48kHz 单声道 16 位。
  final String pcm;
  final int samples;
  final List<double> rms;

  /// 画波形用：每 1/[RecordController.peaksPerSecond] 秒的最大幅度。
  final List<double> peaks;
  final double peakDb;
  final FilterLevels levels;

  /// 裁掉首尾空白后留的这一段。
  final ({double start, double end}) trim;

  double get total => samples / takeSampleRate;
  double get seconds => trim.end - trim.start;

  /// 录坏了的地方，列表里标出来；没问题为 null。
  String? get flaw => switch (TakeLevel.of(peakDb)) {
    TakeLevel.clip => '有爆音',
    TakeLevel.low || TakeLevel.silent => '声音太小',
    TakeLevel.good => null,
  };
}

/// 存好的成品。
class RecordResult {
  const RecordResult(this.path, this.seconds);
  final String path;
  final double seconds;
}

enum RecordPhase { idle, countdown, recording, paused }

/// 麦克风用不了的原因。
enum MicTrouble {
  denied('还没允许非剪用麦克风', '在系统设置里打开，回来就能录'),
  none('没有找到麦克风', '插上或连上以后会自动出现'),
  failed('麦克风打不开', '可能正被别的软件占着，换一个试试'),
  noMedia('这台电脑缺少“媒体功能”，录不了音', '在 Windows 设置的“可选功能”里装上媒体功能包，重启就能录');

  const MicTrouble(this.title, this.hint);
  final String title;
  final String hint;
}

class RecordException implements Exception {
  const RecordException(this.message);
  final String message;
  @override
  String toString() => message;
}

/// 录音面板背后的流程：选麦克风、看电平、倒数、录、暂停、一句录好几条、试听、存成 WAV。全在本机。
///
/// 面板开着时麦克风一直收声音，“录”只是把收到的写进文件，所以起录没有延迟，还能把倒数结束前 0.15 秒补进去。
/// 边录边写盘：录多长都不占内存，中途出事已经录的还在。
class RecordController extends ChangeNotifier {
  RecordController({
    required this.executor,
    this.target,
    Mic? mic,
    Directory? workRoot,
    PcmDenoiser Function()? denoiser,
    this.countdownFrom = 3,
    Future<int?> Function(String dir)? freeSpace,
  }) : _given = mic,
       _root = workRoot ?? Directory(p.join(p.dirname(AppSettings.instance.file.path), 'recordings')),
       _freeSpace = freeSpace ?? freeDiskBytes,
       _denoiser = denoiser ?? (() => SherpaDenoiser(model: SoundModels.instance.denoiseModel));

  static const micKey = 'record.mic';
  static const prerollKey = 'record.preroll';
  static const peaksPerSecond = 40;
  static const _peakSamples = takeSampleRate ~/ peaksPerSecond;

  /// 补录时为原片的位置；自由录音为 null。
  final PatchTarget? target;
  final MediaExecutor executor;
  final Mic? _given;

  /// 用到才打开：AI 调用补录时根本不碰麦克风。
  Mic get _mic => _opened ??= _given ?? Mic.create();
  Mic? _opened;
  final Directory _root;
  final PcmDenoiser Function() _denoiser;
  final Future<int?> Function(String dir) _freeSpace;

  /// 倒数几下；测试里设成 0 直接开录。
  final int countdownFrom;

  bool _disposed = false;
  RecordSession? _session;
  Directory? get _dir => _session?.dir;

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  // ------------------------------------------------------------------ 麦克风

  List<MicDevice> devices = const [];
  MicDevice? device;
  MicTrouble? trouble;

  /// 第一次打开、系统还在问要不要允许。
  bool opening = true;

  StreamSubscription<Uint8List>? _sub;
  Timer? _watch;
  bool _connecting = false;

  /// 打开面板时调一次。
  Future<void> start() async {
    try {
      await prepare();
    } on FileSystemException catch (e) {
      // 临时文件夹都建不起来（磁盘满了、没有权限）：说清楚，不卡在“正在打开”。
      opening = false;
      notice = _noFolder(e);
      _notify();
      return;
    }
    if (_disposed) return;
    unawaited(_preparePreroll());
    unawaited(_lookBack());
    await connect();
    await _checkSpace();
    if (_disposed) return;
    // 没授权、没插麦克风时每两秒看一眼，好了自动接上，不用关掉面板重来；插拔了别的麦克风，列表也跟着变。
    _watch = Timer.periodic(const Duration(seconds: 2), (_) => unawaited(_check()));
  }

  static String _noFolder(FileSystemException e) => '放录音的文件夹建不起来，看看磁盘是不是满了（${e.osError?.message ?? e.message}）';

  /// 建好临时文件夹。只处理现成的录音（[importTake]）、不开麦克风时单独调。
  Future<void> prepare() async {
    final session = await RecordSession.create(_root, source: target?.source, start: target?.start);
    // 还没建好面板就关了：不留空文件夹。
    if (_disposed) return session.delete();
    _session = session;
  }

  // ------------------------------------------------------------------ 上次没存的

  List<File> _leftovers = const [];

  /// 上次意外退出、没来得及存的有几条。
  int get leftoverCount => _leftovers.length;

  Future<void> _lookBack() async {
    _leftovers = await RecordSession.leftovers(_root, source: target?.source, start: target?.start);
    if (_leftovers.isNotEmpty) _notify();
  }

  /// 把上次没存的放进列表。
  Future<void> recover() async {
    final files = _leftovers;
    _leftovers = const [];
    for (final f in files) {
      if (_disposed || _session == null) return;
      try {
        // 先在原地量好再挪过来：量的时候关掉面板，录音还在原来的地方，下次照样找得回来（5.54.6）。
        final m = await measureTake(f.path, peakSamples: _peakSamples);
        if (_disposed) return;
        final no = ++_no;
        final to = p.join(_dir!.path, 'take_$no.pcm');
        await _session!.adopt(f, to);
        _add(_take(no, to, m));
      } on FileSystemException {
        // 挪不动、读不了的跳过，原文件留着。
      }
    }
    _notify();
  }

  /// 现成的声音文件当作录好的一条（AI 调用补录时用）。
  Future<Take> importTake(String file) async {
    final no = ++_no;
    final to = p.join(_dir!.path, 'take_$no.pcm');
    final r = await executor.run([
      '-y', '-loglevel', 'error', '-i', file, '-map', '0:a:0', '-vn', '-ac', '1', '-ar', '$takeSampleRate', //
      '-f', 's16le', '-c:a', 'pcm_s16le', to,
    ]);
    if (!r.ok) throw const RecordException('补录的声音读不出来');
    if (File(to).lengthSync() < takeSampleRate * 2 * 0.1) throw const RecordException('补录的声音太短了');
    final m = await measureTake(to, peakSamples: _peakSamples);
    final take = _take(no, to, m);
    _add(take);
    return take;
  }

  static Take _take(int no, String pcm, ({int samples, List<double> rms, List<double> peaks, double peak}) m) =>
      Take(no: no, pcm: pcm, samples: m.samples, rms: m.rms, peaks: m.peaks, peakDb: amplitudeDb(m.peak));

  void _add(Take take) {
    takes.add(take);
    selected = take;
    _updateAutoDenoise();
  }

  // ------------------------------------------------------------------ 磁盘空间

  /// 录一分钟、再处理好存下来，前后一共要占多少：原始数据、处理时的中间文件和成品。
  static const _bytesPerMinute = 26 * 1000 * 1000;

  /// 少于这么多就不开录。
  static const _leastBytes = 40 * 1000 * 1000;

  /// 空间不多时提前说还能录多久；返回还能不能录。
  Future<bool> _checkSpace() async {
    final dir = _dir;
    final free = dir == null ? null : await _freeSpace(dir.path);
    if (free == null || _disposed) return true;
    if (free < _leastBytes) {
      notice = '磁盘快满了，腾出一些空间再录';
      _notify();
      return false;
    }
    final minutes = free ~/ _bytesPerMinute;
    if (minutes < 30 && !_spaceTold) {
      _spaceTold = true;
      notice = '磁盘只剩 ${free ~/ 1000000} MB，大约还能录 $minutes 分钟';
      _notify();
    }
    return true;
  }

  bool _spaceTold = false;

  Future<void> _check() async {
    if (_disposed || _connecting || phase != RecordPhase.idle) return;
    if (trouble != null) return connect();
    try {
      final now = await _mic.devices();
      if (_disposed || now.length == devices.length && now.every(devices.contains)) return;
      devices = now;
      _notify();
    } catch (_) {}
  }

  /// 接上麦克风：上次选的还在就用它，不在就用系统默认的。
  Future<void> connect([MicDevice? pick]) async {
    if (_connecting || _disposed) return;
    _connecting = true;
    try {
      await _sub?.cancel();
      _sub = null;
      if (!await _mic.allowed()) {
        trouble = MicTrouble.denied;
        return;
      }
      if (_disposed) return;
      devices = await _mic.devices();
      if (_disposed) return;
      if (devices.isEmpty) {
        trouble = MicTrouble.none;
        device = null;
        return;
      }
      final saved = AppSettings.instance.getString(micKey);
      device = pick ?? devices.where((d) => d.id == saved).firstOrNull;
      final stream = await _mic.open(device);
      if (_disposed) return;
      // 打开了才记下来：打不开的不记，下次不会又先去连它。
      if (pick != null) unawaited(AppSettings.instance.setString(micKey, pick.id));
      trouble = null;
      _sub = stream.listen(_onAudio, onError: (_) => _lost(), onDone: _lost);
    } on MediaFeatureMissing {
      trouble = MicTrouble.noMedia;
    } catch (_) {
      trouble = MicTrouble.failed;
    } finally {
      _connecting = false;
      opening = false;
      _level = -120;
      _notify();
    }
  }

  /// 麦克风断了（拔掉、蓝牙没电）：正在录的先收好、留着，再换到还在的麦克风。
  Future<void> _lost() async {
    if (_disposed || _connecting) return;
    _sub = null;
    final was = phase;
    if (was == RecordPhase.recording || was == RecordPhase.paused) {
      notice = '麦克风断开了，断开前录到的留着';
      await stopRecording();
    } else if (was == RecordPhase.countdown) {
      cancelCountdown();
    }
    await connect();
  }

  /// 要告诉用户的一句话（断开了、太短没留下、写不进去），面板显示后清掉。
  String? notice;

  // ------------------------------------------------------------------ 电平

  double _level = -120;

  /// 最近的峰值（dB）：上去快、下来慢，看得清。
  double get levelDb => _level;
  TakeLevel get level => TakeLevel.of(_level);

  /// 爆音提示停留到这个时候（一闪而过会看不见）。
  DateTime _clipUntil = DateTime(0);
  bool get clipping => DateTime.now().isBefore(_clipUntil);

  // ------------------------------------------------------------------ 录

  RecordPhase phase = RecordPhase.idle;

  /// 倒数还剩几。
  int countdown = 0;
  Timer? _countTimer;

  /// 正在录的这一条。
  RandomAccessFile? _file;
  String? _path;
  RmsAnalyzer? _analyzer;
  int _samples = 0;
  double _peak = 0;
  List<double> _peaks = [];
  double _bucket = 0;
  int _bucketSamples = 0;

  /// 倒数结束前最后一小段声音：开口早了一点也录得到。
  final List<Int16List> _recent = [];
  static const _recentSamples = takeSampleRate * 15 ~/ 100;

  List<double> get peaks => _peaks;
  double get elapsed => _samples / takeSampleRate;
  bool get active => phase != RecordPhase.idle;

  final List<Take> takes = [];
  Take? selected;
  int _no = 0;

  void _onAudio(Uint8List bytes) {
    if (_disposed || bytes.length < 2) return;
    // 来的数据不一定按 2 字节对齐，拷一份再看。
    final data = Int16List.sublistView(Uint8List.fromList(bytes), 0, bytes.length - bytes.length % 2);
    var top = 0;
    for (final v in data) {
      final a = v < 0 ? -v : v;
      if (a > top) top = a;
    }
    final db = amplitudeDb(top / 32768);
    final fall = 40 * data.length / takeSampleRate; // 每秒落 40 dB
    _level = math.max(db, _level - fall);
    if (TakeLevel.of(db) == TakeLevel.clip) _clipUntil = DateTime.now().add(const Duration(milliseconds: 1200));
    if (phase == RecordPhase.recording) {
      _write(data);
    } else {
      _recent.add(data);
      var have = _recent.fold(0, (n, d) => n + d.length);
      while (_recent.length > 1 && have - _recent.first.length >= _recentSamples) {
        have -= _recent.removeAt(0).length;
      }
    }
    _notify();
  }

  void _write(Int16List data) {
    final file = _file;
    if (file == null) return;
    try {
      file.writeFromSync(Uint8List.sublistView(data));
    } on FileSystemException catch (e) {
      // 磁盘满了：已经写进去的收好，不再往下录。
      notice = e.osError?.errorCode == 28 || e.osError?.errorCode == 112 ? '磁盘满了，录到这里的留着' : '录音写不进磁盘，录到这里的留着';
      unawaited(stopRecording());
      return;
    }
    _analyzer!.addInt16(data);
    _samples += data.length;
    for (final v in data) {
      final a = v.abs() / 32768;
      if (a > _bucket) _bucket = a;
      if (++_bucketSamples == _peakSamples) {
        _peaks.add(_bucket);
        _peak = math.max(_peak, _bucket);
        _bucket = 0;
        _bucketSamples = 0;
      }
    }
  }

  /// 空格、录音键：没在录就倒数开录；倒数时再按取消；在录（或暂停着）就停。
  Future<void> toggle() async {
    switch (phase) {
      case RecordPhase.idle:
        await beginCountdown();
      case RecordPhase.countdown:
        cancelCountdown();
      case RecordPhase.recording || RecordPhase.paused:
        await stopRecording();
    }
  }

  /// 正在存：不再开录，存完关面板时新录的会被一起清掉（5.54.6）。
  bool saving = false;

  Future<void> beginCountdown() async {
    if (phase != RecordPhase.idle || trouble != null || opening || _disposed || saving) return;
    if (_connecting) return; // 正在换麦克风：换好了再录
    if (_session == null) {
      notice = '放录音的文件夹建不起来，看看磁盘是不是满了';
      _notify();
      return;
    }
    await stopPlaying();
    _peaks = [];
    _samples = 0;
    notice = null;
    if (!await _checkSpace() || _disposed || phase != RecordPhase.idle) return;
    if (countdownFrom == 0) return _begin();
    phase = RecordPhase.countdown;
    countdown = countdownFrom;
    _notify();
    final clip = preroll ? _prerollClip : null;
    final round = ++_countRound;
    if (clip != null) {
      // 原片不够 3 秒（补在开头）时晚一点放，正好放完就开录。
      final wait = countdownFrom - clip.seconds;
      unawaited(
        Future<void>.delayed(Duration(milliseconds: math.max(0, (wait * 1000).round())), () async {
          // 取消了又马上重开的，上一轮的不放。
          if (phase == RecordPhase.countdown && round == _countRound) {
            await _startPlaying('original', clip.path, clip.seconds);
          }
        }),
      );
    }
    _countTimer = Timer.periodic(const Duration(seconds: 1), (t) async {
      if (--countdown > 0) return _notify();
      t.cancel();
      final played = playing == 'original';
      await stopPlaying();
      // 刚放过原片：倒数结束前那一小段里是喇叭放的原片，别补进录音（5.54.6）。
      if (played) _recent.clear();
      if (phase == RecordPhase.countdown && round == _countRound) await _begin();
    });
  }

  int _countRound = 0;

  void cancelCountdown() {
    if (phase != RecordPhase.countdown) return;
    _countRound++;
    _countTimer?.cancel();
    phase = RecordPhase.idle;
    unawaited(stopPlaying());
    _notify();
  }

  Future<void> _begin() async {
    if (_disposed || _sub == null || trouble != null) {
      // 倒数时麦克风断了、换了没换成：不进“正在录”，回到能录的样子。
      phase = RecordPhase.idle;
      _notify();
      return;
    }
    _no++;
    _path = p.join(_dir!.path, 'take_$_no.pcm');
    try {
      _file = File(_path!).openSync(mode: FileMode.write);
    } on FileSystemException catch (e) {
      phase = RecordPhase.idle;
      notice = '录音写不进磁盘：${e.osError?.message ?? e.message}';
      _notify();
      return;
    }
    _analyzer = RmsAnalyzer(takeSampleRate);
    _samples = 0;
    _peak = 0;
    _peaks = [];
    _bucket = 0;
    _bucketSamples = 0;
    phase = RecordPhase.recording;
    final recent = [..._recent];
    _recent.clear();
    recent.forEach(_write);
    _notify();
  }

  void togglePause() {
    if (phase == RecordPhase.recording) {
      phase = RecordPhase.paused;
    } else if (phase == RecordPhase.paused) {
      _recent.clear();
      phase = RecordPhase.recording;
    } else {
      return;
    }
    _notify();
  }

  /// 停下来，收成一条；太短的（误按）不留。
  Future<Take?> stopRecording() async {
    if (phase != RecordPhase.recording && phase != RecordPhase.paused) return null;
    phase = RecordPhase.idle;
    _closeFile();
    final analyzer = _analyzer!, path = _path!, no = _no;
    if (_samples < takeSampleRate * 0.3) {
      await deleteQuietly(path);
      notice ??= '太短了，没留下';
      // 中间没有别的占了号（找回上次的）才退回去，不然会撞号。
      if (_no == no) _no--;
      _peaks = [];
      _samples = 0;
      _notify();
      return null;
    }
    final take = Take(
      no: no,
      pcm: path,
      samples: _samples,
      rms: analyzer.close(),
      peaks: _peaks,
      peakDb: amplitudeDb(math.max(_peak, _bucket)),
    );
    _add(take);
    _peaks = [];
    _samples = 0;
    _notify();
    return take;
  }

  /// 关文件；磁盘出了问题关不上的也不拦着后面收尾。
  void _closeFile() {
    try {
      _file?.closeSync();
    } on FileSystemException {
      // 写进去多少算多少。
    }
    _file = null;
  }

  void select(Take take) {
    if (selected == take) return;
    selected = take;
    _updateAutoDenoise();
    _notify();
  }

  /// 删掉一条，返回它原来排第几（撤销时放回去）。文件留到关面板再清。
  int remove(Take take) {
    final i = takes.indexOf(take);
    if (i < 0) return i;
    if (playing == 'take-${take.no}') unawaited(stopPlaying());
    takes.removeAt(i);
    if (selected == take) selected = takes.isEmpty ? null : takes[math.min(i, takes.length - 1)];
    _updateAutoDenoise();
    _notify();
    return i;
  }

  void restore(Take take, int at) {
    if (_disposed || at < 0 || takes.contains(take)) return;
    takes.insert(math.min(at, takes.length), take);
    selected = take;
    _updateAutoDenoise();
    _notify();
  }

  // ------------------------------------------------------------------ 处理

  /// 响度：补录对齐原片附近；自由录音没有原片，调到短视频常用的响度（和觅音的“统一音量”一样）。
  bool matchLoudness = true;

  /// 降噪。补录默认看原片（见 [takeNeedsDenoise]），自己点过以后听用户的。
  bool denoise = false;
  bool _denoiseTouched = false;

  /// 该降噪但模型还没下载：开关先关着，旁边说一声。
  bool denoiseAdvised = false;

  /// 自由录音：去停顿（过滤的“精炼”档）。
  bool cutPauses = false;

  void setDenoise(bool on) {
    _denoiseTouched = true;
    denoise = on;
    unawaited(stopPlaying());
    _notify();
  }

  void setMatchLoudness(bool on) {
    matchLoudness = on;
    unawaited(stopPlaying());
    _updateAutoDenoise();
    _notify();
  }

  void setCutPauses(bool on) {
    cutPauses = on;
    unawaited(stopPlaying());
    _notify();
  }

  void _updateAutoDenoise() {
    final t = target, ref = target?.reference, take = selected;
    if (t == null || ref == null || take == null) return;
    denoiseAdvised = takeNeedsDenoise(
      source: t.source,
      referenceFloorDb: ref.floorDb,
      takeFloorDb: take.levels.floorDb,
      gainDb: gainOf(take),
    );
    if (!_denoiseTouched) denoise = denoiseAdvised && SoundModels.instance.denoiseReady;
  }

  /// 这一条要调大、调小多少。
  double gainOf(Take take) {
    final ref = target?.reference;
    if (ref == null || !matchLoudness) return 0;
    return matchGainDb(referenceSpeechDb: ref.speechDb, takeSpeechDb: take.levels.speechDb);
  }

  /// 去停顿后留哪几段（从裁好的开头算起）；没开或没有停顿时为 null。
  List<VoiceSegment>? _keep(Take take) {
    if (!cutPauses) return null;
    final (:start, :end) = take.trim;
    return [
      for (final (s, e) in detectVoiceSegments(
        take.rms,
        sampleRate: takeSampleRate,
        totalSamples: take.samples,
        mode: FilterMode.refined,
        levels: take.levels,
      ))
        if (math.min(e, end) - math.max(s, start) > 0.05) (math.max(s, start) - start, math.min(e, end) - start),
    ];
  }

  /// 处理完多长。
  double secondsOf(Take take) {
    final keep = _keep(take);
    return keep == null || keep.isEmpty ? take.seconds : keep.fold(0.0, (sum, s) => sum + s.$2 - s.$1);
  }

  /// 正在处理（降噪要等一会儿）。好几条一起处理时，全做完才算完。
  bool get rendering => _renderingCount > 0;
  int _renderingCount = 0;

  /// 关面板时停掉还在跑的 FFmpeg：Windows 上它占着文件，临时文件夹会删不掉。
  final _cancel = CancelToken();
  int _serial = 0;
  final Map<String, Future<String>> _rendered = {};

  /// 按现在的选项处理好一条，返回 WAV；同样的选项只做一次。
  Future<String> _render(Take take) {
    final gain = gainOf(take);
    final key = '${take.no}|${take.pcm}|$gain|$matchLoudness|$denoise|$cutPauses';
    final made = _rendered[key] ??= _make(
      take,
      gain,
      even: target == null && matchLoudness,
      denoise: denoise,
      keep: _keep(take),
    );
    return made.catchError((Object e) {
      _rendered.remove(key);
      throw e;
    });
  }

  Future<String> _make(
    Take take,
    double gain, {
    required bool even,
    required bool denoise,
    List<VoiceSegment>? keep,
  }) async {
    final base = p.join(_dir!.path, 'r${++_serial}');
    Future<void> run(List<String> args) async {
      if (_disposed) throw const SoundCancelled();
      final r = await executor.run(args, cancel: _cancel);
      if (r.cancelled || _disposed) throw const SoundCancelled();
      if (!r.ok) throw RecordException(r.log.trim().isEmpty ? '处理失败' : r.log.trim().split('\n').last);
    }

    _renderingCount++;
    _notify();
    try {
      var pcm = '$base.f32';
      await run(takePrepareArgs(pcm: take.pcm, output: pcm, start: take.trim.start, end: take.trim.end, gainDb: gain));
      if (denoise) {
        final clean = '${base}_clean.f32';
        await _denoiser().denoise(input: pcm, output: clean, channels: 1, isCancelled: () => _disposed);
        await deleteQuietly(pcm);
        pcm = clean;
      }
      await run(takeEncodeArgs(input: pcm, output: '$base.wav', seconds: take.seconds, keep: keep));
      await deleteQuietly(pcm);
      if (even) {
        // 降噪、去停顿以后再量：量的就是最后留下的这些声音。
        Future<LoudnessStats?> measure(String wav) async {
          final r = await executor.run(loudnessMeasureArgs(wav), cancel: _cancel);
          return r.ok ? parseLoudness(r.log) : null;
        }

        Future<double> off(String wav) async => evenGainDb(await measure(wav));

        final stats = await measure('$base.wav');
        var gain = evenGainDb(stats);
        // 响度本来就差不多、但中间有一下特别响的：不用调大小，峰值照样压到 -1.5 dB 以下（5.54.6）。
        final peaky = stats != null && !stats.silent && stats.truePeak > loudnessPeak;
        if (gain == 0 && !peaky) return '$base.wav';
        final out = '${base}_even.wav';
        await run(takeGainArgs(input: '$base.wav', output: out, gainDb: gain, limit: true));
        // 中间有一下特别响的（碰到桌子、喷麦）：它被压下去以后整体会偏小，从头再调一次。
        final left = gain > 0 ? await off(out) : 0.0;
        if (left >= 1) {
          gain = math.min(24, gain + left);
          await run(takeGainArgs(input: '$base.wav', output: out, gainDb: gain, limit: true));
        }
        await deleteQuietly('$base.wav');
        return out;
      }
      return '$base.wav';
    } finally {
      _renderingCount--;
      _notify();
    }
  }

  // ------------------------------------------------------------------ 试听

  /// 正在放什么：`take-1`、`context`、`original`；没在放为 null。
  String? playing;
  double _playSeconds = 0;
  final _clock = Stopwatch();
  AudioPreview? _player;
  Timer? _ticker;
  int _playSerial = 0;

  /// 放到哪了（0～1）。
  double get playhead => playing == null || _playSeconds <= 0 ? 0 : (position / _playSeconds).clamp(0.0, 1.0);
  double get position => _clock.elapsedMicroseconds / 1e6;

  Future<void> _startPlaying(String what, String wav, double seconds) async {
    await stopPlaying();
    if (_disposed) return;
    final mine = ++_playSerial;
    final player = await AudioPreview.start(wav, seconds: seconds);
    if (_disposed || mine != _playSerial) {
      player.stop();
      return;
    }
    _player = player;
    playing = what;
    _playSeconds = seconds;
    _clock
      ..reset()
      ..start();
    _ticker = Timer.periodic(const Duration(milliseconds: 33), (_) => _notify());
    unawaited(
      player.done.then((ok) {
        if (mine != _playSerial) return;
        if (!ok) notice = '放不出声音，看看电脑的扬声器能不能用';
        unawaited(stopPlaying());
      }),
    );
    _notify();
  }

  Future<void> stopPlaying() async {
    _playSerial++;
    _player?.stop();
    _player = null;
    _ticker?.cancel();
    _ticker = null;
    _clock.stop();
    if (playing == null) return;
    playing = null;
    _notify();
  }

  /// 试听一条（处理好的样子）；正在放它就停。
  Future<void> playTake(Take take) async {
    final what = 'take-${take.no}';
    if (playing == what) return stopPlaying();
    await stopPlaying();
    final mine = _playSerial;
    final wav = await _render(take);
    // 处理的这一会儿里点了别的、开录了、改了选项：这次不放了（5.54.6，原来会在录音时突然响起来）。
    if (!_stillWanted(mine)) return;
    await _startPlaying(what, wav, secondsOf(take));
  }

  /// 从点下试听到真放出来之间，没有别的操作打断。
  bool _stillWanted(int serial) => !_disposed && serial == _playSerial && phase == RecordPhase.idle;

  /// 前后各接几秒原片一起听：接缝听不听得出来，一听就知道。
  Future<void> playInContext(Take take) async {
    final t = target!;
    if (playing == 'context') return stopPlaying();
    await stopPlaying();
    final mine = _playSerial;
    final wav = await _render(take);
    if (!_stillWanted(mine)) return;
    final out = p.join(_dir!.path, 'context_${++_serial}.wav');
    final r = await executor.run(
      spliceAroundArgs(
        source: t.source,
        take: wav,
        output: out,
        cutStart: t.start,
        cutEnd: math.max(t.start, t.end),
        duration: t.duration,
        channels: t.channels,
      ),
    );
    if (!_stillWanted(mine)) return;
    if (!r.ok) throw const RecordException('接不上原片的声音（文件可能挪走了）');
    final before = math.min(takeContextSeconds, t.start);
    final after = math.min(takeContextSeconds, math.max(0.0, t.duration - math.max(t.start, t.end)));
    await _startPlaying('context', out, before + secondsOf(take) + after);
  }

  // 原片：听前 3 秒，和倒数时放的那一段。

  /// 倒数时放原片前 3 秒，放完正好接着说：语气、节奏跟得上，又不会录进去。
  bool get preroll => target != null && target!.start > 0.3 && AppSettings.instance.getString(prerollKey) != 'off';
  set preroll(bool on) {
    unawaited(AppSettings.instance.setString(prerollKey, on ? 'on' : 'off').then((_) => _notify()));
  }

  ({String path, double seconds})? _prerollClip;

  Future<void> _preparePreroll() async {
    final t = target;
    if (t == null || t.start <= 0.3) return;
    final start = math.max(0.0, t.start - takeContextSeconds);
    final out = p.join(_dir!.path, 'before.wav');
    final r = await executor.run(
      originalClipArgs(source: t.source, output: out, start: start, end: t.start, channels: t.channels),
    );
    if (r.ok && !_disposed) _prerollClip = (path: out, seconds: t.start - start);
  }

  /// 听原片：前 3 秒，替换时接着把原来那句也放完。
  Future<void> playOriginal() async {
    if (playing == 'original') return stopPlaying();
    await stopPlaying();
    final mine = _playSerial;
    final t = target!;
    final start = math.max(0.0, t.start - takeContextSeconds), end = t.insert ? t.start : t.end;
    // 只取一次；连点两下的第二下等第一下取完，不去放写了一半的文件。
    final out = await (_original ??= _cutOriginal(t, start, end));
    if (!_stillWanted(mine)) return;
    await _startPlaying('original', out, end - start);
  }

  Future<String>? _original;

  Future<String> _cutOriginal(PatchTarget t, double start, double end) async {
    final out = p.join(_dir!.path, 'original.wav');
    final r = await executor.run(
      originalClipArgs(source: t.source, output: out, start: start, end: end, channels: t.channels),
      cancel: _cancel,
    );
    if (r.ok) return out;
    _original = null;
    throw const RecordException('原片的声音读不出来（文件可能挪走了）');
  }

  // ------------------------------------------------------------------ 存

  /// 把选中的这条按现在的选项处理好，存到 [to]，返回多长。
  Future<double> export(String to) async {
    final take = selected!;
    await File(await _render(take)).copy(to);
    return secondsOf(take);
  }

  /// 把选中的这条存成 WAV。补录放原片旁边（那里写不进去就放 [fallback]），自由录音放 [fallback]。
  Future<RecordResult> save({required String fallback, required DateTime now, bool Function(String)? taken}) async {
    final take = selected!;
    saving = true;
    _notify();
    try {
      await stopPlaying();
      return await _save(take, fallback: fallback, now: now, taken: taken);
    } finally {
      saving = false;
      _notify();
    }
  }

  Future<RecordResult> _save(
    Take take, {
    required String fallback,
    required DateTime now,
    bool Function(String)? taken,
  }) async {
    final wav = await _render(take);
    bool used(String f) => FileSystemEntity.typeSync(f) != FileSystemEntityType.notFound || (taken?.call(f) ?? false);
    Future<String> to(String out) => writeOutput(out, (temp) => File(wav).copy(temp));
    final t = target;
    String path;
    if (t == null) {
      path = await to(recordingOutputPath(fallback, now, taken: used));
    } else {
      try {
        path = await to(patchOutputPath(t.source, p.dirname(t.source), taken: used));
      } on FileSystemException {
        path = await to(patchOutputPath(t.source, fallback, taken: used));
      }
    }
    return RecordResult(path, secondsOf(take));
  }

  @override
  void dispose() {
    _disposed = true;
    _watch?.cancel();
    _countTimer?.cancel();
    _ticker?.cancel();
    _player?.stop();
    _closeFile();
    _cancel.cancel();
    final sub = _sub;
    unawaited(
      () async {
        await sub?.cancel();
        if (_opened case final mic?) {
          try {
            await mic.close();
          } catch (_) {}
          await mic.dispose();
        }
        await _session?.delete();
      }().whenComplete(_closed.complete),
    );
    super.dispose();
  }

  final _closed = Completer<void>();

  /// 关掉以后，麦克风松开、临时文件夹删完时完成。
  Future<void> get closed => _closed.future;
}
