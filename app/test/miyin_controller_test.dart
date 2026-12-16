import 'dart:async';
import 'dart:io';

import 'package:feijian/src/features/miyin/miyin_controller.dart';
import 'package:feijian/src/services/engine_service.dart';
import 'package:feijian_core/feijian_core.dart';
import 'package:feijian_engine/feijian_engine.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

/// 不跑 ffmpeg：文件名含 silent 的视为没有音轨，run 记录参数后直接成功。
class FakeExecutor implements MediaExecutor {
  final runs = <List<String>>[];

  /// 设置后 run 等它完成再返回，用来模拟“前一批还在跑”。
  Completer<void>? hold;

  @override
  String get description => 'fake';

  @override
  Future<String?> version() async => 'fake';

  @override
  Future<ProbeResult> probe(String path) async {
    if (p.basename(path).contains('broken')) throw const ProcessException('ffprobe', [], 'Invalid data', 1);
    return ProbeResult(
      duration: const Duration(seconds: 3),
      hasAudio: !p.basename(path).contains('silent'),
      hasVideo: true,
      audioBits: p.basename(path).contains('24bit') ? 24 : null,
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
    onProgress?.call(0.5);
    if (cancel?.isCancelled ?? false) return const RunResult(exitCode: -1, cancelled: true, log: '');
    if (hold != null) await hold!.future;
    if (cancel?.isCancelled ?? false) return const RunResult(exitCode: -1, cancelled: true, log: '');
    File(args.last).writeAsStringSync('sound');
    return const RunResult(exitCode: 0, cancelled: false, log: '');
  }
}

void main() {
  late Directory tmp;
  late String input;
  late String desktop;
  late FakeExecutor executor;
  late MiyinController controller;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('miyin_controller_test');
    input = p.join(tmp.path, '素材');
    desktop = p.join(tmp.path, 'Desktop');
    for (final name in ['采访.mp4', 'silent.mp4', 'A组/口播.MOV', '说明.txt', '.DS_Store']) {
      await File(p.join(input, name)).create(recursive: true);
    }
    executor = FakeExecutor();
    controller = MiyinController(
      EngineService.withExecutor(executor),
      outputBase: () => desktop,
      now: () => DateTime(2026, 11, 29, 18, 30, 5),
    );
  });

  tearDown(() async {
    controller.dispose();
    await tmp.delete(recursive: true);
  });

  Future<List<JobState>> settle() async {
    for (var i = 0; i < 100 && controller.jobs.any((j) => !j.isFinished); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    return controller.jobs;
  }

  test('拖入文件夹：过滤非视频、跳过无音轨、保留子目录、导出到带时间戳的文件夹', () async {
    final messages = await controller.handlePaths([input]);

    expect(messages.join('\n'), contains('silent.mp4'));
    expect(messages.join('\n'), contains('其余已忽略'));

    final jobs = await settle();
    final root = p.join(desktop, '非丨觅音导出_20261129_183005');
    expect(jobs.map((j) => j.job.outputPath).toSet(), {p.join(root, '采访.wav'), p.join(root, 'A组', '口播.wav')});
    expect(jobs.every((j) => j.status == JobStatus.succeeded), isTrue);
    expect(controller.lastOutputFolder, root);
    expect(executor.runs.every((args) => args.contains('pcm_s16le')), isTrue);
  });

  test('单个文件直接导出到桌面', () async {
    await controller.handlePaths([p.join(input, '采访.mp4')]);
    final jobs = await settle();
    expect(jobs.single.job.outputPath, p.join(desktop, '采访.wav'));
  });

  test('格式转换模式只处理音频，并标注原格式', () async {
    final wav = File(p.join(input, '配乐.wav'));
    await wav.create();
    controller.mode = MiyinMode.convertAudio;

    String? askedFor;
    await controller.handlePaths(
      [wav.path],
      chooseFormat: (ext) async {
        askedFor = ext;
        return AudioFormat.mp3;
      },
    );
    expect(askedFor, '.wav');
    final jobs = await settle();
    expect(jobs.single.job.outputPath, p.join(desktop, '配乐 (原格式_wav).mp3'));
    expect(executor.runs.single, contains('libmp3lame'));
  });

  test('没有可处理的视频时给出提示，不创建任务', () async {
    final messages = await controller.handlePaths([p.join(input, '说明.txt')]);
    expect(messages, ['未找到支持的视频文件']);
    expect(controller.jobs, isEmpty);
  });

  test('取消格式选择时不创建任务', () async {
    final wav = File(p.join(input, '配乐.wav'));
    await wav.create();
    controller.mode = MiyinMode.convertAudio;
    final messages = await controller.handlePaths([wav.path], chooseFormat: (_) async => null);
    expect(messages, isEmpty);
    expect(controller.jobs, isEmpty);
  });

  test('双击切换模式', () {
    expect(controller.mode, MiyinMode.extractAudio);
    controller.toggleMode();
    expect(controller.mode, MiyinMode.convertAudio);
    controller.toggleMode();
    expect(controller.mode, MiyinMode.extractAudio);
  });

  test('整批结束后回调结果', () async {
    MiyinBatchResult? result;
    controller.onBatchFinished = (r) => result = r;
    await controller.handlePaths([input]);
    await settle();
    for (var i = 0; i < 20 && result == null; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(result, isNotNull);
    expect(result!.outputs, hasLength(2));
    expect(result!.failed, 0);
    expect(result!.outputFolder, p.join(desktop, '非丨觅音导出_20261129_183005'));
  });

  Future<MiyinBatchResult> waitResult(List<MiyinBatchResult> results, int count) async {
    for (var i = 0; i < 200 && results.length < count; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(results, hasLength(count));
    return results.last;
  }

  test('一批里有多种格式时格式选择框显示全部格式', () async {
    controller.mode = MiyinMode.convertAudio;
    for (final name in ['01.mp3', '02.wav']) {
      await File(p.join(input, '混合', name)).create(recursive: true);
    }
    String? askedFor = 'unset';
    await controller.handlePaths(
      [p.join(input, '混合')],
      chooseFormat: (ext) async {
        askedFor = ext;
        return AudioFormat.mp3;
      },
    );
    expect(askedFor, isNull);
    final jobs = await settle();
    expect(jobs.map((j) => p.basename(j.job.outputPath)).toSet(), {'01.mp3', '02 (原格式_wav).mp3'});
  });

  test('无损格式按源位深输出', () async {
    controller.mode = MiyinMode.convertAudio;
    final src = File(p.join(input, '母带_24bit.flac'));
    await src.create();
    await controller.handlePaths([src.path], chooseFormat: (_) async => AudioFormat.wav);
    await settle();
    expect(executor.runs.single, contains('pcm_s24le'));
  });

  test('文件夹里只有一个可用视频时直接放桌面，不建子目录', () async {
    final folder = p.join(tmp.path, '只有一个');
    await File(p.join(folder, '子目录', '采访.mp4')).create(recursive: true);
    await File(p.join(folder, 'silent.mp4')).create(recursive: true);
    await controller.handlePaths([folder]);
    final jobs = await settle();
    expect(jobs.single.job.outputPath, p.join(desktop, '采访.wav'));
  });

  test('读取期间切换模式不影响这一批', () async {
    final pending = controller.handlePaths([input]);
    controller.toggleMode();
    await pending;
    expect(controller.mode, MiyinMode.extractAudio);
    final jobs = await settle();
    expect(jobs.every((j) => j.job.outputPath.endsWith('.wav')), isTrue);
    expect(executor.runs.every((args) => args.contains('pcm_s16le')), isTrue);
  });

  test('读不了的文件和没有音轨的文件分开提示', () async {
    await File(p.join(input, 'broken.mp4')).create();
    final messages = await controller.handlePaths([input]);
    expect(messages.join('\n'), contains('没有音轨，已跳过：silent.mp4'));
    expect(messages.join('\n'), contains('无法读取（文件可能已损坏），已跳过：broken.mp4'));
    await settle();
  });

  test('前一批还没写出文件时，同名输出不会撞到同一个路径', () async {
    executor.hold = Completer<void>();
    await controller.handlePaths([p.join(input, '采访.mp4')]);
    final other = p.join(tmp.path, '另一处', '采访.mov');
    await File(other).create(recursive: true);
    await controller.handlePaths([other]);
    final outputs = controller.jobs.map((j) => j.job.outputPath).toList();
    expect(outputs, [p.join(desktop, '采访.wav'), p.join(desktop, '采访 [1].wav')]);
    executor.hold!.complete();
    await settle();
  });

  test('同一秒开始的两批多文件导出到不同文件夹', () async {
    await controller.handlePaths([input]);
    final first = await settle();
    await controller.handlePaths([input]);
    // 前一批做完后再来一批时，队列会清掉前一批的记录（审查 R16），所以两批各自记下。
    final jobs = [...first, ...await settle()];
    final folders = jobs.map((j) => j.job.outputPath).where((o) => p.basename(o) == '采访.wav').map(p.dirname);
    expect(folders.toSet(), {p.join(desktop, '非丨觅音导出_20261129_183005'), p.join(desktop, '非丨觅音导出_20261129_183005_2')});
  });

  test('清除已完成后照样按整批收尾，并报告取消数', () async {
    final results = <MiyinBatchResult>[];
    controller.onBatchFinished = results.add;
    executor.hold = Completer<void>();
    await controller.handlePaths([input]);
    final queue = controller.engine.queue!;
    for (var i = 0; i < 100 && queue.jobs.where((s) => s.status == JobStatus.running).isEmpty; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    queue.cancelAll();
    queue.clearFinished();
    executor.hold!.complete();
    final result = await waitResult(results, 1);
    expect(result.outputs, isEmpty);
    expect(result.cancelled + result.failed, 2);
    // 没有成品时不留空文件夹。
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(Directory(result.outputFolder).existsSync(), isFalse);
  });

  test('读不了的子文件夹跳过并提示，其余照常处理', () async {
    final locked = Directory(p.join(input, '锁住'));
    await File(p.join(locked.path, 'x.mp4')).create(recursive: true);
    await Process.run('chmod', ['000', locked.path]);
    addTearDown(() => Process.run('chmod', ['755', locked.path]));
    final messages = await controller.handlePaths([input]);
    expect(messages.join('\n'), contains('无法读取的文件夹'));
    final jobs = await settle();
    expect(jobs, hasLength(2));
  }, skip: Platform.isWindows ? 'Windows 没有 chmod，做不出读不了的文件夹' : null);
}
