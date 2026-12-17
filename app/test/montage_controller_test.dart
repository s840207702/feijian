import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:feijian/src/features/montage/montage_controller.dart';
import 'package:feijian/src/services/engine_service.dart';
import 'package:feijian_core/feijian_core.dart';
import 'package:feijian_engine/feijian_engine.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

/// 不跑 ffmpeg：文件名里的数字就是时长（秒），含 broken 的读不出，含 busy 的前 [busyTimes] 次读不出；运行时写一个小文件当输出。
/// 文件名含 longaudio 的：音轨比画面长 4 秒（容器时长 = 画面 + 4）；含 rot 的：横屏编码 + 旋转 90°。
class FakeExecutor implements MediaExecutor {
  final runs = <List<String>>[];
  String? failEncoder;

  /// 文件名含 busy 的，前几次读不出（像被别的软件占着）。
  int busyTimes = 0;
  final probes = <String, int>{};

  /// 前 [holdAfter] 条成片立即完成，之后的等 [gate] 放行。
  int? holdAfter;
  final gate = Completer<void>();
  int _done = 0;

  @override
  String get description => 'fake';

  @override
  Future<String?> version() async => 'fake';

  @override
  Future<ProbeResult> probe(String path) async {
    final name = p.basenameWithoutExtension(path);
    final times = probes[name] = (probes[name] ?? 0) + 1;
    if (name.contains('broken')) throw const ProbeFailedException('ffprobe', [], 'Invalid data', 1);
    if (name.contains('busy') && times <= busyTimes) throw const ProcessException('ffprobe', [], '拒绝访问', 5);
    final seconds = int.parse(RegExp(r'(\d+)$').firstMatch(name)!.group(1)!);
    final longAudio = name.contains('longaudio');
    return ProbeResult(
      duration: Duration(seconds: seconds + (longAudio ? 4 : 0)),
      videoDuration: seconds.toDouble(),
      hasAudio: !name.startsWith('silent'),
      hasVideo: true,
      width: name.contains('rot') || name.contains('wide') ? 1920 : 1080,
      height: name.contains('rot') || name.contains('wide') ? 1080 : 1920,
      rotation: name.contains('rot') ? 90 : 0,
    );
  }

  @override
  Future<RunResult> run(
    List<String> args, {
    Duration? totalDuration,
    void Function(double)? onProgress,
    void Function(String)? onLog,
    CancelToken? cancel,
  }) async {
    runs.add(args);
    if (failEncoder != null && args.contains(failEncoder)) {
      return const RunResult(exitCode: 1, cancelled: false, log: 'encoder error');
    }
    if (args.last.endsWith('.mp4') && holdAfter != null && _done++ >= holdAfter!) await gate.future;
    if (args.last.endsWith('.mp4')) await File(args.last).writeAsString('montage');
    return const RunResult(exitCode: 0, cancelled: false, log: '');
  }
}

/// 能逐帧给画面的假执行器：每个素材 30fps，每 [shotSeconds] 秒换一个镜头（整体换颜色）；
/// 文件名含 black 的开头 2 秒是黑场，含 freeze 的最后 4 秒定格。
class StreamingExecutor extends FakeExecutor implements FrameStreamer {
  final double shotSeconds = 3;
  int streamed = 0;
  bool hang = false;

  /// 文件名含这个词的素材分析失败（ffmpeg 非零退出）。
  String? failFor;

  @override
  Future<RunResult> streamFrames(
    List<String> args, {
    required int frameBytes,
    required void Function(Uint8List frame) onFrame,
    CancelToken? cancel,
  }) async {
    streamed++;
    final path = args[args.indexOf('-i') + 1];
    final name = p.basenameWithoutExtension(path);
    if (failFor != null && name.contains(failFor!)) return const RunResult(exitCode: 1, cancelled: false, log: 'boom');
    final seconds = int.parse(RegExp(r'(\d+)$').firstMatch(name)!.group(1)!);
    final rnd = Random(name.hashCode);
    final frame = Uint8List(frameBytes);
    for (var f = 0; f < seconds * 30; f++) {
      if (cancel?.isCancelled ?? false) return const RunResult(exitCode: 1, cancelled: true, log: '');
      if (hang) await Future<void>.delayed(const Duration(milliseconds: 5));
      final t = f / 30;
      if (name.contains('black') && t < 2) {
        frame.fillRange(0, frameBytes, 0);
      } else if (name.contains('freeze') && t >= seconds - 4) {
        if (t == seconds - 4) {
          for (var i = 0; i < frameBytes; i++) {
            frame[i] = 90 + i % 60;
          }
        }
      } else {
        // 每个镜头一个底色，加一点噪点。
        final shot = t ~/ shotSeconds;
        final base = [40 + (shot * 97) % 180, 40 + (shot * 53) % 180, 40 + (shot * 151) % 180];
        for (var i = 0; i < frameBytes; i++) {
          frame[i] = (base[i % 3] + rnd.nextInt(12)).clamp(0, 255);
        }
      }
      onFrame(frame);
    }
    return const RunResult(exitCode: 0, cancelled: false, log: '');
  }
}

void main() {
  late Directory tmp;
  late String source;
  late String desktop;
  late FakeExecutor executor;
  late MontageController controller;
  final finished = <MontageBatchResult>[];

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('montage_controller_test');
    source = p.join(tmp.path, '素材');
    desktop = p.join(tmp.path, 'Desktop');
    await Directory(desktop).create(recursive: true);
    // 第一层 + 一级子目录；二级子目录、非视频不算。总时长 10+7+9 = 26 秒。
    for (final name in ['a10.mp4', 'B/b7.mov', 'B/deep/c99.mp4', 'silent9.mkv', 'readme.txt']) {
      await File(p.join(source, name)).create(recursive: true);
    }
    executor = FakeExecutor();
    finished.clear();
    controller =
        MontageController(
            EngineService.withExecutor(executor),
            defaultExport: () => desktop,
            now: () => DateTime(2026, 11, 29, 20, 1, 2),
            random: Random(5),
          )
          ..onBatchFinished = finished.add
          // 下面这些是“首尾相接”（4.0 规则）的用例；穿插的在文件末尾。
          ..mode = MontageMode.classic;
  });

  tearDown(() async {
    controller.dispose();
    await tmp.delete(recursive: true);
  });

  Future<MontageBatchResult> waitFinished() async {
    for (var i = 0; i < 2000 && finished.isEmpty; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(finished, isNotEmpty, reason: '没有收到完成回调');
    return finished.single;
  }

  test('拖入文件而不是目录时提示', () async {
    expect(await controller.setSource(p.join(source, 'a10.mp4')), '请拖入素材目录而不是文件');
  });

  test('读取素材时长，计算可合成数量', () async {
    expect(await controller.setSource(source), isNull);
    expect(controller.clipCount, 3);
    expect(controller.totalSeconds, 26);
    controller.setTarget('8');
    expect(controller.count, 3);
    controller.setTarget('30');
    expect(controller.count, 0);
    controller.setTarget('abc');
    expect(controller.count, 0);
  });

  test('读不出的素材跳过并提示', () async {
    await File(p.join(source, 'broken.mp4')).create();
    final msg = await controller.setSource(source);
    expect(msg, contains('broken.mp4'));
    expect(controller.clipCount, 3);
  });

  test('一时读不出的过一会儿再读一次，好了就照常用；坏文件不重读', () async {
    MontageController.retryDelay = Duration.zero;
    executor.busyTimes = 1;
    await File(p.join(source, 'busy6.mp4')).create();
    await File(p.join(source, 'broken.mp4')).create();
    final msg = await controller.setSource(source);
    expect(controller.clipCount, 4);
    expect(controller.unreadable, ['broken.mp4']);
    expect(msg, '有 1 个视频读不出时长，已跳过\nbroken.mp4：${ProbeProblem.broken.advice}');
    expect(executor.probes['busy6'], 2);
    expect(executor.probes['broken'], 1);
  });

  test('都读不出：按原因归到一起，写明怎么办，不显示成已就绪', () async {
    MontageController.retryDelay = Duration.zero;
    executor.busyTimes = 9;
    final dir = Directory(p.join(tmp.path, '都不行'))..createSync();
    for (final n in ['busy1', 'busy2', 'busy3', 'broken']) {
      File(p.join(dir.path, '$n.mp4')).createSync();
    }
    expect(
      await controller.setSource(dir.path),
      '4 个视频都读不出时长\n'
      'busy1.mp4、busy2.mp4 等 3 个：${ProbeProblem.tool.advice}\n'
      'broken.mp4：${ProbeProblem.broken.advice}',
    );
    expect(controller.source, isNull);
    expect(controller.scanning, isFalse);
    expect(executor.probes['busy1'], 2, reason: '只再试一次');
  });

  test('目录里没有视频', () async {
    final empty = await Directory(p.join(tmp.path, '空')).create();
    expect(await controller.setSource(empty.path), '输入文件夹及一级子目录中未找到任何视频文件！');
  });

  test('开始前的校验文案与 4.0 相同', () async {
    expect(await controller.start(), '请拖入素材目录！');
    await controller.setSource(source);
    expect(await controller.start(), '请填写单个合成时长！');
    controller.setTarget('x');
    expect(await controller.start(), '请输入有效的时长数值！');
    controller.setTarget('0');
    expect(await controller.start(), '合成时长必须大于0！');
    controller.setTarget('60');
    expect(await controller.start(), '视频总时长不足');
  });

  test('顺序合成：3 条 8 秒成片，写到桌面的“合成结果_时间”', () async {
    await controller.setSource(source);
    controller
      ..setTarget('8')
      ..setOrder(MontageOrder.sequence);
    expect(await controller.start(), isNull);
    final r = await waitFinished();

    final folder = p.join(desktop, '合成结果_20261129200102');
    expect(r.outputFolder, folder);
    expect(r.outputs.map(p.basename), ['montage_1.mp4', 'montage_2.mp4', 'montage_3.mp4']);
    // 任务队列同时跑两条，命令记录的先后不固定（建输出文件夹的磁盘操作谁先完成谁先记），
    // 输出写的又是临时文件名，所以按用到的素材排回第 1、2、3 条。
    String filter(List<String> a) => a[a.indexOf('-filter_complex') + 1];
    int order(List<String> a) =>
        filter(a).contains('anullsrc') ? 3 : (a.contains(p.join(source, 'B', 'b7.mov')) ? 2 : 1);
    final montageRuns = executor.runs.where((a) => a.contains('-filter_complex')).toList()
      ..sort((a, b) => order(a).compareTo(order(b)));
    expect(montageRuns, hasLength(3));
    expect(montageRuns.map(order), [1, 2, 3]);
    expect(montageRuns.map((a) => p.dirname(a.last)), everyElement(folder));
    // 顺序：a10.mp4、B/b7.mov、silent9.mkv（按相对路径自然排序，忽略大小写，与 4.0 相同）
    // 第一条：a10.mp4 从头取 8 秒（不跳转）；第二条：a10.mp4 从 8 秒起（粗跳到 5 秒、trim 3~5 秒）+ B/b7.mov 从头 6 秒。
    expect(montageRuns.first, containsAllInOrder(['-t', '9', '-i', p.join(source, 'a10.mp4')]));
    expect(montageRuns.first.join(' '), contains('[0:v]trim=start=0:end=8,setpts=PTS-0/TB,'));
    expect(
      montageRuns[1],
      containsAllInOrder([
        '-ss',
        '5',
        '-t',
        '6',
        '-i',
        p.join(source, 'a10.mp4'),
        '-t',
        '7',
        '-i',
        p.join(source, 'B', 'b7.mov'),
      ]),
    );
    expect(montageRuns[1].join(' '), contains('[0:v]trim=start=2.75:end=5,setpts=PTS-3/TB,'));
    expect(montageRuns[1].join(' '), contains('[1:v]trim=start=0:end=6,setpts=PTS-0/TB,'));
    // 静音素材补静音
    expect(filter(montageRuns.last), contains('anullsrc'));
    // 写的时候用的临时文件都收走了。
    expect(Directory(folder).listSync().map((e) => p.basename(e.path)), hasLength(3));
  });

  test('静音导出', () async {
    await controller.setSource(source);
    controller
      ..setTarget('13')
      ..setMute(true);
    await controller.start();
    final r = await waitFinished();
    expect(r.outputs, hasLength(2));
    expect(executor.runs.where((a) => a.contains('-filter_complex')).every((a) => a.contains('-an')), isTrue);
  });

  test('硬件编码失败时退回 CPU', () async {
    final hw = hardwareEncoderCandidates(isWindows: Platform.isWindows, isMacOS: Platform.isMacOS);
    if (hw.isEmpty) return markTestSkipped('此平台没有硬件编码候选');
    final encoder = await controller.engine.h264Encoder();
    executor.failEncoder = encoder.ffmpegName;
    await controller.setSource(source);
    controller.setTarget('8');
    await controller.start();
    final r = await waitFinished();
    expect(r.failed, 0);
    expect(r.outputs, hasLength(3));
    expect(executor.runs.where((a) => a.contains('libx264')), hasLength(3));
  });

  test('reset 清空目录和时长', () async {
    await controller.setSource(source);
    controller.setTarget('8');
    controller.reset();
    expect(controller.source, isNull);
    expect(controller.totalSeconds, isNull);
    expect(controller.count, 0);
  });

  test('单条时长至少 1 秒（填 0.000001 这种值不再规划上亿条、卡住界面）', () async {
    await controller.setSource(source);
    controller.setTarget('0.000001');
    expect(controller.count, 0);
    expect(await controller.start(), '单个合成时长至少 1 秒！');
  });

  test('可用时长取画面时长：音轨比画面长时不多算', () async {
    Directory(source)
      ..deleteSync(recursive: true)
      ..createSync();
    await File(p.join(source, 'longaudio6.mp4')).create(recursive: true);
    await controller.setSource(source);
    expect(controller.totalSeconds, 6, reason: '画面 6 秒、音轨 10 秒');
    controller.setTarget('5');
    expect(controller.count, 1, reason: '按容器时长会算出 2 条，第二条没有画面');
  });

  test('手机竖拍（横屏编码 + 旋转 90°）按竖屏算成片尺寸', () async {
    Directory(source)
      ..deleteSync(recursive: true)
      ..createSync();
    await File(p.join(source, 'rot20.mov')).create(recursive: true);
    await controller.setSource(source);
    controller.setTarget('10');
    await controller.start();
    await waitFinished();
    final graph = executor.runs.firstWhere((a) => a.contains('-filter_complex')).join(' ');
    // 竖屏素材和成片比例一样：直接缩放，不加黑边。
    expect(graph, contains('format=yuv420p,scale=1080:1920,setsar=1'));
  });

  test('没有可用素材时不显示成已就绪', () async {
    final empty = Directory(p.join(tmp.path, '空目录'))..createSync();
    expect(await controller.setSource(empty.path), contains('未找到任何视频文件'));
    expect(controller.source, isNull);
  });

  test('只看第一层和一级子目录；读不了的子目录跳过并提示，其余素材照用', () async {
    final locked = Directory(p.join(source, 'L'))..createSync();
    await File(p.join(locked.path, 'x5.mp4')).create();
    await Process.run('chmod', ['000', locked.path]);
    addTearDown(() => Process.run('chmod', ['755', locked.path]));
    final msg = await controller.setSource(source);
    expect(controller.clipCount, 3, reason: 'B/deep 不算，L 读不了');
    if (Platform.isMacOS || Platform.isLinux) expect(msg, contains('子目录读取失败'));
  }, skip: Platform.isWindows ? 'Windows 没有 chmod，做不出读不了的文件夹' : null);

  test('同一秒内开始两批：第二批用 _2 文件夹', () async {
    await controller.setSource(source);
    controller.setTarget('8');
    await controller.start();
    await waitFinished();
    finished.clear();
    await controller.setSource(source);
    controller.setTarget('8');
    await controller.start();
    final r = await waitFinished();
    expect(p.basename(r.outputFolder), '合成结果_20261129200102_2');
  });

  test('处理期间换了时长（准备下一批）：上一批完成后不清空', () async {
    await controller.setSource(source);
    controller.setTarget('8');
    await controller.start();
    controller.setTarget('5');
    final r = await waitFinished();
    expect(controller.resetAfter(r), isFalse);
    expect(controller.targetText, '5');
    expect(controller.source, isNotNull);
  });

  test('处理中途在任务列表“清除已完成”：这一批照样收尾、数目正确', () async {
    executor.holdAfter = 1;
    await controller.setSource(source);
    controller.setTarget('8');
    await controller.start();
    final queue = controller.engine.queue!;
    for (var i = 0; i < 200 && !queue.jobs.any((j) => j.status == JobStatus.succeeded); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    queue.clearFinished();
    executor.gate.complete();
    final r = await waitFinished();
    expect(r.outputs, hasLength(3));
    expect(r.failed, 0);
  });

  group('穿插', () {
    late StreamingExecutor streaming;

    /// 每段在素材里的范围（秒），从 trim 滤镜里读出来。
    List<(String, double, double)> piecesOf(List<String> args) {
      final inputs = <String>[], seeks = <double>[];
      for (var i = 0; i < args.length; i++) {
        if (args[i] == '-i') {
          inputs.add(args[i + 1]);
          seeks.add(i >= 4 && args[i - 4] == '-ss' ? double.parse(args[i - 3]) : 0);
        }
      }
      final graph = args[args.indexOf('-filter_complex') + 1];
      final out = <(String, double, double)>[];
      for (final m in RegExp(r'\[(\d+):v\]trim=start=[\d.]+:end=([\d.]+),setpts=PTS-([\d.]+)/TB').allMatches(graph)) {
        final i = int.parse(m.group(1)!);
        final from = double.parse(m.group(3)!), to = double.parse(m.group(2)!);
        out.add((p.basename(inputs[i]), seeks[i] + from, seeks[i] + to));
      }
      return out;
    }

    setUp(() async {
      await Directory(source).delete(recursive: true);
      for (final name in ['a30.mp4', 'b30.mp4', 'black30.mp4', 'freeze30.mp4']) {
        await File(p.join(source, name)).create(recursive: true);
      }
      controller.dispose();
      streaming = StreamingExecutor();
      executor = streaming;
      controller = MontageController(
        EngineService.withExecutor(streaming),
        defaultExport: () => desktop,
        now: () => DateTime(2026, 11, 29, 20, 1, 2),
        random: Random(5),
      )..onBatchFinished = finished.add;
    });

    test('默认就是穿插：先分析镜头，相邻两段来自不同素材，废片段不用', () async {
      expect(controller.mode, MontageMode.smart);
      await controller.setSource(source);
      controller.setTarget('10');
      expect(await controller.start(), isNull);
      final r = await waitFinished();
      expect(streaming.streamed, 4);
      expect(r.mode, MontageMode.smart);
      expect(r.outputs.length, inInclusiveRange(8, 11));
      expect(r.sourceCount, 4);
      expect(r.skippedSeconds, closeTo(6, 0.3), reason: '黑场 2 秒 + 定格 4 秒');

      final jobs = executor.runs.where((a) => a.contains('-filter_complex')).toList();
      var same = 0, pairs = 0;
      final used = <String, List<(double, double)>>{};
      for (final args in jobs) {
        final pieces = piecesOf(args);
        expect(pieces.length, greaterThanOrEqualTo(3));
        for (final (i, (name, from, to)) in pieces.indexed) {
          used.putIfAbsent(name, () => []).add((from, to));
          if (name == 'black30.mp4') expect(from, greaterThanOrEqualTo(1.9), reason: '黑场没跳过');
          if (name == 'freeze30.mp4') expect(to, lessThanOrEqualTo(26.1), reason: '定格没跳过');
          if (i > 0) {
            pairs++;
            if (pieces[i - 1].$1 == name) same++;
          }
        }
        expect(args[args.indexOf('-filter_complex') + 1], isNot(contains('gblur')), reason: '比例一样不垫背景');
      }
      expect(same / pairs, lessThan(0.15));
      for (final ranges in used.values) {
        ranges.sort((a, b) => a.$1.compareTo(b.$1));
        for (var i = 1; i < ranges.length; i++) {
          expect(ranges[i].$1, greaterThanOrEqualTo(ranges[i - 1].$2 - 1e-3), reason: '画面重复了');
        }
      }
    });

    test('同一批素材再来一次不用重新分析；关掉“跳过废片段”就不跳', () async {
      await controller.setSource(source);
      controller.setTarget('10');
      await controller.start();
      await waitFinished();
      finished.clear();
      controller.setOptions(skipWaste: false);
      await controller.start();
      final r = await waitFinished();
      expect(streaming.streamed, 4, reason: '没有重新分析');
      expect(r.skippedSeconds, 0);
    });

    test('分析到一半可以停，不出片', () async {
      streaming.hang = true;
      await controller.setSource(source);
      controller.setTarget('10');
      final job = controller.start();
      for (var i = 0; i < 200 && !controller.analyzing; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      expect(controller.analyzing, isTrue);
      expect(controller.status, contains('分析镜头'));
      controller.cancelAnalysis();
      expect(await job, isNull);
      expect(controller.analyzing, isFalse);
      expect(controller.starting, isFalse);
      expect(executor.runs.where((a) => a.contains('-filter_complex')), isEmpty);
    });

    test('横竖屏混在一起：默认垫模糊背景，可以改成黑边', () async {
      await File(p.join(source, 'wide_w30.mp4')).create();
      await controller.setSource(source);
      controller.setTarget('10');
      await controller.start();
      await waitFinished();
      final graphs = executor.runs.where((a) => a.contains('-filter_complex')).map((a) => a.join(' ')).toList();
      expect(graphs.any((g) => g.contains('gblur')), isTrue);
      expect(graphs.any((g) => g.contains(',pad=')), isFalse);

      finished.clear();
      executor.runs.clear();
      controller.setOptions(fill: MontageFill.black);
      await controller.start();
      await waitFinished();
      final black = executor.runs.where((a) => a.contains('-filter_complex')).map((a) => a.join(' ')).toList();
      expect(black.any((g) => g.contains('gblur')), isFalse);
      expect(black.any((g) => g.contains(',pad=')), isTrue);
    });

    test('去掉废片段后不够一条：说清楚怎么办', () async {
      await Directory(source).delete(recursive: true);
      await File(p.join(source, 'freeze4.mp4')).create(recursive: true);
      await controller.setSource(source);
      controller.setTarget('3');
      expect(await controller.start(), contains('跳过废片段'));
      expect(controller.startedCount, 0);
      expect(controller.starting, isFalse);
    });

    test('分析过之后，可合成数量按去掉废片段后的时长算；实际排进队列的条数能读到', () async {
      await controller.setSource(source);
      controller.setTarget('10');
      expect(controller.count, 12, reason: '没分析前按总时长 120 秒估');
      await controller.start();
      final r = await waitFinished();
      expect(controller.startedCount, r.outputs.length);
      expect(controller.count, lessThanOrEqualTo(11), reason: '去掉 6 秒废片段和切换点后不到 12 条');
    });

    test('某个素材分析失败：这次照常出片，失败的不记，下次重新分析', () async {
      streaming.failFor = 'b30';
      await controller.setSource(source);
      controller.setTarget('10');
      expect(await controller.start(), isNull);
      await waitFinished();
      expect(streaming.streamed, 4);
      finished.clear();
      streaming.failFor = null;
      await controller.start();
      await waitFinished();
      expect(streaming.streamed, 5, reason: '只重新分析上次失败的那一个');
    });

    test('上一批还在跑时又开始了一批：上一批完成不会把新的那批清掉', () async {
      streaming.holdAfter = 0;
      await controller.setSource(source);
      controller.setTarget('10');
      await controller.start();
      // 第二批：改个参数再开始（素材目录、导出目录、时长都没变）。
      controller.setOptions(pace: MontagePace.fast);
      await controller.start();
      streaming.gate.complete();
      for (var i = 0; i < 2000 && finished.length < 2; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      expect(finished, hasLength(2));
      final first = finished.firstWhere((r) => r.batchId == 1), second = finished.firstWhere((r) => r.batchId == 2);
      expect(controller.resetAfter(first), isFalse, reason: '已经有更新的一批');
      expect(controller.source, isNotNull);
      expect(controller.resetAfter(second), isTrue);
      finished.clear();
    });
  });
}
