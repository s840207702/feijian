import 'dart:async';
import 'dart:io';

import 'package:feijian/src/features/convert/convert_dialogs.dart';
import 'package:feijian/src/features/convert/convert_output.dart';
import 'package:feijian/src/features/convert/image_controller.dart';
import 'package:feijian/src/features/convert/pdf_controller.dart';
import 'package:feijian/src/features/gaihua/gaihua_controller.dart';
import 'package:feijian/src/services/app_settings.dart';
import 'package:feijian/src/services/desktop_paths.dart';
import 'package:feijian/src/theme.dart';
import 'package:feijian/src/widgets/drop_sheet.dart';
import 'package:feijian/src/widgets/fj_widgets.dart';
import 'package:feijian_core/feijian_core.dart';
import 'package:feijian_engine/feijian_engine.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

/// 转换页的处理面板：文件条、两步走、点不了的按钮、点一下就开始、几种文件在面板里切换、高度不跳、存到哪能改。
void main() {
  late Future<ConvertPick?> Function() open;
  late BuildContext ctx;
  late Directory tmp;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('convert_sheet');
    AppSettings.instance = AppSettings(File(p.join(tmp.path, 'settings.json')));
    DesktopPaths.debugDesktopOverride = p.join(tmp.path, 'Desktop');
  });

  tearDown(() {
    DesktopPaths.debugDesktopOverride = null;
    tmp.deleteSync(recursive: true);
  });

  Future<void> show(WidgetTester tester, ConvertBatch batch) async {
    tester.view
      ..physicalSize = const Size(520, 590)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(),
        home: Builder(
          builder: (c) {
            ctx = c;
            return const Scaffold();
          },
        ),
      ),
    );
    open = () => showConvertSheet(ctx, batch);
  }

  ImageItem item(String path, int w, int h, {bool alpha = false}) =>
      ImageItem(path, PictureInfo(width: w, height: h, hasAlpha: alpha));

  String? off(WidgetTester tester, String label) {
    final f = find.ancestor(
      of: find.text(label).hitTestable(),
      matching: find.byWidgetPredicate((w) => w is SheetTile || w is SheetChip || w is SheetBigTile),
    );
    return switch (tester.widget(f.first)) {
      final SheetTile w => w.disabled,
      final SheetBigTile w => w.disabled,
      final w => (w as SheetChip).disabled,
    };
  }

  Future<void> tap(WidgetTester tester, String text) async {
    await tester.tap(find.text(text).hitTestable().first, warnIfMissed: false);
    await tester.pumpAndSettle();
  }

  /// 第二步左上角的圆形返回。
  Future<void> back(WidgetTester tester) async {
    await tester.tap(find.byTooltip('返回（Esc）').hitTestable());
    await tester.pumpAndSettle();
  }

  /// 面板本身的高度（弹窗外层铺满整个窗口，量里面那层）。
  double height(WidgetTester tester) => tester
      .getSize(find.descendant(of: find.byType(FjDialog), matching: find.byType(SingleChildScrollView)).first)
      .height;

  testWidgets('图片：第一步转格式、压小一点；转格式里六种，点一下就开始；一张存桌面并复制', (tester) async {
    await show(tester, ConvertBatch(images: [item('/a/照片.heic', 4032, 3024)]));
    final result = open();
    await tester.pumpAndSettle();
    expect(find.text('照片.heic'), findsOneWidget);
    expect(find.text('HEIC'), findsOneWidget);
    expect(find.text('4032×3024'), findsOneWidget);
    expect(off(tester, '转格式'), isNull);
    expect(off(tester, '压小一点'), isNull);
    expect(find.widgetWithText(SheetChip, 'JPG'), findsNothing, reason: '第一步只有两个大按钮');
    expect(find.text('开始转换'), findsNothing);
    expect(find.text('桌面'), findsOneWidget);
    expect(find.text('并复制到剪贴板'), findsOneWidget);
    expect(find.text('直接开始'), findsOneWidget, reason: '压小一点点了就开始');
    final h = height(tester);
    await tap(tester, '转格式');
    expect(height(tester), h);
    for (final t in ['JPG', 'PNG', 'WebP', 'AVIF', 'ICO', 'PDF']) {
      expect(off(tester, t), isNull, reason: t);
    }
    expect(find.text('哪里都能打开'), findsOneWidget);
    await tap(tester, 'JPG');
    expect(((await result)! as ImagePick).choice, const ImageChoice.format(ImageFormat.jpg));
    expect(tester.takeException(), isNull);
  });

  testWidgets('图片：已经是的格式不能再转；透明背景的说明会存成 PNG', (tester) async {
    await show(tester, ConvertBatch(images: [item('/a/照片.jpg', 800, 600)]));
    var result = open();
    await tester.pumpAndSettle();
    await tap(tester, '转格式');
    expect(off(tester, 'JPG'), '当前格式');
    expect(find.text('当前'), findsOneWidget, reason: '当前格式是虚线框加角标');
    await tester.tapAt(const Offset(5, 5));
    await tester.pumpAndSettle();
    expect(await result, isNull, reason: '点面板外面就关掉');

    await show(tester, ConvertBatch(images: [item('/a/贴纸.webp', 800, 600, alpha: true)]));
    result = open();
    await tester.pumpAndSettle();
    await tap(tester, '转格式');
    expect(off(tester, 'WebP'), '当前格式');
    expect(find.text('透明的存 PNG'), findsOneWidget);
    await tap(tester, 'ICO');
    expect(((await result)! as ImagePick).choice, const ImageChoice.ico());
  });

  testWidgets('图片：一批里写清楚哪些不动；多张放进新文件夹；合成一个 PDF', (tester) async {
    await show(
      tester,
      ConvertBatch(images: [item('/a/1.jpg', 800, 600), item('/a/2.jpeg', 800, 600), item('/a/3.png', 800, 600)]),
    );
    final result = open();
    await tester.pumpAndSettle();
    expect(find.text('3 张图片'), findsOneWidget);
    expect(find.text('新建文件夹装'), findsOneWidget);
    await tap(tester, '转格式');
    expect(find.text('2 张跳过'), findsOneWidget);
    expect(find.text('合成一个'), findsOneWidget);
    await tap(tester, 'PDF');
    expect(((await result)! as ImagePick).choice, const ImageChoice.pdf());
  });

  testWidgets('图片：“压小一点”先写正在估算，估好了写出前后大小', (tester) async {
    await show(tester, ConvertBatch(images: [item('/a/1.heic', 4032, 3024)]));
    final estimate = Completer<(int, int)?>();
    final result = showConvertSheet(
      ctx,
      ConvertBatch(images: [item('/a/1.heic', 4032, 3024)]),
      compressEstimate: estimate.future,
    );
    await tester.pumpAndSettle();
    expect(find.text('正在估算…'), findsOneWidget);
    final h = height(tester);
    estimate.complete((3100000, 420000));
    await tester.pumpAndSettle();
    expect(find.text('3.1MB → 约 420KB'), findsOneWidget);
    expect(height(tester), h);
    await tap(tester, '压小一点');
    expect(((await result)! as ImagePick).choice, const ImageChoice.compress());
  });

  testWidgets('视频：先点转格式还是改尺寸，再点具体的就开始；能返回；高度不跳', (tester) async {
    const batch = ConvertBatch(
      videos: [GaihuaVideo(path: '/a/片子.mp4', width: 1920, height: 1080, duration: 204)],
      videoSize: (1920, 1080),
      videoFormat: '.mp4',
    );
    await show(tester, batch);
    var result = open();
    await tester.pumpAndSettle();
    expect(find.text('片子.mp4'), findsOneWidget);
    for (final t in ['MP4', '1920×1080', '3:24']) {
      expect(
        find.descendant(of: find.byType(SheetFiles), matching: find.text(t)),
        findsOneWidget,
        reason: t,
      );
    }
    expect(find.text('转格式').hitTestable(), findsOneWidget);
    expect(find.text('改尺寸').hitTestable(), findsOneWidget);
    expect(find.text('MKV').hitTestable(), findsNothing, reason: '第一步只有两个大按钮');
    expect(find.text('桌面'), findsOneWidget);
    final h = height(tester);

    await tap(tester, '改尺寸');
    expect(height(tester), h);
    expect(off(tester, '16:9 横屏'), '当前尺寸');
    expect(off(tester, '9:16 竖屏'), isNull);
    expect(find.text('名字带上比例'), findsOneWidget);
    // 返回第一步，再进“转格式”。
    await back(tester);
    expect(find.text('MKV').hitTestable(), findsNothing);
    await tap(tester, '转格式');
    expect(height(tester), h);
    expect(off(tester, 'MP4'), '当前格式');
    expect(find.text('GIF 还会复制到剪贴板'), findsOneWidget);
    await tap(tester, 'GIF');
    expect(((await result)! as VideoPick).choice.format, '.gif');

    result = open();
    await tester.pumpAndSettle();
    expect(find.text('MKV').hitTestable(), findsNothing, reason: '重新打开回到第一步');
    await tap(tester, '改尺寸');
    await tap(tester, '9:16 竖屏');
    final choice = ((await result)! as VideoPick).choice;
    expect((choice.size!.width, choice.size!.height, choice.format), (1080, 1920, null));
    expect(tester.takeException(), isNull);
  });

  testWidgets('键盘：Tab 到大按钮回车进第二步，接着 Tab 能走到格式；Esc 先返回，再按才关掉', (tester) async {
    await show(
      tester,
      const ConvertBatch(
        videos: [GaihuaVideo(path: '/a/x.mp4', width: 1920, height: 1080)],
        videoFormat: '.mp4',
        videoSize: (1920, 1080),
      ),
    );
    final result = open();
    await tester.pumpAndSettle();
    Future<void> key(LogicalKeyboardKey k) async {
      await tester.sendKeyEvent(k);
      await tester.pumpAndSettle();
    }

    String? focused() =>
        FocusManager.instance.primaryFocus?.context?.findAncestorWidgetOfExactType<Semantics>()?.properties.label;
    await key(LogicalKeyboardKey.tab);
    expect(focused(), '转格式');
    await key(LogicalKeyboardKey.enter);
    expect(find.text('MKV').hitTestable(), findsOneWidget);
    await key(LogicalKeyboardKey.tab);
    await key(LogicalKeyboardKey.tab);
    expect(focused(), 'GIF', reason: '返回按钮之后是 GIF（MP4 是当前格式，跳过）');
    await key(LogicalKeyboardKey.escape);
    expect(find.byType(DropSheet), findsOneWidget, reason: '第二步按 Esc 只是返回');
    expect(find.text('MKV').hitTestable(), findsNothing);
    await key(LogicalKeyboardKey.escape);
    expect(find.byType(DropSheet), findsNothing);
    expect(await result, isNull);
  });

  testWidgets('视频：一批格式、尺寸不一时全部能点；多个放进新文件夹', (tester) async {
    await show(
      tester,
      const ConvertBatch(
        videos: [
          GaihuaVideo(path: '/a/1.mp4', width: 1080, height: 1920),
          GaihuaVideo(path: '/a/2.mov'),
          GaihuaVideo(path: '/a/3.mkv'),
        ],
      ),
    );
    final result = open();
    await tester.pumpAndSettle();
    expect(find.text('3 个视频'), findsOneWidget);
    expect(find.text('格式、尺寸不一'), findsOneWidget);
    expect(find.text('新建文件夹装'), findsOneWidget);
    await tap(tester, '转格式');
    expect(off(tester, 'MP4'), isNull);
    await back(tester);
    await tap(tester, '改尺寸');
    expect(off(tester, '9:16 竖屏'), isNull);
    await tap(tester, '1:1 方形');
    expect(((await result)! as VideoPick).choice.size!.ratio, '1:1');
  });

  testWidgets('音频：只有转格式一件事，直接给八种格式，点一下就开始，当前格式不能点（ALAC 除外）', (tester) async {
    await show(tester, const ConvertBatch(audios: ['/a/歌.m4a']));
    final result = open();
    await tester.pumpAndSettle();
    expect(find.text('歌.m4a'), findsOneWidget);
    expect(find.text('转成哪种格式'), findsOneWidget);
    for (final f in AudioFormat.values) {
      expect(find.widgetWithText(SheetChip, f.label).hitTestable(), findsOneWidget, reason: f.label);
    }
    expect(off(tester, AudioFormat.m4a.label), '当前格式');
    expect(off(tester, AudioFormat.alac.label), isNull);
    expect(find.text('桌面'), findsOneWidget);
    await tester.tap(find.widgetWithText(SheetChip, AudioFormat.flac.label));
    await tester.pumpAndSettle();
    expect(((await result)! as AudioPick).format, AudioFormat.flac);
    expect(tester.takeException(), isNull);
  });

  testWidgets('PDF：第一步转成图片、拆成单页、合并；一个多页的不能合并；转成图片再选 JPG / PNG', (tester) async {
    await show(tester, const ConvertBatch(pdfs: [PdfItem('/文档/合同.pdf', 12)]));
    final result = open();
    await tester.pumpAndSettle();
    expect(find.text('合同.pdf'), findsOneWidget);
    expect(find.text('12 页'), findsOneWidget);
    expect(find.text('12 个 PDF'), findsOneWidget);
    expect(off(tester, '拆成单页'), isNull);
    expect(off(tester, '合并'), '要拖两个以上');
    expect(find.text('新建文件夹装'), findsOneWidget);
    final h = height(tester);
    await tap(tester, '转成图片');
    expect(height(tester), h);
    expect(find.text('每页一张，共 12 张'), findsOneWidget);
    await tap(tester, '转成 PNG');
    expect(((await result)! as PdfPick).action, PdfAction.toPng);
    expect(tester.takeException(), isNull);
  });

  testWidgets('PDF：几个单页的能合并，不能拆', (tester) async {
    await show(
      tester,
      const ConvertBatch(pdfs: [PdfItem('/a/1.pdf', 1), PdfItem('/a/2.pdf', 1), PdfItem('/a/3.pdf', 1)]),
    );
    final result = open();
    await tester.pumpAndSettle();
    expect(find.text('共 3 页'), findsOneWidget);
    expect(off(tester, '拆成单页'), '只有一页，不用拆');
    expect(find.text('3 个接成一份'), findsOneWidget);
    await tap(tester, '合并');
    expect(((await result)! as PdfPick).action, PdfAction.merge);
  });

  testWidgets('存到哪：选过的文件夹写在底下、能改回桌面；文件夹不在了写清楚存回桌面', (tester) async {
    final dir = Directory(p.join(tmp.path, '剪辑素材', '导出'))..createSync(recursive: true);
    await tester.runAsync(() => ConvertOutput.choose(dir.path));
    await show(tester, const ConvertBatch(audios: ['/a/歌.m4a', '/a/曲.mp3']));
    open();
    await tester.pumpAndSettle();
    expect(find.text('剪辑素材 › 导出'), findsOneWidget);
    expect(find.text('新建文件夹装'), findsOneWidget);
    expect(ConvertOutput.base(), dir.path);
    // 点胶囊弹出小菜单：桌面、最近用过的文件夹、选择其他文件夹、在访达中打开。
    await tap(tester, '剪辑素材 › 导出');
    expect(find.text('选择其他文件夹…'), findsOneWidget);
    expect(find.text('剪辑素材 › 导出'), findsNWidgets(2), reason: '胶囊上一个，菜单里“最近用过”一个');
    await tap(tester, '桌面');
    // 设置文件是真的异步写盘（建目录、写临时文件、改名几步），测试的假时钟里要一步步放它真的跑。
    for (var i = 0; i < 20 && ConvertOutput.chosen != null; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump();
    }
    await tester.pumpAndSettle();
    expect(find.text('桌面'), findsOneWidget);
    expect(ConvertOutput.chosen, isNull);
    expect(ConvertOutput.recent, [dir.path], reason: '改回桌面后，选过的文件夹还留在“最近用过”里');
    await tester.tapAt(const Offset(5, 5));
    await tester.pumpAndSettle();

    await tester.runAsync(() => ConvertOutput.choose(p.join(tmp.path, '拔掉的硬盘')));
    await show(tester, const ConvertBatch(audios: ['/a/歌.m4a']));
    open();
    await tester.pumpAndSettle();
    expect(find.text('桌面'), findsOneWidget);
    expect(find.text('选的文件夹找不到了，先存桌面'), findsOneWidget);
    expect(ConvertOutput.base(), DesktopPaths.desktop());
    expect(tester.takeException(), isNull);
  });

  testWidgets('几种文件混着拖：同一个面板里切换，默认最多的那种；切换时高度不跳', (tester) async {
    await show(
      tester,
      ConvertBatch(
        videos: const [GaihuaVideo(path: '/a/1.mp4')],
        audios: const ['/a/1.mp3', '/a/2.wav'],
        images: [for (var i = 0; i < 3; i++) item('/a/$i.png', 800, 600)],
        pdfs: const [PdfItem('/a/1.pdf', 2)],
      ),
    );
    final result = open();
    await tester.pumpAndSettle();
    for (final t in ['视频 1', '音频 2', '图片 3', 'PDF 1']) {
      expect(find.text(t), findsOneWidget, reason: t);
    }
    expect(find.text('3 张图片').hitTestable(), findsOneWidget, reason: '默认处理最多的那种');
    final h = height(tester);
    for (final t in ['视频 1', '音频 2', 'PDF 1']) {
      await tap(tester, t);
      expect(height(tester), h, reason: t);
    }
    await tap(tester, '拆成单页');
    expect(((await result)! as PdfPick).action, PdfAction.split);
    expect(tester.takeException(), isNull);
  });
}
