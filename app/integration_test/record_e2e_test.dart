import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:feijian/src/app.dart';
import 'package:feijian/src/features/filter/filter_page.dart';
import 'package:feijian/src/services/app_settings.dart';
import 'package:feijian/src/services/asr/asr_models.dart';
import 'package:feijian/src/services/desktop_paths.dart';
import 'package:feijian/src/services/desktop_window.dart';
import 'package:feijian/src/services/engine_service.dart';
import 'package:feijian/src/services/mic.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart'
    show AppLifecycleState, FocusHighlightStrategy, FocusManager, ValueKey, debugPrint;
import 'package:material_ui/material_ui.dart' show Icons;
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path/path.dart' as p;
import 'package:window_manager/window_manager.dart';

import '../test/fake_mic.dart';

/// 在真实桌面 App 里跑录音（5.53.0）：觅音的“录一段”、过滤的“补录”，每一步截图。麦克风是假的，放准备好的声音。
///
/// flutter test integration_test/record_e2e_test.dart -d macos --dart-define=FEIJIAN_E2E_OUT=/path/to/output_dir
///   --dart-define=FEIJIAN_E2E_VOICE=/path/to/口播.mp4 --dart-define=FEIJIAN_E2E_PCM=/path/to/补录.pcm
///   --dart-define=FEIJIAN_E2E_ASR=识别模型目录
const _out = String.fromEnvironment('FEIJIAN_E2E_OUT');
const _voice = String.fromEnvironment('FEIJIAN_E2E_VOICE');
const _pcm = String.fromEnvironment('FEIJIAN_E2E_PCM');
const _models = String.fromEnvironment('FEIJIAN_E2E_ASR');

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('录一段、补录', (tester) async {
    expect(_out, isNotEmpty);
    final outDir = Directory(_out);
    if (outDir.existsSync()) outDir.deleteSync(recursive: true);
    outDir.createSync(recursive: true);
    DesktopPaths.suppressAutoReveal = true;
    AppSettings.instance = AppSettings(File(p.join(outDir.path, 'settings.json')));
    final desktop = Directory(p.join(outDir.path, '桌面'))..createSync();
    DesktopPaths.debugDesktopOverride = desktop.path;
    final bytes = File(_pcm).readAsBytesSync();
    final mic = FakeMic(sound: Int16List.sublistView(bytes, 0, bytes.length - bytes.length % 2));
    Mic.create = () => mic;

    Future<void> capture(String name) async {
      final view = binding.renderViews.first;
      final layer = view.debugLayer! as OffsetLayer;
      final image = await layer.toImage(Offset.zero & view.flutterView.physicalSize);
      final png = await image.toByteData(format: ui.ImageByteFormat.png);
      await File(p.join(outDir.path, '$name.png')).writeAsBytes(png!.buffer.asUint8List());
    }

    Future<void> wait(double seconds) async {
      final end = DateTime.now().add(Duration(milliseconds: (seconds * 1000).round()));
      while (DateTime.now().isBefore(end)) {
        await tester.pump(const Duration(milliseconds: 33));
      }
    }

    Future<void> until(bool Function() ok, {int seconds = 60}) async {
      final end = DateTime.now().add(Duration(seconds: seconds));
      while (!ok() && DateTime.now().isBefore(end)) {
        await tester.pump(const Duration(milliseconds: 33));
      }
      expect(ok(), isTrue);
    }

    final button = find.byKey(const ValueKey('record-button'));
    bool shown(Finder f) => f.evaluate().isNotEmpty;
    Finder key(String k) => find.byKey(ValueKey(k));
    final stop = find.byIcon(Icons.stop_rounded);

    /// 按一个键。跑的时候人切到了别的窗口，非剪就没有键盘焦点：先恢复成在前台的样子。
    Future<void> press(LogicalKeyboardKey k) async {
      if (binding.lifecycleState != AppLifecycleState.resumed) {
        debugPrint('测试窗口不在前台：${binding.lifecycleState}');
        binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
        await tester.pump(const Duration(milliseconds: 100));
      }
      await tester.sendKeyEvent(k);
    }

    /// 录一条：空格开始，倒数完“说话”，说完空格停。
    Future<void> record(String name, {bool shots = false}) async {
      await press(LogicalKeyboardKey.space);
      await wait(1.4);
      if (shots) await capture('${name}_倒数');
      await wait(1.7);
      mic.speak();
      await wait(2.6);
      if (shots) {
        await capture('${name}_录着');
        await tester.tap(key('record-pause'));
        await wait(0.4);
        await capture('${name}_暂停');
        await tester.tap(key('record-pause'));
      }
      await wait(3);
      await press(LogicalKeyboardKey.space);
      await wait(0.6);
    }

    // 测试里的点按算触摸，触摸时不显示悬停：固定成用鼠标的样子。
    FocusManager.instance.highlightStrategy = FocusHighlightStrategy.alwaysTraditional;
    await DesktopWindow.setUp();
    // 被别的窗口盖住时系统会停掉画面，等待就一直等下去：跑测试时浮在最上面。
    WindowManager.instance.getCurrent()
      ?..isAlwaysOnTop = true
      ..isVisibleOnAllWorkspaces = true;
    final engine = await EngineService.create();
    final executor = engine.executor!;
    await tester.pumpWidget(FeijianApp(engine: engine, showWelcome: false));

    // ---- 自由录音。先摆一条上次没存就退出的。
    final left = Directory(p.join(outDir.path, 'recordings', 'take_old'))..createSync(recursive: true);
    File(p.join(left.path, 'session.json')).writeAsStringSync('{}');
    File(_pcm).copySync(p.join(left.path, 'take_1.pcm'));
    await tester.tap(find.text('觅音'));
    await wait(0.8);
    await capture('1_觅音入口');
    await tester.tap(key('miyin-record'));
    await until(() => shown(button));
    await wait(0.8);
    await until(() => shown(key('record-recover')));
    await wait(0.3);
    await capture('2_自由_打开');
    await tester.tap(key('record-recover'));
    await until(() => shown(key('take-1')));
    await wait(0.5);
    await capture('2b_找回来了');
    // 真的放得出来：点了以后一直在放，再点才停（5.54.2 在 Windows 上一点就停）。
    await tester.tap(key('take-play-1'));
    await until(() => shown(stop));
    await wait(1.5);
    await capture('2c_试听');
    expect(shown(stop), isTrue, reason: '试听一点就停了');
    await tester.tap(key('take-play-1'));
    await wait(0.3);
    expect(shown(stop), isFalse);
    await tester.tap(key('record-again'));
    await wait(0.5);
    await record('3_自由', shots: true);
    expect(shown(key('take-2')), isTrue);
    await capture('4_自由_挑');
    await tester.tap(key('record-pauses'));
    await wait(0.4);
    await capture('5_自由_去停顿');
    await tester.tap(key('record-save'));
    await until(() => !shown(key('record-save')));
    expect(desktop.listSync().single.path, contains('录音_'));
    await wait(0.6);

    // ---- 没授权
    mic.allow = false;
    await tester.tap(key('miyin-record'));
    await wait(1);
    await capture('6_没授权');
    await press(LogicalKeyboardKey.escape);
    await wait(0.6);
    expect(shown(button), isFalse);
    mic.allow = true;

    // ---- 补录
    final source = await File(_voice).copy(p.join(outDir.path, '口播素材.mp4'));
    await tester.tap(find.text('过滤'));
    await wait(0.8);
    final page = tester.state<FilterPageState>(find.byType(FilterPage));
    page.debugHandlePaths([source.path]).ignore();
    await until(() => shown(key('filter-patch')));
    await wait(0.8);
    await capture('7_过滤面板');
    await tester.tap(key('filter-patch'));
    await wait(0.8);
    await capture('8_没下模型');
    await tester.enterText(key('patch-time'), '0:05.5');
    await wait(0.3);
    await capture('8b_写时间点');
    await tester.tap(find.text('好了'));
    await wait(0.6);
    AsrModels.instance = AsrModels(root: _models);
    expect(AsrModels.instance.ready, isTrue);
    await tester.tap(key('filter-patch'));
    await wait(0.5);
    await capture('9_正在听');
    await until(() => shown(key('line-1')), seconds: 120);
    await wait(0.4);
    await capture('10_选一句');
    expect(find.text('以前说错一句，整条都得重新录。'), findsOneWidget);
    final mouse = await tester.createGesture(kind: ui.PointerDeviceKind.mouse);
    final gap = find.byWidgetPredicate((w) => w.key is ValueKey<String> && '${w.key}'.contains('gap-'));
    await mouse.addPointer(location: Offset.zero);
    await wait(0.1);
    await mouse.moveTo(tester.getCenter(gap.at(2)));
    await wait(0.4);
    await capture('10b_两句之间');
    await mouse.removePointer();
    await tester.tap(find.textContaining('以前说错').first);
    await until(() => shown(button));
    await wait(0.8);
    await capture('11_补录_打开');
    await record('12_补录', shots: true);
    expect(shown(key('take-1')), isTrue);
    await capture('13_补录_挑');
    await tester.tap(key('record-again'));
    await wait(0.6);
    await capture('14_再录一条');
    // 录着切到别的窗口：空格不归非剪管，接着录；切回来空格照样能停。
    await press(LogicalKeyboardKey.space);
    await wait(3.2);
    mic.speak();
    await wait(2);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await wait(0.3);
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await wait(0.5);
    debugPrint('切走后按空格，停了没有：${shown(key('take-2'))}');
    expect(shown(key('take-2')), isFalse);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await wait(2.5);
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await wait(0.6);
    expect(shown(key('take-2')), isTrue);
    await wait(0.5);
    await capture('16_两条');
    await tester.tap(key('record-context'));
    await wait(2);
    await capture('17_连原片听');
    await tester.tap(key('record-context'));
    await wait(0.2);
    await tester.tap(key('take-play-1'));
    await wait(1.5);
    await capture('18_试听第一条');
    await tester.tap(key('take-remove-2'));
    await wait(0.4);
    await capture('19_删一条');
    await tester.tap(key('record-undo'));
    await wait(0.4);
    expect(shown(key('take-2')), isTrue);
    await tester.tap(key('take-1'));
    await press(LogicalKeyboardKey.escape);
    await wait(0.6);
    await capture('20_没存就关');
    await tester.tap(find.text('接着挑'));
    await wait(0.6);
    await tester.tap(key('record-save'));
    await until(() => !shown(key('record-save')));
    await wait(0.6);
    await capture('21_已补录');
    final made = File(p.join(outDir.path, '口播素材_补录_01.wav'));
    expect(made.existsSync(), isTrue);
    expect((await executor.probe(made.path)).duration!.inMilliseconds, greaterThan(1500));
    // ---- 再插一句
    final second = await tester.createGesture(kind: ui.PointerDeviceKind.mouse);
    await second.addPointer(location: Offset.zero);
    await second.moveTo(tester.getCenter(gap.at(1)));
    await wait(0.3);
    await second.removePointer();
    await tester.tap(gap.at(1));
    await until(() => shown(button));
    await wait(0.8);
    await record('22_插一句');
    await capture('22_插一句_挑');
    await tester.tap(key('record-save'));
    await until(() => !shown(key('record-save')));
    await wait(0.6);
    await capture('23_补了两句');
    await tester.tap(find.text('好了'));
    await wait(0.6);
    await capture('24_过滤面板补了');

    // ---- 出片：先只换补录，再拖进来选精炼，补过的还在。
    Future<double> finished(String name) async {
      final f = File(p.join(desktop.path, name));
      await until(() => f.existsSync() && !page.debugBusy, seconds: 120);
      final r = await executor.probe(f.path);
      expect(r.videoDuration, closeTo(r.duration!.inMilliseconds / 1000, 0.15));
      return r.duration!.inMilliseconds / 1000;
    }

    final original = (await executor.probe(source.path)).duration!.inMilliseconds / 1000;
    await tester.tap(key('filter-patch-only'));
    final patched = await finished('口播素材_已补录.mp4');
    await wait(0.8);
    await capture('25_出好了');
    expect(patched, greaterThan(original));
    page.debugHandlePaths([source.path]).ignore();
    await until(() => shown(key('filter-patch-only')));
    await wait(0.6);
    await capture('26_再拖进来');
    await tester.tap(key('filter-refined'));
    expect(await finished('口播素材_精炼.mp4'), lessThan(patched));
  });
}
