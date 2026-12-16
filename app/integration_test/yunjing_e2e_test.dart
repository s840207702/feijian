import 'dart:io';
import 'dart:ui' as ui;

import 'package:feijian/src/app.dart';
import 'package:feijian/src/features/yunjing/yunjing_page.dart';
import 'package:feijian/src/services/app_settings.dart';
import 'package:feijian/src/services/desktop_paths.dart';
import 'package:feijian/src/services/desktop_window.dart';
import 'package:feijian/src/services/engine_service.dart';
import 'package:feijian/src/theme.dart';
import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path/path.dart' as p;

/// 运镜取景器整机走一遍：示例在播 → 拖进截图 → 点掉一处重点、加一处 → 换几种风格 → 拖幅度 → 换底色 → 按快门出片。
/// 每步截一张图放到 FEIJIAN_E2E_OUT：
///
/// flutter test integration_test/yunjing_e2e_test.dart -d macos --dart-define=FEIJIAN_E2E_OUT=/path/to/dir
const _out = String.fromEnvironment('FEIJIAN_E2E_OUT');

/// 可选：再拖一段录屏进来，看分析中和取景器里播录屏的样子。
const _video = String.fromEnvironment('FEIJIAN_E2E_VIDEO');

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('运镜取景器', (tester) async {
    expect(_out, isNotEmpty);
    final dir = Directory(_out);
    if (dir.existsSync()) dir.deleteSync(recursive: true);
    dir.createSync(recursive: true);
    AppSettings.instance = AppSettings(File(p.join(dir.path, 'settings.json')));
    DesktopPaths.debugDesktopOverride = dir.path;
    DesktopPaths.suppressAutoReveal = true;
    debugUnderTest = false;

    Future<void> shot(String name) async {
      final view = binding.renderViews.first;
      final layer = view.debugLayer! as OffsetLayer;
      final image = await layer.toImage(Offset.zero & view.flutterView.physicalSize);
      final png = await image.toByteData(format: ui.ImageByteFormat.png);
      await File(p.join(dir.path, '$name.png')).writeAsBytes(png!.buffer.asUint8List());
    }

    /// 等异步的小程序跑完（pump 不会自己等进程）。
    Future<void> wait(bool Function() done, {int seconds = 60}) async {
      for (var i = 0; i < seconds * 10 && !done(); i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 100)));
        await tester.pump();
      }
      expect(done(), isTrue);
    }

    Future<void> play(int ms) async {
      for (var t = 0; t < ms; t += 50) {
        await tester.pump(const Duration(milliseconds: 50));
      }
    }

    await DesktopWindow.setUp();
    final engine = await EngineService.create();
    await tester.pumpWidget(FeijianApp(engine: engine, showWelcome: false));
    await tester.pump(const Duration(milliseconds: 500));
    await tester.tap(find.text('运镜').first);
    await tester.pump(const Duration(milliseconds: 300));
    final page = tester.state<YunjingPageState>(find.byType(YunjingPage));
    final c = page.debugController;
    await wait(() => c.preview != null);
    expect(c.isDemo, isTrue);
    await play(2500);
    await shot('01_示例');

    // 拖进一张截图
    final src = p.join(dir.path, '我的截图.png');
    final data = await tester.runAsync(() => File('assets/yunjing/demo.png').readAsBytes());
    await tester.runAsync(() => File(src).writeAsBytes(data!));
    await tester.runAsync(() => page.debugDrop([src]));
    await wait(() => c.preview != null && !c.isDemo);
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    final vf = tester.getRect(find.byType(YunjingPage)).topCenter + const Offset(0, 120);
    await mouse.addPointer(location: vf);
    await mouse.moveTo(vf + const Offset(10, 10));
    await play(300);
    await shot('02_拖进来_开头');
    await play(2200);
    await shot('03_推近一处');

    // 去掉第一处、在右下加一处（直接按板上的位置点，和鼠标点在板上一样）
    final n = c.preview!.focus.length;
    final b = c.preview!.focus.first.box!;
    await tester.runAsync(() => c.toggleFocusAt(b[0] + b[2] / 2, b[1] + b[3] / 2));
    await tester.runAsync(() => c.toggleFocusAt(0.8, 0.85));
    await tester.pump();
    expect(c.preview!.focus.length, n);
    await play(300);
    await shot('04_改了重点');

    // 转盘上看得见的名字直接点；转盘外的（窗口外面）用户会先滚过去，这里直接选
    await tester.tap(find.text('立起'));
    await tester.runAsync(() => c.settled);
    expect(c.style, '立起');
    for (final s in ['分层浮起', '聚光', '放大镜']) {
      await tester.runAsync(() => c.setStyle(s));
      await play(400);
      await shot('05_${s}_换上');
      await play(2600);
      await shot('05_${s}_走到一半');
    }

    // 在取景器上往上拖：幅度加两档
    await mouse.moveTo(vf);
    await mouse.down(vf);
    for (var i = 0; i < 10; i++) {
      await mouse.moveBy(const Offset(0, -9));
      await tester.pump(const Duration(milliseconds: 16));
    }
    await mouse.up();
    await tester.runAsync(() => c.settled);
    expect(c.amp, '强');
    await play(1500);
    await shot('06_幅度强');

    await tester.tap(find.bySemanticsLabel('背景浅色'));
    await play(1500);
    await shot('07_浅色底');

    // 按快门（出小尺寸的快一点）
    c.extraArgs = const ['--size', '480x270', '--samples', '1', '--sec', '3'];
    await tester.tap(find.bySemanticsLabel('出片'));
    await tester.pump(const Duration(milliseconds: 300));
    await shot('08_出片中');
    await wait(() => c.shooting == null, seconds: 120);
    await tester.pump(const Duration(milliseconds: 300));
    await shot('09_出完');
    final outs = dir.listSync().whereType<File>().where((f) => f.path.endsWith('.mp4')).toList();
    expect(outs.map((f) => p.basename(f.path)), ['我的截图_运镜_放大镜.mp4']);

    if (_video.isEmpty) return;
    await tester.runAsync(() => c.setStyle('侧滑'));
    final drop = page.debugDrop([_video]);
    await wait(() => c.analyzing != null && c.analyzing! > 0.2);
    await shot('10_录屏分析中');
    await drop;
    await wait(() => c.preview != null && c.preview!.isVideo);
    for (var i = 0; i < 4; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 600)));
      await play(1500);
      await shot('11_录屏_$i');
    }

    // 没录完的录屏：说明写在取景器里，不压住右边的“强中轻”。
    final bytes = File(_video).readAsBytesSync();
    final half = File(p.join(p.dirname(_video), '没录完的录屏.mp4'))..writeAsBytesSync(bytes.sublist(0, bytes.length ~/ 2));
    addTearDown(() => half.deleteSync());
    await page.debugDrop([half.path]);
    await wait(() => c.error != null);
    expect(c.error, contains('录屏不完整'));
    await play(400);
    await shot('12_录屏不完整');
  });
}
