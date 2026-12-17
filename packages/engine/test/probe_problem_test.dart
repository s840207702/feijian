import 'dart:async';
import 'dart:io';

import 'package:feijian_engine/feijian_engine.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// 用真的 ffprobe 读各种读不了的文件，看说的原因对不对。机器上找不到 ffmpeg 时跳过要用它的几个。
void main() {
  final executor = ProcessMediaExecutor(FfmpegBinaries.locate());
  late Directory tmp;
  var ready = false;

  setUpAll(() async {
    ready = await executor.version() != null;
    tmp = await Directory.systemTemp.createTemp('feijian_probe_problem');
  });
  tearDownAll(() => tmp.delete(recursive: true));

  Future<String> video(String name) async {
    final out = p.join(tmp.path, name);
    final r = await executor.run([
      '-y',
      '-f',
      'lavfi',
      '-i',
      'testsrc=size=160x120:rate=10:duration=2',
      '-c:v',
      'mpeg4',
      out,
    ]);
    expect(r.ok, isTrue, reason: r.log);
    return out;
  }

  Future<ProbeProblem?> problem(String path) async {
    try {
      await executor.probe(path);
      return null;
    } catch (e) {
      return ProbeProblem.of(e, path);
    }
  }

  test('没下载完的、坏的、找不到的，分别说清楚', () async {
    if (!ready) return markTestSkipped('找不到 ffmpeg');
    final good = await video('好的.mp4');
    expect(await problem(good), isNull);

    final bytes = File(good).readAsBytesSync();
    final half = File(p.join(tmp.path, '没下完.mp4'))..writeAsBytesSync(bytes.sublist(0, bytes.length ~/ 2));
    expect(await problem(half.path), ProbeProblem.unfinished);

    final junk = File(p.join(tmp.path, '坏的.mkv'))..writeAsStringSync('这不是视频' * 100);
    expect(await problem(junk.path), ProbeProblem.broken);

    expect(await problem(p.join(tmp.path, '没有.mp4')), ProbeProblem.missing);
  });

  test('没有权限读', () async {
    if (!ready) return markTestSkipped('找不到 ffmpeg');
    final locked = await video('锁住.mp4');
    await Process.run('chmod', ['000', locked]);
    addTearDown(() => Process.run('chmod', ['644', locked]));
    expect(await problem(locked), ProbeProblem.denied);
  }, skip: Platform.isWindows ? 'Windows 没有 chmod' : null);

  test('被别的软件占用，放手以后又能读', () async {
    if (!ready) return markTestSkipped('找不到 ffmpeg');
    final busy = await video('占用.mp4');
    final holder = await Process.start('powershell', [
      '-NoProfile',
      '-Command',
      "\$f = [IO.File]::Open('$busy', 'Open', 'ReadWrite', 'None'); Write-Host held; Start-Sleep 60",
    ]);
    await holder.stdout.first;
    expect(await problem(busy), ProbeProblem.busy);
    holder.kill();
    await holder.exitCode;
    expect(await problem(busy), isNull);
  }, skip: Platform.isWindows ? null : '只有 Windows 会这样锁文件');

  test('读取程序自己打不开，和文件无关', () async {
    final f = File(p.join(tmp.path, 'a.mp4'))..writeAsStringSync('x');
    final broken = ProcessMediaExecutor(
      FfmpegBinaries(ffmpeg: p.join(tmp.path, '没有ffmpeg'), ffprobe: p.join(tmp.path, '没有ffprobe'), source: '测试'),
    );
    try {
      await broken.probe(f.path);
      fail('应该打不开');
    } catch (e) {
      expect(await ProbeProblem.of(e, f.path), ProbeProblem.tool);
    }
    expect(await ProbeProblem.of(TimeoutException('读取超时'), f.path), ProbeProblem.slow);
  });

  test('系统的错误号', () {
    ProbeProblem win(int? c) => ProbeProblem.fromSystemError(c, windows: true);
    ProbeProblem mac(int? c) => ProbeProblem.fromSystemError(c, windows: false);
    expect(
      [win(32), win(33), win(5), win(2), win(21), win(null)],
      [
        ProbeProblem.busy,
        ProbeProblem.busy,
        ProbeProblem.denied,
        ProbeProblem.missing,
        ProbeProblem.disk,
        ProbeProblem.disk,
      ],
    );
    expect(
      [mac(1), mac(13), mac(2), mac(5)],
      [ProbeProblem.denied, ProbeProblem.denied, ProbeProblem.missing, ProbeProblem.disk],
    );
  });
}
