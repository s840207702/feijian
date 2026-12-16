import 'dart:io';
import 'dart:math';

import 'package:feijian/src/features/split/split_controller.dart';
import 'package:feijian/src/services/app_settings.dart';
import 'package:feijian/src/services/engine_service.dart';
import 'package:feijian_engine/feijian_engine.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

/// 用真实 ffmpeg 分割长短不一的样片：末段不拖一截只有声音的尾巴、不多出没画面的任务，片尾也不丢（2026-12-15 复审 B01）。
void main() {
  final binaries = FfmpegBinaries.locate();
  final executor = ProcessMediaExecutor(binaries);
  late Directory tmp;
  String? skip;

  setUpAll(() async {
    if (await executor.version() == null) skip = '找不到 ffmpeg';
  });
  setUp(() {
    tmp = Directory.systemTemp.createTempSync('split_length_');
    AppSettings.instance = AppSettings(File(p.join(tmp.path, 'settings.json')));
  });
  tearDown(() => tmp.deleteSync(recursive: true));

  /// 6 秒、25 帧/秒的画面（共 150 帧），[audio] 秒的声音。
  Future<String> make(
    String name,
    double audio, {
    List<String> before = const [],
    List<String> video = const [],
  }) async {
    final out = p.join(tmp.path, name);
    final r = await executor.run([
      '-v',
      'error',
      ...before,
      '-f',
      'lavfi',
      '-i',
      'testsrc2=s=320x180:r=25:d=6',
      '-f',
      'lavfi',
      '-i',
      'sine=d=$audio', //
      '-c:v', 'libx264', '-preset', 'ultrafast', '-pix_fmt', 'yuv420p', ...video, '-c:a', 'aac', out,
    ]);
    expect(r.ok, isTrue, reason: r.log);
    return out;
  }

  Future<String> ask(String path, String stream, String entries) async {
    final r = await Process.run(binaries.ffprobe, [
      '-v',
      'error',
      '-select_streams',
      stream,
      '-count_packets',
      '-show_entries',
      'stream=$entries',
      '-of',
      'csv=p=0',
      path, //
    ]);
    return '${r.stdout}'.trim();
  }

  /// 按固定 3 秒分割，返回每一段的（画面帧数，画面时长，声音时长）。
  Future<List<(int, double, double)>> split(String input, {bool randomSpeed = false}) async {
    final out = Directory(p.join(tmp.path, 'out'))..createSync();
    final finished = <SplitBatchResult>[];
    final c = SplitController(EngineService.withExecutor(executor), defaultExport: () => out.path, random: Random(3))
      ..onBatchFinished = finished.add;
    addTearDown(c.dispose);
    expect(c.setInput(input), isNull);
    expect(await c.start(SplitOptions.duration(minSeconds: 3, maxSeconds: 3, randomSpeed: randomSpeed)), isNull);
    for (var i = 0; i < 3000 && finished.isEmpty; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(finished.single.failed, 0);
    final files = out.listSync(recursive: true).whereType<File>().map((f) => f.path).toList()..sort();
    return [
      for (final f in files)
        (
          int.parse(await ask(f, 'v:0', 'nb_read_packets')),
          double.parse(await ask(f, 'v:0', 'duration')),
          double.parse(await ask(f, 'a:0', 'duration')),
        ),
    ];
  }

  void check(List<(int, double, double)> parts, {int count = 2, int? frames = 150}) {
    printOnFailure('$parts');
    expect(parts, hasLength(count));
    if (frames != null) expect(parts.fold(0, (n, s) => n + s.$1), frames);
    for (final (_, v, a) in parts) {
      expect((a - v).abs(), lessThan(0.15), reason: '画面 $v 秒，声音 $a 秒');
    }
  }

  // 每 3 秒一个关键帧：走无损快切；默认 250 帧一个：重新编码。
  const keys = ['-g', '75', '-keyint_min', '75', '-sc_threshold', '0'];
  const b = ['-preset', 'medium', '-bf', '2'];
  final cases = <String, Future<String> Function()>{
    'MP4 声音 12 秒（快切）': () => make('a.mp4', 12, video: keys),
    'MP4 声音 12 秒（重新编码）': () => make('a.mp4', 12),
    'MP4 声音 12 秒、有 B 帧（快切）': () => make('a.mp4', 12, video: [...keys, ...b]),
    'MP4 等长（快切）': () => make('a.mp4', 6, video: keys),
    'MKV 声音 12 秒（快切）': () => make('a.mkv', 12, video: keys),
    'MKV 声音 12 秒（重新编码）': () => make('a.mkv', 12),
    'MKV 等长': () => make('a.mkv', 6),
    'FLV 声音 12 秒（没有索引）': () => make('a.flv', 12),
  };
  for (final MapEntry(key: name, value: build) in cases.entries) {
    test('$name：两段、150 帧一帧不少、声音和画面一样长', () async {
      if (skip != null) return markTestSkipped(skip!);
      check(await split(await build()));
    });
  }

  test('画面比声音晚 1 秒开始：片尾的画面和声音都在', () async {
    if (skip != null) return markTestSkipped(skip!);
    // 先做好声画，再把画面往后推 1 秒。
    final src = await make('src.mp4', 12, video: keys), late = p.join(tmp.path, 'late.mp4');
    final r = await executor.run([
      '-v', 'error', '-itsoffset', '1', '-i', src, '-i', src, '-map', '0:v', '-map', '1:a', '-c', 'copy', late, //
    ]);
    expect(r.ok, isTrue, reason: r.log);
    final parts = await split(late);
    printOnFailure('$parts');
    expect(parts.fold(0, (n, s) => n + s.$1), 150);
    // 声音到画面结束为止：一共 7 秒（前 1 秒只有声音）或 6 秒，不会拖到 12 秒。
    expect(parts.fold(0.0, (n, s) => n + s.$3), inInclusiveRange(5.9, 7.2));
  });

  for (final (name, more) in [('没有 B 帧', <String>[]), ('有 B 帧，文件里写的时长偏短', b)]) {
    test('帧率不固定（最后 4 秒画面不动），$name：不动的那段也在', () async {
      if (skip != null) return markTestSkipped(skip!);
      const vf = ['-vf', r"select='lt(t,2)+eq(n,149)'", '-fps_mode', 'vfr'];
      final parts = await split(await make('vfr.mp4', 12, video: [...vf, ...more]));
      printOnFailure('$parts');
      expect(parts, hasLength(2));
      expect(parts.fold(0.0, (n, s) => n + s.$3), closeTo(6, 0.3));
    });
  }

  test('随机变速：声音和画面还是一样长', () async {
    if (skip != null) return markTestSkipped(skip!);
    check(await split(await make('a.mkv', 12), randomSpeed: true), frames: null);
  });
}
