import 'dart:io';

import 'package:feijian/src/features/subtitle/subtitle_controller.dart';
import 'package:feijian/src/services/asr/local_asr.dart';
import 'package:feijian/src/services/app_progress.dart';
import 'package:feijian/src/services/app_settings.dart';
import 'package:feijian/src/services/engine_service.dart';
import 'package:feijian/src/services/proofread_settings.dart';
import 'package:feijian_core/feijian_core.dart';
import 'package:feijian_engine/feijian_engine.dart';
import 'package:feijian_online/feijian_online.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

/// 只把“转识别用的音频”这一步写成假文件。
class FakeExecutor implements MediaExecutor {
  final runs = <List<String>>[];

  @override
  String get description => 'fake';

  @override
  Future<String?> version() async => 'fake';

  @override
  Future<ProbeResult> probe(String path) async => result;

  ProbeResult result = const ProbeResult(duration: null, hasAudio: true, hasVideo: true);

  @override
  Future<RunResult> run(
    List<String> args, {
    Duration? totalDuration,
    void Function(double)? onProgress,
    void Function(String)? onLog,
    CancelToken? cancel,
  }) async {
    runs.add(args);
    if (p.isAbsolute(args.last)) await File(args.last).writeAsString('mp3');
    return const RunResult(exitCode: 0, cancelled: false, log: '');
  }
}

void main() {
  late Directory tmp;
  late String out;
  late FakeExecutor executor;
  final transcribed = <String>[];
  List<SubtitleLine> Function() nextLines = () => const [];
  DownloadResult Function(String url, String dir) nextDownload = (_, _) => const DownloadResult.failure('x');

  SubtitleController make() => SubtitleController(
    EngineService.withExecutor(executor),
    transcribe: (path, {required duration, onProgress, script, onAligned, corrections, onCorrected}) async {
      transcribed.add(path);
      expect(File(path).existsSync(), isTrue, reason: '识别时预处理的音频应该存在');
      return nextLines();
    },
    download: (url, dir, {onProgress}) async {
      onProgress?.call(0.5, 1024 * 1024);
      return nextDownload(url, dir);
    },
    now: () => DateTime(2026, 11, 29, 22, 1, 2),
    tempRoot: Directory(p.join(tmp.path, 'temp'))..createSync(),
  );

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('subtitle_controller_test');
    out = p.join(tmp.path, '保存位置');
    executor = FakeExecutor();
    transcribed.clear();
    AppSettings.instance = AppSettings(File(p.join(tmp.path, 'settings.json')));
  });

  tearDown(() async => tmp.delete(recursive: true));

  test('本地识别：转 16k 单声道 PCM → 识别 → 非丨已提取_时间/文件名.srt + txt', () async {
    final video = File(p.join(tmp.path, '采访.MP4'))..writeAsStringSync('v');
    nextLines = () => const [SubtitleLine(0, 1, '大家好'), SubtitleLine(1, 2, '我是非哥')];
    final c = make();
    final o = await c.recognizeFile(video.path, out);

    final dir = p.join(out, '非丨已提取_20261129_220102');
    expect(o.exportDir, dir);
    expect(o.srtPath, p.join(dir, '采访.srt'));
    expect(File(o.srtPath).readAsStringSync(), startsWith('1\n00:00:00,000 --> 00:00:01,000\n大家好\n\n2\n'));
    expect(File(o.txtPath).readAsStringSync(), '大家好\n我是非哥');
    expect(executor.runs.single, containsAllInOrder(['-ar', '16000', '-ac', '1']));
    expect(AppProgress.current.value!.label, '100% - 处理完成');
    expect(Directory(p.join(tmp.path, 'temp')).listSync(), isEmpty, reason: '临时文件已清理');
    expect(c.recognizing, isFalse);
  });

  test('Final Cut 字幕：默认不出，打开后记住、多出一份跟着原片尺寸和帧率的 fcpxml', () async {
    final video = File(p.join(tmp.path, '竖拍.mov'))..writeAsStringSync('v');
    nextLines = () => const [SubtitleLine(0, 1, '大家好')];
    // 手机竖拍：横屏编码 + 旋转 90°。
    executor.result = const ProbeResult(
      duration: Duration(seconds: 4),
      hasAudio: true,
      hasVideo: true,
      width: 1920,
      height: 1080,
      rotation: 90,
      frameRate: '30000/1001',
    );
    final off = await make().recognizeFile(video.path, out);
    expect(off.fcpxmlPath, isNull);
    expect(Directory(off.exportDir).listSync(), hasLength(2));

    await make().setFinalCut(true);
    final c = make();
    expect(c.finalCut, isTrue, reason: '记住了');
    final on = await c.recognizeFile(video.path, out);
    expect(on.fcpxmlPath, p.join(on.exportDir, '竖拍.fcpxml'));
    final xml = File(on.fcpxmlPath!).readAsStringSync();
    expect(xml, contains('frameDuration="1001/30000s" width="1080" height="1920"'));
    expect(xml, contains('>大家好</text-style>'));

    // AI 调用时指定的只管这一次。
    final once = SubtitleController(EngineService.withExecutor(executor), finalCutOnce: false);
    expect(once.finalCut, isFalse);
    expect(SubtitleController.savedFinalCut, isTrue);
  });

  test('对稿：口播稿交给识别，改了哪些写进对稿记录；用完清掉', () async {
    final video = File(p.join(tmp.path, '口播.mp4'))..writeAsStringSync('v');
    final scriptFile = File(p.join(tmp.path, '口播稿.md'))..writeAsStringSync('# 标题\n\n然后打开豆包**电脑版**。');
    String? got;
    final c = SubtitleController(
      EngineService.withExecutor(executor),
      transcribe: (path, {required duration, onProgress, script, onAligned, corrections, onCorrected}) async {
        got = script;
        onAligned?.call(const ScriptAlignment([], [ScriptFix(38.6, '店', '电'), ScriptFix(38.9, '板', '版')], 0.96));
        return const [SubtitleLine(0, 2, '然后打开豆包电脑版')];
      },
      now: () => DateTime(2026, 12, 10, 9, 0, 0),
      tempRoot: Directory(p.join(tmp.path, 'temp'))..createSync(),
    );
    expect(await c.loadScript(p.join(tmp.path, '没有.txt')), contains('读不出'));
    expect(await c.loadScript(scriptFile.path), isNull);
    expect(c.script!.name, '口播稿.md');
    final o = await c.recognizeFile(video.path, out);
    expect(got, '标题\n\n然后打开豆包电脑版。', reason: 'Markdown 记号去掉后交给识别');
    expect(o.scriptFixes, 2);
    expect(o.scriptMismatch, isFalse);
    expect(p.basename(o.fixesPath!), '口播-校对记录.txt');
    final record = File(o.fixesPath!).readAsStringSync();
    expect(record, contains('按口播稿《口播稿.md》改了 2 处'));
    expect(record, contains('00:38.6  店 → 电'));
    expect(AppProgress.current.value!.label, '100% - 处理完成，改了 2 处错字');
    expect(c.script, isNull, reason: '下一条视频是另一份稿子');
  });

  test('对稿：稿子和视频对不上时不用它，如实告诉用户', () async {
    final video = File(p.join(tmp.path, '口播.mp4'))..writeAsStringSync('v');
    final scriptFile = File(p.join(tmp.path, '别的稿子.txt'))..writeAsStringSync('春眠不觉晓');
    final c = SubtitleController(
      EngineService.withExecutor(executor),
      transcribe: (path, {required duration, onProgress, script, onAligned, corrections, onCorrected}) async {
        onAligned?.call(const ScriptAlignment([], [], 0.1));
        return const [SubtitleLine(0, 2, '今天讲个工具')];
      },
      tempRoot: Directory(p.join(tmp.path, 'temp'))..createSync(),
    );
    await c.loadScript(scriptFile.path);
    final o = await c.recognizeFile(video.path, out);
    expect(o.scriptMismatch, isTrue);
    expect(o.scriptFixes, isNull);
    expect(o.fixesPath, isNull);
    expect(AppProgress.current.value!.label, '100% - 处理完成');
  });

  group('校对', () {
    late ProofreadSettings proofread;
    late List<List<LlmMessage>> asked;

    SubtitleController withAi(String Function() answer, {Map<String, String>? got}) {
      asked = [];
      return SubtitleController(
        EngineService.withExecutor(executor),
        transcribe: (path, {required duration, onProgress, script, onAligned, corrections, onCorrected}) async {
          got?.addAll(corrections ?? const {});
          if (corrections?.containsKey('辉哥') ?? false) onCorrected?.call(const [ScriptFix(1.2, '辉哥', '非哥')]);
          return const [SubtitleLine(0, 1, '大家好我是非哥'), SubtitleLine(1, 2, '打开豆包店脑板')];
        },
        tempRoot: Directory(p.join(tmp.path, 'temp'))..createSync(),
        proofread: proofread,
        aiClient: () async => _FakeLlm((m) {
          asked.add(m);
          return answer();
        }),
      );
    }

    setUp(() => proofread = ProofreadSettings());

    test('常用词纠正表交给识别，改了哪些写进校对记录；没开 AI 时不联网', () async {
      final video = File(p.join(tmp.path, '口播.mp4'))..writeAsStringSync('v');
      await proofread.setWordsText('辉哥=非哥\n豆包电脑版');
      final got = <String, String>{};
      final c = withAi(() => fail('没开 AI 校对'), got: got);
      final o = await c.recognizeFile(video.path, out);
      expect(got, {'辉哥': '非哥'});
      expect(o.wordFixes, 1);
      expect(o.aiFixes, isNull);
      expect(File(o.fixesPath!).readAsStringSync(), contains('按常用词纠正表改了 1 处：\n\n00:01.2  辉哥 → 非哥'));
      expect(AppProgress.current.value!.label, '100% - 处理完成，改了 1 处错字');
    });

    test('开了 AI 校对：字幕文字、口播稿、常用词交给模型，通过检查的改动才用上', () async {
      final video = File(p.join(tmp.path, '口播.mp4'))..writeAsStringSync('v');
      File(p.join(tmp.path, '稿.txt')).writeAsStringSync('大家好，我是非哥。打开豆包电脑版。');
      await proofread.setWordsText('豆包电脑版');
      await proofread.setAiEnabled(true);
      final c = withAi(() => '{"fixes":[{"line":2,"from":"店脑板","to":"电脑版"},{"line":1,"from":"大家好","to":"各位观众朋友们好"}]}');
      await c.loadScript(p.join(tmp.path, '稿.txt'));
      final o = await c.recognizeFile(video.path, out);
      final user = asked.single.last.content;
      expect(user, contains('【常用词】\n豆包电脑版'));
      expect(user, contains('【口播稿】\n大家好，我是非哥。打开豆包电脑版。'));
      expect(user, contains('[2] 打开豆包店脑板'));
      expect(o.aiFixes, 1, reason: '改写的那条没有采用');
      expect(o.aiError, isNull);
      expect(File(o.srtPath).readAsStringSync(), contains('打开豆包电脑版'));
      expect(File(o.srtPath).readAsStringSync(), contains('大家好我是非哥'));
      expect(File(o.txtPath).readAsStringSync(), '大家好我是非哥\n打开豆包电脑版');
      expect(File(o.fixesPath!).readAsStringSync(), contains('AI 校对（假模型）改了 1 处：\n\n00:01.0  店脑板 → 电脑版'));
      expect(AppProgress.current.value!.label, '100% - 处理完成，改了 1 处错字');
    });

    test('AI 校对没成功：字幕照常导出，原因记在结果里', () async {
      final video = File(p.join(tmp.path, '口播.mp4'))..writeAsStringSync('v');
      await proofread.setAiEnabled(true);
      final c = withAi(() => throw LlmException('DeepSeek 的 key 不对'));
      final o = await c.recognizeFile(video.path, out);
      expect(o.aiError, 'DeepSeek 的 key 不对');
      expect(o.aiFixes, isNull);
      expect(File(o.txtPath).readAsStringSync(), '大家好我是非哥\n打开豆包店脑板');
      expect(AppProgress.current.value!.label, '100% - 处理完成');
      expect(c.recognizing, isFalse);
    });

    test('模型两次都没按格式回答：当作没有改动', () async {
      final video = File(p.join(tmp.path, '口播.mp4'))..writeAsStringSync('v');
      await proofread.setAiEnabled(true);
      final c = withAi(() => '字幕看起来没有问题。');
      final o = await c.recognizeFile(video.path, out);
      expect(asked, hasLength(2), reason: '重问一次');
      expect(o.aiFixes, 0);
      expect(o.aiError, isNull);
      expect(o.fixesPath, isNull);
    });
  });

  test('不支持的格式', () async {
    final c = make();
    expect(() => c.recognizeFile(p.join(tmp.path, 'a.txt'), out), throwsA(isA<FormatException>()));
  });

  test('识别出错时进度归零并给出友好提示', () async {
    final audio = File(p.join(tmp.path, 'a.wav'))..writeAsStringSync('a');
    final c = SubtitleController(
      EngineService.withExecutor(executor),
      transcribe: (path, {required duration, onProgress, script, onAligned, corrections, onCorrected}) async =>
          throw const AsrException('模型文件损坏'),
      tempRoot: Directory(p.join(tmp.path, 'temp'))..createSync(),
    );
    Object? error;
    try {
      await c.recognizeFile(audio.path, out);
    } catch (e) {
      error = e;
    }
    expect(AppProgress.current.value!.percent, 0);
    expect(friendlyAsrError(error!), '识别失败：模型文件损坏');
    expect(friendlyAsrError(const AsrModelsMissing()), '还没有下载识别模型');
    expect(friendlyAsrError(Exception('其他错误')), '其他错误');
  });

  test('提取文案：下载到临时目录 → 识别 → 以视频标题保存', () async {
    nextLines = () => const [SubtitleLine(0, 1, '文案第一句')];
    String? downloadDir;
    nextDownload = (url, dir) {
      downloadDir = dir;
      final f = File(p.join(dir, 'v.mp4'))..writeAsStringSync('v');
      return DownloadResult.success(filePath: f.path, title: '非哥/教程:第1集', source: 'direct-http');
    };
    final c = make();
    final o = await c.extractLink('https://b23.tv/x', out);
    expect(p.basename(o.srtPath), '非哥_教程_第1集.srt');
    expect(o.title, '非哥/教程:第1集');
    expect(o.text, '文案第一句');
    expect(p.isWithin(p.join(tmp.path, 'temp'), downloadDir!), isTrue, reason: '视频下到临时目录，不进保存位置');
    expect(Directory(p.join(tmp.path, 'temp')).listSync(), isEmpty);
    expect(c.extracting, isFalse);
  });

  test('图集没有音轨，不能提取', () async {
    nextDownload = (url, dir) =>
        DownloadResult.success(filePath: dir, title: '图文', source: 'album-images', isAlbum: true, imageCount: 3);
    expect(() => make().extractLink('https://xhslink.com/a', out), throwsA(predicate((e) => '$e'.contains('图集没有音轨'))));
  });

  test('下载、提取文案时顶部进度条跟着走：先解析链接，再按下了多少走', () async {
    final labels = <String>[];
    void listen() => labels.add(AppProgress.current.value!.label);
    AppProgress.current.addListener(listen);
    addTearDown(() => AppProgress.current.removeListener(listen));
    nextDownload = (url, dir) {
      final f = File(p.join(dir, 'v.mp4'))
        ..createSync(recursive: true)
        ..writeAsStringSync('v');
      return DownloadResult.success(filePath: f.path, title: '标题', source: 'direct-http');
    };
    final r = await make().downloadLink('https://b23.tv/x', out);
    expect(r.ok, isTrue);
    expect(labels, ['2% - 正在解析链接...', '52% - 正在下载 1.0MB', '100% - 下载完成']);

    labels.clear();
    nextLines = () => const [SubtitleLine(0, 1, '文案')];
    await make().extractLink('https://b23.tv/x', out);
    expect(labels.take(2), ['2% - 正在解析链接...', '24% - 正在下载 1.0MB']);
    expect(labels.last, startsWith('100% - '));
  });

  test('下载失败的错误原样返回', () async {
    nextDownload = (url, dir) => const DownloadResult.failure('yt-dlp失败: x; 直链下载失败: y');
    final r = await make().downloadLink('https://v.douyin.com/a', out);
    expect(r.ok, isFalse);
    expect(r.error, contains('直链下载失败'));
    expect(AppProgress.current.value!.percent, 0);
  });

  test('同一秒导出两次不覆盖上一次的字幕', () async {
    final a = File(p.join(tmp.path, '采访.mp4'))..writeAsStringSync('v');
    nextLines = () => const [SubtitleLine(0, 1, '你好')];
    final c = make();
    final o1 = await c.recognizeFile(a.path, out);
    final o2 = await c.recognizeFile(a.path, out);
    expect(o2.exportDir, '${o1.exportDir}_2');
    expect(File(o1.srtPath).existsSync(), isTrue);
  });

  test('没有声音的文件直接说明', () async {
    final v = File(p.join(tmp.path, '无声.mp4'))..writeAsStringSync('v');
    final c = SubtitleController(
      EngineService.withExecutor(_SilentExecutor()),
      transcribe: (path, {required duration, onProgress, script, onAligned, corrections, onCorrected}) async =>
          fail('不应识别'),
      tempRoot: Directory(p.join(tmp.path, 'temp'))..createSync(),
    );
    await expectLater(c.recognizeFile(v.path, out), throwsA(predicate((e) => '$e'.contains('没有声音'))));
    expect(c.recognizing, isFalse);
  });

  test('识别中再拖一个：提示稍等，不同时跑两个', () async {
    final a = File(p.join(tmp.path, 'a.mp4'))..writeAsStringSync('v');
    nextLines = () => const [SubtitleLine(0, 1, '你好')];
    final c = make();
    final first = c.recognizeFile(a.path, out);
    await expectLater(c.recognizeFile(a.path, out), throwsA(predicate((e) => '$e'.contains('请稍等'))));
    await first;
  });

  test('真实 FFmpeg：音轨晚开始时识别用的音频前面补上静音，字幕时间对得上原片', () async {
    final real = ProcessMediaExecutor(FfmpegBinaries.locate());
    if (await real.version() == null) return markTestSkipped('找不到 ffmpeg');
    final v = p.join(tmp.path, '音轨晚3秒.mkv');
    final r = await real.run([
      '-y', '-loglevel', 'error', '-f', 'lavfi', '-i', 'testsrc=s=160x120:r=25:d=6', //
      '-itsoffset', '3', '-f', 'lavfi', '-i', 'sine=d=2', '-map', '0:v', '-map', '1:a', '-c:v', 'libx264', v,
    ]);
    expect(r.ok, isTrue, reason: r.log);
    double? pcmSeconds;
    final c = SubtitleController(
      EngineService.withExecutor(real),
      transcribe: (path, {required duration, onProgress, script, onAligned, corrections, onCorrected}) async {
        pcmSeconds = File(path).lengthSync() / 2 / 16000;
        return const [SubtitleLine(3, 5, '晚开始的声音')];
      },
      now: () => DateTime(2026, 12, 3),
      tempRoot: Directory(p.join(tmp.path, 'temp'))..createSync(),
    );
    await c.recognizeFile(v, out);
    expect(pcmSeconds, closeTo(5, 0.15), reason: '前 3 秒静音 + 2 秒声音');
  });
}

class _SilentExecutor extends FakeExecutor {
  @override
  Future<ProbeResult> probe(String path) async => const ProbeResult(duration: null, hasAudio: false, hasVideo: true);
}

class _FakeLlm implements LlmClient {
  _FakeLlm(this.answer);

  final String Function(List<LlmMessage> messages) answer;

  @override
  String get label => '假模型';

  @override
  bool get isLocalCli => false;

  @override
  Future<String> chat(List<LlmMessage> messages, {bool jsonOutput = false, LlmCancelToken? cancel}) async =>
      answer(messages);
}
