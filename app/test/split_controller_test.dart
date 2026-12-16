import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:feijian/src/features/split/split_controller.dart';
import 'package:feijian/src/services/app_settings.dart';
import 'package:feijian/src/services/engine_service.dart';
import 'package:feijian_core/feijian_core.dart';
import 'package:feijian_engine/feijian_engine.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

/// 不跑 ffmpeg：每个视频 20 秒、1920×1080、有音轨；镜头检测返回 5 秒和 12 秒两个切点；
/// 剪切时直接写一个小文件当作输出。
class FakeExecutor implements MediaExecutor {
  final runs = <List<String>>[];

  /// 让含有这个编码器名的命令失败，用来测试回退。
  String? failEncoder;

  /// 视频时长。
  Duration duration = const Duration(seconds: 20);

  /// 镜头检测返回的切点；[failScene] 为 true 时检测命令失败。
  List<double> sceneTimes = [5, 12];
  bool failScene = false;

  /// 前 [holdAfter] 个剪切命令立即完成，之后的等 [gate] 放行（用来在处理中途操作队列）。
  int? holdAfter;
  final gate = Completer<void>();
  int _clips = 0;

  @override
  String get description => 'fake';

  @override
  Future<String?> version() async => 'fake';

  @override
  Future<ProbeResult> probe(String path) async =>
      ProbeResult(duration: duration, hasAudio: true, hasVideo: true, width: 1920, height: 1080, frameRate: '30/1');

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
      return const RunResult(exitCode: 1, cancelled: false, log: 'Unknown encoder');
    }
    if (args.join(' ').contains('metadata=print')) {
      if (failScene) return const RunResult(exitCode: 1, cancelled: false, log: 'Invalid data');
      for (final t in sceneTimes) {
        onLog?.call('[Parsed_metadata_1 @ 0x1] frame:0 pts:$t pts_time:$t');
      }
    }
    final out = args.last;
    if (out.endsWith('.mp4') && holdAfter != null && _clips++ >= holdAfter!) await gate.future;
    if (out.endsWith('.mp4')) await File(out).writeAsString('clip');
    return const RunResult(exitCode: 0, cancelled: false, log: '');
  }
}

/// 剪切命令截取的原片时间段（秒）：粗跳位置 + trim 的起止。
(double, double) clipRange(List<String> args) {
  final ss = args.indexOf('-ss');
  final pre = ss < 0 ? 0.0 : double.parse(args[ss + 1]);
  final m = RegExp(r'trim=start=([0-9.]+):end=([0-9.]+)').firstMatch(args[args.indexOf('-filter_complex') + 1])!;
  return (pre + double.parse(m.group(1)!), pre + double.parse(m.group(2)!));
}

bool isClip(List<String> args) => args.contains('-filter_complex');

void main() {
  late Directory tmp;
  late String input;
  late String desktop;
  late FakeExecutor executor;
  late SplitController controller;
  final finished = <SplitBatchResult>[];

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('split_controller_test');
    input = p.join(tmp.path, '素材');
    desktop = p.join(tmp.path, 'Desktop');
    await Directory(desktop).create(recursive: true);
    for (final name in ['b10.mp4', 'b2.MOV', 'a1.mkv', '说明.txt', '子目录/c.mp4', '.隐藏.mp4']) {
      await File(p.join(input, name)).create(recursive: true);
    }
    AppSettings.instance = AppSettings(File(p.join(tmp.path, 'settings.json')));
    executor = FakeExecutor();
    finished.clear();
    controller = SplitController(
      EngineService.withExecutor(executor),
      defaultExport: () => desktop,
      now: () => DateTime(2026, 11, 29, 18, 30, 5),
      random: Random(3),
    )..onBatchFinished = finished.add;
  });

  tearDown(() async {
    controller.dispose();
    await tmp.delete(recursive: true);
  });

  Future<SplitBatchResult> waitFinished() async {
    for (var i = 0; i < 2000 && finished.isEmpty; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(finished, isNotEmpty, reason: '没有收到完成回调');
    return finished.single;
  }

  test('导入校验', () {
    expect(controller.setInput(p.join(input, '说明.txt')), '请拖入有效的视频文件！');
    expect(controller.setInput(p.join(tmp.path, '不存在')), '请拖入有效的文件或文件夹！');
    expect(controller.setInput(input), isNull);
    expect(controller.inputIsDir, isTrue);
    expect(controller.setExport(p.join(input, 'a1.mkv')), '请拖入有效的文件夹！');
  });

  test('没选导入时提示', () async {
    expect(await controller.start(const SplitOptions.shot()), '请先选择导入文件夹或视频文件！');
  });

  test('按时长分割文件夹：只取第一层视频，未选导出时导出到桌面', () async {
    controller.setInput(input);
    expect(await controller.start(const SplitOptions.duration(minSeconds: 3, maxSeconds: 6)), isNull);
    final r = await waitFinished();

    final folder = p.join(desktop, '非丨按时长分割_20261129183005');
    expect(r.outputFolder, folder);
    final names = r.outputs.map(p.basename).toList();
    // a1、b2、b10 三个视频，子目录和隐藏文件不算。
    expect(names.where((n) => n.startsWith('a1_part')), isNotEmpty);
    expect(names.where((n) => n.startsWith('b2_part')), isNotEmpty);
    expect(names.where((n) => n.startsWith('b10_part')), isNotEmpty);
    expect(names.where((n) => n.startsWith('c_') || n.contains('隐藏')), isEmpty);
    expect(r.outputs.every((o) => p.dirname(o) == folder), isTrue);
    expect(r.failed, 0);
    // 4.0：分割完成后清空两个拖放区。
    expect(controller.input, isNotNull, reason: '清空由页面在完成回调里做');
  });

  test('按镜头分割：用检测到的切点', () async {
    controller.setInput(p.join(input, 'a1.mkv'));
    controller.setExport(desktop);
    expect(await controller.start(const SplitOptions.shot()), isNull);
    final r = await waitFinished();
    expect(r.outputs.map(p.basename), ['a1_shot1.mp4', 'a1_shot2.mp4', 'a1_shot3.mp4']);
    // 任务队列同时跑两条，命令记录的先后不固定（建输出文件夹的磁盘操作谁先完成谁先记），按起点排序再比。
    final ranges = executor.runs.where(isClip).map(clipRange).toList()..sort((a, b) => a.$1.compareTo(b.$1));
    // 切点对齐到帧（30 fps），首尾各留半帧：[0, 5)、[5, 12)、[12, 20) 秒。
    expect(ranges.map((r) => r.$1.toStringAsFixed(4)), ['0.0000', '4.9833', '11.9833']);
    expect(ranges.map((r) => r.$2.toStringAsFixed(4)), ['4.9833', '11.9833', '19.9833']);
  });

  test('硬件编码失败时退回 CPU 编码', () async {
    final hw = hardwareEncoderCandidates(isWindows: Platform.isWindows, isMacOS: Platform.isMacOS);
    if (hw.isEmpty) return markTestSkipped('此平台没有硬件编码候选');
    executor.failEncoder = null;
    controller.setInput(p.join(input, 'a1.mkv'));
    // 让探测通过（编码器测试命令不含 -ss），真正剪切时失败。
    final encoder = await controller.engine.h264Encoder();
    expect(encoder.isHardware, isTrue);
    executor.failEncoder = encoder.ffmpegName;
    await controller.start(const SplitOptions.shot());
    final r = await waitFinished();
    expect(r.failed, 0);
    expect(r.outputs, hasLength(3));
    expect(executor.runs.where((a) => a.contains('libx264')), hasLength(3));
    expect(r.cpuFallbackClips, 3, reason: '完成框要如实显示改用了 CPU');
  });

  test('视频比最短时长还短：跳过并说明原因（不论是否走快切）', () async {
    executor.duration = const Duration(seconds: 2);
    controller.setInput(p.join(input, 'a1.mkv'));
    final msg = await controller.start(const SplitOptions.duration(minSeconds: 3, maxSeconds: 6));
    expect(msg, contains('比最短时长还短'));
    expect(finished, isEmpty);
    expect(Directory(desktop).listSync(), isEmpty, reason: '没有成品时不留空文件夹');
  });

  test('按镜头：没检测到切换时按固定间隔切，并在完成框说明', () async {
    executor.sceneTimes = [];
    controller.setInput(p.join(input, 'a1.mkv'));
    expect(await controller.start(const SplitOptions.shot()), isNull);
    final r = await waitFinished();
    expect(r.outputs, hasLength(4)); // 20 秒按 5 秒一段
    expect(r.notes.single, contains('没检测到镜头切换'));
  });

  test('按镜头：检测出错时跳过这个视频并说明，不悄悄改成固定间隔', () async {
    executor.failScene = true;
    controller.setInput(p.join(input, 'a1.mkv'));
    expect(await controller.start(const SplitOptions.shot()), contains('镜头检测失败'));
    expect(finished, isEmpty);
  });

  test('按镜头：片尾不足 1.5 秒并入上一段，成品覆盖到结尾', () async {
    executor.sceneTimes = [5, 19.4];
    controller.setInput(p.join(input, 'a1.mkv'));
    await controller.start(const SplitOptions.shot());
    await waitFinished();
    final ends = executor.runs.where(isClip).map((a) => clipRange(a).$2);
    // 最后一段截到 20 秒前半帧（含第 599 帧，即最后一帧）。
    expect(ends.reduce(max), closeTo(20 - 0.5 / 30, 1e-4));
  });

  test('同一秒内开始两批：第二批用 _2 文件夹，不互相覆盖', () async {
    controller.setInput(p.join(input, 'a1.mkv'));
    await controller.start(const SplitOptions.shot());
    await waitFinished();
    finished.clear();
    controller.setInput(p.join(input, 'a1.mkv'));
    await controller.start(const SplitOptions.shot());
    final r = await waitFinished();
    expect(p.basename(r.outputFolder), '非丨按镜头分割_20261129183005_2');
  });

  test('处理期间换了导入（准备下一批）：上一批完成后不清空新的选择', () async {
    controller.setInput(p.join(input, 'a1.mkv'));
    await controller.start(const SplitOptions.shot());
    controller.setInput(p.join(input, 'b2.MOV'));
    final r = await waitFinished();
    controller.resetAfter(r);
    expect(p.basename(controller.input!), 'b2.MOV');
    final again = SplitBatchResult(
      outputFolder: r.outputFolder,
      outputs: r.outputs,
      failed: 0,
      cancelled: 0,
      encoder: r.encoder,
      input: controller.input,
    );
    controller.resetAfter(again);
    expect(controller.input, isNull, reason: '没换过时照 4.0 清空');
  });

  test('处理中途在任务列表“清除已完成”：这一批照样收尾、数目正确', () async {
    executor.holdAfter = 1;
    controller.setInput(p.join(input, 'a1.mkv'));
    await controller.start(const SplitOptions.shot());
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
}
