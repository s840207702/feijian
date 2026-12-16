import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:feijian/src/app.dart';
import 'package:feijian/src/widgets/model_settings_dialog.dart';
import 'package:feijian/src/features/convert/convert_dialogs.dart';
import 'package:feijian/src/features/convert/image_controller.dart';
import 'package:feijian/src/features/convert/pdf_controller.dart';
import 'package:feijian/src/features/gaihua/gaihua_controller.dart';
import 'package:feijian/src/features/miyin/sound_controller.dart';
import 'package:feijian/src/features/miyin/sound_dialog.dart';
import 'package:feijian/src/features/split/split_dialogs.dart';
import 'package:feijian/src/services/app_settings.dart';
import 'package:feijian/src/services/desktop_window.dart';
import 'package:feijian/src/services/engine_service.dart';
import 'package:feijian/src/services/model_settings.dart';
import 'package:feijian/src/shell/app_shell.dart';
import 'package:feijian/src/widgets/fj_widgets.dart';
import 'package:feijian/src/widgets/progress_overlay.dart';
import 'package:feijian_core/feijian_core.dart';
import 'package:feijian_engine/feijian_engine.dart' show PictureInfo, ProbeResult;
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

/// 对话框总览：逐个打开各类对话框截图，检查样式是否统一。
///
/// flutter test integration_test/dialog_gallery_e2e_test.dart -d macos --dart-define=FEIJIAN_E2E_OUT=/path/to/output_dir
const _out = String.fromEnvironment('FEIJIAN_E2E_OUT');

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('对话框总览截图', (tester) async {
    expect(_out, isNotEmpty);
    final outDir = Directory(_out);
    if (outDir.existsSync()) outDir.deleteSync(recursive: true);
    outDir.createSync(recursive: true);
    AppSettings.instance = AppSettings(File(p.join(outDir.path, 'settings.json')));

    Future<void> shot(String name, {bool settle = true}) async {
      if (settle) {
        await tester.pumpAndSettle(
          const Duration(milliseconds: 100),
          EnginePhase.sendSemanticsUpdate,
          const Duration(seconds: 10),
        );
      }
      final view = binding.renderViews.first;
      final layer = view.debugLayer! as OffsetLayer;
      final image = await layer.toImage(Offset.zero & view.flutterView.physicalSize);
      final png = await image.toByteData(format: ui.ImageByteFormat.png);
      await File(p.join(outDir.path, '$name.png')).writeAsBytes(png!.buffer.asUint8List());
    }

    await DesktopWindow.setUp();
    final engine = await EngineService.create();
    await tester.pumpWidget(FeijianApp(engine: engine, showWelcome: false));
    await tester.pumpAndSettle();
    BuildContext ctx() => tester.element(find.byType(AppShell));

    Future<void> open(String name, Future<Object?> Function(BuildContext) show) async {
      final f = show(ctx());
      await tester.pump(const Duration(milliseconds: 400));
      await shot(name);
      final nav = Navigator.of(ctx());
      if (nav.canPop()) nav.pop();
      await tester.pumpAndSettle();
      await f;
    }

    await open('01_info', (c) => showInfoDialog(c, '提示', '请先复制视频链接到剪贴板'));
    await open('02_error', (c) => showErrorDialog(c, '下载失败', '网络连接超时，请稍后重试。\n如果问题持续存在，请检查代理设置。'));
    await open(
      '03_confirm',
      (c) => showConfirmDialog(c, title: '取消批量过滤？', body: '取消后，已生成的文件和目录将被删除。', confirm: '取消任务', cancel: '继续处理'),
    );
    await open('05_split_duration', (c) => showSplitDialog(c, SplitMode.duration));
    await open('06_split_shot', (c) => showSplitDialog(c, SplitMode.shot));
    await open('07_import_kind', (c) => showImportKindDialog(c));
    const longErrors = [
      (name: '客厅机位_访谈完整版_第三次录制_已加字幕_仅供内部预览_20261215_下午第二场_最终修订版_第 1 段', reason: 'No space left on device'),
      (name: '客厅机位_访谈完整版_第三次录制_已加字幕_仅供内部预览_20261215_下午第二场_最终修订版_第 2 段', reason: 'No space left on device'),
      (name: '片头.mp4', reason: '存不进去：没有权限，或者文件被锁定了'),
    ];
    await open(
      '08_split_done',
      (c) => showSplitDoneDialog(
        c,
        clips: 12,
        failed: 0,
        folder: '/Users/x/Desktop/非丨按时长分割_20261130',
        encoder: H264Encoder.videoToolbox,
        losslessClips: 12,
      ),
    );
    await open(
      '08b_split_partial',
      (c) => showSplitDoneDialog(
        c,
        clips: 9,
        failed: 1,
        cancelled: 2,
        folder: '/Users/x/Desktop/非丨按镜头分割_20261202',
        encoder: H264Encoder.videoToolbox,
        cpuFallbackClips: 2,
        notes: const ['采访.mp4：没检测到镜头切换，已按固定间隔切成 4 段', '片头.mp4：只有 2.0 秒，太短，已跳过'],
      ),
    );
    await open(
      '08c_split_failed',
      (c) => showSplitDoneDialog(
        c,
        clips: 0,
        failed: 3,
        folder: '/Users/x/Desktop/非丨按时长分割_20261202',
        encoder: H264Encoder.x264,
        errors: longErrors,
      ),
    );
    // 展开全部：在对话框里自己滚。
    unawaited(
      showSplitDoneDialog(
        ctx(),
        clips: 12,
        failed: 3,
        cancelled: 2,
        folder: '/Users/x/Desktop/非丨按时长分割_20261202',
        encoder: H264Encoder.x264,
        errors: longErrors,
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('failures-all')));
    await shot('08d_split_failed_all');
    Navigator.of(ctx(), rootNavigator: true).pop();
    await tester.pumpAndSettle();
    const soundProbe = ProbeResult(duration: Duration(seconds: 30), hasAudio: true, hasVideo: true);
    await open(
      '09b_miyin_sound',
      (c) => showSoundDialog(c, const [SoundItem('/素材/采访.mp4', soundProbe), SoundItem('/素材/旁白.wav', soundProbe)]),
    );
    await open('09_convert_audio', (c) => showConvertSheet(c, const ConvertBatch(audios: ['/素材/旁白.wav'])));
    await open(
      '10_convert_video',
      (c) => showConvertSheet(
        c,
        const ConvertBatch(
          videos: [GaihuaVideo(path: '/素材/采访.mp4', width: 1920, height: 1080, duration: 204)],
          videoSize: (1920, 1080),
          videoFormat: '.mp4',
        ),
      ),
    );
    await open(
      '11_convert_image',
      (c) => showConvertSheet(
        c,
        const ConvertBatch(images: [ImageItem('/照片/IMG_0001.heic', PictureInfo(width: 4032, height: 3024))]),
      ),
    );
    await open(
      '11b_convert_kinds',
      (c) => showConvertSheet(
        c,
        ConvertBatch(
          videos: [for (var i = 1; i <= 3; i++) GaihuaVideo(path: '/素材/$i.mp4')],
          images: [for (var i = 1; i <= 12; i++) ImageItem('/照片/$i.jpg', const PictureInfo(width: 4032, height: 3024))],
        ),
      ),
    );
    await open('11c_convert_pdf', (c) => showConvertSheet(c, const ConvertBatch(pdfs: [PdfItem('/文档/合同.pdf', 12)])));
    await open(
      '15_result',
      (c) => showResultDialog(
        c,
        '合成成功',
        subtitle: '已保存到桌面',
        rows: const [
          (Icons.insert_drive_file_outlined, '文件', '旁白_1764430205.mp4'),
          (Icons.music_note_outlined, '音频', '旁白.mp3'),
          (Icons.movie_outlined, '视频', '样例.mp4'),
          (Icons.memory_rounded, '编码器', 'Apple 硬件编码'),
        ],
      ),
    );

    // 标题和路径都很长（抖音整段文案当标题）时不把对话框撑出窗口。
    await open(
      '15b_result_long',
      (c) => showResultDialog(
        c,
        '下载完成',
        rows: [
          (Icons.movie_outlined, '标题', '普通人用AI做App怎么收全球的钱？一张国内卡全搞定 ' * 6),
          (Icons.folder_open_outlined, '保存位置', '/Users/someone/Movies/非剪/字幕保存/${'很长的文件夹名字' * 12}'),
        ],
      ),
    );

    // 混剪参数（页面里的按钮打开）
    await tester.tap(find.text('混剪'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('合成参数'));
    await tester.pump(const Duration(milliseconds: 400));
    await shot('16_montage_params');
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();

    // AI 模型（字幕校对、整理起名用；两种用法高度一致）
    final model = showModelSettingsDialog(ctx(), ModelSettings());
    await tester.pump(const Duration(seconds: 2));
    await shot('18_model_subscription');
    // 测试连接：等待中（转圈、计时）→ 结果（订阅方式真的调用本机 Codex，十几秒）
    await tester.tap(find.text('测试连接'));
    for (var i = 0; i < 15; i++) {
      await tester.pump(const Duration(milliseconds: 200));
    }
    await shot('18b_model_testing', settle: false);
    for (var i = 0; i < 600 && find.text('测试连接').evaluate().isEmpty; i++) {
      await tester.pump(const Duration(milliseconds: 200));
    }
    await tester.pump(const Duration(milliseconds: 600));
    await shot('18c_model_tested', settle: false);
    await tester.tap(find.text('用 API key'));
    await shot('19_model_key');
    await tester.tap(find.text('其他'));
    await shot('20_model_custom');
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    await model;
  }, timeout: const Timeout(Duration(minutes: 3)));
}
