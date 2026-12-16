import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:feijian/src/app.dart';
import 'package:feijian/src/features/tongbu/tongbu_page.dart';
import 'package:feijian/src/services/app_settings.dart';
import 'package:feijian/src/services/desktop_paths.dart';
import 'package:feijian/src/services/desktop_window.dart';
import 'package:feijian/src/services/engine_service.dart';
import 'package:feijian_core/feijian_core.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart' show ValueKey;
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path/path.dart' as p;

/// 在真实桌面 App 里跑同步：程序合成一场 90 秒的“现场声音”，再做出五台设备各自开停录到的文件
/// （画面上印着现场时间），一个文件夹拖进去 → 面板（时间线、没对上的、拿不准的）→ 试听挑位置 → 出文件 → 做完的卡片。
/// 出的文件逐条和现场声音比，差几毫秒以内；拼屏里每格印的现场时间都一样。每一步截图。
///
/// flutter test integration_test/tongbu_e2e_test.dart -d macos --dart-define=FEIJIAN_E2E_OUT=/path/to/output_dir
const _out = String.fromEnvironment('FEIJIAN_E2E_OUT');
const _sr = 16000;

/// 一个个“音节”和停顿，像说话；第 20~26 秒这句在第 70 秒原样又说了一遍。
Float64List _scene(double seconds, int seed) {
  final rnd = math.Random(seed);
  final n = (seconds * _sr).round();
  final out = Float64List(n);
  var t = 0;
  while (t < n) {
    final on = ((0.08 + rnd.nextDouble() * 0.25) * _sr).round();
    final amp = 0.1 + rnd.nextDouble() * 0.5;
    final f1 = 200 + rnd.nextDouble() * 700, f2 = 1000 + rnd.nextDouble() * 2000;
    for (var i = 0; i < on && t + i < n; i++) {
      final env = math.sin(math.pi * i / on);
      final s = math.sin(2 * math.pi * f1 * (t + i) / _sr) + 0.5 * math.sin(2 * math.pi * f2 * (t + i) / _sr);
      out[t + i] = amp * env * (0.7 * s + 0.4 * (rnd.nextDouble() * 2 - 1));
    }
    t += on + ((rnd.nextDouble() < 0.15 ? 0.4 + rnd.nextDouble() * 0.6 : 0.03 + rnd.nextDouble() * 0.2) * _sr).round();
  }
  return out;
}

Future<void> _wav(String path, Float64List x) async {
  final data = ByteData(44 + x.length * 2);
  void str(int o, String s) {
    for (final (i, c) in s.codeUnits.indexed) {
      data.setUint8(o + i, c);
    }
  }

  str(0, 'RIFF');
  data.setUint32(4, 36 + x.length * 2, Endian.little);
  str(8, 'WAVE');
  str(12, 'fmt ');
  data.setUint32(16, 16, Endian.little);
  data.setUint16(20, 1, Endian.little);
  data.setUint16(22, 1, Endian.little);
  data.setUint32(24, _sr, Endian.little);
  data.setUint32(28, _sr * 2, Endian.little);
  data.setUint16(32, 2, Endian.little);
  data.setUint16(34, 16, Endian.little);
  str(36, 'data');
  data.setUint32(40, x.length * 2, Endian.little);
  for (var i = 0; i < x.length; i++) {
    data.setInt16(44 + i * 2, (x[i].clamp(-1.0, 1.0) * 32767).round(), Endian.little);
  }
  await File(path).writeAsBytes(data.buffer.asUint8List());
}

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('机位：拖一个文件夹，对好、挑拿不准的、出文件', (tester) async {
    expect(_out, isNotEmpty);
    final outDir = Directory(_out);
    if (outDir.existsSync()) outDir.deleteSync(recursive: true);
    outDir.createSync(recursive: true);
    DesktopPaths.suppressAutoReveal = true;
    AppSettings.instance = AppSettings(File(p.join(outDir.path, 'settings.json')));
    final desktop = Directory(p.join(outDir.path, '桌面'))..createSync();
    DesktopPaths.debugDesktopOverride = desktop.path;

    Future<void> capture(String name) async {
      final view = binding.renderViews.first;
      final layer = view.debugLayer! as OffsetLayer;
      final image = await layer.toImage(Offset.zero & view.flutterView.physicalSize);
      final png = await image.toByteData(format: ui.ImageByteFormat.png);
      await File(p.join(outDir.path, '$name.png')).writeAsBytes(png!.buffer.asUint8List());
    }

    Future<void> shot(String name) async {
      await tester.pumpAndSettle(
        const Duration(milliseconds: 100),
        EnginePhase.sendSemanticsUpdate,
        const Duration(seconds: 20),
      );
      await capture(name);
    }

    Future<void> shotNow(String name) async {
      await tester.pump(const Duration(milliseconds: 100));
      await capture(name);
    }

    Future<void> until(bool Function() ok, {int seconds = 180}) async {
      for (var i = 0; i < seconds * 20 && !ok(); i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(ok(), isTrue);
    }

    await DesktopWindow.setUp();
    final engine = await EngineService.create();
    final executor = engine.executor!;

    // 现场声音：第 20~26 秒那句在第 70 秒又原样说了一遍。
    final scene = _scene(90, 5)..setRange(70 * _sr, 76 * _sr, _scene(90, 5).sublist(20 * _sr, 26 * _sr));
    final scenePath = p.join(outDir.path, 'scene.wav');
    await _wav(scenePath, scene);
    final decoyPath = p.join(outDir.path, 'decoy.wav');
    await _wav(decoyPath, _scene(20, 77));
    final font = Platform.isWindows ? r'C\:/Windows/Fonts/msyh.ttc' : '/System/Library/Fonts/Hiragino Sans GB.ttc';
    final shoot = p.join(outDir.path, '拍摄');

    /// 一台机位从现场第 [from] 秒拍 [seconds] 秒：画面印着现场时间，声音变闷、加回声和底噪。
    Future<void> camera(String dir, String name, double from, double seconds, {bool portrait = false}) async {
      final out = p.join(shoot, dir, name);
      await Directory(p.dirname(out)).create(recursive: true);
      final size = portrait ? '360x640' : '640x360';
      final r = await executor.run([
        '-y', '-loglevel', 'error', //
        '-f', 'lavfi', '-i', 'testsrc2=s=$size:r=30:d=$seconds',
        '-ss', '$from', '-t', '$seconds', '-i', scenePath,
        '-f', 'lavfi', '-i', 'anoisesrc=r=48000:a=0.02:c=pink:d=$seconds',
        '-filter_complex',
        "[0:v]drawtext=fontfile='$font':text='%{pts\\:hms\\:$from}':x=(w-tw)/2:y=h*0.4:fontsize=44:fontcolor=white:"
            'box=1:boxcolor=black@0.7:boxborderw=10[v];'
            '[1:a]aresample=48000,lowpass=f=3500,aecho=0.8:0.6:40:0.35,volume=0.6[s];'
            '[s][2:a]amix=inputs=2:normalize=0:duration=first[a]',
        '-map', '[v]', '-map', '[a]', '-c:v', 'libx264', '-preset', 'ultrafast', '-pix_fmt', 'yuv420p',
        '-c:a', 'aac', out,
      ]);
      expect(r.ok, isTrue, reason: r.log);
    }

    /// 无线麦：声音干净，时钟快 200ppm（录出来长 1.0002 倍）。
    Future<void> mic(String name, double from, double seconds) async {
      final out = p.join(shoot, '无线麦', name);
      await Directory(p.dirname(out)).create(recursive: true);
      final r = await executor.run([
        '-y', '-loglevel', 'error', //
        '-ss', '$from', '-t', '$seconds', '-i', scenePath,
        '-af', 'aresample=48000,asetrate=${(48000 / 1.0002).toStringAsFixed(4)},aresample=48000',
        '-c:a', 'pcm_s16le', out,
      ]);
      expect(r.ok, isTrue, reason: r.log);
    }

    // 真值：现场第几秒开始。录音停了一会儿（40~46 秒），这段时间里机位 B 拍的那段靠机位 A 挂上。
    final truth = <String, double>{
      '无线麦/TX01_001.WAV': 0,
      '无线麦/TX01_002.WAV': 46,
      '机位A/A001.mp4': 5,
      '机位A/A002.mp4': 55,
      '机位B/B001.mp4': 2,
      '机位B/B002.mp4': 41,
      '机位C/C001.mp4': 10,
      '机位C/C002.mp4': 60,
      '手机2/IMG_9001.mp4': 21.2, // 只拍了那句说了两遍的话：拿不准
    };
    await mic('TX01_001.WAV', 0, 40);
    await mic('TX01_002.WAV', 46, 44);
    await camera('机位A', 'A001.mp4', 5, 45);
    await camera('机位A', 'A002.mp4', 55, 33);
    await camera('机位B', 'B001.mp4', 2, 28, portrait: true);
    await camera('机位B', 'B002.mp4', 41, 4.5, portrait: true);
    await camera('机位C', 'C001.mp4', 10, 30);
    await camera('机位C', 'C002.mp4', 60, 25);
    await camera('手机2', 'IMG_9001.mp4', 21.2, 4.5);
    // 混进来一段别的场的。
    final decoy = p.join(shoot, '机位C', 'C003.mp4');
    expect(
      (await executor.run([
        '-y', '-loglevel', 'error', //
        '-f', 'lavfi', '-i', 'testsrc2=s=640x360:r=30:d=15', '-i', decoyPath,
        '-map', '0:v', '-map', '1:a', '-c:v', 'libx264', '-preset', 'ultrafast', '-pix_fmt', 'yuv420p',
        '-c:a', 'aac', '-shortest', decoy,
      ])).ok,
      isTrue,
    );

    await tester.pumpWidget(FeijianApp(engine: engine, showWelcome: false));
    await tester.tap(find.text('机位'));
    await tester.pumpAndSettle();
    expect(find.text('拖入同一场的几台机位和录音'), findsOneWidget);
    await shot('tongbu_1_idle');

    final page = tester.state<TongbuPageState>(find.byType(TongbuPage));
    final c = page.debugController;
    final go = find.byKey(const ValueKey('tongbu-go'));

    // 读声音时点停止：马上停下，不会过一会儿又弹出面板；之后照常能再拖（审查 R14）。
    var first = false;
    page.debugHandlePaths([shoot]).whenComplete(() => first = true);
    await until(() => c.busy);
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('停止'), findsOneWidget);
    await shotNow('tongbu_2a_stop');
    await tester.tap(find.text('停止'));
    final stopWatch = Stopwatch()..start();
    await until(() => first && !c.busy, seconds: 10);
    expect(stopWatch.elapsedMilliseconds, lessThan(3000));
    await tester.pump(const Duration(seconds: 1));
    expect(go.evaluate(), isEmpty);
    expect(c.scan, isNull);

    var done = false;
    final watch = Stopwatch()..start();
    page.debugHandlePaths([shoot]).whenComplete(() => done = true);
    await until(() => c.busy || go.evaluate().isNotEmpty);
    if (c.busy) await shotNow('tongbu_2_reading');
    await until(() => go.evaluate().isNotEmpty);
    final scanSeconds = watch.elapsedMilliseconds / 1000;
    final s = c.scan!;

    // 每个文件都放对了（时间线从录音开头算起，正好是现场 0 秒）。
    double startOf(String rel) {
      final i = s.items.indexWhere((f) => p.equals(f.path, p.join(shoot, rel)));
      return s.placeOf(i)!.start;
    }

    for (final e in truth.entries) {
      if (e.key.startsWith('手机2')) continue;
      expect(startOf(e.key), closeTo(e.value, 0.003), reason: e.key);
    }
    final unsure = s.unsure.single;
    expect(p.basename(s.items[unsure].path), 'IMG_9001.mp4');
    final spots = [for (final x in s.placeOf(unsure)!.choices) x.round()]..sort();
    expect(spots, [21, 71]);
    expect([for (final f in s.unmatched) p.basename(f.path)], ['C003.mp4']);
    final mic2 = s.items.indexWhere((f) => f.path.endsWith('TX01_002.WAV'));
    expect(s.placeOf(mic2)!.scale, closeTo(1 / 1.0002, 0.00005));
    expect([for (final l in s.lanes) l.name], ['无线麦', '机位B', '机位A', '机位C', '手机2']);
    expect(find.byKey(const ValueKey('tongbu-missing')), findsOneWidget);
    expect(find.byKey(const ValueKey('tongbu-unsure')), findsOneWidget);
    await shot('tongbu_3_sheet');

    // 点黄框：两处都像，换到第二处再换回来。
    await tester.tap(find.byKey(ValueKey('tongbu-block-$unsure')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('tongbu-choice-1')), findsOneWidget);
    await shot('tongbu_4_choice');
    final preview = await c.preview(unsure, 0);
    expect(preview, isNotNull);
    expect((await executor.probe(preview!)).hasVideo, isTrue);
    final wrong = s.placeOf(unsure)!.choices.indexWhere((x) => x.round() == 71);
    await tester.tap(find.byKey(ValueKey('tongbu-choice-$wrong')));
    await until(() => find.byKey(ValueKey('tongbu-choice-$wrong')).evaluate().isEmpty);
    expect(s.placeOf(unsure)!.start, closeTo(71.2, 0.01));
    await tester.tap(find.byKey(ValueKey('tongbu-block-$unsure')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(ValueKey('tongbu-choice-${1 - wrong}')));
    await until(() => find.byKey(const ValueKey('tongbu-choice-0')).evaluate().isEmpty);
    expect(s.placeOf(unsure)!.start, closeTo(21.2, 0.003));
    await tester.pumpAndSettle();

    await tester.tap(go);
    await until(() => c.running || done);
    await tester.pump(const Duration(milliseconds: 400));
    if (c.running) await shotNow('tongbu_5_running');
    await until(() => done, seconds: 600);
    await tester.pump(const Duration(milliseconds: 300));
    await shot('tongbu_6_done');
    final runSeconds = watch.elapsedMilliseconds / 1000 - scanSeconds;

    final o = c.outcome!;
    expect(p.basename(o.folder!), startsWith('${syncFolderPrefix}_'));
    expect(o.files.map(p.basename), unorderedEquals(['无线麦.wav', '机位A.mp4', '机位B.mp4', '机位C.mp4', '手机2.mp4']));
    expect(File(o.check!).existsSync(), isTrue);
    expect(find.byKey(const ValueKey('tongbu-play')), findsOneWidget);

    // 每条都和时间线一样长，同一时刻的声音和现场差几毫秒以内。
    // 整条解出来再截：mp4 里跳到某秒（-ss）解出来的声音会差十几毫秒，量不准。
    Future<Float64List> pcm(String path) async {
      final raw = p.join(outDir.path, 'cmp.pcm');
      final r = await executor.run([
        '-y', '-loglevel', 'error', '-i', path, //
        '-ac', '1', '-ar', '8000', '-f', 's16le', raw,
      ]);
      expect(r.ok, isTrue, reason: r.log);
      final b = File(raw).readAsBytesSync();
      final s16 = Uint8List.fromList(b).buffer.asInt16List(0, b.length ~/ 2);
      return Float64List.fromList([for (final v in s16) v / 32768]);
    }

    final total = s.total;
    final report = StringBuffer('读声音、对齐 ${scanSeconds.toStringAsFixed(1)} 秒，出文件 ${runSeconds.toStringAsFixed(1)} 秒\n');
    final checks = <String, List<double>>{
      '无线麦.wav': [10.0, 60, 85],
      '机位A.mp4': [8.0, 30, 80],
      '机位B.mp4': [3.0, 41.5],
      '机位C.mp4': [15.0, 70],
    };
    final want = await pcm(scenePath);
    for (final f in o.files) {
      final d = (await executor.probe(f)).duration!.inMilliseconds / 1000;
      final got = await pcm(f);
      expect(d, closeTo(total, 0.08), reason: '${p.basename(f)} 长 $d，时间线 $total');
      for (final t in checks[p.basename(f)] ?? const <double>[]) {
        Float64List cut(Float64List x) => Float64List.sublistView(x, (t * 8000).round(), ((t + 3) * 8000).round());
        final ms = syncGccPhat(cut(want), cut(got), 400) / 8;
        report.writeln('${p.basename(f)} 第 $t 秒：${ms.toStringAsFixed(1)} 毫秒');
        expect(ms.abs(), lessThan(2), reason: '${p.basename(f)} 第 $t 秒差 $ms 毫秒');
      }
    }
    // 拼屏里取几帧给人看：每格印的现场时间应该一样。
    for (final t in [12, 22, 62]) {
      await executor.run([
        '-y', '-loglevel', 'error', '-ss', '$t', '-i', o.check!, '-frames:v', '1', //
        p.join(outDir.path, 'tongbu_check_$t.png'),
      ]);
    }
    File(p.join(outDir.path, 'report.txt')).writeAsStringSync(report.toString());

    await tester.tap(find.byKey(const ValueKey('tongbu-close')));
    await tester.pumpAndSettle();
    expect(find.text('拖入同一场的几台机位和录音'), findsOneWidget);
  }, timeout: const Timeout(Duration(minutes: 15)));
}
