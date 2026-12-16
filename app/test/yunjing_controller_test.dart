import 'dart:async';
import 'dart:io';

import 'package:feijian/src/features/yunjing/yunjing_controller.dart';
import 'package:feijian/src/services/app_settings.dart';
import 'package:feijian/src/services/engine_service.dart';
import 'package:feijian_engine/feijian_engine.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

/// 用真的运镜小程序（Mac：native/yunjing，先 `swift build -c release`；Windows：native/yunjing_win，先用 cmake 编，
/// 或者先编过一次软件）跑取景器的流程：
/// 拖进来出预览、点重点、按快门出片、透明、录屏、选项记住、不支持和坏的文件、示例、停止。
void main() {
  final executor = ProcessMediaExecutor(FfmpegBinaries.locate());
  String here(List<String> parts) => p.normalize(p.joinAll([Directory.current.path, ...parts]));
  final binary = Platform.isWindows
      ? [
          here(['..', 'native', 'yunjing_win', 'build', 'Release', 'yunjing.exe']),
          for (final c in ['Release', 'Debug']) here(['build', 'windows', 'x64', 'runner', c, 'yunjing.exe']),
        ].firstWhere((f) => File(f).existsSync(), orElse: () => 'yunjing.exe')
      : here(['..', 'native', 'yunjing', '.build', 'release', 'yunjing']);
  late Directory tmp;
  late YunjingController controller;
  String? skip;

  setUpAll(() async {
    if (!File(binary).existsSync()) {
      skip = Platform.isWindows
          ? '没编运镜小程序：先 flutter build windows，或者用 cmake 编 native/yunjing_win'
          : '没编运镜小程序：cd native/yunjing && swift build -c release';
    }
    if (await executor.version() == null) skip = '找不到 ffmpeg';
  });

  YunjingController make({List<String> extra = const ['--size', '320x180', '--samples', '1', '--sec', '3']}) =>
      YunjingController(
        EngineService.withExecutor(executor),
        settings: AppSettings.instance,
        outputBase: () => p.join(tmp.path, 'out'),
        binary: binary,
        extraArgs: extra,
        workDir: Directory(p.join(tmp.path, 'work')),
      );

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('yunjing_controller_test');
    await Directory(p.join(tmp.path, 'out')).create();
    AppSettings.instance = AppSettings(File(p.join(tmp.path, 'settings.json')));
    controller = make();
  });

  tearDown(() async {
    controller.dispose();
    // Windows 上刚停掉的小程序还占着文件一小会儿：等一下再删。
    for (var i = 0; ; i++) {
      try {
        await tmp.delete(recursive: true);
        break;
      } on FileSystemException {
        if (i >= 50) rethrow;
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
    }
  });

  /// 一张带几块“字”的截图：白底上几行深色横条。
  Future<String> screenshot([String name = '截图']) async {
    final out = p.join(tmp.path, '$name.png');
    final r = await executor.run([
      '-y',
      '-f',
      'lavfi',
      '-i',
      'color=white:s=1280x720',
      '-vf',
      [
        for (var i = 0; i < 6; i++) 'drawbox=x=120:y=${120 + i * 40}:w=${300 + i * 30}:h=14:color=black:t=fill',
        for (var i = 0; i < 5; i++) 'drawbox=x=800:y=${420 + i * 36}:w=${260 - i * 20}:h=12:color=0x333333:t=fill',
      ].join(','),
      '-frames:v',
      '1',
      out,
    ]);
    expect(r.exitCode, 0, reason: r.log);
    return out;
  }

  /// 4 秒录屏：一个黑块从左往右走（画面在变）。
  Future<String> recording() async {
    final out = p.join(tmp.path, '录屏.mp4');
    final r = await executor.run([
      '-y',
      '-f',
      'lavfi',
      '-i',
      'color=white:s=1280x720:r=30:d=4',
      '-f',
      'lavfi',
      '-i',
      'color=black:s=120x80:r=30:d=4',
      '-filter_complex',
      "[0][1]overlay=x='100+t*200':y=300",
      '-c:v',
      'libx264',
      '-pix_fmt',
      'yuv420p',
      out,
    ]);
    expect(r.exitCode, 0, reason: r.log);
    return out;
  }

  Future<double> duration(String path) async => ((await executor.probe(path)).duration?.inMilliseconds ?? 0) / 1000;

  test('拖进截图：取景器有画面和每帧镜头，找出几处重点；按快门出 MP4，名字带风格', () async {
    if (skip != null) return markTestSkipped(skip!);
    expect(await controller.load([await screenshot()]), 0);
    final pv = controller.preview!;
    expect(controller.still, isNotNull);
    expect(controller.isDemo, isFalse);
    expect(pv.isVideo, isFalse);
    expect(pv.frames.length, (pv.duration * pv.fps).round());
    expect(pv.frames.first.length, 7);
    expect(pv.focus.where((f) => f.box != null), isNotEmpty);
    final r = await controller.shoot();
    expect(r.errors, isEmpty);
    expect(r.outputs.map(p.basename), ['截图_运镜_侧滑.mp4']);
    expect(await duration(r.outputs.single), closeTo(3, 0.2));
    expect(controller.shooting, isNull);
  });

  test('换风格、拖幅度：预览跟着换；浮起的风格每帧带每块重点的样子', () async {
    if (skip != null) return markTestSkipped(skip!);
    await controller.load([await screenshot()]);
    final before = controller.generation;
    await controller.setStyle('分层浮起');
    expect(controller.generation, greaterThan(before));
    final pv = controller.preview!;
    expect(pv.layers, isTrue);
    expect(pv.frames.first.length, 7 + 4 * pv.focus.length);
    expect(controller.stepAmp(1), isTrue);
    expect(controller.stepAmp(1), isTrue);
    expect(controller.stepAmp(1), isFalse, reason: '已经最强');
    expect(controller.amp, '强');
    expect(controller.stepAmp(-1), isTrue);
    expect(controller.amp, '中');
    await controller.settled;
    expect(controller.preview!.plan['amp'], '中');
  });

  test('截图上点空白处加一处重点，再点它去掉；出片用的是改过的重点', () async {
    if (skip != null) return markTestSkipped(skip!);
    await controller.load([await screenshot()]);
    final n = controller.preview!.focus.length;
    await controller.toggleFocusAt(0.5, 0.9);
    expect(controller.preview!.focus.length, n + 1);
    final added = controller.preview!.focus.firstWhere((f) => f.contains(0.5, 0.9));
    expect(added.box![2], closeTo(0.28, 0.001));
    await controller.toggleFocusAt(0.5, 0.9);
    expect(controller.preview!.focus.length, n);
    // 全部去掉也能出片（就是整屏转一圈）
    for (final f in controller.preview!.focus.toList()) {
      final b = f.box!;
      await controller.toggleFocusAt(b[0] + b[2] / 2, b[1] + b[3] / 2);
    }
    expect(controller.preview!.focus, isEmpty);
    final r = await controller.shoot();
    expect(r.errors, isEmpty, reason: '${r.errors}');
    expect(r.outputs, hasLength(1));
  });

  test('透明背景出 MOV，带透明通道；重名加 _1', () async {
    if (skip != null) return markTestSkipped(skip!);
    await controller.load([await screenshot()]);
    await controller.setLook('透明');
    await controller.setStyle('聚光');
    final a = await controller.shoot();
    final b = await controller.shoot();
    expect(a.outputs.map(p.basename), ['截图_运镜_聚光.mov']);
    expect(b.outputs.map(p.basename), ['截图_运镜_聚光_1.mov']);
    final probe = await Process.run(FfmpegBinaries.locate().ffprobe, [
      '-v',
      'error',
      '-show_entries',
      'stream=codec_name,pix_fmt',
      '-of',
      'csv=p=0',
      a.outputs.single,
    ]);
    expect('${probe.stdout}'.trim(), startsWith('prores,yuva'));
  });

  test('录屏：先分析（有进度），取景器能按时间取到录屏画面；重点不让点；按快门出片', () async {
    if (skip != null) return markTestSkipped(skip!);
    final seen = <double>[];
    controller.addListener(() {
      if (controller.analyzing case final a?) seen.add(a);
    });
    await controller.load([await recording()]);
    expect(seen, isNotEmpty);
    expect(controller.analyzing, isNull);
    expect(controller.error, isNull);
    final pv = controller.preview!;
    expect(pv.isVideo, isTrue);
    expect(controller.canEditFocus, isFalse);
    // 小图和分析一起取，分析完一般也取完了；第一次要是还没解出来，等一下再要
    controller.frameAt(0);
    for (var i = 0; i < 50 && controller.frameAt(0) == null; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    expect(controller.frameAt(0), isNotNull);
    final r = await controller.shoot();
    expect(r.errors, isEmpty, reason: '${r.errors}');
    expect(r.outputs.single, endsWith('录屏_运镜_侧滑.mp4'));
    expect(await duration(r.outputs.single), greaterThan(1));
  });

  /// 14 秒：一块画面先往右走，停 8 秒，再接着走。[args] 放在滤镜后面。
  Future<String> stopAndGo(String name, String filter, List<String> args) async {
    final out = p.join(tmp.path, name);
    final r = await executor.run([
      '-y',
      '-f',
      'lavfi',
      '-i',
      'color=white:s=1280x720:r=30:d=14',
      '-f',
      'lavfi',
      '-i',
      'testsrc=s=300x200:r=30:d=14',
      '-filter_complex',
      "[0][1]overlay=x='if(lt(t,2),100+t*200,if(lt(t,10),500,500+(t-10)*150))':y=300$filter",
      ...args,
      '-c:v',
      'libx264',
      '-pix_fmt',
      'yuv420p',
      out,
    ]);
    expect(r.exitCode, 0, reason: r.log);
    return out;
  }

  void expectSameFocus(YunjingPreview a, YunjingPreview b) {
    expect(a.focus, isNotEmpty);
    expect(a.focus.length, b.focus.length);
    for (final (i, f) in (a.plan['focus'] as List).indexed) {
      final g = (b.plan['focus'] as List)[i] as Map;
      expect((f as Map)['t'], closeTo(g['t'] as num, 0.2));
      expect(f['u'], closeTo(g['u'] as num, 0.05));
      expect(f['v'], closeTo(g['v'] as num, 0.05));
    }
  }

  test('帧率不固定的录屏（画面不动就不记新帧）：镜头和快进的时间跟帧率固定的一样', () async {
    if (skip != null) return markTestSkipped(skip!);
    const still = ",select='lt(t,2.05)+gt(t,9.95)'";
    final loose = await stopAndGo('不固定.mp4', still, ['-fps_mode', 'vfr']);
    final even = await stopAndGo('固定.mp4', '$still,fps=30', []);
    await controller.load([loose]);
    final a = controller.preview!;
    await controller.load([even]);
    final b = controller.preview!;
    expect(a.duration, closeTo(b.duration, 0.2));
    expectSameFocus(a, b);
  });

  test('竖拍、带旋转标记的录屏：看的地方和成片画面，都跟先转好的一样', () async {
    if (skip != null) return markTestSkipped(skip!);
    final flat = await stopAndGo('躺着.mp4', '', []);
    final turned = p.join(tmp.path, '带标记.mp4'), upright = p.join(tmp.path, '转好.mp4');
    for (final args in [
      ['-y', '-display_rotation', '90', '-i', flat, '-c', 'copy', turned],
      ['-y', '-i', turned, '-c:v', 'libx264', '-crf', '12', '-pix_fmt', 'yuv420p', upright],
    ]) {
      final r = await executor.run(args);
      expect(r.exitCode, 0, reason: r.log);
    }
    await controller.load([turned]);
    final a = controller.preview!;
    expect([a.plan['width'], a.plan['height']], [720, 1280]);
    final outA = (await controller.shoot()).outputs.single;
    await controller.load([upright]);
    expectSameFocus(a, controller.preview!);
    final outB = (await controller.shoot()).outputs.single;
    final r = await executor.run(['-i', outA, '-i', outB, '-lavfi', 'ssim', '-f', 'null', '-']);
    final same = double.parse(RegExp(r'All:([\d.]+)').firstMatch(r.log)!.group(1)!);
    expect(same, greaterThan(0.97), reason: '画面没转对的话会差很多');
  });

  test('换片时旧录屏的小图删掉；连着拖两段，被打断的那批也不留（审查 R17）', () async {
    if (skip != null) return markTestSkipped(skip!);
    final work = Directory(p.join(tmp.path, 'work'));
    List<String> frames() => [
      for (final e in work.listSync())
        if (p.basename(e.path).startsWith('frames_')) p.basename(e.path),
    ];
    Future<void> settle() async {
      for (var i = 0; i < 50 && frames().length > 1; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
    }

    final rec = await recording();
    await controller.load([rec]);
    await settle();
    expect(frames(), hasLength(1));
    final first = frames().single;
    // 连着拖两次：第一次的取图被打断，停下后自己删。
    unawaited(controller.load([rec]));
    await controller.load([rec]);
    await settle();
    expect(frames(), hasLength(1));
    expect(frames().single, isNot(first));
    controller.frameAt(0);
    for (var i = 0; i < 50 && controller.frameAt(0) == null; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    expect(controller.frameAt(0), isNotNull, reason: '当前这段的小图还在、能用');
    // 换成截图：录屏小图全删掉。
    await controller.load([await screenshot()]);
    await settle();
    for (var i = 0; i < 20 && frames().isNotEmpty; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    expect(frames(), isEmpty);
  });

  test('开机清理：只清已退出的窗口留下的和放了一天以上的旧小图，开着的、示例图、根目录都不动（审查 R17）', () async {
    final root = Directory(p.join(tmp.path, 'root'))..createSync();
    Directory make(String name) => Directory(p.join(root.path, name))..createSync();
    final dead = make('run_99999999');
    File(p.join(dead.path, 'a.jpg')).writeAsStringSync('x');
    final mine = make('run_$pid');
    final oldFrames = make('frames_3');
    final freshFrames = make('frames_4');
    final oldEdit = File(p.join(root.path, 'edit_2.json'))..writeAsStringSync('{}');
    final demo = File(p.join(root.path, 'demo.png'))..writeAsStringSync('png');
    final longAgo = DateTime.now().subtract(const Duration(days: 3));
    // 目录的修改时间靠系统自带的命令改。
    if (Platform.isWindows) {
      await Process.run('powershell', [
        '-NoProfile',
        '-Command',
        "(Get-Item -LiteralPath '${oldFrames.path}').LastWriteTime = (Get-Date).AddDays(-3)",
      ]);
    } else {
      await Process.run('touch', ['-t', '${longAgo.year}01010000', oldFrames.path]);
    }
    oldEdit.setLastModifiedSync(longAgo);
    await sweepStaleYunjingRuns(root: root.path);
    expect(dead.existsSync(), isFalse);
    expect(oldFrames.existsSync(), isFalse);
    expect(oldEdit.existsSync(), isFalse);
    expect(mine.existsSync(), isTrue);
    expect(freshFrames.existsSync(), isTrue);
    expect(demo.existsSync(), isTrue);
    expect(root.existsSync(), isTrue);
  });

  test('一次拖几个：取景器里是第一个，按快门全部出片', () async {
    if (skip != null) return markTestSkipped(skip!);
    await controller.load([await screenshot('甲'), await screenshot('乙')]);
    final r = await controller.shoot();
    expect(r.outputs.map(p.basename), ['甲_运镜_侧滑.mp4', '乙_运镜_侧滑.mp4']);
  });

  test('选项记在设置里，下次打开还是这些；记的值不认识就用默认', () async {
    if (skip != null) return markTestSkipped(skip!);
    await controller.setStyle('甩镜');
    await controller.setAmp('强');
    await controller.setLook('浅色');
    final again = make();
    expect([again.style, again.amp, again.look], ['甩镜', '强', '浅色']);
    again.dispose();
    await AppSettings.instance.setString('yunjing.style', '不存在的风格');
    final third = make();
    expect(third.style, '侧滑');
    third.dispose();
  });

  test('不支持的文件跳过，取景器不变', () async {
    if (skip != null) return markTestSkipped(skip!);
    final txt = File(p.join(tmp.path, '说明.txt'))..writeAsStringSync('x');
    expect(await controller.load([txt.path]), 1);
    expect(controller.isDemo, isTrue);
    expect(controller.preview, isNull);
  });

  test('坏文件：取景器上说读不了，快门不出东西', () async {
    if (skip != null) return markTestSkipped(skip!);
    final bad = File(p.join(tmp.path, '坏的.png'))..writeAsStringSync('不是图片');
    await controller.load([bad.path]);
    expect(controller.error, isNotNull);
    expect(controller.preview, isNull);
    final r = await controller.shoot();
    expect(r.outputs, isEmpty);
    expect(Directory(p.join(tmp.path, 'out')).listSync(), isEmpty);
  });

  test('示例：没拖东西时播示例图，快门不出片；拖了再拿掉回到示例', () async {
    if (skip != null) return markTestSkipped(skip!);
    final demo = await screenshot('示例');
    final c = YunjingController(
      EngineService.withExecutor(executor),
      outputBase: () => p.join(tmp.path, 'out'),
      binary: binary,
      workDir: Directory(p.join(tmp.path, 'work2')),
      demoImage: () async => demo,
    );
    await c.start();
    expect(c.isDemo, isTrue);
    expect(c.preview, isNotNull);
    expect(c.canEditFocus, isFalse);
    expect((await c.shoot()).outputs, isEmpty);
    await c.load([await screenshot()]);
    expect(c.isDemo, isFalse);
    await c.clear();
    expect(c.isDemo, isTrue);
    expect(c.preview, isNotNull);
    c.dispose();
  });

  test('停止：小程序被关掉，半截成片删掉', () async {
    if (skip != null) return markTestSkipped(skip!);
    final slow = make(extra: const ['--size', '1920x1080', '--samples', '64', '--sec', '10']);
    await slow.load([await screenshot()]);
    final run = slow.shoot();
    // 真的开始出了（有进度）再停：快的电脑几秒就出完，不能按时间等。
    for (var i = 0; i < 300 && (slow.shooting ?? 1) < 0.01; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    slow.cancel();
    final r = await run;
    slow.dispose();
    expect(r.cancelled, isTrue);
    expect(r.outputs, isEmpty);
    expect(Directory(p.join(tmp.path, 'out')).listSync(), isEmpty);
  });
}
