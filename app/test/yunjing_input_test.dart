import 'dart:io';
import 'dart:typed_data';

import 'package:feijian/src/features/yunjing/yunjing_controller.dart';
import 'package:feijian/src/features/yunjing/yunjing_page.dart';
import 'package:feijian/src/services/app_settings.dart';
import 'package:feijian/src/services/engine_service.dart';
import 'package:feijian/src/theme.dart';
import 'package:feijian_engine/feijian_engine.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

/// 运镜吃进来的东西不规矩时（2026-12-15 复审 W01～W04、W09）：照片带方向、批里有坏文件、音轨比画面长、
/// 录屏缺了后半截、临时文件夹写不进去。用真的运镜小程序和 ffmpeg 跑，没编过就跳过。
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
  late YunjingController c;
  String? skip;

  setUpAll(() async {
    if (!File(binary).existsSync()) skip = '没编运镜小程序（见 yunjing_controller_test.dart）';
    if (await executor.version() == null) skip = '找不到 ffmpeg';
  });

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('yunjing_input_');
    Directory(p.join(tmp.path, 'out')).createSync();
    AppSettings.instance = AppSettings(File(p.join(tmp.path, 'settings.json')));
    c = YunjingController(
      EngineService.withExecutor(executor),
      outputBase: () => p.join(tmp.path, 'out'),
      binary: binary,
      extraArgs: ['--size', '320x180', '--samples', '1'],
      workDir: Directory(p.join(tmp.path, 'work')),
    );
  });

  tearDown(() async {
    c.dispose();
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

  Future<String> make(String name, List<String> args) async {
    final out = p.join(tmp.path, name);
    final r = await executor.run(['-y', '-loglevel', 'error', ...args, out]);
    expect(r.ok, isTrue, reason: r.log);
    return out;
  }

  /// 竖图：左上几行深色“字”，右下角一块。
  List<String> picture([String after = '']) => [
    '-f', 'lavfi', '-i', 'color=white:s=360x640', '-vf', //
    [
      for (var i = 0; i < 4; i++) 'drawbox=30:${60 + i * 26}:150:12:black:fill',
      for (var i = 0; i < 3; i++) 'drawbox=200:${500 + i * 26}:120:12:black:fill',
      if (after.isNotEmpty) after,
    ].join(','),
    '-frames:v', '1', '-q:v', '2',
  ];

  Future<String> video(String name, {double? audio, List<String> more = const []}) => make(name, [
    '-f', 'lavfi', '-i', 'testsrc2=s=640x360:r=25:d=3', //
    if (audio != null) ...['-f', 'lavfi', '-i', 'sine=d=$audio', '-c:a', 'aac'],
    '-c:v', 'libx264', '-pix_fmt', 'yuv420p', ...more,
  ]);

  test('照片带方向标记（八种都试）：方案、取景器的图、成片都是摆正的', () async {
    if (skip != null) return markTestSkipped(skip!);
    // 存的图先反着转好，摆正以后八张一样。
    const stored = {
      1: '',
      2: 'hflip',
      3: 'hflip,vflip',
      4: 'vflip',
      5: 'transpose=0',
      6: 'transpose=2',
      7: 'transpose=3',
      8: 'transpose=1',
    };
    List<Object?>? spots;
    final films = <int, String>{};
    for (final MapEntry(key: o, value: filter) in stored.entries) {
      final raw = await make('raw$o.jpg', picture(filter));
      final path = p.join(tmp.path, '方向$o.jpg');
      File(path).writeAsBytesSync(_withOrientation(File(raw).readAsBytesSync(), o));
      await c.load([path]);
      expect(c.error, isNull);
      final plan = c.preview!.plan;
      expect((plan['width'], plan['height']), (360, 640), reason: '方向 $o');
      expect((c.still!.width, c.still!.height), (360, 640), reason: '方向 $o 的取景器');
      final at = [for (final f in plan['focus'] as List) ((f as Map)['u'], f['v'])];
      spots ??= at;
      expect(at, spots, reason: '方向 $o 的重点位置');
      if (o == 1 || o == 6) films[o] = (await c.shoot()).outputs.single;
    }
    final r = await executor.run(['-i', films[1]!, '-i', films[6]!, '-lavfi', 'ssim', '-f', 'null', '-']);
    final same = double.parse(RegExp(r'All:([0-9.]+)').allMatches(r.log).last.group(1)!);
    expect(same, greaterThan(0.98));
  });

  test('PNG 带方向标记：取景器自己读不出来，用小程序摆正的那份', () async {
    if (skip != null) return markTestSkipped(skip!);
    Future<(int, int, int)> topLeft() async {
      final s = c.still!, b = (await s.toByteData())!;
      // 左上角那几行字的第一行：摆正了才是黑的。
      return (s.width, s.height, b.getUint8((66 * s.width + 60) * 4));
    }

    for (final (o, filter) in [(1, ''), (3, 'hflip,vflip'), (6, 'transpose=2')]) {
      final raw = await make('raw$o.png', picture(filter));
      final path = p.join(tmp.path, '方向$o.png');
      File(path).writeAsBytesSync(_pngWithOrientation(File(raw).readAsBytesSync(), o));
      await c.load([path]);
      expect(c.error, isNull);
      expect((c.preview!.plan['width'], c.preview!.plan['height']), (360, 640), reason: '方向 $o');
      expect(await topLeft(), (360, 640, 0), reason: '方向 $o 的取景器');
    }
    expect(Directory(p.join(tmp.path, 'work')).listSync().where((f) => f.path.endsWith('.png')), isEmpty);
  });

  // Windows 版缩图后颜色顺序变了没转回来：长边超过 4096 的成片、超过 1600 的竖拍预览红蓝对调（用户反馈）。
  for (final (name, ext, w, h, turned) in [
    ('刚好 4096，不用缩', 'jpg', 4096, 2730, false),
    ('横拍大图', 'jpg', 6000, 4000, false),
    ('横拍大图', 'png', 6000, 4000, false),
    ('竖拍大图', 'jpg', 6000, 4000, true),
    ('竖拍大图', 'png', 6000, 4000, true),
    ('竖拍，只有预览要缩', 'jpg', 3000, 2000, true),
  ]) {
    test('颜色不变：$name（$ext，$w×$h）', () async {
      if (skip != null) return markTestSkipped(skip!);
      void expectOrange(List<int> rgb, String where) {
        for (final (i, v) in [220, 100, 20].indexed) {
          expect(rgb[i], closeTo(v, 12), reason: '$where 的颜色是 $rgb');
        }
      }

      final path = await make('照片.$ext', [
        '-f', 'lavfi', '-i', 'color=0xDC6414:s=${w}x$h', '-frames:v', '1', '-q:v', '2', //
      ]);
      if (turned) {
        final bytes = File(path).readAsBytesSync();
        File(path).writeAsBytesSync(ext == 'png' ? _pngWithOrientation(bytes, 6) : _withOrientation(bytes, 6));
      }
      await c.load([path]);
      expect(c.error, isNull);
      final plan = c.preview!.plan;
      expect((plan['width'], plan['height']), turned ? (h, w) : (w, h));
      final s = c.still!, b = (await s.toByteData())!;
      final mid = (s.height ~/ 2 * s.width + s.width ~/ 2) * 4;
      expectOrange([for (var i = 0; i < 3; i++) b.getUint8(mid + i)], '取景器');

      final film = (await c.shoot()).outputs.single;
      final raw = await make('中间.rgb', [
        '-ss', '1', '-i', film, '-frames:v', '1', '-vf', 'crop=2:2,format=rgb24', '-f', 'rawvideo', //
      ]);
      expectOrange(File(raw).readAsBytesSync(), '成片');
    });
  }

  for (final (name, order) in [('最前', 0), ('中间', 1), ('最后', 2)]) {
    test('坏图排在$name：好的照样能预览、出片，只说坏的那个', () async {
      if (skip != null) return markTestSkipped(skip!);
      final bad = File(p.join(tmp.path, '坏图.jpg'))..writeAsStringSync('broken');
      final files = [await make('好1.png', picture()), await make('好2.png', picture('negate'))]..insert(order, bad.path);
      expect(await c.load(files), 0);
      expect(c.preview, isNotNull);
      expect(c.error, isNull);
      expect(p.basename(files[c.previewIndex]), '好1.png');
      expect(c.unreadable.keys.map(p.basename), order == 0 ? ['坏图.jpg'] : isEmpty);
      // 取景器里那个的重点改过：只用在它自己身上。
      await c.toggleFocusAt(0.5, 0.5);
      final r = await c.shoot();
      expect(r.outputs.map(p.basename), ['好1_运镜_侧滑.mp4', '好2_运镜_侧滑.mp4']);
      expect(r.errors.single.$1, '坏图.jpg');
      expect(r.errors.single.$2, contains('读不了这张图'));
      expect(r.errors.single.$2, isNot(contains(tmp.path)));
    });
  }

  test('全是坏的：说清楚，快门出不了；换一张好的接着用', () async {
    if (skip != null) return markTestSkipped(skip!);
    final bad = [
      for (final n in ['a.jpg', 'b.png']) (File(p.join(tmp.path, n))..writeAsStringSync('broken')).path,
    ];
    await c.load(bad);
    expect(c.preview, isNull);
    expect(c.error, startsWith('这 2 个都读不了：读不了这张图'));
    await c.load([await make('好.png', picture())]);
    expect((c.preview != null, c.error, c.unreadable.length), (true, null, 0));
  });

  test('音轨比画面长：只做到画面结束；没声音的、一样长的出来都一样', () async {
    if (skip != null) return markTestSkipped(skip!);
    final lengths = <String, (double, double)>{};
    for (final (name, audio) in [('没声音', null), ('一样长', 3.0), ('长音轨', 12.0)]) {
      await c.load([await video('$name.mp4', audio: audio)]);
      expect(c.error, isNull);
      final plan = c.preview!;
      lengths[name] = (plan.duration, plan.sourceTime(plan.frames.length - 1));
    }
    printOnFailure('$lengths');
    expect(lengths['长音轨']!.$2, inInclusiveRange(2.5, 3.0));
    expect(lengths['长音轨']!.$1, closeTo(lengths['没声音']!.$1, 0.1));
    expect(lengths['一样长']!.$1, closeTo(lengths['没声音']!.$1, 0.1));
  });

  test('最后几秒画面不动（帧率不固定）、音轨更长：不动的那段算画面，不算坏文件', () async {
    if (skip != null) return markTestSkipped(skip!);
    final f = await make('静止.mp4', [
      '-f', 'lavfi', '-i', 'testsrc2=s=640x360:r=25:d=6', '-f', 'lavfi', '-i', 'sine=d=12', //
      '-vf', r"select='lt(t,2)+eq(n,149)'", '-fps_mode', 'vfr', '-c:v', 'libx264', '-pix_fmt', 'yuv420p', '-c:a', 'aac',
    ]);
    await c.load([f]);
    expect(c.error, isNull);
    final plan = c.preview!;
    expect(plan.sourceTime(plan.frames.length - 1), inInclusiveRange(5.5, 6.05));
  });

  test('录屏缺了后半截：说不完整、不出片；同一段完整的照常', () async {
    if (skip != null) return markTestSkipped(skip!);
    final whole = await video('完整.mp4', audio: 3, more: ['-movflags', '+faststart']);
    final bytes = File(whole).readAsBytesSync();
    final half = p.join(tmp.path, '半截.mp4');
    File(half).writeAsBytesSync(bytes.sublist(0, bytes.length ~/ 2));
    await c.load([half]);
    expect(c.preview, isNull);
    expect(c.error, contains('录屏不完整'));
    // 和完整的一起拖：跳过它，别的照出，最后说它没做成。
    await c.load([half, whole]);
    expect((c.previewIndex, c.error), (1, null));
    final r = await c.shoot();
    expect(r.outputs.map(p.basename), ['完整_运镜_侧滑.mp4']);
    expect(r.errors.single.$2, contains('录屏不完整'));
  });

  testWidgets('出错的提示不压住右边的“强中轻”（窗口宽窄都试）', (tester) async {
    if (skip != null) return markTestSkipped(skip!);
    final page = YunjingPage(engine: c.engine, controller: c);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final bad = File(p.join(tmp.path, '坏.mp4'))..writeAsStringSync('不是视频');
    await tester.runAsync(() => c.load([bad.path]));
    c.error = '这段录屏不完整，后面的画面读不出来（没录完或没拷完），重新拷一份再试';
    for (final width in [460.0, 560.0, 900.0]) {
      tester.view.physicalSize = Size(width, 520);
      await tester.pumpWidget(
        MaterialApp(
          theme: buildTheme(),
          home: Scaffold(body: page),
        ),
      );
      await tester.pump(const Duration(milliseconds: 300));
      final tip = find.ancestor(of: find.textContaining('录屏不完整'), matching: find.byType(DecoratedBox)).first;
      final meter = find.ancestor(of: find.text('中'), matching: find.byType(Column)).first;
      expect(tester.getRect(tip).right, lessThanOrEqualTo(tester.getRect(meter).left - 4), reason: '宽 $width');
      expect(tester.takeException(), isNull);
    }
    await tester.pumpWidget(const SizedBox());
  });

  test('临时文件夹写不进去：说明原因、不卡在忙碌；恢复以后接着能出', () async {
    if (skip != null) return markTestSkipped(skip!);
    await c.load([await make('好.png', picture())]);
    final work = Directory(p.join(tmp.path, 'work')), moved = p.join(tmp.path, 'work_old');
    work.renameSync(moved);
    File(work.path).writeAsStringSync('占着');
    var r = await c.shoot();
    expect((c.shooting, r.outputs.length, r.cancelled), (null, 0, false));
    expect(r.errors.single.$1, '好.png');
    expect(r.errors.single.$2, startsWith('临时文件写不进去'));
    File(work.path).deleteSync();
    Directory(moved).renameSync(work.path);
    r = await c.shoot();
    expect((r.outputs.length, r.errors.length), (1, 0));
  });
}

/// 一个只有“方向”一项的 TIFF 头（大端）。
List<int> _tiff(int orientation) => [
  0x4D, 0x4D, 0, 0x2A, 0, 0, 0, 8, 0, 1, //
  0x01, 0x12, 0, 3, 0, 0, 0, 1, 0, orientation, 0, 0, 0, 0, 0, 0,
];

/// 给 JPG 加上 EXIF 方向标记（手机竖拍的照片就是这样存的）。
Uint8List _withOrientation(Uint8List jpg, int orientation) {
  final exif = [...'Exif'.codeUnits, 0, 0, ..._tiff(orientation)];
  final n = exif.length + 2;
  return Uint8List.fromList([...jpg.take(2), 0xFF, 0xE1, n >> 8, n & 0xFF, ...exif, ...jpg.skip(2)]);
}

/// 给 PNG 加上方向标记（eXIf 块，放在文件头后面）。
Uint8List _pngWithOrientation(Uint8List png, int orientation) {
  final data = _tiff(orientation), chunk = [...'eXIf'.codeUnits, ...data];
  var crc = 0xFFFFFFFF;
  for (final b in chunk) {
    crc ^= b;
    for (var i = 0; i < 8; i++) {
      crc = crc & 1 == 1 ? (crc >> 1) ^ 0xEDB88320 : crc >> 1;
    }
  }
  crc ^= 0xFFFFFFFF;
  List<int> u32(int v) => [v >> 24 & 255, v >> 16 & 255, v >> 8 & 255, v & 255];
  // 文件头 8 字节 + IHDR 块 25 字节。
  return Uint8List.fromList([...png.take(33), ...u32(data.length), ...chunk, ...u32(crc), ...png.skip(33)]);
}
